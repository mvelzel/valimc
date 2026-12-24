//! `SpearUseGoal` (VMC-046f3, zombies and zombified piglins, on foot or on a
//! mount): with a target and a spear in its main hand it closes in, lowers
//! the spear once near enough and charges at the target again and again,
//! riding or walking on past it a way each time. When the spear has been
//! down for as long as it can hurt, it raises it and gets well away.

use crate::mobs::ai::fmath::reduced;
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::turn::Turn;
use crate::mobs::ai::{navigation, spear};
use crate::mobs::model::Hand;

#[derive(Clone, Debug, PartialEq)]
pub struct SpearUse {
    pub charging: f64,
    pub repositioning: f64,
    pub approach_sq: f64,
    pub near_sq: f64,
    pub state: Option<Charging>,
}

/// `SpearUseState`: the ticks it holds the spear down still and those it has
/// been getting away for (each -1 before), and where it goes past its target.
#[derive(Clone, Debug, PartialEq)]
pub struct Charging {
    pub engaged: i64,
    pub fleeing: i64,
    pub away: Option<[f64; 3]>,
    pub done: bool,
}

impl SpearUse {
    pub fn new(charging: f64, repositioning: f64, approach: f32, near: f32) -> SpearUse {
        SpearUse {
            charging,
            repositioning,
            approach_sq: (approach * approach) as f64,
            near_sq: (near * near) as f64,
            state: None,
        }
    }

    fn able(t: &mut Turn) -> bool {
        t.target().is_some() && spear::held(t).is_some()
    }
}

impl Goal for SpearUse {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        Self::able(t) && !t.using()
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.state.as_ref().is_some_and(|s| !s.done) && Self::able(t)
    }

    fn start(&mut self, t: &mut Turn) {
        t.set_aggressive(true);
        self.state = Some(Charging {
            engaged: -1,
            fleeing: -1,
            away: None,
            done: false,
        });
    }

    fn stop(&mut self, t: &mut Turn) {
        navigation::stop(t);
        t.set_aggressive(false);
        self.state = None;
        t.stop_using();
    }

    fn tick(&mut self, t: &mut Turn) {
        let (Some(target), Some(state)) = (t.target(), self.state.as_mut()) else {
            return;
        };
        let distance_sq = t.distance_sq(target.position);
        let distance = distance_sq.sqrt();
        let mount = spear::mount_speed(t);
        t.look_at_entity(&target, 30.0, 30.0);
        t.look_at([target.x(), target.eye_y(), target.z()], 30.0, 30.0);
        if state.engaged < 0 {
            if distance_sq > self.approach_sq {
                navigation::move_to_entity(t, &target, mount * self.repositioning, 1);
                return;
            }
            state.engaged = reduced(spear::held(t).map_or(0, |s| s.duration()) as i64);
            t.start_using(Hand::MainHand);
        }
        if state.engaged > 0 {
            state.engaged -= 1;
            if state.engaged == 0 {
                t.stop_using();
                state.away = spear::away(t, distance, target.position);
                state.fleeing = 1;
            }
        }
        if state.fleeing > 0 {
            state.fleeing += 1;
            if state.fleeing > reduced(100) {
                state.done = true;
                return;
            }
        }
        if let Some(away) = state.away {
            navigation::move_to(t, away, mount * self.repositioning);
            if navigation::done(t) {
                if state.fleeing > 0 {
                    state.done = true;
                } else {
                    state.away = None;
                }
            }
        } else {
            navigation::move_to_entity(t, &target, mount * self.charging, 1);
            if distance_sq < self.near_sq || navigation::done(t) {
                state.away = spear::past(t, distance, target.position);
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.SpearUse"
    }
}
