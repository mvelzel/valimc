//! The ice that cracks as it ages (`CrackingIceBlock`): frosted and brittle ice.
//!
//! Frosted ice (VMC-037q, `FrostedIceBlock`) is what Frost Walker leaves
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
//!
//! Brittle ice (`BrittleIceBlock`) ages under who steps on it, at most once in
//! 24 ticks: its scheduled tick, which does nothing, says that it did. Past
//! its last age it breaks, and the brittle ice beside it ages.

use super::at;
use super::components::EntityKind;
use super::growth::{int, with_int};
use super::updater::{ALL, CLIENTS, Engine, UPDATE_LIMIT, World};
use crate::worldgen::blocks::BlockTable;

/// How long brittle ice bears steps after one aged it.
const BRITTLE_REST: i32 = 24;
/// `PARTICLES_DESTROY_BLOCK`: the particles of a break without its sound.
const BREAK_SILENTLY: i32 = 2014;

/// The frosted ice facts the rules need.
#[derive(Debug, Clone, Copy)]
pub struct FrostedIce {
    pub block: u16,
    pub brittle: u16,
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
            brittle: table.block("brittle_ice")?,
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
                self.propagate_melting(pos, ice.block);
                return true;
            }
        }
        let delay = between(&mut self.world, 20, 40);
        self.world.schedule_block_tick(pos, ice.block, delay);
        true
    }

    /// `CrackingIceBlock.propagateMelting`: the ice of `block` beside `pos`
    /// ages too, and what is left of it ticks later.
    fn propagate_melting(&mut self, pos: [i32; 3], block: u16) {
        for d in 0..6 {
            let beside = at(pos, d);
            if !self.world.owns(beside) {
                continue;
            }
            let neighbour = self.world.get(beside);
            if self.rules.table.block_of(neighbour) == block
                && !self.slightly_melt(beside, neighbour)
            {
                let delay = if block == self.rules.ice.brittle {
                    BRITTLE_REST
                } else {
                    between(&mut self.world, 20, 40)
                };
                self.world.schedule_block_tick(beside, block, delay);
            }
        }
    }

    /// `BrittleIceBlock.stepOn` of someone who may crack it; whether it did.
    pub fn crack_ice(&mut self, pos: [i32; 3]) -> bool {
        let block = self.rules.ice.brittle;
        if !self.world.owns(pos) {
            return false;
        }
        let state = self.world.get(pos);
        if self.rules.table.block_of(state) != block || self.world.has_block_tick(pos, block) {
            return false;
        }
        if self.slightly_melt(pos, state) {
            self.propagate_melting(pos, block);
        }
        self.world.schedule_block_tick(pos, block, BRITTLE_REST);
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
    /// for a full block (Frost Walker's predicate). Players and mobs are the bodies ValiMC has that block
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

    /// `slightlyMelt`: one age older (`setBlock(.., 2)`), which brittle ice
    /// does with a sound, or melted at the last; whether it melted.
    fn slightly_melt(&mut self, pos: [i32; 3], state: u16) -> bool {
        let age = int(&self.rules.table, state, "age");
        if age < 3 {
            let older = with_int(&self.rules.table, state, "age", age + 1);
            self.set_block(pos, older, CLIENTS, UPDATE_LIMIT);
            if self.rules.table.block_of(state) == self.rules.ice.brittle {
                self.play(pos, "minecraft:block.brittle_ice.crack", 1.0);
                if age == 0 {
                    self.report
                        .events
                        .push((pos, BREAK_SILENTLY, i32::from(state)));
                }
            }
            false
        } else if self.rules.table.block_of(state) == self.rules.ice.brittle {
            self.destroy(pos, false, UPDATE_LIMIT);
            true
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
