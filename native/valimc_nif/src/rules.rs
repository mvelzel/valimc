//! The block rules over the Region resource (VMC-077m): `rules_new` parses
//! them once; `block_updates` runs the updates a batch of block changes in a
//! section starts, its actions (buckets, post-processing marks, VMC-031a),
//! the due ticks of its dependent blocks and its due fluid ticks, reading its
//! store and its group's other sections' (`siblings`, VMC-077j) without
//! changing them (a normal NIF and its dirty twin,
//! `Valimc.Native.dispatch/3`). A cascade's cost is not bounded by its input:
//! on a normal scheduler the run stops after `NORMAL_BUDGET` updates and
//! answers `{:error, :too_large}` for the caller to run it dirty.
//!
//! `changes` and `ticks` are packed `<<x::32, y::32, z::32, state::16>>`
//! records (signed coordinates): a changed cell with its old state, a due tick
//! with its state; `fluid_ticks` `<<x, y, z, fluid::8>>`; `actions`
//! `<<kind::8, x, y, z, value::8, flags::8, rx, ry, rz>>` (kind 0 a bucket
//! emptied, 1 a pickup, 2 a post-processing mark, VMC-047a's 4 a use (value:
//! the player's facing; flags bit 0: it may build), 5 the entities' contacts, 6 a daylight detector's update, 7 a
//! lectern's page, 8 a target's hit (value: its power; flags bit 0: an
//! arrow's), 9 a tripwire hook placed, 10 tripwire disarmed, VMC-039a's 11
//! bone meal (value: the clicked face, 255 none; flags bit 0: corals grow,
//! VMC-039b), 12 a tool's transformer (value: the tool; flags: the clicked
//! face), 13 farmland trampled, 14 a block entity's output changed
//! (VMC-048a) 15 berries picked (VMC-039b) and
//! 20 fire set (VMC-031c), 21 a lightning bolt's fire and 22 its strike on a
//! block (VMC-039d), VMC-051e's 24 a signal's read (value: the side), 25 a
//! sensor's vibration (value: its power; flags: its frequency), 26 a shriek, 27
//! a bloom, 28 a catalyst's tick and 29 a charge of the next one (value: its
//! faces, 255 none; then its charge and two delays), 30 a burning body doused
//! (VMC-005f, value: 1 when powder snow melts), VMC-032c7's 31 a trapped
//! chest's viewers changed, VMC-043m4's 32 a creaking heart's look at its
//! block (value: whether it has a creaking) and 33 its resin; for buckets the
//! value is the
//! fluid, flags bit 0 a retry cell,
//! bit 1 sneaking); `options` the level's settings' bits (`Options::from_bits`);
//! `redstone` the redstone context: `<<time::64, n::32, toggles (x, y, z, when::64)..., n::32,
//! entities (min x, y, z, max x, y, z as float-64, kind::8)..., n::32,
//! pending ticks (x, y, z, block::16)...>>`.
//! The reply is `{:ok, {{changes, destroyed, ticks, fluid_ticks, events,
//! results}, {stopped, skipped, updates}, {sounds, block_events, primed,
//! toggles, outputs, dispensed, signals}, {..., golems}, ...}}`: `changes` packs `<<x, y, z,
//! state::16>>` (final states, in the order they first changed), `destroyed`
//! `<<x, y, z, state::16, flags::8>>` (bit 0: its loot drops; bit 1: it breaks
//! with particles and sound), `ticks` `<<x, y, z, block::16, delay::32>>`,
//! `fluid_ticks` `<<x, y, z, fluid::8, delay::32>>`, `events` `<<x, y, z,
//! type::32, data::32>>`, each in any of the group's sections, and `results`
//! one integer per action (`live::Outcome::results`); the counts are updates
//! dropped at the group's edge, past the chain limit and run. `sounds` packs
//! `<<x, y, z as float-64, sound::16, volume::float-32, pitch::float-32,
//! actor::8>>`, `block_events` `<<x, y, z, block::16, b0::32, b1::32>>`,
//! `primed` and `dispensed` (VMC-049a) `<<x, y, z>>`, `signals` (VMC-053r2)
//! `<<x, y, z, on:8>>`, `golems` (VMC-043m1) `<<x, y, z, golem::8>>` and
//! `toggles` as given.
//! `level` (VMC-031c) is the weather, players and difficulty around the run.
//! `random` (VMC-081g1, `random_phase`) adds the tick's random ticks after
//! the fluid ticks; the reply's last part packs the draws the owner ticks
//! (`<<x, y, z, state::16>>`), the plants that grow what the generator
//! grows (`<<x, y, z>>`), the columns lightning struck (VMC-039d, `<<x, z,
//! random::64>>`), the snow layers that grew (`<<x, y, z, layers::8>>`), the
//! blocks that began to fall (VMC-031d, `<<x, y, z, state::16, damage::8>>`)
//! and the trails of eyeblossoms that turned (`<<x, y, z, velocity as three
//! float-64, lifetime::float-64, open::8>>`).

use crate::region::Region;
use crate::{atoms, binary, reply};
use rustler::{Atom, Binary, Env, NifResult, ResourceArc, Term};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use valimc_core::attribute::{Attribute, BlockAttributes};
use valimc_core::column::ColumnStore;
use valimc_core::hash::CellSet;
use valimc_core::random_tick::RandomTicks;
use valimc_core::rules::Rules;
use valimc_core::rules::components::{EntityBox, EntityKind};
use valimc_core::rules::fluid::Options;
use valimc_core::rules::live::{Action, Click, Input, RandomPhase};
use valimc_core::rules::rails::Tracks;
use valimc_core::rules::steps::Step;
use valimc_core::rules::weather::Level;
use valimc_core::worldgen::random::Random;
use valimc_core::worldgen::sculk::Cursor;

pub struct BlockRules {
    pub(crate) rules: Arc<Rules>,
    tracks: std::sync::OnceLock<Result<Tracks, String>>,
}

impl BlockRules {
    /// The rails minecarts run on, listed at their first tick.
    pub(crate) fn tracks(&self) -> NifResult<&Tracks> {
        self.tracks
            .get_or_init(|| Tracks::new(&self.rules.table))
            .as_ref()
            .map_err(|e| rustler::Error::RaiseTerm(Box::new(e.clone())))
    }
}

#[rustler::resource_impl]
impl rustler::Resource for BlockRules {}

/// The rules from their facts (`Rules::parse`); the block facts must be
/// installed.
#[rustler::nif(schedule = "DirtyCpu")]
fn rules_new(facts: Term) -> NifResult<(Atom, ResourceArc<BlockRules>)> {
    reply((|| {
        let json = crate::worldgen::json_of(facts)?;
        let states = crate::facts::STATES
            .newest()
            .ok_or("block facts not installed")?;
        let rules = Arc::new(Rules::parse(
            &json,
            &states,
            crate::facts::PHYSICS.newest(),
        )?);
        LIVE.install(rules.clone());
        Ok(ResourceArc::new(BlockRules {
            rules,
            tracks: std::sync::OnceLock::new(),
        }))
    })())
}

/// The rules of live play, the last made from the next `facts_commit` on, which mobs read power by
/// (`SectionEnv::powered`).
pub(crate) static LIVE: crate::installed::Cell<Arc<Rules>> = crate::installed::Cell::new();

fn records(packed: &[u8]) -> Result<Vec<([i32; 3], u16)>, Atom> {
    let (records, rest) = packed.as_chunks::<14>();
    if !rest.is_empty() {
        return Err(atoms::invalid_positions());
    }
    Ok(records
        .iter()
        .map(|r| {
            let at = |i: usize| i32::from_be_bytes([r[i], r[i + 1], r[i + 2], r[i + 3]]);
            ([at(0), at(4), at(8)], u16::from_be_bytes([r[12], r[13]]))
        })
        .collect())
}

fn fluid_records(packed: &[u8]) -> Result<Vec<([i32; 3], u8)>, Atom> {
    let (records, rest) = packed.as_chunks::<13>();
    if !rest.is_empty() {
        return Err(atoms::invalid_positions());
    }
    Ok(records
        .iter()
        .map(|r| (position(&r[0..12]), r[12]))
        .collect())
}

fn position(bytes: &[u8]) -> [i32; 3] {
    let at = |i: usize| i32::from_be_bytes([bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]]);
    [at(0), at(4), at(8)]
}

pub(crate) fn actions(packed: &[u8]) -> Result<Vec<Action>, Atom> {
    let (records, rest) = packed.as_chunks::<27>();
    if !rest.is_empty() {
        return Err(atoms::invalid_positions());
    }
    records
        .iter()
        .map(|r| {
            let pos = position(&r[1..13]);
            Ok(match r[0] {
                0 => Action::Empty {
                    pos,
                    kind: r[13],
                    retry: (r[14] & 1 == 1).then(|| position(&r[15..27])),
                    secondary: r[14] & 2 == 2,
                },
                1 => Action::Pickup { pos },
                2 => Action::PostProcess { pos },
                4 => Action::Use {
                    pos,
                    facing: (r[13] as usize).min(5),
                    may_build: r[14] & 1 == 1,
                },
                5 => Action::Contacts,
                6 => Action::Daylight { pos },
                7 => Action::Page { pos },
                8 => Action::Hit {
                    pos,
                    power: r[13] as i32,
                    arrow: r[14] & 1 == 1,
                },
                9 => Action::Placed { pos },
                10 => Action::Disarm { pos },
                11 => Action::BoneMeal {
                    pos,
                    face: (r[13] < 6).then_some(r[13] as usize),
                    corals: r[14] & 1 == 1,
                },
                12 => Action::Transform {
                    pos,
                    tool: position(&r[15..27])[0] as usize,
                    face: r[14] as usize,
                },
                13 => Action::Trample { pos },
                38 => Action::Crack { pos },
                30 => Action::Douse {
                    pos,
                    melts: r[13] == 1,
                },
                // 1: an item frame hanging in the cell, whose block tells no one.
                14 => Action::OutputChanged {
                    pos,
                    frame: r[13] == 1,
                },
                15 => Action::Harvest { pos },
                // A mob's edit: `from` and `to` (0xFFFF: destroyed), then the
                // event's data (-1: none), big-endian, and its flags (1:
                // neighbour updates, 2: only where it survives, 4: drop loot).
                16 => {
                    let from = u16::from_be_bytes([r[15], r[16]]);
                    let to = u16::from_be_bytes([r[17], r[18]]);
                    let event = i32::from_be_bytes([r[19], r[20], r[21], r[22]]);
                    Action::Edit {
                        pos,
                        from,
                        to: (to != u16::MAX).then_some(to),
                        event: (event >= 0).then_some(event),
                        flags: r[23],
                    }
                }
                17 => Action::Moving { pos },
                18 => Action::Shear {
                    pos,
                    facing: r[13] as usize,
                },
                19 => Action::Ring {
                    pos,
                    face: (r[13] < 6).then_some(r[13] as usize),
                },
                20 => Action::Ignite { pos },
                21 => Action::Spark { pos },
                22 => Action::Conduct { pos },
                23 => Action::Punch { pos },
                24 => Action::Signal {
                    pos,
                    side: (r[13] as usize).min(5),
                },
                25 => Action::Sense {
                    pos,
                    power: r[13],
                    frequency: r[14],
                },
                26 => Action::Shriek { pos },
                27 => Action::Bloom { pos },
                28 => Action::Spread { pos },
                29 => {
                    let [charge, update_delay, decay_delay] = position(&r[15..27]);
                    Action::Cursor(Cursor {
                        pos,
                        charge,
                        update_delay,
                        decay_delay,
                        facings: (r[13] < 64).then_some(r[13]),
                    })
                }
                31 => Action::Opened { pos },
                35 => Action::Enchant {
                    pos,
                    placer: usize::from(u16::from_be_bytes([r[13], r[14]])),
                },
                32 => Action::Heart {
                    pos,
                    held: r[13] == 1,
                },
                33 => Action::Resin { pos },
                34 => Action::Gust { pos },
                // A command's step: `defined`, the state, the planned one
                // (all big-endian) and `how` (`steps.rs`).
                36 => {
                    let at = |i: usize| u16::from_be_bytes([r[i], r[i + 1]]);
                    Action::Step(Step {
                        pos,
                        defined: at(13),
                        state: at(15),
                        planned: at(17),
                        how: r[19],
                    })
                }
                37 => Action::Settle {
                    pos,
                    always: r[13] == 1,
                },
                _ => return Err(atoms::invalid_positions()),
            })
        })
        .collect()
}

fn put_position(out: &mut Vec<u8>, pos: [i32; 3]) {
    for coordinate in pos {
        out.extend_from_slice(&coordinate.to_be_bytes());
    }
}

type Updated<'a> = (
    (
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Vec<i32>,
    ),
    (u64, u64, u64),
    (
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
    ),
    (
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
    ),
    (
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
        Binary<'a>,
    ),
);

/// A run's inputs, packed, and the seed of its level random.
#[derive(rustler::NifTuple)]
pub(crate) struct Packed<'a> {
    changes: Binary<'a>,
    ticks: Binary<'a>,
    fluid_ticks: Binary<'a>,
    actions: Binary<'a>,
    options: u32,
    redstone: Binary<'a>,
    random: Binary<'a>,
    level: Binary<'a>,
    seed: i64,
}

/// The tick's random phase (VMC-081g1): `<<per_section::32, mask::64>>`, none
/// when empty.
fn random_phase(packed: &[u8]) -> Result<Option<RandomPhase>, Atom> {
    if packed.is_empty() {
        return Ok(None);
    }
    let mut r = Reader(packed);
    let per_section = r.i32()?;
    let mask = r.i64()? as u64;
    if !r.0.is_empty() || !(0..=4096).contains(&per_section) {
        return Err(atoms::invalid_positions());
    }
    Ok(Some(RandomPhase {
        per_section: per_section as u32,
        mask,
    }))
}

/// The level around a run (VMC-031c, `weather::Level`): `<<flags::8 (1 it
/// rains, 2 fire opens portals, 4 it thunders, 8 vines spread), difficulty::8, dimension::8,
/// the `max_snow_accumulation_height` game rule::8, sea level::32,
/// default biome::16, fire radius::32, `max-chained-neighbor-updates`::32
/// (none below 0), n::32, players (x, y, z as float-64)..., sky darkening::8, then the
/// attributes `sun_angle` (float-32), `eyeblossom_open` (0 no, 1 yes, 2 as it is) and
/// `creaking_active`, `water_evaporates` and `increased_fire_burnout` (bytes), each its value,
/// how many biomes have another::16 and those (biome::16, value)>>`.
pub(crate) fn level(packed: &[u8]) -> Result<Level, Atom> {
    let mut r = Reader(packed);
    let [flags, difficulty, dimension, snow_height] = r.take()?;
    let mut level = Level {
        raining: flags & 1 != 0,
        thundering: flags & 4 != 0,
        snow_height: snow_height as i32,
        portals: flags & 2 != 0,
        difficulty: difficulty as i32,
        dimension: dimension as usize,
        sea_level: r.i32()?,
        default_biome: u16::from_be_bytes(r.take()?),
        spreads_vines: flags & 8 != 0,
        fire_radius: r.i32()?,
        max_chained: u64::try_from(r.i32()?).ok(),
        players: Vec::new(),
        attributes: BlockAttributes::default(),
    };
    for _ in 0..r.count(24)? {
        level.players.push([r.f64()?, r.f64()?, r.f64()?]);
    }
    let on = |byte: [u8; 1]| byte[0] == 1;
    level.attributes = BlockAttributes {
        sky_darken: r.take::<1>()?[0] as i32,
        sun_angle: r.attribute(f32::from_be_bytes)?,
        eyeblossoms: r
            .attribute(|byte: [u8; 1]| [Some(false), Some(true), None][byte[0].min(2) as usize])?,
        creakings: r.attribute(on)?,
        water_evaporates: r.attribute(on)?,
        fire_burnout: r.attribute(on)?,
    };
    if !r.0.is_empty() {
        return Err(atoms::invalid_positions());
    }
    Ok(level)
}

/// The redstone context of a run (VMC-047a), unpacked.
#[derive(Default)]
struct Context {
    time: i64,
    toggles: Vec<([i32; 3], i64)>,
    entities: Vec<EntityBox>,
    pending: Vec<([i32; 3], u16)>,
    /// Comparators' outputs and the owner's containers' signals (VMC-048a).
    outputs: Vec<([i32; 3], i32)>,
    containers: Vec<([i32; 3], i32)>,
    /// The item frames comparators may read: cell, facing, output (VMC-051c1).
    frames: Vec<([i32; 3], u8, u8)>,
    /// Pistons' part (VMC-048b), when the context carries it.
    events: Vec<valimc_core::rules::piston::Event>,
    run_events: bool,
    handling_tick: bool,
    order: i64,
    border: Option<[f64; 4]>,
    build: Option<(i32, i32)>,
}

/// A reader over a packed binary that fails past its end.
struct Reader<'b>(&'b [u8]);

impl Reader<'_> {
    fn take<const N: usize>(&mut self) -> Result<[u8; N], Atom> {
        let (head, rest) = self
            .0
            .split_first_chunk::<N>()
            .ok_or(atoms::invalid_positions())?;
        self.0 = rest;
        Ok(*head)
    }
    fn i32(&mut self) -> Result<i32, Atom> {
        Ok(i32::from_be_bytes(self.take()?))
    }
    fn i64(&mut self) -> Result<i64, Atom> {
        Ok(i64::from_be_bytes(self.take()?))
    }
    fn f64(&mut self) -> Result<f64, Atom> {
        Ok(f64::from_be_bytes(self.take()?))
    }
    fn pos(&mut self) -> Result<[i32; 3], Atom> {
        Ok([self.i32()?, self.i32()?, self.i32()?])
    }
    /// An environment attribute's value, and the biomes where it is another.
    fn attribute<T, const N: usize>(
        &mut self,
        read: impl Fn([u8; N]) -> T,
    ) -> Result<Attribute<T>, Atom> {
        let value = read(self.take()?);
        let mut elsewhere = Vec::new();
        for _ in 0..u16::from_be_bytes(self.take()?) {
            elsewhere.push((u16::from_be_bytes(self.take()?), read(self.take()?)));
        }
        Ok(Attribute::new(value, elsewhere))
    }
    /// A record count, bounded by what is left.
    fn count(&mut self, size: usize) -> Result<usize, Atom> {
        let n = self.i32()?;
        if n < 0 || n as usize * size > self.0.len() {
            return Err(atoms::invalid_positions());
        }
        Ok(n as usize)
    }
}

fn context(packed: &[u8]) -> Result<Context, Atom> {
    if packed.is_empty() {
        return Ok(Context::default());
    }
    let mut r = Reader(packed);
    let mut context = Context {
        time: r.i64()?,
        ..Context::default()
    };
    for _ in 0..r.count(20)? {
        context.toggles.push((r.pos()?, r.i64()?));
    }
    for _ in 0..r.count(49)? {
        let min = [r.f64()?, r.f64()?, r.f64()?];
        let max = [r.f64()?, r.f64()?, r.f64()?];
        let kind = EntityKind::from_code(r.take::<1>()?[0]);
        context.entities.push(EntityBox { min, max, kind });
    }
    for _ in 0..r.count(14)? {
        context
            .pending
            .push((r.pos()?, u16::from_be_bytes(r.take()?)));
    }
    for _ in 0..r.count(16)? {
        context.outputs.push((r.pos()?, r.i32()?));
    }
    for _ in 0..r.count(16)? {
        context.containers.push((r.pos()?, r.i32()?));
    }
    for _ in 0..r.count(14)? {
        let pos = r.pos()?;
        let [facing, output] = r.take()?;
        context.frames.push((pos, facing, output));
    }
    // Pistons' part: flags (1 run events, 2 handling tick), the next tick
    // order, the border, the build height and the pending block events.
    if !r.0.is_empty() {
        let flags = r.take::<1>()?[0];
        context.run_events = flags & 1 != 0;
        context.handling_tick = flags & 2 != 0;
        context.order = r.i64()?;
        context.border = Some([r.f64()?, r.f64()?, r.f64()?, r.f64()?]);
        context.build = Some((r.i32()?, r.i32()?));
        for _ in 0..r.count(22)? {
            let pos = r.pos()?;
            let block = u16::from_be_bytes(r.take()?);
            context.events.push((pos, block, r.i32()?, r.i32()?));
        }
    }
    if !r.0.is_empty() {
        return Err(atoms::invalid_positions());
    }
    Ok(context)
}

/// A block state and where it is.
type CellTerm = (i32, i32, i32, u16);

/// A click that places a block: the item, where, its inputs by
/// `placement::VARS` (the light ones are read here) and the seed of the
/// random a placement draws from.
#[derive(rustler::NifTuple)]
struct ClickTerm {
    item: u16,
    position: (i32, i32, i32),
    values: Vec<u8>,
    seed: i64,
}

/// What a click's placement writes (VMC-029d), reading the section and its
/// group's other sections (`siblings`) and the comparators' `outputs` (a
/// repeater's lock): `[{x, y, z, state}]` (the placed block first among them)
/// or `nil` when vanilla refuses it.
#[rustler::nif]
fn block_place(
    region: ResourceArc<Region>,
    siblings: Vec<ResourceArc<Region>>,
    rules: ResourceArc<BlockRules>,
    absent: Vec<(i32, i32)>,
    outputs: Vec<((i32, i32, i32), i32)>,
    click: ClickTerm,
) -> Result<Option<Vec<CellTerm>>, Atom> {
    let (x, y, z) = click.position;
    let click = Click {
        item: click.item,
        target: [x, y, z],
        values: click
            .values
            .try_into()
            .map_err(|_| atoms::invalid_state())?,
        seed: click.seed,
    };
    let outputs: Vec<([i32; 3], i32)> = outputs
        .into_iter()
        .map(|((x, y, z), output)| ([x, y, z], output))
        .collect();
    let absent: CellSet<(i32, i32)> = absent.into_iter().collect();
    let guards = lock_group(&region, &siblings)?;
    let stores: Vec<&ColumnStore> = guards.iter().map(|guard| &**guard).collect();
    let writes = valimc_core::rules::live::place(&rules.rules, &stores, &absent, &outputs, click)
        .map_err(|_| atoms::invalid_state())?;
    Ok(writes.map(|writes| {
        writes
            .into_iter()
            .map(|(p, s)| (p[0], p[1], p[2], s))
            .collect()
    }))
}

/// The stores of a section and its group's others, locked. Every lock is the
/// calling group's own: only it runs its sections' rules, and readers take
/// one store at a time. A store named twice is locked once.
fn lock_group<'r>(
    region: &'r Region,
    siblings: &'r [ResourceArc<Region>],
) -> Result<Vec<MutexGuard<'r, ColumnStore>>, Atom> {
    let mut regions: Vec<&Region> = vec![region];
    for sibling in siblings {
        if !regions.iter().any(|r| std::ptr::eq(*r, &**sibling)) {
            regions.push(sibling);
        }
    }
    regions
        .iter()
        .map(|region| region.store.lock().map_err(|_| atoms::poisoned()))
        .collect()
}

/// Updates a normal-scheduler run may take: about 0.4 ms at the engine's
/// slowest rate (redstone cascades, about 5 million a second), under 1 ms
/// while a loaded host halves it.
const NORMAL_BUDGET: u64 = 2_048;

#[rustler::nif]
fn block_updates<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    siblings: Vec<ResourceArc<Region>>,
    rules: ResourceArc<BlockRules>,
    absent: Vec<(i32, i32)>,
    packed: Packed<'a>,
) -> Result<Updated<'a>, Atom> {
    let budget = Some(NORMAL_BUDGET);
    updates(
        env,
        &region,
        &siblings,
        &rules.rules,
        absent,
        &packed,
        budget,
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn block_updates_dirty<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    siblings: Vec<ResourceArc<Region>>,
    rules: ResourceArc<BlockRules>,
    absent: Vec<(i32, i32)>,
    packed: Packed<'a>,
) -> Result<Updated<'a>, Atom> {
    updates(env, &region, &siblings, &rules.rules, absent, &packed, None)
}

fn updates<'a>(
    env: Env<'a>,
    region: &Region,
    siblings: &[ResourceArc<Region>],
    rules: &Rules,
    absent: Vec<(i32, i32)>,
    packed: &Packed,
    budget: Option<u64>,
) -> Result<Updated<'a>, Atom> {
    let absent: CellSet<(i32, i32)> = absent.into_iter().collect();
    let phase = random_phase(packed.random.as_slice())?;
    let mut guards = lock_group(region, siblings)?;
    // The random phase draws with the own section's random tick state, out
    // of the store for the run.
    let mut ticks = phase
        .as_ref()
        .map(|_| std::mem::replace(&mut guards[0].random, RandomTicks::new(0, 0)));
    let outcome = run_locked(
        &guards,
        rules,
        packed,
        &absent,
        budget,
        phase.as_ref().zip(ticks.as_mut()),
    );
    if let Some(ticks) = ticks {
        guards[0].random = ticks;
    }
    Ok(encode(env, &outcome?))
}

/// A run's inputs, unpacked.
struct Unpacked {
    changes: Vec<([i32; 3], u16)>,
    ticks: Vec<([i32; 3], u16)>,
    fluid_ticks: Vec<([i32; 3], u8)>,
    actions: Vec<Action>,
    options: Options,
    context: Context,
    level: Level,
}

impl Unpacked {
    fn new(packed: &Packed) -> Result<Unpacked, Atom> {
        Ok(Unpacked {
            changes: records(packed.changes.as_slice())?,
            ticks: records(packed.ticks.as_slice())?,
            fluid_ticks: fluid_records(packed.fluid_ticks.as_slice())?,
            actions: actions(packed.actions.as_slice())?,
            options: Options::from_bits(packed.options),
            context: context(packed.redstone.as_slice())?,
            level: level(packed.level.as_slice())?,
        })
    }

    fn input(&self) -> Input<'_> {
        let context = &self.context;
        Input {
            changes: &self.changes,
            actions: &self.actions,
            ticks: &self.ticks,
            fluid_ticks: &self.fluid_ticks,
            options: self.options,
            level: Some(&self.level),
            pending: &context.pending,
            entities: &context.entities,
            time: context.time,
            toggles: &context.toggles,
            sky: None,
            outputs: &context.outputs,
            containers: &context.containers,
            frames: &context.frames,
            events: &context.events,
            run_events: context.run_events,
            handling_tick: context.handling_tick,
            order: context.order,
            border: context.border,
            build: context.build,
        }
    }
}

fn run_locked(
    guards: &[MutexGuard<'_, ColumnStore>],
    rules: &Rules,
    packed: &Packed,
    absent: &CellSet<(i32, i32)>,
    budget: Option<u64>,
    phase: Option<(&RandomPhase, &mut RandomTicks)>,
) -> Result<valimc_core::rules::live::Outcome, Atom> {
    let unpacked = Unpacked::new(packed)?;
    let stores: Vec<&ColumnStore> = guards.iter().map(|guard| &**guard).collect();
    let mut random = Random::legacy(packed.seed);
    valimc_core::rules::live::run_ticking(
        rules,
        &stores,
        absent,
        &unpacked.input(),
        &mut random,
        budget,
        phase,
    )
    .map_err(|_| atoms::invalid_state())?
    .ok_or(atoms::too_large())
}

/// A section of a group's random phase: its region, its chunks not generated
/// yet, the chunks that tick and the draws in each of their sections
/// (`random_phase`'s), and the seed of its run.
type Drawing = (ResourceArc<Region>, Vec<(i32, i32)>, u64, u32, i64);

/// The sections worth a thread: one takes some 25 µs, a thread about as long
/// to start.
const DRAWN: usize = 12;

/// The random phases of a group's `sections` (VMC-100), each as a run with
/// `packed`'s level, options and context and nothing else to do: the places in
/// `sections` of those that did anything. Nothing is written, and those draw
/// again what they drew: the owner runs each (`block_updates` with the same
/// seed) over what the ones before it changed. The others are over, as a run
/// that did nothing leaves them.
#[rustler::nif(schedule = "DirtyCpu")]
fn random_ticks(
    rules: ResourceArc<BlockRules>,
    sections: Vec<Drawing>,
    packed: Packed,
) -> Result<Vec<usize>, Atom> {
    let unpacked = Unpacked::new(&packed)?;
    let absent: CellSet<(i32, i32)> = sections.iter().flat_map(|s| &s.1).copied().collect();
    let mut guards = sections
        .iter()
        .map(|s| s.0.store.lock().map_err(|_| atoms::poisoned()))
        .collect::<Result<Vec<_>, _>>()?;
    let mut random: Vec<RandomTicks> = guards
        .iter_mut()
        .map(|g| std::mem::replace(&mut g.random, RandomTicks::new(0, 0)))
        .collect();
    let stores: Vec<&ColumnStore> = guards.iter().map(|guard| &**guard).collect();
    let input = unpacked.input();
    let drawn: Vec<(&u64, &u32, &i64)> = sections.iter().map(|s| (&s.2, &s.3, &s.4)).collect();
    // Each section draws from its own generator and all only read, so they
    // draw on as many threads as there is work for.
    let busy: Vec<_> = random
        .iter_mut()
        .enumerate()
        .filter(|(i, _)| *drawn[*i].0 != 0)
        .map(|(i, ticks)| (i, Mutex::new(ticks)))
        .collect();
    let places: HashMap<(i32, i32), usize> = stores
        .iter()
        .enumerate()
        .map(|(i, s)| (s.chunk_min, i))
        .collect();
    let (places, drawable) = (&places, &stores);
    let around = |i: usize| {
        let ((x, z), size) = (stores[i].chunk_min, stores[i].chunk_size);
        let beside = (-1..=1).flat_map(move |dx| (-1..=1).map(move |dz| (dx, dz)));
        beside
            .filter(|&by| by != (0, 0))
            .filter_map(move |(dx, dz)| places.get(&(x + dx * size, z + dz * size)))
            .map(move |&j| drawable[j])
    };
    let helpers = crate::share::Helpers::ask((busy.len() / DRAWN).saturating_sub(1));
    let drew = crate::share::share(helpers.0, busy.len(), |next| {
        let (mut acted, mut failed) = (Vec::new(), false);
        while let Some((i, ticks)) = next().map(|at| &busy[at]) {
            let mut ticks = ticks.lock().unwrap_or_else(|e| e.into_inner());
            let (&mask, &per_section, &seed) = drawn[*i];
            let near: Vec<_> = std::iter::once(stores[*i]).chain(around(*i)).collect();
            let generator = ticks.generator();
            let outcome = valimc_core::rules::live::run_ticking(
                &rules.rules,
                &near,
                &absent,
                &input,
                &mut Random::legacy(seed),
                Some(NORMAL_BUDGET),
                Some((&RandomPhase { per_section, mask }, &mut ticks)),
            );
            failed |= outcome.is_err();
            if !matches!(outcome, Ok(Some(outcome)) if outcome.nothing()) {
                ticks.set_generator(generator);
                acted.push(*i);
            }
        }
        (acted, failed)
    });
    drop(busy);
    let failed = drew.iter().any(|(_, failed)| *failed);
    let mut acted: Vec<usize> = drew.into_iter().flat_map(|(acted, _)| acted).collect();
    acted.sort_unstable();
    for (guard, ticks) in guards.iter_mut().zip(random) {
        guard.random = ticks;
    }
    if failed {
        return Err(atoms::invalid_state());
    }
    Ok(acted)
}

/// A run's outcome as the reply packs it.
pub(crate) fn encode<'a>(env: Env<'a>, outcome: &valimc_core::rules::live::Outcome) -> Updated<'a> {
    let mut changed = Vec::with_capacity(outcome.changes.len() * 14);
    for (pos, state) in &outcome.changes {
        put_position(&mut changed, *pos);
        changed.extend_from_slice(&state.to_be_bytes());
    }
    let mut destroyed = Vec::with_capacity(outcome.report.destroyed.len() * 15);
    for block in &outcome.report.destroyed {
        put_position(&mut destroyed, block.pos);
        destroyed.extend_from_slice(&block.state.to_be_bytes());
        destroyed.push(u8::from(block.drops) | u8::from(block.effects) << 1);
    }
    let mut scheduled = Vec::with_capacity(outcome.block_ticks.len() * 19);
    for (pos, block, delay, priority) in &outcome.block_ticks {
        put_position(&mut scheduled, *pos);
        scheduled.extend_from_slice(&block.to_be_bytes());
        scheduled.extend_from_slice(&delay.to_be_bytes());
        scheduled.push(*priority as i8 as u8);
    }
    let mut fluid = Vec::with_capacity(outcome.fluid_ticks.len() * 17);
    for (pos, kind, delay) in &outcome.fluid_ticks {
        put_position(&mut fluid, *pos);
        fluid.push(*kind);
        fluid.extend_from_slice(&delay.to_be_bytes());
    }
    let mut events = Vec::with_capacity(outcome.report.events.len() * 20);
    for (pos, kind, data) in &outcome.report.events {
        put_position(&mut events, *pos);
        events.extend_from_slice(&kind.to_be_bytes());
        events.extend_from_slice(&data.to_be_bytes());
    }
    let report = &outcome.report;
    let mut sounds = Vec::with_capacity(report.sounds.len() * 35);
    for sound in &report.sounds {
        for c in sound.pos {
            sounds.extend_from_slice(&c.to_be_bytes());
        }
        sounds.extend_from_slice(&sound.sound.to_be_bytes());
        sounds.extend_from_slice(&sound.volume.to_be_bytes());
        sounds.extend_from_slice(&sound.pitch.to_be_bytes());
        sounds.push(u8::from(sound.actor));
    }
    let mut block_events = Vec::with_capacity(report.block_events.len() * 22);
    for (pos, block, b0, b1) in &report.block_events {
        put_position(&mut block_events, *pos);
        block_events.extend_from_slice(&block.to_be_bytes());
        block_events.extend_from_slice(&b0.to_be_bytes());
        block_events.extend_from_slice(&b1.to_be_bytes());
    }
    let mut primed = Vec::with_capacity(report.primed.len() * 12);
    for pos in &report.primed {
        put_position(&mut primed, *pos);
    }
    let mut golems = Vec::with_capacity(report.golems.len() * 13);
    for (pos, golem) in &report.golems {
        put_position(&mut golems, *pos);
        golems.push(*golem as u8);
    }
    let mut dispensed = Vec::with_capacity(report.dispensed.len() * 12);
    for pos in &report.dispensed {
        put_position(&mut dispensed, *pos);
    }
    let mut signals = Vec::with_capacity(report.signals.len() * 13);
    for (pos, signal) in &report.signals {
        put_position(&mut signals, *pos);
        signals.push(u8::from(*signal));
    }
    let mut toggles = Vec::with_capacity(outcome.toggles.len() * 20);
    for (pos, when) in &outcome.toggles {
        put_position(&mut toggles, *pos);
        toggles.extend_from_slice(&when.to_be_bytes());
    }
    let mut outputs = Vec::with_capacity(outcome.outputs.len() * 16);
    for (pos, output) in &outcome.outputs {
        put_position(&mut outputs, *pos);
        outputs.extend_from_slice(&output.unwrap_or(-1).to_be_bytes());
    }
    // Moving pistons kept (their records) and gone (positions), the pending
    // block events, those that ran, and the pushes (VMC-048b).
    let mut kept = Vec::new();
    let mut gone = Vec::new();
    for (pos, moving) in &outcome.pistons {
        match moving {
            Some(m) => m.pack(*pos, &mut kept),
            None => put_position(&mut gone, *pos),
        }
    }
    let event_records = |events: &[valimc_core::rules::piston::Event]| {
        let mut out = Vec::with_capacity(events.len() * 22);
        for (pos, block, b0, b1) in events {
            put_position(&mut out, *pos);
            out.extend_from_slice(&block.to_be_bytes());
            out.extend_from_slice(&b0.to_be_bytes());
            out.extend_from_slice(&b1.to_be_bytes());
        }
        out
    };
    let pending = event_records(&outcome.events);
    let executed = event_records(&outcome.report.executed);
    let mut hidden = Vec::with_capacity(outcome.hidden.len() * 12);
    for pos in &outcome.hidden {
        put_position(&mut hidden, *pos);
    }
    let mut drawn = Vec::with_capacity(outcome.drawn.len() * 14);
    for (pos, state) in &outcome.drawn {
        put_position(&mut drawn, *pos);
        drawn.extend_from_slice(&state.to_be_bytes());
    }
    let mut grown = Vec::with_capacity(outcome.grown.len() * 12);
    for pos in &outcome.grown {
        put_position(&mut grown, *pos);
    }
    let mut strikes = Vec::new();
    for strike in &outcome.strikes {
        strikes.extend_from_slice(&strike.x.to_be_bytes());
        strikes.extend_from_slice(&strike.z.to_be_bytes());
        strikes.extend_from_slice(&strike.random.to_be_bytes());
    }
    let mut raised = Vec::new();
    for (pos, layers) in &outcome.report.raised {
        put_position(&mut raised, *pos);
        raised.push(*layers as u8);
    }
    let mut fallen = Vec::new();
    for (pos, state, damage) in &outcome.report.fallen {
        put_position(&mut fallen, *pos);
        fallen.extend_from_slice(&state.to_be_bytes());
        fallen.push(*damage as u8);
    }
    let mut trails = Vec::new();
    for trail in &outcome.report.trails {
        put_position(&mut trails, trail.pos);
        for c in trail.velocity.iter().chain([&trail.lifetime]) {
            trails.extend_from_slice(&c.to_be_bytes());
        }
        trails.push(u8::from(trail.open));
    }
    let mut pushes = Vec::new();
    for push in &outcome.report.pushes {
        push.moving.pack(push.pos, &mut pushes);
        pushes.extend_from_slice(&push.progress.to_bits().to_be_bytes());
        pushes.extend_from_slice(&push.state.to_be_bytes());
        pushes.push(u8::from(push.landed));
    }
    // Charges left (VMC-051e), as their action's record without its code.
    let mut cursors = Vec::with_capacity(outcome.cursors.len() * 25);
    for cursor in &outcome.cursors {
        put_position(&mut cursors, cursor.pos);
        cursors.push(cursor.facings.unwrap_or(255));
        put_position(
            &mut cursors,
            [cursor.charge, cursor.update_delay, cursor.decay_delay],
        );
    }
    (
        (
            binary(env, &changed),
            binary(env, &destroyed),
            binary(env, &scheduled),
            binary(env, &fluid),
            binary(env, &events),
            outcome.results.clone(),
        ),
        (
            outcome.report.stopped,
            outcome.report.skipped,
            outcome.report.updates,
        ),
        (
            binary(env, &sounds),
            binary(env, &block_events),
            binary(env, &primed),
            binary(env, &toggles),
            binary(env, &outputs),
            binary(env, &dispensed),
            binary(env, &signals),
        ),
        (
            binary(env, &kept),
            binary(env, &gone),
            binary(env, &pending),
            binary(env, &executed),
            binary(env, &pushes),
            binary(env, &hidden),
            binary(env, &golems),
        ),
        (
            binary(env, &drawn),
            binary(env, &grown),
            binary(env, &strikes),
            binary(env, &raised),
            binary(env, &fallen),
            binary(env, &trails),
            binary(env, &cursors),
        ),
    )
}
