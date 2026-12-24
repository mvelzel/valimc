//! Armadillos (vanilla's `Armadillo` and `ArmadilloAi`, VMC-043k): an animal
//! with a brain that rolls up from what scares it.
//!
//! - **Its shell**: unless it panics, swims, rides or is leashed, an undead,
//!   a sprinting or riding player, or who last hurt it within seven blocks is
//!   danger for 80 ticks. On the ground it rolls up (10 ticks), lies in its
//!   shell, peeks out while the danger stays, and unrolls (30 ticks) as it
//!   passes. Rolled up it takes a hit of one less halved, does not turn,
//!   walk, fall in love or let itself be fed.
//! - **Hurt** by a living thing it rolls up at once; by fire, lava and the
//!   like (`panic_environmental_causes`) it rolls out and runs.
//! - **Scutes**: an adult sheds one every five to ten minutes; a brush takes
//!   one, wearing the brush by 16.
//! - **Idle**: looking at players, breeding, following food (closer as a
//!   baby) or its parent, looking around and strolling.

use super::animal::{self, AnimalPanic};
use crate::mobs::ai::brain::behavior::{self as b, Timer, Trigger};
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Sensor,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::navigation;
use crate::mobs::ai::turn::Turn;
use crate::mobs::animals::{age, Animal, Eating, Species};
use crate::mobs::combat::{self, Event, Hit, Rules, SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Done, Drop, Hand, InteractEvent, Interaction, Launch, Outcome};
use crate::mobs::kinds::{NavSpec, Registered};
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{self, Entity, Uuid};
use crate::mobs::term::{Atom, Value};
use std::any::Any;

pub const ARMADILLO: &str = "minecraft:armadillo";

/// `ArmadilloState`, by its id.
pub const IDLE: i64 = 0;
pub const ROLLING: i64 = 1;
pub const SCARED: i64 = 2;
pub const UNROLLING: i64 = 3;
/// `animationDuration`, by state.
const DURATION: [i64; 4] = [0, 10, 50, 30];

/// The damage it panics from.
const PANIC: &str = "minecraft:panic_environmental_causes";

// Its sensor and test (tags).
const SCARE: u32 = 1;
const UNROLLED: u32 = 1;

/// What it keeps beyond its saved state (`Mind.own`): the ticks in its state.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ArmadilloOwn {
    pub ticks: i64,
}

pub struct Armadillo {
    brush: Option<i32>,
    brush_sound: i32,
    eat: i32,
}

impl Armadillo {
    pub fn new(facts: &MobFacts) -> Result<Armadillo, String> {
        Ok(Armadillo {
            brush: crate::mobs::animals::item(facts, "minecraft:brush"),
            brush_sound: super::sound(facts, "minecraft:entity.armadillo.brush")?,
            eat: super::sound(facts, "minecraft:entity.armadillo.eat")?,
        })
    }
}

pub fn state(data: &FamilyData) -> i64 {
    data.get("state").and_then(Value::as_int).unwrap_or(IDLE)
}

/// `isScared`.
pub fn scared(data: &FamilyData) -> bool {
    state(data) != IDLE
}

fn in_state(t: &Turn) -> i64 {
    t.mind.own.family::<ArmadilloOwn>().map_or(0, |o| o.ticks)
}

/// `switchToState`: another state counts its ticks from none.
fn switch(t: &mut Turn, to: i64) {
    if state(t.data()) != to {
        t.mob.body.data.set("state", Value::Int(to));
        t.mind.own.family = Some(Box::new(ArmadilloOwn::default()));
    }
}

fn voice(data: &FamilyData) -> f32 {
    if age(data) < 0 {
        1.5
    } else {
        1.0
    }
}

/// `canStayRolledUp`.
fn may_roll(body: &Body, panicking: bool) -> bool {
    let mob = &body.mob;
    !panicking
        && mob.motion.water <= 0.0
        && mob.motion.lava <= 0.0
        && mob.leash.is_none()
        && mob.riding.vehicle.is_none()
        && mob.riding.passengers.is_empty()
}

fn panicking(t: &Turn) -> bool {
    t.has(Mem::IsPanicking)
}

/// `stopInPlace` beyond its navigation.
fn stop_in_place(body: &mut Body) {
    let motion = &mut body.mob.motion;
    motion.strafe = 0.0;
    motion.up = 0.0;
    motion.forward = 0.0;
    motion.speed = 0.0;
    body.velocity = [0.0; 3];
}

fn roll_up(t: &mut Turn) {
    if scared(t.data()) {
        return;
    }
    navigation::stop(t);
    stop_in_place(&mut t.mob.body);
    t.mob.body.data.set_in_love(0);
    let base = voice(t.data());
    t.make_sound("minecraft:entity.armadillo.roll", base);
    switch(t, ROLLING);
}

fn roll_out(t: &mut Turn) {
    if scared(t.data()) {
        let base = voice(t.data());
        t.make_sound("minecraft:entity.armadillo.unroll_finish", base);
        switch(t, IDLE);
    }
}

/// `pickNextScuteDropTime` from `n` of 6,000.
fn next_scute(n: i64) -> Value {
    Value::Int(6000 + n)
}

impl Species for Armadillo {
    const TYPE: &'static str = ARMADILLO;
    const MODULE: &'static str = "Valimc.Entity.Animals.Armadillo";

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        Registered::default()
    }

    // Its next scute is drawn on its first step (`UNDRAWN`): vanilla's
    // constructor draws from a random it never seeds.
    fn defaults(&self) -> Vec<(Atom, Value)> {
        vec![
            (Atom::from_static("state"), Value::Int(IDLE)),
            (Atom::from_static("scute_time"), Value::Int(UNDRAWN)),
        ]
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        vec![(
            Atom::from_static("armadillo_state"),
            Value::Int(state(data)),
            Value::Int(IDLE),
        )]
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

    /// `customServerAiStep` after its brain: the scute timer.
    fn server_ai_step(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        let time = t
            .data()
            .get("scute_time")
            .and_then(Value::as_int)
            .unwrap_or(UNDRAWN);
        let mut next = Value::Int(time - 1);
        if time == UNDRAWN {
            let n = t.next_seed().rem_euclid(6000);
            next = next_scute(n);
        } else if time - 1 <= 0 && age(t.data()) >= 0 && t.level.rules.mob_drops {
            // The item's own random launches it.
            let mut item = LegacyRandom::new(t.next_seed());
            let a = item.double();
            let b = item.double();
            t.effect(Effect::Gift {
                table: "minecraft:gameplay/armadillo_shed".to_owned(),
                velocity: [a * 0.2 - 0.1, 0.2, b * 0.2 - 0.1],
            });
            let x = t.float();
            let y = t.float();
            let pitch = f(f(f(x - y) * f(0.2)) + 1.0);
            t.sound("minecraft:entity.armadillo.scute_drop", 1.0, pitch);
            let n = t.int(6000);
            next = next_scute(n.into());
        }
        t.mob.body.data.set("scute_time", next);
        false
    }

    /// `tick` after its super: rolled up its head stays with its body.
    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        if scared(t.data()) {
            t.mob.body.head_yaw = t.mind.body_yaw;
        }
        let ticks = in_state(t) + 1;
        t.mind.own.family = Some(Box::new(ArmadilloOwn { ticks }));
    }

    fn max_yaw(&self, t: &Turn) -> Option<f64> {
        scared(t.data()).then_some(0.0)
    }

    fn holds_body(&self, t: &Turn) -> bool {
        scared(t.data())
    }

    fn sound(&self, _a: &Animal<Self>, body: &Body, which: SoundKind) -> Option<SoundRef> {
        (which == SoundKind::Hurt && scared(&body.data))
            .then(|| SoundRef::Name("minecraft:entity.armadillo.hurt_reduced".to_owned()))
    }

    /// `hurtServer` rolled up: one less, halved.
    fn taken(&self, body: &Body, hit: &Hit) -> Option<Hit> {
        scared(&body.data).then(|| Hit {
            amount: f(f(f(hit.amount) - 1.0) / 2.0),
            ..hit.clone()
        })
    }

    /// `actuallyHurt`: danger from whoever hurt it, which rolls it up; the
    /// damage it panics from rolls it out.
    fn landed(
        &self,
        rules: &Rules,
        body: &mut Body,
        uuid: &Uuid,
        hit: &Hit,
        events: &mut Vec<Event>,
    ) {
        if body.mob.no_ai {
            return;
        }
        let now = scared(&body.data);
        let to = if hit.attacker.is_some() {
            let brain = body
                .mob
                .ai
                .as_mut()
                .and_then(|m| m.state.as_mut())
                .and_then(|s| s.brain.as_deref_mut());
            let mut panics = false;
            if let Some(brain) = brain {
                brain
                    .memories
                    .set(Mem::DangerDetectedRecently, MemValue::True, Some(80));
                panics = brain.memories.has(Mem::IsPanicking);
            }
            if now || !may_roll(body, panics) {
                return;
            }
            ROLLING
        } else if now && rules.facts.damage_tag(hit.source, PANIC) {
            IDLE
        } else {
            return;
        };
        let name = if to == ROLLING {
            stop_in_place(body);
            body.data.set_in_love(0);
            if let Some(s) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
                s.navigation.path = None;
            }
            "minecraft:entity.armadillo.roll"
        } else {
            "minecraft:entity.armadillo.unroll_finish"
        };
        body.data.set("state", Value::Int(to));
        if let Some(s) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
            s.own.family = Some(Box::new(ArmadilloOwn::default()));
        }
        let pitch = combat::random(&mut body.mob, uuid).voice_pitch(voice(&body.data));
        if let Some(ty) = rules.of(&body.entity_type) {
            events.push(Event::Sound {
                sound: SoundRef::Name(name.to_owned()),
                source: rules.facts.combat.mob_sounds(ty.id).source,
                volume: rules.facts.ai.mob(ty.id).map_or(1.0, |m| m.volume),
                pitch: pitch as f64,
            });
        }
    }

    fn can_fall_in_love(&self, data: &FamilyData) -> bool {
        !scared(data)
    }

    /// `mobInteract`: a brush takes a scute off an adult; rolled up it lets
    /// nothing else be done to it.
    fn interact(&self, _a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let data = &i.mob.body.data;
        if i.request.item_id().is_some() && i.request.item_id() == self.brush && age(data) >= 0 {
            let drops = (i.loot)("minecraft:brush/armadillo", &[])
                .into_iter()
                .map(|stack| Drop {
                    stack,
                    offset: [0.0; 3],
                    launch: Launch::Own,
                })
                .collect();
            return Outcome::Done(Done {
                hand: Some(Hand::Wear(16)),
                swing: true,
                events: vec![InteractEvent::Sound {
                    sound: self.brush_sound,
                    source: "neutral",
                    volume: 1.0,
                    pitch: 1.0,
                }],
                drops,
                ..Done::default()
            });
        }
        if scared(data) {
            Outcome::Consume
        } else {
            Outcome::Pass
        }
    }

    fn eat_sound(&self, _data: &FamilyData) -> Option<Eating> {
        Some(Eating::Voice(self.eat))
    }

    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

/// A scute time not drawn yet.
const UNDRAWN: i64 = -1;

// ## Its brain

impl Armadillo {
    /// `MobSensor(5, isScaredBy, canStayRolledUp, DANGER_DETECTED_RECENTLY,
    /// 80)`.
    fn scare(&self, t: &mut Turn) {
        if !may_roll(&t.mob.body, panicking(t)) {
            t.forget(Mem::DangerDetectedRecently);
            return;
        }
        let near = sensing::inflate(&t.bbox(), 7.0, 2.0, 7.0);
        // `getLastHurtByMob`, 100 ticks long.
        let hurt_by = t
            .mind
            .hurt_by
            .filter(|(_, at)| t.mind.tick - at <= 100)
            .map(|(r, _)| r);
        let danger = t.mem_refs(Mem::NearestLivingEntities).iter().any(|r| {
            let Some(e) = t.sensing.entity(r) else {
                return false;
            };
            sensing::intersects(&near, &e.bounding_box())
                && (hurt_by == Some(*r)
                    || match e {
                        Entity::Player(p) => p.mode != sensing::GameMode::Spectator && p.rushing,
                        Entity::Mob(m) => t.level.facts.entity_tag(m.type_id, "undead"),
                        Entity::Item(_) => false,
                    })
        });
        if danger {
            t.remember_for(Mem::DangerDetectedRecently, MemValue::True, 80);
        }
    }
}

impl BrainFamily for Armadillo {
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
        let [follow, wander] = super::gates(uuid, [0xA71, 0xA74]);
        let core = vec![
            bs::swim(0.8),
            animal::panic_with(Panic(AnimalPanic {
                speed: 2.0,
                causes: PANIC,
                flies: false,
            })),
            bs::look_sink(45, 90),
            bs::move_sink_if(Test::Family(UNROLLED), 150, 250),
            animal::count_down(Mem::TemptationCooldownTicks),
            animal::count_down(Mem::GazeCooldownTicks),
            b::one_shot(RollOut),
        ];
        let idle = vec![
            (0, bs::look_sometimes(Pick::Player, 6.0, (30, 60))),
            (1, animal::make_love(1.0, 1)),
            (
                2,
                b::run_one(
                    vec![
                        (animal::follow_temptation(Speed::of(1.25), (2.0, 1.0)), 1),
                        (bs::baby_follow_adult(5, 16, Speed::of(1.25)), 1),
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
                        (bs::stroll(1.0, 10, 7, Test::Always), 1),
                        (bs::walk_to_look_target(Test::Always, Speed::of(1.0), 3), 1),
                        (b::do_nothing(30, 60), 1),
                    ],
                    wander,
                    Conds::new(&[(Mem::WalkTarget, Cond::Absent)]),
                ),
            ),
        ];
        let scared = vec![(
            0,
            b::timed(
                Conds::NONE,
                BALL_UP,
                BALL_UP,
                BallUp {
                    next_peek: 0,
                    danger: false,
                },
            ),
        )];
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(TEMPTATIONS), 20),
                (Sensor::NearestAdult, 20),
                (Sensor::Family(SCARE), 5),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::each(Activity::Idle, idle, Conds::NONE, &[]),
                Package::each(
                    Activity::Panic,
                    scared,
                    Conds::new(&[
                        (Mem::DangerDetectedRecently, Cond::Present),
                        (Mem::IsPanicking, Cond::Absent),
                    ]),
                    &[],
                ),
            ],
            random,
            Some(&[
                Mem::DangerDetectedRecently,
                Mem::GazeCooldownTicks,
                Mem::IsPanicking,
                Mem::TemptationCooldownTicks,
            ]),
            &[],
        )
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Panic, Activity::Idle]);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        if scared(t.data()) {
            return None;
        }
        let name = t.facts.ambient_sound.as_deref()?;
        t.level.facts.sounds.id(name)
    }

    fn scan(&self, t: &mut Turn, tag: u32) {
        match tag {
            SCARE => self.scare(t),
            _ => animal::temptations(t),
        }
    }

    fn test(&self, t: &mut Turn, _tag: u32) -> bool {
        !scared(t.data())
    }

    fn young(&self, t: &Turn) -> bool {
        age(t.data()) < 0
    }
}

const TEMPTATIONS: u32 = 2;

// ## Its behaviours

/// `ArmadilloPanic`: it rolls out first.
#[derive(Clone, Debug, PartialEq)]
struct Panic(AnimalPanic);

impl Timer for Panic {
    fn name(&self) -> &'static str {
        "ArmadilloPanic"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        self.0.extra(t)
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        self.0.still(t)
    }

    fn start(&mut self, t: &mut Turn) {
        roll_out(t);
        self.0.start(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }
}

/// `ARMADILLO_ROLLING_OUT`: with no danger left it rolls out.
#[derive(Clone, Debug, PartialEq)]
struct RollOut;

impl Trigger for RollOut {
    fn name(&self) -> &'static str {
        "ArmadilloAi"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::DangerDetectedRecently, Cond::Absent)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let rolled = scared(t.data());
        roll_out(t);
        rolled
    }
}

/// `BALL_UP_STAY_IN_STATE`: five minutes.
const BALL_UP: i32 = 6000;

/// `ArmadilloBallUp`: rolled up, in its shell, peeking, unrolling as the
/// danger runs out.
#[derive(Clone, Debug, PartialEq)]
struct BallUp {
    next_peek: i64,
    danger: bool,
}

impl BallUp {
    fn pick(t: &mut Turn) -> i64 {
        DURATION[SCARED as usize] + 100 + t.int(301) as i64
    }
}

impl Timer for BallUp {
    fn name(&self) -> &'static str {
        "ArmadilloBallUp"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        t.on_ground() && !t.in_liquid()
    }

    fn start(&mut self, t: &mut Turn) {
        roll_up(t);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        scared(t.data())
    }

    fn tick(&mut self, t: &mut Turn) {
        if self.next_peek > 0 {
            self.next_peek -= 1;
        }
        let now = state(t.data());
        // `shouldSwitchToScaredState`.
        if now == ROLLING && in_state(t) > DURATION[ROLLING as usize] {
            switch(t, SCARED);
            if t.on_ground() {
                t.sound("minecraft:entity.armadillo.land", 1.0, 1.0);
            }
            return;
        }
        // `getTimeUntilExpiry`: none, no time.
        let left = t.ttl(Mem::DangerDetectedRecently).flatten().unwrap_or(0);
        let danger = left > 75;
        if danger != self.danger {
            self.next_peek = BallUp::pick(t);
        }
        self.danger = danger;
        let unroll = DURATION[UNROLLING as usize];
        if now == SCARED {
            if self.next_peek == 0 && t.on_ground() && danger {
                t.effect(Effect::Event(64));
                self.next_peek = BallUp::pick(t);
            }
            if left < unroll {
                t.sound("minecraft:entity.armadillo.unroll_start", 1.0, 1.0);
                switch(t, UNROLLING);
            }
        } else if now == UNROLLING && left > unroll {
            switch(t, SCARED);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        if !may_roll(&t.mob.body, panicking(t)) {
            roll_out(t);
        }
    }
}
