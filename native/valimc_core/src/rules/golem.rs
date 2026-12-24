//! Golems built of blocks (VMC-043m1, `CarvedPumpkinBlock.onPlace`): a
//! carved pumpkin or a jack o'lantern that completes a pattern takes its
//! blocks away and leaves a golem; a copper golem's copper becomes a copper
//! chest (VMC-043m2). A pattern stands in any of its 24 turns
//! (`BlockPattern.find`), its front corner in the cells from the pumpkin up,
//! south and east.
//!
//! A wither is built the same way (VMC-045b2b, `WitherSkullBlock.checkSpawn`),
//! of soul sand or soil and three skulls, but only as somebody places a skull.

use super::fluid::BREAK;
use super::updater::{Engine, World, CLIENTS, UPDATE_LIMIT};
use super::STEP;
use crate::column::MIN_Y;
use crate::worldgen::blocks::{BlockSet, BlockTable};

/// What a cell of a pattern holds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Part {
    /// A carved pumpkin or a jack o'lantern, a wither's skull; anything where
    /// only the place for one is asked (`canSpawnGolem`, `canSpawnMob`).
    Head,
    Body,
    Air,
}

/// A golem's pattern: its rows from the top, its head and body blocks and the
/// cell (right, down) it stands in.
#[derive(Debug)]
struct Pattern {
    rows: &'static [&'static [Part]],
    head: BlockSet,
    body: BlockSet,
    stands: (i32, i32),
}

const SNOW: &[&[Part]] = &[&[Part::Head], &[Part::Body], &[Part::Body]];
const IRON: &[&[Part]] = &[
    &[Part::Air, Part::Head, Part::Air],
    &[Part::Body, Part::Body, Part::Body],
    &[Part::Air, Part::Body, Part::Air],
];

const WITHER: &[&[Part]] = &[
    &[Part::Head, Part::Head, Part::Head],
    &[Part::Body, Part::Body, Part::Body],
    &[Part::Air, Part::Body, Part::Air],
];

const COPPER: &[&[Part]] = &[&[Part::Head], &[Part::Body]];

/// Copper's stages, unaffected to oxidized: a block's name and the start of
/// its chest's.
const STAGES: [(&str, &str); 4] = [
    ("copper_block", ""),
    ("exposed_copper", "exposed_"),
    ("weathered_copper", "weathered_"),
    ("oxidized_copper", "oxidized_"),
];

/// The horizontal directions by name, each the clockwise turn of the one
/// before it, with their steps.
const TURNS: [(&str, [i32; 3]); 4] = [
    ("north", [0, 0, -1]),
    ("east", [1, 0, 0]),
    ("south", [0, 0, 1]),
    ("west", [-1, 0, 0]),
];

/// The golem a pattern gives, in the order they are tried.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Golem {
    Snow = 0,
    Iron = 1,
    /// A copper golem of its copper's stage.
    Copper = 2,
    ExposedCopper = 3,
    WeatheredCopper = 4,
    OxidizedCopper = 5,
    /// A wither, in a pattern across the z axis (yaw 0) or the x axis (90).
    Wither = 6,
    TurnedWither = 7,
}

const COPPERS: [Golem; 4] = [
    Golem::Copper,
    Golem::ExposedCopper,
    Golem::WeatheredCopper,
    Golem::OxidizedCopper,
];

/// A block of `#minecraft:copper` and the chest of its kind.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Copper {
    block: u16,
    chest: u16,
    stage: usize,
    waxed: bool,
}

#[derive(Debug)]
pub struct Golems {
    patterns: [(Golem, Pattern); 3],
    wither: Pattern,
    /// Unwaxed copper by stage, then waxed.
    copper: Vec<Copper>,
}

impl Golems {
    pub fn new(table: &BlockTable) -> Result<Golems, String> {
        let one = |name: &str| Ok::<_, String>(BlockSet::from_blocks([table.block(name)?]));
        let mut copper = Vec::with_capacity(8);
        for wax in ["", "waxed_"] {
            for (stage, (block, chest)) in STAGES.iter().enumerate() {
                copper.push(Copper {
                    block: table.block(&format!("{wax}{block}"))?,
                    chest: table.block(&format!("{wax}{chest}copper_chest"))?,
                    stage,
                    waxed: !wax.is_empty(),
                });
            }
        }
        let heads = |names: [&str; 2]| {
            Ok::<_, String>(BlockSet::from_blocks([
                table.block(names[0])?,
                table.block(names[1])?,
            ]))
        };
        let pumpkins = || heads(["carved_pumpkin", "jack_o_lantern"]);
        Ok(Golems {
            wither: Pattern {
                rows: WITHER,
                head: heads(["wither_skeleton_skull", "wither_skeleton_wall_skull"])?,
                body: table.tag("minecraft:wither_summon_base_blocks")?.clone(),
                stands: (1, 2),
            },
            patterns: [
                (
                    Golem::Snow,
                    Pattern {
                        rows: SNOW,
                        head: pumpkins()?,
                        body: one("snow_block")?,
                        stands: (0, 2),
                    },
                ),
                (
                    Golem::Iron,
                    Pattern {
                        rows: IRON,
                        head: pumpkins()?,
                        body: one("iron_block")?,
                        stands: (1, 2),
                    },
                ),
                (
                    Golem::Copper,
                    Pattern {
                        rows: COPPER,
                        head: pumpkins()?,
                        body: table.tag("minecraft:copper")?.clone(),
                        stands: (0, 0),
                    },
                ),
            ],
            copper,
        })
    }

    /// `CopperChestBlock.getFromCopperBlock`: the chest of copper `block` at
    /// `pos` facing `turn`, joined to a single copper chest beside it that
    /// faces the same way: both then of the less oxidized one's block,
    /// unwaxed where only one of them is waxed.
    fn chest(
        &self,
        table: &BlockTable,
        read: &mut dyn FnMut([i32; 3]) -> u16,
        block: u16,
        pos: [i32; 3],
        turn: usize,
    ) -> Option<u16> {
        let own = self
            .copper
            .iter()
            .find(|c| c.block == block)
            .unwrap_or(&self.copper[0]);
        let facing = TURNS[turn].0;
        let state = table.with(table.default_state_of(own.chest), "facing", facing)?;
        for (side, part) in [(1, "left"), (3, "right")] {
            let step = TURNS[(turn + side) % 4].1;
            let beside = read(std::array::from_fn(|i| pos[i] + step[i]));
            let id = table.block_of(beside);
            let Some(other) = self.copper.iter().find(|c| c.chest == id) else {
                continue;
            };
            if table.value(beside, "type") != Some("single")
                || table.value(beside, "facing") != Some(facing)
            {
                continue;
            }
            let least = if own.stage <= other.stage { own } else { other };
            let waxed = least.waxed && own.waxed == other.waxed;
            let chest = self
                .copper
                .iter()
                .find(|c| c.stage == least.stage && c.waxed == waxed)?;
            let state = table.with(table.default_state_of(chest.chest), "facing", facing)?;
            return table.with(state, "type", part);
        }
        Some(state)
    }
}

/// A pattern found: its front top left cell, the way it faces and the steps
/// right and up.
#[derive(Clone, Copy)]
struct Match {
    corner: [i32; 3],
    front: [i32; 3],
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
    fn holds(&mut self, part: Part, pattern: &Pattern, cell: [i32; 3], base: bool) -> bool {
        if part == Part::Head && base {
            return true;
        }
        let state = self.world.get(cell);
        let table = self.rules.table.as_ref();
        match part {
            Part::Air => table.is_air(state),
            Part::Body => table.in_tag(state, &pattern.body),
            Part::Head => table.in_tag(state, &pattern.head),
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
                        front,
                        right: cross(front, STEP[up]),
                        up: STEP[up],
                    };
                    let holds = (0..width).all(|x| {
                        (0..height).all(|y| {
                            let cell = found.cell(x as i32, y as i32);
                            self.holds(pattern.rows[y][x], pattern, cell, base)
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
        let heads = &rules.golems.patterns[0].1.head;
        if !table.in_tag(state, heads) || table.block_of(old) == block {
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

    /// `WitherSkullBlock.canSpawnMob`: a skull at `pos` may complete a wither.
    pub(super) fn wither_base(&mut self, pos: [i32; 3]) -> bool {
        let pattern = &self.rules.golems.wither;
        self.level.difficulty > 0
            && pos[1] >= MIN_Y + 2
            && self.decide(|e| e.find_golem(pattern, pos, true).is_some()) == Some(true)
    }

    /// `WitherSkullBlock.checkSpawn` of a skull somebody placed at `pos`:
    /// whether it is one. A wither faces across its pattern.
    pub(super) fn skull_placed(&mut self, pos: [i32; 3]) -> bool {
        let pattern = &self.rules.golems.wither;
        let state = self.world.get(pos);
        if !self.rules.table.in_tag(state, &pattern.head) {
            return false;
        }
        if self.level.difficulty > 0 {
            if let Some(Some(found)) = self.decide(|e| e.find_golem(pattern, pos, false)) {
                let wither = if found.front[0] != 0 {
                    Golem::Wither
                } else {
                    Golem::TurnedWither
                };
                self.build_golem(wither, pattern, found);
            }
        }
        true
    }

    /// `spawnGolemInWorld`: the pattern's blocks go with their break events,
    /// the golem comes, and their neighbours hear of it; then a copper
    /// golem's copper is a chest (`replaceCopperBlockWithChest`).
    fn build_golem(&mut self, golem: Golem, pattern: &Pattern, found: Match) {
        let table = self.rules.table.as_ref();
        let air = table.default_state("air").unwrap_or(0);
        let (width, height) = (pattern.rows[0].len() as i32, pattern.rows.len() as i32);
        let cells: Vec<[i32; 3]> = (0..width)
            .flat_map(|x| (0..height).map(move |y| (x, y)))
            .map(|(x, y)| found.cell(x, y))
            .collect();
        let states: Vec<u16> = cells.iter().map(|&cell| self.world.get(cell)).collect();
        for (&cell, &state) in cells.iter().zip(&states) {
            self.set_block(cell, air, CLIENTS, UPDATE_LIMIT);
            self.event(cell, BREAK, state as i32);
        }
        let copper = (golem == Golem::Copper).then(|| (cells[1], states[0], states[1]));
        let golem = copper.map_or(golem, |(_, _, body)| self.copper_golem(body));
        let (right, down) = pattern.stands;
        self.report.golems.push((found.cell(right, down), golem));
        let block = self.rules.table.block_of(air);
        for cell in cells {
            self.update_neighbors_at(cell, block, None);
        }
        if let Some((cell, head, body)) = copper {
            self.copper_chest(cell, head, body);
        }
    }

    /// `getWeatherStateFromPattern`: the golem of the copper's stage.
    fn copper_golem(&self, body: u16) -> Golem {
        let block = self.rules.table.block_of(body);
        let copper = &self.rules.golems.copper;
        let stage = copper
            .iter()
            .find(|c| c.block == block)
            .map_or(0, |c| c.stage);
        COPPERS[stage]
    }

    /// The copper `body` stood at `cell` is a chest of its kind that faces
    /// as the head did.
    fn copper_chest(&mut self, cell: [i32; 3], head: u16, body: u16) {
        let rules = self.rules;
        let table = rules.table.as_ref();
        let facing = table.value(head, "facing");
        let turn = TURNS.iter().position(|(name, _)| facing == Some(name));
        let block = table.block_of(body);
        let chest = self.decide(|e| {
            let mut read = |pos| e.world.get(pos);
            rules
                .golems
                .chest(table, &mut read, block, cell, turn.unwrap_or(0))
        });
        if let Some(Some(chest)) = chest {
            self.set_block(cell, chest, CLIENTS, UPDATE_LIMIT);
        }
    }
}
