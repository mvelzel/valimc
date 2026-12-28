//! The Region resource: one per 8 × 8 section, holding its column store. Only
//! the process that owns it may change it (`with_owned`): the one that created
//! it, until it hands the section to another group process (`region_give`,
//! VMC-077j).
//!
//! Positions travel as packed big-endian binaries: a position is
//! `<<x::32-signed, y::32-signed, z::32-signed>>`, a block read at a position
//! adds `<<state::16>>`, a change to write `<<state::32>>` (so an out-of-range
//! state is refused, not wrapped).

use crate::facts::FLAGS;
use crate::{atoms, bytes, done};
use rustler::{Atom, Binary, Encoder, Env, LocalPid, NewBinary, NifResult, ResourceArc, Term};
use std::sync::Mutex;
use std::sync::atomic::{AtomicI64, Ordering::Relaxed};
use valimc_core::column::HEIGHT;
use valimc_core::{ColumnStore, StoreError};

pub struct Region {
    owner: Mutex<LocalPid>,
    pub(crate) store: Mutex<ColumnStore>,
    /// The chunk snapshots it last published (`snapshot_publish`), which
    /// its group's native mob sections read their blocks from (VMC-081d).
    pub(crate) published: Mutex<Published>,
    /// The ticks players spent near each chunk (VMC-097j), from its first.
    inhabited: Inhabited,
}

/// Each chunk's `inhabitedTime`: the group's spawning counts it, what makes
/// a place harder reads it.
struct Inhabited {
    first: (i32, i32),
    size: i32,
    ticks: Box<[AtomicI64]>,
}

impl Region {
    fn inhabitant(&self, chunk: (i32, i32)) -> Option<&AtomicI64> {
        let Inhabited { first, size, ticks } = &self.inhabited;
        let (x, z) = (chunk.0 - first.0, chunk.1 - first.1);
        ((0..*size).contains(&x) && (0..*size).contains(&z))
            .then(|| &ticks[(x * size + z) as usize])
    }

    /// The ticks players spent near `chunk`.
    pub(crate) fn inhabited(&self, chunk: (i32, i32)) -> i64 {
        self.inhabitant(chunk).map_or(0, |t| t.load(Relaxed))
    }

    /// A tick with a player near `chunk` (`incrementInhabitedTime`).
    pub(crate) fn inhabit(&self, chunk: (i32, i32)) {
        if let Some(ticks) = self.inhabitant(chunk) {
            ticks.fetch_add(1, Relaxed);
        }
    }
}

/// The ticks players spent near the section's chunks, those near which some
/// were: `[{{cx, cz}, ticks}]`.
#[rustler::nif]
fn region_inhabited(region: ResourceArc<Region>) -> Vec<((i32, i32), i64)> {
    let Inhabited { first, size, ticks } = &region.inhabited;
    ticks
        .iter()
        .enumerate()
        .map(|(i, t)| (i as i32, t.load(Relaxed)))
        .filter(|&(_, t)| t > 0)
        .map(|(i, t)| ((first.0 + i / size, first.1 + i % size), t))
        .collect()
}

/// Sets those ticks, as stored.
#[rustler::nif]
fn region_inhabited_set(
    env: Env,
    region: ResourceArc<Region>,
    chunks: Vec<((i32, i32), i64)>,
) -> NifResult<Atom> {
    done(with_owned(env, &region, |_| {
        for (chunk, ticks) in chunks {
            let kept = region.inhabitant(chunk).ok_or(atoms::out_of_region())?;
            kept.store(ticks.max(0), Relaxed);
        }
        Ok(())
    }))
}

/// A region's latest published snapshot per chunk, and how many
/// publications changed them.
#[derive(Default)]
pub(crate) struct Published {
    pub(crate) revision: u64,
    pub(crate) chunks:
        std::collections::HashMap<(i32, i32), ResourceArc<crate::snapshot::Snapshot>>,
}

#[rustler::resource_impl]
impl rustler::Resource for Region {}

pub(crate) fn error(e: StoreError) -> Atom {
    match e {
        StoreError::OutOfRegion => atoms::out_of_region(),
        StoreError::InvalidY => atoms::invalid_y(),
        StoreError::InvalidState => atoms::invalid_state(),
        StoreError::MemoryBudget => atoms::memory_budget(),
    }
}

/// A region owned by the calling process. `layers` is 384 big-endian u16
/// states, bottom (y = -64) first.
#[rustler::nif]
fn region_new(
    env: Env,
    cx: i32,
    cz: i32,
    size: i32,
    layers: Binary,
    budget: usize,
) -> Result<ResourceArc<Region>, Atom> {
    let bytes = layers.as_slice();
    if bytes.len() != HEIGHT * 2 || size <= 0 || size > 64 {
        return Err(atoms::invalid_layers());
    }
    let flags = FLAGS.get().ok_or(atoms::flags_missing())?;
    let mut base = Box::new([0u16; HEIGHT]);
    for (i, pair) in bytes.as_chunks::<2>().0.iter().enumerate() {
        let state = u16::from_be_bytes(*pair);
        if !flags.valid(state as u32) {
            return Err(atoms::invalid_layers());
        }
        base[i] = state;
    }
    let store = ColumnStore::new((cx, cz), size, base, budget);
    Ok(ResourceArc::new(Region {
        owner: Mutex::new(env.pid()),
        store: Mutex::new(store),
        published: Mutex::new(Published::default()),
        inhabited: Inhabited {
            first: (cx, cz),
            size,
            ticks: (0..size * size).map(|_| AtomicI64::new(0)).collect(),
        },
    }))
}

/// Hand the section to `to` (VMC-077j): from now on only `to` may change it.
/// Only the current owner may.
#[rustler::nif]
fn region_give(env: Env, region: ResourceArc<Region>, to: LocalPid) -> NifResult<Atom> {
    done((|| {
        let mut owner = region.owner.lock().map_err(|_| atoms::poisoned())?;
        if env.pid() != *owner {
            return Err(atoms::not_owner());
        }
        *owner = to;
        Ok(())
    })())
}

/// Read the store (any process: reads change nothing).
pub(crate) fn with_store<T>(
    region: &Region,
    f: impl FnOnce(&mut ColumnStore) -> Result<T, Atom>,
) -> Result<T, Atom> {
    let mut guard = region.store.lock().map_err(|_| atoms::poisoned())?;
    f(&mut guard)
}

/// Change the store: only its owner may.
pub(crate) fn with_owned<T>(
    env: Env,
    region: &Region,
    f: impl FnOnce(&mut ColumnStore) -> Result<T, Atom>,
) -> Result<T, Atom> {
    if env.pid() != *region.owner.lock().map_err(|_| atoms::poisoned())? {
        return Err(atoms::not_owner());
    }
    with_store(region, f)
}

/// Packed positions (see the module doc).
fn positions(packed: &[u8]) -> Result<impl Iterator<Item = (i32, i32, i32)> + '_, Atom> {
    let (records, rest) = packed.as_chunks::<12>();
    if !rest.is_empty() {
        return Err(atoms::invalid_positions());
    }
    Ok(records.iter().map(|r| {
        let at = |i: usize| i32::from_be_bytes([r[i], r[i + 1], r[i + 2], r[i + 3]]);
        (at(0), at(4), at(8))
    }))
}

/// Blocks at positions as packed `{x, y, z, state}` records.
pub(crate) fn packed_blocks<'a>(env: Env<'a>, blocks: &[(i32, i32, i32, u16)]) -> Binary<'a> {
    let mut out = NewBinary::new(env, blocks.len() * 14);
    for (record, (x, y, z, state)) in out
        .as_mut_slice()
        .as_chunks_mut::<14>()
        .0
        .iter_mut()
        .zip(blocks)
    {
        record[0..4].copy_from_slice(&x.to_be_bytes());
        record[4..8].copy_from_slice(&y.to_be_bytes());
        record[8..12].copy_from_slice(&z.to_be_bytes());
        record[12..14].copy_from_slice(&state.to_be_bytes());
    }
    out.into()
}

/// Whether any of its blocks may be a portal's (`CellCounts::may_hold`).
#[rustler::nif]
fn region_may_hold_portals(region: ResourceArc<Region>) -> Result<bool, Atom> {
    with_store(&region, |store| {
        Ok(store.cells.may_hold(valimc_core::cell_count::PORTAL))
    })
}

/// The states at packed positions, as big-endian u16 in input order.
#[rustler::nif]
fn get_blocks<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    positions_bin: Binary,
) -> Result<Binary<'a>, Atom> {
    let positions = positions(positions_bin.as_slice())?;
    let mut out = NewBinary::new(env, positions_bin.len() / 6);
    with_store(&region, |store| {
        for (bytes, (x, y, z)) in out
            .as_mut_slice()
            .as_chunks_mut::<2>()
            .0
            .iter_mut()
            .zip(positions)
        {
            *bytes = store.get(x, y, z).map_err(error)?.to_be_bytes();
        }
        Ok(())
    })?;
    Ok(out.into())
}

/// The states of a box (`ColumnStore::read_box`), as big-endian u16 x fastest,
/// then y, then z; at most 32,768 cells, so a call stays well under 1 ms.
#[rustler::nif]
fn read_box<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    min: (i32, i32, i32),
    max: (i32, i32, i32),
) -> Result<Binary<'a>, Atom> {
    let cells = (i64::from(max.0) - i64::from(min.0) + 1)
        * (i64::from(max.1) - i64::from(min.1) + 1)
        * (i64::from(max.2) - i64::from(min.2) + 1);
    if !(1..=32_768).contains(&cells) {
        return Err(atoms::invalid_positions());
    }
    let states = with_store(&region, |store| store.read_box(min, max).map_err(error))?;
    Ok(be_u16(env, &states))
}

/// Apply packed `{x, y, z, state::32}` changes, all or none
/// (`Valimc.Native.dispatch/3` picks this or the dirty twin).
#[rustler::nif]
fn set_blocks(env: Env, region: ResourceArc<Region>, changes: Binary) -> NifResult<Atom> {
    done(set_many(env, &region, changes))
}

/// `set_blocks` on a dirty CPU scheduler.
#[rustler::nif(schedule = "DirtyCpu")]
fn set_blocks_dirty(env: Env, region: ResourceArc<Region>, changes: Binary) -> NifResult<Atom> {
    done(set_many(env, &region, changes))
}

fn set_many(env: Env, region: &Region, changes: Binary) -> Result<(), Atom> {
    {
        let flags = FLAGS.get().ok_or(atoms::flags_missing())?;
        let (records, rest) = changes.as_slice().as_chunks::<16>();
        if !rest.is_empty() {
            return Err(atoms::invalid_positions());
        }
        let changes: Vec<(i32, i32, i32, u32)> = records
            .iter()
            .map(|r| {
                let at = |i: usize| i32::from_be_bytes([r[i], r[i + 1], r[i + 2], r[i + 3]]);
                (at(0), at(4), at(8), at(12) as u32)
            })
            .collect();
        with_owned(env, region, |store| {
            store.set_many(&changes, flags).map_err(error).map(drop)
        })
    }
}

/// Keep moving pistons' block entities (VMC-048b): `kept` holds
/// `piston::Moving` records, `gone` the positions whose block entity goes.
/// Returns the chunks they touch.
#[rustler::nif]
fn set_pistons(
    env: Env,
    region: ResourceArc<Region>,
    kept: Binary,
    gone: Binary,
) -> Result<Vec<(i32, i32)>, Atom> {
    let kept =
        valimc_core::piston::Moving::unpack(kept.as_slice()).ok_or(atoms::invalid_positions())?;
    let mut edits: Vec<([i32; 3], Option<valimc_core::piston::Moving>)> =
        positions(gone.as_slice())?
            .map(|(x, y, z)| ([x, y, z], None))
            .collect();
    edits.extend(kept.into_iter().map(|(pos, m)| (pos, Some(m))));
    with_owned(env, &region, |store| {
        store.set_pistons(&edits).map_err(error)
    })
}

/// The moving pistons' block entities in chunk `{cx, cz}` (VMC-048b), as
/// `piston::Moving` records.
#[rustler::nif]
fn chunk_pistons<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    cx: i32,
    cz: i32,
) -> Result<Binary<'a>, Atom> {
    let out = with_store(&region, |store| {
        let mut out = Vec::new();
        if let Some(list) = store.pistons.get(&(cx, cz)) {
            for (pos, moving) in list.iter() {
                moving.pack(*pos, &mut out);
            }
        }
        Ok(out)
    })?;
    Ok(crate::binary(env, &out))
}

/// `{sections, world_surface_longs, motion_blocking_longs}` for one chunk's
/// stored sections `first..first + count` (the dimension's window).
#[rustler::nif]
fn encode_chunk<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    chunk: (i32, i32),
    biome: u32,
    global_bits: u32,
    biome_bits: u32,
    window: (usize, usize),
) -> Result<Term<'a>, Atom> {
    let flags = FLAGS.get().ok_or(atoms::flags_missing())?;
    if !(1..=16).contains(&global_bits) || !(1..=16).contains(&biome_bits) {
        return Err(atoms::invalid_state());
    }
    let whole = window == (0, valimc_core::column::SECTIONS);
    let encoded = with_store(&region, |store| {
        if whole && !store.touched(chunk) {
            // Callers keep a cached packet for the unmodified base profile.
            store.check_chunk(chunk).map_err(error)?;
            return Ok(None);
        }
        store
            .encode_chunk(chunk, flags, biome, global_bits, biome_bits, window)
            .map(Some)
            .map_err(error)
    })?;
    Ok(match encoded {
        None => atoms::flat().encode(env),
        Some((sections, surface, motion)) => (
            bytes(env, sections),
            bytes(env, surface),
            bytes(env, motion),
        )
            .encode(env),
    })
}

/// Packed `{x, y, z, state}` records of the block-entity carriers
/// (`carriers_install`) in one chunk.
#[rustler::nif]
fn chunk_carriers<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    cx: i32,
    cz: i32,
) -> Result<Binary<'a>, Atom> {
    let carriers = crate::facts::CARRIERS.get().ok_or(atoms::flags_missing())?;
    let found = with_store(&region, |store| {
        store.check_chunk((cx, cz)).map_err(error)?;
        Ok(valimc_core::column::find_set(
            store.chunk_sections((cx, cz)),
            (cx, cz),
            carriers,
            0..valimc_core::column::SECTIONS,
        ))
    })?;
    Ok(packed_blocks(env, &found))
}

/// What a generation job prepared of a chunk's packet with `spec` (VMC-081c2):
/// `{sections, surface, motion, carriers}` as `encode_chunk` and
/// `chunk_carriers` give them, once, while its column is unchanged; nil
/// otherwise.
#[rustler::nif]
fn chunk_prepared<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    cx: i32,
    cz: i32,
    spec: valimc_core::column::PacketSpec,
) -> Result<Term<'a>, Atom> {
    let prepared = with_owned(
        env,
        &region,
        |store| Ok(store.take_prepared((cx, cz), spec)),
    )?;
    Ok(match prepared {
        None => rustler::types::atom::nil().encode(env),
        Some(p) => {
            let (sections, surface, motion) = &p.encoded;
            (
                bytes(env, sections.clone()),
                bytes(env, surface.clone()),
                bytes(env, motion.clone()),
                packed_blocks(env, &p.carriers),
            )
                .encode(env)
        }
    })
}

/// Packed `{x, y, z, state}` records of the positions in one chunk holding any
/// of `states` (block-entity carriers).
#[rustler::nif]
fn chunk_find<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    cx: i32,
    cz: i32,
    states: Vec<u16>,
) -> Result<Binary<'a>, Atom> {
    let found = with_store(&region, |store| {
        store.find((cx, cz), &states).map_err(error)
    })?;
    Ok(packed_blocks(env, &found))
}

/// Chunks whose columns differ from (or once differed from) the base profile.
#[rustler::nif]
fn touched_chunks(region: ResourceArc<Region>) -> Result<Vec<(i32, i32)>, Atom> {
    with_store(&region, |store| Ok(store.columns.keys().copied().collect()))
}

/// Install the randomly ticking states (`isRandomlyTicking`), those the
/// block rules tick and those the owner ticks itself: one bit per state id
/// each (LSB first). Every section's ticking cells are counted again.
#[rustler::nif]
fn set_random_ticking(
    env: Env,
    region: ResourceArc<Region>,
    ticking: Binary,
    rules: Binary,
    owner: Binary,
) -> NifResult<Atom> {
    let bits = |bitmap: &Binary| -> Vec<bool> {
        let bytes = bitmap.as_slice();
        (0..bytes.len() * 8)
            .map(|i| bytes[i / 8] & (1 << (i % 8)) != 0)
            .collect()
    };
    let (ticking, rules, owner) = (bits(&ticking), bits(&rules), bits(&owner));
    done(with_owned(env, &region, |store| {
        store.set_random_ticking(&ticking, &rules, &owner);
        Ok(())
    }))
}

/// Install the states of each of `cell_count`'s classes, in their order, one
/// bit per state id each (LSB first), and count every chunk's cells of each
/// (VMC-081j).
#[rustler::nif]
fn set_counted_states(
    env: Env,
    region: ResourceArc<Region>,
    classes: Vec<Binary>,
) -> NifResult<Atom> {
    let bits = |bitmap: &Binary| -> Vec<bool> {
        let bytes = bitmap.as_slice();
        (0..bytes.len() * 8)
            .map(|i| bytes[i / 8] & (1 << (i % 8)) != 0)
            .collect()
    };
    let classes: [Vec<bool>; valimc_core::cell_count::CLASSES] = classes
        .iter()
        .map(bits)
        .collect::<Vec<_>>()
        .try_into()
        .map_err(|_| rustler::Error::BadArg)?;
    done(with_owned(env, &region, |store| {
        store.set_counted_states(classes.each_ref().map(|bits| &bits[..]));
        Ok(())
    }))
}

/// The chunks holding a cell of `class` (`cell_count`) in each of the regions
/// (any process): `[[{cx, cz}]]`, `:all` for one whose counted states were
/// never installed.
#[rustler::nif]
fn counted_chunks<'a>(
    env: Env<'a>,
    regions: Vec<ResourceArc<Region>>,
    class: usize,
) -> NifResult<Vec<Term<'a>>> {
    if class >= valimc_core::cell_count::CLASSES {
        return Err(rustler::Error::BadArg);
    }
    regions
        .iter()
        .map(|region| {
            let chunks = with_store(region, |store| Ok(store.chunks_with(class)))
                .map_err(|a| rustler::Error::Term(Box::new(a)))?;
            Ok(chunks.map_or_else(|| atoms::all().encode(env), |chunks| chunks.encode(env)))
        })
        .collect()
}

/// A chunk's states and biomes as big-endian u16 binaries (section index order).
#[rustler::nif]
fn dump_column<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    cx: i32,
    cz: i32,
    default_biome: u16,
) -> Result<Term<'a>, Atom> {
    let (states, biomes) = with_store(&region, |store| {
        store.dump_column((cx, cz), default_biome).map_err(error)
    })?;
    Ok((be_u16(env, &states), be_u16(env, &biomes)).encode(env))
}

/// The biome registry id at a block as `Level.getBiome` reads it (vanilla's
/// fuzzed zoom with the hashed seed), or nil when the quart it picks lies
/// outside the region (VMC-072b).
#[rustler::nif]
fn region_biome(
    region: ResourceArc<Region>,
    zoom_seed: i64,
    position: (i32, i32, i32),
    default_biome: u16,
) -> Result<Option<u16>, Atom> {
    let quart = valimc_core::worldgen::surface::zoom(zoom_seed, position.0, position.1, position.2);
    with_store(&region, |store| Ok(store.noise_biome(quart, default_biome)))
}

/// Sky and block light at each position (`{sky, block}`), nil where the
/// region's light does not know its chunk (VMC-043b: mobs burning in
/// daylight read where their eyes are).
#[rustler::nif]
fn region_light(
    region: ResourceArc<Region>,
    positions: Vec<(i32, i32, i32)>,
) -> Result<Vec<Option<(u8, u8)>>, Atom> {
    with_store(&region, |store| {
        Ok(positions
            .iter()
            .map(|&(x, y, z)| store.light_at(x, y, z))
            .collect())
    })
}

/// Column images by chunk.
type Images<'a> = Vec<(i32, i32, Binary<'a>)>;

/// `/fillbiome` (VMC-053j4): the changed cell count and the new column
/// images of `chunks`, without changing the region.
#[rustler::nif]
fn fill_biomes<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    chunks: Vec<(i32, i32)>,
    (min, max): ((i32, i32, i32), (i32, i32, i32)),
    biome: u16,
    filter: Option<Vec<u16>>,
    default_biome: u16,
) -> Result<(u32, Images<'a>), Atom> {
    let (count, images) = with_store(&region, |store| {
        store
            .fill_biomes(
                &chunks,
                [min.0, min.1, min.2],
                [max.0, max.1, max.2],
                biome,
                filter.as_deref(),
                default_biome,
            )
            .map_err(error)
    })?;
    Ok((
        count,
        images
            .into_iter()
            .map(|((x, z), image)| (x, z, bytes(env, image)))
            .collect(),
    ))
}

/// A chunk's biome containers for `chunks_biomes` (VMC-053j4).
#[rustler::nif]
fn encode_biomes<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    cx: i32,
    cz: i32,
    default_biome: u32,
    biome_bits: u32,
    window: (usize, usize),
) -> Result<Binary<'a>, Atom> {
    let encoded = with_store(&region, |store| {
        store
            .encode_biomes((cx, cz), default_biome, biome_bits, window)
            .map_err(error)
    })?;
    Ok(bytes(env, encoded))
}

/// The region-log image of a chunk's column (VMC-021c), or `flat` for the base profile.
#[rustler::nif]
fn column_image<'a>(
    env: Env<'a>,
    region: ResourceArc<Region>,
    cx: i32,
    cz: i32,
) -> Result<Term<'a>, Atom> {
    let image = with_store(&region, |store| store.column_image((cx, cz)).map_err(error))?;
    Ok(match image {
        Some(image) => bytes(env, image).encode(env),
        None => atoms::flat().encode(env),
    })
}

/// Restore a chunk's column from its image, with the light it was stored with.
#[rustler::nif]
fn put_column_image(
    env: Env,
    region: ResourceArc<Region>,
    cx: i32,
    cz: i32,
    image: Binary,
) -> NifResult<Atom> {
    done((|| {
        let flags = FLAGS.get().ok_or(atoms::flags_missing())?;
        // Images from before stored light (VMC-077c) are refused, not read (D4).
        if image.first() < Some(&valimc_core::column::IMAGE_VERSION) {
            return Err(atoms::old_column_image());
        }
        let (column, light) = valimc_core::column::Column::read_image(image.as_slice())
            .ok_or(atoms::invalid_layers())?;
        with_owned(env, &region, |store| {
            store
                .restore_column((cx, cz), column, light, flags)
                .map_err(error)
        })
    })())
}

fn be_u16<'a>(env: Env<'a>, values: &[u16]) -> Binary<'a> {
    let mut out = NewBinary::new(env, values.len() * 2);
    for (bytes, value) in out
        .as_mut_slice()
        .as_chunks_mut::<2>()
        .0
        .iter_mut()
        .zip(values)
    {
        *bytes = value.to_be_bytes();
    }
    Binary::from(out)
}
