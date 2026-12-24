//! Sniffers (vanilla's `Sniffer` and `SnifferAi`, VMC-043l1): an animal with
//! a brain that sniffs out ancient seeds.
//!
//! - **Digging**: at ease on the ground, a grown one scents, or sniffs and
//!   picks a place it can dig (`sniffer_diggable_block`) that it has not dug
//!   among its last 21, walks there with its nose down, digs for eight
//!   seconds and rises. A seed drops at its snout six seconds in. Done, it is
//!   glad, and sniffs no more for eight minutes.
//! - **What stops it**: panic, food held out, love, water, a lead, a ride.
//! - **Breeding** leaves an egg item where the parent stands (the egg's block
//!   hatches, `SnifferEgg` in Elixir); a snifflet takes 48,000 ticks to grow.
//! - Its state is not saved: one restored stands idle, with its cooldown and
//!   the places it dug.

use super::animal::{self, AnimalPanic, FollowTemptation, MakeLove};
use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer};
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Global, Mem, MemValue, Package, Sensor, Tracker,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::hooks::Tag;
use crate::mobs::ai::navigation;
use crate::mobs::ai::random_pos;
use crate::mobs::ai::resize;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::animals::{age, item, Animal, Species};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{InteractEvent, Interaction};
use crate::mobs::kinds::{NavSpec, Registered};
use crate::mobs::living::items::new_stack;
use crate::mobs::model::{Body, Control, FamilyData};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::Uuid;
use crate::mobs::term::{Atom, Value};
use crate::physics::aabb::Aabb;
use crate::physics::support;
use crate::physics::table::Context;
use std::any::Any;

pub const SNIFFER: &str = "minecraft:sniffer";

/// `Sniffer.State`, by its id.
pub const IDLING: i64 = 0;
pub const FEELING_HAPPY: i64 = 1;
pub const SCENTING: i64 = 2;
pub const SNIFFING: i64 = 3;
pub const SEARCHING: i64 = 4;
pub const DIGGING: i64 = 5;
pub const RISING: i64 = 6;

/// `SNIFFING_COOLDOWN_TICKS`.
const COOLDOWN: i64 = 9600;
/// `DIGGING_DROP_SEED_OFFSET_TICKS`.
const SEED_AFTER: i64 = 120;
/// How many places it dug it keeps, the newest aside.
const EXPLORED: usize = 20;

const TEMPTATIONS: u32 = 1;

/// What it keeps beyond its data: whether its move control was ever given a
/// speed (`getSpeedModifier`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SnifferOwn {
    pub walked: bool,
}

pub struct Sniffer {
    egg: i32,
    eat: i32,
    /// Its width, height and eye height digging.
    digging: [f32; 3],
}

impl Sniffer {
    pub fn new(facts: &MobFacts) -> Result<Sniffer, String> {
        let ty = facts
            .entities
            .id(SNIFFER)
            .and_then(|id| facts.entities.get(id))
            .ok_or("no sniffer")?;
        Ok(Sniffer {
            egg: item(facts, "minecraft:sniffer_egg").ok_or("no sniffer egg")?,
            eat: super::sound(facts, "minecraft:entity.sniffer.eat")?,
            digging: [ty.width as f32, ty.height as f32 - 0.4, 0.81],
        })
    }
}

fn state(data: &FamilyData) -> i64 {
    data.get("state").and_then(Value::as_int).unwrap_or(IDLING)
}

/// `transitionTo`, with its sounds; digging sets when the seed drops.
fn switch(t: &mut Turn, to: i64) {
    let sound = match to {
        FEELING_HAPPY => Some(("minecraft:entity.sniffer.happy", 1.0)),
        SCENTING if age(t.data()) < 0 => Some(("minecraft:entity.sniffer.scenting", 1.3)),
        SCENTING => Some(("minecraft:entity.sniffer.scenting", 1.0)),
        SNIFFING => Some(("minecraft:entity.sniffer.sniffing", 1.0)),
        RISING => Some(("minecraft:entity.sniffer.digging_stop", 1.0)),
        _ => None,
    };
    if let Some((name, pitch)) = sound {
        t.play(name, 1.0, pitch);
    }
    let from = state(t.data());
    t.mob.body.data.set("state", Value::Int(to));
    // Rising to its full height moves one in the air.
    if from == DIGGING && to != DIGGING {
        let full = t.level.facts.entities.get(t.type_id);
        if let Some(full) = full.map(|e| [e.width, e.height, e.eye_height]) {
            resize::refresh(t, full);
        }
    }
    if to == DIGGING {
        let at = t.mind.tick + SEED_AFTER;
        t.mob.body.data.set("seed_at", Value::Int(at));
        t.effect(Effect::Event(63));
    }
}

/// `resetSniffing`.
fn reset(t: &mut Turn) {
    t.forget(Mem::SnifferDigging);
    t.forget(Mem::SnifferSniffingTarget);
    switch(t, IDLING);
}

fn in_love(t: &Turn) -> bool {
    t.data().in_love().unwrap_or(0) > 0
}

fn rides(t: &Turn) -> bool {
    t.mob.body.mob.riding.vehicle.is_some()
}

/// `canSniff`.
fn can_sniff(t: &Turn) -> bool {
    !t.has(Mem::TemptingPlayer)
        && !t.has(Mem::IsPanicking)
        && !t.in_water()
        && !in_love(t)
        && t.on_ground()
        && !rides(t)
        && t.mob.body.mob.leash.is_none()
}

/// `getHeadBlock`: the block at its snout, a bit above its feet.
fn head_block(t: &Turn) -> [i32; 3] {
    let [x, _, z] = fmath::direction(t.pitch(), t.yaw());
    fmath::block([t.x() + x * 2.25, t.y() + f(0.2), t.z() + z * 2.25])
}

/// `canDig()`.
fn can_dig(t: &mut Turn) -> bool {
    if t.has(Mem::IsPanicking)
        || t.has(Mem::TemptingPlayer)
        || age(t.data()) < 0
        || t.in_water()
        || !t.on_ground()
        || rides(t)
    {
        return false;
    }
    let [x, y, z] = head_block(t);
    diggable(t, [x, y - 1, z])
}

/// `canDig(pos)`: diggable, not dug before, and in its reach.
fn diggable(t: &mut Turn, pos: [i32; 3]) -> bool {
    let facts = t.level.facts;
    let ground = t
        .level
        .block(pos)
        .and_then(|s| facts.blocks.block_id(s))
        .is_some_and(|b| facts.block_tag(b, "minecraft:sniffer_diggable_block"));
    let new = match t.memory(Mem::SnifferExploredPositions) {
        Some(MemValue::Globals(dug)) => !dug
            .iter()
            .any(|g| g.pos == pos && g.dimension == t.level.dimension),
        _ => true,
    };
    ground && new && navigation::path_to(t, pos.map(f64::from), 1).is_some_and(|path| path.reached)
}

/// `calculateDigPosition`: the first of five random places, each farther
/// off, whose floor it can dig.
fn dig_position(t: &mut Turn) -> Option<[i32; 3]> {
    (0..5).find_map(|i| {
        let [x, y, z] = fmath::block(random_pos::land(t, 10 + 2 * i, 3)?);
        let inside = t.level.border.is_none_or(|[x0, z0, x1, z1]| {
            let (x, z) = (x as f64, z as f64);
            x >= x0 && x < x1 && z >= z0 && z < z1
        });
        let below = [x, y - 1, z];
        (inside && diggable(t, below)).then_some(below)
    })
}

/// `getOnPos`: the block that holds it up.
fn on_pos(t: &Turn) -> [i32; 3] {
    let level = &*t.level;
    let half = t.width / 2.0;
    let body = Aabb::new(
        [t.x() - half, t.y(), t.z() - half],
        [t.x() + half, t.y() + t.height, t.z() + half],
    );
    let held = support::supporting(
        level.blocks,
        level.physics,
        &body,
        t.pos(),
        [0.0; 3],
        &Context::default(),
    );
    match held {
        Ok(Some(held)) => held,
        _ => fmath::block([t.x(), t.y() - f(1.0e-5), t.z()]),
    }
}

/// `storeExploredPosition`: the newest first.
fn explored(t: &mut Turn, pos: [i32; 3]) {
    let mut dug = vec![Global {
        dimension: t.level.dimension.clone(),
        pos,
    }];
    if let Some(MemValue::Globals(old)) = t.memory(Mem::SnifferExploredPositions) {
        dug.extend(old.iter().take(EXPLORED).cloned());
    }
    t.remember(Mem::SnifferExploredPositions, MemValue::Globals(dug));
}

impl Species for Sniffer {
    fn quad_lead(&self) -> bool {
        true
    }

    const TYPE: &'static str = SNIFFER;
    const MODULE: &'static str = "Valimc.Entity.Animals.Sniffer";

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        Registered::default()
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        vec![
            (Atom::from_static("state"), Value::Int(IDLING)),
            (Atom::from_static("seed_at"), Value::Int(0)),
        ]
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        vec![
            (
                Atom::from_static("sniffer_state"),
                Value::Int(state(data)),
                Value::Int(IDLING),
            ),
            (
                Atom::from_static("sniffer_drop_seed_at_tick"),
                data.get("seed_at").cloned().unwrap_or(Value::Int(0)),
                Value::Int(0),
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

    fn navigation(&self) -> NavSpec {
        NavSpec {
            can_float: true,
            ..NavSpec::default()
        }
    }

    fn baby_age(&self) -> i64 {
        -48_000
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        (state(&body.data) == DIGGING && age(&body.data) >= 0).then_some(self.digging)
    }

    fn water_cost(&self, t: &Turn) -> Option<f64> {
        (t.mob.body.mob.living.fire_ticks > 0 || t.in_water()).then_some(0.0)
    }

    fn leaps(&self, body: &Body) -> bool {
        let walked = body
            .mob
            .ai
            .as_ref()
            .and_then(|m| m.state.as_ref())
            .and_then(|s| s.own.family::<SnifferOwn>())
            .is_some_and(|own| own.walked);
        walked || walks(&body.mob.motion.control)
    }

    fn dies(&self, body: &mut Body) {
        body.data.set("state", Value::Int(IDLING));
    }

    /// `tick` before its super: digging, a vibration every ten ticks and the
    /// seed on its tick.
    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        if state(t.data()) != DIGGING {
            return;
        }
        let tick = t.mind.tick + 1;
        let cell = head_block(t);
        if tick % 10 == 0 {
            t.effect(Effect::GameEvent {
                event: "entity_action",
                cell,
            });
        }
        if t.data().get("seed_at").and_then(Value::as_int) == Some(tick) {
            // The item's own random launches it.
            let mut own = LegacyRandom::new(t.next_seed());
            let a = own.double();
            let b = own.double();
            t.effect(Effect::ThrowGift {
                table: "minecraft:gameplay/sniffer_digging".to_owned(),
                from: cell.map(f64::from),
                velocity: [a * 0.2 - 0.1, 0.2, b * 0.2 - 0.1],
            });
            t.sound("minecraft:entity.sniffer.drop_seed", 1.0, 1.0);
        }
    }

    /// `playEatingSound`: by `Animal.mobInteract`, then by its own.
    fn eat_sounds(&self, i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        // The level's random in vanilla: its own is not drawn on.
        let mut level = LegacyRandom::new(i.random().clone().long());
        Some(
            (0..2)
                .map(|_| InteractEvent::Sound {
                    sound: self.eat,
                    source: "neutral",
                    volume: 1.0,
                    pitch: f(f(0.8) + f(level.float() as f64 * f(f(1.2) - f(0.8)))),
                })
                .collect(),
        )
    }

    /// `canMate`: both at ease.
    fn can_mate(&self, t: &Turn, partner: &Seen) -> bool {
        let at_ease = |s| matches!(s, IDLING | SCENTING | FEELING_HAPPY);
        at_ease(state(t.data()))
            && t.sensing
                .mob(&partner.uuid())
                .and_then(|m| m.extra.data.as_ref())
                .is_some_and(|d| at_ease(state(d)))
    }

    /// `spawnChildFromBreeding`: an egg to place.
    fn breed(&self, a: &Animal<Self>, t: &mut Turn, _breeding: Option<Tag>, partner: &Seen) {
        let mut own = LegacyRandom::new(t.next_seed());
        let x = own.double() * 0.2 - 0.1;
        let z = own.double() * 0.2 - 0.1;
        a.bred(t, partner, None);
        let one = t.float();
        let two = t.float();
        let pitch = f(f(f(one - two) * f(0.2)) + 0.5);
        t.sound("minecraft:block.sniffer_egg.plop", 1.0, pitch);
        t.effect(Effect::Throw(Value::tuple([
            new_stack(self.egg, 1, None),
            Value::vec3(t.pos()),
            Value::vec3([x, 0.2, z]),
        ])));
    }

    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

fn walks(control: &Control) -> bool {
    matches!(control, Control::MoveTo { speed, .. } if *speed > 0.0)
}

// ## Its brain

impl BrainFamily for Sniffer {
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
        let [wander] = super::gates(uuid, [0x5F1]);
        let core = vec![
            bs::swim(0.8),
            animal::panic_with(Interrupts(AnimalPanic {
                speed: 2.0,
                causes: "minecraft:panic_causes",
                flies: false,
            })),
            bs::move_sink(500, 700),
            animal::count_down(Mem::TemptationCooldownTicks),
        ];
        let idle = vec![
            (
                0,
                animal::make_love_with(Interrupts(MakeLove {
                    speed: 1.0,
                    close: 2,
                    at: 0,
                })),
            ),
            (
                1,
                animal::follow_temptation_with(Interrupts(FollowTemptation {
                    speed: Speed::of(1.25),
                    close: (3.5, 2.5),
                    eyes: false,
                })),
            ),
            (2, bs::look_sink(45, 90)),
            (
                3,
                b::timed(
                    Conds::new(&[(Mem::SnifferHappy, Cond::Present)]),
                    40,
                    100,
                    FeelingHappy,
                ),
            ),
            (
                4,
                b::run_one(
                    vec![
                        (bs::walk_to_look_target(Test::Always, Speed::of(1.0), 3), 2),
                        (scenting(), 1),
                        (sniffing(), 1),
                        (bs::look_target(Pick::Player, 6.0), 1),
                        (bs::stroll(1.0, 10, 7, Test::Always), 1),
                        (b::do_nothing(5, 20), 2),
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
                (Sensor::Players, 20),
                (Sensor::Family(TEMPTATIONS), 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::each(
                    Activity::Idle,
                    idle,
                    Conds::new(&[(Mem::SnifferDigging, Cond::Absent)]),
                    &[],
                ),
                Package::each(
                    Activity::Sniff,
                    vec![(0, searching())],
                    Conds::new(&[
                        (Mem::IsPanicking, Cond::Absent),
                        (Mem::SnifferSniffingTarget, Cond::Present),
                        (Mem::WalkTarget, Cond::Present),
                    ]),
                    &[],
                ),
                Package::each(
                    Activity::Dig,
                    vec![(0, digging()), (0, finished())],
                    Conds::new(&DIG),
                    &[],
                ),
            ],
            random,
            Some(&[
                Mem::IsPanicking,
                Mem::SniffCooldown,
                Mem::SnifferExploredPositions,
                Mem::TemptationCooldownTicks,
            ]),
            &[],
        )
    }

    /// One restored stands idle: vanilla saves no state.
    fn started(&self, t: &mut Turn) {
        t.mob.body.data.set("state", Value::Int(IDLING));
        t.mob.body.data.set("seed_at", Value::Int(0));
    }

    fn update_activity(&self, t: &mut Turn) {
        if walks(&t.mob.body.mob.motion.control) && t.mind.own.family.is_none() {
            t.mind.own.family = Some(Box::new(SnifferOwn { walked: true }));
        }
        t.first_valid(&[Activity::Dig, Activity::Sniff, Activity::Idle]);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        if matches!(state(t.data()), DIGGING | SEARCHING) {
            return None;
        }
        let name = t.facts.ambient_sound.as_deref()?;
        t.level.facts.sounds.id(name)
    }

    fn scan(&self, t: &mut Turn, _tag: u32) {
        animal::temptations(t);
    }

    fn young(&self, t: &Turn) -> bool {
        age(t.data()) < 0
    }
}

// ## Its behaviours

/// One that starts by leaving whatever it sniffed at (`resetSniffing`).
#[derive(Clone, Debug, PartialEq)]
struct Interrupts<T>(T);

impl<T: Timer> Timer for Interrupts<T> {
    fn name(&self) -> &'static str {
        self.0.name()
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        self.0.extra(t)
    }

    fn start(&mut self, t: &mut Turn) {
        reset(t);
        self.0.start(t);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        self.0.still(t)
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }
}

#[derive(Clone, Debug, PartialEq)]
struct FeelingHappy;

impl Timer for FeelingHappy {
    fn name(&self) -> &'static str {
        "FeelingHappy"
    }

    fn still(&mut self, _t: &mut Turn) -> bool {
        true
    }

    fn start(&mut self, t: &mut Turn) {
        switch(t, FEELING_HAPPY);
    }

    fn stop(&mut self, t: &mut Turn) {
        switch(t, IDLING);
        t.forget(Mem::SnifferHappy);
    }
}

#[derive(Clone, Debug, PartialEq)]
struct Scenting;

fn scenting() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::IsPanicking, Cond::Absent),
            (Mem::SnifferDigging, Cond::Absent),
            (Mem::SnifferSniffingTarget, Cond::Absent),
            (Mem::SnifferHappy, Cond::Absent),
            (Mem::BreedTarget, Cond::Absent),
        ]),
        40,
        80,
        Scenting,
    )
}

impl Timer for Scenting {
    fn name(&self) -> &'static str {
        "Scenting"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        !t.has(Mem::TemptingPlayer)
    }

    fn still(&mut self, _t: &mut Turn) -> bool {
        true
    }

    fn start(&mut self, t: &mut Turn) {
        switch(t, SCENTING);
    }

    fn stop(&mut self, t: &mut Turn) {
        switch(t, IDLING);
    }
}

/// `Sniffing`: done, it knows where to dig.
#[derive(Clone, Debug, PartialEq)]
struct Sniffing;

fn sniffing() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::WalkTarget, Cond::Absent),
            (Mem::SnifferSniffingTarget, Cond::Absent),
            (Mem::SniffCooldown, Cond::Absent),
        ]),
        40,
        80,
        Sniffing,
    )
}

impl Timer for Sniffing {
    fn name(&self) -> &'static str {
        "Sniffing"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        age(t.data()) >= 0 && can_sniff(t)
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        can_sniff(t)
    }

    fn start(&mut self, t: &mut Turn) {
        switch(t, SNIFFING);
    }

    fn ended(&mut self, t: &mut Turn, timed_out: bool) {
        switch(t, IDLING);
        if !timed_out {
            return;
        }
        if let Some(pos) = dig_position(t) {
            t.remember(Mem::SnifferSniffingTarget, MemValue::Pos(pos));
            t.remember(Mem::WalkTarget, bs::walk(Tracker::block(pos), f(1.25), 0));
        }
    }
}

/// `Searching`: nose down to where it will dig.
#[derive(Clone, Debug, PartialEq)]
struct Searching;

fn searching() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::WalkTarget, Cond::Present),
            (Mem::IsPanicking, Cond::Absent),
            (Mem::SnifferSniffingTarget, Cond::Present),
        ]),
        600,
        600,
        Searching,
    )
}

impl Timer for Searching {
    fn name(&self) -> &'static str {
        "Searching"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        can_sniff(t)
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        if !can_sniff(t) {
            switch(t, IDLING);
            return false;
        }
        let walk = t.mem_walk().and_then(|w| bs::block(t, &w.target));
        match (walk, t.memory(Mem::SnifferSniffingTarget)) {
            (Some(walk), Some(MemValue::Pos(target))) => walk == *target,
            _ => false,
        }
    }

    fn start(&mut self, t: &mut Turn) {
        switch(t, SEARCHING);
    }

    fn stop(&mut self, t: &mut Turn) {
        if can_dig(t) && can_sniff(t) {
            t.remember(Mem::SnifferDigging, MemValue::True);
        }
        t.forget(Mem::WalkTarget);
        t.forget(Mem::SnifferSniffingTarget);
    }
}

const DIG: [(Mem, Cond); 3] = [
    (Mem::IsPanicking, Cond::Absent),
    (Mem::WalkTarget, Cond::Absent),
    (Mem::SnifferDigging, Cond::Present),
];

#[derive(Clone, Debug, PartialEq)]
struct Digging;

fn digging() -> Box<dyn Behavior> {
    let [a, b, c] = DIG;
    b::timed(
        Conds::new(&[a, b, c, (Mem::SniffCooldown, Cond::Absent)]),
        160,
        180,
        Digging,
    )
}

impl Timer for Digging {
    fn name(&self) -> &'static str {
        "Digging"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        can_sniff(t)
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.has(Mem::SnifferDigging) && can_dig(t) && !in_love(t)
    }

    fn start(&mut self, t: &mut Turn) {
        switch(t, DIGGING);
    }

    fn ended(&mut self, t: &mut Turn, timed_out: bool) {
        if timed_out {
            t.remember_for(Mem::SniffCooldown, MemValue::True, COOLDOWN);
        } else {
            reset(t);
        }
    }
}

/// `FinishedDigging`: it rises, and is glad.
#[derive(Clone, Debug, PartialEq)]
struct Finished;

fn finished() -> Box<dyn Behavior> {
    let [a, b, c] = DIG;
    b::timed(
        Conds::new(&[a, b, c, (Mem::SniffCooldown, Cond::Present)]),
        40,
        40,
        Finished,
    )
}

impl Timer for Finished {
    fn name(&self) -> &'static str {
        "FinishedDigging"
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.has(Mem::SnifferDigging)
    }

    fn start(&mut self, t: &mut Turn) {
        switch(t, RISING);
    }

    fn ended(&mut self, t: &mut Turn, timed_out: bool) {
        switch(t, IDLING);
        if timed_out {
            let pos = on_pos(t);
            explored(t, pos);
        }
        t.forget(Mem::SnifferDigging);
        t.remember(Mem::SnifferHappy, MemValue::True);
    }
}
