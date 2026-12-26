//! `FollowPlayerRiddenEntityGoal` (dolphins): a player who steers a boat or
//! a nautilus and moves is followed: to just behind it, and once within four
//! blocks ten blocks ahead of it, until it is twelve away. Each tick it
//! moves itself a bit more before its travel (`MobMotion.pre_move`).

use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::navigation;
use crate::mobs::ai::think::predicted;
use crate::mobs::ai::turn::Turn;
use crate::mobs::sensing::{Drive, Kind, Ref, SensedPlayer, inflate, intersects};

#[derive(Clone, Debug, PartialEq)]
pub struct FollowPlayerRidden {
    /// The kind of vehicle it follows.
    pub drive: Drive,
    pub following: Option<Ref>,
    pub ahead: bool,
    pub recalc: i64,
}

impl FollowPlayerRidden {
    pub fn new(drive: Drive) -> FollowPlayerRidden {
        FollowPlayerRidden {
            drive,
            following: None,
            ahead: false,
            recalc: 0,
        }
    }

    fn player<'t>(&self, t: &'t Turn) -> Option<&'t SensedPlayer> {
        let uuid = self.following?.uuid;
        t.sensing.players.iter().find(|p| p.uuid == uuid)
    }

    /// The players at the helm of its kind of vehicle within five blocks.
    fn drivers<'t>(&self, t: &'t Turn) -> impl Iterator<Item = &'t SensedPlayer> {
        let near = inflate(&t.bbox(), 5.0, 5.0, 5.0);
        let drive = self.drive;
        t.sensing.players.iter().filter(move |p| {
            p.drives == Some(drive) && p.mount.is_some_and(|m| intersects(&m.bbox(), &near))
        })
    }
}

/// `hasMovedHorizontallyRecently`.
fn moved(p: &SensedPlayer) -> bool {
    let [x, _, z] = p.movement;
    (x * x + z * z).sqrt() > f64::from(1.0e-5_f32)
}

/// `Direction.fromYRot`'s step.
fn facing(yaw: f64) -> [i32; 2] {
    match (yaw / 90.0 + 0.5).floor() as i64 & 3 {
        0 => [0, 1],
        1 => [-1, 0],
        2 => [0, -1],
        _ => [1, 0],
    }
}

impl Goal for FollowPlayerRidden {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.player(t).is_some_and(moved) || self.drivers(t).any(moved)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.player(t).is_some_and(|p| p.riding && moved(p))
    }

    fn start(&mut self, t: &mut Turn) {
        let first = self.drivers(t).next().map(|p| p.uuid);
        if let Some(uuid) = first {
            self.following = Some(Ref {
                kind: Kind::Player,
                uuid,
            });
        }
        self.recalc = 0;
        self.ahead = false;
    }

    fn stop(&mut self, _t: &mut Turn) {
        self.following = None;
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(player) = self.player(t) else { return };
        let ([x, y, z], yaw) = (player.position, player.yaw);
        t.mob.body.mob.motion.pre_move = Some([t.yaw(), if self.ahead { 0.01 } else { 0.015 }]);
        self.recalc -= 1;
        if self.recalc > 0 {
            return;
        }
        self.recalc = self.adjusted(10);
        // It looks for its way from where that move leaves it.
        let at = predicted(t).unwrap_or(t.mob.position);
        let from = std::mem::replace(&mut t.mob.position, at);
        let [dx, dz] = facing(yaw);
        let along = if self.ahead { 10 } else { -1 };
        let to = [
            x.floor() + f64::from(dx * along),
            y.floor() - 1.0,
            z.floor() + f64::from(dz * along),
        ];
        navigation::move_to(t, to, 1.0);
        let distance = t.distance_sq([x, y, z]).sqrt() as f32;
        t.mob.position = from;
        if self.ahead && distance > 12.0 || !self.ahead && distance < 4.0 {
            self.recalc = 0;
            self.ahead = !self.ahead;
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.FollowPlayerRidden"
    }
}
