//! What stood still in the wild before VMC-031d: leaves that keep their
//! distance to a log and decay (`LeavesBlock`), copper that weathers
//! (`ChangeOverTimeBlock`), mushrooms and vines that spread (`MushroomBlock`,
//! `VineBlock`), chorus flowers and plants (`ChorusFlowerBlock`,
//! `ChorusPlantBlock`), eyeblossoms (`EyeblossomBlock`, potted ones too),
//! sponges (`SpongeBlock`), scaffolding (`ScaffoldingBlock`), and what listens
//! to redstone without being one of its components: copper bulbs
//! (`CopperBulbBlock`), heads (`AbstractSkullBlock`) and big dripleaves, which
//! tilt under what stands on them (`BigDripleafBlock`). Speleothems and the
//! cauldrons under them are `dripstone`'s. The draws are the level
//! random's, in vanilla's order.
//!
//! A tick that reads past the group's edge does nothing.

use std::collections::{HashSet, VecDeque};

use super::dripstone::Spike;
use super::growth::{HORIZONTAL, int, offset, with_int};
use super::updater::{ALL, CLIENTS, Destroyed, Engine, UPDATE_LIMIT, World};
use super::{Rules, at};
use crate::worldgen::blocks::{
    BlockSet, BlockTable, FLUID_FLOWING_WATER, FLUID_WATER, LIQUID_BLOCK, REPLACEABLE, STURDY,
};
use crate::worldgen::multiface::attaches;

const UP: usize = 1;
/// Level events: a chorus flower growing and dying.
const CHORUS_GROWS: i32 = 1033;
const CHORUS_DIES: i32 = 1034;
/// `PARTICLES_WATER_EVAPORATING`.
const SPONGE_DRIED: i32 = 2009;
/// A sniffer egg on moss, and how long each crack takes there and elsewhere.
const EGG_BOOSTED: i32 = 3009;
const EGG_TICKS: (i32, i32) = (4000, 8000);
/// How far above a big dripleaf's floor feet tilt it (`canEntityTilt`).
const TILTS_ABOVE: f64 = 0.6875;
/// `fall`'s damage of a block that leaves no item (`disableDrop`).
pub const NO_DROP: i32 = 255;
/// Updates' worth of a scan's reads.
const SCAN: u64 = 16;

/// A leaf's distance where nothing holds it, and in `Wild::leaves` the bit of
/// a state that is a leaf itself, and of one that persists.
const FAR: u8 = 7;
const LEAF: u8 = 0x80;
const PERSISTS: u8 = 0x40;

/// A block with a random tick, a scheduled tick or a reaction here.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Kind {
    Leaves,
    Copper,
    Mushroom,
    Vine,
    ChorusFlower,
    ChorusPlant,
    Eyeblossom {
        open: bool,
        potted: bool,
    },
    Sponge,
    WetSponge,
    Scaffolding,
    Speleothem(Spike),
    Cauldron,
    Dripleaf,
    /// Any head or skull.
    Skull,
    /// Suspicious sand and gravel.
    Brushable,
    /// It hatches in Elixir (`Valimc.Blocks.SnifferEgg`); here it waits.
    SnifferEgg,
    Composter,
}

/// The level of a composter that is full and not yet ready.
const COMPOSTER_FULL: i32 = 7;

/// Those blocks, and what their ticks read.
pub struct Wild {
    /// Per block id.
    kinds: Vec<Option<Kind>>,
    /// Per state, the distance to a log it gives a leaf beside it less one (0
    /// a block that holds leaves, a leaf's own, else `FAR`), with `LEAF` and
    /// `PERSISTS`.
    leaves: Vec<u8>,
    /// What one more distance adds to a leaf's state id.
    distance_step: u16,
    /// Mushrooms spread to it in any light.
    mushroom_ground: BlockSet,
    chorus_ground: BlockSet,
    fire: BlockSet,
    pub(super) mud: u16,
    pub(super) clay: u16,
    pub(super) dripstone_block: u16,
    pub(super) sulfur: u16,
    pub(super) packed_ice: u16,
    /// `#melts_icicle_above`.
    pub(super) melts_icicles: BlockSet,
    pub(super) water: u16,
    sponge: u16,
    wet_sponge: u16,
    water_plants: BlockSet,
    /// The states an eyeblossom becomes when it opens or closes: open, closed,
    /// then potted.
    blossoms: [u16; 4],
    air: u16,
    /// Copper bulbs, waxed ones too (their kind is their weathering).
    bulbs: BlockSet,
    hatch_boost: BlockSet,
}

impl std::fmt::Debug for Wild {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Wild")
    }
}

impl Wild {
    pub fn new(table: &BlockTable) -> Result<Wild, String> {
        let mut kinds = vec![None; table.names.len()];
        for (name, kind) in [
            ("brown_mushroom", Kind::Mushroom),
            ("red_mushroom", Kind::Mushroom),
            ("vine", Kind::Vine),
            ("chorus_flower", Kind::ChorusFlower),
            ("chorus_plant", Kind::ChorusPlant),
            (
                "open_eyeblossom",
                Kind::Eyeblossom {
                    open: true,
                    potted: false,
                },
            ),
            (
                "closed_eyeblossom",
                Kind::Eyeblossom {
                    open: false,
                    potted: false,
                },
            ),
            (
                "potted_open_eyeblossom",
                Kind::Eyeblossom {
                    open: true,
                    potted: true,
                },
            ),
            (
                "potted_closed_eyeblossom",
                Kind::Eyeblossom {
                    open: false,
                    potted: true,
                },
            ),
            ("sponge", Kind::Sponge),
            ("wet_sponge", Kind::WetSponge),
            ("scaffolding", Kind::Scaffolding),
            ("pointed_dripstone", Kind::Speleothem(Spike::Dripstone)),
            ("sulfur_spike", Kind::Speleothem(Spike::Sulfur)),
            ("icicle", Kind::Speleothem(Spike::Icicle)),
            ("big_dripleaf", Kind::Dripleaf),
            ("sniffer_egg", Kind::SnifferEgg),
            ("composter", Kind::Composter),
            ("cauldron", Kind::Cauldron),
            ("water_cauldron", Kind::Cauldron),
            ("lava_cauldron", Kind::Cauldron),
            ("powder_snow_cauldron", Kind::Cauldron),
        ] {
            kinds[table.block(name)? as usize] = Some(kind);
        }
        let anchors = table.tag("minecraft:prevents_nearby_leaf_decay")?;
        let mut bulbs = Vec::new();
        let mut leaves = vec![FAR; table.block_of.len()];
        for (block, kind) in kinds.iter_mut().enumerate() {
            let states = table.states_of(block as u16);
            let leaf = table.class_name(states.start).ends_with("LeavesBlock");
            if leaf {
                *kind = Some(Kind::Leaves);
            }
            let class = table.class_name(states.start);
            if class.ends_with("SkullBlock")
                || class.ends_with("HeadBlock") && class != "PistonHeadBlock"
            {
                *kind = Some(Kind::Skull);
            }
            if class == "BrushableBlock" {
                *kind = Some(Kind::Brushable);
            }
            if class.ends_with("CopperBulbBlock") {
                bulbs.push(block as u16);
            }
            for state in states {
                let own = if leaf {
                    int(table, state, "distance") as u8
                } else {
                    FAR
                };
                leaves[state as usize] = if anchors.contains(block as u16) {
                    0
                } else {
                    own
                } | if leaf { LEAF } else { 0 }
                    | if leaf && table.value(state, "persistent") == Some("true") {
                        PERSISTS
                    } else {
                        0
                    };
            }
        }
        let oak = table.default_state("oak_leaves")?;
        let step = with_int(table, oak, "distance", 2) - with_int(table, oak, "distance", 1);
        Ok(Wild {
            kinds,
            leaves,
            distance_step: step,
            mushroom_ground: table
                .tag("minecraft:overrides_mushroom_light_requirement")?
                .clone(),
            chorus_ground: table.tag("minecraft:supports_chorus_flower")?.clone(),
            fire: table.tag("minecraft:fire")?.clone(),
            mud: table.block("mud")?,
            clay: table.default_state("clay")?,
            dripstone_block: table.block("dripstone_block")?,
            sulfur: table.block("sulfur")?,
            packed_ice: table.block("packed_ice")?,
            melts_icicles: table.tag("minecraft:melts_icicle_above")?.clone(),
            water: table.block("water")?,
            sponge: table.default_state("sponge")?,
            wet_sponge: table.default_state("wet_sponge")?,
            water_plants: BlockSet::from_blocks([
                table.block("kelp")?,
                table.block("kelp_plant")?,
                table.block("seagrass")?,
                table.block("tall_seagrass")?,
            ]),
            blossoms: [
                table.default_state("open_eyeblossom")?,
                table.default_state("closed_eyeblossom")?,
                table.default_state("potted_open_eyeblossom")?,
                table.default_state("potted_closed_eyeblossom")?,
            ],
            air: table.default_state("air")?,
            bulbs: BlockSet::from_blocks(bulbs),
            hatch_boost: table.tag("minecraft:sniffer_egg_hatch_boost")?.clone(),
        })
    }

    /// The blocks that weather (`Storm::copper`'s), chests aside: those tick
    /// with their owner, who knows whether one is open.
    pub(super) fn weathers(&mut self, table: &BlockTable, blocks: impl Iterator<Item = u16>) {
        for block in blocks {
            if !table
                .class_name(table.default_state_of(block))
                .ends_with("ChestBlock")
            {
                self.kinds[block as usize] = Some(Kind::Copper);
            }
        }
    }

    pub(super) fn kind(&self, table: &BlockTable, state: u16) -> Option<Kind> {
        self.kinds[table.block_of(state) as usize]
    }

    /// Whether `state` is a leaf.
    #[inline]
    pub(super) fn is_leaf(&self, state: u16) -> bool {
        self.leaves[state as usize] & LEAF != 0
    }

    /// A state's distance as a leaf beside it counts it.
    #[inline]
    fn distance(&self, state: u16) -> u8 {
        self.leaves[state as usize] & 7
    }

    /// `LeavesBlock.updateShape`: whether a leaf looks at its distance again a
    /// tick after its neighbour became `neighbour`.
    #[inline]
    pub(super) fn leaf_stirs(&self, state: u16, neighbour: u16) -> bool {
        self.distance(state) != self.distance(neighbour) + 1
    }

    /// `LeavesBlock.updateDistance`: the leaf `state` one further than its
    /// nearest neighbour, at most 7.
    pub(super) fn leaf_at(
        &self,
        read: &mut dyn FnMut([i32; 3]) -> u16,
        state: u16,
        pos: [i32; 3],
    ) -> u16 {
        let mut distance = FAR;
        for d in 0..6 {
            distance = distance.min(self.distance(read(at(pos, d))) + 1);
            if distance == 1 {
                break;
            }
        }
        let own = self.distance(state);
        state - own as u16 * self.distance_step + distance as u16 * self.distance_step
    }
}

/// The cells of a box in `BoxBlockMatcher`'s order: chunk section by section
/// (x, then z, then y), each bottom up, then along z, then x.
fn box_cells(from: [i32; 3], to: [i32; 3]) -> Vec<[i32; 3]> {
    let span = |i: usize, s: i32| (from[i].max(s << 4), to[i].min((s << 4) + 15));
    let mut cells = Vec::new();
    for sx in from[0] >> 4..=to[0] >> 4 {
        for sz in from[2] >> 4..=to[2] >> 4 {
            for sy in from[1] >> 4..=to[1] >> 4 {
                let ((x0, x1), (y0, y1), (z0, z1)) = (span(0, sx), span(1, sy), span(2, sz));
                for y in y0..=y1 {
                    for z in z0..=z1 {
                        cells.extend((x0..=x1).map(|x| [x, y, z]));
                    }
                }
            }
        }
    }
    cells
}

impl Rules {
    /// `ScaffoldingBlock.getDistance` and `isBottom` at `pos`: `state` with
    /// both.
    pub(super) fn scaffolding_at(
        &self,
        read: &mut dyn FnMut([i32; 3]) -> u16,
        state: u16,
        pos: [i32; 3],
    ) -> u16 {
        let table = self.table.as_ref();
        let scaffolding = table.block_of(state);
        let below = read(at(pos, 0));
        let mut distance = 7;
        if table.block_of(below) == scaffolding {
            distance = int(table, below, "distance");
        } else if table.flag(below, STURDY << UP) {
            distance = 0;
        }
        if distance != 0 {
            for d in HORIZONTAL {
                let beside = read(at(pos, d));
                if table.block_of(beside) == scaffolding {
                    distance = distance.min(int(table, beside, "distance") + 1);
                    if distance == 1 {
                        break;
                    }
                }
            }
        }
        let bottom = distance > 0 && table.block_of(below) != scaffolding;
        table
            .with(
                with_int(table, state, "distance", distance),
                "bottom",
                if bottom { "true" } else { "false" },
            )
            .unwrap_or(state)
    }
}

impl<W: World> Engine<'_, W> {
    pub(super) fn wild_kind(&self, state: u16) -> Option<Kind> {
        self.rules.wild.kind(&self.rules.table, state)
    }

    /// Play the facts' sound `name` at the middle of `pos`.
    pub(super) fn play(&mut self, pos: [i32; 3], name: &str, pitch: f32) {
        self.play_at(pos, name, 1.0, pitch);
    }

    pub(super) fn play_at(&mut self, pos: [i32; 3], name: &str, volume: f32, pitch: f32) {
        let Some(sound) = self
            .rules
            .power
            .as_ref()
            .and_then(|p| p.sounds.iter().position(|s| s == name))
        else {
            return;
        };
        self.sound(
            pos.map(|c| c as f64 + 0.5),
            sound as u16,
            volume,
            pitch,
            false,
        );
    }

    pub(super) fn empty(&mut self, pos: [i32; 3]) -> bool {
        let state = self.world.get(pos);
        self.rules.table.is_air(state)
    }

    /// `dropResources` of the block at `pos`, which goes without its break's
    /// particles and sound.
    fn drop_resources(&mut self, pos: [i32; 3], state: u16) {
        self.report.destroyed.push(Destroyed {
            pos,
            state,
            drops: true,
            effects: false,
        });
    }

    /// A drawn cell's random tick when it holds one of these blocks; whether
    /// it does.
    pub fn wild_random_tick(&mut self, pos: [i32; 3]) -> bool {
        if !self.world.owns(pos) {
            return false;
        }
        let state = self.world.get(pos);
        let Some(kind) = self.wild_kind(state) else {
            return false;
        };
        match kind {
            Kind::Leaves => {
                if self.rules.wild.leaves[state as usize] == LEAF | FAR {
                    self.drop_resources(pos, state);
                    self.remove_block(pos);
                }
            }
            Kind::Copper => self.weather_copper(pos, state),
            Kind::Mushroom => self.spread_mushroom(pos, state),
            Kind::Vine => self.spread_vine(pos, state),
            Kind::ChorusFlower => self.grow_chorus(pos, state),
            Kind::Eyeblossom { open, potted } => {
                self.turn_blossom(pos, state, open, potted, true);
            }
            Kind::Speleothem(spike) => self.speleothem_random_tick(pos, state, spike),
            Kind::ChorusPlant
            | Kind::Sponge
            | Kind::WetSponge
            | Kind::Scaffolding
            | Kind::Cauldron
            | Kind::Dripleaf
            | Kind::Skull
            | Kind::Brushable
            | Kind::SnifferEgg
            | Kind::Composter => return false,
        }
        true
    }

    /// Their scheduled ticks; whether the block has one here.
    pub(super) fn wild_tick(&mut self, pos: [i32; 3], state: u16) -> bool {
        match self.wild_kind(state) {
            Some(Kind::Leaves) => {
                let rules = self.rules;
                let leaf = self.decide(|e| rules.wild.leaf_at(&mut |p| e.world.get(p), state, pos));
                if let Some(leaf) = leaf {
                    self.set_block(pos, leaf, ALL, UPDATE_LIMIT);
                }
            }
            Some(Kind::ChorusPlant | Kind::ChorusFlower) => {
                let rules = self.rules;
                let survives = self.decide(|e| {
                    rules
                        .chorus
                        .survives(&rules.table, &mut |p| e.world.get(p), state, pos)
                });
                if survives == Some(false) {
                    self.destroy(pos, true, UPDATE_LIMIT);
                }
            }
            Some(Kind::Eyeblossom {
                open,
                potted: false,
            }) => {
                self.turn_blossom(pos, state, open, false, false);
            }
            Some(Kind::Scaffolding) => {
                let rules = self.rules;
                let Some(new) =
                    self.decide(|e| rules.scaffolding_at(&mut |p| e.world.get(p), state, pos))
                else {
                    return true;
                };
                let table = rules.table.as_ref();
                if int(table, new, "distance") == 7 {
                    if int(table, state, "distance") == 7 {
                        self.fall(pos, new, 0);
                    } else {
                        self.destroy(pos, true, UPDATE_LIMIT);
                    }
                } else if new != state {
                    self.set_block(pos, new, ALL, UPDATE_LIMIT);
                }
            }
            Some(Kind::Speleothem(_)) => self.speleothem_tick(pos, state),
            Some(Kind::Cauldron) => self.cauldron_tick(pos, state),
            Some(Kind::Dripleaf) => self.dripleaf_tick(pos, state),
            // `ComposterBlock.tick`: a full one is ready.
            Some(Kind::Composter) => {
                let table = self.rules.table.as_ref();
                if int(table, state, "level") == COMPOSTER_FULL {
                    let ready = table.with(state, "level", "8").unwrap_or(state);
                    self.set_block(pos, ready, ALL, UPDATE_LIMIT);
                    self.play(pos, "minecraft:block.composter.ready", 1.0);
                }
            }
            Some(Kind::Brushable) => {
                let below = self.world.get(at(pos, 0));
                if pos[1] > BOTTOM && self.world.owns(at(pos, 0)) && self.falls_into(below) {
                    self.fall(pos, state, NO_DROP);
                }
            }
            _ => return false,
        }
        true
    }

    /// `FallingBlockEntity.fall`: the block leaves its fluid and falls, hurting
    /// what it lands on by `damage` a block fallen (0: nothing), or breaking
    /// without a drop (`NO_DROP`).
    pub(super) fn fall(&mut self, pos: [i32; 3], state: u16, damage: i32) {
        let dry = self.rules.table.with(state, "waterlogged", "false");
        self.report.fallen.push((pos, dry.unwrap_or(state), damage));
        self.remove_block(pos);
    }

    /// `onPlace` of a sniffer egg, a composter, a sponge, wet or not, or a copper bulb (over another block)
    /// and of scaffolding.
    pub(super) fn wild_placed(&mut self, pos: [i32; 3], old: u16, state: u16) {
        let table = self.rules.table.as_ref();
        if table.in_tag(state, &self.rules.wild.bulbs) {
            if table.block_of(old) != table.block_of(state) {
                self.flip_bulb(pos, state);
            }
            return;
        }
        match self.wild_kind(state) {
            Some(Kind::Sponge) if self.wild_kind(old) != Some(Kind::Sponge) => self.absorb(pos),
            // `WetSpongeBlock.onPlace`: dry at once where water evaporates.
            Some(Kind::WetSponge) if self.here(|a| &a.water_evaporates, pos) => {
                self.set_block(pos, self.rules.wild.sponge, ALL, UPDATE_LIMIT);
                self.report.events.push((pos, SPONGE_DRIED, 0));
                let pitch = (1.0 + self.world.next_float() * 0.2) * 0.7;
                self.play(pos, "minecraft:block.wet_sponge.dries", pitch);
            }
            Some(Kind::Scaffolding) => {
                let block = self.rules.table.block_of(state);
                self.world.schedule_block_tick(pos, block, 1);
            }
            // `ComposterBlock.onPlace`: however its last layer came.
            Some(Kind::Composter) => {
                let table = self.rules.table.as_ref();
                if int(table, state, "level") == COMPOSTER_FULL {
                    let block = table.block_of(state);
                    self.world.schedule_block_tick(pos, block, 20);
                }
            }
            // `SnifferEggBlock.onPlace`: at each crack too.
            Some(Kind::SnifferEgg) => {
                let rules = self.rules;
                let below = self.world.get(at(pos, 0));
                let boosted = rules.table.in_tag(below, &rules.wild.hatch_boost);
                if boosted {
                    self.report.events.push((pos, EGG_BOOSTED, 0));
                }
                let ticks = if boosted { EGG_TICKS.0 } else { EGG_TICKS.1 };
                let delay = ticks + self.world.next_int(300);
                let block = rules.table.block_of(state);
                self.world.schedule_block_tick(pos, block, delay);
            }
            _ => {}
        }
    }

    /// `neighborChanged` of sponges, copper bulbs, heads and big dripleaves.
    pub(super) fn wild_neighbor_changed(&mut self, pos: [i32; 3], state: u16) {
        let rules = self.rules;
        let table = rules.table.as_ref();
        if table.in_tag(state, &rules.wild.bulbs) {
            self.flip_bulb(pos, state);
            return;
        }
        match self.wild_kind(state) {
            Some(Kind::Sponge) => self.absorb(pos),
            Some(Kind::Skull) => {
                let signal = self.decide(|e| e.has_neighbor_signal(pos));
                let value = if signal == Some(true) {
                    "true"
                } else {
                    "false"
                };
                if let (Some(_), Some(new)) = (signal, table.with(state, "powered", value)) {
                    self.set_block(pos, new, CLIENTS, UPDATE_LIMIT);
                }
            }
            Some(Kind::Dripleaf) if self.decide(|e| e.has_neighbor_signal(pos)) == Some(true) => {
                self.reset_tilt(pos, state);
            }
            _ => {}
        }
    }

    /// `FallingBlock.isFree`.
    fn falls_into(&self, state: u16) -> bool {
        let table = self.rules.table.as_ref();
        table.is_air(state)
            || table.flag(state, LIQUID_BLOCK)
            || table.flag(state, REPLACEABLE)
            || table.in_tag(state, &self.rules.wild.fire)
    }

    /// `CopperBulbBlock.checkAndFlip`: each rising edge switches it.
    fn flip_bulb(&mut self, pos: [i32; 3], state: u16) {
        let table = self.rules.table.clone();
        let Some(signal) = self.decide(|e| e.has_neighbor_signal(pos)) else {
            return;
        };
        let on = |property: &str| table.value(state, property) == Some("true");
        let set = |s: u16, property: &str, value: bool| {
            let value = if value { "true" } else { "false" };
            table.with(s, property, value).unwrap_or(s)
        };
        if signal == on("powered") {
            return;
        }
        let mut new = state;
        if signal {
            new = set(new, "lit", !on("lit"));
            let name = if on("lit") {
                "minecraft:block.copper_bulb.turn_off"
            } else {
                "minecraft:block.copper_bulb.turn_on"
            };
            self.play(pos, name, 1.0);
        }
        self.set_block(pos, set(new, "powered", signal), ALL, UPDATE_LIMIT);
    }

    /// `BigDripleafBlock.entityInside` of an entity whose feet are at height
    /// `feet`: standing on the leaf it begins to tilt.
    pub(super) fn step_on_dripleaf(&mut self, pos: [i32; 3], state: u16, feet: f64) {
        let table = self.rules.table.as_ref();
        if table.value(state, "tilt") != Some("none") || feet <= pos[1] as f64 + TILTS_ABOVE {
            return;
        }
        if self.decide(|e| e.has_neighbor_signal(pos)) == Some(false) {
            self.tilt(pos, state, "unstable");
        }
    }

    /// `BigDripleafBlock.onProjectileHit`; whether `state` is one.
    pub(super) fn hit_dripleaf(&mut self, pos: [i32; 3], state: u16) -> bool {
        let dripleaf = self.wild_kind(state) == Some(Kind::Dripleaf);
        if dripleaf {
            self.tilt(pos, state, "full");
        }
        dripleaf
    }

    fn dripleaf_tick(&mut self, pos: [i32; 3], state: u16) {
        let table = self.rules.table.clone();
        match self.decide(|e| e.has_neighbor_signal(pos)) {
            None => {}
            Some(true) => self.reset_tilt(pos, state),
            Some(false) => match table.value(state, "tilt") {
                Some("unstable") => self.tilt(pos, state, "partial"),
                Some("partial") => self.tilt(pos, state, "full"),
                Some("full") => self.reset_tilt(pos, state),
                _ => {}
            },
        }
    }

    /// `setTiltAndScheduleTick`.
    fn tilt(&mut self, pos: [i32; 3], state: u16, tilt: &str) {
        let table = self.rules.table.clone();
        let new = table.with(state, "tilt", tilt).unwrap_or(state);
        self.set_block(pos, new, CLIENTS, UPDATE_LIMIT);
        if tilt != "unstable" {
            self.play_tilt(pos, "minecraft:block.big_dripleaf.tilt_down");
        }
        let delay = if tilt == "full" { 100 } else { 10 };
        self.world
            .schedule_block_tick(pos, table.block_of(state), delay);
    }

    fn reset_tilt(&mut self, pos: [i32; 3], state: u16) {
        let table = self.rules.table.clone();
        let new = table.with(state, "tilt", "none").unwrap_or(state);
        if self.set_block(pos, new, CLIENTS, UPDATE_LIMIT) {
            self.play_tilt(pos, "minecraft:block.big_dripleaf.tilt_up");
        }
    }

    fn play_tilt(&mut self, pos: [i32; 3], name: &str) {
        // `Mth.randomBetween(random, 0.8F, 1.2F)`.
        let pitch = self.world.next_float() * (1.2f32 - 0.8f32) + 0.8f32;
        self.play(pos, name, pitch);
    }

    /// `ChangeOverTimeBlock.changeOverTime` with copper's chances: it ages
    /// when no younger copper is within four blocks, the likelier the more of
    /// what is there is older.
    fn weather_copper(&mut self, pos: [i32; 3], state: u16) {
        let rules = self.rules;
        let table = rules.table.as_ref();
        // `WeatheringCopperDoorBlock`: a door's lower half ages for both.
        if table.value(state, "half") == Some("upper") && rules.wild.is_door(table, state) {
            return;
        }
        if self.world.next_float() >= 0.056_888_89 {
            return;
        }
        let Some(own) = rules.storm.age(table.block_of(state)) else {
            return;
        };
        self.charge(SCAN);
        let counts = self.decide(|e| {
            let (mut older, mut same) = (0, 0);
            for dx in -4i32..=4 {
                let reach = 4 - dx.abs();
                for dy in -reach..=reach {
                    let reach = reach - dy.abs();
                    for dz in -reach..=reach {
                        if (dx, dy, dz) == (0, 0, 0) {
                            continue;
                        }
                        let state = e.world.get(offset(pos, dx, dy, dz));
                        match rules.storm.age(table.block_of(state)) {
                            Some(age) if age < own => return None,
                            Some(age) if age > own => older += 1,
                            Some(_) => same += 1,
                            None => {}
                        }
                    }
                }
            }
            Some((older, same))
        });
        let Some(Some((older, same))) = counts else {
            return;
        };
        let chance = (older + 1) as f32 / (older + same + 1) as f32;
        let chance = chance * chance * if own == 0 { 0.75 } else { 1.0 };
        if self.world.next_float() < chance
            && let Some(next) = rules.storm.next_age(table, state)
        {
            self.set_block(pos, next, ALL, UPDATE_LIMIT);
        }
    }

    /// `canSpread` of mushrooms and vines: at most four of the block around.
    fn sparse(&mut self, pos: [i32; 3], state: u16) -> bool {
        self.charge(SCAN);
        let block = self.rules.table.block_of(state);
        let mut found = 0;
        for y in -1..=1 {
            for z in -4..=4 {
                for x in -4..=4 {
                    // Nothing is above or below the world.
                    let cell = offset(pos, x, y, z);
                    if (-64..320).contains(&cell[1]) {
                        let there = self.world.get(cell);
                        found += u8::from(self.rules.table.block_of(there) == block);
                        if found > 4 {
                            return false;
                        }
                    }
                }
            }
        }
        true
    }

    /// `MushroomBlock.canSpreadTo`: out of bright light, but for some ground.
    fn mushroom_spreads(&mut self, pos: [i32; 3], state: u16) -> bool {
        if !self.empty(pos) {
            return false;
        }
        let rules = self.rules;
        let below = self.world.get(at(pos, 0));
        rules.table.in_tag(below, &rules.wild.mushroom_ground)
            || self.world.brightness(pos) < 13 && rules.live_survives(&mut self.world, state, pos)
    }

    /// `MushroomBlock.randomTick`: one in 25, a mushroom wanders up to four
    /// steps and stands where it ends.
    fn spread_mushroom(&mut self, pos: [i32; 3], state: u16) {
        if self.world.next_int(25) != 0 {
            return;
        }
        let target = self.decide(|e| {
            if !e.sparse(pos, state) {
                return None;
            }
            let step = |e: &mut Self, from: [i32; 3]| {
                let dx = e.world.next_int(3) - 1;
                let dy = e.world.next_int(2) - e.world.next_int(2);
                offset(from, dx, dy, e.world.next_int(3) - 1)
            };
            let mut from = pos;
            let mut next = step(e, from);
            for _ in 0..4 {
                if e.mushroom_spreads(next, state) {
                    from = next;
                }
                next = step(e, from);
            }
            e.mushroom_spreads(next, state).then_some(next)
        });
        if let Some(Some(target)) = target {
            self.set_block(target, state, CLIENTS, UPDATE_LIMIT);
        }
    }

    /// `VineBlock.randomTick`, where `spread_vines` allows it.
    fn spread_vine(&mut self, pos: [i32; 3], state: u16) {
        if !self.level.spreads_vines || self.world.next_int(4) != 0 {
            return;
        }
        let write = self.decide(|e| e.vine_spread(pos, state)).flatten();
        if let Some((cell, vine)) = write {
            self.set_block(cell, vine, CLIENTS, UPDATE_LIMIT);
        }
    }

    /// The one cell a vine's tick writes.
    fn vine_spread(&mut self, pos: [i32; 3], state: u16) -> Option<([i32; 3], u16)> {
        const FACES: [&str; 6] = ["down", "up", "north", "south", "west", "east"];
        let rules = self.rules;
        let table = rules.table.as_ref();
        let block = table.block_of(state);
        let vine = table.default_state_of(block);
        let has = |s: u16, d: usize| table.value(s, FACES[d]) == Some("true");
        let with = |s: u16, d: usize, on: bool| {
            table
                .with(s, FACES[d], if on { "true" } else { "false" })
                .unwrap_or(s)
        };
        // `isAcceptableNeighbour(cell, d)`.
        let holds = |e: &mut Self, cell: [i32; 3], d: usize| {
            let there = e.world.get(cell);
            attaches(table, there, d)
        };
        let d = self.world.next_int(6) as usize;
        if d >= 2 && !has(state, d) {
            if !self.sparse(pos, state) {
                return None;
            }
            let beside = at(pos, d);
            if !self.empty(beside) {
                return holds(self, beside, d).then(|| (pos, with(state, d, true)));
            }
            // The sides clockwise and counterclockwise of `d`.
            let i = HORIZONTAL.iter().position(|&h| h == d).unwrap_or(0);
            let turns = [HORIZONTAL[(i + 1) % 4], HORIZONTAL[(i + 3) % 4]];
            for turn in turns {
                if has(state, turn) && holds(self, at(beside, turn), turn) {
                    return Some((beside, with(vine, turn, true)));
                }
            }
            for turn in turns {
                let around = at(beside, turn);
                if has(state, turn) && self.empty(around) && holds(self, at(pos, turn), d ^ 1) {
                    return Some((around, with(vine, d ^ 1, true)));
                }
            }
            // The draw is a float compared as a double.
            if (self.world.next_float() as f64) < 0.05 && holds(self, at(beside, UP), UP) {
                return Some((beside, with(vine, UP, true)));
            }
            return None;
        }
        if d == UP && pos[1] < TOP {
            let above = at(pos, UP);
            if holds(self, above, UP) {
                return Some((pos, with(state, UP, true)));
            }
            if self.empty(above) {
                if !self.sparse(pos, state) {
                    return None;
                }
                let mut grown = state;
                for h in HORIZONTAL {
                    if self.world.next_bool() || !holds(self, at(above, h), h) {
                        grown = with(grown, h, false);
                    }
                }
                return HORIZONTAL
                    .iter()
                    .any(|&h| has(grown, h))
                    .then_some((above, grown));
            }
        }
        if pos[1] > BOTTOM {
            let below = at(pos, 0);
            let there = self.world.get(below);
            if table.is_air(there) || table.block_of(there) == block {
                let before = if table.is_air(there) { vine } else { there };
                let mut after = before;
                for h in HORIZONTAL {
                    if self.world.next_bool() && has(state, h) {
                        after = with(after, h, true);
                    }
                }
                if before != after && HORIZONTAL.iter().any(|&h| has(after, h)) {
                    return Some((below, after));
                }
            }
        }
        None
    }

    /// `ChorusFlowerBlock.randomTick`: it grows up, branches out or dies.
    fn grow_chorus(&mut self, pos: [i32; 3], state: u16) {
        let rules = self.rules;
        let table = rules.table.as_ref();
        let chorus = &rules.chorus;
        let above = at(pos, UP);
        let age = int(table, state, "age");
        if above[1] > TOP || age >= 5 {
            return;
        }
        let flower = |age: i32| {
            with_int(
                table,
                table.default_state_of(table.block_of(state)),
                "age",
                age,
            )
        };
        // None: nothing; else the flowers to place, with their age (none: it
        // dies).
        let plan = self.decide(|e| {
            if !e.empty(above) {
                return None;
            }
            let ground = |s: u16| table.in_tag(s, &rules.wild.chorus_ground);
            let below = e.world.get(at(pos, 0));
            let (mut up, mut footed) = (false, false);
            if ground(below) || table.is_air(below) {
                up = true;
            } else if chorus.is_plant(table, below) {
                let mut height = 1;
                for _ in 0..4 {
                    let under = e.world.get(offset(pos, 0, -(height + 1), 0));
                    if !chorus.is_plant(table, under) {
                        footed = ground(under);
                        break;
                    }
                    height += 1;
                }
                up = height < 2 || height <= e.world.next_int(if footed { 5 } else { 4 });
            }
            if up && e.alone(above, None) && e.empty(offset(pos, 0, 2, 0)) {
                return Some(vec![(above, age)]);
            }
            let mut grown = Vec::new();
            if age < 4 {
                let tries = e.world.next_int(4) + i32::from(footed);
                for _ in 0..tries {
                    let d = HORIZONTAL[e.world.next_int(4) as usize];
                    let beside = at(pos, d);
                    // A branch just placed stands in the way of the next.
                    let free = |e: &mut Self, cell: [i32; 3]| {
                        !grown.iter().any(|&(at, _)| at == cell) && e.empty(cell)
                    };
                    if free(e, beside) && free(e, at(beside, 0)) && e.alone(beside, Some(d ^ 1)) {
                        grown.push((beside, age + 1));
                    }
                }
            }
            Some(grown)
        });
        let Some(Some(grown)) = plan else {
            return;
        };
        if grown.is_empty() {
            self.set_block(pos, flower(5), CLIENTS, UPDATE_LIMIT);
            self.report.events.push((pos, CHORUS_DIES, 0));
            return;
        }
        // Growing up sets the stem first, branching out last.
        let upwards = grown[0].0 == above;
        if upwards {
            self.set_stem(pos);
        }
        for (cell, age) in grown {
            self.set_block(cell, flower(age), CLIENTS, UPDATE_LIMIT);
            self.report.events.push((cell, CHORUS_GROWS, 0));
        }
        if !upwards {
            self.set_stem(pos);
        }
    }

    /// The chorus plant at `pos`, connected to what is around it.
    fn set_stem(&mut self, pos: [i32; 3]) {
        let rules = self.rules;
        let stem = self.decide(|e| {
            rules
                .chorus
                .connected(&rules.table, &mut |p| e.world.get(p), pos)
        });
        if let Some(stem) = stem {
            self.set_block(pos, stem, CLIENTS, UPDATE_LIMIT);
        }
    }

    /// `allNeighborsEmpty`: the four sides, but for `ignore`.
    fn alone(&mut self, pos: [i32; 3], ignore: Option<usize>) -> bool {
        HORIZONTAL
            .iter()
            .all(|&d| ignore == Some(d) || self.empty(at(pos, d)))
    }

    /// `EyeblossomBlock.tryChangingState`: at its hour an eyeblossom turns and
    /// tells those of its state around it, the nearer the sooner. A potted one
    /// (`FlowerPotBlock.randomTick`) tells nobody.
    fn turn_blossom(&mut self, pos: [i32; 3], state: u16, open: bool, potted: bool, drawn: bool) {
        if self.here(|a| &a.eyeblossoms, pos).unwrap_or(open) == open {
            return;
        }
        let rules = self.rules;
        let near = if potted {
            Some(Vec::new())
        } else {
            self.decide(|e| {
                e.charge(SCAN);
                box_cells(offset(pos, -3, -2, -3), offset(pos, 3, 2, 3))
                    .into_iter()
                    .filter(|&cell| {
                        cell != pos
                            && (BOTTOM..=TOP).contains(&cell[1])
                            && e.world.get(cell) == state
                    })
                    .collect::<Vec<_>>()
            })
        };
        let Some(near) = near else {
            return;
        };
        let turned = rules.wild.blossoms[usize::from(open) + if potted { 2 } else { 0 }];
        self.set_block(pos, turned, ALL, UPDATE_LIMIT);
        // `spawnTransformParticle`: a trail up from its middle.
        let lifetime = 0.5 + self.world.next_double();
        let velocity = [
            self.world.next_double() - 0.5,
            self.world.next_double() + 1.0,
            self.world.next_double() - 0.5,
        ];
        self.report.trails.push(Trail {
            pos,
            velocity,
            lifetime,
            open: !open,
        });
        let block = rules.table.block_of(state);
        for cell in near {
            // The turn's own updates may have changed it.
            if self.world.get(cell) != state {
                continue;
            }
            let [dx, dy, dz] = [0, 1, 2].map(|i| (cell[i] - pos[i]) as f64);
            let distance = (dx * dx + dy * dy + dz * dz).sqrt();
            let (low, high) = ((distance * 5.0) as i32, (distance * 10.0) as i32);
            let delay = low + self.world.next_int(high - low + 1);
            self.world.schedule_block_tick(cell, block, delay);
        }
        let name = match (open, drawn) {
            (false, true) => "minecraft:block.eyeblossom.open_long",
            (false, false) => "minecraft:block.eyeblossom.open",
            (true, true) => "minecraft:block.eyeblossom.close_long",
            (true, false) => "minecraft:block.eyeblossom.close",
        };
        self.play(pos, name, 1.0);
    }

    /// `SpongeBlock.tryAbsorbWater`: water up to six cells away, at most 64 of
    /// them, goes; the sponge that took any is wet.
    fn absorb(&mut self, pos: [i32; 3]) {
        if self.rules.fluids.is_none() {
            return;
        }
        let mut queue = VecDeque::from([(pos, 0)]);
        let mut seen = HashSet::new();
        let mut count = 0;
        while let Some((cell, depth)) = queue.pop_front() {
            if !seen.insert(cell) || (cell != pos && !self.soak(cell)) {
                continue;
            }
            count += 1;
            if count > 64 {
                break;
            }
            if depth < 6 {
                queue.extend((0..6).map(|d| (at(cell, d), depth + 1)));
            }
        }
        self.charge(count);
        if count > 1 {
            let wet = self.rules.wild.wet_sponge;
            self.set_block(pos, wet, CLIENTS, UPDATE_LIMIT);
            self.play(pos, "minecraft:block.sponge.absorb", 1.0);
        }
    }

    /// Take the water in one cell; whether there was any to take.
    fn soak(&mut self, pos: [i32; 3]) -> bool {
        if !self.world.owns(pos) {
            return false;
        }
        let state = self.world.get(pos);
        let rules = self.rules;
        let table = rules.table.as_ref();
        if !matches!(table.fluid(state), FLUID_WATER | FLUID_FLOWING_WATER) {
            return false;
        }
        if self.pickup(pos).is_some() {
            return true;
        }
        if !table.flag(state, LIQUID_BLOCK) {
            if !table.in_tag(state, &rules.wild.water_plants) {
                return false;
            }
            self.drop_resources(pos, state);
        }
        self.set_block(pos, rules.wild.air, ALL, UPDATE_LIMIT);
        true
    }
}

impl Wild {
    /// A door by its class: trapdoors and stairs have halves too.
    fn is_door(&self, table: &BlockTable, state: u16) -> bool {
        table.flag2(state, crate::worldgen::blocks::DOOR)
    }
}

/// The highest and lowest block of the world (`getMaxY`, `getMinY`).
const TOP: i32 = 319;
const BOTTOM: i32 = -64;

/// The trail of an eyeblossom that turned (`TrailParticleOption`): from the
/// cell's middle, `lifetime` seconds at `velocity`; whether it opened.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Trail {
    pub pos: [i32; 3],
    pub velocity: [f64; 3],
    pub lifetime: f64,
    pub open: bool,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_box_is_scanned_chunk_section_by_chunk_section() {
        let cells = box_cells([15, 15, 0], [16, 16, 1]);
        assert_eq!(cells.len(), 8);
        // The west chunk's lower section, then its upper, then the east chunk.
        assert_eq!(cells[0], [15, 15, 0]);
        assert_eq!(cells[1], [15, 15, 1]);
        assert_eq!(cells[2], [15, 16, 0]);
        assert_eq!(cells[4], [16, 15, 0]);
        // Within one section along x first, then z, then y.
        let cells = box_cells([0, 0, 0], [1, 1, 1]);
        assert_eq!(cells[..3], [[0, 0, 0], [1, 0, 0], [0, 0, 1]]);
    }
}
