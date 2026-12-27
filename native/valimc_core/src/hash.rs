//! Hash maps keyed by block positions, for the block rules' cells: a run asks
//! them for every cell it reads, and nobody outside picks the keys, so they
//! need no hasher that withstands chosen ones.

use std::collections::{HashMap, HashSet};
use std::hash::{BuildHasherDefault, Hasher};

/// A multiplying hasher over eight bytes at a time.
#[derive(Default)]
pub struct CellHasher(u64);

impl CellHasher {
    fn add(&mut self, word: u64) {
        self.0 = (self.0.rotate_left(26) ^ word).wrapping_mul(0x9E37_79B9_7F4A_7C15);
    }
}

impl Hasher for CellHasher {
    /// The low bits pick the bucket, and a product's best bits are its high ones.
    fn finish(&self) -> u64 {
        self.0 ^ self.0 >> 32
    }

    fn write(&mut self, bytes: &[u8]) {
        let (words, rest) = bytes.as_chunks::<8>();
        for word in words {
            self.add(u64::from_le_bytes(*word));
        }
        if !rest.is_empty() {
            let rest = rest.iter().rev().fold(0, |all, b| all << 8 | u64::from(*b));
            self.add(rest);
        }
    }

    fn write_i32(&mut self, v: i32) {
        self.add(v as u32 as u64);
    }

    /// An array's length, the same for every key.
    fn write_usize(&mut self, _: usize) {}
}

/// Tells whether a value is still what it was: 64 bits that differ for different
/// values as well as chance allows, several times as fast as the library's hasher over
/// many small fields. Never kept between runs.
#[derive(Default)]
pub struct ChangeHasher(u64);

impl ChangeHasher {
    fn add(&mut self, word: u64) {
        let product = u128::from(self.0 ^ word ^ 0xA076_1D64_78BD_642F) * 0x9E37_79B9_7F4A_7C15;
        self.0 = product as u64 ^ (product >> 64) as u64;
    }
}

impl Hasher for ChangeHasher {
    fn finish(&self) -> u64 {
        self.0
    }

    fn write(&mut self, bytes: &[u8]) {
        let (words, rest) = bytes.as_chunks::<8>();
        for word in words {
            self.add(u64::from_le_bytes(*word));
        }
        // The rest with its length, so that zeros at the end count.
        let mut last = [0; 8];
        last[..rest.len()].copy_from_slice(rest);
        last[7] = 0x80 | rest.len() as u8;
        self.add(u64::from_le_bytes(last));
    }

    fn write_u8(&mut self, v: u8) {
        self.add(v.into());
    }

    fn write_u64(&mut self, v: u64) {
        self.add(v);
    }

    fn write_i64(&mut self, v: i64) {
        self.add(v as u64);
    }

    fn write_usize(&mut self, v: usize) {
        self.add(v as u64);
    }
}

pub type CellMap<K, V> = HashMap<K, V, BuildHasherDefault<CellHasher>>;
pub type CellSet<K> = HashSet<K, BuildHasherDefault<CellHasher>>;

#[cfg(test)]
mod tests {
    use super::*;
    use std::hash::Hash;

    #[test]
    fn what_changed_hashes_otherwise() {
        let of = |write: &dyn Fn(&mut ChangeHasher)| {
            let mut hasher = ChangeHasher::default();
            write(&mut hasher);
            hasher.finish()
        };
        let mut seen: Vec<u64> = (0..1000u64)
            .flat_map(|v| {
                [
                    of(&|h| h.write_u64(v)),
                    of(&|h| (0..=v).for_each(|_| h.write_u8(0))),
                    of(&|h| h.write(&vec![0; v as usize + 1])),
                    of(&|h| h.write_u64((v as f64 + 0.5).to_bits())),
                    of(&|h| [v, 1, v + 1].iter().for_each(|w| h.write_u64(*w))),
                    of(&|h| [v + 1, 1, v].iter().for_each(|w| h.write_u64(*w))),
                ]
            })
            .collect();
        seen.sort_unstable();
        let equal = seen.array_windows().filter(|[a, b]| a == b).count();
        // One byte of zero, written either way.
        assert!(equal <= 1, "{equal} changes were not seen");
    }

    #[test]
    fn a_box_of_cells_spreads_over_the_buckets() {
        let mut buckets = vec![0; 4096];
        for x in 0..16i32 {
            for y in 60..76i32 {
                for z in -8..8i32 {
                    let mut hasher = CellHasher::default();
                    [x, y, z].hash(&mut hasher);
                    buckets[(hasher.finish() & 4095) as usize] += 1;
                }
            }
        }
        let most = buckets.iter().max().unwrap();
        assert!(*most < 12, "{most} cells share a bucket");
    }
}
