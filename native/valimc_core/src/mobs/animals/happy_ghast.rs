//! Happy ghasts and the ghastlings they grow from (vanilla's
//! `animal.happyghast` package, VMC-046d4).
//!
//! - **Grown**, it flies as a ghast does: goals pick a place it wants
//!   (`FloatAround`, `Lure`) and its move control pushes it there every few
//!   ticks while its box fits the whole way (`can_reach`). It carries four
//!   in a harness.
//! - **Still**: for ten ticks after a player last stood over it or a rider
//!   got off (its data's `still_timeout`, which observers see and which is
//!   saved) it stops, squares up to the nearest quarter turn and is solid.
//! - **Young**, it has a brain and flies by paths: it panics, follows food,
//!   players and grown animals, and strolls. It breathes under water.
//!
//! Growing up swaps the one for the other (`HappyGhast::grow`). Its riders'
//! coming and going shows in its next tick (`HappyGhast::riders`).

use crate::mobs::ai::brain::behavior as b;
use crate::mobs::ai::brain::behaviors::{self as bs, Speed, Test};
use crate::mobs::ai::brain::sensors;
use crate::mobs::ai::brain::{self, Activity, Brain, BrainFamily, Cond, Conds, Mem};
use crate::mobs::ai::brain::{MemValue, Package, Sensor};
use crate::mobs::ai::control::flying;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE};
use crate::mobs::ai::goals::{Float, ItemTest, Tempt};
use crate::mobs::ai::leash::Held;
use crate::mobs::ai::mind::{LookAt, Own};
use crate::mobs::ai::navigation::{self, NavKind};
use crate::mobs::ai::selector::Selector;
use crate::mobs::ai::turn::Turn;
use crate::mobs::ai::{random_pos, shapes, think, Opaque};
use crate::mobs::animals::{age, grown, tamable, Animal, Species};
use crate::mobs::brains::{self, animal};
use crate::mobs::combat::{SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::gear;
use crate::mobs::kinds::interact::{Done, Hand, Interaction, Outcome};
use crate::mobs::kinds::{self, KindMotion, NavSpec, Registered, Registration};
use crate::mobs::living::{health, mob as living_mob};
use crate::mobs::model::{Body, Control, FamilyData, Home, Impulse, MotionSet, Slot, TravelKind};
use crate::mobs::monsters::blaze::normalize;
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{Entity, Uuid};
use crate::mobs::term::{Atom, Value};
use crate::physics::facts::{LAVA, WATER};
use crate::physics::{sweep, Aabb};
use std::any::Any;

pub const HAPPY_GHAST: &str = "minecraft:happy_ghast";
const FLYING_SPEED: &str = "minecraft:flying_speed";
const STILL: &str = "still_timeout";
/// Whether it holds a mob on four leads, set while its data shows it (not
/// saved by vanilla: one read again counts it out at its first tick).
const HOLDER: &str = "leash_holder";
/// How long it shows so after it last did (`notifyLeashHolder`).
const HOLDS: i32 = 5;

/// How long it holds still, and its first ticks, which do not count.
const STAYS: i64 = 10;
const GRACE: i64 = 60;
/// How far from its home it strays, without a harness and else, and how
/// much farther it must be to make a new one.
const FAR: i32 = 64;
const NEAR: i32 = 32;
const BUFFER: i32 = 16;
/// The ticks between two heals, in the wet and else.
const FAST: i64 = 20;
const SLOW: i64 = 600;
/// The overworld's clouds (`visual/cloud_height`), four blocks thick.
const CLOUDS: f32 = 192.33;
/// How near a block it likes to float, and how near a tempting player it
/// stops.
const GROUND: i32 = 16;
const TEMPTED: f64 = 7.0;

const TEMPTATIONS: u32 = 1;
const ADULTS: u32 = 2;

/// What it keeps beyond its saved state.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct HappyOwn {
    /// Whether its goals or its brain drive it; None before its first tick.
    young: Option<bool>,
    riders: usize,
    /// A grown one's move control: the place it wants and when it next
    /// pushes (`GhastMoveControl`).
    wanted: Option<[f64; 3]>,
    pause: i32,
    /// `leashHolderTime`: how long it still shows that it holds a mob on
    /// four leads.
    holds: i32,
}

fn own(t: &Turn) -> HappyOwn {
    let kept = t.mind.own.family::<HappyOwn>();
    kept.copied().unwrap_or_default()
}

fn keep(t: &mut Turn, change: impl FnOnce(&mut HappyOwn)) {
    match t.mind.own.family_mut::<HappyOwn>() {
        Some(o) => change(o),
        None => {
            let mut o = HappyOwn::default();
            change(&mut o);
            t.mind.own.family = Some(Box::new(o));
        }
    }
}

fn want(t: &mut Turn, place: Option<[f64; 3]>) {
    keep(t, |o| o.wanted = place);
}

fn still_for(data: &FamilyData) -> i64 {
    data.get(STILL).and_then(Value::as_int).unwrap_or(0)
}

/// `isOnStillTimeout`.
fn still(data: &FamilyData) -> bool {
    still_for(data) > 0
}

/// `isLeashHolder`.
fn holding(data: &FamilyData) -> bool {
    data.get(HOLDER).and_then(Value::as_bool) == Some(true)
}

fn hold(t: &mut Turn, ticks: i64) {
    if still_for(t.data()) != ticks {
        t.mob.body.data.set(STILL, Value::Int(ticks));
    }
}

fn young(data: &FamilyData) -> bool {
    age(data) < 0
}

fn harnessed(body: &Body) -> bool {
    body.mob.equipment.get(Slot::Body).is_some()
}

/// The happy ghast species.
pub struct HappyGhast {
    /// `happy_ghast_food`, `happy_ghast_tempt_items`.
    food: Vec<i32>,
    tempting: Vec<i32>,
    /// `followable_friendly_mobs`.
    followed: Vec<i32>,
    size: [f32; 2],
}

impl HappyGhast {
    pub fn new(facts: &MobFacts) -> Result<HappyGhast, String> {
        let tag = |registry: &str, name: &str| {
            facts
                .tags
                .get(registry, name)
                .map(<[i32]>::to_vec)
                .ok_or_else(|| format!("no tag {name}"))
        };
        let id = facts.entities.id(HAPPY_GHAST).ok_or("no happy ghast")?;
        let e = facts.entities.get(id).ok_or("no happy ghast")?;
        Ok(HappyGhast {
            food: tag("minecraft:item", "minecraft:happy_ghast_food")?,
            tempting: tag("minecraft:item", "minecraft:happy_ghast_tempt_items")?,
            followed: tag(
                "minecraft:entity_type",
                "minecraft:followable_friendly_mobs",
            )?,
            size: [e.width as f32, e.height as f32],
        })
    }

    /// `ageBoundaryReached`: one that grew up gets its goals and its own
    /// controls, a young one flies by paths and thinks with its brain. One
    /// fed since its last turn (`fed`) finds the room for it now.
    fn grow(&self, t: &mut Turn, fed: bool) {
        let now = young(t.data());
        let was = own(t).young;
        if was == Some(now) {
            return;
        }
        keep(t, |o| {
            o.young = Some(now);
            o.wanted = None;
            o.pause = 0;
        });
        if now {
            t.mind.goals = Selector::default();
            t.mind.navigation = think::navigator(&FLIES, false);
            t.mob.body.mob.motion.control = Control::Wait;
            if was.is_some() {
                hold(t, 0);
            }
        } else if was.is_some() {
            let Some(kind) = t.ctx.and_then(|c| c.kinds.kind(t.type_id)) else {
                return;
            };
            let (goals, _, floats) = kinds::selectors(kind, t.level.facts, t.type_id);
            t.mind.navigation = think::navigator(&NavSpec::default(), floats);
            if fed {
                grown(t);
            }
            t.mob.body.mob.motion.control = Control::Wait;
            t.mind.goals = goals;
            brain::stop_all(t);
            if let Some(brain) = t.mind.brain.as_deref_mut() {
                brain.memories = Default::default();
            }
        }
    }

    /// `addPassenger` and `removePassenger` since its last tick, but what
    /// `boarded` did: goggles go down with the first and up after the last,
    /// and it holds still under who stands on it.
    fn riders(&self, t: &mut Turn) {
        let now = t.mob.body.mob.riding.passengers.len();
        let was = own(t).riders;
        if now == was {
            return;
        }
        keep(t, |o| o.riders = now);
        if now > was {
            if was == 0 {
                t.play(
                    "minecraft:entity.happy_ghast.harness_goggles_down",
                    1.0,
                    1.0,
                );
            }
            if self.stood_on(t) {
                hold(t, STAYS);
                t.mob.body.mob.riding.driven = None;
            }
        } else if now == 0 {
            t.mob.body.mob.home = None;
            t.play("minecraft:entity.happy_ghast.harness_goggles_up", 1.0, 1.0);
        }
    }

    /// `scanPlayerAboveGhast`: whether a player, or what one rides, stands
    /// over it or near its edge.
    fn stood_on(&self, t: &Turn) -> bool {
        let own = t.bbox();
        let top = own.max[1];
        let min = [own.min[0] - 1.0, top - f(1.0e-5), own.min[2] - 1.0];
        let high = top + (top - own.min[1]) / 2.0;
        let max = [own.max[0] + 1.0, high, own.max[2] + 1.0];
        let over = |p: [f64; 3]| (0..3).all(|k| p[k] >= min[k] && p[k] < max[k]);
        let mut players = t.sensing.players.iter();
        players.any(|p| p.root.is_some_and(over))
    }

    /// `checkRestriction`: its home is where it is once it left the last.
    fn settle_home(&self, t: &mut Turn) {
        let mob = &t.mob.body.mob;
        if mob.leash.is_some() || mob.riding.is_vehicle() {
            return;
        }
        let bare = !young(t.data()) && !harnessed(&t.mob.body);
        let radius = if bare { FAR } else { NEAR };
        let at = t.block();
        let kept = mob.home.as_ref().is_some_and(|home| {
            let d = |k: usize| f64::from(home.center[k] - at[k]);
            let far = d(0) * d(0) + d(1) * d(1) + d(2) * d(2);
            home.radius == radius && far < f64::from(radius + BUFFER).powi(2)
        });
        if !kept {
            t.mob.body.mob.home = Some(Home { center: at, radius });
        }
    }

    /// `continuousHeal`.
    fn heal(&self, t: &mut Turn) {
        let Some(rules) = t.ctx.map(|c| c.rules) else {
            return;
        };
        let max = tamable::max_health(rules, t.type_id, &t.mob.body);
        if !living_mob::alive(&t.mob.body.mob) || t.mob.body.mob.living.health.value == max {
            return;
        }
        // Only every so often does it matter where it is.
        let tick = t.mind.tick;
        let due =
            tick % SLOW == 0 || tick % FAST == 0 && (clouds(t) || t.level.rained_on(t.block()));
        if due {
            health::heal(&mut t.mob.body.mob.living.health, 1.0);
        }
    }
}

/// `isInClouds`: only the overworld has them.
fn clouds(t: &Turn) -> bool {
    let bottom = f64::from(CLOUDS);
    t.level.dimension.as_str() == "overworld"
        && f(t.y()) + t.height >= bottom
        && t.y() <= f(bottom + 4.0)
}

/// A ghastling's `BabyFlyingPathNavigation`.
const FLIES: NavSpec = NavSpec {
    kind: NavKind::Fly,
    breaching: false,
    climber: false,
    can_open_doors: false,
    can_float: true,
    can_walk_over_fences: false,
    required_length: Some(48),
    flat: false,
    dry: false,
    frog: false,
};

// ## Its way

/// `GhastMoveControl.canReach`: whether its box fits all along `travel`, and
/// a block of room about it at the end, with nothing it avoids there and no
/// fluid it is not in.
fn can_reach(t: &Turn, travel: [f64; 3]) -> bool {
    let body = t.bbox();
    let there = body.moved(travel);
    let room = there.inflate(1.0);
    let (low, high) = (fmath::block(room.min), fmath::block(room.max));
    for x in low[0]..=high[0] {
        for y in low[1]..=high[1] {
            for z in low[2]..=high[2] {
                if !passes(t, [x, y, z], None) {
                    return false;
                }
            }
        }
    }
    let start = t.pos();
    let end = std::array::from_fn(|k| start[k] + travel[k]);
    let Some(way) = sweep::sweep(start, end, &there, usize::MAX) else {
        return false;
    };
    way.visits.iter().all(|&(p, _)| {
        body.intersects(&Aabb::block(p[0], p[1], p[2])) || passes(t, p, Some(travel))
    })
}

/// `blockTraversalPossible` of block `p`: along `travel`, or without one at
/// all.
fn passes(t: &Turn, p: [i32; 3], travel: Option<[f64; 3]>) -> bool {
    let Some(state) = t.level.block(p) else {
        return t.level.outside(p);
    };
    if t.level.state_flag(state, crate::mobs::level::AIR) {
        return true;
    }
    let facts = t.level.facts;
    let avoided = facts
        .blocks
        .block_id(state)
        .is_some_and(|id| facts.block_tag(id, "minecraft:happy_ghast_avoids"));
    if avoided {
        return false;
    }
    let meets = |boxes: &[Aabb]| match travel {
        Some(travel) => sweep::collided_along(&t.bbox(), travel, boxes),
        None => !boxes.is_empty(),
    };
    let fluid = t.level.physics.fluid(state);
    if matches!(fluid.kind, WATER | LAVA) {
        let above = t.level.block([p[0], p[1] + 1, p[2]]);
        let deep = above.is_some_and(|s| t.level.physics.fluid(s).kind == fluid.kind);
        let height = if deep { 1.0 } else { f64::from(fluid.height) };
        let low = p.map(f64::from);
        let full = Aabb::new(low, [low[0] + 1.0, low[1] + height, low[2] + 1.0]);
        if travel.is_none() || meets(&[full]) {
            return travel.is_some()
                && if fluid.kind == WATER {
                    t.in_water()
                } else {
                    t.in_lava()
                };
        }
    }
    !meets(&shapes::state_boxes(t.level.physics, state, p))
}

/// `Ghast.RandomFloatAroundGoal` with a distance to blocks.
#[derive(Clone, Debug, PartialEq)]
struct FloatAround;

// `chooseRandomPosition`, in floats.
fn somewhere(t: &mut Turn) -> [f64; 3] {
    let center = t.pos();
    let mut off = || f(f(f(t.float() * 2.0) - 1.0) * 16.0);
    let [x, y, z] = [off(), off(), off()];
    [center[0] + x, center[1] + y, center[2] + z]
}

// `isGoodTarget`: in the air with a block near it on some side.
fn near_blocks(t: &Turn, place: [f64; 3]) -> bool {
    let at = fmath::block(place);
    // What is out of the world, or not loaded, is not near.
    let air = |p| t.level.block(p).is_none() || t.level.air(p);
    air(at)
        && (0..6).any(|face| {
            let [dx, dy, dz] = shapes::step(face);
            (1..GROUND).any(|i| !air([at[0] + dx * i, at[1] + dy * i, at[2] + dz * i]))
        })
}

impl Goal for FloatAround {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        own(t).wanted.is_none_or(|w| {
            let d = t.distance_sq(w);
            !(1.0..=3600.0).contains(&d)
        })
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        false
    }

    /// `getSuitableFlyToPosition`: the first good place of 64 within its
    /// home, else the last, or any; not over the ground's top.
    fn start(&mut self, t: &mut Turn) {
        let mut found = None;
        for _ in 0..64 {
            let place = somewhere(t);
            found = random_pos::point_within_home(t, place).then_some(place);
            if found.is_some_and(|p| near_blocks(t, p)) {
                return want(t, found);
            }
        }
        let mut place = found.unwrap_or_else(|| somewhere(t));
        let [x, y, z] = fmath::block(place);
        let top = t.level.motion_blocking(x, z);
        if top < y && top > t.level.min_y {
            place[1] = t.y() - (t.y() - place[1]).abs();
        }
        want(t, Some(place));
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.HappyGhast.FloatAround"
    }
}

/// `TemptGoal.ForNonPathfinders`: toward a random part of the way to who
/// holds what it likes: without a harness, one too.
#[derive(Clone, Debug, PartialEq)]
struct Lure {
    tempt: Tempt,
    /// What it likes with a harness and without.
    likes: [Vec<i32>; 2],
    bare: bool,
}

impl Lure {
    fn choose(&mut self, t: &Turn) {
        let bare = !harnessed(&t.mob.body);
        if bare != self.bare {
            self.bare = bare;
            self.tempt.items = ItemTest::Set(self.likes[usize::from(bare)].clone());
        }
    }
}

impl Goal for Lure {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.choose(t);
        self.tempt.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.choose(t);
        self.tempt.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.tempt.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.tempt.stop(t);
        want(t, None);
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(player) = t.entity(self.tempt.player.as_ref()) else {
            return;
        };
        let eyes = [player.x(), player.eye_y(), player.z()];
        let (y_max, x_max) = (t.facts.max_head_y_rot + 20.0, t.max_pitch());
        t.look_at(eyes, y_max, x_max);
        if t.distance_sq(player.position) < TEMPTED * TEMPTED {
            return want(t, None);
        }
        let part = t.double();
        let at = t.pos();
        want(
            t,
            Some(std::array::from_fn(|k| (eyes[k] - at[k]) * part + at[k])),
        );
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.HappyGhast.Lure"
    }
}

/// `HappyGhastFloatGoal`: it keeps its head up only while it may move.
#[derive(Clone, Debug, PartialEq)]
struct Rise(Float);

impl Goal for Rise {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !still(t.data()) && self.0.can_use(t)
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
        "Valimc.Entity.Animals.HappyGhast.Rise"
    }
}

/// `Mth.wrapDegrees90`.
fn off_square(angle: f64) -> f64 {
    let a = f(angle) % 90.0;
    if a >= 45.0 {
        a - 90.0
    } else if a < -45.0 {
        a + 90.0
    } else {
        a
    }
}

// `setYRot(-((float)atan2) * (180F / PI))` and the body with it.
fn face(t: &mut Turn, x: f64, z: f64) {
    let yaw = f(-f(fmath::atan2(x, z)) * fmath::DEGREES);
    t.mob.body.yaw = yaw;
    t.mind.body_yaw = yaw;
}

// Its motion as `aiStep` left it: tiny parts zeroed.
fn dead(v: f64) -> f64 {
    if v.abs() < 0.003 {
        0.0
    } else {
        v
    }
}

impl Species for HappyGhast {
    const TYPE: &'static str = HAPPY_GHAST;
    const MODULE: &'static str = "Valimc.Entity.Animals.HappyGhast";

    fn sized(&self, scale: f32) -> f32 {
        scale.min(1.0)
    }

    /// A grown one's.
    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        let lure = Lure {
            tempt: Tempt::new(1.0, ItemTest::Set(self.tempting.clone()), false, TEMPTED),
            likes: [self.food.clone(), self.tempting.clone()],
            bare: true,
        };
        Registered {
            goals: vec![
                Registration::new(3, "HappyGhastFloatGoal", JUMP, Rise(Float::new())),
                Registration::new(4, "ForNonPathfinders", MOVE | LOOK, lure),
                Registration::new(5, "RandomFloatAroundGoal", MOVE, FloatAround),
            ],
            targets: Vec::new(),
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        vec![
            (Atom::from_static(STILL), Value::Int(0)),
            (Atom::from_static(HOLDER), Value::bool(false)),
        ]
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let no = Value::bool(false);
        vec![
            (
                Atom::from_static("happy_ghast_is_leash_holder"),
                Value::bool(holding(data)),
                no.clone(),
            ),
            (
                Atom::from_static("happy_ghast_stays_still"),
                Value::bool(still(data)),
                no,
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

    fn can_fall_in_love(&self, _body: &Body) -> bool {
        false
    }

    // ## Its tick

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        self.grow(t, true);
        self.riders(t);
    }

    fn server_ai_step(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        self.settle_home(t);
        false
    }

    /// `aiStep` after its super, which may let it grow up.
    fn after_ai(&self, a: &Animal<Self>, t: &mut Turn) {
        a.settle(t);
        self.grow(t, false);
        self.heal(t);
        // `HappyGhastBodyRotationControl`.
        if t.mob.body.mob.riding.is_vehicle() {
            let yaw = t.yaw();
            t.mob.body.head_yaw = yaw;
            t.mind.body_yaw = yaw;
        }
    }

    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        let holds = own(t).holds;
        if holds > 0 {
            keep(t, |o| o.holds -= 1);
        }
        let shows = holds > 1;
        if holding(t.data()) != shows {
            t.mob.body.data.set(HOLDER, Value::bool(shows));
        }
        let left = still_for(t.data());
        if left > 0 && t.mind.tick > GRACE {
            hold(t, left - 1);
        }
        if self.stood_on(t) {
            hold(t, STAYS);
        }
    }

    fn walk_value(&self, _a: &Animal<Self>, t: &mut Turn, [x, y, z]: [i32; 3]) -> Option<f64> {
        let empty = |y| t.level.air([x, y, z]);
        Some(if !empty(y) {
            0.0
        } else if empty(y - 1) && !empty(y - 2) {
            10.0
        } else {
            5.0
        })
    }

    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            travel: (TravelKind::Soaring, false),
            herd: true,
            ..KindMotion::default()
        }
    }

    fn move_control(&self, _a: &Animal<Self>, t: &mut Turn) {
        if young(t.data()) {
            return flying::hover(t, 180.0);
        }
        t.mob.body.mob.motion.set = Some(MotionSet::Hold);
        if still(t.data()) {
            want(t, None);
            navigation::stop(t);
            t.mob.body.velocity = [0.0; 3];
            let mob = &mut t.mob.body.mob;
            let motion = &mut mob.motion;
            (motion.strafe, motion.up, motion.forward) = (0.0, 0.0, 0.0);
            motion.speed = 0.0;
            if let Some(leash) = &mut mob.leash {
                leash.momentum = 0.0;
            }
        }
        let HappyOwn { wanted, pause, .. } = own(t);
        let Some(wanted) = wanted else { return };
        if pause > 0 {
            return keep(t, |o| o.pause = pause - 1);
        }
        let more = t.int(5) + 2;
        keep(t, |o| o.pause = pause - 1 + more);
        let at = t.pos();
        let travel = std::array::from_fn(|k| wanted[k] - at[k]);
        if can_reach(t, travel) {
            let speed = t.attribute(FLYING_SPEED) * 5.0 / 3.0;
            let push = normalize(travel).map(|v| v * speed);
            t.mob.body.mob.motion.impulse = Impulse::List(vec![push]);
        } else {
            want(t, None);
        }
    }

    /// `HappyGhastLookControl`; a ghastling has the usual one.
    fn look_control(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        if young(t.data()) {
            return false;
        }
        if still(t.data()) {
            let yaw = f(t.yaw() - off_square(t.yaw()));
            t.mob.body.yaw = yaw;
            t.mob.body.head_yaw = yaw;
            return true;
        }
        match t.mind.look {
            Some(look) if look.cooldown > 0 => {
                t.mind.look = Some(LookAt {
                    cooldown: look.cooldown - 1,
                    ..look
                });
                face(t, look.x - t.x(), look.z - t.z());
                t.mob.body.head_yaw = t.yaw();
            }
            _ => {
                let mut v = t.velocity().map(dead);
                if let Impulse::List(pushes) = &t.mob.body.mob.motion.impulse {
                    for push in pushes {
                        v = std::array::from_fn(|k| v[k] + push[k]);
                    }
                }
                face(t, v[0], v[2]);
            }
        }
        true
    }

    // ## Its sounds and its breath

    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        let name = voice(t.data(), "ambient");
        Some(t.level.facts.sounds.id(&name))
    }

    fn sound(&self, _a: &Animal<Self>, body: &Body, which: SoundKind) -> Option<SoundRef> {
        let which = match which {
            SoundKind::Hurt => "hurt",
            SoundKind::Death => "death",
        };
        Some(SoundRef::Name(voice(&body.data, which)))
    }

    fn volume(&self, body: &Body, volume: f64) -> f64 {
        if young(&body.data) {
            1.0
        } else {
            volume
        }
    }

    fn even_voice(&self) -> bool {
        true
    }

    fn ambient_wait(&self, body: &Body, interval: i32) -> i32 {
        if body.mob.riding.is_vehicle() {
            interval * 6
        } else {
            interval
        }
    }

    fn breathes(&self, body: &Body) -> bool {
        young(&body.data)
    }

    // ## Its lead

    fn leash_reach(&self) -> (f64, f64) {
        (10.0, 16.0)
    }

    fn follows_lead(&self) -> bool {
        false
    }

    fn quad_holder(&self) -> bool {
        true
    }

    fn own_change(&self, own: &mut Own, change: &dyn Opaque) {
        if !change.as_any().is::<Held>() {
            return;
        }
        match own.family_mut::<HappyOwn>() {
            Some(o) => o.holds = HOLDS,
            None => {
                own.family = Some(Box::new(HappyOwn {
                    holds: HOLDS,
                    ..HappyOwn::default()
                }));
            }
        }
    }

    fn pulled(&self, t: &mut Turn) {
        want(t, None);
        t.mob.body.mob.motion.control = Control::Wait;
    }

    // ## Its riders and its harness

    fn own_interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Option<Outcome> {
        if young(&i.mob.body.data) {
            return None;
        }
        if i.request.item_id().is_some() {
            match gear::use_on(i, a) {
                Outcome::Pass => {}
                done => return Some(done),
            }
        }
        if harnessed(&i.mob.body) && !i.request.sneaking {
            // `doPlayerRide`.
            return Some(Outcome::Done(Done {
                hand: Some(Hand::Keep),
                ride: true,
                ..Done::default()
            }));
        }
        Some(a.shared_interact(i))
    }

    fn uses_slot(&self, body: &Body, slot: Slot) -> bool {
        slot != Slot::Body || (living_mob::alive(&body.mob) && !young(&body.data))
    }

    fn takes_dispensed(&self, _body: &Body, slot: Slot) -> bool {
        slot == Slot::Body
    }

    fn drivable(&self, body: &Body) -> bool {
        harnessed(body) && !still(&body.data)
    }

    fn seats(&self, _body: &Body, _eye: f64) -> usize {
        4
    }

    /// `tickRidden`: a little of the way to where its driver looks, its nose
    /// half as far.
    fn ridden(&self, t: &mut Turn, yaw: f64, pitch: f64) {
        let old = t.mob.body.yaw as f32;
        let turn = fmath::wrap(f64::from(yaw as f32 - old)) as f32;
        let yaw = old + turn * 0.08;
        let body = &mut t.mob.body;
        body.yaw = f64::from(yaw % 360.0);
        body.head_yaw = f64::from(yaw);
        body.pitch = f64::from(pitch as f32 * 0.5 % 360.0);
        t.mind.body_yaw = f64::from(yaw);
    }

    /// `canBeCollidedWith` but by another it flies among.
    fn collider(&self, body: &Body, [x, y, z]: [f64; 3]) -> Option<[f64; 6]> {
        let solid = still(&body.data) && !young(&body.data) && living_mob::alive(&body.mob);
        solid.then(|| {
            let half = f64::from(self.size[0] / 2.0);
            let top = y + f64::from(self.size[1]);
            [x - half, y, z - half, x + half, top, z + half]
        })
    }

    fn precise(&self, body: &Body) -> bool {
        still(&body.data)
    }

    fn boarded(&self, body: &mut Body, on: bool) {
        body.data.set(STILL, Value::Int(if on { 0 } else { STAYS }));
    }

    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

/// One of its sounds.
fn voice(data: &FamilyData, which: &str) -> String {
    let who = if young(data) {
        "ghastling"
    } else {
        "happy_ghast"
    };
    format!("minecraft:entity.{who}.{which}")
}

// ## A ghastling's brain

impl BrainFamily for HappyGhast {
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
        let [wander] = brains::gates(uuid, [0x6A57]);
        let core = vec![
            bs::swim(0.8),
            animal::panic_with(animal::AnimalPanic {
                speed: 2.0,
                causes: "minecraft:panic_causes",
                flies: true,
            }),
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            animal::count_down(Mem::TemptationCooldownTicks),
        ];
        let follow = |whom| bs::baby_follow_eyes(3, 16, Speed::of(1.1), whom);
        let idle = vec![
            (
                1,
                animal::follow_temptation_with(animal::FollowTemptation {
                    speed: Speed::of(1.25),
                    close: (3.0, 3.0),
                    eyes: true,
                }),
            ),
            (2, follow(Mem::NearestVisiblePlayer)),
            (3, follow(Mem::NearestVisibleAdult)),
            (
                4,
                b::run_one(
                    vec![
                        (bs::fly_stroll(), 1),
                        (bs::walk_to_look_target(Test::Always, Speed::of(1.0), 3), 1),
                    ],
                    wander,
                    Conds::NONE,
                ),
            ),
        ];
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(TEMPTATIONS), 20),
                (Sensor::Family(ADULTS), 20),
                (Sensor::Players, 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::each(Activity::Idle, idle, Conds::NONE, &[]),
                Package::from(
                    Activity::Panic,
                    0,
                    Vec::new(),
                    Conds::new(&[(Mem::IsPanicking, Cond::Present)]),
                    &[],
                ),
            ],
            random,
            Some(&[Mem::IsPanicking, Mem::TemptationCooldownTicks]),
            &[],
        )
    }

    fn thinks(&self, t: &Turn) -> bool {
        young(t.data())
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Panic, Activity::Idle]);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        t.level.facts.sounds.id(&voice(t.data(), "ambient"))
    }

    /// `AdultSensorAnyType`, and the food it likes.
    fn scan(&self, t: &mut Turn, tag: u32) {
        if tag == TEMPTATIONS {
            return animal::temptations(t);
        }
        if !t.has(Mem::NearestVisibleLivingEntities) {
            return;
        }
        let adult = sensors::visible_closest(t, |_, e| match e {
            Entity::Mob(m) => self.followed.contains(&i32::from(m.type_id)) && !m.baby,
            _ => false,
        });
        t.remember_opt(
            Mem::NearestVisibleAdult,
            adult.map(|a| MemValue::Ref(a.reference)),
        );
    }

    fn young(&self, t: &Turn) -> bool {
        young(t.data())
    }
}
