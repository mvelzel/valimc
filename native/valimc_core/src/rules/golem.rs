//! Golems built of blocks (VMC-043m1, `CarvedPumpkinBlock.onPlace`): a
//! carved pumpkin or a jack o'lantern that completes a pattern takes its
//! blocks away and leaves a golem. A pattern stands in any of its 24 turns
//! (`BlockPattern.find`), its front corner in the cells from the pumpkin up,
//! south and east.

use super::fluid::BREAK;
use super::updater::{Engine, World, CLIENTS, UPDATE_LIMIT};
use super::STEP;
use crate::worldgen::blocks::BlockTable;

/// What a cell of a pattern holds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Part {
    /// A carved pumpkin or a jack o'lantern; anything where only the place
    /// for one is asked (`canSpawnGolem`).
    Head,
    Body,
    Air,
}

/// A golem's pattern: its rows from the top, its body block and the cell
/// (right, down) it stands in.
#[derive(Debug)]
struct Pattern {
    rows: &'static [&'static [Part]],
    body: u16,
    stands: (i32, i32),
}

const SNOW: &[&[Part]] = &[&[Part::Head], &[Part::Body], &[Part::Body]];
const IRON: &[&[Part]] = &[
    &[Part::Air, Part::Head, Part::Air],
    &[Part::Body, Part::Body, Part::Body],
    &[Part::Air, Part::Body, Part::Air],
];

/// The golem a pattern gives, in the order they are tried.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Golem {
    Snow = 0,
    Iron = 1,
}

#[derive(Debug)]
pub struct Golems {
    heads: [u16; 2],
    patterns: [(Golem, Pattern); 2],
}

impl Golems {
    pub fn new(table: &BlockTable) -> Result<Golems, String> {
        Ok(Golems {
            heads: [
                table.block("carved_pumpkin")?,
                table.block("jack_o_lantern")?,
            ],
            patterns: [
                (
                    Golem::Snow,
                    Pattern {
                        rows: SNOW,
                        body: table.block("snow_block")?,
                        stands: (0, 2),
                    },
                ),
                (
                    Golem::Iron,
                    Pattern {
                        rows: IRON,
                        body: table.block("iron_block")?,
                        stands: (1, 2),
                    },
                ),
            ],
        })
    }
}

/// A pattern found: its front top left cell and the steps right and up.
#[derive(Clone, Copy)]
struct Match {
    corner: [i32; 3],
    right: [i32; 3],
    up: [i32; 3],
}

impl Match {
    fn cell(&self, right: i32, down: i32) -> [i32; 3] {
        std::array::from_fn(|i| self.corner[i] + self.right[i] * right - self.up[i] * down)
    }
}

fn cross(a: [i32; 3], b: [i32; 3]) -> [i32; 3] {
    [
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    ]
}

impl<W: World> Engine<'_, W> {
    fn holds(&mut self, part: Part, body: u16, cell: [i32; 3], base: bool) -> bool {
        if part == Part::Head && base {
            return true;
        }
        let state = self.world.get(cell);
        let table = self.rules.table.as_ref();
        match part {
            Part::Air => table.is_air(state),
            Part::Body => table.block_of(state) == body,
            Part::Head => self.rules.golems.heads.contains(&table.block_of(state)),
        }
    }

    /// `BlockPattern.find`.
    fn find_golem(&mut self, pattern: &Pattern, origin: [i32; 3], base: bool) -> Option<Match> {
        let (width, height) = (pattern.rows[0].len(), pattern.rows.len());
        let size = width.max(height) as i32;
        for i in 0..size * size * size {
            let corner = [
                origin[0] + i % size,
                origin[1] + i / size % size,
                origin[2] + i / (size * size),
            ];
            for (forwards, &front) in STEP.iter().enumerate() {
                for up in (0..6).filter(|up| up / 2 != forwards / 2) {
                    let found = Match {
                        corner,
                        right: cross(front, STEP[up]),
                        up: STEP[up],
                    };
                    let holds = (0..width).all(|x| {
                        (0..height).all(|y| {
                            let cell = found.cell(x as i32, y as i32);
                            self.holds(pattern.rows[y][x], pattern.body, cell, base)
                        })
                    });
                    if holds {
                        return Some(found);
                    }
                }
            }
        }
        None
    }

    /// `CarvedPumpkinBlock.canSpawnGolem`: a pumpkin at `pos` would complete
    /// a golem.
    pub(super) fn golem_base(&mut self, pos: [i32; 3]) -> bool {
        let rules = self.rules;
        self.decide(|e| {
            rules
                .golems
                .patterns
                .iter()
                .any(|(_, pattern)| e.find_golem(pattern, pos, true).is_some())
        }) == Some(true)
    }

    /// `CarvedPumpkinBlock.onPlace` over another block (`trySpawnGolem`).
    pub(super) fn golem_placed(&mut self, pos: [i32; 3], old: u16, state: u16) {
        let rules = self.rules;
        let table = rules.table.as_ref();
        let block = table.block_of(state);
        if !rules.golems.heads.contains(&block) || table.block_of(old) == block {
            return;
        }
        for (golem, pattern) in &rules.golems.patterns {
            let Some(found) = self.decide(|e| e.find_golem(pattern, pos, false)) else {
                return;
            };
            if let Some(found) = found {
                self.build_golem(*golem, pattern, found);
                return;
            }
        }
    }

    /// `spawnGolemInWorld`: the pattern's blocks go with their break events,
    /// the golem comes, and their neighbours hear of it.
    fn build_golem(&mut self, golem: Golem, pattern: &Pattern, found: Match) {
        let table = self.rules.table.as_ref();
        let air = table.default_state("air").unwrap_or(0);
        let (width, height) = (pattern.rows[0].len() as i32, pattern.rows.len() as i32);
        let cells: Vec<[i32; 3]> = (0..width)
            .flat_map(|x| (0..height).map(move |y| (x, y)))
            .map(|(x, y)| found.cell(x, y))
            .collect();
        let states: Vec<u16> = cells.iter().map(|&cell| self.world.get(cell)).collect();
        for (&cell, state) in cells.iter().zip(states) {
            self.set_block(cell, air, CLIENTS, UPDATE_LIMIT);
            self.event(cell, BREAK, state as i32);
        }
        let (right, down) = pattern.stands;
        self.report.golems.push((found.cell(right, down), golem));
        let block = self.rules.table.block_of(air);
        for cell in cells {
            self.update_neighbors_at(cell, block, None);
        }
    }
}
