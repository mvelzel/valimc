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
        for word in bytes.chunks(8) {
            let mut padded = [0; 8];
            padded[..word.len()].copy_from_slice(word);
            self.add(u64::from_le_bytes(padded));
        }
    }

    fn write_i32(&mut self, v: i32) {
        self.add(v as u32 as u64);
    }

    /// An array's length, the same for every key.
    fn write_usize(&mut self, _: usize) {}
}

pub type CellMap<K, V> = HashMap<K, V, BuildHasherDefault<CellHasher>>;
pub type CellSet<K> = HashSet<K, BuildHasherDefault<CellHasher>>;

#[cfg(test)]
mod tests {
    use super::*;
    use std::hash::Hash;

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
