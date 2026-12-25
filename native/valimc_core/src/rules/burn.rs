//! Fire's own tick (VMC-031c, `FireBlock.tick`): it ages, goes out without
//! fuel, in rain and of old age, burns its six neighbours away and sets fire
//! to empty cells beside what burns, up to one cell aside and four above. The
//! draws are the level random's, in vanilla's order.
//!
//! What burns and how easily (`setFlammable`), the infiniburn tag of each
//! dimension type and the biomes fire dies sooner in come from
//! `priv/physics/fire.json` (`FireOracle facts`).

use super::at;
use super::updater::{Engine, World, ALL, UPDATE_LIMIT};
use crate::worldgen::blocks::{BlockSet, BlockTable, STURDY};
use crate::worldgen::json::Json;
use std::collections::HashMap;

const DOWN: usize = 0;
const UP: usize = 1;
/// `FireBlock.tick`'s `checkBurnOut` calls: `STEP` index and chance.
const BURNS: [(usize, i32); 6] = [(5, 300), (4, 300), (0, 250), (1, 250), (2, 300), (3, 300)];
/// The flags of a fire's age change (`UPDATE_INVISIBLE` and
/// `UPDATE_SKIP_BLOCK_ENTITY_SIDEEFFECTS`): shapes update, clients hear
/// nothing.
const AGE_FLAGS: i32 = 260;
/// The farthest cell beside a fire its tick reads: rain beside a cell it
/// spreads to.
const REACH: i32 = 2;
/// A fire tick's reads in updates' worth of a run's budget.
const WORK: u64 = 64;

/// What burns, by state.
#[derive(Debug)]
pub struct Flames {
    /// `getIgniteOdds` and `getBurnOdds` (0 where waterlogged).
    ignite: Vec<u8>,
    burn: Vec<u8>,
    /// `DimensionType.infiniburn`, by the facts' dimension index.
    infiniburn: Vec<BlockSet>,
    /// Unlit campfires, candles and candle cakes out of water, and each lit
    /// (`CampfireBlock`, `CandleBlock` and `CandleCakeBlock.canLight`).
    lights: HashMap<u16, u16>,
    /// Each age's value (`age`, 0..15).
    ages: Vec<String>,
}

impl Flames {
    pub fn parse(json: &Json, table: &BlockTable) -> Result<Flames, String> {
        let count = table.block_of.len();
        let (mut ignite, mut burn) = (vec![0; count], vec![0; count]);
        for (name, odds) in json.field("odds")?.entries()? {
            let [ignites, burns] = odds.as_array()? else {
                return Err(format!("fire odds of {name}"));
            };
            let (ignites, burns) = (ignites.as_i32()? as u8, burns.as_i32()? as u8);
            for state in table.states_of(table.block(name)?) {
                if table.value(state, "waterlogged") != Some("true") {
                    ignite[state as usize] = ignites;
                    burn[state as usize] = burns;
                }
            }
        }
        let infiniburn = json
            .field("infiniburn")?
            .as_array()?
            .iter()
            .map(|row| {
                let blocks = row.as_array()?.iter().map(|b| Ok(b.as_i32()? as u16));
                Ok(BlockSet::from_blocks(
                    blocks.collect::<Result<Vec<_>, String>>()?,
                ))
            })
            .collect::<Result<_, String>>()?;
        let mut lights = HashMap::new();
        for tag in ["campfires", "candles", "candle_cakes"] {
            let blocks = table.tag_blocks(&format!("minecraft:{tag}"))?;
            for state in blocks.iter().flat_map(|&b| table.states_of(b)) {
                let dry = table.value(state, "waterlogged") != Some("true");
                if dry && table.value(state, "lit") == Some("false") {
                    let lit = table.with(state, "lit", "true").ok_or("lit state")?;
                    lights.insert(state, lit);
                }
            }
        }
        Ok(Flames {
            ignite,
            burn,
            infiniburn,
            lights,
            ages: (0..16).map(|age: i32| age.to_string()).collect(),
        })
    }
}

impl<W: World> Engine<'_, W> {
    /// What sets fire at `pos` does (a dispenser's flint and steel, a burning
    /// projectile): an empty cell burns where fire can be placed
    /// (`BaseFireBlock.canBePlacedAt`), a campfire, candle or candle cake is
    /// lit and TNT primes. 1 when it lit something, -1 for TNT that may not
    /// explode, else 0.
    pub fn ignite(&mut self, pos: [i32; 3]) -> i32 {
        let rules = self.rules;
        let Some(flames) = &rules.flames else {
            return 0;
        };
        if !self.world.owns(pos) {
            self.report.stopped += 1;
            return 0;
        }
        let state = self.world.get(pos);
        if rules.table.is_air(state) {
            // Decided on cells the owner holds: over sturdy ground, that one.
            let mark = self.world.begin();
            let fire = self.fire_state(pos);
            let soul = rules.table.block_of(fire) != rules.fire.fire_block();
            let placed = soul || self.fire_stands(pos) || self.portal_at(pos);
            if self.world.crossed(mark) {
                self.report.stopped += 1;
                return 0;
            }
            if !placed {
                return 0;
            }
            self.set_block(pos, fire, ALL, UPDATE_LIMIT);
            1
        } else if let Some(&lit) = flames.lights.get(&state) {
            self.set_block(pos, lit, ALL, UPDATE_LIMIT);
            1
        } else {
            match self.prime_tnt(pos, state) {
                Some(true) => {
                    self.remove_block(pos);
                    1
                }
                Some(false) => -1,
                None => 0,
            }
        }
    }

    /// `FireBlock.tick`. Whether `state` is fire. Where the owner does not
    /// hold every cell it may read, the fire waits for its next tick.
    pub(super) fn fire_tick(&mut self, pos: [i32; 3], mut state: u16) -> bool {
        let table = self.rules.table.clone();
        let fire = self.rules.fire.fire_block();
        if table.block_of(state) != fire {
            return false;
        }
        let rules = self.rules;
        let Some(flames) = &rules.flames else {
            return true;
        };
        self.charge(WORK);
        if self.report.over_budget {
            return true;
        }
        let delay = 30 + self.world.next_int(10);
        self.world.schedule_block_tick(pos, fire, delay);
        if !self.level.spreads_fire(pos) {
            return true;
        }
        if !self.owns_within(pos, REACH) {
            self.report.stopped += 1;
            return true;
        }
        if !self.fire_stands(pos) {
            self.remove_block(pos);
        }
        let below = self.world.get(at(pos, DOWN));
        let endless = flames
            .infiniburn
            .get(self.level.dimension)
            .is_some_and(|tag| table.in_tag(below, tag));
        let age = table
            .value(state, "age")
            .and_then(|age| age.parse::<i32>().ok())
            .unwrap_or(0);
        if !endless
            && self.level.raining
            && self.near_rain(pos)
            && self.world.next_float() < 0.2 + age as f32 * 0.03
        {
            self.remove_block(pos);
            return true;
        }
        let aged = (age + self.world.next_int(3) / 2).min(15);
        if aged != age {
            state = table
                .with(state, "age", &flames.ages[aged as usize])
                .unwrap_or(state);
            self.set_block(pos, state, AGE_FLAGS, UPDATE_LIMIT);
        }
        if !endless {
            if !self.fuelled(pos) {
                let below = self.world.get(at(pos, DOWN));
                if !table.flag(below, STURDY << UP) || age > 3 {
                    self.remove_block(pos);
                }
                return true;
            }
            if age == 15 && self.world.next_int(4) == 0 {
                let below = self.world.get(at(pos, DOWN));
                if flames.ignite[below as usize] == 0 {
                    self.remove_block(pos);
                    return true;
                }
            }
        }
        let damp = self.here(|a| &a.fire_burnout, pos);
        let sooner = if damp { 50 } else { 0 };
        for (d, chance) in BURNS {
            self.burn_out(at(pos, d), chance - sooner, age);
        }
        self.spread_fire(pos, age, damp);
        true
    }

    /// The part of `FireBlock.tick` that sets fire around `pos`.
    fn spread_fire(&mut self, pos: [i32; 3], age: i32, damp: bool) {
        for dx in -1..=1 {
            for dz in -1..=1 {
                for dy in -1..=4 {
                    if (dx, dy, dz) == (0, 0, 0) {
                        continue;
                    }
                    let test = [pos[0] + dx, pos[1] + dy, pos[2] + dz];
                    let ignite = self.ignite_odds(test);
                    if ignite <= 0 {
                        continue;
                    }
                    let rate = 100 + if dy > 1 { (dy - 1) * 100 } else { 0 };
                    let mut odds = (ignite + 40 + self.level.difficulty * 7) / (age + 30);
                    if damp {
                        odds /= 2;
                    }
                    if odds > 0
                        && self.world.next_int(rate) <= odds
                        && !(self.level.raining && self.near_rain(test))
                    {
                        let age = (age + self.world.next_int(5) / 4).min(15);
                        self.set_fire(test, age);
                    }
                }
            }
        }
    }

    /// `FireBlock.checkBurnOut`.
    fn burn_out(&mut self, pos: [i32; 3], chance: i32, age: i32) {
        let rules = self.rules;
        let Some(flames) = &rules.flames else { return };
        let old = self.world.get(pos);
        if self.world.next_int(chance) >= i32::from(flames.burn[old as usize]) {
            return;
        }
        if self.world.next_int(age + 10) < 5 && !self.raining_at(pos) {
            let age = (age + self.world.next_int(5) / 4).min(15);
            self.set_fire(pos, age);
        } else {
            self.remove_block(pos);
        }
        self.prime_tnt(pos, old);
    }

    /// `setBlockAndUpdate(pos, getStateWithAge(level, pos, age))`.
    fn set_fire(&mut self, pos: [i32; 3], age: i32) {
        let mut state = self.fire_state(pos);
        let table = self.rules.table.as_ref();
        if table.block_of(state) == self.rules.fire.fire_block() {
            state = table.with(state, "age", &age.to_string()).unwrap_or(state);
        }
        self.set_block(pos, state, ALL, UPDATE_LIMIT);
    }

    /// `FireBlock.canSurvive`.
    pub(super) fn fire_stands(&mut self, pos: [i32; 3]) -> bool {
        let below = self.world.get(at(pos, DOWN));
        self.rules.table.flag(below, STURDY << UP) || self.fuelled(pos)
    }

    /// `FireBlock.isValidFireLocation`: something beside `pos` burns.
    fn fuelled(&mut self, pos: [i32; 3]) -> bool {
        self.fuel(pos) > 0
    }

    /// `FireBlock.getIgniteOdds` of a cell: its neighbours' highest, 0 unless
    /// it is empty.
    fn ignite_odds(&mut self, pos: [i32; 3]) -> i32 {
        let state = self.world.get(pos);
        if self.rules.table.is_air(state) {
            self.fuel(pos)
        } else {
            0
        }
    }

    fn fuel(&mut self, pos: [i32; 3]) -> i32 {
        let rules = self.rules;
        let Some(flames) = &rules.flames else {
            return 0;
        };
        (0..6)
            .map(|d| i32::from(flames.ignite[self.world.get(at(pos, d)) as usize]))
            .max()
            .unwrap_or(0)
    }

    /// `FireBlock.isNearRain`.
    fn near_rain(&mut self, pos: [i32; 3]) -> bool {
        self.raining_at(pos) || [4, 5, 2, 3].iter().any(|&d| self.raining_at(at(pos, d)))
    }
}
