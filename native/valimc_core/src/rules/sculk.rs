//! Sculk in live play (VMC-051e): sensors that click at a vibration
//! (`SculkSensorBlock`, `CalibratedSculkSensorBlock`), shriekers that shriek
//! (`SculkShriekerBlock`), and catalysts that bloom (`SculkCatalystBlock`) and
//! whose charges spread sculk (`SculkSpreader`, `worldgen::sculk`'s, which the
//! generator spreads through as well). What they hear is the owner's; it asks
//! for the reactions here.
//!
//! A charge stops at the group's edge: it neither moves nor writes past it.

use super::at;
use super::updater::{ALL, CLIENTS, Engine, KNOWN_SHAPE, UPDATE_LIMIT, World};
use crate::worldgen::blocks::{BlockTable, FULL_COLLISION};
use crate::worldgen::sculk::{Cells, Cursor, Sculk};

const DOWN: usize = 0;
/// `SculkSensorBlock.COOLDOWN_TICKS`.
const COOLDOWN: i32 = 10;
/// `SculkShriekerBlockEntity.SHRIEKING_TICKS`.
const SHRIEKING: i32 = 90;
/// `CatalystListener.PULSE_TICKS`.
const PULSE: i32 = 8;
/// Level events: a shriek, a charge's souls.
const SHRIEKS: i32 = 3007;
const CHARGED: i32 = 3006;

/// The sculk blocks that react.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    /// A sensor and how long it stays active.
    Sensor(i32),
    Shrieker,
    Catalyst,
}

/// Those blocks and the spreading of a live catalyst.
#[derive(Debug)]
pub struct SculkRules {
    blocks: [(u16, Kind); 4],
    spreader: Sculk,
}

impl SculkRules {
    pub fn new(table: &BlockTable) -> Result<SculkRules, String> {
        Ok(SculkRules {
            blocks: [
                (table.block("sculk_sensor")?, Kind::Sensor(30)),
                (table.block("calibrated_sculk_sensor")?, Kind::Sensor(10)),
                (table.block("sculk_shrieker")?, Kind::Shrieker),
                (table.block("sculk_catalyst")?, Kind::Catalyst),
            ],
            spreader: Sculk::new(table, false)?,
        })
    }

    fn kind(&self, table: &BlockTable, state: u16) -> Option<Kind> {
        let block = table.block_of(state);
        let found = self.blocks.iter().find(|(b, _)| *b == block);
        found.map(|&(_, kind)| kind)
    }
}

impl<W: World> Engine<'_, W> {
    fn sculk_kind(&self, state: u16) -> Option<Kind> {
        self.rules.sculk.kind(&self.rules.table, state)
    }

    fn property(&self, state: u16, name: &str) -> &str {
        self.rules.table.value(state, name).unwrap_or("")
    }

    fn turned(&self, state: u16, name: &str, value: &str) -> u16 {
        self.rules.table.with(state, name, value).unwrap_or(state)
    }

    /// `SculkSensorBlock.updateNeighbours`.
    fn sensor_neighbours(&mut self, pos: [i32; 3], state: u16) {
        let block = self.rules.table.block_of(state);
        self.update_neighbors_at(pos, block, None);
        self.update_neighbors_at(at(pos, DOWN), block, None);
    }

    /// A vibration of `frequency` reached the sensor at `pos`
    /// (`SculkSensorBlock.activate`): whether it clicked, giving `power`.
    pub fn sense(&mut self, pos: [i32; 3], power: u8, frequency: u8) -> bool {
        if !self.world.owns(pos) {
            return false;
        }
        let state = self.world.get(pos);
        let Some(Kind::Sensor(ticks)) = self.sculk_kind(state) else {
            return false;
        };
        if self.property(state, "sculk_sensor_phase") != "inactive" {
            return false;
        }
        self.world.set_container_signal(pos, frequency as i32);
        let active = self.turned(state, "sculk_sensor_phase", "active");
        let active = self.turned(active, "power", &power.min(15).to_string());
        self.set_block(pos, active, ALL, UPDATE_LIMIT);
        let block = self.rules.table.block_of(state);
        self.world.schedule_block_tick(pos, block, ticks);
        self.sensor_neighbours(pos, state);
        if self.property(state, "waterlogged") != "true" {
            let pitch = self.world.next_float() * 0.2 + 0.8;
            self.play_at(pos, "minecraft:block.sculk_sensor.clicking", 1.0, pitch);
        }
        true
    }

    /// `SculkShriekerBlockEntity.shriek`: whether it did.
    pub fn shriek(&mut self, pos: [i32; 3]) -> bool {
        if !self.world.owns(pos) {
            return false;
        }
        let state = self.world.get(pos);
        if self.sculk_kind(state) != Some(Kind::Shrieker)
            || self.property(state, "shrieking") == "true"
        {
            return false;
        }
        let shrieking = self.turned(state, "shrieking", "true");
        self.set_block(pos, shrieking, CLIENTS, UPDATE_LIMIT);
        let block = self.rules.table.block_of(state);
        self.world.schedule_block_tick(pos, block, SHRIEKING);
        self.report.events.push((pos, SHRIEKS, 0));
        true
    }

    /// `CatalystListener.bloom`: whether it did.
    pub fn bloom(&mut self, pos: [i32; 3]) -> bool {
        if !self.world.owns(pos) {
            return false;
        }
        let state = self.world.get(pos);
        if self.sculk_kind(state) != Some(Kind::Catalyst) {
            return false;
        }
        let blooming = self.turned(state, "bloom", "true");
        self.set_block(pos, blooming, ALL, UPDATE_LIMIT);
        let block = self.rules.table.block_of(state);
        self.world.schedule_block_tick(pos, block, PULSE);
        let pitch = 0.6 + self.world.next_float() * 0.4;
        self.play_at(pos, "minecraft:block.sculk_catalyst.bloom", 2.0, pitch);
        true
    }

    /// A catalyst's tick (`SculkSpreader.updateCursors`): its cursors after
    /// it. None where no catalyst stands any more.
    pub fn spread_sculk(&mut self, pos: [i32; 3], cursors: Vec<Cursor>) -> Vec<Cursor> {
        if !self.world.owns(pos) {
            return cursors;
        }
        let state = self.world.get(pos);
        if self.sculk_kind(state) != Some(Kind::Catalyst) {
            return Vec::new();
        }
        let rules = self.rules;
        let work = cursors.len() as u64;
        let mut cells = Spreading(self);
        let cursors =
            rules
                .sculk
                .spreader
                .update_cursors(&rules.table, &mut cells, cursors, pos, true);
        self.charge(work * 32);
        cursors
    }

    /// Their scheduled ticks; whether the block is one of them.
    pub(super) fn sculk_tick(&mut self, pos: [i32; 3], state: u16) -> bool {
        match self.sculk_kind(state) {
            Some(Kind::Sensor(_)) => match self.property(state, "sculk_sensor_phase") {
                "active" => {
                    let resting = self.turned(state, "sculk_sensor_phase", "cooldown");
                    let resting = self.turned(resting, "power", "0");
                    self.set_block(pos, resting, ALL, UPDATE_LIMIT);
                    let block = self.rules.table.block_of(state);
                    self.world.schedule_block_tick(pos, block, COOLDOWN);
                    self.sensor_neighbours(pos, state);
                }
                "cooldown" => {
                    let ready = self.turned(state, "sculk_sensor_phase", "inactive");
                    self.set_block(pos, ready, ALL, UPDATE_LIMIT);
                    if self.property(state, "waterlogged") != "true" {
                        let pitch = self.world.next_float() * 0.2 + 0.8;
                        self.play_at(
                            pos,
                            "minecraft:block.sculk_sensor.clicking_stop",
                            1.0,
                            pitch,
                        );
                    }
                }
                _ => {}
            },
            Some(Kind::Shrieker) => {
                if self.property(state, "shrieking") == "true" {
                    let quiet = self.turned(state, "shrieking", "false");
                    self.set_block(pos, quiet, ALL, UPDATE_LIMIT);
                }
            }
            Some(Kind::Catalyst) => {
                if self.property(state, "bloom") == "true" {
                    let still = self.turned(state, "bloom", "false");
                    self.set_block(pos, still, ALL, UPDATE_LIMIT);
                }
            }
            None => return false,
        }
        true
    }

    /// A sensor's `onPlace`: one placed with power and no tick to come loses
    /// it.
    pub(super) fn sculk_placed(&mut self, pos: [i32; 3], old: u16, state: u16) {
        let table = self.rules.table.as_ref();
        let block = table.block_of(state);
        if matches!(self.sculk_kind(state), Some(Kind::Sensor(_)))
            && table.block_of(old) != block
            && self.property(state, "power") != "0"
            && !self.world.has_block_tick(pos, block)
        {
            let still = self.turned(state, "power", "0");
            self.set_block(pos, still, CLIENTS | KNOWN_SHAPE, UPDATE_LIMIT);
        }
    }

    /// A sensor's `affectNeighborsAfterRemoval`; whether it is one.
    pub(super) fn sculk_removed(&mut self, pos: [i32; 3], state: u16) -> bool {
        if !matches!(self.sculk_kind(state), Some(Kind::Sensor(_))) {
            return false;
        }
        if self.property(state, "sculk_sensor_phase") == "active" {
            self.sensor_neighbours(pos, state);
        }
        true
    }

    /// Whether `state` is a sensor that gives comparators nothing now.
    pub(super) fn sensor_quiet(&self, state: u16) -> bool {
        matches!(self.sculk_kind(state), Some(Kind::Sensor(_)))
            && self.property(state, "sculk_sensor_phase") != "active"
    }
}

/// A run's cells as sculk spreads through them.
struct Spreading<'e, 'r, W: World>(&'e mut Engine<'r, W>);

impl<W: World> Cells for Spreading<'_, '_, W> {
    fn get(&mut self, pos: [i32; 3]) -> u16 {
        self.0.world.get(pos)
    }
    fn set(&mut self, pos: [i32; 3], state: u16, flags: i32) -> bool {
        self.0.set_block(pos, state, flags, UPDATE_LIMIT)
    }
    fn bounds(&self) -> (i32, i32) {
        (self.0.pistons.min_y, self.0.pistons.max_y)
    }
    fn next_int(&mut self, bound: i32) -> i32 {
        self.0.world.next_int(bound)
    }
    fn spread(&mut self, pos: [i32; 3], from: Option<u16>) {
        // `Block.pushEntitiesUp`, where the block was lower than sculk.
        if from.is_some_and(|state| !self.0.rules.table.flag(state, FULL_COLLISION)) {
            self.0.report.raised.push((pos, 8));
        }
        self.0
            .play_at(pos, "minecraft:block.sculk.spread", 1.0, 1.0);
    }
    fn grown(&mut self, pos: [i32; 3], growth: u16) {
        let shrieker = self.0.sculk_kind(growth) == Some(Kind::Shrieker);
        let sound = if shrieker {
            "minecraft:block.sculk_shrieker.place"
        } else {
            "minecraft:block.sculk_sensor.place"
        };
        self.0.play_at(pos, sound, 1.0, 1.0);
    }
    fn charged(&mut self, pos: [i32; 3], data: i32) {
        self.0.report.events.push((pos, CHARGED, data));
    }
}
