//! A piglin's two behaviours with a crossbow (VMC-043n): it charges, waits
//! and shoots at a target in sight and range (`CrossbowAttack`), and backs
//! off from one that comes close (`BackUpIfTooClose`).

use super::behavior::{timed, Behavior, Timer, Trigger};
use super::behaviors::look_at_entity;
use super::fight::within_attack_range;
use super::sensors::visible_contains;
use super::{Cond, Conds, Mem};
use crate::mobs::ai::crossbow::{self, Shooter};
use crate::mobs::ai::turn::{Seen, Turn};

/// `CrossbowAttack.TIMEOUT`.
const TIMEOUT: i32 = 1200;

/// `CrossbowAttack`: where it is with its crossbow outlives a stop.
#[derive(Clone, Debug, PartialEq)]
struct Attack {
    shooter: Shooter,
}

/// `new CrossbowAttack()`; `flag` is the data field its charging sets.
pub fn attack(flag: &'static str) -> Box<dyn Behavior> {
    timed(
        Conds::new(&[
            (Mem::LookTarget, Cond::Registered),
            (Mem::AttackTarget, Cond::Present),
        ]),
        TIMEOUT,
        TIMEOUT,
        Attack {
            shooter: Shooter::new(flag),
        },
    )
}

fn target(t: &mut Turn) -> Option<Seen> {
    let target = t.remembered(Mem::AttackTarget)?;
    (crossbow::holding(t)
        && visible_contains(t, &target.reference)
        && within_attack_range(t, &target, 0))
    .then_some(target)
}

impl Timer for Attack {
    fn name(&self) -> &'static str {
        "CrossbowAttack"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        target(t).is_some()
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        target(t).is_some()
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.remembered(Mem::AttackTarget) else {
            return;
        };
        look_at_entity(t, target.reference);
        self.shooter.tick(t, &target, true, true);
    }

    /// (Vanilla empties the item in use, which is none by then: what is
    /// loaded stays.)
    fn stop(&mut self, t: &mut Turn) {
        if t.using() {
            t.stop_using();
        }
        if crossbow::holding(t) {
            self.shooter.charging(t, false);
        }
    }
}

/// `BackUpIfTooClose.create(distance, speed)`.
#[derive(Clone, Debug, PartialEq)]
pub struct BackUp {
    pub distance: f64,
    pub speed: f64,
}

impl Trigger for BackUp {
    fn name(&self) -> &'static str {
        "BackUpIfTooClose"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::WalkTarget, Cond::Absent),
            (Mem::LookTarget, Cond::Registered),
            (Mem::AttackTarget, Cond::Present),
            (Mem::NearestVisibleLivingEntities, Cond::Present),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let Some(target) = t.remembered(Mem::AttackTarget) else {
            return false;
        };
        if t.distance_sq(target.position) >= self.distance * self.distance
            || !visible_contains(t, &target.reference)
        {
            return false;
        }
        look_at_entity(t, target.reference);
        t.strafe(-self.speed, 0.0);
        // `rotateIfNecessary(yRot, yHeadRot, 0)`: its body faces its head's way.
        t.mob.body.yaw = t.head();
        true
    }
}
