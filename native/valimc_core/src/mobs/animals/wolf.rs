//! A wolf (vanilla's `Wolf`, VMC-043g), the first animal on the tame base
//! (`tamable`). Wild, it hunts sheep, rabbits, foxes and baby turtles, turns
//! with its pack on what hurts it and stays angry a while; a bone tames it
//! one time in three. Tame, it has 40 health, a dyed collar and wolf armour,
//! eats meat to heal, breeds with other tame wolves, begs for food, sits
//! when told, follows its owner and joins its fights. Every wolf goes after
//! skeletons and shakes itself dry.
//!
//! Its wetness and shaking are its mind's (`WolfOwn`), with whether it is
//! angry now, which an interaction reads. Its anger is the mind's too; its
//! data mirrors it (`anger_end`, `angry_at`) for the client and the record,
//! and a fresh mind takes it back from there.

use super::tamable::{self, AvengeOwner, Fight, FollowOwner, Hunt, SitWhenOrdered};
use super::{age, variants, Animal, Species};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::neutral::{self, ResetUniversalAnger};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    held, AvoidEntity, Breed, EntityTest, Float, HurtByTarget, LeapAtTarget, LookAtPlayer,
    MeleeAttack, MobTypes, NearestAttackableTarget, Panic, RandomLookAround, RandomStroll,
    TargetKind, TargetTest,
};
use crate::mobs::ai::mind::{Anger, MindState};
use crate::mobs::ai::turn::{Eyes, Seen, Targeting, Turn};
use crate::mobs::ai::{navigation, spawn, Extra};
use crate::mobs::combat::{self, Event, Rules, SoundKind, SoundRef};
use crate::mobs::facts::{MobFacts, Slot as FactSlot};
use crate::mobs::kinds::interact::{Done, Drop, Hand, InteractEvent, Interaction, Launch, Outcome};
use crate::mobs::kinds::{Registered, Registration};
use crate::mobs::level::Level;
use crate::mobs::living::durability::{hurt_and_break, Wear};
use crate::mobs::living::{items, mob as living_mob};
use crate::mobs::model::{Body, FamilyData, Slot};
use crate::mobs::sensing::{Entity, Kind, Ref, Uuid};
use crate::mobs::term::{Atom, Value, NIL};

/// `PERSISTENT_ANGER_TIME`: 20 to 39 seconds.
const ANGER: (i64, i64) = (400, 780);
/// A tame wolf's health, and a wild one's.
const TAME_HEALTH: f64 = 40.0;
const WILD_HEALTH: f64 = 8.0;
const DAMAGE: &str = "minecraft:damage";
/// The armadillo scute's flakes where armour cracks (`ServerLevel`'s
/// `sendParticles`: the item, count, spread and speed).
const FLAKES: (&str, i64, [f64; 3], f64) = ("minecraft:armadillo_scute", 20, [0.2, 0.1, 0.2], 0.1);
/// Where sheared armour falls from: its passenger attachment, and a pup's.
const SADDLE: [f64; 3] = [0.0, 0.81875, -0.0625];
const PUP_SADDLE: [f64; 3] = [0.0, 0.4375, 0.0];

pub struct Wolf {
    variants: variants::Variants,
    type_id: u16,
    llamas: Vec<u16>,
    prey: Vec<u16>,
    turtle: u16,
    skeletons: Vec<u16>,
    /// What it never fights for its owner: creepers and ghasts.
    spared: [u16; 2],
    bone: i32,
    armor: i32,
    shears: i32,
}

/// A wolf's own fields of its mind.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct WolfOwn {
    wet: bool,
    shaking: bool,
    shake: f32,
    /// `isAngry` after its last tick.
    angry: bool,
}

fn own(t: &Turn) -> WolfOwn {
    t.mind.own.family::<WolfOwn>().copied().unwrap_or_default()
}

fn put(t: &mut Turn, own: WolfOwn) {
    match t.mind.own.family_mut::<WolfOwn>() {
        Some(kept) => *kept = own,
        None => t.mind.own.family = Some(Box::new(own)),
    }
}

fn state(body: &Body) -> Option<&MindState> {
    body.mob.ai.as_ref()?.state.as_deref()
}

fn angry(body: &Body) -> bool {
    state(body)
        .and_then(|s| s.own.family::<WolfOwn>())
        .is_some_and(|o| o.angry)
}

fn collar(data: &FamilyData) -> i64 {
    data.get("collar").and_then(Value::as_int).unwrap_or(14)
}

/// `Crackiness.WOLF_ARMOR`: from the share of its durability left.
fn crackiness(damage: i64, max: i64) -> u8 {
    let left = (max - damage) as f32 / max as f32;
    if left < 0.32 {
        3
    } else if left < 0.69 {
        2
    } else if left < 0.95 {
        1
    } else {
        0
    }
}

/// `{damage, maximum}` of an armour stack.
fn wear(rules: &Rules, stack: &Value) -> Option<(i64, i64)> {
    let item = rules.living.item(items::item_id(stack)?);
    let default = item.max_damage.map(Value::Int);
    let max = items::component_or(stack, "minecraft:max_damage", default.as_ref())?.as_int()?;
    let damage = items::component(stack, DAMAGE)
        .and_then(Value::as_int)
        .unwrap_or(0);
    Some((damage.clamp(0, max), max))
}

impl Wolf {
    pub fn new(facts: &MobFacts) -> Result<Wolf, String> {
        let entity = |n: &str| facts.entities.id(n).ok_or_else(|| format!("no {n}"));
        let item = |n: &str| super::item(facts, n).ok_or_else(|| format!("no {n}"));
        let types = |names: &[&str]| -> Result<Vec<u16>, String> {
            names.iter().map(|n| entity(n)).collect()
        };
        Ok(Wolf {
            variants: variants::Variants::new(facts, "wolf")?,
            type_id: entity("minecraft:wolf")?,
            llamas: types(&["minecraft:llama", "minecraft:trader_llama"])?,
            prey: types(&["minecraft:sheep", "minecraft:rabbit", "minecraft:fox"])?,
            turtle: entity("minecraft:turtle")?,
            skeletons: types(&[
                "minecraft:skeleton",
                "minecraft:stray",
                "minecraft:bogged",
                "minecraft:parched",
                "minecraft:wither_skeleton",
            ])?,
            spared: [entity("minecraft:creeper")?, entity("minecraft:ghast")?],
            bone: item("minecraft:bone")?,
            armor: item("minecraft:wolf_armor")?,
            shears: item("minecraft:shears")?,
        })
    }

    // `isWearingBodyArmor` of wolf armour.
    fn armored<'b>(&self, body: &'b Body) -> Option<&'b Value> {
        let stack = body.mob.equipment.get(Slot::Body)?;
        (items::item_id(stack) == Some(self.armor)).then_some(stack)
    }

    fn mirror(&self, t: &mut Turn) {
        let anger = t.mind.own.anger.unwrap_or_default();
        let data = &mut t.mob.body.data;
        data.set("anger_end", Value::Int(anger.end));
        let at = anger.target.map_or(NIL, |r| Value::Binary(r.uuid.to_vec()));
        data.set("angry_at", at);
    }

    // `readPersistentAngerSaveData`, and the pose its order gives it, as a
    // mind made for a stored body starts with them.
    fn restore(&self, t: &mut Turn) {
        if t.mind.own.family.is_some() {
            return;
        }
        put(t, WolfOwn::default());
        t.mob.body.data.set("interested", Value::bool(false));
        let ordered = tamable::ordered(t.data());
        t.mob.body.data.set("sitting", Value::bool(ordered));
        if t.mind.own.anger.is_some() {
            return;
        }
        let end = t.data().get("anger_end").and_then(Value::as_int);
        let at: Option<Uuid> = t
            .data()
            .get("angry_at")
            .and_then(Value::as_binary)
            .and_then(|b| b.try_into().ok());
        let target = at.map(|uuid| Ref {
            kind: if t.sensing.mob(&uuid).is_some() {
                Kind::Mob
            } else {
                Kind::Player
            },
            uuid,
        });
        t.mind.own.anger = Some(Anger {
            end: end.unwrap_or(-1),
            target,
        });
        if t.entity(target.as_ref()).is_some() {
            t.set_target(target);
        }
    }

    // ## Its owner's hand

    /// `attemptToShearEquipment`: its owner shears its armour off, unless a
    /// curse binds it.
    fn shear(&self, i: &mut Interaction) -> Outcome {
        let infinite = i.request.infinite;
        let Some(armor) = self.armored(&i.mob.body).cloned() else {
            return Outcome::Pass;
        };
        if items::enchantment(&armor, "minecraft:binding_curse").is_some() && !infinite {
            return Outcome::Pass;
        }
        self.wear_armor(i, None);
        let pup = age(&i.mob.body.data) < 0;
        Outcome::Done(Done {
            hand: Some(Hand::Wear(1)),
            events: vec![self.neutral(i, "minecraft:item.armor.unequip_wolf")],
            drops: vec![Drop {
                stack: armor,
                offset: if pup { PUP_SADDLE } else { SADDLE },
                launch: Launch::Own,
            }],
            ..Done::default()
        })
    }

    // `setItemSlotAndDropWhenKilled`.
    fn wear_armor(&self, i: &mut Interaction, stack: Option<Value>) {
        let mob = &mut i.mob.body.mob;
        mob.equipment.set(Slot::Body, stack);
        living_mob::put_drop_chance(i.rules.living, mob, Slot::Body, 2.0);
        mob.persistent = true;
    }

    fn neutral(&self, i: &Interaction, name: &str) -> InteractEvent {
        InteractEvent::Sound {
            sound: i.sound(name),
            source: "neutral",
            volume: 1.0,
            pitch: 1.0,
        }
    }

    /// `mobInteract` of a tame wolf before its super.
    fn tended(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let Some(id) = i.request.item_id() else {
            return Outcome::Pass;
        };
        let facts = i.rules.facts;
        let body = &mut i.mob.body;
        let own = tamable::owned_by(&body.data, i.request.player);
        let hurt = body.mob.living.health.value < tamable::max_health(i.rules, self.type_id, body);
        if facts.animal.food(self.type_id, Some(id)) && hurt {
            tamable::feed(i.rules, self.type_id, body, id, 2.0, 2.0);
            return done(a.fed(facts, id, i.request.infinite), Vec::new());
        }
        if !own {
            return Outcome::Pass;
        }
        if facts.item_tag(id, "minecraft:wolf_collar_dyes") {
            let dye = super::sheep::dye(facts, id).filter(|&d| d != collar(&body.data));
            return match dye {
                Some(dye) => {
                    body.data.set("collar", Value::Int(dye));
                    done(Hand::Use(1), Vec::new())
                }
                None => Outcome::Pass,
            };
        }
        if id == self.armor && body.mob.equipment.get(Slot::Body).is_none() && age(&body.data) >= 0
        {
            let stack = i.request.item.as_ref().map(|s| items::with_count(s, 1));
            self.wear_armor(i, stack);
            // The equip sound's seed is its own random's.
            i.random().long();
            let sound = self.neutral(i, "minecraft:item.armor.equip_wolf");
            return done(Hand::Use(1), vec![sound]);
        }
        self.repair(i, id)
    }

    // A scute mends an eighth of its armour while it sits.
    fn repair(&self, i: &mut Interaction, id: i32) -> Outcome {
        let body = &i.mob.body;
        let Some(armor) = self.armored(body) else {
            return Outcome::Pass;
        };
        let Some((damage, max)) = wear(i.rules, armor) else {
            return Outcome::Pass;
        };
        if !tamable::sitting(&body.data)
            || damage == 0
            || !i.rules.facts.item_tag(id, "minecraft:repairs_wolf_armor")
        {
            return Outcome::Pass;
        }
        let mut mended = armor.clone();
        let unit = (max as f32 * 0.125) as i64;
        items::put_component(&mut mended, DAMAGE, Value::Int((damage - unit).max(0)));
        i.mob.body.mob.equipment.set(Slot::Body, Some(mended));
        let sound = self.neutral(i, "minecraft:item.wolf_armor.repair");
        done(Hand::Use(1), vec![sound])
    }

    /// `tryToTame` with a bone.
    fn try_to_tame(&self, i: &mut Interaction, player: Uuid) -> Outcome {
        let event = if i.random().int(3) == 0 {
            let body = &mut i.mob.body;
            tamable::tamed(&mut body.data, player);
            tamable::set_max_health(body, TAME_HEALTH, true);
            tamable::order(&mut body.data, true);
            halt(body);
            7
        } else {
            6
        };
        Outcome::Done(Done {
            hand: Some(Hand::Use(1)),
            swing: true,
            events: vec![InteractEvent::Entity(event)],
            ..Done::default()
        })
    }
}

fn done(hand: Hand, events: Vec<InteractEvent>) -> Outcome {
    Outcome::Done(Done {
        hand: Some(hand),
        events,
        ..Done::default()
    })
}

// Its navigation stopped and its target forgotten.
fn halt(body: &mut Body) {
    if let Some(s) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        s.navigation.path = None;
        s.target = None;
    }
}

impl Species for Wolf {
    const TYPE: &'static str = "minecraft:wolf";
    const MODULE: &'static str = "Valimc.Entity.Animals.Wolf";

    fn goals(&self, a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        let hunt = |priority: i32, prey: &[u16], selector: Option<TargetTest>| {
            Registration::new(
                priority,
                "NonTameRandomTargetGoal",
                TARGET,
                Hunt(NearestAttackableTarget::new(
                    TargetKind::Mob,
                    Some(MobTypes::Types(prey.to_vec())),
                    false,
                    TargetOptions {
                        selector,
                        ..TargetOptions::default()
                    },
                )),
            )
        };
        Registered {
            goals: vec![
                Registration::new(1, "FloatGoal", JUMP, Float::new()),
                Registration::new(
                    1,
                    "TamableAnimalPanicGoal",
                    MOVE,
                    Panic::tamable(1.5, "minecraft:panic_environmental_causes"),
                ),
                Registration::new(2, "SitWhenOrderedToGoal", MOVE | JUMP, SitWhenOrdered),
                Registration::new(
                    3,
                    "WolfAvoidEntityGoal",
                    MOVE,
                    AvoidLlama(AvoidEntity::new(
                        EntityTest::Mobs(self.llamas.clone()),
                        24.0,
                        1.5,
                        1.5,
                    )),
                ),
                Registration::new(4, "LeapAtTargetGoal", MOVE | JUMP, LeapAtTarget::new(0.4)),
                Registration::new(
                    5,
                    "MeleeAttackGoal",
                    MOVE | LOOK,
                    MeleeAttack::new(1.0, true, false),
                ),
                Registration::new(
                    6,
                    "FollowOwnerGoal",
                    MOVE | LOOK,
                    FollowOwner::new(1.0, 10.0, 2.0),
                ),
                Registration::new(7, "BreedGoal", MOVE | LOOK, Breed::new(1.0, None, None)),
                Registration::new(
                    8,
                    "WaterAvoidingRandomStrollGoal",
                    MOVE,
                    RandomStroll::new(
                        1.0,
                        StrollOptions {
                            water_avoiding: true,
                            ..StrollOptions::default()
                        },
                    ),
                ),
                Registration::new(
                    9,
                    "BegGoal",
                    LOOK,
                    Beg {
                        distance: 8.0,
                        food: a.type_id,
                        bone: self.bone,
                        player: None,
                        time: 0,
                    },
                ),
                Registration::new(
                    10,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(8.0, 0.02, false, None),
                ),
                Registration::new(
                    10,
                    "RandomLookAroundGoal",
                    MOVE | LOOK,
                    RandomLookAround::new(),
                ),
            ],
            targets: vec![
                Registration::new(
                    1,
                    "OwnerHurtByTargetGoal",
                    TARGET,
                    AvengeOwner::new(Fight::HurtBy),
                ),
                Registration::new(
                    2,
                    "OwnerHurtTargetGoal",
                    TARGET,
                    AvengeOwner::new(Fight::Hurt),
                ),
                Registration::new(
                    3,
                    "HurtByTargetGoal",
                    TARGET,
                    HurtByTarget::new(true, vec![self.type_id], Vec::new()),
                ),
                Registration::new(
                    4,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Player,
                        None,
                        true,
                        TargetOptions {
                            selector: Some(TargetTest::AngryAt),
                            ..TargetOptions::default()
                        },
                    ),
                ),
                hunt(5, &self.prey, None),
                hunt(6, &[self.turtle], Some(TargetTest::BabyOnLand)),
                Registration::new(
                    7,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Mob,
                        Some(MobTypes::Types(self.skeletons.clone())),
                        false,
                        TargetOptions::default(),
                    ),
                ),
                Registration::new(
                    8,
                    "ResetUniversalAngerTargetGoal",
                    0,
                    ResetUniversalAnger::alerting(ANGER),
                ),
            ],
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let text = |s: &str| Value::Binary(s.as_bytes().to_vec());
        let mut data = tamable::defaults();
        data.extend([
            (Atom::from_static("variant"), text("minecraft:pale")),
            (
                Atom::from_static("sound_variant"),
                text("minecraft:classic"),
            ),
            (Atom::from_static("collar"), Value::Int(14)),
            (Atom::from_static("interested"), Value::bool(false)),
            (Atom::from_static("anger_end"), Value::Int(-1)),
            (Atom::from_static("angry_at"), NIL),
        ]);
        data
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let v = &self.variants;
        let id = |id: Option<i64>| id.map_or(NIL, Value::Int);
        let variant = variants::text(data, "variant").unwrap_or("minecraft:pale");
        let sound = variants::text(data, "sound_variant").unwrap_or("minecraft:classic");
        let end = data.get("anger_end").cloned().unwrap_or(Value::Int(-1));
        let mut fields = tamable::fields(data);
        fields.extend([
            (
                Atom::from_static("wolf_interested"),
                Value::bool(tamable::flag(data, "interested")),
                Value::bool(false),
            ),
            (
                Atom::from_static("wolf_collar_color"),
                Value::Int(collar(data)),
                Value::Int(14),
            ),
            (
                Atom::from_static("wolf_anger_end_time"),
                end,
                Value::Int(-1),
            ),
            (
                Atom::from_static("wolf_variant"),
                id(v.variant_id(variant)),
                id(v.variant_id("minecraft:pale")),
            ),
            (
                Atom::from_static("wolf_sound_variant"),
                id(v.sound_variant_id(sound)),
                id(v.sound_variant_id("minecraft:classic")),
            ),
        ]);
        fields
    }

    fn properties(&self, data: &FamilyData) -> Vec<(String, String)> {
        variants::properties("wolf", data)
    }

    /// A pup's variant is either parent's; a tame parent's pup is its
    /// owner's, its collar the parents' colours mixed (else either's, from
    /// the level's random). Its sounds are any.
    fn offspring(
        &self,
        _a: &Animal<Self>,
        t: &mut Turn,
        partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        let mut child = variants::offspring(t, partner);
        if tamable::tame(t.data()) {
            child.extend(tamable::child(t.data()));
            let (a, b) = (collar(t.data()), collar(partner));
            let mixed = super::sheep::mix(t, a, b);
            child.push((Atom::from_static("collar"), Value::Int(mixed)));
        }
        let facts = t.level.facts;
        if let Some(sounds) = facts.registries.get("minecraft:wolf_sound_variant") {
            let n = t.int(sounds.names.len() as i32) as usize;
            if let Some(name) = sounds.names.get(n) {
                child.push((
                    Atom::from_static("sound_variant"),
                    Value::Binary(name.clone().into_bytes()),
                ));
            }
        }
        child
    }

    /// `applyTamingSideEffects` of a tame pup.
    fn raised(&self, body: &mut Body, _made: &[(Atom, Value)]) -> bool {
        let tame = tamable::tame(&body.data);
        if tame {
            tamable::set_max_health(body, TAME_HEALTH, true);
        }
        tame
    }

    /// `Wolf.finalizeSpawn` of a wolf that leads its pack or has none: the
    /// biome's variant and any sound variant (`pack` for the rest).
    fn spawn_part(&self, _a: &Animal<Self>, t: &mut Turn, _reason: &Atom) {
        variants::finalize(t, "wolf");
    }

    // One without an owner loads with a wild wolf's maximum health,
    // whatever its attributes say (`setTame(false, true)`).
    fn loaded(&self, rules: &Rules, body: &mut Body) {
        let given = body.mob.attributes.get("minecraft:max_health");
        if !tamable::tame(&body.data) && given.is_some_and(|a| a.base.is_some()) {
            tamable::set_max_health(body, WILD_HEALTH, false);
            let max = tamable::max_health(rules, self.type_id, body);
            let health = &mut body.mob.living.health;
            health.maximum = max;
            health.value = health.value.min(max);
        }
    }

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        self.restore(t);
    }

    /// `Wolf.aiStep` after its super: wet, on the ground and going nowhere,
    /// it starts to shake (event 8); then its anger.
    fn settle(&self, _a: &Animal<Self>, t: &mut Turn) {
        let mut o = own(t);
        if o.wet && !o.shaking && navigation::done(t) && t.on_ground() {
            o.shaking = true;
            o.shake = 0.0;
            t.effect(Effect::Event(8));
        }
        neutral::update(t, true, ANGER);
        o.angry = neutral::angry(t);
        put(t, o);
        self.mirror(t);
    }

    /// `Wolf.tick` after its super: wetness, which stops its shaking (event
    /// 56), and 40 ticks of shaking that dry it, with its sound and the
    /// draws of its splashes.
    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        let mut o = own(t);
        let top = t.y() + t.height;
        if t.in_water() || t.level.rain(t.pos(), top) {
            if o.shaking {
                t.effect(Effect::Event(56));
            }
            put(
                t,
                WolfOwn {
                    wet: true,
                    shaking: false,
                    shake: 0.0,
                    ..o
                },
            );
            return;
        }
        if !o.shaking {
            return;
        }
        if o.shake == 0.0 {
            let (a, b) = (t.random.float(), t.random.float());
            let volume = t.facts.volume;
            t.sound(
                "minecraft:entity.wolf.shake",
                volume,
                f64::from((a - b) * 0.2 + 1.0),
            );
        }
        let old = o.shake;
        o.shake += 0.05;
        if old >= 2.0 {
            o = WolfOwn {
                angry: o.angry,
                ..WolfOwn::default()
            };
        }
        if o.shake > 0.4 {
            let turn = f64::from((o.shake - 0.4) * std::f32::consts::PI);
            let splashes = (fmath::sin(turn) as f32 * 7.0) as i32;
            for _ in 0..splashes {
                t.random.float();
                t.random.float();
            }
        }
        put(t, o);
    }

    /// `playStepSound`: its sound variant's step.
    fn step_sound(&self, _a: &Animal<Self>, t: &mut Turn) {
        if let Some(id) = self.variants.sound(t.data(), "step") {
            t.sound_id(id, f(0.15), 1.0);
        }
    }

    /// `getAmbientSound`: a growl while angry; else one time in three it
    /// pants, or whines when tame and below half its health.
    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        let which = if neutral::angry(t) {
            "growl"
        } else if t.int(3) == 0 {
            if tamable::tame(t.data()) && t.mob.body.mob.living.health.value < 20.0 {
                "whine"
            } else {
                "pant"
            }
        } else {
            "ambient"
        };
        Some(self.variants.sound(t.data(), which))
    }

    fn sound(&self, _a: &Animal<Self>, body: &Body, which: SoundKind) -> Option<SoundRef> {
        self.variants.combat_sound(body, which)
    }

    // ## Its fights

    /// `canAttack`: never its owner.
    fn can_attack(&self, eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        !(target.kind() == Kind::Player && tamable::owner(eyes.data) == Some(target.uuid()))
    }

    fn ally(&self, level: &Level, eyes: &Eyes, target: &Uuid) -> bool {
        tamable::ally(level, eyes.data, target)
    }

    fn alerts(&self, t: &Turn, other: &Seen, attacker: &Ref) -> bool {
        tamable::alerts(t, other, attacker)
    }

    /// `wantsToAttack`: no creeper or ghast, and no tame animal but another
    /// owner's wolf.
    fn avenges(&self, t: &Turn, target: &Seen, owner: &Uuid) -> bool {
        let Some(type_id) = target.type_id else {
            return true;
        };
        if self.spared.contains(&type_id) {
            return false;
        }
        let Some(data) = t
            .sensing
            .mob(&target.uuid())
            .and_then(|m| m.extra.data.as_ref())
        else {
            return true;
        };
        !tamable::tame(data)
            || (type_id == self.type_id && tamable::owner(data).as_ref() != Some(owner))
    }

    /// `canMate`: both tame, the partner standing.
    fn can_mate(&self, t: &Turn, partner: &Seen) -> bool {
        tamable::tame(t.data())
            && t.sensing
                .mob(&partner.uuid())
                .and_then(|m| m.extra.data.as_ref())
                .is_some_and(|d| tamable::tame(d) && !tamable::sitting(d))
    }

    /// `getMaxHeadXRot`.
    fn max_pitch(&self, t: &Turn) -> f64 {
        if tamable::sitting(t.data()) {
            20.0
        } else {
            t.facts.max_head_x_rot
        }
    }

    /// `canBeLeashed`: not while angry.
    fn leash_allowed(&self, body: &Body) -> bool {
        !angry(body)
    }

    /// `hurtServer`: it stands up.
    fn struck(&self, body: &mut Body) {
        tamable::order(&mut body.data, false);
    }

    fn absorbs(&self, rules: &Rules, body: &Body, source: u16) -> bool {
        self.armored(body).is_some()
            && !rules
                .facts
                .damage_tag(source, "minecraft:bypasses_wolf_armor")
    }

    /// `actuallyHurt` of an armoured wolf: the armour wears by the damage,
    /// rounded up; a new crack is heard and sheds flakes, a break is event
    /// 65.
    fn absorbed(
        &self,
        rules: &Rules,
        body: &mut Body,
        uuid: &Uuid,
        damage: f64,
        events: &mut Vec<Event>,
    ) {
        let Some(armor) = self.armored(body).cloned() else {
            return;
        };
        let cracks = |stack: &Value| wear(rules, stack).map_or(0, |(d, max)| crackiness(d, max));
        let before = cracks(&armor);
        let random = combat::random(&mut body.mob, uuid);
        let cost = damage.ceil() as i64;
        let worn = hurt_and_break(rules.living, rules.facts, &armor, cost, || {
            f64::from(random.float())
        });
        let after = match worn {
            Wear::Unchanged => before,
            Wear::Worn(next) => {
                let after = cracks(&next);
                body.mob.equipment.set(Slot::Body, Some(next));
                after
            }
            Wear::Broken(_) => {
                body.mob.equipment.set(Slot::Body, None);
                events.push(Event::Entity(65));
                0
            }
        };
        if after == before {
            return;
        }
        events.push(Event::Sound {
            sound: SoundRef::Name("minecraft:item.wolf_armor.crack".to_owned()),
            source: rules.facts.combat.mob_sounds(self.type_id).source,
            volume: 1.0,
            pitch: 1.0,
        });
        let (item, count, spread, speed) = FLAKES;
        events.push(Event::Other(Value::Tuple(vec![
            Value::atom("particles"),
            Value::tuple([Value::atom("item"), Value::Binary(item.as_bytes().to_vec())]),
            Value::tuple([Value::atom("at"), Value::vec3([0.0; 3]), Value::Float(1.0)]),
            Value::vec3(spread),
            Value::Float(speed),
            Value::Int(count),
        ])));
    }

    fn armor_sound(&self) -> Option<SoundRef> {
        Some(SoundRef::Name(
            "minecraft:item.wolf_armor.damage".to_owned(),
        ))
    }

    /// A tame wolf's hits count for its owner.
    fn credit(&self, body: &Body) -> Option<Uuid> {
        tamable::tame(&body.data)
            .then(|| tamable::owner(&body.data))
            .flatten()
    }

    // ## Interactions

    /// `Mob.interact`'s shears on its armour, then `Wolf.mobInteract`.
    fn interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let data = &i.mob.body.data;
        let player = i.request.player;
        if tamable::tame(data) {
            let shears = i.request.item_id() == Some(self.shears) && !i.request.sneaking;
            if shears && tamable::owned_by(data, player) {
                match self.shear(i) {
                    Outcome::Pass => {}
                    other => return other,
                }
            }
            return self.tended(a, i);
        }
        match player {
            Some(player) if i.request.item_id() == Some(self.bone) && !angry(&i.mob.body) => {
                self.try_to_tame(i, player)
            }
            _ => Outcome::Pass,
        }
    }

    /// What nothing took: its owner's hand makes it sit, or stand up.
    fn use_item(&self, _a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let collar = i
            .request
            .item_id()
            .is_some_and(|id| i.rules.facts.item_tag(id, "minecraft:wolf_collar_dyes"));
        let body = &mut i.mob.body;
        if collar || !tamable::tame(&body.data) || !tamable::owned_by(&body.data, i.request.player)
        {
            return Outcome::Pass;
        }
        let sit = !tamable::ordered(&body.data);
        tamable::order(&mut body.data, sit);
        body.mob.motion.jump = false;
        halt(body);
        done(Hand::Keep, Vec::new())
    }
}

/// `Wolf.finalizeSpawn` in a pack: its first wolf's variant, any sound
/// variant, then `Mob`'s part (a pack has no pups).
pub fn pack(t: &mut Turn, reason: &Atom, variant: &mut Option<Value>) {
    match variant {
        Some(v) => {
            t.mob.body.data.set("variant", v.clone());
            if let Some(s) = variants::pick_random(t, "minecraft:wolf_sound_variant") {
                let data = &mut t.mob.body.data;
                data.set("sound_variant", Value::Binary(s.into_bytes()));
            }
        }
        None => {
            variants::finalize(t, "wolf");
            *variant = t.data().get("variant").cloned();
        }
    }
    spawn::mob(t, reason);
}

// ## Goals

/// `WolfAvoidEntityGoal`: a wild wolf flees a llama by its strength (none
/// known: 0), forgetting its target.
#[derive(Clone, Debug, PartialEq)]
struct AvoidLlama(AvoidEntity);

impl Goal for AvoidLlama {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if !self.0.can_use(t) || tamable::tame(t.data()) {
            return false;
        }
        let strength = self
            .0
            .avoid
            .and_then(|r| t.sensing.mob(&r.uuid))
            .and_then(|m| m.extra.data.as_ref()?.get("strength")?.as_int())
            .unwrap_or(0);
        strength >= i64::from(t.int(5))
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        t.set_target(None);
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        t.set_target(None);
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Wolf.AvoidLlama"
    }
}

/// `BegGoal`: the nearest player within its distance, holding a bone or its
/// food, is looked at with its head tilted for two to four seconds.
#[derive(Clone, Debug, PartialEq)]
struct Beg {
    distance: f64,
    food: u16,
    bone: i32,
    player: Option<Ref>,
    time: i64,
}

impl Beg {
    fn tempting(&self, t: &Turn, player: &Ref) -> bool {
        let Some(player) = t.sensing.entity(player) else {
            return false;
        };
        let facts = t.level.facts;
        [FactSlot::MainHand, FactSlot::OffHand].iter().any(|&s| {
            let item = held(player, s);
            item == Some(self.bone) || (item.is_some() && facts.animal.food(self.food, item))
        })
    }
}

impl Goal for Beg {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let point = t.pos();
        let found = t.nearest_player(&Targeting::new(false).range(self.distance), point);
        self.player = found.map(|p| p.reference);
        self.player.is_some_and(|p| self.tempting(t, &p))
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        let Some(player) = t.entity(self.player.as_ref()) else {
            return false;
        };
        player.alive
            && t.distance_sq(player.position) <= self.distance * self.distance
            && self.time > 0
            && self.tempting(t, &player.reference)
    }

    fn start(&mut self, t: &mut Turn) {
        t.mob.body.data.set("interested", Value::bool(true));
        let n = t.int(40) as i64;
        self.time = self.adjusted(40 + n);
    }

    fn stop(&mut self, t: &mut Turn) {
        t.mob.body.data.set("interested", Value::bool(false));
        self.player = None;
    }

    fn tick(&mut self, t: &mut Turn) {
        if let Some(player) = t.entity(self.player.as_ref()) {
            let pitch = t.max_pitch();
            t.look_at([player.x(), player.eye_y(), player.z()], 10.0, pitch);
        }
        self.time -= 1;
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Wolf.Beg"
    }
}
