//! Creaking hearts in live play (VMC-043m4, `CreakingHeartBlock` and what its
//! block entity changes of the level): one between pale oak logs along its
//! axis takes root, awake at night and dormant by day; one whose creaking was
//! hurt lets resin out of the logs around it. Its creaking is the owner's,
//! which asks for these as it ticks the block entity.

use super::at;
use super::updater::{Engine, World, ALL, UPDATE_LIMIT};
use crate::worldgen::blocks::{BlockSet, BlockTable, FLUID_WATER};
use std::collections::{HashSet, VecDeque};

/// How far through the logs resin spreads, and past how many cells.
const DEPTH: i32 = 2;
const CELLS: usize = 64;
const FACES: [&str; 6] = ["down", "up", "north", "south", "west", "east"];

/// What a heart's tick found (`Engine::heart`).
pub const UPROOTED: i32 = 0;
pub const DORMANT: i32 = 1;
pub const AWAKE: i32 = 2;
/// No heart, or one whose logs are past the group's edge.
pub const UNKNOWN: i32 = -1;

#[derive(Debug)]
pub struct Hearts {
    heart: u16,
    logs: BlockSet,
    water: u16,
    resin: u16,
    resin_state: u16,
}

impl Hearts {
    pub fn new(table: &BlockTable) -> Result<Hearts, String> {
        Ok(Hearts {
            heart: table.block("creaking_heart")?,
            logs: table.tag("minecraft:pale_oak_logs")?.clone(),
            water: table.block("water")?,
            resin: table.block("resin_clump")?,
            resin_state: table.default_state("resin_clump")?,
        })
    }

    pub fn is_heart(&self, table: &BlockTable, state: u16) -> bool {
        table.block_of(state) == self.heart
    }

    /// Whether `state` is a heart without its logs.
    pub fn uprooted(&self, table: &BlockTable, state: u16) -> bool {
        self.is_heart(table, state)
            && table.value(state, "creaking_heart_state") == Some("uprooted")
    }
}

impl<W: World> Engine<'_, W> {
    fn is_pale_log(&mut self, pos: [i32; 3]) -> bool {
        let state = self.world.get(pos);
        self.rules.table.in_tag(state, &self.rules.hearts.logs)
    }

    /// `hasRequiredLogs`; None past the group's edge.
    fn rooted(&mut self, pos: [i32; 3], state: u16) -> Option<bool> {
        let axis = self.rules.table.value(state, "axis")?.to_owned();
        let ends = match axis.as_str() {
            "x" => [4, 5],
            "y" => [0, 1],
            _ => [2, 3],
        };
        self.decide(|e| {
            ends.iter().all(|&d| {
                let log = e.world.get(at(pos, d));
                e.rules.table.in_tag(log, &e.rules.hearts.logs)
                    && e.rules.table.value(log, "axis") == Some(axis.as_str())
            })
        })
    }

    /// `CREAKING_ACTIVE`, as the heart's state.
    fn rooted_state(&self, pos: [i32; 3]) -> (&'static str, i32) {
        if self.here(|a| &a.creakings, pos) {
            ("awake", AWAKE)
        } else {
            ("dormant", DORMANT)
        }
    }

    /// A heart's scheduled tick, and what a `placed` one starts as
    /// (`updateState`; placed by the placement facts as by day); whether the
    /// block is one.
    pub(super) fn heart_tick(&mut self, pos: [i32; 3], state: u16, placed: bool) -> bool {
        if !self.rules.hearts.is_heart(&self.rules.table, state) {
            return false;
        }
        if (placed || self.rules.hearts.uprooted(&self.rules.table, state))
            && self.rooted(pos, state) == Some(true)
        {
            self.turn_heart(pos, state, self.rooted_state(pos).0);
        }
        true
    }

    fn turn_heart(&mut self, pos: [i32; 3], state: u16, name: &str) {
        let turned = self.rules.table.with(state, "creaking_heart_state", name);
        if let Some(turned) = turned.filter(|&t| t != state) {
            self.set_block(pos, turned, ALL, UPDATE_LIMIT);
        }
    }

    /// A heart's block entity looking at its block (`updateCreakingState`),
    /// `held` while it has a creaking: what it is after.
    pub fn heart(&mut self, pos: [i32; 3], held: bool) -> i32 {
        if !self.world.owns(pos) {
            return UNKNOWN;
        }
        let state = self.world.get(pos);
        if !self.rules.hearts.is_heart(&self.rules.table, state) {
            return UNKNOWN;
        }
        let rooted = match self.rooted(pos, state) {
            None => return UNKNOWN,
            Some(rooted) => rooted || held,
        };
        let (name, found) = if rooted {
            self.rooted_state(pos)
        } else {
            ("uprooted", UPROOTED)
        };
        self.turn_heart(pos, state, name);
        found
    }

    /// `CreakingHeartBlockEntity.spreadResin`: a clump on a free face of a log
    /// near the heart at `pos`; whether there was one.
    pub fn resin(&mut self, pos: [i32; 3]) -> bool {
        if !self.world.owns(pos) {
            return false;
        }
        let mut queue = VecDeque::from([(pos, 0)]);
        let mut seen = HashSet::new();
        while let Some((cell, depth)) = queue.pop_front() {
            if !seen.insert(cell) {
                continue;
            }
            self.charge(12);
            if self.is_pale_log(cell) && self.resin_on(cell) {
                return true;
            }
            if seen.len() >= CELLS {
                break;
            }
            if depth < DEPTH {
                for d in self.shuffled() {
                    let beside = at(cell, d);
                    if self.is_pale_log(beside) {
                        queue.push_back((beside, depth + 1));
                    }
                }
            }
        }
        false
    }

    /// A clump beside the log at `log`, on its first free face.
    fn resin_on(&mut self, log: [i32; 3]) -> bool {
        for d in self.shuffled() {
            let cell = at(log, d);
            if !self.world.owns(cell) {
                continue;
            }
            let state = self.world.get(cell);
            let rules = self.rules;
            let (table, hearts) = (rules.table.as_ref(), &rules.hearts);
            let clump = if table.is_air(state) {
                hearts.resin_state
            } else if table.block_of(state) == hearts.water && table.fluid(state) == FLUID_WATER {
                table
                    .with(hearts.resin_state, "waterlogged", "true")
                    .unwrap_or(hearts.resin_state)
            } else {
                state
            };
            let face = FACES[d ^ 1];
            if table.block_of(clump) != hearts.resin || table.value(clump, face) == Some("true") {
                continue;
            }
            if let Some(clump) = table.with(clump, face, "true") {
                self.set_block(cell, clump, ALL, UPDATE_LIMIT);
                self.play_at(cell, "minecraft:block.resin.place", 1.0, 1.0);
                return true;
            }
        }
        false
    }

    /// `Util.shuffledCopy(Direction.values())`.
    fn shuffled(&mut self) -> [usize; 6] {
        let mut faces = [0, 1, 2, 3, 4, 5];
        for i in (2..=6).rev() {
            let with = self.world.next_int(i as i32) as usize;
            faces.swap(i - 1, with);
        }
        faces
    }
}
