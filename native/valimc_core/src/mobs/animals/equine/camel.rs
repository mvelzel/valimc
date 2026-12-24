//! Camels and camel husks (vanilla's `animal.camel` package, VMC-046d2):
//! what they do differently from the rest of the family. A camel thinks with
//! a brain, is tame from the start, sits and stands, carries two and dashes
//! instead of jumping.
//!
//! Its data beyond the family's: `pose_tick` (`LastPoseTick`: when it last
//! sat down, negative, or stood up), `pose` (`sitting` or `standing`) and
//! `dash`. Its dash's wait and the level's time as it last ticked, which its
//! seats and a hurt between ticks read, are its mind's (`EquineOwn`).
//!
//! Until it has stood up for 52 ticks it neither moves nor turns
//! (`refuses`); it sits down in 40.

use super::{change, feeding, own, put, Breed, Equine, EquineOwn, Of};
use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer};
use crate::mobs::ai::brain::behaviors::{self as bs, BabyFollowAdult, Pick, Speed, Test};
use crate::mobs::ai::brain::{Activity, Brain, BrainFamily, Cond, Conds, Mem, Package, Sensor};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath;
use crate::mobs::ai::think;
use crate::mobs::ai::turn::Turn;
use crate::mobs::animals::tamable::{self, flag};
use crate::mobs::animals::{self, age, age_up, can_age_up, can_fall_in_love, Animal, Species};
use crate::mobs::brains::animal::{self, AnimalPanic};
use crate::mobs::brains::gates;
use crate::mobs::combat::Place;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::gear;
use crate::mobs::kinds::interact::{Done, Hand, InteractEvent, Interaction, Outcome};
use crate::mobs::model::{Body, Control, FamilyData};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::Uuid;
use crate::mobs::term::Value;
use crate::physics::aabb::Aabb;
use std::any::Any;

/// How long it takes to sit down and to stand up.
const SITS: i64 = 40;
const STANDS: i64 = 52;
/// The ticks between two dashes, and those one lasts at least.
const DASH_WAIT: i32 = 55;
const DASH_LASTS: i32 = 50;
/// `RandomSitting(20)`.
const RESTS: i64 = 400;
/// How far it sinks (`SITTING_HEIGHT_DIFFERENCE`).
const SINKS: f32 = 1.43;
/// A grown one's height, and the width, height and eye height of one
/// sitting and of a young one.
const TALL: f32 = 2.375;
const SITTING: [f32; 3] = [1.7, TALL - SINKS, 0.845];
const YOUNG: [f32; 3] = [0.95, 1.4, 1.38];
const YOUNG_SITTING: [f32; 3] = [0.95, 0.425, 0.41];

const TEMPTATIONS: u32 = 1;
const REFUSES: u32 = 1;

impl Breed {
    /// `Camel`.
    pub fn camel(self) -> bool {
        matches!(self, Breed::Camel | Breed::CamelHusk)
    }
}

// ## Its pose

fn pose_tick(data: &FamilyData) -> i64 {
    super::int(data, "pose_tick")
}

fn sits_in(data: &FamilyData) -> bool {
    pose_tick(data) < 0
}

/// `isInPoseTransition` at `now`.
fn changing(data: &FamilyData, now: i64) -> bool {
    let since = now - pose_tick(data).abs();
    since < if sits_in(data) { SITS } else { STANDS }
}

/// `refuseToMove`.
fn refuses(data: &FamilyData, now: i64) -> bool {
    sits_in(data) || changing(data, now)
}

/// Whether it keeps its place, in its turn.
pub fn stays(t: &Turn) -> bool {
    refuses(t.data(), t.level.time)
}

/// The same between its turns, by the time of its last.
pub fn rooted(body: &Body) -> bool {
    refuses(&body.data, now(body))
}

fn now(body: &Body) -> i64 {
    let state = body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
    let own = state.and_then(|s| s.own.family::<EquineOwn>());
    own.map_or(0, |own| own.now)
}

fn pose(data: &mut FamilyData, sitting: bool, tick: i64) {
    let name = if sitting { "sitting" } else { "standing" };
    data.set("pose", Value::atom(name));
    data.set("pose_tick", Value::Int(tick));
}

/// `getDefaultDimensions`.
pub fn dimensions(body: &Body) -> Option<[f32; 3]> {
    match (age(&body.data) < 0, sits_in(&body.data)) {
        (true, true) => Some(YOUNG_SITTING),
        (true, false) => Some(YOUNG),
        (false, true) => Some(SITTING),
        (false, false) => None,
    }
}

/// Its sizes in the other pose.
fn target(t: &Turn) -> Option<[f64; 3]> {
    let young = age(t.data()) < 0;
    let size = match (young, sits_in(t.data())) {
        (true, true) => YOUNG,
        (true, false) => YOUNG_SITTING,
        (false, false) => SITTING,
        (false, true) => {
            let ty = t.level.facts.entities.get(t.type_id)?;
            [ty.width as f32, ty.height as f32, ty.eye_height as f32]
        }
    };
    Some(size.map(f64::from))
}

/// `canCamelChangePose`.
fn can_change(t: &Turn) -> bool {
    let Some([width, height, _]) = target(t) else {
        return false;
    };
    let [x, y, z] = t.pos();
    let half = width / 2.0;
    t.level.fits(&Aabb::new(
        [x - half, y, z - half],
        [x + half, y + height, z + half],
    ))
}

/// Its new sizes: rising to its full height may move one that has no floor.
fn resized(t: &mut Turn, to: Option<[f64; 3]>) {
    let Some([width, height, eye]) = to else {
        return;
    };
    if height > t.height {
        t.refit([t.width, t.height, t.eye], [width, height, eye]);
    } else {
        (t.width, t.height, t.eye) = (width, height, eye);
    }
}

fn act(t: &mut Turn) {
    let cell = t.block();
    t.effect(Effect::GameEvent {
        event: "entity_action",
        cell,
    });
}

fn voice(t: &mut Turn, breed: Breed, which: &str) {
    if let Some(id) = t.level.facts.sounds.id(&breed.sound(which, false)) {
        think::make_sound(t, id);
    }
}

/// `sitDown`.
fn sit_down(t: &mut Turn, breed: Breed) {
    if sits_in(t.data()) {
        return;
    }
    voice(t, breed, "sit");
    let to = target(t);
    let tick = -t.level.time;
    pose(&mut t.mob.body.data, true, tick);
    resized(t, to);
    act(t);
}

/// `standUp`.
fn stand_up(t: &mut Turn, breed: Breed) {
    if !sits_in(t.data()) {
        return;
    }
    voice(t, breed, "stand");
    let to = target(t);
    let tick = t.level.time;
    pose(&mut t.mob.body.data, false, tick);
    resized(t, to);
    act(t);
}

/// When one that stands since long stood up (`resetLastPoseChangeTickToFullStand`).
fn long_ago(now: i64) -> i64 {
    (now - STANDS - 1).max(0)
}

/// `standUpInstantly`.
fn up(t: &mut Turn) {
    let to = sits_in(t.data()).then(|| target(t)).flatten();
    let tick = long_ago(t.level.time);
    pose(&mut t.mob.body.data, false, tick);
    resized(t, to);
    act(t);
}

/// The same as a hurt lands on it; the room it takes it finds as it next
/// ticks.
pub fn hurt(body: &mut Body) {
    let sat = sits_in(&body.data);
    let tick = long_ago(now(body));
    pose(&mut body.data, false, tick);
    change(body, |own| own.struck |= sat);
}

/// `finalizeSpawn`'s: it stands.
pub fn spawned(t: &mut Turn) {
    let tick = long_ago(t.level.time);
    t.mob.body.data.set("pose_tick", Value::Int(tick));
}

/// One read from its record is in the pose it was saved in.
pub fn loaded(data: &mut FamilyData) {
    let tick = pose_tick(data);
    pose(data, tick < 0, tick);
    data.set("dash", Value::bool(false));
}

// ## Its tick

pub fn tick_start(t: &mut Turn) {
    let mut o = own(t);
    o.now = t.level.time;
    let struck = std::mem::take(&mut o.struck);
    put(t, o);
    if struck {
        let full = [t.width, t.height, t.eye];
        let was = if age(t.data()) < 0 {
            YOUNG_SITTING
        } else {
            SITTING
        };
        t.refit(was.map(f64::from), full);
    }
}

/// `tick` after its super: its dash, its head while it is rooted, and water
/// it does not sit in.
pub fn after_tick(t: &mut Turn, breed: Breed) {
    let mut o = own(t);
    let wet = t.in_water();
    let lands = t.on_ground() || wet || t.in_lava() || t.mob.body.mob.riding.is_passenger();
    if flag(t.data(), "dash") && o.dash_wait < DASH_LASTS && lands {
        t.mob.body.data.set("dash", Value::bool(false));
        o.dash_wait = waits(o.dash_wait);
    }
    if o.dash_wait > 0 {
        o.dash_wait -= 1;
        if o.dash_wait == 0 {
            // At its block, not at itself.
            let sound = breed.sound("dash_ready", false);
            if let Some(id) = t.level.facts.sounds.id(&sound) {
                let at = t.mob.position.map(|v| v.floor() + 0.5);
                t.effect(Effect::SoundAt {
                    id,
                    source: "neutral",
                    at,
                    volume: 1.0,
                    pitch: 1.0,
                });
            }
        }
    }
    put(t, o);
    if stays(t) {
        clamp_head(t);
    }
    if sits_in(t.data()) && wet {
        up(t);
    }
}

/// A change of its dash starts the wait for the next (`onSyncedDataUpdated`).
fn waits(wait: i32) -> i32 {
    if wait == 0 {
        DASH_WAIT
    } else {
        wait
    }
}

/// `clampHeadRotationToBody`.
fn clamp_head(t: &mut Turn) {
    let limit = t.hooks.max_yaw(t) as f32;
    let head = t.head() as f32;
    let delta = fmath::wrap(f64::from(t.mind.body_yaw as f32 - head)) as f32;
    let head = head + delta - delta.clamp(-limit, limit);
    t.mob.body.head_yaw = f64::from(head);
}

/// `CamelMoveControl`: one that wants to go somewhere stands up first.
pub fn move_control(t: &mut Turn, breed: Breed) {
    let goes = matches!(t.mob.body.mob.motion.control, Control::MoveTo { .. });
    if goes
        && t.mob.body.mob.leash.is_none()
        && sits_in(t.data())
        && !changing(t.data(), t.level.time)
        && can_change(t)
    {
        stand_up(t, breed);
    }
}

/// `onElasticLeashPull`.
pub fn pulled(t: &mut Turn, breed: Breed) {
    if sits_in(t.data()) && !changing(t.data(), t.level.time) && can_change(t) {
        stand_up(t, breed);
    }
}

/// `playStepSound`.
pub fn step(t: &mut Turn, breed: Breed, on: u16) {
    let facts = t.level.facts;
    let sand = facts
        .blocks
        .block_id(on)
        .is_some_and(|b| facts.block_tag(b, "minecraft:camel_sand_step_sound_blocks"));
    let volume = if breed == Breed::CamelHusk { 0.4 } else { 1.0 };
    let which = if sand { "step_sand" } else { "step" };
    t.sound(&breed.sound(which, false), fmath::f(volume), 1.0);
}

// ## Its riders

/// `getPassengerAttachmentPoint` on a body `height` high, not rotated: a
/// seat sinks and rises with its pose, the front one otherwise than the one
/// behind (`getBodyAnchorAnimationYOffset`).
pub fn seat(body: &Body, height: f64, place: Place) -> [f64; 3] {
    let data = &body.data;
    let young = age(data) < 0;
    let own = dimensions(body).map_or(TALL, |[_, height, _]| height);
    let scale = height as f32 / own * if young { 0.6 } else { 1.0 };
    let front = place.index == 0;
    let mut along: f32 = 0.5;
    if place.count > 1 {
        if !front {
            along = -0.7;
        }
        if place.animal {
            along += 0.2;
        }
    }
    let base = height - if young { 0.09375 } else { 0.375 };
    let sinks = scale * SINKS;
    let drop = sinks - scale * 0.2;
    let bottom = sinks - drop;
    let sits = sits_in(data);
    let now = now(body);
    let lerp = |part: f32, from: f32, to: f32| from + part * (to - from);
    let off = if changing(data, now) {
        let (lasts, half, flex) = match (sits, front) {
            (true, true) => (SITS, 28.0, 0.5),
            (true, false) => (SITS, 28.0, 0.1),
            (false, true) => (STANDS, 24.0, 0.6),
            (false, false) => (STANDS, 32.0, 0.35),
        };
        let lasts = lasts as f32;
        let time = ((now - pose_tick(data).abs()) as f32).clamp(0.0, lasts);
        let flex: f32 = sinks - flex * drop;
        let first = time < half;
        let part = if first {
            time / half
        } else {
            (time - half) / (lasts - half)
        };
        match (sits, first) {
            (true, true) => lerp(part, sinks, flex),
            (true, false) => lerp(part, flex, bottom),
            (false, true) => lerp(part, bottom - sinks, bottom - flex),
            (false, false) => lerp(part, bottom - flex, 0.0),
        }
    } else if sits {
        bottom
    } else {
        0.0
    };
    let up = (base + f64::from(off)) as f32;
    [0.0, f64::from(up), f64::from(along * scale)]
}

/// `handleStartJump`: its rider's client makes it dash.
pub fn dash(i: &mut Interaction, breed: Breed, volume: f64) -> Option<Vec<InteractEvent>> {
    if rooted(&i.mob.body) {
        return None;
    }
    let base = if age(&i.mob.body.data) < 0 { 1.5 } else { 1.0 };
    let pitch = f64::from(i.random().voice_pitch(base));
    let body = &mut i.mob.body;
    if !flag(&body.data, "dash") {
        body.data.set("dash", Value::bool(true));
        change(body, |own| own.dash_wait = waits(own.dash_wait));
    }
    Some(vec![InteractEvent::Sound {
        sound: i.sound(&breed.sound("dash", false)),
        source: "neutral",
        volume,
        pitch,
    }])
}

/// Whether a mob steers it (`isMobControlled`, a husk's alone).
fn mob_controlled(t: &Turn, breed: Breed) -> bool {
    let first = t.mob.body.mob.riding.passengers.first();
    breed == Breed::CamelHusk && first.is_some_and(|p| !p.player)
}

/// The same of a body.
pub fn carries_mob(body: &Body) -> bool {
    let first = body.mob.riding.passengers.first();
    first.is_some_and(|p| !p.player)
}

// ## A player's hand

impl<B: Of> Equine<B> {
    /// `Camel.mobInteract`.
    pub(super) fn camel_touched(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let baby = age(&i.mob.body.data) < 0;
        if i.request.sneaking && !baby {
            return Outcome::Done(Done {
                hand: Some(Hand::Keep),
                open: true,
                ..Done::default()
            });
        }
        match gear::use_on(i, a) {
            Outcome::Pass => {}
            done => return done,
        }
        let item = i.request.item_id();
        if i.rules.facts.animal.food(self.type_id, item) {
            return self.camel_fed(i);
        }
        if baby {
            return a.shared_interact(i);
        }
        if i.mob.body.mob.riding.passengers.len() >= 2 {
            return Outcome::Pass;
        }
        // `doPlayerRide`.
        i.mob.body.data.set("eating", Value::bool(false));
        Outcome::Done(Done {
            hand: Some(Hand::Keep),
            ride: true,
            ..Done::default()
        })
    }

    /// Its `handleEating`: all it eats does the same.
    fn camel_fed(&self, i: &mut Interaction) -> Outcome {
        let max = tamable::max_health(i.rules, self.type_id, &i.mob.body);
        let hurt = i.mob.body.mob.living.health.value < max;
        if hurt {
            feeding::heal(max, &mut i.mob.body, 2.0);
        }
        let data = &i.mob.body.data;
        let loves = age(data) == 0 && can_fall_in_love(data) && self.can_fall_in_love(data);
        let mut events = if loves {
            animals::feed_love(i.mob, i.request.player)
        } else {
            Vec::new()
        };
        let grows = can_age_up(&i.mob.body.data);
        if grows {
            // Where its happy particle is.
            for _ in 0..3 {
                i.random().double();
            }
            age_up(&mut i.mob.body.data, 10, false, 0);
        }
        if !(hurt || loves || grows) {
            return Outcome::Pass;
        }
        let pitch = f64::from((1.0 + i.spread(0.2)) as f32);
        events.push(InteractEvent::Sound {
            sound: i.sound(&B::BREED.sound("eat", false)),
            source: "neutral",
            volume: 1.0,
            pitch,
        });
        Outcome::Done(Done {
            hand: Some(Hand::Use(1)),
            swing: true,
            events,
            ..Done::default()
        })
    }
}

// ## Its brain

impl<B: Of> BrainFamily for Equine<B> {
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
        let [follow, wander] = gates(uuid, [0xCA1, 0xCA4]);
        let core = vec![
            bs::swim(0.8),
            animal::panic_with(CamelPanic(
                B::BREED,
                AnimalPanic {
                    speed: 4.0,
                    causes: "minecraft:panic_causes",
                    flies: false,
                },
            )),
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            animal::count_down(Mem::TemptationCooldownTicks),
            animal::count_down(Mem::GazeCooldownTicks),
        ];
        let follow_adult = BabyFollowAdult {
            min: 5,
            max: 16,
            speed: Speed::of(2.5),
            whom: Mem::NearestVisibleAdult,
            eyes: false,
        };
        let idle = vec![
            (0, bs::look_sometimes(Pick::Player, 6.0, (30, 60))),
            (1, animal::make_love(1.0, 2)),
            (
                2,
                b::run_one(
                    vec![
                        (animal::follow_temptation(Speed::of(2.5), (3.5, 2.5)), 1),
                        (bs::trigger_if(Test::Not(REFUSES), follow_adult), 1),
                    ],
                    follow,
                    Conds::NONE,
                ),
            ),
            (3, animal::look_around((150, 250), 30.0, (0.0, 0.0))),
            (
                4,
                b::run_one(
                    vec![
                        (bs::stroll(2.0, 10, 7, Test::Not(REFUSES)), 1),
                        (
                            bs::walk_to_look_target(Test::Not(REFUSES), Speed::of(2.0), 3),
                            1,
                        ),
                        (sitting(B::BREED), 1),
                        (b::do_nothing(30, 60), 1),
                    ],
                    wander,
                    Conds::new(&[(Mem::WalkTarget, Cond::Absent)]),
                ),
            ),
        ];
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(TEMPTATIONS), 20),
                (Sensor::NearestAdult, 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::each(Activity::Idle, idle, Conds::NONE, &[]),
            ],
            random,
            Some(&[
                Mem::IsPanicking,
                Mem::GazeCooldownTicks,
                Mem::TemptationCooldownTicks,
            ]),
            &[],
        )
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Idle]);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        let name = B::BREED.sound("ambient", false);
        t.level.facts.sounds.id(&name)
    }

    fn scan(&self, t: &mut Turn, _tag: u32) {
        animal::temptations(t);
    }

    fn test(&self, t: &mut Turn, _tag: u32) -> bool {
        stays(t)
    }

    fn young(&self, t: &Turn) -> bool {
        age(t.data()) < 0
    }
}

/// `CamelPanic`: it is on its feet at once.
#[derive(Clone, Debug, PartialEq)]
struct CamelPanic(Breed, AnimalPanic);

impl Timer for CamelPanic {
    fn extra(&mut self, t: &mut Turn) -> bool {
        self.1.extra(t) && !mob_controlled(t, self.0)
    }

    fn start(&mut self, t: &mut Turn) {
        up(t);
        self.1.start(t);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        self.1.still(t)
    }

    fn tick(&mut self, t: &mut Turn) {
        self.1.tick(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.1.stop(t);
    }
}

/// `RandomSitting`: down, or up again.
#[derive(Clone, Debug, PartialEq)]
struct Sitting(Breed);

fn sitting(breed: Breed) -> Box<dyn Behavior> {
    b::timed(Conds::NONE, 60, 60, Sitting(breed))
}

impl Timer for Sitting {
    fn extra(&mut self, t: &mut Turn) -> bool {
        let riding = &t.mob.body.mob.riding;
        let steered = riding.controller.is_some() || riding.driven.is_some();
        !t.in_water()
            && t.level.time - pose_tick(t.data()).abs() >= RESTS
            && t.mob.body.mob.leash.is_none()
            && t.on_ground()
            && !steered
            && can_change(t)
    }

    fn start(&mut self, t: &mut Turn) {
        if sits_in(t.data()) {
            stand_up(t, self.0);
        } else if !t.has(Mem::IsPanicking) {
            sit_down(t, self.0);
        }
    }
}
