//! A piglin's three behaviours with a spear (VMC-046f3), one after the
//! other: it closes in (`SpearApproach`), charges at its target and on past
//! it with the spear lowered (`SpearAttack`), and gets away before the next
//! charge (`SpearRetreat`). `spear_status` says which is next.

use super::behavior::{forever, timed, Behavior, Timer};
use super::behaviors::look_at_entity;
use super::{Cond, Conds, Mem, MemValue};
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::ai::{navigation, spear};
use crate::mobs::model::Hand;

const APPROACH: i64 = 0;
const CHARGING: i64 = 1;
const RETREAT: i64 = 2;
/// `MAX_FLEEING_TIME`.
const FLEEING: i64 = 100;

/// `ableToAttack`: its target, with a spear in its main hand.
fn target(t: &Turn) -> Option<Seen> {
    spear::held(t)?;
    t.remembered(Mem::AttackTarget)
}

fn status(t: &Turn) -> i64 {
    t.mem_int(Mem::SpearStatus).unwrap_or(APPROACH)
}

/// `SpearApproach(speed, distance)`.
#[derive(Clone, Debug, PartialEq)]
struct Approach {
    speed: f64,
    distance_sq: f64,
}

pub fn approach(speed: f64, distance: f32) -> Box<dyn Behavior> {
    let distance_sq = (distance * distance) as f64;
    forever(
        Conds::new(&[(Mem::SpearStatus, Cond::Absent)]),
        Approach { speed, distance_sq },
    )
}

impl Timer for Approach {
    fn name(&self) -> &'static str {
        "SpearApproach"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        target(t).is_some() && !t.using()
    }

    fn start(&mut self, t: &mut Turn) {
        t.set_aggressive(true);
        t.remember(Mem::SpearStatus, MemValue::Int(APPROACH));
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        target(t).is_some_and(|e| t.distance_sq(e.position) > self.distance_sq)
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = target(t) else { return };
        look_at_entity(t, target.reference);
        let speed = spear::mount_speed(t) * self.speed;
        navigation::move_to_entity(t, &target, speed, 1);
    }

    fn stop(&mut self, t: &mut Turn) {
        navigation::stop(t);
        t.remember(Mem::SpearStatus, MemValue::Int(CHARGING));
    }
}

/// `SpearAttack(charging, repositioning, near)`.
#[derive(Clone, Debug, PartialEq)]
struct Attack {
    charging: f64,
    repositioning: f64,
    near_sq: f64,
}

pub fn attack(charging: f64, repositioning: f64, near: f32) -> Box<dyn Behavior> {
    forever(
        Conds::new(&[(Mem::SpearStatus, Cond::Present)]),
        Attack {
            charging,
            repositioning,
            near_sq: (near * near) as f64,
        },
    )
}

impl Timer for Attack {
    fn name(&self) -> &'static str {
        "SpearAttack"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        status(t) == CHARGING && target(t).is_some() && !t.using()
    }

    fn start(&mut self, t: &mut Turn) {
        t.set_aggressive(true);
        let ticks = spear::held(t).map_or(0, |s| s.duration());
        t.remember(Mem::SpearEngageTime, MemValue::Int(ticks as i64));
        t.forget(Mem::SpearChargePosition);
        t.start_using(Hand::MainHand);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.mem_int(Mem::SpearEngageTime).unwrap_or(0) > 0 && target(t).is_some()
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = target(t) else { return };
        let distance_sq = t.distance_sq(target.position);
        let mount = spear::mount_speed(t);
        look_at_entity(t, target.reference);
        let left = t.mem_int(Mem::SpearEngageTime).unwrap_or(0) - 1;
        t.remember(Mem::SpearEngageTime, MemValue::Int(left));
        if let Some(away) = t.mem_vec(Mem::SpearChargePosition) {
            navigation::move_to(t, away, mount * self.repositioning);
            if navigation::done(t) {
                t.forget(Mem::SpearChargePosition);
            }
            return;
        }
        navigation::move_to_entity(t, &target, mount * self.charging, 1);
        if distance_sq < self.near_sq || navigation::done(t) {
            let past = spear::past(t, distance_sq.sqrt(), target.position);
            t.remember_opt(Mem::SpearChargePosition, past.map(MemValue::Vec));
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        navigation::stop(t);
        t.stop_using();
        t.forget(Mem::SpearChargePosition);
        t.forget(Mem::SpearEngageTime);
        t.remember(Mem::SpearStatus, MemValue::Int(RETREAT));
    }
}

/// `SpearRetreat(speed)`.
#[derive(Clone, Debug, PartialEq)]
struct Retreat {
    speed: f64,
}

pub fn retreat(speed: f64) -> Box<dyn Behavior> {
    let conditions = Conds::new(&[(Mem::SpearStatus, Cond::Present)]);
    timed(
        conditions,
        FLEEING as i32,
        FLEEING as i32,
        Retreat { speed },
    )
}

impl Timer for Retreat {
    fn name(&self) -> &'static str {
        "SpearRetreat"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let Some(target) = target(t).filter(|_| !t.using() && status(t) == RETREAT) else {
            return false;
        };
        let distance = t.distance_sq(target.position).sqrt();
        let Some(away) = spear::away(t, distance, target.position) else {
            return false;
        };
        t.remember(Mem::SpearFleeingPosition, MemValue::Vec(away));
        true
    }

    fn start(&mut self, t: &mut Turn) {
        t.set_aggressive(true);
        t.remember(Mem::SpearFleeingTime, MemValue::Int(0));
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.mem_int(Mem::SpearFleeingTime).unwrap_or(FLEEING) < FLEEING
            && t.has(Mem::SpearFleeingPosition)
            && !navigation::done(t)
            && target(t).is_some()
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = target(t) else { return };
        let speed = spear::mount_speed(t) * self.speed;
        look_at_entity(t, target.reference);
        let fled = t.mem_int(Mem::SpearFleeingTime).unwrap_or(0) + 1;
        t.remember(Mem::SpearFleeingTime, MemValue::Int(fled));
        if let Some(away) = t.mem_vec(Mem::SpearFleeingPosition) {
            navigation::move_to(t, away, speed);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        navigation::stop(t);
        t.set_aggressive(false);
        t.stop_using();
        t.forget(Mem::SpearFleeingTime);
        t.forget(Mem::SpearFleeingPosition);
        t.forget(Mem::SpearStatus);
    }
}
