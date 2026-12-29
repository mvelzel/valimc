//! Speleothems in live play (VMC-031d): pointed dripstone, sulfur spikes and
//! icicles grow (`SpeleothemBlock.growStalactiteOrStalagmiteIfPossible`),
//! break and fall when their hold goes, and dripstone's drops dry mud and fill
//! the cauldrons below (`PointedDripstoneBlock.maybeTransferFluid`,
//! `AbstractCauldronBlock.tick`). Icicles only grow down and lose what hangs
//! or stands on their first cell to warmth (`IcicleBlock.randomTick`). Their
//! shape update is decoration's (`worldgen::speleothem`).

use super::at;
use super::updater::{ALL, Engine, UPDATE_LIMIT, World};
use crate::worldgen::blocks::{
    BlockTable, FLUID_EMPTY, FLUID_LAVA, FLUID_WATER, SOLID_RENDER, STURDY,
};

const DOWN: usize = 0;
const UP: usize = 1;
/// The chances of a random tick to grow, and to pass water or lava on.
const GROWS: f32 = 0.011_377_778;
const DRIPS_WATER: f32 = 0.175_781_25;
const DRIPS_LAVA: f32 = 0.058_593_75;
/// How far a drip's source, tip and cauldron are looked for, and the floor a
/// new stalagmite stands on.
const REACH: i32 = 11;
const FLOOR: i32 = 10;
/// Level events: a drip, a cauldron filling with lava and with water.
const DRIP: i32 = 1504;
const LAVA_FILLS: i32 = 1046;
const WATER_FILLS: i32 = 1047;
/// Mud is two sixteenths lower than clay (`Block.pushEntitiesUp`), in the
/// snow layers `Report::raised` counts: a ninth layer's worth.
const RAISED_BY_CLAY: i32 = 9;
/// The brightest block light an icicle bears.
const ICICLE_LIGHT: i32 = 4;

/// Which speleothem a block is: what it grows on, how long and which way.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Spike {
    Dripstone,
    Sulfur,
    Icicle,
}

impl Spike {
    /// `getMaxGrowthLength`.
    fn longest(self) -> i32 {
        match self {
            Spike::Dripstone => 7,
            Spike::Sulfur => 2,
            Spike::Icicle => 4,
        }
    }
}

fn points(table: &BlockTable, state: u16, tip: usize) -> bool {
    let toward = if tip == UP { "up" } else { "down" };
    table.value(state, "vertical_direction") == Some(toward)
}

fn thick(table: &BlockTable, state: u16, thickness: &str) -> bool {
    table.value(state, "thickness") == Some(thickness)
}

impl<W: World> Engine<'_, W> {
    /// `isSpeleothemWithDirection`.
    fn speleothem(&self, state: u16, tip: usize) -> bool {
        let rules = self.rules;
        rules.table.in_tag(state, &rules.speleothems) && points(&rules.table, state, tip)
    }

    /// `isUnmergedTipWithDirection` of a speleothem of `block`.
    fn free_tip(&self, state: u16, block: u16, tip: usize) -> bool {
        let table = self.rules.table.as_ref();
        table.block_of(state) == block && points(table, state, tip) && thick(table, state, "tip")
    }

    /// `isFreeHangingStalactite`.
    fn hangs_free(&self, state: u16) -> bool {
        let table = self.rules.table.as_ref();
        self.speleothem(state, DOWN)
            && thick(table, state, "tip")
            && table.value(state, "waterlogged") != Some("true")
    }

    /// `isValidSpeleothemPlacement`: a sturdy face behind, or one of its own
    /// block pointing the same way.
    fn speleothem_stands(&mut self, pos: [i32; 3], block: u16, tip: usize) -> bool {
        let behind = self.world.get(at(pos, tip ^ 1));
        let table = self.rules.table.as_ref();
        table.flag(behind, STURDY << tip)
            || (self.speleothem(behind, tip) && table.block_of(behind) == block)
    }

    /// `findBlockVertical`: the first cell `d` of `pos` that `found` accepts,
    /// every one before it passed by `through`.
    fn look(
        &mut self,
        pos: [i32; 3],
        d: usize,
        steps: i32,
        found: impl Fn(&Self, u16) -> bool,
        through: impl Fn(&Self, [i32; 3], u16) -> bool,
    ) -> Option<[i32; 3]> {
        let mut cell = pos;
        for _ in 1..steps {
            cell = at(cell, d);
            if !(-64..320).contains(&cell[1]) {
                return None;
            }
            let state = self.world.get(cell);
            if found(self, state) {
                return Some(cell);
            }
            if !through(self, cell, state) {
                return None;
            }
        }
        None
    }

    /// `findTip` of a stalactite of `block` at `pos`, a merged one or not.
    fn tip_below(&mut self, pos: [i32; 3], state: u16, steps: i32) -> Option<[i32; 3]> {
        let table = self.rules.table.clone();
        if thick(&table, state, "tip") {
            return Some(pos);
        }
        let block = table.block_of(state);
        self.look(
            pos,
            DOWN,
            steps,
            |e, s| e.rules.table.in_tag(s, &e.rules.speleothems) && thick(&table, s, "tip"),
            |_, _, s| table.block_of(s) == block && points(&table, s, DOWN),
        )
    }

    /// `canDripThrough`: a free column four sixteenths wide.
    fn drips_through(&self, pos: [i32; 3], state: u16) -> bool {
        let table = self.rules.table.as_ref();
        if table.is_air(state) {
            return true;
        }
        !table.flag(state, SOLID_RENDER)
            && table.fluid(state) == FLUID_EMPTY
            && self
                .rules
                .fluids
                .as_ref()
                .is_none_or(|f| f.open_column(state, pos))
    }

    /// `getFluidAboveStalactite`: the cell over the block the stalactite at
    /// `pos` hangs from, its state and its fluid (mud's water where water does
    /// not evaporate).
    fn drip_source(&mut self, pos: [i32; 3], state: u16) -> Option<([i32; 3], u16, u8)> {
        let table = self.rules.table.clone();
        if !self.speleothem(state, DOWN) {
            return None;
        }
        let block = table.block_of(state);
        let root = self.look(
            pos,
            UP,
            REACH,
            |_, s| table.block_of(s) != block,
            |_, _, s| points(&table, s, DOWN),
        )?;
        let source = at(root, UP);
        let above = self.world.get(source);
        let mud = table.block_of(above) == self.rules.wild.mud
            && !self.here(|a| &a.water_evaporates, source);
        let fluid = if mud { FLUID_WATER } else { table.fluid(above) };
        Some((source, above, fluid))
    }

    /// The random tick of a speleothem: dripstone passes its fluid on, an
    /// icicle may melt, then each may grow.
    pub(super) fn speleothem_random_tick(&mut self, pos: [i32; 3], state: u16, spike: Spike) {
        match spike {
            Spike::Dripstone => {
                let draw = self.world.next_float();
                if draw <= DRIPS_WATER {
                    self.drip(pos, state, draw);
                }
            }
            Spike::Icicle if self.icicle_melts(pos, state) => return,
            _ => {}
        }
        if self.world.next_float() < GROWS {
            let grown = self.decide(|e| e.growth_of(pos, state, spike)).flatten();
            for (cell, new) in grown.into_iter().flatten() {
                self.set_block(cell, new, ALL, UPDATE_LIMIT);
            }
        }
    }

    /// `IcicleBlock.randomTick` where it is too warm, but for a first cell: a
    /// stalactite falls from there, a stalagmite and a tip with something
    /// under it break. Whether it did either.
    fn icicle_melts(&mut self, pos: [i32; 3], state: u16) -> bool {
        let table = self.rules.table.clone();
        let falls = self.decide(|e| {
            let (up, down) = (e.speleothem(state, UP), e.speleothem(state, DOWN));
            let block = table.block_of(state);
            let first = up && table.block_of(e.world.get(at(pos, DOWN))) != block
                || down && table.block_of(e.world.get(at(pos, UP))) != block;
            if first || !e.melts_icicles(pos) {
                return None;
            }
            let tip = down && (thick(&table, state, "tip") || thick(&table, state, "tip_merge"));
            Some(!up && (!tip || e.empty(at(pos, DOWN))))
        });
        match falls.flatten() {
            Some(true) => self.fall_down(pos),
            Some(false) => {
                self.destroy(pos, true, UPDATE_LIMIT);
            }
            None => return false,
        }
        true
    }

    /// `IcicleBlock.wouldMelt`.
    fn melts_icicles(&mut self, pos: [i32; 3]) -> bool {
        if self.here(|a| &a.water_evaporates, pos) || self.world.block_light(pos) > ICICLE_LIGHT {
            return true;
        }
        let rules = self.rules;
        let below = at(pos, DOWN);
        [below, at(below, DOWN)].into_iter().any(|cell| {
            let there = self.world.get(cell);
            rules.table.in_tag(there, &rules.wild.melts_icicles)
        })
    }

    /// `isStalactiteStartPos`: a stalactite's topmost cell.
    fn starts(&mut self, pos: [i32; 3], state: u16) -> bool {
        let above = self.world.get(at(pos, UP));
        let table = self.rules.table.as_ref();
        self.speleothem(state, DOWN) && table.block_of(above) != table.block_of(state)
    }

    /// `maybeTransferFluid` with the draw it is decided by.
    fn drip(&mut self, pos: [i32; 3], state: u16, draw: f32) {
        let table = self.rules.table.clone();
        let plan = self.decide(|e| {
            if !e.starts(pos, state) {
                return None;
            }
            let (source, above, fluid) = e.drip_source(pos, state)?;
            let chance = match fluid {
                FLUID_WATER => DRIPS_WATER,
                FLUID_LAVA => DRIPS_LAVA,
                _ => return None,
            };
            if draw >= chance {
                return None;
            }
            let tip = e.tip_below(pos, state, REACH)?;
            if table.block_of(above) == e.rules.wild.mud && fluid == FLUID_WATER {
                return Some((tip, Err(source)));
            }
            // `canReceiveStalactiteDrip`: an empty cauldron, or water into
            // water; a full one is asked again when the drop lands.
            let cauldron = e.look(
                tip,
                DOWN,
                REACH,
                |e, s| e.rules.storm.takes_drip(&e.rules.table, s, fluid),
                |e, p, s| e.drips_through(p, s),
            )?;
            let block = table.block_of(e.world.get(cauldron));
            Some((tip, Ok((cauldron, block))))
        });
        match plan.flatten() {
            Some((tip, Err(mud))) => {
                self.set_block(mud, self.rules.wild.clay, ALL, UPDATE_LIMIT);
                self.report.raised.push((mud, RAISED_BY_CLAY));
                self.report.events.push((tip, DRIP, 0));
            }
            Some((tip, Ok((cauldron, block)))) => {
                self.report.events.push((tip, DRIP, 0));
                self.world
                    .schedule_block_tick(cauldron, block, 50 + tip[1] - cauldron[1]);
            }
            None => {}
        }
    }

    /// `growStalactiteOrStalagmiteIfPossible`: the cells it writes.
    fn growth_of(
        &mut self,
        pos: [i32; 3],
        state: u16,
        spike: Spike,
    ) -> Option<Vec<([i32; 3], u16)>> {
        let rules = self.rules;
        let table = rules.table.as_ref();
        let block = table.block_of(state);
        if !self.starts(pos, state) {
            return None;
        }
        // `canGrow`: under its own block, dripstone's with a water source on
        // it, an icicle's where it stays cold.
        let base = table.block_of(self.world.get(at(pos, UP)));
        let grows = match spike {
            Spike::Dripstone => {
                let above = self.world.get(at(at(pos, UP), UP));
                base == rules.wild.dripstone_block && table.fluid(above) == FLUID_WATER
            }
            Spike::Sulfur => base == rules.wild.sulfur,
            Spike::Icicle => base == rules.wild.packed_ice && !self.melts_icicles(pos),
        };
        if !grows {
            return None;
        }
        let tip = self.tip_below(pos, state, spike.longest())?;
        let tip_state = self.world.get(tip);
        if !self.hangs_free(tip_state) || !self.tip_grows(tip, block, DOWN) {
            return None;
        }
        // `getNaturalGrowthDirections`, an icicle's only one drawn too.
        if spike == Spike::Icicle {
            self.world.next_int(1);
            let front = self.world.get(at(tip, DOWN));
            // `shouldMergeTips`: it stays apart from a stalagmite's tip.
            return if table.is_air(front) {
                self.grown(tip, block, DOWN)
            } else {
                None
            };
        }
        if self.world.next_bool() {
            return self.grown(tip, block, DOWN);
        }
        let mut cell = tip;
        for _ in 0..FLOOR {
            cell = at(cell, DOWN);
            let there = self.world.get(cell);
            if table.fluid(there) != FLUID_EMPTY {
                return None;
            }
            if self.free_tip(there, block, UP) && self.tip_grows(cell, block, UP) {
                return self.grown(cell, block, UP);
            }
            let below = at(cell, DOWN);
            if self.speleothem_stands(cell, block, UP) {
                let floor = self.world.get(below);
                if !super::plants::is_water(table, floor) {
                    return self.grown(below, block, UP);
                }
            }
            if spike == Spike::Dripstone && !self.drips_through(cell, there) {
                return None;
            }
        }
        None
    }

    /// `canTipGrow` of the tip at `pos` pointing `tip`.
    fn tip_grows(&mut self, pos: [i32; 3], block: u16, tip: usize) -> bool {
        let front = self.world.get(at(pos, tip));
        let table = self.rules.table.as_ref();
        table.fluid(front) == FLUID_EMPTY
            && (table.is_air(front) || self.free_tip(front, block, tip ^ 1))
    }

    /// `grow` from `pos` toward `tip`: a new tip, or the two merged when one
    /// comes the other way.
    fn grown(&mut self, pos: [i32; 3], block: u16, tip: usize) -> Option<Vec<([i32; 3], u16)>> {
        let table = self.rules.table.clone();
        let target = at(pos, tip);
        let there = self.world.get(target);
        let speleothem = |e: &mut Self, cell: [i32; 3], tip: usize, thickness: &str| {
            let water = table.fluid(e.world.get(cell)) == FLUID_WATER;
            let state = table.default_state_of(block);
            table
                .with(
                    state,
                    "vertical_direction",
                    if tip == UP { "up" } else { "down" },
                )
                .and_then(|s| table.with(s, "thickness", thickness))
                .and_then(|s| table.with(s, "waterlogged", if water { "true" } else { "false" }))
                .map(|s| (cell, s))
        };
        if self.free_tip(there, block, tip ^ 1) {
            let (stalactite, stalagmite) = if tip == DOWN {
                (pos, target)
            } else {
                (target, pos)
            };
            return Some(vec![
                speleothem(self, stalactite, DOWN, "tip_merge")?,
                speleothem(self, stalagmite, UP, "tip_merge")?,
            ]);
        }
        if table.is_air(there) || table.block_of(there) == self.rules.wild.water {
            return Some(vec![speleothem(self, target, tip, "tip")?]);
        }
        None
    }

    /// A speleothem's scheduled tick: a stalagmite without its hold breaks, a
    /// stalactite falls down to its tip, which hurts.
    pub(super) fn speleothem_tick(&mut self, pos: [i32; 3], state: u16) {
        let table = self.rules.table.clone();
        let block = table.block_of(state);
        if self.speleothem(state, UP) {
            let stands = self.decide(|e| e.speleothem_stands(pos, block, UP));
            if stands == Some(false) {
                self.destroy(pos, true, UPDATE_LIMIT);
            }
            return;
        }
        self.fall_down(pos);
    }

    /// `spawnFallingStalactite`: what hangs from `pos` down to its tip falls.
    fn fall_down(&mut self, pos: [i32; 3]) {
        let table = self.rules.table.clone();
        let mut cell = pos;
        while self.world.owns(cell) {
            let there = self.world.get(cell);
            if !self.speleothem(there, DOWN) {
                break;
            }
            let tip = thick(&table, there, "tip") || thick(&table, there, "tip_merge");
            let damage = if tip {
                (1 + pos[1] - cell[1]).max(6)
            } else {
                0
            };
            self.fall(cell, there, damage);
            if tip {
                break;
            }
            cell = at(cell, DOWN);
        }
    }

    /// `AbstractCauldronBlock.tick`: a drop that fell from a stalactite above
    /// lands in it.
    pub(super) fn cauldron_tick(&mut self, pos: [i32; 3], state: u16) {
        let fluid = self.decide(|e| {
            let tip = e.look(
                pos,
                UP,
                REACH,
                |e, s| e.hangs_free(s),
                |e, p, s| e.drips_through(p, s),
            )?;
            let state = e.world.get(tip);
            e.drip_source(tip, state).map(|(_, _, fluid)| fluid)
        });
        let Some(Some(fluid)) = fluid else {
            return;
        };
        let rules = self.rules;
        if !rules.storm.takes_drip(&rules.table, state, fluid) {
            return;
        }
        if let Some(filled) = rules.storm.dripped(&rules.table, state, fluid) {
            self.set_block(pos, filled, ALL, UPDATE_LIMIT);
            let event = if fluid == FLUID_LAVA {
                LAVA_FILLS
            } else {
                WATER_FILLS
            };
            self.report.events.push((pos, event, 0));
        }
    }
}
