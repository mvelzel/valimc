//! A group's natural spawning over resident inputs (VMC-081g2).
//!
//! The group's `MobWorld` keeps, per section, what spawning reads beside
//! the blocks: the Region resource and native mob section, the simulated
//! and absent chunks (as masks), the boxes of its bodies that are not mobs, its
//! spawner blocks with their countdowns, and the kept starts of structures
//! that override spawns. The owner pushes a part only when its source
//! changed (`mob_world_spawn_set`). The counts toward the caps are the
//! native sections' censuses (`valimc_core::spawning::census`), refreshed
//! from the mobs that changed since the last tick.
//! A tick (`mob_world_spawn`) reads blocks through each section's store,
//! locked when first read, and gathers the potential charges only when a
//! spawn's biome has spawn costs.
//!
//! What it returns: the spawns, the mobs that despawn and those whose idle
//! time restarts (with their sections), the two randoms after the tick and
//! the spawner blocks' spawns.

use crate::mob_section::{self as ms, MobSectionRes};
use crate::mob_tick::{MobWorldRes, WorldState};
use crate::region::Region;
use crate::share::{Helpers, share};
use crate::spawn::{self, Environment, Out, SPAWN};
use rustler::{Atom, Env, NifMap, NifResult, ResourceArc, Term};
use std::cell::{Cell, OnceCell, RefCell};
use std::collections::{BTreeMap, HashSet};
use std::sync::{Mutex, MutexGuard, OnceLock, PoisonError};
use valimc_core::column::{Column, ColumnStore, HEIGHT, MIN_Y};
use valimc_core::flags::BlockFlags;
use valimc_core::hash::CellMap;
use valimc_core::mobs::ai::hooks::attribute;
use valimc_core::mobs::ai::spawn::add_modifier;
use valimc_core::mobs::animals::{nautilus, tamable};
use valimc_core::mobs::combat::{self, Rules};
use valimc_core::mobs::monsters::sulfur_cube;
use valimc_core::mobs::monsters::zombie::SPAWN_REINFORCEMENTS;
use valimc_core::mobs::random::LegacyRandom;
use valimc_core::mobs::section::{MobSection, Slot};
use valimc_core::mobs::sensing::{Kind as RefKind, Ref};
use valimc_core::physics::Aabb;
use valimc_core::spawning::block_spawner;
use valimc_core::spawning::census::Counted;
use valimc_core::spawning::facts::{Category, Facts, TypeFacts};
use valimc_core::spawning::level::{Level, WORLD_SURFACE};
use valimc_core::spawning::reinforce;
use valimc_core::spawning::rules::{Player, World, overlaps};
use valimc_core::spawning::spawner::{self, Charges, Despawn, Drawn, SpawnState, Spawned, Tick};
use valimc_core::spawning::structures::{Area, Areas, Kept};
use valimc_core::spawning::trial_spawner;
use valimc_core::worldgen::random::Random;

mod atoms {
    rustler::atoms! {
        ok, drop, region, native, simulated, absent, bodies, spawners, structures, not_owner, player, mob,
    }
}

type Box6 = (f64, f64, f64, f64, f64, f64);

/// A spawner block as its owner pushes it (`BaseSpawner.load`): its
/// position, a stamp of its saved compound, its saved countdown and
/// configuration.
#[derive(NifMap)]
struct PushedSpawner {
    position: (i32, i32, i32),
    stamp: i64,
    delay: i32,
    kind: Option<u16>,
    min_delay: i32,
    max_delay: i32,
    count: i32,
    max_nearby: i32,
    player_range: i32,
    spawn_range: i32,
}

/// A spawner block kept here, with its running countdown (None: it starts
/// again from its saved one).
struct Spawner {
    pos: [i32; 3],
    stamp: i64,
    saved: i32,
    config: block_spawner::Config,
    delay: Cell<Option<i32>>,
}

/// One section's resident inputs.
pub(crate) struct Section {
    pub(crate) region: ResourceArc<Region>,
    native: Option<ResourceArc<MobSectionRes>>,
    pub(crate) simulated: u64,
    pub(crate) absent: u64,
    bodies: Vec<Aabb>,
    spawners: Vec<Spawner>,
    areas: Areas,
}

/// A group's resident spawning inputs, by section key.
#[derive(Default)]
pub(crate) struct Resident {
    pub(crate) sections: BTreeMap<(i32, i32), Section>,
}

/// The chunk bit of a section's 8 × 8 mask (`NativeMobs.simulated_mask/2`).
pub(crate) fn bit(chunk: (i32, i32)) -> u64 {
    1u64 << ((chunk.1 & 7) * 8 + (chunk.0 & 7))
}

pub(crate) fn key_of(chunk: (i32, i32)) -> (i32, i32) {
    (chunk.0 >> 3, chunk.1 >> 3)
}

fn chunks_of(key: (i32, i32), mask: u64) -> impl Iterator<Item = (i32, i32)> {
    (0..64i32)
        .filter(move |i| mask >> i & 1 != 0)
        .map(move |i| (key.0 * 8 + i % 8, key.1 * 8 + i / 8))
}

pub(crate) fn owned_world<'a>(
    env: Env,
    world: &'a MobWorldRes,
) -> NifResult<MutexGuard<'a, WorldState>> {
    if env.pid() != *world.owner.lock().map_err(|_| rustler::Error::BadArg)? {
        return Err(rustler::Error::Term(Box::new(atoms::not_owner())));
    }
    world.inner.lock().map_err(|_| rustler::Error::BadArg)
}

// ------------------------------------------------------------ the pushes

fn spawner_of(p: &PushedSpawner, before: Option<&Spawner>) -> Spawner {
    let (x, y, z) = p.position;
    let pos = [x, y, z];
    Spawner {
        pos,
        stamp: p.stamp,
        saved: p.delay,
        config: block_spawner::Config {
            kind: p.kind,
            min_delay: p.min_delay,
            max_delay: p.max_delay,
            count: p.count,
            max_nearby: p.max_nearby,
            player_range: p.player_range,
            spawn_range: p.spawn_range,
        },
        // The countdown runs on while its compound is the same.
        delay: Cell::new(
            before
                .filter(|b| b.pos == pos && b.stamp == p.stamp)
                .and_then(|b| b.delay.get()),
        ),
    }
}

/// Changes the group's resident spawning inputs: per section key `:drop`
/// or a map of any of `region`, `native` (nil for none), `simulated` and
/// `absent` (masks), `bodies` (the boxes of its bodies that are not mobs), `spawners` and
/// `structures` (`[{chunk, kept}]`). A new section names its region. With
/// `reset`, the sections `changes` does not name are dropped first.
#[rustler::nif]
fn mob_world_spawn_set<'a>(
    env: Env<'a>,
    world: ResourceArc<MobWorldRes>,
    reset: bool,
    changes: Vec<((i32, i32), Term<'a>)>,
) -> NifResult<Atom> {
    let facts = SPAWN.get().ok_or(rustler::Error::BadArg)?;
    let mut inner = owned_world(env, &world)?;
    let resident = &mut inner.spawn;
    if reset {
        let named: HashSet<(i32, i32)> = changes.iter().map(|(k, _)| *k).collect();
        resident.sections.retain(|k, _| named.contains(k));
    }
    for (key, change) in changes {
        if change.is_atom() {
            if change.decode::<Atom>()? == atoms::drop() {
                resident.sections.remove(&key);
            }
            continue;
        }
        let get = |name: Atom| change.map_get(name).ok();
        let section = match resident.sections.entry(key) {
            std::collections::btree_map::Entry::Occupied(e) => e.into_mut(),
            std::collections::btree_map::Entry::Vacant(e) => e.insert(Section {
                region: get(atoms::region())
                    .ok_or(rustler::Error::BadArg)?
                    .decode()?,
                native: None,
                simulated: 0,
                absent: 0,
                bodies: Vec::new(),
                spawners: Vec::new(),
                areas: Areas::new(),
            }),
        };
        if let Some(t) = get(atoms::region()) {
            section.region = t.decode()?;
        }
        if let Some(t) = get(atoms::native()) {
            section.native = t.decode()?;
        }
        if let Some(t) = get(atoms::simulated()) {
            section.simulated = t.decode()?;
        }
        if let Some(t) = get(atoms::absent()) {
            section.absent = t.decode()?;
        }
        if let Some(t) = get(atoms::bodies()) {
            let boxes: Vec<Box6> = t.decode()?;
            section.bodies = boxes
                .into_iter()
                .map(|(a, b, c, d, e, f)| Aabb::from_array([a, b, c, d, e, f]))
                .collect();
        }
        if let Some(t) = get(atoms::spawners()) {
            let pushed: Vec<PushedSpawner> = t.decode()?;
            let before = std::mem::take(&mut section.spawners);
            section.spawners = pushed
                .into_iter()
                .map(|p| {
                    let (x, y, z) = p.position;
                    let old = before.iter().find(|b| b.pos == [x, y, z]);
                    spawner_of(&p, old)
                })
                .collect();
        }
        if let Some(t) = get(atoms::structures()) {
            let kept: Vec<((i32, i32), Vec<spawn::Kept>)> = t.decode()?;
            section.areas = spawn::areas(facts, &kept).map_err(crate::raise)?;
        }
    }
    Ok(atoms::ok())
}

/// A spawner block's position and running countdown.
#[cfg(feature = "parity")]
type Countdown = ((i32, i32, i32), Option<i32>);

/// The spawner blocks' running countdowns, `[{position, delay}]` (nil: it
/// starts from its saved one), by position.
#[cfg(feature = "parity")]
#[rustler::nif]
fn mob_world_spawners(env: Env, world: ResourceArc<MobWorldRes>) -> NifResult<Vec<Countdown>> {
    let inner = owned_world(env, &world)?;
    let mut out: Vec<_> = inner
        .spawn
        .sections
        .values()
        .flat_map(|s| s.spawners.iter())
        .map(|s| ((s.pos[0], s.pos[1], s.pos[2]), s.delay.get()))
        .collect();
    out.sort();
    Ok(out)
}

// -------------------------------------------------------------- the level

/// A section's store lock, taken when the section is first read.
pub(crate) type Lock<'r> = OnceCell<MutexGuard<'r, ColumnStore>>;

/// The group's blocks, light, heightmaps and biomes over its sections'
/// stores (the chunks `Live` would hold: in a section, not absent). The
/// last chunk read keeps its column at hand: a chunk's categories read the
/// same column, a pack the ones beside it.
pub(crate) struct Stores<'g, 'r> {
    index: CellMap<(i32, i32), usize>,
    absent: Vec<u64>,
    blocks: Blocks<'g, 'r>,
    flags: &'g BlockFlags,
    zoom_seed: i64,
    plains: u16,
    last: Cell<Option<((i32, i32), usize)>>,
    column: Cell<Option<Chunk<'g>>>,
    biome: Cell<Option<([i32; 3], u16)>>,
}

/// The stores of a group's sections, in their order.
enum Blocks<'g, 'r> {
    /// Each locked when it is first read.
    Lazy(Vec<&'r Region>, &'g [Lock<'r>]),
    /// Locked by who lends them.
    Lent(Vec<&'g ColumnStore>),
}

impl<'g> Blocks<'g, '_> {
    fn of(&self, i: usize) -> &'g ColumnStore {
        match self {
            Blocks::Lazy(regions, locks) => locks[i].get_or_init(|| {
                let store = regions[i].store.lock();
                store.unwrap_or_else(PoisonError::into_inner)
            }),
            Blocks::Lent(stores) => stores[i],
        }
    }
}

impl<'g, 'r> Stores<'g, 'r> {
    /// The blocks of a group's resident `sections`, each store locked when
    /// first read through `locks` (one per section, in order).
    pub(crate) fn of(
        sections: &[((i32, i32), &'r Section)],
        locks: &'g [Lock<'r>],
        flags: &'g BlockFlags,
        zoom_seed: i64,
        plains: u16,
    ) -> Self {
        let regions = sections.iter().map(|(_, s)| &*s.region).collect();
        let chunks = sections.iter().map(|(k, s)| (*k, s.absent));
        Stores::over(
            chunks,
            Blocks::Lazy(regions, locks),
            flags,
            zoom_seed,
            plains,
        )
    }

    /// `blocks`, the stores of sections with `chunks`, each its key and the
    /// chunks it lacks.
    fn over(
        chunks: impl Iterator<Item = ((i32, i32), u64)> + Clone,
        blocks: Blocks<'g, 'r>,
        flags: &'g BlockFlags,
        zoom_seed: i64,
        plains: u16,
    ) -> Self {
        Stores {
            index: chunks
                .clone()
                .enumerate()
                .map(|(i, (k, _))| (k, i))
                .collect(),
            absent: chunks.map(|(_, absent)| absent).collect(),
            blocks,
            flags,
            zoom_seed,
            plains,
            last: Cell::new(None),
            column: Cell::new(None),
            biome: Cell::new(None),
        }
    }
}

/// A held chunk: its store and its column (None: the store's base profile).
#[derive(Clone, Copy)]
struct Chunk<'g> {
    at: (i32, i32),
    store: &'g ColumnStore,
    column: Option<&'g Column>,
}

impl<'g, 'r> Stores<'g, 'r> {
    fn section(&self, key: (i32, i32)) -> Option<usize> {
        if let Some((k, i)) = self.last.get()
            && k == key
        {
            return Some(i);
        }
        let i = *self.index.get(&key)?;
        self.last.set(Some((key, i)));
        Some(i)
    }

    fn store(&self, chunk: (i32, i32)) -> Option<&'g ColumnStore> {
        Some(self.chunk(chunk)?.store)
    }

    fn chunk(&self, at: (i32, i32)) -> Option<Chunk<'g>> {
        if let Some(c) = self.column.get()
            && c.at == at
        {
            return Some(c);
        }
        let i = self.section(key_of(at))?;
        if self.absent[i] & bit(at) != 0 {
            return None;
        }
        let store = self.blocks.of(i);
        let c = Chunk {
            at,
            store,
            column: store.columns.get(&at),
        };
        self.column.set(Some(c));
        Some(c)
    }

    pub(crate) fn holds(&self, chunk: (i32, i32)) -> bool {
        self.section(key_of(chunk))
            .is_some_and(|i| self.absent[i] & bit(chunk) == 0)
    }
}

impl Level for Stores<'_, '_> {
    fn state(&self, p: [i32; 3]) -> Option<u16> {
        if !(MIN_Y..MIN_Y + HEIGHT as i32).contains(&p[1]) {
            return None;
        }
        let c = self.chunk((p[0] >> 4, p[2] >> 4))?;
        Some(match c.column {
            Some(column) => column.get(p[0], p[1], p[2]),
            None => c.store.layers[(p[1] - MIN_Y) as usize],
        })
    }

    // Where the light is not known yet it reads fully lit, so no monster
    // spawns in the dark it would otherwise read (vanilla spawns only in lit
    // chunks).
    fn light(&self, p: [i32; 3]) -> (u8, u8) {
        self.store((p[0] >> 4, p[2] >> 4))
            .and_then(|s| s.light_at(p[0], p[1], p[2]))
            .unwrap_or((15, 15))
    }

    fn height(&self, map: usize, x: i32, z: i32) -> i32 {
        let Some(Chunk { store, column, .. }) = self.chunk((x >> 4, z >> 4)) else {
            return MIN_Y;
        };
        let mask = 1u8 << map;
        MIN_Y
            + match column {
                Some(column) if map == WORLD_SURFACE => {
                    column.surface((x & 15) as usize, (z & 15) as usize, self.flags) as i32
                }
                Some(column) => valimc_core::column::height(
                    &column.sections,
                    (x & 15) as usize,
                    (z & 15) as usize,
                    self.flags,
                    mask,
                ) as i32,
                None => (0..HEIGHT)
                    .rev()
                    .find(|&y| self.flags.get(store.layers[y]) & mask != 0)
                    .map_or(0, |y| y as i32 + 1),
            }
    }

    fn biome(&self, p: [i32; 3]) -> u16 {
        if let Some((at, biome)) = self.biome.get()
            && at == p
        {
            return biome;
        }
        let quart = valimc_core::worldgen::surface::zoom(self.zoom_seed, p[0], p[1], p[2]);
        let biome = self
            .store((quart.0 >> 2, quart.2 >> 2))
            .and_then(|s| s.noise_biome(quart, self.plains))
            .unwrap_or(self.plains);
        self.biome.set(Some((p, biome)));
        biome
    }
}

// --------------------------------------------------------------- the tick

/// One tick's environment and switches.
#[derive(NifMap)]
struct Request {
    environment: Environment,
    /// `{x, y, z, spectator, creative}`.
    players: Vec<PlayerTerm>,
    /// The world spawn in this dimension.
    respawn: Option<(i32, i32, i32)>,
    /// The `spawn_mobs` rule: chunks spawn at all.
    spawn_mobs: bool,
    /// Monsters spawn (not peaceful, `spawn_monsters`).
    enemies: bool,
    /// The persistent categories spawn this tick (every 400th).
    persistent: bool,
    random: u64,
    finalize: u64,
    /// Spawner blocks work, and the spawner block's state.
    spawners: bool,
    spawner_state: u16,
    /// The spawner minecarts in simulated chunks, by their cell, each with
    /// its running countdown (`delay`).
    carts: Vec<PushedSpawner>,
    /// From this many chunks on, several threads try them.
    shared: usize,
}

/// The tick's spawns, the mobs it discards and those whose idle time
/// restarts (each with its section), the two randoms after it, the
/// spawner blocks' spawns and each spawner minecart's countdown, whether it
/// restarted, and spawns; then the zombies hurt ones called.
type Natural = (
    Vec<Out>,
    Vec<((i32, i32), u32)>,
    (u64, u64),
    Vec<((i32, i32, i32), Vec<Out>)>,
    Vec<(i32, bool, Vec<Out>)>,
    Vec<Called>,
);

/// A zombie another called (VMC-097j): its type, the block it stands on the
/// corner of, and whom it goes for (a player or a mob, by uuid).
type Called = (u16, (i32, i32, i32), (Atom, Vec<u8>));

/// What a native mob counts as: its type and whether the type can come
/// from a bucket (kept from before: a slot's type never changes), its
/// position's chunk, and its category unless persistent or from a bucket.
fn count(rules: &Rules, facts: &Facts, slot: &Slot, before: Option<&Counted>) -> Option<Counted> {
    let (kind, bucketable) = match before {
        Some(b) => (b.kind, b.bucketable),
        None => (
            rules.of(&slot.mob.body.entity_type)?.id,
            slot.mob.body.data.get("from_bucket").is_some(),
        ),
    };
    // A raider in a raid (VMC-044e1, `requiresCustomPersistence`) neither
    // despawns nor counts toward the caps.
    let raiding = valimc_core::mobs::illagers::raider::raid_of(&slot.mob.body.data).is_some();
    // So does a passenger (VMC-044e4, `Mob.requiresCustomPersistence`).
    // And a tame nautilus (VMC-046d3), which touching it made stay anyway.
    let tame = matches!(
        &*slot.mob.body.entity_type,
        nautilus::NAUTILUS | nautilus::ZOMBIE_NAUTILUS
    ) && tamable::tame(&slot.mob.body.data);
    let persistent = slot.mob.body.mob.persistent
        || raiding
        || tame
        || slot.mob.body.mob.riding.is_passenger()
        || bucketable && from_bucket(slot)
        // And a sulfur cube with a block.
        || sulfur_cube::block(&slot.mob.body.mob).is_some()
            && slot.mob.body.entity_type == sulfur_cube::SULFUR_CUBE;
    let category = facts
        .kind(kind)
        .map(|t| t.category)
        .filter(|&c| c != Category::Misc && !persistent)
        .map(|c| c.index() as u8);
    Some(Counted {
        kind,
        category,
        chunk: valimc_core::mobs::section::chunk_of(slot.mob.position),
        persistent,
        bucketable,
    })
}

fn settled(slot: &Slot) -> bool {
    let is = |key| slot.mob.body.data.get(key).and_then(|v| v.as_bool()) == Some(true);
    is("tame") || is("trusting")
}

fn from_bucket(slot: &Slot) -> bool {
    slot.mob
        .body
        .data
        .get("from_bucket")
        .and_then(|v| v.as_bool())
        == Some(true)
}

/// The widest half-width of any type: a body farther than it from a box's
/// chunks cannot overlap it.
fn reach(rules: &Rules) -> f64 {
    static REACH: OnceLock<f64> = OnceLock::new();
    *REACH.get_or_init(|| {
        rules
            .facts
            .entities
            .types
            .iter()
            .map(|t| t.width / 2.0)
            .fold(0.0, f64::max)
    })
}

/// A player as its owner sends it: `{x, y, z, spectator, creative}`.
type PlayerTerm = (f64, f64, f64, bool, bool);

/// The changed mobs worth another thread.
const COUNTED: usize = 1000;

/// Counts what changed in the sections, on several threads where that is much:
/// the mobs that call others, in order, by their section's place.
fn censuses(
    rules: &Rules,
    facts: &Facts,
    guards: &mut [Option<MutexGuard<ms::Inner>>],
) -> Vec<(usize, Vec<i32>)> {
    let sections: Vec<_> = guards
        .iter_mut()
        .enumerate()
        .filter_map(|(at, guard)| Some((at, Mutex::new(&mut guard.as_mut()?.section))))
        .collect();
    let changed = |s: &Mutex<&mut MobSection>| s.lock().map_or(0, |s| s.changed());
    let changed: usize = sections.iter().map(|(_, s)| changed(s)).sum();
    let helpers = Helpers::ask(changed / COUNTED);
    let calling = share(helpers.0, sections.len(), |next| {
        let mut all = Vec::new();
        while let Some(i) = next() {
            let (at, section) = &sections[i];
            let calling = RefCell::new(Vec::new());
            let mut section = section.lock().unwrap_or_else(PoisonError::into_inner);
            section.census(|id, slot, before| {
                if !slot.mob.body.mob.calls.is_empty() {
                    calling.borrow_mut().push(id);
                }
                count(rules, facts, slot, before)
            });
            let mut calling = calling.into_inner();
            if !calling.is_empty() {
                calling.sort_unstable();
                all.push((*at, calling));
            }
        }
        all
    });
    let mut calling = calling.concat();
    calling.sort_unstable();
    calling
}

/// What the tries of a tick read of a section, on any thread.
struct Part<'a> {
    key: (i32, i32),
    simulated: u64,
    absent: u64,
    bodies: &'a [Aabb],
    areas: &'a Areas,
    mobs: Option<&'a MobSection>,
}

/// Whether `b` overlaps one of the bodies `parts` keep: the owners' living
/// entities and the native mobs.
fn meets(parts: &[Part], level: &Stores, b: &Aabb) -> bool {
    let rules = ms::rules().ok();
    let r = rules.as_ref().map_or(0.0, |rules| reach(rules));
    let [x0, _, z0, x1, _, z1] = b.to_array();
    let chunk = |x: f64, z: f64| ((x.floor() as i32) >> 4, (z.floor() as i32) >> 4);
    let (c0, c1) = (chunk(x0 - r, z0 - r), chunk(x1 + r, z1 + r));
    let (k0, k1) = (key_of(c0), key_of(c1));
    for kx in k0.0..=k1.0 {
        for kz in k0.1..=k1.1 {
            let Some(i) = level.index.get(&(kx, kz)).copied() else {
                continue;
            };
            if parts[i].bodies.iter().any(|o| overlaps(b, o)) {
                return true;
            }
            let (Some(section), Some(rules)) = (parts[i].mobs, &rules) else {
                continue;
            };
            let chunks = (c0.0..=c1.0).flat_map(|cx| (c0.1..=c1.1).map(move |cz| (cx, cz)));
            for id in section.in_chunks(chunks.filter(|&c| key_of(c) == (kx, kz))) {
                let Some(slot) = section.get(id) else {
                    continue;
                };
                let kind = section.census_read().get(id).map(|c| c.kind as usize);
                let Some(ty) = kind.and_then(|k| rules.facts.entities.types.get(k)) else {
                    continue;
                };
                let [x, y, z] = slot.mob.position;
                let half = ty.width / 2.0;
                let (low, high) = ([x - half, y, z - half], [x + half, y + ty.height, z + half]);
                let body = [low[0], low[1], low[2], high[0], high[1], high[2]];
                if overlaps(b, &Aabb::from_array(body)) {
                    return true;
                }
            }
        }
    }
    false
}

/// `run` over the group's resident inputs as a spawn reads them: the facts,
/// the sections, their native mobs, the level and the world made of them, and
/// the zombies that call others. A call `run` leaves waits for the next.
fn resident<T>(
    env: Env,
    world: &MobWorldRes,
    environment: &Environment,
    players: &[PlayerTerm],
    run: impl FnOnce(
        &'static Facts,
        &[((i32, i32), &Section)],
        &[Part],
        &Stores,
        &World,
        &mut After,
    ) -> Result<T, String>,
) -> Result<T, String> {
    let facts = SPAWN.get().ok_or("spawn facts not installed")?;
    let flags = crate::facts::FLAGS
        .get()
        .ok_or("block facts not installed")?;
    let inner = owned_world(env, world).map_err(|_| "not the world's owner")?;
    let sections: Vec<((i32, i32), &Section)> =
        inner.spawn.sections.iter().map(|(&k, s)| (k, s)).collect();
    let rules = if sections.iter().any(|(_, s)| s.native.is_some()) {
        Some(ms::rules().map_err(|_| "mob facts not installed")?)
    } else {
        None
    };
    // The native sections, their censuses refreshed.
    let mut guards = Vec::with_capacity(sections.len());
    for (_, s) in &sections {
        let guard = match &s.native {
            Some(native) => Some(ms::read(native).map_err(|_| "poisoned mobs")?),
            None => None,
        };
        guards.push(guard);
    }
    // The zombies a hurt since the last tick made call others (VMC-097j): a
    // hurt mob was changed, so the census meets it.
    let mut calls: Vec<Caller> = Vec::new();
    if let Some(rules) = &rules {
        for (at, calling) in censuses(rules, facts, &mut guards) {
            let Some(guard) = guards[at].as_mut() else {
                continue;
            };
            let section = &mut guard.section;
            let calling = calling.into_iter();
            calls.extend(calling.filter_map(|id| Caller::take(rules, section, at, id)));
        }
    }
    let locks: Vec<Lock> = sections.iter().map(|_| OnceCell::new()).collect();
    let level = Stores::of(
        &sections,
        &locks,
        flags,
        environment.zoom_seed,
        facts.plains,
    );
    let players: Vec<Player> = players
        .iter()
        .map(|&(x, y, z, spectator, creative)| Player {
            pos: [x, y, z],
            spectator,
            creative,
        })
        .collect();
    let player_boxes = players
        .iter()
        .map(|p| {
            let [x, y, z] = p.pos;
            Aabb::from_array([x - 0.3, y, z - 0.3, x + 0.3, y + 1.8, z + 0.3])
        })
        .collect();
    let parts: Vec<Part> = sections
        .iter()
        .zip(&guards)
        .map(|((key, s), guard)| Part {
            key: *key,
            simulated: s.simulated,
            absent: s.absent,
            bodies: &s.bodies,
            areas: &s.areas,
            mobs: guard.as_ref().map(|g| &g.section),
        })
        .collect();
    let resident_bodies = |b: &Aabb| meets(&parts, &level, b);
    let world = spawn::world(
        &level,
        environment,
        players,
        player_boxes,
        Some(&resident_bodies),
    )?;
    let mut after = After {
        calls,
        met: Vec::new(),
    };
    let result = run(facts, &sections, &parts, &level, &world, &mut after);
    for caller in after.calls {
        if let Some(guard) = guards[caller.section].as_mut() {
            caller.settle(&mut guard.section);
        }
    }
    for (at, id) in after.met {
        if let Some(guard) = guards[at].as_mut()
            && let Some(slot) = guard.section.peek_kept(id)
        {
            slot.idle = 0;
        }
    }
    result
}

fn natural(env: Env, world: &MobWorldRes, request: Request) -> Result<Natural, String> {
    resident(
        env,
        world,
        &request.environment,
        &request.players,
        |facts, sections, parts, level, world, after| {
            spawns(&request, facts, sections, parts, level, world, after)
        },
    )
}

/// The charges of the mobs `parts` keep.
fn charges(parts: &[Part], level: &Stores, world: &World) -> Charges {
    let charged = &world.facts.charged;
    let mut out = Charges::new();
    for section in parts.iter().filter_map(|p| p.mobs) {
        let mut ids: Vec<(i32, u16)> = section
            .census_read()
            .entries()
            .filter(|(_, c)| c.category.is_some() && charged.contains(&c.kind))
            .map(|(id, c)| (id, c.kind))
            .collect();
        ids.sort_unstable();
        for (id, kind) in ids {
            let Some(slot) = section.get(id) else {
                continue;
            };
            let at = slot.mob.position.map(|v| v.floor() as i32);
            if !level.holds((at[0] >> 4, at[2] >> 4)) {
                continue;
            }
            if let Some(&(_, c)) = world.mobs(at).costs.get(&kind)
                && c != 0.0
            {
                out.push((at, c));
            }
        }
    }
    out
}

/// Whether the entities of chunk `c` tick.
fn ticking(parts: &[Part], level: &Stores, world: &World, c: (i32, i32)) -> bool {
    let simulated = level.section(key_of(c));
    let [x, z] = [c.0 * 16, c.1 * 16].map(f64::from);
    simulated.is_some_and(|i| parts[i].simulated & !parts[i].absent & bit(c) != 0)
        && world.within_border(x, z)
        && world.within_border(x + 15.0, z + 15.0)
}

/// The chunks a thread tries at a time, some 100 µs.
const RUN: usize = 256;

/// The chunks worth another thread.
const WORTH: usize = 1024;

/// What one try spawned: the chunk and the category it tried, and its packs.
type Tried = ((i32, i32), Category, Vec<Spawned>);

/// The tries of many chunks, on several threads: each run of chunks has a
/// random of its own and sees the counts and bodies the tick started with, and
/// what they spawn is let in one after another, as the caps and the bodies
/// then allow. A tick spawns few, so hardly any is turned away.
struct Tries<'a> {
    request: &'a Request,
    parts: &'a [Part<'a>],
    stores: Vec<&'a ColumnStore>,
    flags: &'a BlockFlags,
    world: spawn::Shared,
    /// `SpawnState::resident`'s.
    counts: (i32, [i32; 8], Vec<[i32; 8]>),
    categories: &'a [Category],
}

impl Tries<'_> {
    fn run(&self, chunks: &[(i32, i32)], tick: &mut Tick) -> Result<(), String> {
        let runs: Vec<_> = chunks
            .chunks(RUN)
            .map(|run| (run, tick.random.next_long()))
            .collect();
        let made: Vec<OnceLock<Vec<Tried>>> = runs.iter().map(|_| OnceLock::new()).collect();
        let helpers = Helpers::ask(chunks.len() / WORTH);
        let failed = share(helpers.0, runs.len(), |next| {
            self.work(next, |i| runs[i], |i, tried| drop(made[i].set(tried)))
        });
        drop(helpers);
        failed.into_iter().collect::<Result<(), String>>()?;
        for (chunk, category, spawned) in
            made.into_iter().filter_map(OnceLock::into_inner).flatten()
        {
            tick.admit(chunk, category, spawned);
        }
        Ok(())
    }

    /// One thread's: the runs `next` gives, each what `run` says, to `done`.
    fn work<'c>(
        &self,
        next: &dyn Fn() -> Option<usize>,
        run: impl Fn(usize) -> (&'c [(i32, i32)], i64),
        done: impl Fn(usize, Vec<Tried>),
    ) -> Result<(), String> {
        let env = &self.request.environment;
        let level = Stores::over(
            self.parts.iter().map(|p| (p.key, p.absent)),
            Blocks::Lent(self.stores.clone()),
            self.flags,
            env.zoom_seed,
            self.world.plains(),
        );
        let bodies = |b: &Aabb| meets(self.parts, &level, b);
        let world = self.world.world(&level, env, Some(&bodies))?;
        let load = || charges(self.parts, &level, &world);
        let ticking = |c: (i32, i32)| ticking(self.parts, &level, &world, c);
        let areas = SectionAreas {
            level: &level,
            parts: self.parts,
        };
        let before = world.bodies.borrow().len();
        while let Some(i) = next() {
            let (chunks, seed) = run(i);
            let (spawnable, counts, local) = self.counts.clone();
            let mut tick = Tick {
                world: &world,
                state: SpawnState::resident(spawnable, counts, local, &load),
                random: Random::legacy(seed),
                spawned: Vec::new(),
                ticking: &ticking,
                respawn: self.request.respawn.map(|(x, y, z)| [x, y, z]),
                caps: true,
                structures: &areas,
            };
            let mut finalize = Random::legacy(tick.random.next_long());
            let mut tried = Vec::new();
            for &chunk in chunks.iter().filter(|&&c| ticking(c)) {
                for &category in self.categories {
                    tick.chunk(chunk, &[category], &mut Drawn(&mut finalize));
                    if !tick.spawned.is_empty() {
                        tried.push((chunk, category, std::mem::take(&mut tick.spawned)));
                    }
                }
            }
            world.bodies.borrow_mut().truncate(before);
            done(i, tried);
        }
        Ok(())
    }
}

/// What `checkDespawn` does to a mob, or what it asks where a draw decides.
#[derive(Clone)]
enum Leaving {
    Is(Despawn),
    Drawn(&'static TypeFacts, [f64; 3], spawner::Stay),
}

/// The sections whose mobs one thread looks at as fast as another starts.
const WATCHED: usize = 40;

/// The mobs whose `checkDespawn` does something or needs a draw, by the place
/// of their section. Most need neither, so several threads look at them all.
fn leaving(
    facts: &'static Facts,
    sections: &[((i32, i32), &Section)],
    parts: &[Part],
    watch: &spawner::Watch,
) -> Vec<(usize, Vec<(i32, Leaving)>)> {
    // A section itself holds what only the owner reads.
    let simulated: Vec<u64> = sections.iter().map(|(_, s)| s.simulated).collect();
    let helpers = Helpers::ask((parts.len() / WATCHED).saturating_sub(1));
    let found = share(helpers.0, parts.len(), |next| {
        let mut found = Vec::new();
        while let Some(at) = next() {
            let Some(section) = parts[at].mobs else {
                continue;
            };
            let leaving = section_leaving(facts, section, (parts[at].key, simulated[at]), watch);
            if !leaving.is_empty() {
                found.push((at, leaving));
            }
        }
        found
    });
    let mut found = found.concat();
    found.sort_unstable_by_key(|(at, _)| *at);
    found
}

/// Those of one section, in id order, whose chunk simulates.
fn section_leaving(
    facts: &'static Facts,
    section: &MobSection,
    (key, simulated): ((i32, i32), u64),
    watch: &spawner::Watch,
) -> Vec<(i32, Leaving)> {
    let clamp = |v: i64| v.clamp(i32::MIN as i64, i32::MAX as i64) as i32;
    let census = section.census_read();
    let mut found = Vec::new();
    for (id, slot) in section.slots() {
        if key_of(slot.chunk) != key || simulated & bit(slot.chunk) == 0 {
            continue;
        }
        let Some(c) = census.get(id) else {
            continue;
        };
        let Some(kind) = facts.kind(c.kind) else {
            continue;
        };
        if !valimc_core::mobs::living::mob::alive(&slot.mob.body.mob) {
            continue;
        }
        let (idle, lived) = section.counters(slot);
        // A tame cat and an ocelot that trusts someone never leave
        // (their `removeWhenFarAway`), however old.
        let lived = if settled(slot) { 0 } else { lived };
        let flag = |key| {
            let value = slot.mob.body.data.get(key);
            value.and_then(valimc_core::mobs::term::Value::as_bool) == Some(true)
        };
        let stay = spawner::Stay {
            persistent: c.persistent,
            idle: clamp(idle),
            lived: clamp(lived),
            patrolling: flag("patrolling"),
            jockey: flag("jockey"),
        };
        let mut asked = false;
        let drawn = || {
            asked = true;
            false
        };
        let pos = slot.mob.position;
        let does = spawner::despawn(watch, kind, pos, stay, drawn);
        if asked {
            found.push((id, Leaving::Drawn(kind, pos, stay)));
        } else if does == Despawn::Discard || does == Despawn::Reset && stay.idle > 0 {
            found.push((id, Leaving::Is(does)));
        }
    }
    found
}

fn spawns(
    request: &Request,
    facts: &'static Facts,
    sections: &[((i32, i32), &Section)],
    parts: &[Part],
    level: &Stores,
    world: &World,
    after: &mut After,
) -> Result<Natural, String> {
    let mut random = Random::legacy_at(request.random);
    let spawning = request.spawn_mobs && request.enemies;
    let mut called = Vec::new();
    for caller in after.calls.iter_mut() {
        let Some(kind) = facts.kind(caller.kind) else {
            continue;
        };
        for target in std::mem::take(&mut caller.targets) {
            let (at, chance) = (caller.at, caller.chance);
            let own = &mut caller.random;
            let to = reinforce::answer(world, kind, at, chance, spawning, own, &mut random);
            let Some([x, y, z]) = to else { continue };
            caller.answered();
            let corner = [x, y, z].map(f64::from);
            world
                .bodies
                .borrow_mut()
                .push(World::body(kind, corner[0], corner[1], corner[2]));
            let of = match target.kind {
                RefKind::Player => atoms::player(),
                _ => atoms::mob(),
            };
            called.push((caller.kind, (x, y, z), (of, target.uuid.to_vec())));
        }
    }
    // `createState`: the categories' counts and each player's local
    // counts; the charges when a spawn needs them.
    let mut counts = [0i32; 8];
    let mut local = vec![[0i32; 8]; world.players.len()];
    let mut add = |chunk: (i32, i32), n: &[u32; 8]| {
        for (c, &v) in n.iter().enumerate() {
            counts[c] += v as i32;
        }
        for i in spawner::near(world, chunk) {
            for (c, &v) in n.iter().enumerate() {
                local[i][c] += v as i32;
            }
        }
    };
    for section in parts.iter().filter_map(|p| p.mobs) {
        for (chunk, n) in section.census_read().by_chunk() {
            if level.holds(chunk) {
                add(chunk, n);
            }
        }
    }
    let load = || charges(parts, level, world);
    let state = SpawnState::resident(spawner::spawnable_chunks(world), counts, local, &load);
    let categories = spawner::categories(world, &state, request.enemies, request.persistent);
    let ticking = |c: (i32, i32)| ticking(parts, level, world, c);
    let areas = SectionAreas { level, parts };
    let mut tick = Tick {
        world,
        state,
        random,
        spawned: Vec::new(),
        ticking: &ticking,
        respawn: request.respawn.map(|(x, y, z)| [x, y, z]),
        caps: true,
        structures: &areas,
    };
    // `collectSpawningChunks` then `Util.shuffle` with the level random.
    // Each gets a tick older for whom players stay near (VMC-097j).
    let mut chunks: Vec<(i32, i32)> = Vec::new();
    for (key, s) in sections {
        for c in chunks_of(*key, s.simulated) {
            if level.holds(c) && spawner::near(world, c).next().is_some() {
                s.region.inhabit(c);
                chunks.push(c);
            }
        }
    }
    chunks.sort_unstable();
    spawner::shuffle(&mut chunks, &mut tick.random);
    let mut finalize = Random::legacy_at(request.finalize);
    if request.spawn_mobs && !categories.is_empty() {
        if chunks.len() < request.shared {
            for chunk in chunks {
                if ticking(chunk) {
                    tick.chunk(chunk, &categories, &mut Drawn(&mut finalize));
                }
            }
        } else {
            let tries = Tries {
                request,
                parts,
                stores: (0..parts.len()).map(|i| level.blocks.of(i)).collect(),
                flags: level.flags,
                world: spawn::Shared::of(world),
                counts: (tick.state.spawnable, tick.state.counts, tick.state.local()),
                categories: &categories,
            };
            tries.run(&chunks, &mut tick)?;
        }
    }
    // `checkDespawn`, after the spawning as vanilla's entity tick: section by
    // section in id order.
    let mut discarded = Vec::new();
    for (at, leaving) in leaving(facts, sections, parts, &world.watch()) {
        for (id, met) in leaving {
            let met = match met {
                Leaving::Is(met) => met,
                Leaving::Drawn(kind, pos, stay) => {
                    let drawn = || finalize.next_int_bounded(800) == 0;
                    spawner::despawn(&world.watch(), kind, pos, stay, drawn)
                }
            };
            match met {
                Despawn::Discard => discarded.push((sections[at].0, id as u32)),
                Despawn::Reset => after.met.push((at, id)),
                Despawn::Keep => {}
            }
        }
    }
    let mut random = tick.random;
    let spawned: Vec<Out> = tick.spawned.iter().map(spawn::out).collect();
    // Spawner blocks tick after the entities (`tickBlockEntities`): they
    // count the mobs left and the tick's natural spawns. Out of a simulated
    // chunk a countdown starts again from the saved one.
    let mut requested: Vec<(usize, usize)> = Vec::new();
    for (i, (_, s)) in sections.iter().enumerate() {
        for (j, spawner) in s.spawners.iter().enumerate() {
            let chunk = (spawner.pos[0] >> 4, spawner.pos[2] >> 4);
            if s.simulated & bit(chunk) == 0 || s.absent & bit(chunk) != 0 {
                spawner.delay.set(None);
            } else if request.spawners {
                requested.push((i, j));
            }
        }
    }
    let mut ticked = Vec::new();
    requested.retain(|&(i, j)| {
        let spawner = &sections[i].1.spawners[j];
        let range = spawner.config.player_range as f64;
        let [x, y, z] = spawner.pos.map(|v| v as f64 + 0.5);
        world.players.iter().any(|p| {
            let d = (p.pos[0] - x).powi(2) + (p.pos[1] - y).powi(2) + (p.pos[2] - z).powi(2);
            !p.spectator && d < range * range
        }) && level.state(spawner.pos) == Some(request.spawner_state)
    });
    let mut carts = Vec::with_capacity(request.carts.len());
    if !requested.is_empty() || !request.carts.is_empty() {
        requested.sort_by_key(|&(i, j)| sections[i].1.spawners[j].pos);
        let gone: HashSet<((i32, i32), u32)> = discarded.iter().copied().collect();
        let mut mobs: block_spawner::Mobs = Vec::new();
        let mut push = |kind: u16, (x, y, z): (f64, f64, f64)| {
            if let Some(t) = facts.kind(kind) {
                mobs.push((kind, World::body(t, x, y, z)));
            }
        };
        for (key, section) in parts.iter().filter_map(|p| Some((p.key, p.mobs?))) {
            for (id, slot) in section.slots() {
                let Some(c) = section.census_read().get(id) else {
                    continue;
                };
                if !gone.contains(&(key, id as u32)) {
                    let [x, y, z] = slot.mob.position;
                    push(c.kind, (x, y, z));
                }
            }
        }
        for s in &tick.spawned {
            push(s.kind, (s.pos[0], s.pos[1], s.pos[2]));
        }
        // A spawner minecart (`MinecartSpawner.tick`), an entity, comes first.
        for p in &request.carts {
            let kept = spawner_of(p, None);
            let mut spawner = block_spawner::Spawner {
                pos: kept.pos,
                delay: kept.saved,
                config: kept.config,
            };
            let mut out = block_spawner::Ticked::default();
            if request.spawners {
                out = block_spawner::tick(
                    world,
                    &mut spawner,
                    &mut mobs,
                    &mut random,
                    &mut |_, _| {},
                );
            }
            carts.push((
                spawner.delay,
                out.delayed,
                out.spawned.iter().map(spawn::out).collect(),
            ));
        }
        for (i, j) in requested {
            let kept = &sections[i].1.spawners[j];
            let mut spawner = block_spawner::Spawner {
                pos: kept.pos,
                delay: kept.delay.get().unwrap_or(kept.saved),
                config: kept.config,
            };
            let out =
                block_spawner::tick(world, &mut spawner, &mut mobs, &mut random, &mut |_, _| {});
            kept.delay.set(Some(spawner.delay));
            if !out.spawned.is_empty() {
                let [x, y, z] = kept.pos;
                ticked.push(((x, y, z), out.spawned.iter().map(spawn::out).collect()));
            }
        }
    }
    Ok((
        spawned,
        discarded,
        (
            random.legacy_state().unwrap_or(0),
            finalize.legacy_state().unwrap_or(0),
        ),
        ticked,
        carts,
        called,
    ))
}

/// What a run leaves to do in the sections it only read.
struct After {
    calls: Vec<Caller>,
    /// The mobs a player came near, by section and id: their idle time
    /// starts again.
    met: Vec<(usize, i32)>,
}

/// A zombie that calls others (VMC-097j), out of its section while the
/// group's bodies are read.
struct Caller {
    /// Its section's place in the list, and its id there.
    section: usize,
    id: i32,
    kind: u16,
    at: [f64; 3],
    /// Its `spawn_reinforcements`, and what its calls took off it in all.
    chance: f64,
    charge: f64,
    answered: bool,
    random: LegacyRandom,
    targets: Vec<Ref>,
}

impl Caller {
    fn take(rules: &Rules, mobs: &mut MobSection, section: usize, id: i32) -> Option<Caller> {
        let slot = mobs.get_mut(id)?;
        let targets = std::mem::take(&mut slot.mob.body.mob.calls);
        let (uuid, at) = (slot.mob.uuid, slot.mob.position);
        let kind = rules.of(&slot.mob.body.entity_type)?.id;
        let mob = &mut slot.mob.body.mob;
        let chance = attribute(rules.facts, kind, mob, SPAWN_REINFORCEMENTS);
        let kept = mob.attributes.get(SPAWN_REINFORCEMENTS);
        let charge = kept.and_then(|e| e.modifiers.iter().find(|m| m.id == reinforce::CALLER));
        Some(Caller {
            section,
            id,
            kind,
            at,
            chance,
            charge: charge.map_or(0.0, |m| m.amount.as_f64()),
            answered: false,
            random: *combat::random(mob, &uuid),
            targets,
        })
    }

    /// The caller's charge once one came.
    fn answered(&mut self) {
        self.charge -= reinforce::CALLER_COST;
        self.chance = (self.chance - reinforce::CALLER_COST).max(0.0);
        self.answered = true;
    }

    /// Back in its section, with its random as the call left it.
    fn settle(self, mobs: &mut MobSection) {
        let Some(slot) = mobs.get_mut(self.id) else {
            return;
        };
        let uuid = slot.mob.uuid;
        let mob = &mut slot.mob.body.mob;
        *combat::random(mob, &uuid) = self.random;
        mob.calls = self.targets;
        if self.answered {
            let (id, charge) = (reinforce::CALLER, self.charge);
            add_modifier(mob, SPAWN_REINFORCEMENTS, id, charge, 0);
        }
    }
}

/// The kept starts of the group's sections, each chunk's in its section.
struct SectionAreas<'a, 'g, 'r> {
    level: &'a Stores<'g, 'r>,
    parts: &'a [Part<'a>],
}

impl Kept for SectionAreas<'_, '_, '_> {
    fn kept(&self, chunk: (i32, i32)) -> &[Area] {
        self.level
            .section(key_of(chunk))
            .and_then(|i| self.parts[i].areas.get(&chunk))
            .map_or(&[], Vec::as_slice)
    }
}

/// A point of a box or a body.
pub(crate) type Corner = (f64, f64, f64);

/// A trial spawner's next mob, as its machine asks for it (VMC-034u).
#[derive(NifMap)]
pub(crate) struct TrialMob {
    kind: u16,
    at: Corner,
    /// Width and height where its spawn data sets them.
    size: Option<(f64, f64)>,
    /// `custom_spawn_rules`: the block and sky light it takes.
    light: Option<((i32, i32), (i32, i32))>,
}

impl TrialMob {
    pub(crate) fn attempt(&self, world: &World, random: u64) -> (Option<f64>, u64) {
        let mut random = Random::legacy_at(random);
        let (x, y, z) = self.at;
        let mob = trial_spawner::Attempt {
            kind: self.kind,
            at: [x, y, z],
            size: self.size,
            light: self.light.map(|(block, sky)| [block, sky]),
        };
        let yaw = trial_spawner::attempt(world, &mob, &mut random);
        (yaw.map(f64::from), random.legacy_state().unwrap_or(0))
    }
}

/// Whether a trial spawner's `mob` fits among the group's resident inputs:
/// its yaw or nil, and the level's random after the draws. One spot's checks.
#[rustler::nif]
fn mob_world_trial_mob(
    env: Env,
    world: ResourceArc<MobWorldRes>,
    environment: Environment,
    players: Vec<PlayerTerm>,
    mob: TrialMob,
    random: u64,
) -> NifResult<(Atom, (Option<f64>, u64))> {
    crate::reply(resident(
        env,
        &world,
        &environment,
        &players,
        |_, _, _, _, world, _| Ok(mob.attempt(world, random)),
    ))
}

/// One tick of the group's natural spawning over its resident inputs (see
/// the module); a normal NIF, its dirty twin for many simulated chunks.
#[rustler::nif]
fn mob_world_spawn(
    env: Env,
    world: ResourceArc<MobWorldRes>,
    request: Request,
) -> NifResult<(Atom, Natural)> {
    crate::reply(natural(env, &world, request))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn mob_world_spawn_dirty(
    env: Env,
    world: ResourceArc<MobWorldRes>,
    request: Request,
) -> NifResult<(Atom, Natural)> {
    crate::reply(natural(env, &world, request))
}
