//! What animals that think with a brain share (axolotls, armadillos, goats,
//! frogs, tadpoles, sniffers): the food temptation sensor, and vanilla's behaviours
//! `CountDownCooldownTicks`, `FollowTemptation`, `AnimalMakeLove`,
//! `AnimalPanic` and `RandomLookAround`.

use crate::mobs::ai::Extra;
use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer};
use crate::mobs::ai::brain::behaviors::{self as bs, Speed};
use crate::mobs::ai::brain::sensors;
use crate::mobs::ai::brain::{Cond, Conds, Mem, MemValue, Remember, Tracker};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::navigation;
use crate::mobs::ai::random_pos;
use crate::mobs::ai::turn::{Seen, Targeting, Turn};
use crate::mobs::facts::Slot;
use crate::mobs::level::{FluidKind, manhattan};
use crate::mobs::sensing::{self, Entity, GameMode, Ref};

use Cond::{Absent, Present, Registered};

/// The endless run of `CountDownCooldownTicks` and `FollowTemptation`
/// (`timedOut` is never true).
const NEVER: i32 = 2_000_000_000;

// ## Sensors

/// `TemptingSensor.forAnimal`: the nearest player holding its food (seen or
/// not), none that rides it.
pub fn temptations(t: &mut Turn) {
    let (facts, ty) = (t.level.facts, t.type_id);
    tempted_by(t, |item| facts.animal.food(ty, Some(item)));
}

/// `TemptingSensor` of the items `food` names.
pub fn tempted_by(t: &mut Turn, food: impl Fn(i32) -> bool) {
    let range = t.attribute("minecraft:tempt_range");
    let targeting = Targeting::new(false).range(range).sight(false);
    let pos = t.pos();
    let mut tempting = Vec::new();
    for i in 0..t.sensing.players.len() {
        let p = &t.sensing.players[i];
        let r = Entity::<Extra>::Player(p).reference();
        let holds = [Slot::MainHand, Slot::OffHand]
            .into_iter()
            .any(|s| p.equipped(s).is_some_and(&food));
        let (mode, at) = (p.mode, p.position);
        let ok = t.test(&r, &targeting);
        let rides = &t.mob.body.mob.riding.passengers;
        let rides = rides.iter().any(|p| p.uuid == r.uuid);
        if ok && holds && !rides && mode != GameMode::Spectator {
            tempting.push((sensing::distance_sq(pos, at), r));
        }
    }
    tempting.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
    t.remember_opt(
        Mem::TemptingPlayer,
        tempting.first().map(|(_, r)| MemValue::Ref(*r)),
    );
}

// ## Cooldowns

/// `CountDownCooldownTicks(memory)`.
#[derive(Clone, Debug, PartialEq)]
pub struct CountDown {
    pub memory: Mem,
}

impl Timer for CountDown {
    fn name(&self) -> &'static str {
        "CountDownCooldownTicks"
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.mem_int(self.memory).is_some_and(|n| n > 0)
    }

    fn tick(&mut self, t: &mut Turn) {
        let n = t.mem_int(self.memory).unwrap_or(0);
        t.remember(self.memory, MemValue::Int(n - 1));
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(self.memory);
    }
}

pub fn count_down(memory: Mem) -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[(memory, Present)]),
        NEVER,
        NEVER,
        CountDown { memory },
    )
}

// ## Following food

/// `FollowTemptation(speed, closeEnough)`: after the player holding its
/// food until that close, then 100 ticks without interest.
#[derive(Clone, Debug, PartialEq)]
pub struct FollowTemptation {
    pub speed: Speed,
    /// How near is close enough: an adult's and a baby's.
    pub close: (f64, f64),
    /// Whether it heads for the player's eyes (`lookInTheEyes`).
    pub eyes: bool,
}

pub fn follow_temptation(speed: Speed, close: (f64, f64)) -> Box<dyn Behavior> {
    follow_temptation_with(FollowTemptation {
        speed,
        close,
        eyes: false,
    })
}

/// One with a family's own start.
pub fn follow_temptation_with(state: impl Timer) -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::LookTarget, Registered),
            (Mem::WalkTarget, Registered),
            (Mem::TemptationCooldownTicks, Absent),
            (Mem::TemptingPlayer, Present),
            (Mem::BreedTarget, Absent),
            (Mem::IsPanicking, Absent),
        ]),
        NEVER,
        NEVER,
        state,
    )
}

impl Timer for FollowTemptation {
    fn name(&self) -> &'static str {
        "FollowTemptation"
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.has(Mem::TemptingPlayer) && !t.has(Mem::BreedTarget) && !t.has(Mem::IsPanicking)
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(player) = t.remembered(Mem::TemptingPlayer) else {
            return;
        };
        let r = player.reference;
        bs::look_at_entity(t, r);
        let baby = t.family().is_some_and(|f| f.young(t));
        let close = if baby { self.close.1 } else { self.close.0 };
        if bs::distance_sq(t, &player) < close * close {
            t.forget(Mem::WalkTarget);
        } else {
            let speed = self.speed.get(t);
            if self.eyes {
                t.remember(Mem::WalkTarget, bs::walk(Tracker::Eyes(r), speed, 2));
            } else {
                bs::walk_to_entity(t, r, speed, 2);
            }
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        t.remember(Mem::TemptationCooldownTicks, MemValue::Int(100));
        t.forget(Mem::WalkTarget);
        t.forget(Mem::LookTarget);
    }
}

// ## Breeding

/// `AnimalMakeLove(own type, speed, close)` (110 ticks at most).
#[derive(Clone, Debug, PartialEq)]
pub struct MakeLove {
    pub speed: f64,
    pub close: i32,
    pub at: i64,
}

impl MakeLove {
    fn partner(&self, t: &Turn) -> Option<Seen> {
        let refs = match t.memory(Mem::NearestVisibleLivingEntities) {
            Some(MemValue::Visible(v)) => v.entities.clone(),
            _ => return None,
        };
        refs.iter().find_map(|r| {
            let e = t.entity(Some(r))?;
            (e.type_id == Some(t.type_id) && !e.panicking && can_mate(t, &e)).then_some(e)
        })
    }

    // `BehaviorUtils.lockGazeAndWalkToEachOther`: both look at and walk to
    // each other.
    fn lock_gaze(&self, t: &mut Turn, partner: Ref) {
        let me = crate::mobs::ai::brain::mob_ref(t.uuid);
        bs::look_at_entity(t, partner);
        bs::walk_to_entity(t, partner, self.speed, self.close);
        remember(
            t,
            partner,
            Mem::LookTarget,
            Some(MemValue::Tracker(Tracker::entity(me, true))),
        );
        remember(
            t,
            partner,
            Mem::WalkTarget,
            Some(bs::walk(Tracker::entity(me, false), self.speed, self.close)),
        );
    }
}

// `Animal.canMate`: another adult in love.
fn can_mate(t: &Turn, other: &Seen) -> bool {
    other.uuid() != t.uuid
        && t.data().in_love().unwrap_or(0) > 0
        && other.in_love > 0
        && other.age == 0
        && t.hooks.can_mate(t, other)
}

// A memory of the partner's set (or erased) at once, as vanilla's behaviour
// sets it.
fn remember(t: &mut Turn, other: Ref, m: Mem, value: Option<MemValue>) {
    let change = match value {
        Some(v) => Remember::set(m, v),
        None => Remember::erase(m),
    };
    t.effect(Effect::Remote {
        mob: other.uuid,
        change: Box::new(change),
    });
}

impl Timer for MakeLove {
    fn name(&self) -> &'static str {
        "AnimalMakeLove"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        t.data().in_love().unwrap_or(0) > 0 && self.partner(t).is_some()
    }

    fn start(&mut self, t: &mut Turn) {
        let Some(partner) = self.partner(t) else {
            return;
        };
        let r = partner.reference;
        t.remember(Mem::BreedTarget, MemValue::Ref(r));
        let me = crate::mobs::ai::brain::mob_ref(t.uuid);
        remember(t, r, Mem::BreedTarget, Some(MemValue::Ref(me)));
        self.lock_gaze(t, r);
        let n = t.int(50) as i64;
        self.at = t.level.time + 60 + n;
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        match t.remembered(Mem::BreedTarget) {
            Some(partner) if partner.type_id == Some(t.type_id) && partner.alive => {
                let visible = sensors::visible_contains(t, &partner.reference);
                can_mate(t, &partner)
                    && visible
                    && t.level.time <= self.at
                    && !t.has(Mem::IsPanicking)
                    && !partner.panicking
            }
            _ => false,
        }
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(partner) = t.remembered(Mem::BreedTarget) else {
            return;
        };
        let r = partner.reference;
        self.lock_gaze(t, r);
        if bs::distance_sq(t, &partner) < 9.0 && t.level.time >= self.at {
            let hooks = t.hooks;
            hooks.breed(t, None, &partner);
            t.forget(Mem::BreedTarget);
            remember(t, r, Mem::BreedTarget, None);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(Mem::BreedTarget);
        t.forget(Mem::WalkTarget);
        t.forget(Mem::LookTarget);
        self.at = 0;
    }
}

pub fn make_love(speed: f64, close: i32) -> Box<dyn Behavior> {
    make_love_with(MakeLove {
        speed: f(speed),
        close,
        at: 0,
    })
}

/// One with a family's own start.
pub fn make_love_with(state: impl Timer) -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::NearestVisibleLivingEntities, Present),
            (Mem::BreedTarget, Absent),
            (Mem::WalkTarget, Registered),
            (Mem::LookTarget, Registered),
            (Mem::IsPanicking, Absent),
        ]),
        110,
        110,
        state,
    )
}

// ## Panic

/// `AnimalPanic(speed, causes)` (100 to 120 ticks): hurt by damage of the
/// tag `causes`, or told to panic, it runs from one random place five blocks
/// around to the next; burning, to water that near.
#[derive(Clone, Debug, PartialEq)]
pub struct AnimalPanic {
    pub speed: f64,
    pub causes: &'static str,
    /// Whether it flees by air or water, not over land.
    pub flies: bool,
}

pub fn panic(speed: f64, causes: &'static str) -> Box<dyn Behavior> {
    panic_with(AnimalPanic {
        speed: f(speed),
        causes,
        flies: false,
    })
}

/// A panic with a family's own start.
pub fn panic_with(state: impl Timer) -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[(Mem::IsPanicking, Registered), (Mem::HurtBy, Registered)]),
        100,
        120,
        state,
    )
}

impl AnimalPanic {
    // `lookForWater`: none from inside a block that collides; a mob over a
    // block wide wants two by two of it.
    fn water(&self, t: &Turn) -> Option<[f64; 3]> {
        let at = t.block();
        if t.level.collides(at) {
            return None;
        }
        let wet = |p: [i32; 3]| t.level.fluid(p) == FluidKind::Water;
        let wide = t.width.ceil() as i32 == 2;
        manhattan(at, 5, 1, 5)
            .into_iter()
            .find(|&p| {
                let [x, y, z] = p;
                wet(p)
                    && (!wide
                        || (wet([x, y, z + 1]) && wet([x + 1, y, z]) && wet([x + 1, y, z + 1])))
            })
            .map(|[x, y, z]| [x as f64 + 0.5, y as f64, z as f64 + 0.5])
    }
}

impl Timer for AnimalPanic {
    fn name(&self) -> &'static str {
        "AnimalPanic"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let hurt = match t.memory(Mem::HurtBy) {
            Some(MemValue::Damage(source)) => t.level.facts.damage_tag(*source, self.causes),
            _ => false,
        };
        hurt || t.has(Mem::IsPanicking)
    }

    fn still(&mut self, _t: &mut Turn) -> bool {
        true
    }

    fn start(&mut self, t: &mut Turn) {
        t.remember(Mem::IsPanicking, MemValue::True);
        t.forget(Mem::WalkTarget);
        navigation::stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        if !navigation::done(t) {
            return;
        }
        let burning = t.mob.body.mob.living.fire_ticks > 0;
        let water = if burning { self.water(t) } else { None };
        let to = water.or_else(|| match self.flies {
            false => random_pos::land(t, 5, 4),
            true => {
                let [x, _, z] = fmath::view_vector(t.pitch(), t.head());
                random_pos::air_and_water(t, 5, 4, 0, [x, z])
            }
        });
        if let Some(p) = to {
            t.remember(Mem::WalkTarget, bs::walk(Tracker::point(p), self.speed, 0));
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(Mem::IsPanicking);
    }
}

// ## Looking around

/// `RandomLookAround(interval, maxYaw, minPitch, maxPitch)`: a look at a
/// point beside it, then none until its cooldown (drawn from its random)
/// ran out.
#[derive(Clone, Debug, PartialEq)]
pub struct LookAround {
    pub interval: (i32, i32),
    pub yaw: f64,
    pub pitch: (f64, f64),
}

pub fn look_around(interval: (i32, i32), yaw: f64, pitch: (f64, f64)) -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[(Mem::LookTarget, Absent), (Mem::GazeCooldownTicks, Absent)]),
        60,
        60,
        LookAround {
            interval,
            yaw,
            pitch,
        },
    )
}

impl Timer for LookAround {
    fn name(&self) -> &'static str {
        "RandomLookAround"
    }

    fn start(&mut self, t: &mut Turn) {
        let (min, max) = self.pitch;
        let pitch = f(f(t.float() * f(max - min)) + min).clamp(-90.0, 90.0);
        let turn = f(f(2.0 * t.float()) * self.yaw);
        let yaw = fmath::wrap(f(f(t.yaw() + turn) - self.yaw));
        let [x, y, z] = fmath::direction(pitch, yaw);
        let at = [t.x() + x, t.eye_y() + y, t.z() + z];
        t.remember(
            Mem::LookTarget,
            MemValue::Tracker(Tracker::Block {
                block: fmath::block(at),
                center: at,
            }),
        );
        let (low, high) = self.interval;
        let wait = low + t.int(high - low + 1);
        t.remember(Mem::GazeCooldownTicks, MemValue::Int(wait as i64));
    }
}
