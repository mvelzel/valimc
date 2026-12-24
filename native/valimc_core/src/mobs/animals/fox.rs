//! A fox (vanilla's `Fox`, VMC-043i), red or snow by its biome. By day it
//! sleeps where the sky does not see it, by night it wanders; it stalks
//! chickens and rabbits, crouches and pounces on them (head first into the
//! snow now and then), and runs from players it does not trust, from wolves
//! and polar bears. It carries an item in its mouth, eats food after a
//! while, and picks berries. A fox bred by a player trusts them, and
//! defends whom it trusts.
//!
//! What it does is flags of its data, which the client reads; whether it
//! sits, sleeps or crouches is saved with its variant and whom it trusts.
//! Its sleep is `asleep`: `sleeping` is a villager's bed. `Wits` is what
//! only it knows.

use super::{age, item_near, take, toss, Animal, Eating, Species};
use crate::mobs::ai::consume;
use crate::mobs::ai::control::look;
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f, reduced};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::melee_attack::strike;
use crate::mobs::ai::goals::move_to_block::{BlockOptions, BlockTest, MoveToBlock};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::sun;
use crate::mobs::ai::goals::target::{follow, TargetFields, TargetOptions};
use crate::mobs::ai::goals::{
    exempt, tame, AvoidEntity, Breed, ClimbPowderSnow, EntityTest, Float, FollowParent,
    LeapAtTarget, LookAtPlayer, MeleeAttack, MobTypes, NearestAttackableTarget, Panic,
    RandomStroll, StrollThroughVillage, TargetKind, TargetTest,
};
use crate::mobs::ai::hooks::Tag;
use crate::mobs::ai::selector::Entry;
use crate::mobs::ai::turn::{Eyes, Kinds, Seen, Targeting, Turn};
use crate::mobs::ai::{navigation, pois, random_pos, spawn, Extra, Opaque};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{KindMotion, NavSpec, Registered, Registration};
use crate::mobs::level::{Level, REPLACEABLE};
use crate::mobs::living::{items, mob as living_mob};
use crate::mobs::model::{Body, FamilyData, MotionSet, Slot};
use crate::mobs::sensing::{inflate, intersects, Entity, Ref, SensedItem, Uuid};
use crate::mobs::term::{Atom, Value, NIL};

pub const RED: &str = "red";
pub const SNOW: &str = "snow";
/// Its flags, by the client's bit.
const FLAGS: [(&str, i64); 7] = [
    ("sitting", 1),
    ("crouching", 4),
    ("interested", 8),
    ("pouncing", 16),
    ("asleep", 32),
    ("faceplanted", 64),
    ("defending", 128),
];
/// How fully it crouches, by a fifth of a block's worth a tick.
const CROUCHED: f32 = 5.0;
/// On a newborn's data until its first tick, and in no save.
const BRED: &str = "bred";
/// `WAIT_TIME_BEFORE_SLEEP`, halved.
const NAP: i32 = 70;

/// A fox's own fields of its mind.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Wits {
    /// `ticksSinceEaten`.
    hungry: i64,
    /// `crouchAmount`.
    crouch: f32,
    /// How long it still waits before it may sleep (`SleepGoal.countdown`):
    /// None until it is first asked, which draws it as the goal's
    /// constructor does.
    nap: Option<i32>,
    /// Born since it was last loaded: only a spawned or loaded one was given
    /// its prey (`setTargetGoals`).
    bred: bool,
}

fn wits(t: &Turn) -> Wits {
    t.mind.own.family::<Wits>().copied().unwrap_or_default()
}

fn change(t: &mut Turn, f: impl FnOnce(&mut Wits)) {
    if t.mind.own.family::<Wits>().is_none() {
        t.mind.own.family = Some(Box::new(Wits::default()));
    }
    if let Some(w) = t.mind.own.family_mut::<Wits>() {
        f(w);
    }
}

/// Fox `mob` waits ten more tries before it may sleep (a scene's: its first
/// wait is drawn from no stream of vanilla's).
pub fn rest(mob: &mut crate::mobs::model::NativeMob) {
    let mind = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut());
    let Some(own) = mind.map(|s| &mut s.own) else {
        return;
    };
    let mut wits = own.family::<Wits>().copied().unwrap_or_default();
    wits.nap = Some(10);
    own.family = Some(Box::new(wits));
}

fn is(t: &Turn, key: &str) -> bool {
    super::tamable::flag(t.data(), key)
}

fn put(t: &mut Turn, key: &str, on: bool) {
    t.mob.body.data.set(key, Value::bool(on));
}

/// `clearStates`: all but pouncing.
fn clear(data: &mut FamilyData) {
    for (key, _) in FLAGS {
        if key != "pouncing" {
            data.set(key, Value::bool(false));
        }
    }
}

/// `clearStates` of a fox's partner.
#[derive(Clone, Debug, PartialEq)]
struct Clear;

/// `canMove`.
fn can_move(data: &FamilyData) -> bool {
    !["asleep", "sitting", "faceplanted"]
        .iter()
        .any(|key| super::tamable::flag(data, key))
}

/// `getTrustedEntities`: up to two.
pub fn trusted(data: &FamilyData) -> Vec<Uuid> {
    let list = data.get("trusted").and_then(Value::as_list);
    list.unwrap_or_default()
        .iter()
        .filter_map(|v| v.as_binary()?.try_into().ok())
        .collect()
}

fn variant(data: &FamilyData) -> &'static str {
    match data.get("variant").and_then(Value::as_binary) {
        Some(b"snow") => SNOW,
        _ => RED,
    }
}

fn text(s: &str) -> Value {
    Value::Binary(s.as_bytes().to_vec())
}

fn mouth<'t>(t: &'t Turn<'_, '_>) -> Option<&'t Value> {
    t.mob.body.mob.equipment.get(Slot::Mainhand)
}

/// Its velocity as its goals read it (`aiStep` stops what barely moves).
fn moving(t: &Turn) -> [f64; 3] {
    t.velocity().map(|v| if v.abs() < 0.003 { 0.0 } else { v })
}

fn living_target(t: &mut Turn) -> Option<Seen> {
    t.target().filter(|target| target.alive)
}

/// `isPathClear`: only what it can push through on the way to `target`, one
/// to three blocks up, at six steps.
fn path_clear(t: &Turn, target: &Seen) -> bool {
    let (dx, dz) = (target.x() - t.x(), target.z() - t.z());
    let slope = dz / dx;
    (0..6).all(|i| {
        let share = f(f64::from(i) / 6.0);
        let (x, z) = if slope == 0.0 {
            (dx * share, 0.0)
        } else {
            (dz * share / slope, dz * share)
        };
        (1..4).all(|up| {
            let cell = fmath::block([t.x() + x, t.y() + f64::from(up), t.z() + z]);
            let state = t.level.block(cell);
            state.is_none_or(|s| t.level.state_flag(s, REPLACEABLE))
        })
    })
}

/// `hasShelter`: at the top of its box the sky does not see it, and it
/// would walk there.
fn sheltered(t: &mut Turn) -> bool {
    let [x, _, z] = t.pos();
    let at = fmath::block([x, t.bbox().max[1], z]);
    !t.level.sees_sky(at) && random_pos::walk_value(t, at) >= 0.0
}

fn look_at(t: &mut Turn, target: &Seen, y_max: f64, x_max: f64) {
    t.look_at([target.x(), target.eye_y(), target.z()], y_max, x_max);
}

/// `setLookAt(target, getMaxHeadYRot(), getMaxHeadXRot())`.
fn watch(t: &mut Turn, target: &Seen) {
    let (y_max, x_max) = (t.facts.max_head_y_rot, t.max_pitch());
    look_at(t, target, y_max, x_max);
}

pub struct Fox {
    type_id: u16,
    wolf: u16,
    polar_bear: u16,
    turtle: u16,
    /// Chickens and rabbits: its prey, which it stalks.
    prey: Vec<u16>,
    fish: Vec<u16>,
    /// The tamable animals, which alert it while wild.
    tamable: Vec<u16>,
    eat: i32,
    berries: Berries,
}

impl Fox {
    pub fn new(facts: &MobFacts) -> Result<Fox, String> {
        let entity = |n: &str| facts.entities.id(n).ok_or_else(|| format!("no {n}"));
        let item = |n: &str| super::item(facts, n).ok_or_else(|| format!("no {n}"));
        let block = |n: &str| facts.blocks.id(n).ok_or_else(|| format!("no {n}"));
        let types = |names: &[&str]| -> Result<Vec<u16>, String> {
            names.iter().map(|n| entity(n)).collect()
        };
        Ok(Fox {
            type_id: entity("minecraft:fox")?,
            wolf: entity("minecraft:wolf")?,
            polar_bear: entity("minecraft:polar_bear")?,
            turtle: entity("minecraft:turtle")?,
            prey: types(&["minecraft:chicken", "minecraft:rabbit"])?,
            fish: types(&[
                "minecraft:cod",
                "minecraft:salmon",
                "minecraft:tropical_fish",
            ])?,
            tamable: types(&["minecraft:wolf", "minecraft:cat", "minecraft:parrot"])?,
            eat: facts
                .sounds
                .id("minecraft:entity.fox.eat")
                .ok_or("no fox.eat")?,
            berries: Berries {
                bush: block("minecraft:sweet_berry_bush")?,
                vines: [
                    block("minecraft:cave_vines")?,
                    block("minecraft:cave_vines_plant")?,
                ],
                item: item("minecraft:sweet_berries")?,
            },
        })
    }

    /// `setTargetGoals`: what it hunts beyond whom it defends, prey first
    /// for a red one, fish for a snow one.
    fn hunts(&self, t: &mut Turn) {
        let hunt = |priority: i32, types: &[u16], interval: i64, selector: Option<TargetTest>| {
            let goal = NearestAttackableTarget::new(
                TargetKind::Mob,
                Some(MobTypes::Types(types.to_vec())),
                false,
                TargetOptions {
                    selector,
                    interval,
                    ..TargetOptions::default()
                },
            );
            Entry {
                priority,
                flags: TARGET,
                running: false,
                goal: Some(Box::new(goal)),
            }
        };
        let land = |priority: i32| hunt(priority, &self.prey, 10, None);
        let turtle = |priority: i32| {
            let on_land = Some(TargetTest::BabyOnLand);
            hunt(priority, &[self.turtle], 10, on_land)
        };
        let fish = |priority: i32| hunt(priority, &self.fish, 20, None);
        let own = if variant(t.data()) == RED {
            [land(4), turtle(4), fish(6)]
        } else {
            [fish(4), land(6), turtle(6)]
        };
        t.mind.targets.entries.extend(own);
    }

    /// What it eats of its mouth, or shows that it will.
    fn nibble(&self, t: &mut Turn) {
        let hungry = wits(t).hungry + 1;
        change(t, |w| w.hungry = hungry);
        let facts = t.level.facts;
        let food = mouth(t).filter(|s| consume::edible(facts, s)).cloned();
        let Some(food) = food else { return };
        if t.target().is_some() || !t.on_ground() || is(t, "asleep") {
            return;
        }
        if hungry > 600 {
            consume::eat(t, Slot::Mainhand, &food);
            change(t, |w| w.hungry = 0);
        } else if hungry > 560 && t.float() < f(0.1) {
            t.play("minecraft:entity.fox.eat", 1.0, 1.0);
            t.effect(Effect::Event(45));
        }
    }
}

/// What `finalizeSpawn` may put in its mouth, one time in five.
fn equip(t: &mut Turn) {
    if spawn::level_float(t) >= f(0.2) {
        return;
    }
    let odds = spawn::level_float(t);
    let find = if odds < f(0.05) {
        "minecraft:emerald"
    } else if odds < f(0.2) {
        "minecraft:egg"
    } else if odds < f(0.4) {
        if spawn::level_boolean(t) {
            "minecraft:rabbit_foot"
        } else {
            "minecraft:rabbit_hide"
        }
    } else if odds < f(0.6) {
        "minecraft:wheat"
    } else if odds < f(0.8) {
        "minecraft:leather"
    } else {
        "minecraft:feather"
    };
    let stack = super::item(t.level.facts, find).map(|item| items::new_stack(item, 1, None));
    t.mob.body.mob.equipment.set(Slot::Mainhand, stack);
}

/// `finalizeSpawn` with its group's variant (`shared`, its leader's) and
/// how many came before it: a baby from the third on.
pub fn pack(t: &mut Turn, reason: &Atom, shared: &mut Option<Value>, before: i32) {
    let name = match shared {
        Some(Value::Binary(name)) if name == b"snow" => SNOW,
        Some(_) => RED,
        None => {
            let biome = Some(t.level.biome(t.block()));
            let facts = t.level.facts;
            if facts.biome_in(biome, "minecraft:spawns_snow_foxes") {
                SNOW
            } else {
                RED
            }
        }
    };
    *shared = Some(text(name));
    t.mob.body.data.set("variant", text(name));
    if before >= 2 {
        t.mob.body.data.set("age", Value::Int(-24_000));
    }
    equip(t);
    spawn::mob(t, reason);
}

/// The bushes and vines it eats from.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Berries {
    bush: u16,
    vines: [u16; 2],
    /// Sweet berries.
    item: i32,
}

impl Berries {
    /// `isValidTarget`: a bush with two berries or more, a vine with one.
    fn on(&self, level: &Level, cell: [i32; 3]) -> bool {
        let Some(state) = level.block(cell) else {
            return false;
        };
        let blocks = &level.facts.blocks;
        match blocks.block_id(state) {
            Some(b) if b == self.bush => {
                matches!(blocks.property(state, "age"), Some("2" | "3"))
            }
            Some(b) if self.vines.contains(&b) => blocks.property(state, "berries") == Some("true"),
            _ => false,
        }
    }

    /// `onReachedTarget`.
    fn pick(&self, t: &mut Turn, cell: [i32; 3]) {
        let Some(state) = t.level.block(cell).filter(|_| t.level.rules.mob_griefing) else {
            return;
        };
        if t.level.facts.blocks.block_id(state) == Some(self.bush) {
            self.pick_sweet(t, cell, state);
        } else if self.on(t.level, cell) {
            t.effect(Effect::PickBerries { cell, state });
        }
    }

    /// `pickSweetBerries`: one into an empty mouth, the rest beside the
    /// bush, which goes back to its first berries.
    fn pick_sweet(&self, t: &mut Turn, cell: [i32; 3], state: u16) {
        let blocks = {
            let facts = t.level.facts;
            &facts.blocks
        };
        let ripe = blocks.property(state, "age") == Some("3");
        let mut count = 1 + spawn::level_int(t, 2) + i32::from(ripe);
        if mouth(t).is_none() {
            let berry = items::new_stack(self.item, 1, None);
            let equipment = &mut t.mob.body.mob.equipment;
            equipment.set(Slot::Mainhand, Some(berry));
            count -= 1;
        }
        if count > 0 {
            let mut aside = |c: i32| f64::from(c) + 0.5 + spawn::level_double(t) * 0.5 - 0.25;
            let at = [aside(cell[0]), aside(cell[1]) - 0.125, aside(cell[2])];
            if t.level.rules.block_drops {
                toss(t, items::new_stack(self.item, count, None), at, 10);
            }
        }
        t.play("minecraft:block.sweet_berry_bush.pick_berries", 1.0, 1.0);
        if let Some(state) = blocks.with_property(state, "age", "1") {
            t.effect(Effect::PickBerries { cell, state });
        }
    }
}

impl Species for Fox {
    const TYPE: &'static str = "minecraft:fox";
    const MODULE: &'static str = "Valimc.Entity.Animals.Fox";

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        let flee = |select: EntityTest, distance: f64| {
            Registration::new(
                4,
                "AvoidEntityGoal",
                MOVE,
                Flee(AvoidEntity::new(select, distance, 1.6, 1.4)),
            )
        };
        let wary = Wary {
            prey: self.prey.clone(),
            fox: self.type_id,
            tamable: self.tamable.clone(),
        };
        Registered {
            goals: vec![
                Registration::new(0, "FoxFloatGoal", JUMP, FoxFloat(Float::new())),
                Registration::new(
                    0,
                    "ClimbOnTopOfPowderSnowGoal",
                    JUMP,
                    ClimbPowderSnow::new(),
                ),
                Registration::new(
                    1,
                    "FaceplantGoal",
                    MOVE | LOOK | JUMP,
                    Faceplant { countdown: 0 },
                ),
                Registration::new(2, "FoxPanicGoal", MOVE, FoxPanic(Panic::new(2.2, None))),
                Registration::new(
                    3,
                    "FoxBreedGoal",
                    MOVE | LOOK,
                    Court(Breed::new(1.0, None, None)),
                ),
                flee(EntityTest::LoudPlayers, 16.0),
                flee(EntityTest::Wild(vec![self.wolf]), 8.0),
                flee(EntityTest::Mobs(vec![self.polar_bear]), 8.0),
                Registration::new(
                    5,
                    "StalkPreyGoal",
                    MOVE | LOOK,
                    Stalk {
                        prey: self.prey.clone(),
                    },
                ),
                Registration::new(6, "FoxPounceGoal", MOVE | JUMP, Pounce { leapt: false }),
                Registration::new(
                    6,
                    "SeekShelterGoal",
                    MOVE,
                    SeekShelter {
                        interval: reduced(100),
                        wanted: None,
                    },
                ),
                Registration::new(
                    7,
                    "FoxMeleeAttackGoal",
                    MOVE | LOOK,
                    Bite(MeleeAttack::new(f(1.2), true, false)),
                ),
                Registration::new(7, "SleepGoal", MOVE | LOOK | JUMP, Nap(wary.clone())),
                Registration::new(8, "FoxFollowParentGoal", 0, Trail(FollowParent::new(1.25))),
                Registration::new(
                    9,
                    "FoxStrollThroughVillageGoal",
                    MOVE,
                    Prowl(StrollThroughVillage::new(200)),
                ),
                Registration::new(
                    10,
                    "FoxEatBerriesGoal",
                    MOVE | JUMP,
                    EatBerries {
                        walk: MoveToBlock::new(
                            f(1.2),
                            12,
                            BlockTest::Family(0),
                            BlockOptions {
                                accepted: 2.0,
                                recalculate: 100,
                                ..BlockOptions::default()
                            },
                        ),
                        berries: self.berries,
                        waited: 0,
                    },
                ),
                Registration::new(10, "LeapAtTargetGoal", MOVE | JUMP, LeapAtTarget::new(0.4)),
                Registration::new(
                    11,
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
                Registration::new(11, "FoxSearchForItemsGoal", MOVE, SearchForItems),
                Registration::new(
                    12,
                    "FoxLookAtPlayerGoal",
                    LOOK,
                    Glance(LookAtPlayer::new(24.0, 0.02, false, None)),
                ),
                Registration::new(
                    13,
                    "PerchAndSearchGoal",
                    MOVE | LOOK,
                    Perch {
                        wary,
                        to: [0.0; 2],
                        time: 0,
                        looks: 0,
                    },
                ),
            ],
            targets: vec![Registration::new(
                3,
                "DefendTrustedTargetGoal",
                TARGET,
                Defend {
                    fields: TargetFields::new(false),
                    found: None,
                    of: None,
                    timestamp: 0,
                },
            )],
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let mut data = vec![
            (Atom::from_static("variant"), text(RED)),
            (Atom::from_static("trusted"), Value::List(Vec::new())),
            (Atom::from_static(BRED), Value::bool(false)),
        ];
        data.extend(FLAGS.map(|(key, _)| (Atom::from_static(key), Value::bool(false))));
        data
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let flags = FLAGS
            .iter()
            .filter(|(key, _)| super::tamable::flag(data, key))
            .map(|(_, bit)| bit)
            .sum::<i64>();
        let trusted = trusted(data);
        let whom = |i: usize| {
            let uuid = trusted.get(i);
            uuid.map_or(NIL, |u: &Uuid| Value::Binary(u.to_vec()))
        };
        let key = Atom::from_static;
        vec![
            (
                key("fox_type"),
                Value::Int(i64::from(variant(data) == SNOW)),
                Value::Int(0),
            ),
            (key("fox_flags"), Value::Int(flags), Value::Int(0)),
            (key("fox_trusted_0"), whom(0), NIL),
            (key("fox_trusted_1"), whom(1), NIL),
        ]
    }

    fn properties(&self, data: &FamilyData) -> Vec<(String, String)> {
        vec![("fox/variant".into(), variant(data).into())]
    }

    /// A kit's variant is either parent's; it trusts whoever made its
    /// parents fall in love.
    fn offspring(
        &self,
        _a: &Animal<Self>,
        t: &mut Turn,
        partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        let own = t.boolean();
        let kin = variant(if own { t.data() } else { partner });
        let mut trusted = Vec::new();
        for cause in [t.data().love_cause(), partner.love_cause()] {
            if let Some(player @ Value::Binary(_)) = cause {
                if !trusted.contains(player) {
                    trusted.push(player.clone());
                }
            }
        }
        vec![
            (Atom::from_static("variant"), text(kin)),
            (Atom::from_static("trusted"), Value::List(trusted)),
            (Atom::from_static(BRED), Value::bool(true)),
        ]
    }

    // Its egg makes a kit of its own variant, which trusts the player who
    // used it (its owner's to say).
    fn egg_offspring(&self, _a: &Animal<Self>, t: &mut Turn) -> Vec<(Atom, Value)> {
        t.boolean();
        vec![(Atom::from_static("variant"), text(variant(t.data())))]
    }

    fn finalize(&self, _a: &Animal<Self>, t: &mut Turn, reason: &Atom) {
        pack(t, reason, &mut None, 0);
    }

    fn navigation(&self) -> NavSpec {
        NavSpec {
            required_length: Some(32),
            ..NavSpec::default()
        }
    }

    /// Berry bushes neither slow nor prick it.
    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            unpricked: true,
            ..KindMotion::default()
        }
    }

    fn eat_sound(&self, _data: &FamilyData) -> Option<Eating> {
        Some(Eating::Plain(self.eat))
    }

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        if t.mind.own.family.is_none() {
            let bred = is(t, BRED);
            t.mind.own.family = Some(Box::new(Wits {
                bred,
                ..Wits::default()
            }));
            if bred {
                put(t, BRED, false);
            }
            for key in ["interested", "pouncing", "faceplanted", "defending"] {
                put(t, key, false);
            }
        }
        if t.mind.targets.entries.len() == 1 && !wits(t).bred {
            self.hunts(t);
        }
    }

    /// `aiStep` before its super.
    fn before_ai(&self, _a: &Animal<Self>, t: &mut Turn) {
        if !living_mob::alive(&t.mob.body.mob) {
            return;
        }
        if !t.mob.body.mob.no_ai {
            self.nibble(t);
            if living_target(t).is_none() {
                put(t, "crouching", false);
                put(t, "interested", false);
            }
        }
        if is(t, "asleep") {
            let motion = &mut t.mob.body.mob.motion;
            motion.jump = false;
            motion.strafe = 0.0;
            motion.forward = 0.0;
        }
    }

    /// `aiStep` after its super.
    fn settle(&self, _a: &Animal<Self>, t: &mut Turn) {
        if is(t, "defending") && t.float() < f(0.05) {
            t.play("minecraft:entity.fox.aggro", 1.0, 1.0);
        }
    }

    /// `Fox.tick` after its super.
    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        if is(t, "asleep") {
            t.mob.body.pitch = 0.0;
        }
        if !t.mob.body.mob.no_ai {
            let water = t.in_water();
            if water || t.level.thundering || t.target().is_some() {
                put(t, "asleep", false);
            }
            if water || is(t, "asleep") {
                put(t, "sitting", false);
            }
            if is(t, "faceplanted") && spawn::level_float(t) < f(0.2) {
                let cell = t.block();
                let data = i32::from(t.level.block(cell).unwrap_or(0));
                t.effect(Effect::LevelEvent {
                    cell,
                    kind: 2001,
                    data,
                });
            }
        }
        let crouching = is(t, "crouching");
        change(t, |w| {
            w.crouch = if crouching {
                (w.crouch + 0.2).min(CROUCHED)
            } else {
                0.0
            }
        });
    }

    /// `FoxLookControl`: still while asleep; its pitch stays where a crouch
    /// or a pounce put it.
    fn look_control(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        if !is(t, "asleep") {
            let level = !["pouncing", "crouching", "interested", "faceplanted"]
                .iter()
                .any(|key| is(t, key));
            look::look(t, level);
        }
        true
    }

    /// `FoxMoveControl`.
    fn move_control(&self, _a: &Animal<Self>, t: &mut Turn) {
        if !can_move(t.data()) {
            t.mob.body.mob.motion.set = Some(MotionSet::Hold);
        }
    }

    /// `setTarget`: with its target gone it defends nobody.
    fn set_target(&self, t: &mut Turn, target: Option<Ref>) -> bool {
        if target.is_none() && is(t, "defending") {
            put(t, "defending", false);
        }
        false
    }

    /// `FoxEatBerriesGoal.isValidTarget`.
    fn block(
        &self,
        _a: &Animal<Self>,
        t: &mut Turn,
        _tag: Tag,
        cell: [i32; 3],
        _goal: &mut MoveToBlock,
    ) -> bool {
        self.berries.on(t.level, cell)
    }

    fn data_change(&self, data: &mut FamilyData, change: &dyn Opaque) {
        if change.as_any().is::<Clear>() {
            clear(data);
        }
    }

    fn loots(&self) -> bool {
        true
    }

    fn wants(&self, t: &Turn, item: i32) -> bool {
        holds(t, &items::new_stack(item, 1, None))
    }

    /// `pickUpItem`: one of it into its mouth, the rest left there; what it
    /// held it spits out.
    fn pick_up(&self, t: &mut Turn, item: &SensedItem) -> bool {
        let stack = items::new_stack(item.item, item.count, item.components.clone());
        if !holds(t, &stack) {
            return true;
        }
        if item.count > 1 {
            let at = t.pos();
            toss(t, items::with_count(&stack, item.count - 1), at, 0);
        }
        if let Some(old) = mouth(t).cloned() {
            let look = fmath::view_vector(t.pitch(), t.yaw());
            let at = [t.x() + look[0], t.y() + 1.0, t.z() + look[2]];
            t.play("minecraft:entity.fox.spit", 1.0, 1.0);
            toss(t, old, at, 40);
        }
        take(t, item, 1);
        change(t, |w| w.hungry = 0);
        true
    }

    /// `dropAllDeathLoot`: what it carries always falls.
    fn lets_go(&self, body: &mut Body) -> Vec<Value> {
        let equipment = &mut body.mob.equipment;
        let held = equipment.get(Slot::Mainhand).cloned();
        equipment.set(Slot::Mainhand, None);
        held.into_iter().collect()
    }

    /// A screech carries twice as far; any other sound it makes is asked
    /// for anew, as `playAmbientSound` asks.
    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        if voice(t) == SCREECH {
            let base = if age(t.data()) < 0 { 1.5 } else { 1.0 };
            let pitch = f64::from(t.random.voice_pitch(base));
            t.play(SCREECH, 2.0, pitch);
            return Some(None);
        }
        let name = voice(t);
        Some(t.level.facts.sounds.id(name))
    }
}

const SCREECH: &str = "minecraft:entity.fox.screech";

/// `getAmbientSound`: asleep it snores, and by night with no player around
/// it screeches now and then.
fn voice(t: &mut Turn) -> &'static str {
    if is(t, "asleep") {
        return "minecraft:entity.fox.sleep";
    }
    if !t.level.bright && t.float() < f(0.1) {
        let b = inflate(&t.bbox(), 16.0, 16.0, 16.0);
        let players = &t.sensing.players;
        if !players
            .iter()
            .any(|p| intersects(&Entity::<Extra>::Player(p).bounding_box(), &b))
        {
            return SCREECH;
        }
    }
    "minecraft:entity.fox.ambient"
}

/// `canHoldItem`: anything into an empty mouth; food in place of what is
/// none.
fn holds(t: &Turn, stack: &Value) -> bool {
    let facts = t.level.facts;
    match mouth(t) {
        None => true,
        Some(held) => {
            wits(t).hungry > 0 && consume::edible(facts, stack) && !consume::edible(facts, held)
        }
    }
}

// ## What alerts it

/// `FoxBehaviorGoal.alertable`: something living within twelve blocks and
/// six up or down that would keep it awake.
#[derive(Clone, Debug, PartialEq)]
struct Wary {
    prey: Vec<u16>,
    fox: u16,
    tamable: Vec<u16>,
}

impl Wary {
    fn alerted(&self, t: &mut Turn) -> bool {
        let trusted = trusted(t.data());
        let alerts = |level: &Level, _eyes: &Eyes, e: Entity<'_, Extra>| match e {
            Entity::Player(p) => {
                !exempt(e.mode()) && !trusted.contains(&p.uuid) && !p.sleep.asleep && !p.crouching
            }
            Entity::Mob(m) if m.type_id == self.fox => false,
            Entity::Mob(m) if self.prey.contains(&m.type_id) => true,
            Entity::Mob(m) if level.facts.animal.monster(m.type_id) => true,
            Entity::Mob(m) if self.tamable.contains(&m.type_id) => !tame(m),
            Entity::Mob(m) => !trusted.contains(&m.uuid),
            _ => false,
        };
        let targeting = Targeting::new(true)
            .range(12.0)
            .sight(false)
            .select(&alerts);
        let b = inflate(&t.bbox(), 12.0, 6.0, 12.0);
        let players = |_: &Level, e: Entity<'_, Extra>| intersects(&e.bounding_box(), &b);
        let at = t.pos();
        t.nearest_living(players, Kinds::Any, &b, &targeting, at)
            .is_some()
    }
}

// ## Goals

/// `FoxFloatGoal`: it swims from a quarter of a block of water, and forgets
/// what it was at.
#[derive(Clone, Debug, PartialEq)]
struct FoxFloat(Float);

impl Goal for FoxFloat {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        t.mob.body.mob.motion.water > 0.25 || t.in_lava()
    }

    fn start(&mut self, t: &mut Turn) {
        clear(&mut t.mob.body.data);
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn floats(&self) -> bool {
        true
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Float"
    }
}

/// `FaceplantGoal`: head in the snow, it stays there two seconds.
#[derive(Clone, Debug, PartialEq)]
struct Faceplant {
    countdown: i64,
}

impl Goal for Faceplant {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        is(t, "faceplanted")
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.can_use(t) && self.countdown > 0
    }

    fn start(&mut self, _t: &mut Turn) {
        self.countdown = self.adjusted(40);
    }

    fn stop(&mut self, t: &mut Turn) {
        put(t, "faceplanted", false);
    }

    fn tick(&mut self, _t: &mut Turn) {
        self.countdown -= 1;
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Faceplant"
    }
}

/// `FoxPanicGoal`: never while it defends someone.
#[derive(Clone, Debug, PartialEq)]
struct FoxPanic(Panic);

impl Goal for FoxPanic {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !is(t, "defending") && self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn panics(&self) -> bool {
        true
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Panic"
    }
}

/// `FoxBreedGoal`: both leave what they were at.
#[derive(Clone, Debug, PartialEq)]
struct Court(Breed);

impl Goal for Court {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        clear(&mut t.mob.body.data);
        if let Some(partner) = self.0.partner {
            t.effect(Effect::Own {
                mob: partner.uuid,
                change: Box::new(Clear),
            });
        }
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Breed"
    }
}

/// Its `AvoidEntityGoal`s: never whom it trusts, nor while it defends them.
#[derive(Clone, Debug, PartialEq)]
struct Flee(AvoidEntity);

impl Goal for Flee {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if is(t, "defending") {
            return false;
        }
        self.0.except = trusted(t.data());
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Flee"
    }
}

/// `StalkPreyGoal`: it runs up to six blocks from its prey and crouches
/// there, if it sees a way to jump.
#[derive(Clone, Debug, PartialEq)]
struct Stalk {
    prey: Vec<u16>,
}

fn crouch(t: &mut Turn) {
    put(t, "interested", true);
    put(t, "crouching", true);
    navigation::stop(t);
}

impl Goal for Stalk {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if is(t, "asleep") {
            return false;
        }
        let Some(target) = living_target(t) else {
            return false;
        };
        target.type_id.is_some_and(|ty| self.prey.contains(&ty))
            && t.distance_sq(target.position) > 36.0
            && !is(t, "crouching")
            && !is(t, "interested")
            && !t.mob.body.mob.motion.jump
    }

    fn start(&mut self, t: &mut Turn) {
        put(t, "sitting", false);
        put(t, "faceplanted", false);
    }

    fn stop(&mut self, t: &mut Turn) {
        match t.target().filter(|target| path_clear(t, target)) {
            Some(target) => {
                crouch(t);
                watch(t, &target);
            }
            None => {
                put(t, "interested", false);
                put(t, "crouching", false);
            }
        }
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.target() else { return };
        watch(t, &target);
        if t.distance_sq(target.position) <= 36.0 {
            crouch(t);
        } else {
            navigation::move_to_entity(t, &target, 1.5, 1);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Stalk"
    }
}

/// `FoxPounceGoal`: fully crouched it leaps at its prey, its nose along its
/// flight, and bites as it lands, or lands on its nose in the snow.
#[derive(Clone, Debug, PartialEq)]
struct Pounce {
    /// `jumping`, only in the tick it leaps.
    leapt: bool,
}

impl Goal for Pounce {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if wits(t).crouch != CROUCHED {
            return false;
        }
        let Some(target) = living_target(t) else {
            return false;
        };
        let clear = path_clear(t, &target);
        if !clear {
            navigation::path_to_entity(t, &target, 0);
            put(t, "crouching", false);
            put(t, "interested", false);
        }
        clear
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        if living_target(t).is_none() {
            return false;
        }
        let vy = moving(t)[1];
        let landed = vy * vy < f(0.05) && t.pitch().abs() < 15.0 && t.on_ground();
        !landed && !is(t, "faceplanted")
    }

    fn interruptable(&self) -> bool {
        false
    }

    fn start(&mut self, t: &mut Turn) {
        self.leapt = true;
        put(t, "pouncing", true);
        put(t, "interested", false);
        if let Some(target) = t.target() {
            look_at(t, &target, 60.0, 30.0);
            let (at, to) = (t.pos(), target.position);
            let [ux, _, uz] = fmath::normalize([0, 1, 2].map(|i| to[i] - at[i]));
            let [x, y, z] = moving(t);
            t.mob.body.velocity = [x + ux * 0.8, y + 0.9, z + uz * 0.8];
        }
        navigation::stop(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        for key in ["crouching", "interested", "pouncing"] {
            put(t, key, false);
        }
        change(t, |w| w.crouch = 0.0);
    }

    fn tick(&mut self, t: &mut Turn) {
        let leapt = std::mem::take(&mut self.leapt);
        let target = t.target();
        if let Some(target) = &target {
            look_at(t, target, 60.0, 30.0);
        }
        let [x, y, z] = moving(t);
        if !is(t, "faceplanted") {
            if y * y < f(0.03) && t.pitch() != 0.0 {
                t.mob.body.pitch = fmath::rot_lerp(f(0.2), t.pitch(), 0.0);
            } else {
                let across = (x * x + z * z).sqrt();
                let up = y * if leapt && y > 0.0 { 6.5 } else { 1.0 };
                let length = (across * across + up * up).sqrt();
                if length > f(1.0e-5) {
                    let angle = (across / length).acos() * f(180.0 / f(std::f64::consts::PI));
                    t.mob.body.pitch = f(if up > 0.0 { -angle } else { angle });
                }
            }
        }
        match target {
            Some(target) if f(t.distance_sq(target.position).sqrt()) <= 2.0 => strike(t, &target),
            _ => {
                let state = t.level.block(t.block());
                let snow = state.is_some_and(|s| t.level.facts.blocks.is(s, "minecraft:snow"));
                if t.pitch() > 0.0 && t.on_ground() && y != 0.0 && snow {
                    t.mob.body.pitch = 60.0;
                    t.set_target(None);
                    put(t, "faceplanted", true);
                }
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Pounce"
    }
}

/// `SeekShelterGoal`: under the open sky by day, outside a village, or in a
/// thunderstorm, it looks for somewhere the sky does not see.
#[derive(Clone, Debug, PartialEq)]
struct SeekShelter {
    interval: i64,
    wanted: Option<[f64; 3]>,
}

impl Goal for SeekShelter {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if is(t, "asleep") || t.target().is_some() {
            return false;
        }
        let at = t.block();
        let storm = t.level.thundering && t.level.sees_sky(at);
        if !storm {
            if self.interval > 0 {
                self.interval -= 1;
                return false;
            }
            self.interval = 100;
            if !t.level.bright || !t.level.sees_sky(at) || pois::village(t.level, at) {
                return false;
            }
        }
        self.wanted = sun::hide(t);
        self.wanted.is_some()
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        !navigation::done(t)
    }

    fn start(&mut self, t: &mut Turn) {
        clear(&mut t.mob.body.data);
        if let Some(p) = self.wanted {
            navigation::move_to(t, p, 1.25);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.SeekShelter"
    }
}

/// `FoxMeleeAttackGoal`: it bites without a swing.
#[derive(Clone, Debug, PartialEq)]
struct Bite(MeleeAttack);

impl Goal for Bite {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !["sitting", "asleep", "crouching", "faceplanted"]
            .iter()
            .any(|key| is(t, key))
            && self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        put(t, "interested", false);
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.target() else { return };
        self.0.approach(t, &target);
        if self.0.ready(t, &target) {
            self.0.cool_down();
            strike(t, &target);
            t.play("minecraft:entity.fox.bite", 1.0, 1.0);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Bite"
    }
}

/// `SleepGoal`: standing still by day, under cover with nothing about, it
/// falls asleep after a while.
#[derive(Clone, Debug, PartialEq)]
struct Nap(Wary);

impl Nap {
    fn sleepy(&mut self, t: &mut Turn) -> bool {
        let countdown = match wits(t).nap {
            Some(n) => n,
            None => t.next_seed().rem_euclid(i64::from(NAP)) as i32,
        };
        change(t, |w| w.nap = Some((countdown - 1).max(0)));
        countdown <= 0
            && t.level.bright
            && sheltered(t)
            && !self.0.alerted(t)
            && !t.mob.body.mob.motion.powder_snow
    }
}

impl Goal for Nap {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let motion = &t.mob.body.mob.motion;
        if motion.strafe != 0.0 || motion.up != 0.0 || motion.forward != 0.0 {
            return false;
        }
        self.sleepy(t) || is(t, "asleep")
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.sleepy(t)
    }

    fn start(&mut self, t: &mut Turn) {
        for key in ["sitting", "crouching", "interested"] {
            put(t, key, false);
        }
        put(t, "asleep", true);
        navigation::stop(t);
        let at = t.pos();
        t.move_to(at, 0.0);
    }

    fn stop(&mut self, t: &mut Turn) {
        let countdown = t.int(NAP);
        change(t, |w| w.nap = Some(countdown));
        clear(&mut t.mob.body.data);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Sleep"
    }
}

/// `FoxFollowParentGoal`.
#[derive(Clone, Debug, PartialEq)]
struct Trail(FollowParent);

impl Goal for Trail {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !is(t, "defending") && self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        !is(t, "defending") && self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        clear(&mut t.mob.body.data);
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.FollowParent"
    }
}

/// `FoxStrollThroughVillageGoal`.
#[derive(Clone, Debug, PartialEq)]
struct Prowl(StrollThroughVillage);

fn idle(t: &mut Turn) -> bool {
    !is(t, "asleep") && !is(t, "sitting") && !is(t, "defending") && t.target().is_none()
}

impl Goal for Prowl {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t) && idle(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t) && idle(t)
    }

    fn start(&mut self, t: &mut Turn) {
        clear(&mut t.mob.body.data);
        self.0.start(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Prowl"
    }
}

/// `FoxEatBerriesGoal`: it walks to a bush or vine with berries, sniffing,
/// and picks them after two seconds.
#[derive(Clone, Debug, PartialEq)]
struct EatBerries {
    walk: MoveToBlock,
    berries: Berries,
    waited: i32,
}

impl Goal for EatBerries {
    fn every_tick(&self) -> bool {
        true
    }

    fn can_use(&mut self, t: &mut Turn) -> bool {
        !is(t, "asleep") && self.walk.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.walk.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.waited = 0;
        put(t, "sitting", false);
        self.walk.start(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        if self.walk.reached {
            if self.waited >= 40 {
                self.berries.pick(t, self.walk.cell);
            } else {
                self.waited += 1;
            }
        } else if t.float() < f(0.05) {
            t.play("minecraft:entity.fox.sniff", 1.0, 1.0);
        }
        self.walk.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.EatBerries"
    }
}

/// `FoxSearchForItemsGoal`: an empty mouth goes to what lies around.
#[derive(Clone, Debug, PartialEq)]
struct SearchForItems;

impl SearchForItems {
    fn go(t: &mut Turn) {
        if let Some(item) = item_near(t, 8.0, |_| true) {
            navigation::move_to_entity(t, &item, f(1.2), 1);
        }
    }
}

impl Goal for SearchForItems {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        mouth(t).is_none()
            && t.target().is_none()
            && t.mind.hurt_by.is_none()
            && can_move(t.data())
            && t.int(reduced(10) as i32) == 0
            && item_near(t, 8.0, |_| true).is_some()
    }

    fn start(&mut self, t: &mut Turn) {
        SearchForItems::go(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        if mouth(t).is_none() {
            SearchForItems::go(t);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.SearchForItems"
    }
}

/// `FoxLookAtPlayerGoal`.
#[derive(Clone, Debug, PartialEq)]
struct Glance(LookAtPlayer);

fn attentive(t: &Turn) -> bool {
    !is(t, "faceplanted") && !is(t, "interested")
}

impl Goal for Glance {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t) && attentive(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t) && attentive(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.LookAtPlayer"
    }
}

/// `PerchAndSearchGoal`: with nothing about it sits down and looks around,
/// two to four times.
#[derive(Clone, Debug, PartialEq)]
struct Perch {
    wary: Wary,
    to: [f64; 2],
    time: i64,
    looks: i32,
}

impl Perch {
    fn look_elsewhere(&mut self, t: &mut Turn) {
        let turn = std::f64::consts::PI * 2.0 * t.double();
        let (sin, cos) = fmath::java_sin_cos(turn);
        self.to = [cos, sin];
        let n = i64::from(t.int(20));
        self.time = self.adjusted(80 + n);
    }
}

impl Goal for Perch {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        t.mind.hurt_by.is_none()
            && t.float() < f(0.02)
            && !is(t, "asleep")
            && t.target().is_none()
            && navigation::done(t)
            && !self.wary.alerted(t)
            && !is(t, "pouncing")
            && !is(t, "crouching")
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        self.looks > 0
    }

    fn start(&mut self, t: &mut Turn) {
        self.look_elsewhere(t);
        self.looks = 2 + t.int(3);
        put(t, "sitting", true);
        navigation::stop(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        put(t, "sitting", false);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.time -= 1;
        if self.time <= 0 {
            self.looks -= 1;
            self.look_elsewhere(t);
        }
        let to = [t.x() + self.to[0], t.eye_y(), t.z() + self.to[1]];
        let (y_max, x_max) = (t.facts.max_head_y_rot, t.max_pitch());
        t.look_at(to, y_max, x_max);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Perch"
    }
}

/// `DefendTrustedTargetGoal`: whoever last hurt the first it trusts that is
/// here becomes its target, once per hurt.
#[derive(Clone, Debug, PartialEq)]
struct Defend {
    fields: TargetFields,
    found: Option<Ref>,
    of: Option<Uuid>,
    timestamp: i64,
}

fn hurt_by(t: &Turn, uuid: &Uuid) -> Option<(Ref, i64)> {
    let player = t.sensing.players.iter().find(|p| p.uuid == *uuid)?;
    player.fights.hurt_by
}

impl Goal for Defend {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if t.int(reduced(10) as i32) != 0 {
            return false;
        }
        let trusted = trusted(t.data());
        let here = trusted
            .iter()
            .find(|u| t.sensing.players.iter().any(|p| p.uuid == **u));
        self.of = here.copied();
        let Some((r, at)) = here.and_then(|u| hurt_by(t, u)) else {
            return false;
        };
        self.found = Some(r);
        if at == self.timestamp || trusted.contains(&r.uuid) {
            return false;
        }
        let targeting = Targeting::new(true).range(follow(t));
        if !t.test(&r, &targeting) {
            return false;
        }
        let Some(target) = t.entity(Some(&r)) else {
            return false;
        };
        random_pos::within_home(t, fmath::block(target.position))
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.fields.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        if let Some((_, at)) = self.of.and_then(|u| hurt_by(t, &u)) {
            self.timestamp = at;
        }
        t.play("minecraft:entity.fox.aggro", 1.0, 1.0);
        put(t, "defending", true);
        put(t, "asleep", false);
        self.fields.start();
        self.fields.target = self.found;
        t.set_target(self.found);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.fields.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Fox.Defend"
    }
}
