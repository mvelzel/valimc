//! `RangedCrossbowAttackGoal` (VMC-044d2, pillagers): while it has a living
//! target and holds a crossbow, it walks toward the target (at half speed
//! once its crossbow is charging or loaded) until within its radius and in
//! sight for five ticks, repathing every one to two seconds; there it stops,
//! charges the crossbow, waits one to two seconds once it is loaded, and
//! shoots when the target is in sight. It looks at the target throughout.
//! Its state outlives a stop, as vanilla's does.

use crate::mobs::ai::crossbow;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::navigation;
use crate::mobs::ai::turn::Turn;

/// `CrossbowState`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Uncharged,
    Charging,
    Charged,
    ReadyToAttack,
}

#[derive(Clone, Debug, PartialEq)]
pub struct RangedCrossbowAttack {
    pub speed: f64,
    /// `attackRadius²`, in floats.
    pub radius_sq: f64,
    pub state: State,
    pub see_time: i32,
    pub attack_delay: i32,
    pub update_path_delay: i32,
    /// The data flag its charging sets (`setChargingCrossbow`).
    pub flag: &'static str,
}

impl RangedCrossbowAttack {
    pub fn new(speed: f64, radius: f32, flag: &'static str) -> RangedCrossbowAttack {
        RangedCrossbowAttack {
            speed,
            radius_sq: (radius * radius) as f64,
            state: State::Uncharged,
            see_time: 0,
            attack_delay: 0,
            update_path_delay: 0,
            flag,
        }
    }

    fn charging(&self, t: &mut Turn, on: bool) {
        t.mob
            .body
            .data
            .set(self.flag, crate::mobs::term::Value::bool(on));
    }

    fn valid_target(t: &mut Turn) -> bool {
        t.target().is_some_and(|target| target.alive)
    }
}

impl Goal for RangedCrossbowAttack {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        Self::valid_target(t) && crossbow::holding(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        Self::valid_target(t)
            && (self.can_use(t) || !crate::mobs::ai::navigation::done(t))
            && crossbow::holding(t)
    }

    fn stop(&mut self, t: &mut Turn) {
        t.set_aggressive(false);
        t.set_target(None);
        self.see_time = 0;
        if t.using() {
            let used = crossbow::used(t);
            t.stop_using();
            self.charging(t, false);
            if let Some((slot, _)) = used {
                crossbow::unload(t, slot);
            }
        }
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.target() else { return };
        let seen = t.sees(&target.reference);
        if seen != (self.see_time > 0) {
            self.see_time = 0;
        }
        self.see_time += if seen { 1 } else { -1 };
        let distance = t.distance_sq(target.position);
        let needs_to_move =
            (distance > self.radius_sq || self.see_time < 5) && self.attack_delay == 0;
        if needs_to_move {
            self.update_path_delay -= 1;
            if self.update_path_delay <= 0 {
                let speed = if self.state == State::Uncharged {
                    self.speed
                } else {
                    self.speed * 0.5
                };
                navigation::move_to_entity(t, &target, speed, 0);
                // `TimeUtil.rangeOfSeconds(1, 2).sample`.
                self.update_path_delay = t.int(21) + 20;
            }
        } else {
            self.update_path_delay = 0;
            navigation::stop(t);
        }
        // `getLookControl().setLookAt(target, 30, 30)`: at its eyes.
        t.look_at([target.x(), target.eye_y(), target.z()], 30.0, 30.0);
        match self.state {
            State::Uncharged => {
                if !needs_to_move {
                    let hand = crossbow::hand(t);
                    t.start_using(hand);
                    self.state = State::Charging;
                    self.charging(t, true);
                }
            }
            State::Charging => {
                if !t.using() {
                    self.state = State::Uncharged;
                }
                let pull = t.ticks_using();
                let stack = crossbow::used(t).map(|(_, s)| s);
                // `getUseItem()`: empty once it stopped, whose charge time
                // is 1.25 seconds' too.
                let duration = match &stack {
                    Some(s) => crossbow::charge_duration(t, s),
                    None => (f(1.25) * 20.0).floor() as i32,
                };
                if pull >= duration {
                    crossbow::release(t);
                    self.state = State::Charged;
                    self.attack_delay = 20 + t.int(20);
                    self.charging(t, false);
                }
            }
            State::Charged => {
                self.attack_delay -= 1;
                if self.attack_delay == 0 {
                    self.state = State::ReadyToAttack;
                }
            }
            State::ReadyToAttack => {
                if seen {
                    // `performRangedAttack(target, 1.0F)`: a crossbow's
                    // `performCrossbowAttack(this, 1.6F)`.
                    crossbow::attack(t, &target, 1.6);
                    self.state = State::Uncharged;
                }
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.RangedCrossbowAttack"
    }
}
