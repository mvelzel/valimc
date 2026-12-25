//! Frosted ice (VMC-037q, `FrostedIceBlock`): the ice Frost Walker leaves
//! on water. Placed, it schedules its first tick in 60 to 120 ticks
//! (`onPlace`). Each tick, one time in three or with fewer than four frosted
//! neighbours, it ages where the light is above `11 - age - dampening` (and
//! melts at age 3), each frosted neighbour aging with it; otherwise it ticks
//! again in 20 to 40. A frosted neighbour that changed melts it when fewer
//! than two frosted neighbours are left (`neighborChanged`). Melting is
//! `IceBlock.melt`: water, or nothing where water evaporates.
//!
//! The light is `getMaxLocalRawBrightness`: the sky's less `skyDarken`, or
//! the block light where higher. In the End, which has no sky light, that is
//! the block light, as vanilla's End branch reads it. Cells outside the
//! owner read as not frosted.

use super::at;
use super::components::EntityKind;
use super::growth::{int, with_int};
use super::updater::{Engine, World, ALL, CLIENTS, UPDATE_LIMIT};
use crate::worldgen::blocks::BlockTable;

/// The frosted ice facts the rules need.
#[derive(Debug, Clone, Copy)]
pub struct FrostedIce {
    pub block: u16,
    /// `Blocks.WATER.defaultBlockState()` (`IceBlock.meltsInto`).
    pub water: u16,
    /// `getLightDampening` of frosted ice (every age alike), from the block
    /// facts' light column (`frosted_ice_dampening` in the rules' facts).
    pub dampening: i32,
}

impl FrostedIce {
    pub fn new(table: &BlockTable) -> Result<FrostedIce, String> {
        Ok(FrostedIce {
            block: table.block("frosted_ice")?,
            water: table.default_state("water")?,
            dampening: 1,
        })
    }
}

/// `Mth.nextInt(random, min, max)`.
fn between(world: &mut impl World, min: i32, max: i32) -> i32 {
    world.next_int(max - min + 1) + min
}

impl<W: World> Engine<'_, W> {
    fn is_frosted(&self, state: u16) -> bool {
        self.rules.table.block_of(state) == self.rules.ice.block
    }

    /// `FrostedIceBlock.onPlace`: its first tick. Whether `state` is frosted
    /// ice.
    pub(super) fn frosted_placed(&mut self, pos: [i32; 3], state: u16) -> bool {
        if !self.is_frosted(state) {
            return false;
        }
        let delay = between(&mut self.world, 60, 120);
        self.world
            .schedule_block_tick(pos, self.rules.ice.block, delay);
        true
    }

    /// `FrostedIceBlock.tick`. Whether `state` is frosted ice.
    pub(super) fn frosted_tick(&mut self, pos: [i32; 3], state: u16) -> bool {
        if !self.is_frosted(state) {
            return false;
        }
        let ice = self.rules.ice;
        if self.world.next_int(3) == 0 || self.fewer_frosted(pos, 4) {
            let age = int(&self.rules.table, state, "age");
            let brightness = self.raw_brightness(pos, self.level.attributes.sky_darken);
            if brightness > 11 - age - ice.dampening && self.slightly_melt(pos, state) {
                for d in 0..6 {
                    let beside = at(pos, d);
                    if !self.world.owns(beside) {
                        continue;
                    }
                    let neighbour = self.world.get(beside);
                    if self.is_frosted(neighbour) && !self.slightly_melt(beside, neighbour) {
                        let delay = between(&mut self.world, 20, 40);
                        self.world.schedule_block_tick(beside, ice.block, delay);
                    }
                }
                return true;
            }
        }
        let delay = between(&mut self.world, 20, 40);
        self.world.schedule_block_tick(pos, ice.block, delay);
        true
    }

    /// `FrostedIceBlock.neighborChanged`: a frosted neighbour (`block`) that
    /// changed melts it with fewer than two frosted neighbours left. Whether
    /// `state` is frosted ice.
    pub(super) fn frosted_neighbor_changed(
        &mut self,
        pos: [i32; 3],
        state: u16,
        block: u16,
    ) -> bool {
        if !self.is_frosted(state) {
            return false;
        }
        if block == self.rules.ice.block && self.fewer_frosted(pos, 2) {
            self.melt_ice(pos);
        }
        true
    }

    /// Whether a living body's box enters the cell at `pos`: `isUnobstructed`
    /// for a full block (an edit's `unobstructed` flag, Frost Walker's
    /// predicate). Players and mobs are the bodies ValiMC has that block
    /// building.
    pub fn obstructed(&self, pos: [i32; 3]) -> bool {
        let (lo, hi) = (pos.map(f64::from), pos.map(|v| f64::from(v) + 1.0));
        self.redstone.entities.iter().any(|e| {
            e.kind == EntityKind::Living && (0..3).all(|i| e.min[i] < hi[i] && e.max[i] > lo[i])
        })
    }

    /// `fewerNeigboursThan`.
    fn fewer_frosted(&mut self, pos: [i32; 3], limit: i32) -> bool {
        let mut count = 0;
        for d in 0..6 {
            let beside = at(pos, d);
            if self.world.owns(beside) && {
                let state = self.world.get(beside);
                self.is_frosted(state)
            } {
                count += 1;
                if count >= limit {
                    return false;
                }
            }
        }
        true
    }

    /// `slightlyMelt`: one age older (`setBlock(.., 2)`), or melted at the
    /// last; whether it melted.
    fn slightly_melt(&mut self, pos: [i32; 3], state: u16) -> bool {
        let age = int(&self.rules.table, state, "age");
        if age < 3 {
            let older = with_int(&self.rules.table, state, "age", age + 1);
            self.set_block(pos, older, CLIENTS, UPDATE_LIMIT);
            false
        } else {
            self.melt_ice(pos);
            true
        }
    }

    /// `IceBlock.melt`: nothing where water evaporates (`removeBlock`), else
    /// water (`setBlockAndUpdate`), which then hears of itself
    /// (`neighborChanged(pos, water)`).
    pub(super) fn melt_ice(&mut self, pos: [i32; 3]) {
        if self.here(|a| &a.water_evaporates, pos) {
            let air = self.rules.table.remains[self.world.get(pos) as usize];
            self.set_block(pos, air, ALL, UPDATE_LIMIT);
        } else {
            let water = self.rules.ice.water;
            self.set_block(pos, water, ALL, UPDATE_LIMIT);
            self.neighbor_changed_at(pos, self.rules.table.block_of(water));
        }
    }
}
