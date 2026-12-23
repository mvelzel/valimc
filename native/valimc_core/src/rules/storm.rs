//! What the weather and lightning do to blocks (VMC-039d): snow piling up,
//! water freezing and cauldrons filling (`ServerLevel.tickPrecipitation`),
//! snow and ice melting beside light (their random ticks), and what a
//! lightning bolt does where it strikes (`LightningBolt.spawnFire`,
//! `powerLightningRod`, `clearCopperOnLightningStrike`) with the lightning
//! rod's own redstone (`LightningRodBlock`). The draws are the level random's,
//! in vanilla's order.

use super::at;
use super::components::facing;
use super::plants::is_water;
use super::power::Kind;
use super::updater::{Engine, World, ALL, UPDATE_LIMIT};
use crate::mobs::level::Precipitation;
use crate::worldgen::blocks::{BlockTable, FLUID_LAVA, FLUID_WATER, LIQUID_BLOCK};
use crate::worldgen::json::Json;
use std::collections::HashMap;

/// `LightningRodBlock.ACTIVATION_TICKS`.
const ROD_TICKS: i32 = 8;
/// `LevelEvent.PARTICLES_ELECTRIC_SPARK`.
const SPARKS: i32 = 3002;
/// Block light from which nothing freezes and no snow lies, and over which
/// both melt (less the block's own dampening).
const WARM: i32 = 10;
const MELTS: i32 = 11;
/// A strike's reach in updates' worth of a run's budget.
const WORK: u64 = 64;

/// The blocks the weather changes, and copper's ages.
#[derive(Debug)]
pub struct Storm {
    ice: u16,
    ice_block: u16,
    snow: u16,
    cauldron: u16,
    water_cauldron: u16,
    snow_cauldron: u16,
    lava_cauldron: u16,
    powder_snow: u16,
    /// `getLightDampening` of ice, from the block facts' light column.
    pub ice_dampening: i32,
    /// Weathering copper: the block an age younger, if any
    /// (`WeatheringCopper.getPrevious`), from `priv/physics/copper.json`.
    weathering: HashMap<u16, Option<u16>>,
    /// Its age (0 unaffected to 3 oxidized), and the block an age older
    /// (`WeatheringCopper.getNext`).
    ages: HashMap<u16, u8>,
    older: HashMap<u16, u16>,
    /// `HoneycombItem.WAX_OFF_BY_BLOCK`'s waxed blocks.
    waxed: Vec<u16>,
}

impl Storm {
    pub fn new(table: &BlockTable) -> Result<Storm, String> {
        Ok(Storm {
            ice: table.default_state("ice")?,
            ice_block: table.block("ice")?,
            snow: table.block("snow")?,
            cauldron: table.block("cauldron")?,
            water_cauldron: table.block("water_cauldron")?,
            snow_cauldron: table.block("powder_snow_cauldron")?,
            lava_cauldron: table.block("lava_cauldron")?,
            powder_snow: table.block("powder_snow")?,
            ice_dampening: 1,
            weathering: HashMap::new(),
            ages: HashMap::new(),
            older: HashMap::new(),
            waxed: Vec::new(),
        })
    }

    /// Copper's ages from `[block, age]`, `[from, to]` weathering and
    /// `[block, waxed]` rows.
    pub fn copper(&mut self, json: &Json, table: &BlockTable) -> Result<(), String> {
        for row in json.field("ages")?.as_array()? {
            let [name, age] = row.as_array()? else {
                return Err("copper age".into());
            };
            let block = table.block(name.as_str()?)?;
            self.weathering.insert(block, None);
            self.ages.insert(block, age.as_i32()? as u8);
        }
        let pairs = |key: &str| -> Result<Vec<(u16, u16)>, String> {
            json.field(key)?
                .as_array()?
                .iter()
                .map(|row| match row.as_array()? {
                    [from, to] => Ok((table.block(from.as_str()?)?, table.block(to.as_str()?)?)),
                    _ => Err(format!("copper {key}")),
                })
                .collect()
        };
        for (from, to) in pairs("next")? {
            self.weathering.insert(to, Some(from));
            self.older.insert(from, to);
        }
        self.waxed = pairs("waxed")?
            .into_iter()
            .map(|(_, waxed)| waxed)
            .collect();
        Ok(())
    }

    /// Weathering copper's age by block, `None` for other blocks.
    pub(super) fn age(&self, block: u16) -> Option<u8> {
        self.ages.get(&block).copied()
    }

    /// The blocks that still weather.
    pub(super) fn weathers(&self) -> impl Iterator<Item = u16> + '_ {
        self.older.keys().copied()
    }

    /// `WeatheringCopper.getNext`: the state an age older.
    pub(super) fn next_age(&self, table: &BlockTable, state: u16) -> Option<u16> {
        let block = table.block_of(state);
        let index = state - table.states_of(block).start;
        Some(table.states_of(*self.older.get(&block)?).start + index)
    }

    /// Whether a stalactite's drop of `fluid` may land in `state`
    /// (`canReceiveStalactiteDrip`; a full cauldron still takes it).
    pub(super) fn takes_drip(&self, table: &BlockTable, state: u16, fluid: u8) -> bool {
        let block = table.block_of(state);
        fluid == FLUID_WATER && block == self.water_cauldron
            || block == self.cauldron && matches!(fluid, FLUID_WATER | FLUID_LAVA)
    }

    /// `receiveStalactiteDrip`: the cauldron with the drop in it, none when it
    /// was full.
    pub(super) fn dripped(&self, table: &BlockTable, state: u16, fluid: u8) -> Option<u16> {
        if table.block_of(state) == self.water_cauldron {
            let level = super::growth::int(table, state, "level");
            return (level < 3).then(|| super::growth::with_int(table, state, "level", level + 1));
        }
        Some(table.default_state_of(if fluid == FLUID_LAVA {
            self.lava_cauldron
        } else {
            self.water_cauldron
        }))
    }

    /// `WeatheringCopper.getPrevious`: the state an age younger, its
    /// properties kept (every age has the same ones).
    fn younger(&self, table: &BlockTable, state: u16) -> Option<u16> {
        let block = table.block_of(state);
        let younger = (*self.weathering.get(&block)?)?;
        let index = state - table.states_of(block).start;
        Some(table.states_of(younger).start + index)
    }
}

impl<W: World> Engine<'_, W> {
    /// `ServerLevel.tickPrecipitation` in a column.
    pub(super) fn precipitate(&mut self, x: i32, z: i32) {
        let rules = self.rules;
        let table = rules.table.as_ref();
        let top = [x, self.world.motion_blocking(x, z, table), z];
        let below = at(top, 0);
        let biome = self.biome(top);
        if self.freezes(biome, below) {
            self.set_block(below, rules.storm.ice, ALL, UPDATE_LIMIT);
        }
        if !self.level.raining {
            return;
        }
        if self.level.snow_height > 0 && self.snows(biome, top) {
            let state = self.world.get(top);
            if table.block_of(state) == rules.storm.snow {
                let layers = table
                    .value(state, "layers")
                    .and_then(|l| l.parse::<i32>().ok())
                    .unwrap_or(1);
                if layers < self.level.snow_height.min(8) {
                    let deeper = table
                        .with(state, "layers", &(layers + 1).to_string())
                        .unwrap_or(state);
                    self.report.raised.push((top, layers + 1));
                    self.set_block(top, deeper, ALL, UPDATE_LIMIT);
                }
            } else {
                let snow = table.default_state_of(rules.storm.snow);
                self.set_block(top, snow, ALL, UPDATE_LIMIT);
            }
        }
        match self.falls(biome, below) {
            Precipitation::None => {}
            falls => self.fill_cauldron(below, falls),
        }
    }

    /// `Biome.shouldFreeze`: still open water that is not surrounded by
    /// water. Water the owner does not hold counts as water.
    fn freezes(&mut self, biome: u16, pos: [i32; 3]) -> bool {
        if !self.cold(biome, pos) || !self.world.owns(pos) || self.world.block_light(pos) >= WARM {
            return false;
        }
        let table = self.rules.table.clone();
        let state = self.world.get(pos);
        if table.fluid(state) != FLUID_WATER || !table.flag(state, LIQUID_BLOCK) {
            return false;
        }
        [4, 5, 2, 3].iter().any(|&d| {
            let beside = at(pos, d);
            if !self.world.owns(beside) {
                self.report.stopped += 1;
                return false;
            }
            !is_water(&table, self.world.get(beside))
        })
    }

    /// `Biome.shouldSnow`, but for the weather.
    fn snows(&mut self, biome: u16, pos: [i32; 3]) -> bool {
        if self.falls(biome, pos) != Precipitation::Snow
            || !self.world.owns(pos)
            || self.world.block_light(pos) >= WARM
        {
            return false;
        }
        let rules = self.rules;
        let table = rules.table.as_ref();
        let state = self.world.get(pos);
        (table.is_air(state) || table.block_of(state) == rules.storm.snow)
            && rules.survives(
                &mut self.world,
                table.default_state_of(rules.storm.snow),
                pos,
            )
    }

    /// `handlePrecipitation`: an empty cauldron begins to fill, a filled one
    /// takes a level more of the same.
    fn fill_cauldron(&mut self, pos: [i32; 3], falls: Precipitation) {
        if !self.world.owns(pos) {
            return;
        }
        let rules = self.rules;
        let (table, storm) = (rules.table.as_ref(), &rules.storm);
        let state = self.world.get(pos);
        let block = table.block_of(state);
        if ![storm.cauldron, storm.water_cauldron, storm.snow_cauldron].contains(&block) {
            return;
        }
        let (chance, filled) = match falls {
            Precipitation::Rain => (0.05, storm.water_cauldron),
            _ => (0.1, storm.snow_cauldron),
        };
        if self.world.next_float() >= chance {
            return;
        }
        let new = if block == storm.cauldron {
            table.default_state_of(filled)
        } else {
            let level = table
                .value(state, "level")
                .and_then(|l| l.parse::<i32>().ok())
                .unwrap_or(3);
            if level == 3 || block != filled {
                return;
            }
            table
                .with(state, "level", &(level + 1).to_string())
                .unwrap_or(state)
        };
        self.set_block(pos, new, ALL, UPDATE_LIMIT);
    }

    /// A burning body in the powder snow or cauldron at `pos` as it goes out:
    /// powder snow breaks where `melts` (`PowderSnowBlock.entityInside`), a
    /// cauldron loses a level, one of powder snow becoming water
    /// (`LayeredCauldronBlock.lowerFillLevel`). 1 when it changed.
    pub fn douse(&mut self, pos: [i32; 3], melts: bool) -> i32 {
        if !self.world.owns(pos) {
            return 0;
        }
        let rules = self.rules;
        let (table, storm) = (rules.table.as_ref(), &rules.storm);
        let state = self.world.get(pos);
        let block = table.block_of(state);
        if block == storm.powder_snow {
            return i32::from(melts && self.destroy(pos, false, UPDATE_LIMIT));
        }
        if block != storm.water_cauldron && block != storm.snow_cauldron {
            return 0;
        }
        let new = match super::growth::int(table, state, "level") - 1 {
            0 => table.default_state_of(storm.cauldron),
            level => {
                let water = table.default_state_of(storm.water_cauldron);
                super::growth::with_int(table, water, "level", level)
            }
        };
        i32::from(self.set_block(pos, new, ALL, UPDATE_LIMIT))
    }

    /// A drawn cell's random tick when it is snow or ice: it melts beside
    /// enough block light (`SnowLayerBlock`, `IceBlock.randomTick`; snow
    /// drops nothing, no tool breaking it). Whether it is one.
    pub(super) fn melt_random_tick(&mut self, pos: [i32; 3]) -> bool {
        if !self.world.owns(pos) {
            return false;
        }
        let storm = &self.rules.storm;
        let block = self.rules.table.block_of(self.world.get(pos));
        if block == storm.snow {
            if self.world.block_light(pos) > MELTS {
                self.remove_block(pos);
            }
        } else if block == storm.ice_block {
            if self.world.block_light(pos) > MELTS - storm.ice_dampening {
                self.melt_ice(pos);
            }
        } else {
            return false;
        }
        true
    }

    /// `LightningBolt.spawnFire` at one cell: fire, where it is empty and
    /// fire stands. 1 when it lit.
    pub fn spark(&mut self, pos: [i32; 3]) -> i32 {
        if !self.world.owns(pos) {
            self.report.stopped += 1;
            return 0;
        }
        if !self.rules.table.is_air(self.world.get(pos)) {
            return 0;
        }
        let Some(fire) = self.decide(|e| {
            let fire = e.fire_state(pos);
            let soul = e.rules.table.block_of(fire) != e.rules.fire.fire_block();
            (soul || e.fire_stands(pos)).then_some(fire)
        }) else {
            return 0;
        };
        fire.map_or(0, |fire| {
            i32::from(self.set_block(pos, fire, ALL, UPDATE_LIMIT))
        })
    }

    /// What a bolt does to the block it strikes: it powers a lightning rod
    /// (`onLightningStrike`), and cleans the copper struck and some around it
    /// (`clearCopperOnLightningStrike`). 1 when it struck either.
    pub fn conduct(&mut self, pos: [i32; 3]) -> i32 {
        if !self.world.owns(pos) {
            self.report.stopped += 1;
            return 0;
        }
        self.charge(WORK);
        let rules = self.rules;
        let table = rules.table.as_ref();
        let struck = self.world.get(pos);
        let rod = self.is_rod(struck);
        if rod {
            let block = table.block_of(struck);
            let powered = table.with(struck, "powered", "true").unwrap_or(struck);
            self.set_block(pos, powered, ALL, UPDATE_LIMIT);
            self.rod_neighbours(pos, struck);
            self.world.schedule_block_tick(pos, block, ROD_TICKS);
            // `Direction.Axis` ordinals: x, y, z.
            let axis = match facing(table, struck) {
                0 | 1 => 1,
                2 | 3 => 2,
                _ => 0,
            };
            self.report.events.push((pos, SPARKS, axis));
        }
        let mut state = self.world.get(pos);
        let block = table.block_of(state);
        let weathering = rules.storm.weathering.contains_key(&block);
        if !weathering && !rules.storm.waxed.contains(&block) {
            return i32::from(rod);
        }
        if weathering {
            while let Some(younger) = rules.storm.younger(table, state) {
                state = younger;
            }
            self.set_block(pos, state, ALL, UPDATE_LIMIT);
        }
        for _ in 0..self.world.next_int(3) + 3 {
            let mut walker = pos;
            for _ in 0..self.world.next_int(8) + 1 {
                match self.clean_beside(walker) {
                    Some(cleaned) => walker = cleaned,
                    None => break,
                }
            }
        }
        1
    }

    /// `randomStepCleaningCopper`: the first weathering copper of ten random
    /// cells around `pos` turns an age younger.
    fn clean_beside(&mut self, pos: [i32; 3]) -> Option<[i32; 3]> {
        let rules = self.rules;
        for _ in 0..10 {
            let cell = [0, 1, 2].map(|i| pos[i] - 1 + self.world.next_int(3));
            if !self.world.owns(cell) {
                self.report.stopped += 1;
                continue;
            }
            let state = self.world.get(cell);
            let block = rules.table.block_of(state);
            if rules.storm.weathering.contains_key(&block) {
                if let Some(younger) = rules.storm.younger(&rules.table, state) {
                    self.set_block(cell, younger, ALL, UPDATE_LIMIT);
                }
                self.report.events.push((cell, SPARKS, -1));
                return Some(cell);
            }
        }
        None
    }

    fn is_rod(&self, state: u16) -> bool {
        self.rules
            .power
            .as_ref()
            .and_then(|p| p.component(&self.rules.table, state))
            .is_some_and(|c| c.kind == Kind::Rod)
    }

    /// `LightningRodBlock.updateNeighbours`: the block behind the rod tells
    /// its neighbours.
    pub(super) fn rod_neighbours(&mut self, pos: [i32; 3], state: u16) {
        let table = self.rules.table.as_ref();
        let behind = at(pos, facing(table, state) ^ 1);
        self.update_neighbors_at(behind, table.block_of(state), None);
    }

    /// `LightningRodBlock.onPlace` of a powered rod that was not one before.
    pub(super) fn rod_placed(&mut self, pos: [i32; 3], state: u16) {
        let block = self.rules.table.block_of(state);
        if !self.world.has_block_tick(pos, block) {
            self.world.schedule_block_tick(pos, block, ROD_TICKS);
        }
    }
}
