//! Network encodings for chunk data (26.3 `LevelChunkSection.write`).

use crate::flags::{AIR, BlockFlags, FLUID};
use crate::section::{Biomes, Storage, VOLUME, widen};

pub fn varint(out: &mut Vec<u8>, value: u32) {
    let mut v = value;
    loop {
        if v & !0x7f == 0 {
            out.push(v as u8);
            return;
        }
        out.push((v as u8 & 0x7f) | 0x80);
        v >>= 7;
    }
}

/// Pack `values` into big-endian longs, `bits` per entry, entries never spanning longs.
pub fn pack_longs(out: &mut Vec<u8>, values: impl ExactSizeIterator<Item = u64>, bits: u32) {
    let per_long = (64 / bits) as usize;
    let mut word: u64 = 0;
    let mut filled = 0usize;
    for value in values {
        word |= value << (filled as u32 * bits);
        filled += 1;
        if filled == per_long {
            out.extend_from_slice(&word.to_be_bytes());
            word = 0;
            filled = 0;
        }
    }
    if filled > 0 {
        out.extend_from_slice(&word.to_be_bytes());
    }
}

fn ceil_log2(n: usize) -> u32 {
    if n <= 1 {
        0
    } else {
        usize::BITS - (n - 1).leading_zeros()
    }
}

/// Section biomes for encoding: the section's own, or one biome for all cells.
#[derive(Clone, Copy)]
pub enum SectionBiomes<'a> {
    Uniform(u32),
    Stored(&'a Biomes),
}

/// Encode one section: block count, fluid count, block states and biomes.
///
/// The palette lists states in order of first appearance; 1 state is a single-value
/// container, up to 8 bits is indexed (at least 4) and wider uses `global_bits`.
/// Biomes are a single value, 1–3-bit indexed, or `biome_bits` global ids.
pub fn encode_section(
    out: &mut Vec<u8>,
    storage: &Storage,
    flags: &BlockFlags,
    biomes: SectionBiomes,
    global_bits: u32,
    biome_bits: u32,
) {
    match storage {
        Storage::Single(state) => {
            let f = flags.get(*state);
            let all = |counts: bool| if counts { VOLUME as u16 } else { 0 };
            push_counts(out, all(f & AIR == 0), all(f & FLUID != 0));
            out.push(0);
            varint(out, *state as u32);
        }
        Storage::Packed { palette, cells } => encode_indexed(out, palette, &widen(cells), flags),
        Storage::Indexed { palette, cells } => encode_indexed(out, palette, cells, flags),
        Storage::Dense(cells) => encode_dense(out, cells, flags, global_bits),
    }
    encode_biomes(out, biomes, biome_bits);
}

/// About the most bytes `encode_section` writes: exact but for palette
/// entries no cell uses.
pub fn section_size(storage: &Storage, biomes: Option<&Biomes>) -> usize {
    let longs = |bits: u32| VOLUME.div_ceil((64 / bits) as usize) * 8;
    let blocks = match storage {
        Storage::Single(_) => 8,
        Storage::Packed { palette, .. } | Storage::Indexed { palette, .. } => {
            8 + palette.len() * 3 + longs(ceil_log2(palette.len()).max(4))
        }
        Storage::Dense(_) => 8 + longs(16),
    };
    blocks
        + match biomes {
            Some(Biomes::Cells(_)) => 40,
            _ => 4,
        }
}

fn push_counts(out: &mut Vec<u8>, non_air: u16, fluids: u16) {
    out.extend_from_slice(&non_air.to_be_bytes());
    out.extend_from_slice(&fluids.to_be_bytes());
}

/// An indexed section: its live palette has at most 256 states, so it never
/// needs global ids.
fn encode_indexed(out: &mut Vec<u8>, stored: &[u16], cells: &[u8; VOLUME], flags: &BlockFlags) {
    // Of each stored index its slot in the palette sent, in order of first
    // appearance.
    let mut slots = [0u8; 256];
    let mut seen = [false; 256];
    let mut unseen = stored.len();
    let mut palette: Vec<u16> = Vec::with_capacity(stored.len());
    for &cell in cells.iter() {
        if seen[cell as usize] {
            continue;
        }
        seen[cell as usize] = true;
        let state = stored[cell as usize];
        // Two stored entries may hold one state.
        let slot = palette.iter().position(|&s| s == state);
        let slot = slot.unwrap_or_else(|| {
            palette.push(state);
            palette.len() - 1
        });
        slots[cell as usize] = slot as u8;
        unseen -= 1;
        if unseen == 0 {
            break;
        }
    }
    let (mut air, mut fluids) = (0, 0);
    for (i, state) in stored.iter().enumerate().filter(|(i, _)| seen[*i]) {
        let f = flags.get(*state);
        if f & (AIR | FLUID) != 0 {
            let n = count(cells, i as u8);
            air += if f & AIR != 0 { n } else { 0 };
            fluids += if f & FLUID != 0 { n } else { 0 };
        }
    }
    push_counts(out, VOLUME as u16 - air, fluids);
    if palette.len() == 1 {
        out.push(0);
        varint(out, palette[0] as u32);
        return;
    }
    let bits = ceil_log2(palette.len()).max(4);
    out.push(bits as u8);
    varint(out, palette.len() as u32);
    for state in &palette {
        varint(out, *state as u32);
    }
    let in_order = (0..stored.len()).all(|i| !seen[i] || slots[i] as usize == i);
    let mapped;
    let cells = if in_order {
        cells
    } else {
        mapped = cells.map(|cell| slots[cell as usize]);
        &mapped
    };
    match bits {
        4 => pack_bytes::<4>(out, cells),
        5 => pack_bytes::<5>(out, cells),
        6 => pack_bytes::<6>(out, cells),
        7 => pack_bytes::<7>(out, cells),
        _ => pack_bytes::<8>(out, cells),
    }
}

/// How many cells are `value`, in runs whose counts fit a lane.
fn count(cells: &[u8; VOLUME], value: u8) -> u16 {
    cells
        .chunks(128)
        .map(|run| run.iter().map(|&c| (c == value) as u8).sum::<u8>() as u16)
        .sum()
}

/// `pack_longs` of values below 2^`BITS`, eight at a time.
fn pack_bytes<const BITS: u32>(out: &mut Vec<u8>, cells: &[u8; VOLUME]) {
    /// Moves the bytes of `x` together, `BITS` of each.
    fn squeeze<const BITS: u32>(x: u64) -> u64 {
        // Every second group of `bits` bits, `lane` apart, moves down to the one below.
        let join = |x: u64, bits: u32, lane: u32| {
            let low = (u64::MAX / ((1 << (2 * lane)) - 1)) * ((1 << bits) - 1);
            x & low | (x >> (lane - bits)) & (low << bits)
        };
        let x = join(x, BITS, 8);
        let x = join(x, 2 * BITS, 16);
        let low = (1 << (4 * BITS)) - 1;
        x & low | (x >> (32 - 4 * BITS)) & (low << (4 * BITS))
    }
    let read = |cells: &[u8]| {
        let mut bytes = [0u8; 8];
        bytes[..cells.len()].copy_from_slice(cells);
        squeeze::<BITS>(u64::from_le_bytes(bytes))
    };
    let per_long = (64 / BITS) as usize;
    for cells in cells.chunks(per_long) {
        let (low, high) = cells.split_at(8.min(cells.len()));
        let high = if high.is_empty() {
            0
        } else {
            read(high) << (8 * BITS)
        };
        out.extend_from_slice(&(read(low) | high).to_be_bytes());
    }
}

fn encode_dense(out: &mut Vec<u8>, cells: &[u16; VOLUME], flags: &BlockFlags, global_bits: u32) {
    let mut palette: Vec<u16> = Vec::new();
    let mut slot_of = vec![u16::MAX; flags.state_count()];
    let mut slots = vec![0u16; VOLUME];
    let (mut non_air, mut fluids) = (0, 0);
    for (state, cell) in cells.iter().zip(&mut slots) {
        let f = flags.get(*state);
        non_air += (f & AIR == 0) as u16;
        fluids += (f & FLUID != 0) as u16;
        let slot = &mut slot_of[*state as usize];
        if *slot == u16::MAX {
            *slot = palette.len() as u16;
            palette.push(*state);
        }
        *cell = *slot;
    }
    push_counts(out, non_air, fluids);
    if palette.len() == 1 {
        out.push(0);
        varint(out, palette[0] as u32);
        return;
    }
    let bits = ceil_log2(palette.len()).max(4);
    if bits <= 8 {
        out.push(bits as u8);
        varint(out, palette.len() as u32);
        for state in &palette {
            varint(out, *state as u32);
        }
        pack_longs(out, slots.iter().map(|s| *s as u64), bits);
    } else {
        out.push(global_bits as u8);
        pack_longs(out, cells.iter().map(|s| *s as u64), global_bits);
    }
}

pub fn encode_biomes(out: &mut Vec<u8>, biomes: SectionBiomes, biome_bits: u32) {
    let cells = match biomes {
        SectionBiomes::Uniform(biome) => {
            out.push(0);
            varint(out, biome);
            return;
        }
        SectionBiomes::Stored(Biomes::Single(biome)) => {
            out.push(0);
            varint(out, *biome as u32);
            return;
        }
        SectionBiomes::Stored(Biomes::Cells(cells)) => cells,
    };
    let mut palette: Vec<u16> = Vec::new();
    let slots: Vec<u64> = cells
        .iter()
        .map(|biome| match palette.iter().position(|b| b == biome) {
            Some(slot) => slot as u64,
            None => {
                palette.push(*biome);
                (palette.len() - 1) as u64
            }
        })
        .collect();
    let bits = ceil_log2(palette.len());
    if bits <= 3 {
        out.push(bits as u8);
        varint(out, palette.len() as u32);
        for biome in &palette {
            varint(out, *biome as u32);
        }
        pack_longs(out, slots.into_iter(), bits);
    } else {
        out.push(biome_bits as u8);
        pack_longs(out, cells.iter().map(|b| *b as u64), biome_bits);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn varints_match_protocol() {
        let mut out = Vec::new();
        for v in [0u32, 1, 127, 128, 255, 25565, 2097151, u32::MAX] {
            varint(&mut out, v);
        }
        assert_eq!(
            out,
            [
                0x00, 0x01, 0x7f, 0x80, 0x01, 0xff, 0x01, 0xdd, 0xc7, 0x01, 0xff, 0xff, 0x7f, 0xff,
                0xff, 0xff, 0xff, 0x0f
            ]
        );
    }

    #[test]
    fn longs_pack_low_bits_first_without_spanning() {
        let mut out = Vec::new();
        pack_longs(&mut out, [1u64, 2, 3].into_iter(), 9);
        let word = 1u64 | (2 << 9) | (3 << 18);
        assert_eq!(out, word.to_be_bytes());
    }

    #[test]
    fn single_air_section() {
        let flags = BlockFlags::new(vec![AIR, 0]).unwrap();
        let mut out = Vec::new();
        encode_section(
            &mut out,
            &Storage::Single(0),
            &flags,
            SectionBiomes::Uniform(40),
            15,
            7,
        );
        assert_eq!(out, [0, 0, 0, 0, 0, 0, 0, 40]);
    }

    /// The encoding by definition: states in order of first appearance over
    /// every cell, whatever the storage.
    fn by_cells(storage: &Storage, flags: &BlockFlags, global_bits: u32) -> Vec<u8> {
        let states: Vec<u16> = (0..VOLUME).map(|i| storage.get(i)).collect();
        let count = |f: &dyn Fn(u8) -> bool| states.iter().filter(|s| f(flags.get(**s))).count();
        let mut palette: Vec<u16> = Vec::new();
        for s in &states {
            if !palette.contains(s) {
                palette.push(*s);
            }
        }
        let mut out = Vec::new();
        out.extend_from_slice(&(count(&|f| f & AIR == 0) as u16).to_be_bytes());
        out.extend_from_slice(&(count(&|f| f & FLUID != 0) as u16).to_be_bytes());
        let bits = ceil_log2(palette.len()).max(4);
        let slot = |s: &u16| palette.iter().position(|p| p == s).unwrap() as u64;
        if palette.len() == 1 {
            out.push(0);
            varint(&mut out, palette[0] as u32);
        } else if bits <= 8 {
            out.push(bits as u8);
            varint(&mut out, palette.len() as u32);
            palette.iter().for_each(|s| varint(&mut out, *s as u32));
            pack_longs(&mut out, states.iter().map(slot), bits);
        } else {
            out.push(global_bits as u8);
            pack_longs(&mut out, states.iter().map(|s| *s as u64), global_bits);
        }
        out.extend_from_slice(&[0, 40]);
        out
    }

    #[test]
    fn every_storage_encodes_as_its_cells() {
        // State 0 air, every fifth a fluid.
        let bytes = (0..600u32).map(|s| match s {
            0 => AIR,
            s if s % 5 == 0 => FLUID,
            _ => 0,
        });
        let flags = BlockFlags::new(bytes.collect()).unwrap();
        let indexed = |palette: Vec<u16>, pick: &dyn Fn(usize) -> usize| Storage::Indexed {
            cells: Box::new(std::array::from_fn(|i| pick(i) as u8)),
            palette,
        };
        let packed = |palette: Vec<u16>, pick: &dyn Fn(usize) -> usize| {
            Storage::of_cells(palette, Box::new(std::array::from_fn(|i| pick(i) as u8)))
        };
        let dense = |pick: &dyn Fn(usize) -> usize| {
            Storage::Dense(Box::new(std::array::from_fn(|i| pick(i) as u16)))
        };
        let mix = |i: usize| i.wrapping_mul(2_654_435_761) >> 7;
        let cases = [
            Storage::Single(0),
            Storage::Single(5),
            Storage::Single(300),
            // States no cell uses, one state stored twice, one state in all.
            indexed(vec![9, 0, 7, 5], &|i| if i < 9 { 2 } else { 1 }),
            indexed(vec![3, 5, 3, 0], &|i| mix(i) % 4),
            indexed(vec![8, 8, 1], &|i| i % 2),
            indexed((0..17).collect(), &|i| mix(i) % 17),
            packed(vec![9, 0, 7, 5], &|i| if i < 9 { 2 } else { 1 }),
            packed(vec![3, 5, 3, 0], &|i| mix(i) % 4),
            packed((0..16).collect(), &|i| mix(i) % 16),
            indexed((0..256).rev().collect(), &|i| mix(i) % 256),
            dense(&|_| 4),
            dense(&|i| mix(i) % 100),
            dense(&|i| mix(i) % 256),
            dense(&|i| mix(i) % 257),
            dense(&|i| mix(i) % 600),
        ];
        for (n, storage) in cases.iter().enumerate() {
            let mut out = Vec::new();
            encode_section(&mut out, storage, &flags, SectionBiomes::Uniform(40), 15, 7);
            assert_eq!(out, by_cells(storage, &flags, 15), "case {n}");
        }
    }

    #[test]
    fn stored_biomes_use_small_palettes_then_global_ids() {
        let flags = BlockFlags::new(vec![AIR, 0]).unwrap();
        let mut two = Box::new([5u16; 64]);
        two[1] = 9;
        let mut out = Vec::new();
        let biomes = Biomes::Cells(two);
        encode_section(
            &mut out,
            &Storage::Single(0),
            &flags,
            SectionBiomes::Stored(&biomes),
            15,
            7,
        );
        // After counts and the single-state blocks: 1 bit, palette [5, 9], one long
        // with only cell 1 set.
        assert_eq!(out[6..], [1, 2, 5, 9, 0, 0, 0, 0, 0, 0, 0, 2]);
        let many = Biomes::Cells(Box::new(std::array::from_fn(|i| (i % 10) as u16)));
        let mut out = Vec::new();
        encode_section(
            &mut out,
            &Storage::Single(0),
            &flags,
            SectionBiomes::Stored(&many),
            15,
            7,
        );
        // Ten biomes need 4 bits: global ids at 7 bits, 9 per long, 8 longs.
        assert_eq!(out[6..].len(), 1 + 8 * 8);
        assert_eq!(out[6], 7);
    }
}
