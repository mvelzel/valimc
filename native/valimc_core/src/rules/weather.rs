//! What the block rules read of the level around a run: the weather and the
//! climate it falls on (`Level.precipitationAt`), the difficulty, the players
//! fire may spread near and the dimension's fire facts (VMC-031c).
//!
//! Rain at a cell needs sky light 15 there (the committed light: vanilla's
//! light engine runs after the tick too), nothing that blocks motion above it
//! (the MOTION_BLOCKING height, the run's writes included) and a biome where
//! it rains at that height. Biomes come through vanilla's fuzzed zoom.

use super::updater::{Engine, World};
use crate::mobs::facts::registry::Climate;
use crate::mobs::level::{precipitation, temperature, Precipitation};
use crate::worldgen::json::Json;
use crate::worldgen::surface::zoom;

/// A run's level, given by its owner.
#[derive(Clone, Debug, Default)]
pub struct Level {
    /// `Level.isRaining`.
    pub raining: bool,
    /// `Level.isThundering` (VMC-039d).
    pub thundering: bool,
    /// The `max_snow_accumulation_height` game rule.
    pub snow_height: i32,
    /// `BaseFireBlock.inPortalDimension`.
    pub portals: bool,
    /// `Difficulty.getId`.
    pub difficulty: i32,
    /// The dimension type's index in the fire facts' `infiniburn`.
    pub dimension: usize,
    pub sea_level: i32,
    /// `BiomeManager`'s zoom seed, and the biome of a column that holds none.
    pub zoom_seed: i64,
    pub default_biome: u16,
    /// The `spread_vines` game rule.
    pub spreads_vines: bool,
    /// Where fire may spread (`ServerLevel.canSpreadFireAround`): within
    /// `fire_radius` of a player's position, anywhere at -1.
    pub fire_radius: i32,
    /// `max-chained-neighbor-updates`; without it there is no end to them.
    pub max_chained: Option<u64>,
    pub players: Vec<[f64; 3]>,
}

impl Level {
    /// `ServerLevel.canSpreadFireAround`.
    pub fn spreads_fire(&self, pos: [i32; 3]) -> bool {
        self.fire_radius == -1
            || self.players.iter().any(|p| {
                let d = [0, 1, 2].map(|i| p[i] - pos[i] as f64);
                (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).sqrt() < self.fire_radius as f64
            })
    }
}

/// The biomes' climates and `increased_fire_burnout` by registry id, from
/// `[temperature, frozen, precipitation, increased burnout]` rows.
#[derive(Clone, Debug, Default)]
pub struct Climates {
    climates: Vec<Climate>,
    burnout: Vec<bool>,
}

impl Climates {
    pub fn parse(json: &Json) -> Result<Climates, String> {
        let mut out = Climates::default();
        for row in json.as_array()? {
            let [temperature, frozen, precipitation, burnout] = row.as_array()? else {
                return Err("bad biome row".into());
            };
            out.climates.push(Climate {
                temperature: temperature.as_f64()?,
                frozen: frozen.as_bool()?,
                precipitation: precipitation.as_bool()?,
            });
            out.burnout.push(burnout.as_bool()?);
        }
        Ok(out)
    }
}

impl<W: World> Engine<'_, W> {
    /// `Level.getBiome`.
    pub(super) fn biome(&self, pos: [i32; 3]) -> u16 {
        let quart = zoom(self.level.zoom_seed, pos[0], pos[1], pos[2]);
        self.world
            .noise_biome(quart, self.level.default_biome)
            .unwrap_or(self.level.default_biome)
    }

    /// `Level.precipitationAt`.
    pub(super) fn precipitation_at(&mut self, pos: [i32; 3]) -> Precipitation {
        if !self.level.raining
            || self.world.sky_light(pos) < 15
            || self
                .world
                .motion_blocking(pos[0], pos[2], &self.rules.table)
                > pos[1]
        {
            return Precipitation::None;
        }
        let biome = self.biome(pos);
        self.falls(biome, pos)
    }

    /// `Biome.getPrecipitationAt`.
    pub(super) fn falls(&self, biome: u16, pos: [i32; 3]) -> Precipitation {
        match self.rules.climates.climates.get(biome as usize) {
            Some(climate) => precipitation(climate, pos, self.level.sea_level),
            None => Precipitation::None,
        }
    }

    /// `Biome.coldEnoughToSnow`, whether or not anything falls there.
    pub(super) fn cold(&self, biome: u16, pos: [i32; 3]) -> bool {
        self.rules
            .climates
            .climates
            .get(biome as usize)
            .is_some_and(|climate| temperature(climate, pos, self.level.sea_level) < 0.15)
    }

    /// `Level.isRainingAt`.
    pub(super) fn raining_at(&mut self, pos: [i32; 3]) -> bool {
        self.precipitation_at(pos) == Precipitation::Rain
    }

    /// `EnvironmentAttributes.INCREASED_FIRE_BURNOUT` at `pos`: its quart's
    /// biome's, unzoomed (the attribute is not a full-resolution one).
    pub(super) fn increased_burnout(&self, pos: [i32; 3]) -> bool {
        let quart = (pos[0] >> 2, pos[1] >> 2, pos[2] >> 2);
        let biome = self.world.noise_biome(quart, self.level.default_biome);
        biome.is_some_and(|b| self.rules.climates.burnout.get(b as usize) == Some(&true))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fire_spreads_strictly_within_the_radius_or_anywhere() {
        let near = |radius| Level {
            fire_radius: radius,
            players: vec![[0.0, 64.0, 0.0]],
            ..Level::default()
        };
        assert!(near(8).spreads_fire([7, 64, 0]));
        assert!(!near(8).spreads_fire([8, 64, 0]));
        assert!(near(-1).spreads_fire([4000, 64, 0]));
        assert!(!near(0).spreads_fire([0, 64, 0]));
    }
}
