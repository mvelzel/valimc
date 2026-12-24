//! The door goals (VMC-044e3): vanilla's `DoorInteractGoal` and its
//! `OpenDoorGoal` and `BreakDoorGoal`. A mob with a ground navigation that
//! bumped into something finds a wooden door (one a hand opens: the
//! `#mob_interactable_doors`) one block up from a path node within 1.5 of
//! it, among the nodes up to two past the next, else above its own block,
//! and keeps the goal until it has walked past the door's centre.
//!
//! - `OpenDoor`: opens the door as it starts and closes it as it stops
//!   (`closeDoor` keeps it 20 ticks or until past; without, it stops at
//!   the next update).
//! - `BreakDoor`: while mobs may grief, on the difficulties it allows, a
//!   closed door within 2 of the door's centre takes `time` ticks (240 at
//!   least): now and then the knock (level event 1019) and an arm swing,
//!   the cracks (`destroyBlockProgress`) as they deepen, then the door's
//!   half removed (`removeBlock`, the other half breaking with its drops
//!   through the shape update) with level events 1021 and 2001. It clears
//!   its cracks as it stops.
//!
//! A door a mob opens or shuts is set at once for the rest of the tick
//! (`Level.doors`, both halves): the door goals read it, and the moves
//! after meet it. The owner sets it after the tick.

use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{f, reduced};
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::navigation::{self, NavKind};
use crate::mobs::ai::turn::Turn;
use crate::mobs::level::Difficulty;
use crate::mobs::model::Hand;

/// `DoorInteractGoal`'s state.
#[derive(Clone, Debug, PartialEq)]
pub struct DoorInteract {
    pub door: [i32; 3],
    pub has_door: bool,
    pub passed: bool,
    pub dir_x: f32,
    pub dir_z: f32,
}

impl Default for DoorInteract {
    fn default() -> DoorInteract {
        DoorInteract {
            door: [0; 3],
            has_door: false,
            passed: false,
            dir_x: 0.0,
            dir_z: 0.0,
        }
    }
}

/// `DoorBlock.isWoodenDoor`.
pub fn wooden_door(t: &Turn, cell: [i32; 3]) -> bool {
    t.level
        .block(cell)
        .is_some_and(|s| crate::mobs::ai::brain::behaviors::mob_door(t, s))
}

/// Set the door `state` at `door` open or shut: this tick's moves and
/// goals see it, both halves (the owner sets them after the tick).
pub fn set_door(t: &mut Turn, door: [i32; 3], state: u16, open: bool) {
    let value = if open { "true" } else { "false" };
    let blocks = &t.level.facts.blocks;
    let half = blocks.property(state, "half");
    let [x, y, z] = door;
    let other = [x, if half == Some("upper") { y - 1 } else { y + 1 }, z];
    let mut set = vec![(door, blocks.with_property(state, "open", value))];
    if let Some(o) = door_state(t, other) {
        if blocks.block_id(o) == blocks.block_id(state) && blocks.property(o, "half") != half {
            set.push((other, blocks.with_property(o, "open", value)));
        }
    }
    for (cell, new) in set {
        if let Some(new) = new {
            t.level.doors.insert(cell, new);
        }
    }
    t.effect(Effect::Door { cell: door, open });
}

impl DoorInteract {
    /// `isOpen`: false once the door is gone.
    pub fn is_open(&mut self, t: &Turn) -> bool {
        if !self.has_door {
            return false;
        }
        match door_state(t, self.door) {
            Some(s) if is_door(t, s) => crate::mobs::ai::brain::behaviors::door_open(t, s),
            _ => {
                self.has_door = false;
                false
            }
        }
    }

    /// `setOpen`.
    pub fn set_open(&self, t: &mut Turn, open: bool) {
        let Some(state) = door_state(t, self.door).filter(|&s| self.has_door && is_door(t, s))
        else {
            return;
        };
        set_door(t, self.door, state, open);
    }

    /// `canUse`.
    pub fn can_use(&mut self, t: &mut Turn) -> bool {
        if navigation::kind(t) != NavKind::Ground || !t.mob.body.mob.motion.horizontal_collision {
            return false;
        }
        let Some(path) = navigation::path(t).filter(|p| !p.done()).cloned() else {
            return false;
        };
        let [x, _, z] = t.pos();
        let end = (path.index + 2).min(path.nodes.len());
        for node in &path.nodes[..end] {
            self.door = [node[0], node[1] + 1, node[2]];
            let (dx, dz) = (self.door[0] as f64 - x, self.door[2] as f64 - z);
            if dx * dx + dz * dz <= 2.25 {
                self.has_door = wooden_door(t, self.door);
                if self.has_door {
                    return true;
                }
            }
        }
        let [bx, by, bz] = t.block();
        self.door = [bx, by + 1, bz];
        self.has_door = wooden_door(t, self.door);
        self.has_door
    }

    /// `start`.
    pub fn start(&mut self, t: &Turn) {
        self.passed = false;
        self.dir_x = (self.door[0] as f64 + 0.5 - t.x()) as f32;
        self.dir_z = (self.door[2] as f64 + 0.5 - t.z()) as f32;
    }

    /// `tick`: past the door once its centre lies behind.
    pub fn tick(&mut self, t: &Turn) {
        let x = (self.door[0] as f64 + 0.5 - t.x()) as f32;
        let z = (self.door[2] as f64 + 0.5 - t.z()) as f32;
        if self.dir_x * x + self.dir_z * z < 0.0 {
            self.passed = true;
        }
    }
}

/// A door half's state as this tick left it: as a mob set it, else the
/// block.
pub fn door_state(t: &Turn, cell: [i32; 3]) -> Option<u16> {
    t.level
        .doors
        .get(&cell)
        .copied()
        .or_else(|| t.level.block(cell))
}

/// Whether `state` is a door block (`instanceof DoorBlock`).
fn is_door(t: &Turn, state: u16) -> bool {
    t.level.facts.blocks.property(state, "hinge").is_some()
        && t.level.facts.blocks.property(state, "open").is_some()
}

/// `OpenDoorGoal(mob, closeDoorAfter)`; `raid` makes it
/// `RaiderOpenDoorGoal` (only in an active raid).
#[derive(Clone, Debug, PartialEq)]
pub struct OpenDoor {
    pub base: DoorInteract,
    pub close: bool,
    pub forget: i32,
    pub raid: bool,
}

impl OpenDoor {
    pub fn new(close: bool, raid: bool) -> OpenDoor {
        OpenDoor {
            base: DoorInteract::default(),
            close,
            forget: 0,
            raid,
        }
    }
}

impl Goal for OpenDoor {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.base.can_use(t)
            && (!self.raid || crate::mobs::illagers::raider::active_raid(t).is_some())
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        self.close && self.forget > 0 && !self.base.passed
    }

    fn start(&mut self, t: &mut Turn) {
        self.forget = 20;
        self.base.set_open(t, true);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.base.set_open(t, false);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.forget -= 1;
        self.base.tick(t);
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.OpenDoor"
    }
}

/// `BreakDoorGoal(mob, seconds, validDifficulties)`, with a family's
/// condition (`VindicatorBreakDoorGoal`: an active raid and one chance in
/// five to start; its start resets the idle time).
#[derive(Clone, Debug, PartialEq)]
pub struct BreakDoor {
    pub base: DoorInteract,
    pub time: i32,
    pub break_time: i32,
    pub last_progress: i32,
    pub difficulties: &'static [Difficulty],
    pub raid: bool,
}

impl BreakDoor {
    /// `VindicatorBreakDoorGoal`: normal and hard, in an active raid.
    pub fn vindicator() -> BreakDoor {
        BreakDoor {
            base: DoorInteract::default(),
            time: 6,
            break_time: 0,
            last_progress: -1,
            difficulties: &[Difficulty::Normal, Difficulty::Hard],
            raid: true,
        }
    }

    /// `getDoorBreakTime`.
    fn door_time(&self) -> i32 {
        self.time.max(240)
    }

    fn valid(&self, t: &Turn) -> bool {
        self.difficulties.contains(&t.level.difficulty)
    }

    fn raid_ok(&self, t: &Turn) -> bool {
        !self.raid || crate::mobs::illagers::raider::active_raid(t).is_some()
    }

    fn progress(t: &mut Turn, cell: [i32; 3], progress: i32) {
        t.effect(Effect::DestroyProgress { cell, progress });
    }
}

impl Goal for BreakDoor {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if !self.raid_ok(t) {
            return false;
        }
        if self.raid && t.int(reduced(10) as i32) != 0 {
            return false;
        }
        self.base.can_use(t) && t.level.rules.mob_griefing && self.valid(t) && !self.base.is_open(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        if !self.raid_ok(t) {
            return false;
        }
        let c = self.base.door.map(|v| v as f64 + 0.5);
        let p = t.pos();
        let near = (0..3).map(|i| (c[i] - p[i]).powi(2)).sum::<f64>() < 4.0;
        self.break_time <= self.door_time() && !self.base.is_open(t) && near && self.valid(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.base.start(t);
        self.break_time = 0;
        if self.raid {
            t.mind.no_action = 0;
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        Self::progress(t, self.base.door, -1);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.base.tick(t);
        let door = self.base.door;
        if t.int(20) == 0 {
            t.effect(Effect::LevelEvent {
                cell: door,
                kind: 1019,
                data: 0,
            });
            if t.mind.swing.is_none() {
                // `getUsedItemHand`.
                let hand = t
                    .mob
                    .body
                    .mob
                    .using
                    .as_ref()
                    .map_or(Hand::MainHand, |u| u.hand);
                t.swing(hand);
            }
        }
        self.break_time += 1;
        let progress = break_progress(self.break_time, self.door_time());
        if progress != self.last_progress {
            Self::progress(t, door, progress);
            self.last_progress = progress;
        }
        if self.break_time == self.door_time() && self.valid(t) {
            t.effect(Effect::RemoveBlock(door));
            t.effect(Effect::LevelEvent {
                cell: door,
                kind: 1021,
                data: 0,
            });
            // `Block.getId` of what is there after the removal: air.
            t.effect(Effect::LevelEvent {
                cell: door,
                kind: 2001,
                data: 0,
            });
        }
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.BreakDoor"
    }
}

/// `BreakDoorGoal.tick`'s crack stage after `time` of `door_time` ticks:
/// `(int)(time / (float)doorTime * 10)`.
fn break_progress(time: i32, door_time: i32) -> i32 {
    (f(f(time as f64 / door_time as f64) * 10.0)) as i32
}

#[cfg(test)]
mod tests {
    use super::break_progress;

    #[test]
    fn a_door_cracks_in_ten_stages_over_its_break_time() {
        // A vindicator's 240 ticks: a stage each 24, the tenth as it goes.
        assert_eq!(break_progress(1, 240), 0);
        assert_eq!(break_progress(23, 240), 0);
        assert_eq!(break_progress(24, 240), 1);
        assert_eq!(break_progress(239, 240), 9);
        assert_eq!(break_progress(240, 240), 10);
        let stages: std::collections::BTreeSet<i32> =
            (1..240).map(|t| break_progress(t, 240)).collect();
        assert_eq!(
            stages.into_iter().collect::<Vec<_>>(),
            (0..10).collect::<Vec<_>>()
        );
    }
}
