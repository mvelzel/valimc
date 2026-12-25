//! Shelves on the block-update engine (VMC-032c6b): `ShelfBlock` takes power
//! from its neighbours (`neighborChanged`: `powered`, a sound, and losing
//! power leaves its chain), and a powered shelf links with powered shelves
//! beside it that face the same way into a side chain of up to three
//! (`SideChainPartBlock`: `onPlace` connects, `affectNeighborsAfterRemoval`
//! and powering down disconnect). Every write is a `setBlockAndUpdate`.

use super::components::facing;
use super::updater::{Engine, World, ALL, UPDATE_LIMIT};
use crate::worldgen::blocks::BlockTable;

/// `SideChainPartBlock.getMaxChainLength` of a shelf.
const MAX_CHAIN: i32 = 3;

/// A neighbour as `SideChainPartBlock.Neighbors` sees it: a shelf of the
/// chain's facing with its part, or nothing to connect to.
#[derive(Clone, Copy)]
struct Neighbor {
    pos: [i32; 3],
    part: Option<&'static str>,
}

/// `SideChainPart` transitions.
fn connected_right(part: &str) -> &'static str {
    match part {
        "unconnected" | "left" => "left",
        _ => "center",
    }
}

fn connected_left(part: &str) -> &'static str {
    match part {
        "unconnected" | "right" => "right",
        _ => "center",
    }
}

fn disconnected_right(part: &str) -> &'static str {
    match part {
        "unconnected" | "left" => "unconnected",
        _ => "right",
    }
}

fn disconnected_left(part: &str) -> &'static str {
    match part {
        "unconnected" | "right" => "unconnected",
        _ => "left",
    }
}

fn intern(part: &str) -> &'static str {
    match part {
        "left" => "left",
        "right" => "right",
        "center" => "center",
        _ => "unconnected",
    }
}

/// `getClockWise` (a chain's left) and `getCounterClockWise` (its right) of
/// a horizontal direction (`facing`'s index).
fn clockwise(d: usize) -> usize {
    match d {
        2 => 5,
        5 => 3,
        3 => 4,
        _ => 2,
    }
}

fn counter_clockwise(d: usize) -> usize {
    match d {
        2 => 4,
        4 => 3,
        3 => 5,
        _ => 2,
    }
}

fn step(pos: [i32; 3], d: usize, n: i32) -> [i32; 3] {
    let s = super::STEP[d];
    [pos[0] + s[0] * n, pos[1] + s[1] * n, pos[2] + s[2] * n]
}

/// `ShelfBlock.isConnectable`: a powered one of `#wooden_shelves`.
pub(super) fn connectable(table: &BlockTable, state: u16) -> bool {
    table.value(state, "powered") == Some("true")
        && table
            .tag("minecraft:wooden_shelves")
            .is_ok_and(|shelves| table.in_tag(state, shelves))
}

/// `ShelfBlock.getAnalogOutputSignal`'s side: a shelf answers only a
/// comparator facing the way it faces (reading it from behind).
pub(super) fn answers(table: &BlockTable, state: u16, comparator_facing: usize) -> bool {
    table.class_name(state) != "ShelfBlock" || facing(table, state) == comparator_facing
}

impl<W: World> Engine<'_, W> {
    /// `ShelfBlock.neighborChanged`: power sets `powered` (losing it leaves
    /// the chain) and plays `activate` or `deactivate`.
    pub(super) fn shelf_neighbor_changed(&mut self, pos: [i32; 3], state: u16, sounds: [u16; 4]) {
        let Some(signal) = self.decide(|e| e.has_neighbor_signal(pos)) else {
            return;
        };
        let table = self.rules.table.clone();
        if (table.value(state, "powered") == Some("true")) == signal {
            return;
        }
        let mut new = table
            .with(state, "powered", if signal { "true" } else { "false" })
            .unwrap_or(state);
        if !signal {
            new = table.with(new, "side_chain", "unconnected").unwrap_or(new);
        }
        self.set_block(pos, new, ALL, UPDATE_LIMIT);
        let centre = pos.map(|c| c as f64 + 0.5);
        self.sound(centre, sounds[if signal { 0 } else { 1 }], 1.0, 1.0, false);
    }

    /// `ShelfBlock.onPlace`: a powered shelf joins its neighbours' chains,
    /// an unpowered one leaves them.
    pub(super) fn shelf_placed(&mut self, pos: [i32; 3], old: u16, state: u16) {
        let table = self.rules.table.clone();
        if table.value(state, "powered") == Some("true") {
            self.shelf_powering_up(pos, old, state);
        } else {
            self.shelf_powering_down(pos, state);
        }
    }

    /// `updateNeighborsAfterPoweringDown`: the left neighbour lets go of its
    /// right, then the right of its left.
    pub(super) fn shelf_powering_down(&mut self, pos: [i32; 3], state: u16) {
        let table = self.rules.table.clone();
        let facing = facing(&table, state);
        let Some(left) = self.decide(|e| e.chain_neighbor(pos, facing, clockwise(facing), 1))
        else {
            return;
        };
        if let Some(part) = left.part {
            self.set_part(left.pos, disconnected_right(part));
        }
        let Some(right) =
            self.decide(|e| e.chain_neighbor(pos, facing, counter_clockwise(facing), 1))
        else {
            return;
        };
        if let Some(part) = right.part {
            self.set_part(right.pos, disconnected_left(part));
        }
    }

    /// `updateSelfAndNeighborsOnPoweringUp`: joins the chains on either side
    /// while the whole stays within three, unless a neighbour's connecting
    /// write placed it.
    fn shelf_powering_up(&mut self, pos: [i32; 3], old: u16, state: u16) {
        let table = self.rules.table.clone();
        if !connectable(&table, state) {
            return;
        }
        let part = table.value(state, "side_chain").unwrap_or("unconnected");
        let before = connectable(&table, old)
            && table.value(old, "side_chain").unwrap_or("unconnected") != "unconnected";
        if part != "unconnected" || before {
            return;
        }
        let facing = facing(&table, state);
        let Some((left, right, on_left, on_right)) = self.decide(|e| {
            let left = e.chain_neighbor(pos, facing, clockwise(facing), 1);
            let right = e.chain_neighbor(pos, facing, counter_clockwise(facing), 1);
            let on_left = if left.part.is_some() {
                e.chain_length(left.pos)
            } else {
                0
            };
            let on_right = if right.part.is_some() {
                e.chain_length(right.pos)
            } else {
                0
            };
            (left, right, on_left, on_right)
        }) else {
            return;
        };
        let mut own = "unconnected";
        let mut length = 1;
        if on_left > 0 && length + on_left <= MAX_CHAIN {
            own = connected_left(own);
            if let Some(part) = left.part {
                self.set_part(left.pos, connected_right(part));
            }
            length += on_left;
        }
        if on_right > 0 && length + on_right <= MAX_CHAIN {
            own = connected_right(own);
            if let Some(part) = right.part {
                self.set_part(right.pos, connected_left(part));
            }
        }
        self.set_part(pos, own);
    }

    /// The neighbour `steps` cells towards `d` of a chain facing `facing`.
    fn chain_neighbor(&mut self, pos: [i32; 3], facing_d: usize, d: usize, steps: i32) -> Neighbor {
        let at = step(pos, d, steps);
        let state = self.world.get(at);
        let table = self.rules.table.clone();
        let part = if connectable(&table, state) && facing(&table, state) == facing_d {
            Some(intern(
                table.value(state, "side_chain").unwrap_or("unconnected"),
            ))
        } else {
            None
        };
        Neighbor { pos: at, part }
    }

    /// `getAllBlocksConnectedTo(pos).size()`.
    fn chain_length(&mut self, pos: [i32; 3]) -> i32 {
        let table = self.rules.table.clone();
        let state = self.world.get(pos);
        if !connectable(&table, state) {
            return 0;
        }
        let facing = facing(&table, state);
        let mut length = 1;
        for (d, end) in [
            (clockwise(facing), "left"),
            (counter_clockwise(facing), "right"),
        ] {
            for steps in 1..MAX_CHAIN {
                let neighbor = self.chain_neighbor(pos, facing, d, steps);
                match neighbor.part {
                    Some(part) => {
                        if part == "center" || part == end {
                            length += 1;
                        }
                        if part != "center" {
                            break;
                        }
                    }
                    None => break,
                }
            }
        }
        length
    }

    /// `SideChainPartBlock.setPart`: the cell's current state takes `part`
    /// when it differs.
    fn set_part(&mut self, pos: [i32; 3], part: &str) {
        let Some(state) = self.decide(|e| e.world.get(pos)) else {
            return;
        };
        let table = self.rules.table.clone();
        if table.value(state, "side_chain") == Some(part) {
            return;
        }
        if let Some(new) = table.with(state, "side_chain", part) {
            self.set_block(pos, new, ALL, UPDATE_LIMIT);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parts_connect_and_disconnect_as_side_chain_part_does() {
        assert_eq!(connected_right("unconnected"), "left");
        assert_eq!(connected_right("right"), "center");
        assert_eq!(connected_left("unconnected"), "right");
        assert_eq!(connected_left("left"), "center");
        assert_eq!(disconnected_right("center"), "right");
        assert_eq!(disconnected_right("left"), "unconnected");
        assert_eq!(disconnected_left("center"), "left");
        assert_eq!(disconnected_left("right"), "unconnected");
    }

    #[test]
    fn left_is_clockwise_of_the_facing() {
        // North faces -z; its left (clockwise) is east.
        assert_eq!(clockwise(2), 5);
        assert_eq!(counter_clockwise(2), 4);
        for d in 2..6 {
            assert_eq!(counter_clockwise(clockwise(d)), d);
        }
    }
}
