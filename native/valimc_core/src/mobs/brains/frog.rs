//! Frogs (vanilla's `Frog` and `FrogAi`, VMC-043k): an amphibious animal
//! with a brain that leaps, croaks and eats small slimes and magma cubes.
//!
//! - **The animal**: it swims by the smooth swimming controls and travels in
//!   water at its own speed with 0.9 drag. Its variant is its spawn's (the
//!   biome's warmth). It has no young: a frog that bred is pregnant.
//! - **Long jumps** (`long_jump`): every five to seven seconds on land, half
//!   of them looking for a lily pad or big dripleaf to land on.
//! - **Tongue** (`ShootTongue`): a small slime or magma cube within ten
//!   blocks that it can walk to is pulled in by its tongue and eaten, which
//!   leaves a slime ball or the froglight of its variant.
//! - **Laying**: pregnant, it goes to land beside still water and lays
//!   frogspawn on it.
//! - **Idle and swimming**: looking at players, breeding, following food,
//!   croaking, strolling, and getting out of the water.

use super::animal;
use super::long_jump::{self, Jumper, sample};
use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer, Trigger};
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Sensor, Tracker,
};
use crate::mobs::ai::brain::{fight, sensors};
use crate::mobs::ai::control::look;
use crate::mobs::ai::control::smooth_swimming::{self, SmoothSwimming};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goals::panic::CAUSES;
use crate::mobs::ai::hooks::Tag;
use crate::mobs::ai::navigation::NavKind;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::ai::{Extra, navigation, random_pos, resize, shapes};
use crate::mobs::animals::{Animal, Species, credit, variants};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{InteractEvent, Interaction};
use crate::mobs::kinds::{KindMotion, NavSpec, Registered};
use crate::mobs::level::{FluidKind, Level, manhattan};
use crate::mobs::model::{Body, FamilyData, Travel, TravelKind};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{Entity, Ref, Uuid};
use crate::mobs::term::{Atom, NIL, Value};
use crate::path::types;
use std::any::Any;

use Cond::{Absent, Present, Registered as Known};

pub const FROG: &str = "minecraft:frog";
const VARIANTS: &str = "minecraft:frog_variant";
const TEMPERATE: &str = "minecraft:temperate";

const BETWEEN_JUMPS: (i32, i32) = (100, 140);
const STEP: &str = "minecraft:entity.frog.step";
const CONTROLS: SmoothSwimming = SmoothSwimming {
    max_x: 85.0,
    max_y: 10.0,
    in_water: 0.02,
    out: 0.1,
    gravity: true,
};

/// How near a frog has to come to what it eats.
const TONGUE_REACH: f32 = 1.75;

// Its poses.
const CROAKING: &str = "croaking";
const USING_TONGUE: &str = "using_tongue";

// Its tests, finder and sensors (tags).
const IN_WATER: u32 = 1;
const ON_GROUND: u32 = 2;
const NOT_BREEDING: u32 = 3;
const FIND_TARGET: u32 = 1;
const ATTACKABLES: u32 = 1;
const TEMPTATIONS: u32 = 2;
const WETNESS: u32 = 3;

/// `Direction.Plane.HORIZONTAL`: north, east, south, west.
const SIDES: [[i32; 3]; 4] = [[0, 0, -1], [1, 0, 0], [0, 0, 1], [-1, 0, 0]];

pub struct Frog {
    /// Each variant's network id.
    variants: Vec<String>,
    eat: i32,
    /// `#frog_food`: what it eats, with the width it eats it at (a cube's
    /// only while of the smallest size).
    food: Vec<(u16, f64)>,
    /// A tadpole's width and height, which it has as it becomes a frog.
    tadpole: [f64; 2],
}

impl Frog {
    pub fn new(facts: &MobFacts) -> Result<Frog, String> {
        let food = facts
            .tags
            .get("minecraft:entity_type", "minecraft:frog_food")
            .unwrap_or_default()
            .iter()
            .filter_map(|&id| Some((id as u16, facts.entities.get(id as u16)?.width)))
            .collect();
        let tadpole = facts
            .entities
            .id("minecraft:tadpole")
            .and_then(|id| facts.entities.get(id))
            .ok_or("no tadpole")?;
        Ok(Frog {
            tadpole: [f(tadpole.width), f(tadpole.height)],
            variants: facts
                .registries
                .get(VARIANTS)
                .ok_or("no frog variants")?
                .names
                .clone(),
            eat: super::sound(facts, "minecraft:entity.frog.eat")?,
            food,
        })
    }

    fn variant_id(&self, name: &str) -> Value {
        let id = self.variants.iter().position(|v| v == name);
        Value::Int(id.unwrap_or(0) as i64)
    }

    /// `Frog.canEat`.
    fn eats(&self, type_id: Option<u16>, width: f64) -> bool {
        self.food
            .iter()
            .any(|&(id, smallest)| Some(id) == type_id && width < smallest * 1.5)
    }
}

fn variant(data: &FamilyData) -> &str {
    variants::text(data, "variant").unwrap_or(TEMPERATE)
}

/// `FrogAi.initMemories`: its first jump's cooldown.
fn first_jump(t: &mut Turn) {
    let n = sample(t, BETWEEN_JUMPS);
    t.remember(Mem::LongJumpCooldownTicks, MemValue::Int(n));
}

/// `#supports_frogspawn`, of fluids and of blocks.
fn holds_spawn(level: &Level, pos: [i32; 3]) -> bool {
    let (facts, tag) = (level.facts, "minecraft:supports_frogspawn");
    level.fluid_in(pos, facts.tags.fluids(tag))
        || level
            .block(pos)
            .and_then(|s| facts.blocks.block_id(s))
            .is_some_and(|id| facts.block_tag(id, tag))
}

/// Whether the block at `pos` has no collision shape.
fn empty(level: &Level, pos: [i32; 3]) -> bool {
    shapes::boxes(level, pos).is_some_and(|b| b.is_empty())
}

/// `#frog_prefer_jump_to`.
fn preferred(level: &Level, pos: [i32; 3]) -> bool {
    let facts = level.facts;
    level
        .block(pos)
        .and_then(|s| facts.blocks.block_id(s))
        .is_some_and(|id| facts.block_tag(id, "minecraft:frog_prefer_jump_to"))
}

impl Species for Frog {
    const TYPE: &'static str = FROG;
    const MODULE: &'static str = "Valimc.Entity.Animals.Frog";

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        Registered::default()
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        vec![
            (
                Atom::from_static("variant"),
                Value::Binary(TEMPERATE.as_bytes().to_vec()),
            ),
            (Atom::from_static("tongue_target"), NIL),
        ]
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        vec![
            (
                Atom::from_static("frog_variant"),
                self.variant_id(variant(data)),
                self.variant_id(TEMPERATE),
            ),
            (
                Atom::from_static("frog_tongue_target"),
                data.get("tongue_target").cloned().unwrap_or(NIL),
                NIL,
            ),
        ]
    }

    fn offspring(
        &self,
        _a: &Animal<Self>,
        _t: &mut Turn,
        _partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        Vec::new()
    }

    /// `canBeABaby`.
    fn young(&self) -> bool {
        false
    }

    /// `spawnChildFromBreeding`: no child; it is pregnant.
    fn breed(&self, _a: &Animal<Self>, t: &mut Turn, _breeding: Option<Tag>, partner: &Seen) {
        let partner_data = t
            .sensing
            .mob(&partner.uuid())
            .and_then(|m| m.extra.data.clone())
            .unwrap_or_else(FamilyData::empty);
        credit(t, &partner_data);
        crate::mobs::animals::bred(&mut t.mob.body.data);
        t.effect(Effect::Bred(partner.reference));
        t.effect(Effect::Event(18));
        if t.level.rules.mob_drops {
            let n = t.int(7);
            let at = t.pos();
            t.effect(Effect::Orb { value: n + 1, at });
        }
        t.remember(Mem::IsPregnant, MemValue::True);
    }

    fn properties(&self, data: &FamilyData) -> Vec<(String, String)> {
        let name = variant(data);
        vec![("minecraft:frog/variant".to_owned(), name.to_owned())]
    }

    /// A tadpole's (`Tadpole.ageUp`): its spawn finishes as a conversion's,
    /// and it stays for good.
    fn converted(&self, body: &mut Body) {
        body.mob.finalize = Some(Atom::from_static("conversion"));
        body.mob.persistent = true;
    }

    fn spawn_part(&self, _a: &Animal<Self>, t: &mut Turn, reason: &Atom) {
        if let Some(v) = variants::pick_variant(t, VARIANTS) {
            t.mob
                .body
                .data
                .set("variant", Value::Binary(v.into_bytes()));
        }
        first_jump(t);
        if reason.as_str() == "conversion" {
            resize::fit(t, self.tadpole);
        }
    }

    fn navigation(&self) -> NavSpec {
        NavSpec {
            kind: NavKind::Amphibious,
            frog: true,
            ..NavSpec::default()
        }
    }

    /// `travelInWater`: at its speed, 0.9 drag, no sinking.
    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            fluid_pushed: false,
            travel: (TravelKind::Dolphin, false),
            ..KindMotion::default()
        }
    }

    fn move_control(&self, _a: &Animal<Self>, t: &mut Turn) {
        smooth_swimming::tick(t, &CONTROLS);
        t.mob.body.mob.motion.travel = Some(Travel {
            kind: TravelKind::Dolphin,
            sink: false,
        });
    }

    /// `FrogLookControl`: its pitch stays while its tongue is out.
    fn look_control(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        let level = t.data().get("tongue_target").is_none_or(|v| *v == NIL);
        look::look(t, level);
        true
    }

    fn fall_damage(&self, amount: i64) -> i64 {
        amount - 5
    }

    /// `playEatingSound`.
    fn eat_sounds(&self, _i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        Some(vec![InteractEvent::Sound {
            sound: self.eat,
            source: "neutral",
            volume: 2.0,
            pitch: 1.0,
        }])
    }

    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

// ## Its brain

impl Frog {
    /// `FrogAttackablesSensor`: the nearest one it sees within ten blocks
    /// that it can eat, but for those its tongue could not reach.
    fn attackables(&self, t: &mut Turn) {
        let refs = match t.memory(Mem::NearestVisibleLivingEntities) {
            Some(MemValue::Visible(v)) => v.entities.clone(),
            _ => Vec::new(),
        };
        let unreachable = t.mem_refs(Mem::UnreachableTongueTargets);
        let found = refs.into_iter().find(|r| {
            let Some(e) = t.entity(Some(r)) else {
                return false;
            };
            self.eats(e.type_id, e.width)
                && !unreachable.contains(r)
                && t.distance_sq(e.position) < 100.0
                && sensors::attackable(t, r)
                && sensors::visible_contains(t, r)
        });
        t.remember_opt(Mem::NearestAttackable, found.map(MemValue::Ref));
    }
}

fn stroll() -> Box<dyn Behavior> {
    bs::stroll(1.0, 10, 7, Test::Always)
}

fn walk_to_look() -> Box<dyn Behavior> {
    bs::walk_to_look_target(Test::Always, Speed::of(1.0), 3)
}

fn look_at_players() -> Box<dyn Behavior> {
    bs::look_sometimes(Pick::Player, 6.0, (30, 60))
}

fn follow_food() -> Box<dyn Behavior> {
    animal::follow_temptation(Speed::of(1.25), (2.5, 2.5))
}

fn hunt() -> Box<dyn Behavior> {
    fight::start_attacking(Test::Family(NOT_BREEDING), FIND_TARGET)
}

impl BrainFamily for Frog {
    fn as_any(&self) -> &dyn Any {
        self
    }

    fn brain(
        &self,
        _facts: &MobFacts,
        uuid: &Uuid,
        _data: &FamilyData,
        random: &mut LegacyRandom,
    ) -> Brain {
        let [idles, lays] = super::gates(uuid, [0xF806, 0x5BA3]);
        let no_walk = Conds::new(&[(Mem::WalkTarget, Absent)]);
        let core = vec![
            animal::panic(2.0, CAUSES),
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            animal::count_down(Mem::TemptationCooldownTicks),
            animal::count_down(Mem::LongJumpCooldownTicks),
        ];
        let idle = vec![
            (0, look_at_players()),
            (0, animal::make_love(1.0, 2)),
            (1, follow_food()),
            (2, hunt()),
            (3, b::one_shot(TryFindLand::new(6, 1.0))),
            (
                4,
                b::run_one(
                    vec![
                        (stroll(), 1),
                        (walk_to_look(), 1),
                        (croak(), 3),
                        (bs::check(Test::Family(ON_GROUND)), 2),
                    ],
                    idles,
                    no_walk,
                ),
            ),
        ];
        let swim = vec![
            (0, look_at_players()),
            (1, follow_food()),
            (2, hunt()),
            (3, b::one_shot(TryFindLand::new(8, 1.5))),
            (
                5,
                b::try_all_gate(
                    no_walk,
                    vec![
                        bs::swim_stroll(0.75),
                        stroll(),
                        walk_to_look(),
                        bs::check(Test::Family(IN_WATER)),
                    ],
                ),
            ),
        ];
        let lay_spawn = vec![
            (0, look_at_players()),
            (1, hunt()),
            (2, b::one_shot(TryFindShore::new(8, 1.0))),
            (3, b::one_shot(TryLaySpawn)),
            (
                4,
                b::run_one(
                    vec![
                        (stroll(), 2),
                        (walk_to_look(), 1),
                        (croak(), 2),
                        (bs::check(Test::Family(ON_GROUND)), 1),
                    ],
                    lays,
                    Conds::NONE,
                ),
            ),
        ];
        let tongue = vec![fight::stop_if_invalid(None, true, None), shoot_tongue()];
        let jump = vec![
            (0, long_jump::mid_jump(BETWEEN_JUMPS, STEP, FrogJump::SCALE)),
            (
                1,
                long_jump::to_random_pos(BETWEEN_JUMPS, 2, 4, 3.5714288, FrogJump),
            ),
        ];
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(ATTACKABLES), 20),
                (Sensor::Family(TEMPTATIONS), 20),
                (Sensor::Family(WETNESS), 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::each(
                    Activity::Idle,
                    idle,
                    Conds::new(&[(Mem::LongJumpMidJump, Absent), (Mem::IsInWater, Absent)]),
                    &[],
                ),
                Package::each(
                    Activity::Swim,
                    swim,
                    Conds::new(&[(Mem::LongJumpMidJump, Absent), (Mem::IsInWater, Present)]),
                    &[],
                ),
                Package::each(
                    Activity::LaySpawn,
                    lay_spawn,
                    Conds::new(&[(Mem::LongJumpMidJump, Absent), (Mem::IsPregnant, Present)]),
                    &[],
                ),
                Package::from(
                    Activity::Tongue,
                    0,
                    tongue,
                    Conds::new(&[(Mem::AttackTarget, Present)]),
                    &[Mem::AttackTarget],
                ),
                Package::each(
                    Activity::LongJump,
                    jump,
                    Conds::new(&[
                        (Mem::TemptingPlayer, Absent),
                        (Mem::BreedTarget, Absent),
                        (Mem::LongJumpCooldownTicks, Absent),
                        (Mem::IsInWater, Absent),
                    ]),
                    &[],
                ),
            ],
            random,
            Some(&[
                Mem::IsPanicking,
                Mem::LongJumpCooldownTicks,
                Mem::TemptationCooldownTicks,
                Mem::IsInWater,
                Mem::IsPregnant,
            ]),
            &[],
        )
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[
            Activity::Tongue,
            Activity::LaySpawn,
            Activity::LongJump,
            Activity::Swim,
            Activity::Idle,
        ]);
        // Its target is its attack target (`getTargetFromBrain`), while valid.
        let target = t.mem_ref(Mem::AttackTarget);
        t.put_target(target);
        let valid = t.target().map(|e| e.reference);
        t.put_target(valid);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        t.level.facts.sounds.id("minecraft:entity.frog.ambient")
    }

    fn scan(&self, t: &mut Turn, tag: u32) {
        match tag {
            ATTACKABLES => self.attackables(t),
            TEMPTATIONS => animal::temptations(t),
            _ => {
                let wet = t.in_water().then_some(MemValue::True);
                t.remember_opt(Mem::IsInWater, wet);
            }
        }
    }

    fn test(&self, t: &mut Turn, tag: u32) -> bool {
        match tag {
            IN_WATER => t.in_water(),
            ON_GROUND => t.on_ground(),
            _ => !t.has(Mem::BreedTarget),
        }
    }

    fn find(&self, t: &mut Turn, _tag: u32) -> Option<Seen> {
        t.remembered(Mem::NearestAttackable)
    }

    /// What it can eat (`ShootTongue` asks).
    fn select(&self, _t: &Turn, _tag: u32, e: Entity<'_, Extra>) -> bool {
        match e {
            Entity::Mob(m) => self.eats(e.type_id(), m.width),
            _ => false,
        }
    }
}

// ## Its jumps

#[derive(Clone, Debug, PartialEq)]
struct FrogJump;

impl Jumper for FrogJump {
    const SCALE: f32 = 1.0;
    const PREFERS: Option<f32> = Some(0.5);

    fn sound(&self, _t: &Turn) -> &'static str {
        "minecraft:entity.frog.long_jump"
    }

    fn prefers(&self, t: &Turn, pos: [i32; 3]) -> bool {
        preferred(t.level, pos)
    }

    /// `FrogAi.isAcceptableLandingSpot`: out of any fluid, on what it likes
    /// to jump to, on a trapdoor, or where any mob may land.
    fn lands(&self, t: &Turn, [x, y, z]: [i32; 3]) -> bool {
        let level = &*t.level;
        let (at, below) = ([x, y, z], [x, y - 1, z]);
        let dry = |p| level.block(p).is_some() && level.fluid(p) == FluidKind::Empty;
        if !(dry(at) && dry(below) && dry([x, y + 1, z])) {
            return false;
        }
        let trapdoor = |p| random_pos::static_type(level, t.paths, p) == types::DROP_DOWN;
        preferred(level, at)
            || preferred(level, below)
            || trapdoor(at)
            || (level.air(at) && trapdoor(below))
            || long_jump::may_land(t, at)
    }
}

// ## Croaking

/// `Croak`: 60 ticks of croaking, out of any liquid.
#[derive(Clone, Debug, Default, PartialEq)]
struct Croak {
    ticks: i32,
}

fn croak() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[(Mem::WalkTarget, Absent)]),
        100,
        100,
        Croak::default(),
    )
}

impl Timer for Croak {
    fn name(&self) -> &'static str {
        "Croak"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        t.mind.pose.is_none()
    }

    fn start(&mut self, t: &mut Turn) {
        if !t.in_liquid() {
            t.mind.pose = Some(CROAKING);
            self.ticks = 0;
        }
    }

    fn still(&mut self, _t: &mut Turn) -> bool {
        self.ticks < 60
    }

    fn tick(&mut self, _t: &mut Turn) {
        self.ticks += 1;
    }

    fn stop(&mut self, t: &mut Turn) {
        t.mind.pose = None;
    }
}

// ## Eating

/// `ShootTongue.State`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum Eating {
    Move,
    Catch,
    Eat,
    #[default]
    Done,
}

/// `ShootTongue`: to its target, then the tongue pulls it in and it is
/// eaten.
#[derive(Clone, Debug, Default, PartialEq)]
struct ShootTongue {
    state: Eating,
    ticks: i32,
    /// The ticks until it walks to where its target went.
    path: i32,
}

fn shoot_tongue() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::WalkTarget, Absent),
            (Mem::LookTarget, Known),
            (Mem::AttackTarget, Present),
            (Mem::IsPanicking, Absent),
        ]),
        100,
        100,
        ShootTongue::default(),
    )
}

/// `canPathfindToTarget`: a path ends beside the target.
fn reachable(t: &mut Turn, target: &Seen) -> bool {
    navigation::path_to_entity(t, target, 0).is_some_and(|p| {
        p.nodes.last().is_some_and(|n| {
            let away: i32 = (0..3).map(|a| (n[a] - p.target[a]).abs()).sum();
            (away as f32) < TONGUE_REACH
        })
    })
}

/// `addUnreachableTargetToMemory`: the last five, for five seconds.
fn unreachable(t: &mut Turn, target: Ref) {
    let mut list = t.mem_refs(Mem::UnreachableTongueTargets);
    if !list.contains(&target) {
        if list.len() == 5 {
            list.remove(0);
        }
        list.push(target);
    }
    t.remember_for(Mem::UnreachableTongueTargets, MemValue::Refs(list), 100);
}

fn walk_to(t: &mut Turn, target: &Seen) {
    let to = Tracker::point(target.position);
    t.remember(Mem::WalkTarget, bs::walk(to, 2.0, 0));
}

fn tongue_out(t: &mut Turn, target: &Seen) {
    let id = Value::Int(target.id as i64);
    t.mob.body.data.set("tongue_target", id);
}

impl ShootTongue {
    /// `eatEntity`.
    fn eat(&self, t: &mut Turn, target: &Seen) {
        t.sound("minecraft:entity.frog.eat", 2.0, 1.0);
        if !target.alive {
            return;
        }
        let r = target.reference;
        t.effect(Effect::Attack(r));
        let hooks = t.hooks;
        hooks.hit(t, target);
        t.melee(&r);
        t.effect(Effect::Swallow(r));
    }
}

impl Timer for ShootTongue {
    fn name(&self) -> &'static str {
        "ShootTongue"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let Some(target) = t.remembered(Mem::AttackTarget) else {
            return false;
        };
        if !reachable(t, &target) {
            t.forget(Mem::AttackTarget);
            unreachable(t, target.reference);
            return false;
        }
        let edible = t.sensing.entity(&target.reference);
        let edible = edible.is_some_and(|e| t.family().is_some_and(|fam| fam.select(t, 0, e)));
        edible && t.mind.pose != Some(CROAKING)
    }

    fn start(&mut self, t: &mut Turn) {
        let Some(target) = t.remembered(Mem::AttackTarget) else {
            return;
        };
        bs::look_at_entity(t, target.reference);
        tongue_out(t, &target);
        walk_to(t, &target);
        self.path = 10;
        self.state = Eating::Move;
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.has(Mem::AttackTarget) && self.state != Eating::Done && !t.has(Mem::IsPanicking)
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.remembered(Mem::AttackTarget) else {
            return;
        };
        tongue_out(t, &target);
        match self.state {
            Eating::Move => {
                let away = t.distance_sq(target.position).sqrt() as f32;
                if away < TONGUE_REACH {
                    t.sound("minecraft:entity.frog.tongue", 2.0, 1.0);
                    t.mind.pose = Some(USING_TONGUE);
                    let own = t.pos();
                    let way = std::array::from_fn(|a| own[a] - target.position[a]);
                    t.effect(Effect::Tug {
                        target: target.reference,
                        velocity: long_jump::normalize(way).map(|v| v * 0.75),
                    });
                    self.ticks = 0;
                    self.state = Eating::Catch;
                } else if self.path <= 0 {
                    walk_to(t, &target);
                    self.path = 10;
                } else {
                    self.path -= 1;
                }
            }
            Eating::Catch => {
                self.ticks += 1;
                if self.ticks > 6 {
                    self.state = Eating::Eat;
                    self.eat(t, &target);
                }
            }
            Eating::Eat => {
                if self.ticks >= 10 {
                    self.state = Eating::Done;
                } else {
                    self.ticks += 1;
                }
            }
            Eating::Done => {}
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(Mem::AttackTarget);
        t.mob.body.data.set("tongue_target", NIL);
        t.mind.pose = None;
    }
}

// ## Land and water

/// The first place around it, not in its own column, that `fits` takes.
fn place(t: &Turn, range: i32, fits: impl Fn(&Level, [i32; 3]) -> bool) -> Option<[i32; 3]> {
    let at = t.block();
    manhattan(at, range, range, range)
        .into_iter()
        .filter(|p| p[0] != at[0] || p[2] != at[2])
        .find(|&p| fits(t.level, p))
}

fn go_to(t: &mut Turn, pos: [i32; 3], speed: f64, close: i32) {
    let tracker = Tracker::block(pos);
    t.remember(Mem::LookTarget, MemValue::Tracker(tracker));
    t.remember(Mem::WalkTarget, bs::walk(tracker, f(speed), close));
}

const FREE_TO_GO: Conds = Conds::new(&[
    (Mem::AttackTarget, Absent),
    (Mem::WalkTarget, Absent),
    (Mem::LookTarget, Known),
]);

/// `TryFindLand.create(range, speed)`: in water, a dry place to stand on
/// within `range`; tried again after 60 ticks.
#[derive(Clone, Debug, PartialEq)]
struct TryFindLand {
    range: i32,
    speed: f64,
    next: i64,
}

impl TryFindLand {
    fn new(range: i32, speed: f64) -> TryFindLand {
        TryFindLand {
            range,
            speed,
            next: 0,
        }
    }
}

impl Trigger for TryFindLand {
    fn name(&self) -> &'static str {
        "TryFindLand"
    }

    fn conditions(&self) -> Conds {
        FREE_TO_GO
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if t.level.fluid(t.block()) != FluidKind::Water {
            return false;
        }
        let now = t.level.time;
        if now >= self.next {
            let found = place(t, self.range, |level, p| {
                let below = level.block([p[0], p[1] - 1, p[2]]);
                level.fluid(p) == FluidKind::Empty
                    && empty(level, p)
                    && below.is_some_and(|s| level.physics.sturdy(s, UP))
            });
            if let Some(pos) = found {
                go_to(t, pos, self.speed, 1);
            }
        }
        self.next = now + 60;
        true
    }
}

/// `Direction.UP`.
const UP: usize = 1;

/// `TryFindLandNearLiquid.create(range, speed, #frog_tries_to_find_land_near)`:
/// out of still water, a place to stand beside it; tried again after 40
/// ticks.
#[derive(Clone, Debug, PartialEq)]
struct TryFindShore {
    range: i32,
    speed: f64,
    next: i64,
}

impl TryFindShore {
    fn new(range: i32, speed: f64) -> TryFindShore {
        TryFindShore {
            range,
            speed,
            next: 0,
        }
    }
}

impl Trigger for TryFindShore {
    fn name(&self) -> &'static str {
        "TryFindLandNearLiquid"
    }

    fn conditions(&self) -> Conds {
        FREE_TO_GO
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let water = t.level.facts.tags.fluids("frog_tries_to_find_land_near");
        if t.level.source_in(t.block(), water) {
            return false;
        }
        let now = t.level.time;
        if now >= self.next {
            let found = place(t, self.range, |level, [x, y, z]| {
                let below = shapes::boxes(level, [x, y - 1, z]);
                empty(level, [x, y, z])
                    && below.is_some_and(|b| !b.is_empty())
                    && SIDES.iter().any(|[dx, _, dz]| {
                        level.air([x + dx, y, z + dz])
                            && level.source_in([x + dx, y - 1, z + dz], water)
                    })
            });
            if let Some(pos) = found {
                go_to(t, pos, self.speed, 0);
            }
        }
        self.next = now + 40;
        true
    }
}

/// `TryLaySpawnOnFluidNearLand.create(FROGSPAWN)`: pregnant on land, on the
/// still water beside the block it stands on.
#[derive(Clone, Debug, PartialEq)]
struct TryLaySpawn;

/// `getCollisionShape(...).getFaceShape(UP).isEmpty()`.
fn open_top(level: &Level, pos: [i32; 3]) -> bool {
    let top = pos[1] as f64 + 1.0 - 1.0e-7;
    shapes::boxes(level, pos).is_some_and(|list| list.iter().all(|b| b.max[1] < top))
}

impl Trigger for TryLaySpawn {
    fn name(&self) -> &'static str {
        "TryLaySpawnOnFluidNearLand"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::AttackTarget, Absent),
            (Mem::WalkTarget, Present),
            (Mem::IsPregnant, Present),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if t.in_water() || !t.on_ground() {
            return false;
        }
        let [x, y, z] = t.block();
        let water = SIDES
            .iter()
            .map(|[dx, _, dz]| [x + dx, y - 1, z + dz])
            .find(|&[x, y, z]| {
                open_top(t.level, [x, y, z])
                    && holds_spawn(t.level, [x, y, z])
                    && t.level.air([x, y + 1, z])
            });
        if let Some([x, y, z]) = water {
            let facts = t.level.facts;
            let spawn = facts.blocks.id("minecraft:frogspawn");
            if let Some(block) = spawn.and_then(|id| facts.blocks.block(id)) {
                let cell = [x, y + 1, z];
                let state = block.first;
                t.effect(Effect::PlaceBlock { cell, state });
            }
            let seed = t.next_seed();
            if let Some(id) = t.level.facts.sounds.id("minecraft:entity.frog.lay_spawn") {
                t.effect(Effect::SoundBlock(Value::Tuple(vec![
                    Value::Int(id as i64),
                    Value::Binary(b"block".to_vec()),
                    Value::Float(1.0),
                    Value::Float(1.0),
                    Value::Int(seed),
                ])));
            }
            t.forget(Mem::IsPregnant);
        }
        true
    }
}
