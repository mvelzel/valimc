//! A command's blocks set one after another (`/setblock`, `/fill`, `/clone`):
//! each `Step` is a `Level.setBlock` with that command's flags, so a block
//! that loses its support meanwhile drops; once all are set, each `settle`
//! tells its neighbours (`ServerLevel.updateNeighboursOnBlockSet`).

use super::updater::{ALL, CLIENTS, Engine, UPDATE_LIMIT, UPDATE_SHAPE_ORDER, World};
use super::{Rules, at};
use crate::hash::CellMap;
use crate::worldgen::blocks::LIQUID_BLOCK;

/// Nothing hears of it: not the neighbours, nor the block itself (flags 816).
pub const SILENT: u8 = 1;
/// The neighbours hear of it at once (`UPDATE_ALL`).
pub const UPDATES: u8 = 2;
/// The state takes its shape from its neighbours first (`BlockInput.place`).
pub const SHAPED: u8 = 4;
/// Not where the cell is as planned.
pub const NOT_PLANNED: u8 = 8;
/// Not where the planned block is gone by now, leaving air.
pub const NOT_EMPTIED: u8 = 16;
/// The neighbours hear of the cell right after, changed or not
/// (`Level.updateNeighborsAt`).
pub const TOLD: u8 = 32;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Step {
    pub pos: [i32; 3],
    pub state: u16,
    /// What the cell held when the command was planned.
    pub planned: u16,
    /// Bit `i`: the command names the block's `i`-th property, which keeps
    /// its value (`BlockInput.overwriteWithDefinedProperties`).
    pub defined: u16,
    pub how: u8,
}

/// Each cell's state before its first step, and whether a step changed it.
pub type Touched = CellMap<[i32; 3], (u16, bool)>;

impl<W: World> Engine<'_, W> {
    /// Whether the step changed its cell.
    pub fn step(&mut self, step: &Step, touched: &mut Touched) -> bool {
        let pos = step.pos;
        if !self.world.owns(pos) {
            return false;
        }
        let rules = self.rules;
        let table = rules.table.as_ref();
        let found = self.world.get(pos);
        let emptied = table.is_air(found) && !table.is_air(step.planned);
        let unless = if emptied { NOT_EMPTIED } else { NOT_PLANNED };
        if step.how & unless != 0 {
            return false;
        }
        touched.entry(pos).or_insert((found, false));
        let changed = if step.how & SILENT != 0 {
            self.set_silently(pos, found, step.state)
        } else {
            let state = if step.how & SHAPED != 0 {
                self.shaped_step(step)
            } else {
                step.state
            };
            let flags = if step.how & UPDATES != 0 {
                ALL
            } else {
                CLIENTS
            };
            self.set_placed(pos, state, flags, UPDATE_LIMIT)
        };
        if changed {
            touched.entry(pos).and_modify(|cell| cell.1 = true);
        }
        if step.how & TOLD != 0 {
            self.update_neighbors_at(pos, table.block_of(step.state), None);
        }
        changed
    }

    /// `updateNeighboursOnBlockSet` at a cell that a step changed, or
    /// (`always`) at any.
    pub fn settle(&mut self, pos: [i32; 3], always: bool, touched: &Touched) -> bool {
        if !self.world.owns(pos) {
            return false;
        }
        let new = self.world.get(pos);
        let (old, changed) = touched.get(&pos).copied().unwrap_or((new, false));
        if !changed && !always {
            return false;
        }
        let table = self.rules.table.as_ref();
        let block = table.block_of(new);
        if table.block_of(old) != block {
            self.removed(pos, old, false);
        }
        self.update_neighbors_at(pos, block, None);
        if self.has_analog(new) {
            self.update_neighbour_for_output_signal(pos, block);
        }
        true
    }

    fn set_silently(&mut self, pos: [i32; 3], old: u16, state: u16) -> bool {
        if old == state {
            return false;
        }
        self.world.set(pos, state);
        self.report.sent.insert(pos);
        self.forget(pos, old, state);
        true
    }

    /// `Block.updateFromNeighbourShapes` of the step's state at its cell, less
    /// the properties the command names. Neighbours past the owner have no say.
    fn shaped_step(&mut self, step: &Step) -> u16 {
        let rules: &Rules = self.rules;
        let table = rules.table.as_ref();
        let (pos, given) = (step.pos, step.state);
        // These only look after themselves, once set.
        if table.is_air(given)
            || table.flag(given, LIQUID_BLOCK)
            || table.block_of(given) == rules.portals.block()
            || (rules.fluids.as_ref()).is_some_and(|f| f.bubbles.is_column(table, given))
        {
            return given;
        }
        let mut state = given;
        for d in UPDATE_SHAPE_ORDER {
            let beside = at(pos, d);
            if !self.world.owns(beside) {
                continue;
            }
            let neighbour = self.world.get(beside);
            let mark = self.world.begin();
            let next =
                rules.live_update_shape(&mut self.world, state, pos, d, Some((beside, neighbour)));
            if self.world.crossed(mark) {
                self.report.stopped += 1;
            } else if let Ok(next) = next {
                state = next;
            }
            if table.is_air(state) {
                return given;
            }
        }
        if state != given {
            for (i, name) in table.property_names(given).enumerate() {
                if step.defined >> i & 1 == 1 {
                    let value = table.value(given, name).unwrap_or_default();
                    state = table.with(state, name, value).unwrap_or(state);
                }
            }
        }
        state
    }
}
