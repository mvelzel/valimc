//! `FollowMobGoal`: it follows the first visible mob of another kind within
//! `area` blocks, until within `stop` of it, and backs off from one it is
//! nearly in.
//!
//! Vanilla also backs off from a mob whose look control wants exactly the
//! follower's feet; a mob looks at another's eyes, so that never happens.

use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::navigation;
use crate::mobs::ai::turn::{Kinds, Turn};
use crate::mobs::sensing::Ref;

#[derive(Clone, Debug, PartialEq)]
pub struct FollowMob {
    speed: f64,
    stop: f64,
    area: f64,
    found: Option<Ref>,
    recalculate: i64,
}

impl FollowMob {
    pub fn new(speed: f64, stop: f64, area: f64) -> FollowMob {
        FollowMob {
            speed,
            stop,
            area,
            found: None,
            recalculate: 0,
        }
    }
}

impl Goal for FollowMob {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let near = t.bbox().inflate(self.area);
        let own = t.type_id;
        let found = t.mobs_in(Kinds::Any, &near).into_iter().find(|m| {
            t.sensing
                .mob(&m.uuid())
                .is_some_and(|row| row.type_id != own && !row.invisible)
        });
        if let Some(found) = found {
            self.found = Some(found.reference);
        }
        found.is_some()
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        let Some(found) = t.entity(self.found.as_ref()) else {
            return false;
        };
        !navigation::done(t) && t.distance_sq(found.position) > self.stop * self.stop
    }

    fn start(&mut self, t: &mut Turn) {
        self.recalculate = 0;
        t.mind.water_malus = Some(0.0);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.found = None;
        navigation::stop(t);
        t.mind.water_malus = None;
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(found) = t.entity(self.found.as_ref()) else {
            return;
        };
        if t.mob.body.mob.leash.is_some() {
            return;
        }
        let pitch = t.max_pitch();
        t.look_at([found.x(), found.eye_y(), found.z()], 10.0, pitch);
        self.recalculate -= 1;
        if self.recalculate > 0 {
            return;
        }
        self.recalculate = self.adjusted(10);
        let distance = t.distance_sq(found.position);
        if distance > self.stop * self.stop {
            navigation::move_to_entity(t, &found, self.speed, 1);
        } else {
            navigation::stop(t);
            if distance <= self.stop {
                let away = [
                    t.x() - (found.x() - t.x()),
                    t.y(),
                    t.z() - (found.z() - t.z()),
                ];
                navigation::move_to(t, away, self.speed);
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.FollowMob"
    }
}
