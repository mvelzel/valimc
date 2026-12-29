//! The live side of the block-update engine (VMC-077m): one run over the
//! stores of a group's sections (VMC-077j), after a batch of block changes in
//! one of them, at its due ticks, or for a player's bucket or a generated
//! chunk's post-processing. Writes go to an overlay the group commits, each
//! section its own cells; ticks, destroyed blocks, level events and stops at
//! the group's edge are returned beside it.

use std::collections::{HashMap, HashSet};

use super::components::{EntityBox, Used};
use super::fluid::{Emptied, Options};
use super::growth::GROW_TREE;
use super::piston::Event;
use super::steps::{Step, Touched};
use super::updater::{ALL, CLIENTS, Engine, KNOWN_SHAPE, Report, UPDATE_LIMIT, World};
use super::weather::Level;
use super::{BlockAccess, Rules};
use crate::BlockAt;
use crate::column::{ColumnStore, HEIGHT, MIN_Y};
use crate::hash::{CellMap, CellSet};
use crate::piston::Moving;
use crate::random_tick::{OWNER, RULES, RandomTicks};
use crate::section::Storage;
use crate::worldgen::blocks::{BlockTable, Heightmap};
use crate::worldgen::random::Random;
use crate::worldgen::sculk::Cursor;

/// One in how many ticks a chunk's thunder strikes, and one in how many draws
/// its precipitation falls (`ServerLevel.tickThunder`, `tickChunk`).
const THUNDER: i32 = 100_000;
const PRECIPITATES: i32 = 48;

/// A block change the owner already made: the position and its old state.
pub type Change = ([i32; 3], u16);

/// What one run decided.
#[derive(Debug, Default)]
pub struct Outcome {
    /// Cells whose state the run changed, with their final state, in the
    /// order they first changed.
    pub changes: Vec<BlockAt>,
    /// Block ticks scheduled: position, block, delay, `TickPriority`.
    pub block_ticks: Vec<([i32; 3], u16, i32, i32)>,
    /// Fluid ticks scheduled: position, fluid, delay.
    pub fluid_ticks: Vec<([i32; 3], u8, i32)>,
    /// Per action, its result: a bucket's `Emptied` (0 failed, 1 placed, 2
    /// evaporated), a pickup's item index + 1 (0: none), a post-processing
    /// mark's 1 (done) or 0 (it read past the owner: keep it), a use's 1
    /// (used) or 0 (passed on), a random tick's or bone meal's `growth`
    /// result, a transform's entry index + 1 (0: none applied), a trample's
    /// 1 (trampled) or 0, a dousing's 1 (it changed) or 0, a signal, a sensor's, shrieker's or catalyst's 1 (it
    /// reacted) or 0, a spread's charges left; 0 for the others.
    pub results: Vec<i32>,
    /// The redstone torches' recent toggles after the run.
    pub toggles: Vec<([i32; 3], i64)>,
    /// Comparators' outputs the run changed (VMC-048a), in the order they
    /// first changed: the new output, or `None` for a comparator gone.
    pub outputs: Vec<([i32; 3], Option<i32>)>,
    /// Moving pistons' block entities the run changed (VMC-048b), in the
    /// order they first changed: the new one, or `None` for one gone.
    pub pistons: Vec<([i32; 3], Option<Moving>)>,
    /// The pending block events after the run: the input's and those it
    /// raised, less those it ran.
    pub events: Vec<Event>,
    /// Changed cells no write told clients of (VMC-048b: a moving piston's
    /// cells, which a client's own piston makes).
    pub hidden: Vec<[i32; 3]>,
    /// The random phase's draws the owner ticks itself (`RandomPhase`):
    /// position and state.
    pub drawn: Vec<BlockAt>,
    /// The random phase's growing plants whose tick grows what the generator
    /// grows (a sapling's tree, `GROW_TREE`).
    pub grown: Vec<[i32; 3]>,
    /// The columns lightning struck in (VMC-039d, `ServerLevel.tickThunder`),
    /// each with the level random's state after its roll: the owner finds the
    /// target and goes on drawing from there.
    pub strikes: Vec<Strike>,
    /// The charges left of each `Spread`, in order; its result counts its own.
    pub cursors: Vec<Cursor>,
    pub report: Report,
}

impl Outcome {
    /// Whether the run did nothing its owner takes anything from (its counts
    /// and the torches' toggles aside).
    pub fn nothing(&self) -> bool {
        let Outcome {
            changes,
            block_ticks,
            fluid_ticks,
            results: _,
            toggles: _,
            outputs,
            pistons,
            events,
            hidden,
            drawn,
            grown,
            strikes,
            cursors,
            report,
        } = self;
        let Report {
            destroyed,
            stopped: _,
            skipped: _,
            updates: _,
            over_budget: _,
            events: told,
            sounds,
            block_events,
            golems,
            primed,
            dispensed,
            signals,
            raised,
            fallen,
            trails,
            executed,
            pushes,
            sent: _,
        } = report;
        let empty = [
            changes.is_empty(),
            block_ticks.is_empty(),
            fluid_ticks.is_empty(),
            outputs.is_empty(),
            pistons.is_empty(),
            events.is_empty(),
            hidden.is_empty(),
            drawn.is_empty(),
            grown.is_empty(),
            strikes.is_empty(),
            cursors.is_empty(),
            destroyed.is_empty(),
            told.is_empty(),
            sounds.is_empty(),
            block_events.is_empty(),
            golems.is_empty(),
            primed.is_empty(),
            dispensed.is_empty(),
            signals.is_empty(),
            raised.is_empty(),
            fallen.is_empty(),
            trails.is_empty(),
            executed.is_empty(),
            pushes.is_empty(),
        ];
        empty.iter().all(|&e| e)
    }
}

/// A thunder roll that struck: its column and the level random's state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Strike {
    pub x: i32,
    pub z: i32,
    pub random: u64,
}

/// The tick's random ticks in a run (VMC-081g1, `ServerLevel.tickChunk`),
/// after its due block and fluid ticks: `per_section` draws in each section
/// with randomly ticking cells of the own section's chunks in `mask` (bit
/// `z * 8 + x` of the region chunk), chunk by chunk in bit order, sections
/// bottom first. A draw reads the cell as the run left it so far; lava and
/// growing plants tick here, the owner's states come back in
/// `Outcome::drawn`.
#[derive(Clone, Copy, Debug, Default)]
pub struct RandomPhase {
    pub per_section: u32,
    pub mask: u64,
}

/// What a run does besides updates and ticks.
#[derive(Clone, Copy, Debug)]
pub enum Action {
    /// `BucketItem.emptyContents` of a bucket of fluid `kind` (a source) at
    /// `pos`, then at `retry` (the clicked face's neighbour), sneaking or not.
    Empty {
        pos: [i32; 3],
        kind: u8,
        retry: Option<[i32; 3]>,
        secondary: bool,
    },
    /// `BucketPickup.pickupBlock` at `pos`.
    Pickup {
        pos: [i32; 3],
    },
    /// A generated chunk's post-processing mark.
    PostProcess {
        pos: [i32; 3],
    },
    /// A random tick of a lava cell or a growing plant (VMC-039a); `fire`: a
    /// player is near enough for lava's fire to spread; `rain`: it rains at
    /// the cell above (farmland).
    RandomTick {
        pos: [i32; 3],
        rain: bool,
    },
    /// Bone meal used on the block at `pos` (VMC-039a), clicked on face
    /// `face` (`STEP` index, none for a dispenser's), `corals` whether the
    /// biome beside that face grows corals from it (VMC-039b).
    BoneMeal {
        pos: [i32; 3],
        face: Option<usize>,
        corals: bool,
    },
    /// A tool's block transformer `tool` used on `pos` from face `face`
    /// (VMC-039a).
    Transform {
        pos: [i32; 3],
        tool: usize,
        face: usize,
    },
    /// What an enchantment does with the block at `pos` (`transform::Placers`).
    Enchant {
        pos: [i32; 3],
        placer: usize,
    },
    /// An entity trampling the farmland at `pos` (VMC-039a).
    Trample {
        pos: [i32; 3],
    },
    /// Someone who may crack brittle ice stepping on it (`BrittleIceBlock.stepOn`).
    Crack {
        pos: [i32; 3],
    },
    /// A burning body going out in the powder snow (which breaks where
    /// `melts`) or cauldron at `pos` (VMC-005f).
    Douse {
        pos: [i32; 3],
        melts: bool,
    },
    /// Berries picked at `pos` (VMC-039b).
    Harvest {
        pos: [i32; 3],
    },
    /// The signal of the block at `pos` towards the one at its side opposite
    /// `side` (`Level.getSignal`), which a calibrated sensor reads behind it.
    Signal {
        pos: [i32; 3],
        side: usize,
    },
    /// A vibration of `frequency` reaching a sensor (VMC-051e): it clicks and
    /// gives `power`.
    Sense {
        pos: [i32; 3],
        power: u8,
        frequency: u8,
    },
    /// A shrieker shrieking (VMC-051e).
    Shriek {
        pos: [i32; 3],
    },
    /// A catalyst blooming as something dies near it (VMC-051e).
    Bloom {
        pos: [i32; 3],
    },
    /// A charge of the next `Spread`'s catalyst.
    Cursor(Cursor),
    /// The tick of the catalyst at `pos`, whose charges the `Cursor`s before
    /// it are.
    Spread {
        pos: [i32; 3],
    },
    /// Shears used on `pos` by a player facing `facing` (`STEP` index) from
    /// the click (VMC-039c).
    Shear {
        pos: [i32; 3],
        facing: usize,
    },
    /// A player's use of the block at `pos` (`useWithoutItem`, VMC-047a),
    /// facing horizontal direction `facing`, allowed to build or not.
    Use {
        pos: [i32; 3],
        facing: usize,
        may_build: bool,
    },
    /// A player's punch of the block at `pos` (`attack`, VMC-005e).
    Punch {
        pos: [i32; 3],
    },
    /// A bell rung at `pos` from face `face` (`STEP` index; none: its
    /// facing) by a player's proper hit or a projectile's (VMC-044e5).
    Ring {
        pos: [i32; 3],
        face: Option<usize>,
    },
    /// A lightning bolt's fire at `pos`, and its strike on the block there
    /// (`Engine::spark`, `Engine::conduct`, VMC-039d).
    Spark {
        pos: [i32; 3],
    },
    Conduct {
        pos: [i32; 3],
    },
    /// Fire set at `pos`, or what is there lit (`Engine::ignite`, VMC-031c).
    Ignite {
        pos: [i32; 3],
    },
    /// The run's entities' contacts with the plates, buttons and tripwire
    /// they touch (`entityInside`).
    Contacts,
    /// A daylight detector's update.
    Daylight {
        pos: [i32; 3],
    },
    /// A lectern's page turned.
    Page {
        pos: [i32; 3],
    },
    /// A projectile's hit on a target block, of `power`, an arrow's or not.
    Hit {
        pos: [i32; 3],
        power: i32,
        arrow: bool,
    },
    /// A player placed the tripwire hook, diode or wither skull at `pos` (`setPlacedBy`).
    Placed {
        pos: [i32; 3],
    },
    /// The block entity at `pos` changed (`setChanged`: a container's
    /// contents), which comparators reading it hear.
    OutputChanged {
        pos: [i32; 3],
        /// It is an item frame in the cell (VMC-051c1).
        frame: bool,
    },
    /// The trapped chest at `pos` has another count of viewers.
    Opened {
        pos: [i32; 3],
    },
    /// The creaking heart at `pos` looks at its block, `held` while it has a
    /// creaking (VMC-043m4).
    Heart {
        pos: [i32; 3],
        held: bool,
    },
    /// The creaking heart at `pos` lets a clump of resin out.
    Resin {
        pos: [i32; 3],
    },
    /// A wind charge's burst reaches the block at `pos`.
    Gust {
        pos: [i32; 3],
    },
    /// A player with shears is breaking the tripwire at `pos`.
    Disarm {
        pos: [i32; 3],
    },
    /// A mob eats the block at `pos` while it still holds `from`
    /// (VMC-043c): it becomes `to` (`Level.setBlock(.., 2)`, a grazed
    /// grass block's dirt, a raided carrot's younger stage), or with no
    /// `to` it is destroyed without drops (`destroyBlock(pos, false)`);
    /// `event` is the block-break event's data shown first, if any. With
    /// `updates` the change updates its neighbours (`setBlockAndUpdate`, an
    /// enderman's), and with `survives` only a state that survives there is
    /// set (an enderman putting down its block, VMC-043b5). Flags are
    /// updates=1, survives=2, destroy with drops=4 (the End podium), and
    /// unobstructed by a living body=8 (Frost Walker's ice, VMC-037q), and
    /// completing a golem=16 (a dispenser's pumpkin, VMC-043m1), where a
    /// skull may complete a wither=32 (a dispenser's, VMC-045b2b).
    Edit {
        pos: [i32; 3],
        from: u16,
        to: Option<u16>,
        event: Option<i32>,
        flags: u8,
    },
    /// The moving piston's block entity at `pos` ticks (VMC-048b).
    Moving {
        pos: [i32; 3],
    },
    /// A command sets a block (`steps.rs`).
    Step(Step),
    /// The neighbours of a cell the run's steps changed, or (`always`) of
    /// any, hear of it.
    Settle {
        pos: [i32; 3],
        always: bool,
    },
}

/// One run's input.
#[derive(Clone, Copy, Debug, Default)]
pub struct Input<'a> {
    /// Cells the owner changed, with their old states.
    pub changes: &'a [Change],
    pub actions: &'a [Action],
    /// Due block ticks: position and the state they were scheduled for.
    pub ticks: &'a [([i32; 3], u16)],
    /// Due fluid ticks: position and fluid.
    pub fluid_ticks: &'a [([i32; 3], u8)],
    pub options: Options,
    /// The weather, players and difficulty around the run (VMC-031c).
    pub level: Option<&'a Level>,
    /// The owner's pending block ticks the run may ask about (position,
    /// block), beside those it schedules.
    pub pending: &'a [([i32; 3], u16)],
    /// The entities redstone's contacts and checks see.
    pub entities: &'a [EntityBox],
    /// The game time, and the torches' recent toggles.
    pub time: i64,
    pub toggles: &'a [([i32; 3], i64)],
    /// One sky light for every cell instead of the stores' (parity scenes,
    /// whose stores hold no light).
    pub sky: Option<i32>,
    /// The comparators' outputs (their block entities') the run may read,
    /// how many have each trapped chest open,
    /// and the analog signals of the owner's block entities (containers).
    pub outputs: &'a [([i32; 3], i32)],
    pub containers: &'a [([i32; 3], i32)],
    /// The item frames a comparator may read, one for each cell and facing:
    /// cell, facing and output (VMC-051c1).
    pub frames: &'a [([i32; 3], u8, u8)],
    /// The owner's pending block events (VMC-048b), and whether this run
    /// runs them (the tick's block event phase), after the rest.
    pub events: &'a [Event],
    pub run_events: bool,
    /// Whether the run is in the tick's first part (`isHandlingTick`).
    pub handling_tick: bool,
    /// The first tick order a block entity made by the run takes.
    pub order: i64,
    /// The world border (min x, min z, max x, max z) and the level's lowest
    /// and highest block y, which pistons cannot push past.
    pub border: Option<[f64; 4]>,
    pub build: Option<(i32, i32)>,
}

struct Live<'s> {
    /// The section the run starts in, then the group's other sections.
    stores: &'s [&'s ColumnStore],
    /// Chunks of those sections not generated yet: like a neighbour group's,
    /// not held.
    absent: &'s CellSet<(i32, i32)>,
    air: u16,
    overlay: CellMap<[i32; 3], u16>,
    order: Vec<[i32; 3]>,
    block_ticks: Vec<([i32; 3], u16, i32, i32)>,
    fluid_ticks: Vec<([i32; 3], u8, i32)>,
    /// Comparators' outputs: the owner's, then the run's.
    outputs: CellMap<[i32; 3], i32>,
    written_outputs: CellMap<[i32; 3], Option<i32>>,
    output_order: Vec<[i32; 3]>,
    containers: &'s [([i32; 3], i32)],
    /// Those the run changed (a sensor's frequency).
    signals: Vec<([i32; 3], i32)>,
    frames: &'s [([i32; 3], u8, u8)],
    /// The run's due fluid ticks while they still wait for the fluid phase:
    /// a tick scheduled meanwhile for one of them is dropped, as vanilla's
    /// fluid `LevelTicks` still holds it then.
    held: HashSet<([i32; 3], u8)>,
    pending: &'s [([i32; 3], u16)],
    sky: Option<i32>,
    /// MOTION_BLOCKING heights read so far, kept up to date by the writes.
    heights: CellMap<(i32, i32), i32>,
    crossed: bool,
    random: &'s mut Random,
    /// Moving pistons' block entities the run wrote (VMC-048b).
    moving: CellMap<[i32; 3], Option<Moving>>,
    moving_order: Vec<[i32; 3]>,
    next_order: i64,
}

impl Live<'_> {
    fn base_moving(&self, pos: [i32; 3]) -> Option<Moving> {
        self.store((pos[0] >> 4, pos[2] >> 4))
            .and_then(|store| store.piston(pos))
    }

    /// The store holding chunk `chunk`.
    fn store(&self, chunk: (i32, i32)) -> Option<&ColumnStore> {
        self.stores.iter().copied().find(|store| {
            let (min, size) = (store.chunk_min, store.chunk_size);
            (min.0..min.0 + size).contains(&chunk.0) && (min.1..min.1 + size).contains(&chunk.1)
        })
    }

    fn base(&self, pos: [i32; 3]) -> u16 {
        self.store((pos[0] >> 4, pos[2] >> 4))
            .and_then(|store| store.get(pos[0], pos[1], pos[2]).ok())
            .unwrap_or(self.air)
    }
}

impl BlockAccess for Live<'_> {
    fn get(&mut self, pos: [i32; 3]) -> u16 {
        if !self.owns(pos) {
            self.crossed = true;
            return self.air;
        }
        match self.overlay.get(&pos) {
            Some(&state) => state,
            None => self.base(pos),
        }
    }

    fn schedule_block_tick(&mut self, pos: [i32; 3], block: u16, delay: i32) {
        self.block_ticks.push((pos, block, delay, 0));
    }

    fn schedule_block_tick_priority(
        &mut self,
        pos: [i32; 3],
        block: u16,
        delay: i32,
        priority: i32,
    ) {
        self.block_ticks.push((pos, block, delay, priority));
    }

    fn comparator_output(&mut self, pos: [i32; 3]) -> i32 {
        match self.written_outputs.get(&pos) {
            Some(output) => output.unwrap_or(0),
            None => self.outputs.get(&pos).copied().unwrap_or(0),
        }
    }

    fn schedule_fluid_tick(&mut self, pos: [i32; 3], fluid: u8, delay: i32) {
        let fluid = super::fluid::registry_id(fluid);
        if self.held.contains(&(pos, fluid)) {
            return;
        }
        self.fluid_ticks.push((pos, fluid, delay));
    }

    /// Ticks this run scheduled, and those of the owner's it was given.
    fn has_block_tick(&mut self, pos: [i32; 3], block: u16) -> bool {
        self.pending.contains(&(pos, block))
            || self
                .block_ticks
                .iter()
                .any(|&(p, b, _, _)| p == pos && b == block)
    }

    /// The level random's (a legacy random, as `RandomSource.create`'s).
    fn next_int(&mut self, bound: i32) -> i32 {
        self.random.next_int_bounded(bound)
    }

    fn next_float(&mut self) -> f32 {
        self.random.next_float()
    }

    fn next_double(&mut self) -> f64 {
        self.random.next_double()
    }

    fn next_long(&mut self) -> i64 {
        self.random.next_long()
    }

    fn next_bool(&mut self) -> bool {
        self.random.next_bool()
    }

    fn brightness(&mut self, pos: [i32; 3]) -> i32 {
        self.sky_light(pos).max(World::block_light(self, pos))
    }

    fn moving_at(&mut self, pos: [i32; 3]) -> Option<Moving> {
        if !self.owns(pos) {
            return None;
        }
        World::moving(self, pos)
    }
}

impl World for Live<'_> {
    fn random(&mut self) -> &mut Random {
        self.random
    }

    /// The group's edge, in one place: its sections' chunks that are
    /// generated, within the build height.
    fn owns(&self, pos: [i32; 3]) -> bool {
        let chunk = (pos[0] >> 4, pos[2] >> 4);
        (MIN_Y..MIN_Y + HEIGHT as i32).contains(&pos[1])
            && self.store(chunk).is_some()
            && !self.absent.contains(&chunk)
    }

    fn set(&mut self, pos: [i32; 3], state: u16) {
        if self.overlay.insert(pos, state).is_none() {
            self.order.push(pos);
        }
        // A write at or above a height read before moves it (`Heightmap.update`).
        if !self.heights.is_empty() {
            let column = (pos[0], pos[2]);
            if self.heights.get(&column).is_some_and(|&h| pos[1] >= h - 1) {
                self.heights.remove(&column);
            }
        }
    }

    fn begin(&mut self) -> usize {
        self.crossed = false;
        self.block_ticks.len() << 32 | self.fluid_ticks.len()
    }

    fn crossed(&mut self, mark: usize) -> bool {
        if self.crossed {
            self.block_ticks.truncate(mark >> 32);
            self.fluid_ticks.truncate(mark & 0xffff_ffff);
        }
        self.crossed
    }

    fn sky_light(&mut self, pos: [i32; 3]) -> i32 {
        if let Some(sky) = self.sky {
            return sky;
        }
        // Above the build height is open sky.
        if pos[1] >= MIN_Y + HEIGHT as i32 {
            return 15;
        }
        self.store((pos[0] >> 4, pos[2] >> 4))
            .and_then(|store| store.light_at(pos[0], pos[1], pos[2]))
            .map_or(0, |(sky, _)| sky as i32)
    }

    fn block_light(&mut self, pos: [i32; 3]) -> i32 {
        if self.sky.is_some() {
            return 0;
        }
        self.store((pos[0] >> 4, pos[2] >> 4))
            .and_then(|store| store.light_at(pos[0], pos[1], pos[2]))
            .map_or(0, |(_, block)| block as i32)
    }

    fn set_comparator_output(&mut self, pos: [i32; 3], output: Option<i32>) {
        if self.written_outputs.insert(pos, output).is_none() {
            self.output_order.push(pos);
        }
    }

    fn container_signal(&mut self, pos: [i32; 3]) -> i32 {
        self.signals
            .iter()
            .rev()
            .chain(self.containers)
            .find(|&&(p, _)| p == pos)
            .map_or(0, |&(_, signal)| signal)
    }

    fn set_container_signal(&mut self, pos: [i32; 3], signal: i32) {
        self.signals.push((pos, signal));
    }

    fn frame_output(&mut self, pos: [i32; 3], facing: usize) -> Option<i32> {
        self.frames
            .iter()
            .find(|&&(p, f, _)| p == pos && f as usize == facing)
            .map(|&(_, _, output)| output as i32)
    }

    fn moving(&mut self, pos: [i32; 3]) -> Option<Moving> {
        match self.moving.get(&pos) {
            Some(written) => *written,
            None => self.base_moving(pos),
        }
    }

    fn biome(&self, pos: [i32; 3], default: u16) -> Option<u16> {
        self.store((pos[0] >> 4, pos[2] >> 4))?
            .biome((pos[0], pos[1], pos[2]), default)
    }

    fn motion_blocking(&mut self, x: i32, z: i32, table: &BlockTable) -> i32 {
        if let Some(&height) = self.heights.get(&(x, z)) {
            return height;
        }
        let blocks = |state: u16| table.heightmap(state, Heightmap::MotionBlocking);
        let Some(store) = self.store((x >> 4, z >> 4)) else {
            return MIN_Y;
        };
        // The run's highest write of the column that blocks, or uncovers what
        // is below it; under it the stores' cells, less the run's writes.
        let written = self.order.iter().filter(|p| p[0] == x && p[2] == z);
        let mut written: Vec<(i32, bool)> =
            written.map(|p| (p[1], blocks(self.overlay[p]))).collect();
        written.sort_unstable();
        let sections = store.chunk_sections((x >> 4, z >> 4));
        let mut top = MIN_Y;
        'sections: for (s, storage) in sections.iter().enumerate().rev() {
            if matches!(&**storage, Storage::Single(state) if !blocks(*state)) {
                continue;
            }
            for y in (0..16usize).rev() {
                let at = MIN_Y + (s * 16 + y) as i32;
                if written.iter().any(|&(w, _)| w == at) {
                    continue;
                }
                let cell = crate::section::index((x & 15) as usize, y, (z & 15) as usize);
                if blocks(storage.get(cell)) {
                    top = at + 1;
                    break 'sections;
                }
            }
        }
        let ours = written.iter().rev().find(|(_, b)| *b).map(|(y, _)| y + 1);
        let height = top.max(ours.unwrap_or(MIN_Y));
        self.heights.insert((x, z), height);
        height
    }

    fn set_moving(&mut self, pos: [i32; 3], moving: Option<Moving>) {
        if self.moving.insert(pos, moving).is_none() {
            self.moving_order.push(pos);
        }
    }

    fn next_order(&mut self) -> i64 {
        self.next_order += 1;
        self.next_order - 1
    }
}

/// Run the updates the owner's `changes` start (as `Level.setBlock` with
/// `UPDATE_ALL` does), its actions, then the dependent blocks' due ticks and
/// the due fluid ticks, over `stores` (the section's, then its group's
/// others), drawing from `random`, within `budget` updates if given (`None`
/// past it, nothing to commit).
pub fn run(
    rules: &Rules,
    stores: &[&ColumnStore],
    absent: &CellSet<(i32, i32)>,
    input: &Input,
    random: &mut Random,
    budget: Option<u64>,
) -> Result<Option<Outcome>, String> {
    run_ticking(rules, stores, absent, input, random, budget, None)
}

/// `run` with the tick's random phase (`RandomPhase`) over the own
/// section's (`stores[0]`) random tick state `ticks`, after the fluid ticks
/// and before the block events. A run past its budget leaves the generator
/// where it was.
pub fn run_ticking(
    rules: &Rules,
    stores: &[&ColumnStore],
    absent: &CellSet<(i32, i32)>,
    input: &Input,
    random: &mut Random,
    budget: Option<u64>,
    phase: Option<(&RandomPhase, &mut RandomTicks)>,
) -> Result<Option<Outcome>, String> {
    let world = Live {
        stores,
        absent,
        air: rules.table.default_state("air")?,
        overlay: CellMap::default(),
        order: Vec::new(),
        block_ticks: Vec::new(),
        fluid_ticks: Vec::new(),
        outputs: input.outputs.iter().copied().collect(),
        written_outputs: CellMap::default(),
        output_order: Vec::new(),
        containers: input.containers,
        signals: Vec::new(),
        frames: input.frames,
        held: input.fluid_ticks.iter().copied().collect(),
        pending: input.pending,
        sky: input.sky,
        heights: CellMap::default(),
        crossed: false,
        random,
        moving: CellMap::default(),
        moving_order: Vec::new(),
        next_order: input.order,
    };
    let mut engine = Engine::new(rules, world)
        .with_budget(budget.unwrap_or(u64::MAX))
        .with_options(input.options);
    if let Some(level) = input.level {
        engine.max_chained = level.max_chained.unwrap_or(u64::MAX);
        engine.level = level.clone();
    }
    engine.redstone.time = input.time;
    engine.redstone.toggles = input.toggles.to_vec();
    engine.redstone.entities = input.entities.to_vec();
    engine.redstone.tnt_explodes = input.options.tnt_explodes;
    engine.pistons.events = input.events.iter().copied().collect();
    engine.pistons.handling_tick = input.handling_tick;
    if let Some(border) = input.border {
        engine.pistons.border = border;
    }
    if let Some((min_y, max_y)) = input.build {
        engine.pistons.min_y = min_y;
        engine.pistons.max_y = max_y;
    }
    let flags = if input.options.known_shapes {
        CLIENTS | KNOWN_SHAPE
    } else {
        ALL
    };
    for &(pos, old) in input.changes {
        engine.changed(pos, old, flags, UPDATE_LIMIT);
    }
    let fluids = rules.fluids.is_some();
    let mut results = Vec::with_capacity(input.actions.len());
    let (mut cursors, mut cursors_left) = (Vec::new(), Vec::new());
    let mut touched = Touched::default();
    for action in input.actions {
        results.push(match *action {
            Action::Use {
                pos,
                facing,
                may_build,
            } => i32::from(engine.use_block(pos, facing, may_build) == Used::Used),
            Action::Punch { pos } => i32::from(engine.punch(pos)),
            Action::Contacts => {
                engine.contacts();
                0
            }
            Action::Ignite { pos } => engine.ignite(pos),
            Action::Spark { pos } => engine.spark(pos),
            Action::Conduct { pos } => engine.conduct(pos),
            Action::Ring { pos, face } => i32::from(engine.ring_bell(pos, face)),
            Action::Daylight { pos } => {
                engine.daylight_tick(pos);
                0
            }
            Action::Page { pos } => {
                engine.page_turned(pos);
                0
            }
            Action::Hit { pos, power, arrow } => {
                engine.target_hit(pos, power, arrow);
                0
            }
            Action::Placed { pos } => {
                engine.placed_by(pos);
                0
            }
            Action::OutputChanged { pos, frame } => {
                engine.output_changed(pos, frame);
                0
            }
            Action::Opened { pos } => {
                engine.opened(pos);
                0
            }
            Action::Heart { pos, held } => engine.heart(pos, held),
            Action::Resin { pos } => i32::from(engine.resin(pos)),
            Action::Gust { pos } => i32::from(engine.gust(pos)),
            Action::Disarm { pos } => {
                engine.disarm(pos);
                0
            }
            Action::BoneMeal { pos, face, corals } => engine.bone_meal(pos, face, corals),
            Action::Moving { pos } => {
                engine.moving_tick(pos);
                0
            }
            Action::Transform { pos, tool, face } => engine.transform(pos, tool, face),
            Action::Enchant { pos, placer } => engine.enchant(pos, placer).into(),
            Action::Trample { pos } => engine.trample(pos),
            Action::Crack { pos } => i32::from(engine.crack_ice(pos)),
            Action::Douse { pos, melts } => engine.douse(pos, melts),
            Action::Harvest { pos } => engine.harvest(pos),
            Action::Edit { pos, flags, .. } if flags & 16 != 0 && !engine.golem_base(pos) => 0,
            Action::Edit { pos, flags, .. } if flags & 32 != 0 && !engine.wither_base(pos) => 0,
            Action::Edit {
                pos,
                from,
                to,
                event,
                flags,
            } => {
                let edited = engine.mob_edit(pos, from, to, event, flags);
                if flags & 32 != 0 && edited != 0 {
                    engine.skull_placed(pos);
                }
                edited
            }
            Action::Step(ref step) => i32::from(engine.step(step, &mut touched)),
            Action::Settle { pos, always } => i32::from(engine.settle(pos, always, &touched)),
            Action::Shear { pos, facing } => engine.shear(pos, facing),
            Action::Signal { pos, side } => engine.signal_at(pos, side),
            Action::Sense {
                pos,
                power,
                frequency,
            } => i32::from(engine.sense(pos, power, frequency)),
            Action::Shriek { pos } => i32::from(engine.shriek(pos)),
            Action::Bloom { pos } => i32::from(engine.bloom(pos)),
            Action::Spread { pos } => {
                let left = engine.spread_sculk(pos, std::mem::take(&mut cursors));
                cursors_left.extend_from_slice(&left);
                left.len() as i32
            }
            Action::Cursor(cursor) => {
                cursors.push(cursor);
                0
            }
            // Bone meal grows some of these, their own ticks spread or decay.
            Action::RandomTick { pos, .. } if engine.wild_random_tick(pos) => 0,
            Action::RandomTick { pos, rain } if engine.growing(pos) => {
                engine.growth_random_tick(pos, rain)
            }
            Action::RandomTick { pos, .. } if engine.melt_random_tick(pos) => 0,
            _ if !fluids => 0,
            Action::Empty {
                pos,
                kind,
                retry,
                secondary,
            } => {
                match engine.empty_bucket(pos, super::fluid::source_kind(kind), retry, secondary) {
                    Emptied::Failed => 0,
                    Emptied::Placed => 1,
                    Emptied::Evaporated => 2,
                }
            }
            Action::Pickup { pos } => engine.pickup(pos).map_or(0, |item| item as i32 + 1),
            Action::PostProcess { pos } => i32::from(engine.post_process(pos)),
            Action::RandomTick { pos, .. } => {
                engine.lava_random_tick(pos);
                0
            }
        });
    }
    let table = rules.table.as_ref();
    engine.redstone.due = input
        .ticks
        .iter()
        .map(|&(pos, state)| (pos, table.block_of(state)))
        .collect();
    for &(pos, state) in input.ticks {
        engine.tick(pos, state);
    }
    if fluids {
        engine.world.held.clear();
        for &(pos, kind) in input.fluid_ticks {
            engine.fluid_tick(pos, kind);
        }
    }
    let (mut drawn, mut grown, mut strikes) = (Vec::new(), Vec::new(), Vec::new());
    let mut generator = None;
    if let Some((phase, ticks)) = phase.filter(|_| !engine.report.over_budget) {
        generator = Some((ticks.generator(), &mut *ticks));
        let ticks = &mut *generator.as_mut().unwrap().1;
        thunder_phase(&mut engine, phase, ticks, &mut strikes);
        random_phase(&mut engine, phase, ticks, &mut drawn, &mut grown)?;
    }
    if input.run_events {
        engine.run_block_events();
    }
    if engine.report.over_budget {
        if let Some((value, ticks)) = generator {
            ticks.set_generator(value);
        }
        return Ok(None);
    }
    let Engine {
        world,
        report,
        redstone,
        pistons,
        ..
    } = engine;
    let changes = world
        .order
        .iter()
        .map(|&pos| (pos, world.overlay[&pos]))
        .filter(|&(pos, state)| state != world.base(pos))
        .collect();
    let outputs = world
        .output_order
        .iter()
        .map(|&pos| (pos, world.written_outputs[&pos]))
        .filter(|&(pos, output)| output != world.outputs.get(&pos).copied())
        .collect();
    let hidden = changes_hidden(&world, &report.sent);
    let moved = world
        .moving_order
        .iter()
        .map(|&pos| (pos, world.moving[&pos]))
        .filter(|&(pos, moving)| moving != world.base_moving(pos))
        .collect();
    Ok(Some(Outcome {
        changes,
        block_ticks: once(world.block_ticks),
        fluid_ticks: world.fluid_ticks,
        results,
        toggles: redstone.toggles,
        outputs,
        pistons: moved,
        events: pistons.events.into_iter().collect(),
        hidden,
        drawn,
        grown,
        strikes,
        cursors: cursors_left,
        report,
    }))
}

/// The first tick scheduled for each cell and block, which `LevelTicks` keeps.
fn once(mut ticks: Vec<([i32; 3], u16, i32, i32)>) -> Vec<([i32; 3], u16, i32, i32)> {
    if ticks.len() > 1 {
        let mut seen = CellSet::default();
        ticks.retain(|&(pos, block, _, _)| seen.insert((pos, block)));
    }
    ticks
}

/// The chunks of the run's own section in a phase's mask that are generated.
fn phase_chunks(engine: &Engine<Live>, phase: &RandomPhase) -> Vec<(i32, i32)> {
    let store = engine.world.stores[0];
    let (mx, mz) = store.chunk_min;
    let size = store.chunk_size;
    (0..64)
        .filter(|bit| phase.mask >> bit & 1 == 1)
        .map(|bit| (bit & 7, bit >> 3))
        .filter(|&(dx, dz)| dx < size && dz < size)
        .map(|(dx, dz)| (mx + dx, mz + dz))
        .filter(|chunk| !engine.world.absent.contains(chunk))
        .collect()
}

/// `ServerLevel.tickThunder`'s roll in every chunk of the phase, before they
/// tick.
fn thunder_phase(
    engine: &mut Engine<Live>,
    phase: &RandomPhase,
    ticks: &mut RandomTicks,
    strikes: &mut Vec<Strike>,
) {
    if !(engine.level.raining && engine.level.thundering) {
        return;
    }
    for (cx, cz) in phase_chunks(engine, phase) {
        if engine.world.next_int(THUNDER) == 0 {
            let (x, _, z) = ticks.next_position();
            strikes.push(Strike {
                x: cx * 16 + x as i32,
                z: cz * 16 + z as i32,
                random: engine.world.random.legacy_state().unwrap_or(0),
            });
        }
    }
}

/// How the run's writes so far change the counts of randomly ticking cells
/// (`setBlock` would), per local chunk and section.
fn count_deltas(engine: &Engine<Live>, ticks: &RandomTicks) -> HashMap<(usize, usize), i32> {
    let store = engine.world.stores[0];
    let (mx, mz) = store.chunk_min;
    let size = store.chunk_size;
    let mut deltas = HashMap::new();
    for &pos in &engine.world.order {
        let (cx, cz) = (pos[0] >> 4, pos[2] >> 4);
        if !(mx..mx + size).contains(&cx) || !(mz..mz + size).contains(&cz) {
            continue;
        }
        let (old, new) = (engine.world.base(pos), engine.world.overlay[&pos]);
        let delta = i32::from(ticks.ticks(new)) - i32::from(ticks.ticks(old));
        if delta != 0 {
            let (local, _) = store.random_column((cx, cz));
            *deltas
                .entry((local, ((pos[1] - MIN_Y) >> 4) as usize))
                .or_default() += delta;
        }
    }
    deltas
}

/// The random phase of a run (`RandomPhase`), `ServerLevel.tickChunk`: per
/// chunk the precipitation, then its sections' random ticks.
fn random_phase(
    engine: &mut Engine<Live>,
    phase: &RandomPhase,
    ticks: &mut RandomTicks,
    drawn: &mut Vec<BlockAt>,
    grown: &mut Vec<[i32; 3]>,
) -> Result<(), String> {
    if phase.per_section == 0 || phase.mask == 0 {
        return Ok(());
    }
    let store = engine.world.stores[0];
    let farmland = engine.rules.table.block("farmland")?;
    let mut deltas = count_deltas(engine, ticks);
    for chunk in phase_chunks(engine, phase) {
        let written = engine.world.order.len();
        for _ in 0..phase.per_section {
            if engine.world.next_int(PRECIPITATES) == 0 {
                let (x, _, z) = ticks.next_position();
                engine.precipitate(chunk.0 * 16 + x as i32, chunk.1 * 16 + z as i32);
            }
        }
        if engine.world.order.len() > written {
            deltas = count_deltas(engine, ticks);
        }
        let (local, column) = store.random_column(chunk);
        let counts = *ticks.counts(local);
        for (s, &count) in counts.iter().enumerate() {
            let count = i32::from(count) + deltas.get(&(local, s)).copied().unwrap_or(0);
            if count <= 0 {
                continue;
            }
            let storage = &*column.sections[s];
            let y0 = MIN_Y + s as i32 * 16;
            for _ in 0..phase.per_section {
                let (x, y, z) = ticks.next_position();
                let pos = [
                    chunk.0 * 16 + x as i32,
                    y0 + y as i32,
                    chunk.1 * 16 + z as i32,
                ];
                let mut state = storage.get(crate::section::index(x, y, z));
                if !engine.world.overlay.is_empty()
                    && let Some(&written) = engine.world.overlay.get(&pos)
                {
                    state = written;
                }
                match ticks.handled(state) {
                    OWNER => drawn.push((pos, state)),
                    RULES if engine.wild_random_tick(pos) => {}
                    RULES if engine.growth_kind(state).is_some() => {
                        // Only farmland reads the rain above it.
                        let rain = engine.level.raining
                            && engine.rules.table.block_of(state) == farmland
                            && engine.raining_at([pos[0], pos[1] + 1, pos[2]]);
                        if engine.growth_random_tick(pos, rain) == GROW_TREE {
                            grown.push(pos);
                        }
                    }
                    RULES if engine.melt_random_tick(pos) => {}
                    RULES if engine.rules.fluids.is_some() => engine.lava_random_tick(pos),
                    _ => {}
                }
            }
        }
    }
    Ok(())
}

/// The run's changed cells that no write sent to clients.
fn changes_hidden(world: &Live, sent: &CellSet<[i32; 3]>) -> Vec<[i32; 3]> {
    world
        .order
        .iter()
        .copied()
        .filter(|pos| !sent.contains(pos) && world.overlay[pos] != world.base(*pos))
        .collect()
}

/// A click that places a block: the item, where, its inputs by
/// `placement::VARS` (the light and power inputs are `place`'s to fill in)
/// and the seed of the level random a placement draws from.
#[derive(Clone, Copy, Debug)]
pub struct Click {
    pub item: u16,
    pub target: [i32; 3],
    pub values: [u8; 13],
    pub seed: i64,
}

/// What a click's placement writes (`Rules::place`, VMC-029d) over `stores`
/// (as `run`) and the comparators' `outputs`. The light and power inputs come
/// from the target's light and its neighbours' signals. A placement that
/// reads past the group's edge is refused.
pub fn place(
    rules: &Rules,
    stores: &[&ColumnStore],
    absent: &CellSet<(i32, i32)>,
    outputs: &[([i32; 3], i32)],
    click: Click,
) -> Result<Option<Vec<BlockAt>>, String> {
    let Click {
        item,
        target,
        mut values,
        seed,
    } = click;
    let mut random = Random::legacy(seed);
    let mut world = Live {
        stores,
        absent,
        air: rules.table.default_state("air")?,
        overlay: CellMap::default(),
        order: Vec::new(),
        block_ticks: Vec::new(),
        fluid_ticks: Vec::new(),
        outputs: outputs.iter().copied().collect(),
        written_outputs: CellMap::default(),
        output_order: Vec::new(),
        containers: &[],
        signals: Vec::new(),
        frames: &[],
        held: HashSet::new(),
        pending: &[],
        sky: None,
        heights: CellMap::default(),
        crossed: false,
        random: &mut random,
        moving: CellMap::default(),
        moving_order: Vec::new(),
        next_order: 0,
    };
    let (sky, block) = world
        .store((target[0] >> 4, target[2] >> 4))
        .and_then(|store| store.light_at(target[0], target[1], target[2]))
        .unwrap_or((0, 0));
    // `getRawBrightness(pos, 0)` and `canSeeSky` (sky light at its maximum),
    // and `hasNeighborSignal` at the target and above it.
    values[8] = sky.max(block);
    values[9] = u8::from(sky == 15);
    values[10] = u8::from(rules.has_neighbor_signal(&mut world, target));
    values[11] =
        u8::from(rules.has_neighbor_signal(&mut world, [target[0], target[1] + 1, target[2]]));
    let writes = rules.place(&mut world, item, &values, target)?;
    Ok(if world.crossed { None } else { writes })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_group_owns_its_generated_chunks_within_the_build_height() {
        let store = ColumnStore::new((8, -8), 8, Box::new([0; HEIGHT]), 1 << 20);
        let sibling = ColumnStore::new((16, -8), 8, Box::new([7; HEIGHT]), 1 << 20);
        let absent = CellSet::from_iter([(9, -8)]);
        let stores = [&store, &sibling];
        let mut random = Random::legacy(1);
        let mut live = Live {
            stores: &stores,
            absent: &absent,
            air: 0,
            overlay: CellMap::default(),
            order: Vec::new(),
            block_ticks: Vec::new(),
            fluid_ticks: Vec::new(),
            outputs: CellMap::default(),
            written_outputs: CellMap::default(),
            output_order: Vec::new(),
            containers: &[],
            signals: Vec::new(),
            frames: &[],
            held: HashSet::new(),
            pending: &[],
            sky: None,
            heights: CellMap::default(),
            crossed: false,
            random: &mut random,
            moving: CellMap::default(),
            moving_order: Vec::new(),
            next_order: 0,
        };
        assert!(live.owns([128, 64, -128]));
        assert!(live.owns([255, 319, -1]));
        assert!(!live.owns([127, 64, -128]), "west of the region");
        assert!(!live.owns([128, 64, -129]), "north of the region");
        assert!(live.owns([256, 64, -1]), "a sibling section east of it");
        assert_eq!(live.get([256, 64, -1]), 7);
        assert!(!live.owns([384, 64, -1]), "east of the group");
        assert!(!live.owns([128, 320, -128]), "above the build height");
        assert!(!live.owns([144, 64, -128]), "a chunk not generated yet");
        // Reading outside marks the rule call, which then drops what it scheduled.
        let mark = live.begin();
        live.schedule_block_tick([128, 64, -128], 1, 2);
        assert_eq!(live.get([127, 64, -128]), 0);
        assert!(live.crossed(mark));
        assert!(live.block_ticks.is_empty());
    }
}
