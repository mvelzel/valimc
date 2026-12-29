//! A cat (`Valimc.Entity.Animals.Cat`, vanilla's `Cat`), a stray: it creeps
//! toward a player holding cod or salmon (`CatTemptGoal`, now and then not
//! scared of that player), creeps and then sprints away from players
//! (`CatAvoidEntityGoal`), hunts rabbits and baby turtles
//! (`NonTameRandomTargetGoal`, `LeapAtTargetGoal`, `OcelotAttackGoal`),
//! strolls and looks about. Its variant is the spawn's (a swamp hut's are
//! black, some are black at full moon), its sounds its sound variant's. It
//! crouches while its move control creeps and sprints at a sprint's speed
//! (`customServerAiStep`); a stray being tempted begs for food.
//!
//! Fish tames it one time in three (VMC-043h, on the tame base). Tame, it
//! no longer minds players; its owner dyes its collar, heals it with fish
//! and tells it to sit. Left to itself it follows its owner, sits on
//! chests, lit furnaces and bed feet (`CatBlock`) and lies on beds; it lies
//! down beside its sleeping owner and may leave a gift as that player wakes
//! after a night (`RelaxOnOwner`).

use super::tamable::{self, FollowOwner, Hunt, SitWhenOrdered, flag};
use super::{Animal, Eating, Species, variants};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::move_to_block::{BlockOptions, BlockTest, MoveToBlock};
use crate::mobs::ai::goals::panic;
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    AvoidEntity, Breed, EntityTest, Float, ItemTest, LeapAtTarget, LookAtPlayer, MobTypes,
    NearestAttackableTarget, OcelotAttack, Panic, RandomStroll, TargetKind, TargetTest, Tempt,
};
use crate::mobs::ai::hooks::Tag;
use crate::mobs::ai::turn::{Eyes, Kinds, Seen, Turn};
use crate::mobs::ai::{Extra, leash, navigation, shapes, spawn, teleport};
use crate::mobs::combat::{SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Hand, InteractEvent, Interaction, Outcome};
use crate::mobs::kinds::{Registered, Registration};
use crate::mobs::level::Level;
use crate::mobs::model::{Body, Control, FamilyData, LeashHolder, Modifier, Number};
use crate::mobs::sensing::{Entity, Kind, Ref, SensedPlayer, Uuid};
use crate::mobs::term::{Atom, NIL, Value};
use crate::physics::Aabb;
use std::sync::Arc;

const VARIANTS: &str = "minecraft:cat_variant";
const SOUNDS: &str = "minecraft:cat_sound_variant";
const SPEED: &str = "minecraft:movement_speed";
/// `LivingEntity.SPEED_MODIFIER_SPRINTING`: 0.3F, `ADD_MULTIPLIED_TOTAL`.
const SPRINTING: &str = "minecraft:sprinting";

/// The block tests of `CatBlock`: what it lies on, what it sits on.
const LIE: Tag = 1;
const SIT: Tag = 2;

pub struct Cat {
    variants: variants::Variants,
    type_id: u16,
    rabbit: u16,
    turtle: u16,
    beds: Arc<Beds>,
}

/// What cats rest on, by block state.
#[derive(Debug)]
struct Beds {
    /// `cats_can_lie_on`.
    lie: Vec<bool>,
    /// `cats_can_sit_on` as `CatSitOnBlockGoal` takes them: no bed's head,
    /// only a lit furnace.
    sit: Vec<bool>,
    /// A chest, which must be closed.
    chest: (u16, u16),
}

impl Beds {
    fn new(facts: &MobFacts) -> Result<Beds, String> {
        let blocks = &facts.blocks;
        let states = blocks.state_blocks.len();
        let mut beds = Beds {
            lie: vec![false; states],
            sit: vec![false; states],
            chest: (0, 0),
        };
        for (id, block) in blocks.blocks.iter().enumerate() {
            let tag = |name: &str| facts.block_tag(id as u16, name);
            let (lie, sit) = (
                tag("minecraft:cats_can_lie_on"),
                tag("minecraft:cats_can_sit_on"),
            );
            let bed = tag("minecraft:beds");
            let furnace = block.name == "furnace";
            if block.name == "chest" {
                beds.chest = (block.first, block.last);
            }
            for state in block.first..=block.last {
                let is = |key: &str, value: &str| blocks.property(state, key) == Some(value);
                beds.lie[state as usize] = lie;
                beds.sit[state as usize] =
                    sit && !(bed && is("part", "head")) && (!furnace || is("lit", "true"));
            }
        }
        if beds.chest == (0, 0) {
            return Err("no chest".to_owned());
        }
        Ok(beds)
    }

    fn lies(&self, state: u16) -> bool {
        self.lie.get(state as usize).copied().unwrap_or(false)
    }
}

impl Cat {
    pub fn new(facts: &MobFacts) -> Result<Cat, String> {
        Ok(Cat {
            variants: variants::Variants::new(facts, "cat")?,
            type_id: facts.entities.id("minecraft:cat").ok_or("no cat")?,
            rabbit: facts.entities.id("minecraft:rabbit").ok_or("no rabbit")?,
            turtle: facts.entities.id("minecraft:turtle").ok_or("no turtle")?,
            beds: Arc::new(Beds::new(facts)?),
        })
    }

    fn id(&self, table: Option<i64>) -> Value {
        table.map_or(NIL, Value::Int)
    }

    // A mind made for a stored body starts sitting as ordered, and awake.
    fn restore(&self, t: &mut Turn) {
        if t.mind.own.family.is_some() {
            return;
        }
        t.mind.own.family = Some(Box::new(Rested));
        let ordered = tamable::ordered(t.data());
        let data = &mut t.mob.body.data;
        data.set("sitting", Value::bool(ordered));
        data.set("lying", Value::bool(false));
        data.set("relax", Value::bool(false));
    }

    /// `mobInteract` of a tame cat by its owner, before the shared part.
    fn tended(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let Some(id) = i.request.item_id() else {
            return Outcome::Pass;
        };
        let facts = i.rules.facts;
        let body = &mut i.mob.body;
        if facts.item_tag(id, "minecraft:cat_collar_dyes") {
            return match super::sheep::dye(facts, id).filter(|&d| d != collar(&body.data)) {
                Some(dye) => {
                    body.data.set("collar", Value::Int(dye));
                    body.mob.persistent = true;
                    let heard = InteractEvent::Sound {
                        sound: facts.sounds.id(super::sheep::DYE_SOUND).unwrap_or(0),
                        source: "player",
                        volume: 1.0,
                        pitch: 1.0,
                    };
                    tamable::done(Hand::Use(1), vec![heard])
                }
                None => Outcome::Pass,
            };
        }
        let hurt = body.mob.living.health.value < tamable::max_health(i.rules, self.type_id, body);
        if hurt && facts.animal.food(self.type_id, Some(id)) {
            tamable::feed(i.rules, self.type_id, body, id, 1.0, 1.0);
            let events = a.eating_sound(i);
            return tamable::done(a.fed(facts, id, i.request.infinite), events);
        }
        Outcome::Pass
    }

    /// `mobInteract` of a stray with its food: it takes one, and one time in
    /// three `tryToTame` tames it, told to sit; it stays either way.
    fn try_to_tame(&self, a: &Animal<Self>, i: &mut Interaction, player: Uuid) -> Outcome {
        let tamed = i.random().int(3) == 0;
        let body = &mut i.mob.body;
        if tamed {
            tamable::tamed(&mut body.data, player);
            tamable::order(&mut body.data, true);
        }
        body.mob.persistent = true;
        let mut events = vec![InteractEvent::Entity(if tamed { 7 } else { 6 })];
        events.extend(a.eating_sound(i));
        let item = i.request.item_id().unwrap_or(0);
        tamable::done(a.fed(i.rules.facts, item, i.request.infinite), events)
    }
}

// `LivingEntity.setSprinting`: its flag and the sprint speed modifier.
fn sprint(t: &mut Turn, on: bool) {
    let entry = t.mob.body.mob.attributes.entry(SPEED);
    entry.modifiers.retain(|m| m.id != SPRINTING);
    if on {
        entry.modifiers.push(Modifier {
            id: SPRINTING.to_owned(),
            amount: Number::Float(0.30000001192092896),
            operation: 2,
        });
    }
    t.mob.body.data.set("sprinting", Value::bool(on));
}

/// A cat's and an ocelot's `customServerAiStep`: crouching while its move
/// control creeps (speed 0.6), sprinting at 1.33, standing otherwise.
pub(super) fn creep(t: &mut Turn) {
    let (crouching, sprinting) = match t.mob.body.mob.motion.control {
        Control::MoveTo { speed: 0.6, .. } => (true, false),
        Control::MoveTo { speed: 1.33, .. } => (false, true),
        _ => (false, false),
    };
    sprint(t, sprinting);
    t.mob.body.data.set("crouching", Value::bool(crouching));
}

/// `Entity.baseTick`'s sprint particles: one sprinting out of water and not
/// crouching draws for one each tick.
pub(super) fn sprint_particles(t: &mut Turn) {
    let data = t.data();
    if flag(data, "sprinting") && !flag(data, "crouching") && !t.in_water() {
        t.sprint_particle();
    }
}

/// A mind that restored its cat's pose.
#[derive(Clone, Debug, PartialEq)]
struct Rested;

fn collar(data: &FamilyData) -> i64 {
    data.get("collar").and_then(Value::as_int).unwrap_or(14)
}

impl Species for Cat {
    const TYPE: &'static str = "minecraft:cat";
    const MODULE: &'static str = "Valimc.Entity.Animals.Cat";

    fn goals(&self, a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        let hunt = |prey: u16, selector: Option<TargetTest>| {
            Registration::new(
                1,
                "NonTameRandomTargetGoal",
                TARGET,
                Hunt(NearestAttackableTarget::new(
                    TargetKind::Mob,
                    Some(MobTypes::Types(vec![prey])),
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
                    Panic::tamable(1.5, panic::CAUSES),
                ),
                Registration::new(2, "SitWhenOrderedToGoal", MOVE | JUMP, SitWhenOrdered),
                Registration::new(
                    3,
                    "CatRelaxOnOwnerGoal",
                    0,
                    RelaxOnOwner {
                        beds: self.beds.clone(),
                        cat: self.type_id,
                        owner: None,
                        goal: [0; 3],
                        on_bed: 0,
                    },
                ),
                Registration::new(
                    4,
                    "CatTemptGoal",
                    MOVE | LOOK,
                    CatTempt {
                        tempt: Tempt::new(0.6, ItemTest::Food(a.type_id), true, 2.5),
                        selected: None,
                    },
                ),
                Registration::new(5, "CatLieOnBlockGoal", MOVE | JUMP, CatBlock::lie()),
                Registration::new(
                    6,
                    "FollowOwnerGoal",
                    MOVE | LOOK,
                    FollowOwner::new(1.0, 10.0, 5.0),
                ),
                Registration::new(7, "CatSitOnBlockGoal", MOVE | JUMP, CatBlock::sit()),
                Registration::new(8, "LeapAtTargetGoal", MOVE | JUMP, LeapAtTarget::new(0.3)),
                Registration::new(9, "OcelotAttackGoal", MOVE | LOOK, OcelotAttack::new()),
                Registration::new(10, "BreedGoal", MOVE | LOOK, Breed::new(0.8, None, None)),
                Registration::new(
                    11,
                    "WaterAvoidingRandomStrollGoal",
                    MOVE,
                    RandomStroll::new(
                        0.8,
                        StrollOptions {
                            water_avoiding: true,
                            probability: 1.0000001e-5,
                            ..StrollOptions::default()
                        },
                    ),
                ),
                Registration::new(
                    12,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(10.0, 0.02, false, None),
                ),
                // `reassessTameGoals`: a stray avoids players (added after
                // the rest).
                Registration::new(
                    4,
                    "CatAvoidEntityGoal",
                    MOVE,
                    CatAvoid(AvoidEntity::new(EntityTest::Players, 16.0, 0.8, 1.33)),
                ),
            ],
            targets: vec![
                hunt(self.rabbit, None),
                hunt(self.turtle, Some(TargetTest::BabyOnLand)),
            ],
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let text = |s: &str| Value::Binary(s.as_bytes().to_vec());
        let mut data = tamable::defaults();
        data.extend([
            (Atom::from_static("variant"), text("minecraft:black")),
            (
                Atom::from_static("sound_variant"),
                text("minecraft:classic"),
            ),
            (Atom::from_static("collar"), Value::Int(14)),
            (Atom::from_static("lying"), Value::bool(false)),
            (Atom::from_static("relax"), Value::bool(false)),
            (Atom::from_static("crouching"), Value::bool(false)),
            (Atom::from_static("sprinting"), Value::bool(false)),
        ]);
        data
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let v = &self.variants;
        let variant = variants::text(data, "variant").unwrap_or("minecraft:black");
        let sound = variants::text(data, "sound_variant").unwrap_or("minecraft:classic");
        let mut fields = tamable::fields(data);
        fields.extend([
            (
                Atom::from_static("cat_variant"),
                self.id(v.variant_id(variant)),
                self.id(v.variant_id("minecraft:black")),
            ),
            (
                Atom::from_static("cat_lying"),
                Value::bool(flag(data, "lying")),
                Value::bool(false),
            ),
            (
                Atom::from_static("cat_relax_state_one"),
                Value::bool(flag(data, "relax")),
                Value::bool(false),
            ),
            (
                Atom::from_static("cat_collar_color"),
                Value::Int(collar(data)),
                Value::Int(14),
            ),
            (
                Atom::from_static("cat_sound_variant"),
                self.id(v.sound_variant_id(sound)),
                self.id(v.sound_variant_id("minecraft:classic")),
            ),
        ]);
        fields
    }

    fn properties(&self, data: &FamilyData) -> Vec<(String, String)> {
        variants::properties("cat", data)
    }

    /// A child's variant is either parent's; a tame parent's is its owner's,
    /// its collar the parents' colours mixed.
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
        child
    }

    /// `canMate`: both tame.
    fn can_mate(&self, t: &Turn, partner: &Seen) -> bool {
        tamable::tame(t.data())
            && t.sensing
                .mob(&partner.uuid())
                .and_then(|m| m.extra.data.as_ref())
                .is_some_and(tamable::tame)
    }

    /// `canAttack`: never its owner.
    fn can_attack(&self, eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        !(target.kind() == Kind::Player && tamable::owner(eyes.data) == Some(target.uuid()))
    }

    fn ally(&self, level: &Level, eyes: &Eyes, target: &Uuid) -> bool {
        tamable::ally(level, eyes.data, target)
    }

    fn block(
        &self,
        _a: &Animal<Self>,
        t: &mut Turn,
        tag: Tag,
        [x, y, z]: [i32; 3],
        _goal: &mut MoveToBlock,
    ) -> bool {
        let Some(state) = t.level.block([x, y, z]) else {
            return false;
        };
        let wanted = if tag == LIE {
            &self.beds.lie
        } else {
            &self.beds.sit
        };
        let (first, last) = self.beds.chest;
        wanted.get(state as usize).copied().unwrap_or(false)
            && t.level.air([x, y + 1, z])
            && !(tag == SIT && (first..=last).contains(&state) && t.level.open.contains(&[x, y, z]))
    }

    /// `Cat.finalizeSpawn`: `Mob`'s part first, then the variant to spawn
    /// and a random sound variant, from the level's random.
    fn finalize(&self, _a: &Animal<Self>, t: &mut Turn, reason: &Atom) {
        crate::mobs::ai::spawn::mob(t, reason);
        let variant = variants::pick_variant(t, VARIANTS);
        let sound = variants::pick_random(t, SOUNDS);
        let data = &mut t.mob.body.data;
        if let Some(v) = variant {
            data.set("variant", Value::Binary(v.into_bytes()));
        }
        if let Some(s) = sound {
            data.set("sound_variant", Value::Binary(s.into_bytes()));
        }
    }

    fn server_ai_step(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        creep(t);
        true
    }

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        self.restore(t);
        sprint_particles(t);
    }

    /// `Cat.tick` after its super: a stray being tempted begs for food
    /// every 100 ticks; one lying down purrs every 5.
    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        if t.mind.tick % 100 == 0
            && !flag(t.data(), "tame")
            && t.mind.goals.runs::<CatTempt>()
            && let Some(id) = self.variants.sound(t.data(), "beg_for_food")
        {
            t.sound_id(id, 1.0, 1.0);
        }
        let resting = flag(t.data(), "lying") || flag(t.data(), "relax");
        if resting && t.mind.tick % 5 == 0 {
            let (a, b) = (t.random.float(), t.random.float());
            if let Some(id) = self.variants.sound(t.data(), "purr") {
                t.sound_id(id, f64::from(0.6f32 + 0.4f32 * (a - b)), 1.0);
            }
        }
    }

    /// `getAmbientSound`: a stray's meow; a tame one's, one time in four a
    /// purring one, and a purr in love.
    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        let which = if !tamable::tame(t.data()) {
            "stray_ambient"
        } else if t.data().in_love().unwrap_or(0) > 0 {
            "purr"
        } else if t.int(4) == 0 {
            "purreow"
        } else {
            "ambient"
        };
        Some(self.variants.sound(t.data(), which))
    }

    fn eat_sound(&self, data: &FamilyData) -> Option<Eating> {
        self.variants.sound(data, "eat").map(Eating::Plain)
    }

    fn sound(&self, _a: &Animal<Self>, body: &Body, which: SoundKind) -> Option<SoundRef> {
        self.variants.combat_sound(body, which)
    }

    /// `Cat.mobInteract` before the shared part.
    fn interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let player = i.request.player;
        let data = &i.mob.body.data;
        if tamable::tame(data) {
            return if tamable::owned_by(data, player) {
                self.tended(a, i)
            } else {
                Outcome::Pass
            };
        }
        let food = i.rules.facts.animal.food(a.type_id, i.request.item_id());
        match player {
            Some(player) if food => self.try_to_tame(a, i, player),
            _ => Outcome::Pass,
        }
    }

    /// Whom anyone but its owner fed stays.
    fn handled(&self, i: &mut Interaction) {
        let body = &mut i.mob.body;
        if !tamable::owned_by(&body.data, i.request.player) {
            body.mob.persistent = true;
        }
    }

    /// What nothing took: its owner's hand makes it sit, or stand up.
    fn use_item(&self, _a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let data = &mut i.mob.body.data;
        if !tamable::tame(data) || !tamable::owned_by(data, i.request.player) {
            return Outcome::Pass;
        }
        let sit = !tamable::ordered(data);
        tamable::order(data, sit);
        tamable::done(Hand::Keep, Vec::new())
    }
}

// ## Goals

/// `Cat.CatTemptGoal` (`Cat.Tempt`): `TemptGoal` (0.6, scared by a moving
/// player) for a stray. While tempted it now and then picks the player as
/// one it is not scared of (one update in `adjustedTickDelay(600)`) and
/// forgets it (one in `adjustedTickDelay(500)`).
#[derive(Clone, Debug, PartialEq)]
pub struct CatTempt {
    tempt: Tempt,
    selected: Option<Ref>,
}

impl Goal for CatTempt {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !flag(t.data(), "tame") && self.tempt.can_use(t)
    }

    /// `canScare`: not by the player it picked.
    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.tempt.scare = self.selected.is_none() || self.selected != self.tempt.player;
        let ok = self.tempt.can_continue(t);
        self.tempt.scare = true;
        ok && !flag(t.data(), "tame")
    }

    fn start(&mut self, t: &mut Turn) {
        self.tempt.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.tempt.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.tempt.tick(t);
        let picked = self.selected.is_none() && t.int(self.adjusted(600) as i32) == 0;
        if picked {
            self.selected = self.tempt.player;
        } else if t.int(self.adjusted(500) as i32) == 0 {
            self.selected = None;
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Cat.Tempt"
    }
}

/// `CatAvoidEntityGoal`: only a stray minds players.
#[derive(Clone, Debug, PartialEq)]
struct CatAvoid(AvoidEntity);

impl Goal for CatAvoid {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !tamable::tame(t.data()) && self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        !tamable::tame(t.data()) && self.0.can_continue(t)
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
        "Valimc.Entity.Animals.Cat.Avoid"
    }
}

/// `CatLieOnBlockGoal` and `CatSitOnBlockGoal`: a tame cat not told to sit
/// walks to a bed to lie on (looked for every 40 updates), or to a chest,
/// furnace or bed's foot to sit on.
#[derive(Clone, Debug, PartialEq)]
struct CatBlock {
    lie: bool,
    block: MoveToBlock,
}

impl CatBlock {
    fn lie() -> CatBlock {
        let options = BlockOptions {
            vertical: 6,
            vertical_start: -2,
            interval: Some(40),
            ..BlockOptions::default()
        };
        CatBlock {
            lie: true,
            block: MoveToBlock::new(1.1, 8, BlockTest::Family(LIE), options),
        }
    }

    fn sit() -> CatBlock {
        let options = BlockOptions::default();
        CatBlock {
            lie: false,
            block: MoveToBlock::new(0.8, 8, BlockTest::Family(SIT), options),
        }
    }
}

impl Goal for CatBlock {
    fn every_tick(&self) -> bool {
        true
    }

    fn can_use(&mut self, t: &mut Turn) -> bool {
        let data = t.data();
        tamable::tame(data)
            && !tamable::ordered(data)
            && !(self.lie && flag(data, "lying"))
            && self.block.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.block.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.block.start(t);
        t.mob.body.data.set("sitting", Value::bool(false));
    }

    fn stop(&mut self, t: &mut Turn) {
        let pose = if self.lie { "lying" } else { "sitting" };
        t.mob.body.data.set(pose, Value::bool(false));
    }

    fn tick(&mut self, t: &mut Turn) {
        self.block.tick(t);
        let there = self.block.reached;
        let data = &mut t.mob.body.data;
        data.set("sitting", Value::bool(there && !self.lie));
        if self.lie {
            data.set("lying", Value::bool(there));
        }
    }

    fn name(&self) -> &'static str {
        if self.lie {
            "Valimc.Entity.Animals.Cat.LieOnBlock"
        } else {
            "Valimc.Entity.Animals.Cat.SitOnBlock"
        }
    }
}

/// `CatRelaxOnOwnerGoal`: a tame cat within ten blocks of its owner asleep
/// in a bed walks to the bed's foot, unless another cat lies there, and
/// after a moment beside the player lies down. As the player wakes after a
/// night's sleep it may leave a gift nearby.
#[derive(Clone, Debug)]
struct RelaxOnOwner {
    beds: Arc<Beds>,
    cat: u16,
    owner: Option<Uuid>,
    goal: [i32; 3],
    on_bed: i64,
}

impl PartialEq for RelaxOnOwner {
    fn eq(&self, other: &Self) -> bool {
        (self.owner, self.goal, self.on_bed) == (other.owner, other.goal, other.on_bed)
    }
}

impl RelaxOnOwner {
    fn player<'a>(&self, t: &'a Turn) -> Option<&'a SensedPlayer> {
        let uuid = self.owner?;
        t.sensing.players.iter().find(|p| p.uuid == uuid)
    }

    // `spaceIsOccupied`.
    fn occupied(&self, t: &Turn) -> bool {
        let g = self.goal.map(f64::from);
        let b = Aabb::new(g.map(|v| v - 2.0), g.map(|v| v + 3.0));
        t.mobs_in(Kinds::Types(&[self.cat]), &b)
            .iter()
            .filter(|c| c.uuid() != t.uuid)
            .filter_map(|c| t.sensing.mob(&c.uuid())?.extra.data.as_ref())
            .any(|d| flag(d, "lying") || flag(d, "relax"))
    }

    fn walk(&self, t: &mut Turn) {
        t.mob.body.data.set("sitting", Value::bool(false));
        navigation::move_to(t, self.goal.map(f64::from), f(1.1));
    }

    /// `giveMorningGift`: it teleports somewhere near (itself or whoever
    /// holds its lead) and drops the gift before it.
    fn gift(&self, t: &mut Turn) {
        let at = match t.mob.body.mob.leash.as_ref().map(|l| &l.holder) {
            Some(LeashHolder::Player(uuid)) => t
                .sensing
                .players
                .iter()
                .find(|p| p.uuid == *uuid)
                .map(|p| fmath::block(p.position)),
            Some(LeashHolder::Mob(uuid)) => leash::row(t, uuid).map(|m| fmath::block(m.position)),
            Some(LeashHolder::Knot(cell)) => Some(*cell),
            None => None,
        }
        .unwrap_or_else(|| t.block());
        let x = at[0] + t.int(11) - 5;
        let y = at[1] + t.int(5) - 2;
        let z = at[2] + t.int(11) - 5;
        let tagged = |level: &Level, state: u16, tag: &str| {
            let facts = level.facts;
            facts
                .blocks
                .block_id(state)
                .is_some_and(|id| facts.block_tag(id, tag))
        };
        let to = teleport::landing(
            t,
            [x, y, z].map(f64::from),
            &|level, s| tagged(level, s, "minecraft:entities_can_teleport_to"),
            &|level, s| tagged(level, s, "minecraft:cat_does_not_teleport_to"),
        );
        if let Some(to) = to {
            t.mob.position = to;
            t.mind.snapped = Some([to[0], to[2]]);
            navigation::stop(t);
        }
        let [x, y, z] = t.block().map(f64::from);
        let turn = f64::from(t.mind.body_yaw as f32 * (std::f32::consts::PI / 180.0));
        t.effect(Effect::LeaveGift {
            table: "minecraft:gameplay/cat_morning_gift".to_owned(),
            at: [x - fmath::sin(turn), y, z + fmath::cos(turn)],
        });
    }
}

impl Goal for RelaxOnOwner {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if !tamable::tame(t.data()) || tamable::ordered(t.data()) {
            return false;
        }
        self.owner = tamable::owner(t.data());
        let Some(player) = self.player(t).filter(|p| p.sleep.asleep) else {
            return false;
        };
        if t.distance_sq(player.position) > 100.0 {
            return false;
        }
        let at = fmath::block(player.position);
        let Some(state) = t.level.block(at).filter(|&s| self.beds.lies(s)) else {
            return false;
        };
        let facing = t.level.facts.blocks.property(state, "facing");
        self.goal = match facing.and_then(shapes::named) {
            Some(face) => shapes::relative(at, shapes::opposite(face)),
            None => at,
        };
        !self.occupied(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        tamable::tame(t.data())
            && !tamable::ordered(t.data())
            && self.player(t).is_some_and(|p| p.sleep.asleep)
            && !self.occupied(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.walk(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        t.mob.body.data.set("lying", Value::bool(false));
        let slept = self.player(t).is_some_and(|p| p.sleep.timer >= 100);
        if slept && spawn::level_float(t) < t.level.here(|a| &a.cat_gift, t.pos()) {
            self.gift(t);
        }
        self.on_bed = 0;
        t.mob.body.data.set("relax", Value::bool(false));
        navigation::stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.walk(t);
        let Some(owner) = self.player(t).map(|p| Seen::of(Entity::Player(p))) else {
            return;
        };
        if t.distance_sq(owner.position) >= 2.5 {
            t.mob.body.data.set("lying", Value::bool(false));
            return;
        }
        self.on_bed += 1;
        let lies = self.on_bed > self.adjusted(16);
        if lies {
            t.mob.body.data.set("lying", Value::bool(true));
        } else {
            t.look_at_entity(&owner, 45.0, 45.0);
        }
        t.mob.body.data.set("relax", Value::bool(!lies));
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Cat.RelaxOnOwner"
    }
}
