//! The biome of a block (VMC-110): the noise biome of the quart whose fiddled
//! corner is closest. Chunks hold the biome of each of their blocks.

use super::random::sha256;
use crate::section::{Storage, VOLUME, index as section_index};

/// `BiomeManager.obfuscateSeed`: the first eight bytes of the SHA-256 of the
/// seed, both little-endian.
pub fn biome_zoom_seed(seed: i64) -> i64 {
    let digest = sha256(&seed.to_le_bytes());
    i64::from_le_bytes(digest[..8].try_into().expect("eight bytes"))
}

fn lcg(value: i64, c: i64) -> i64 {
    value
        .wrapping_mul(
            value
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407),
        )
        .wrapping_add(c)
}

fn fiddle(value: i64) -> f64 {
    ((value >> 24).rem_euclid(1024) as f64 / 1024.0 - 0.5) * 0.9
}

/// A quart corner's fiddle offsets (x, y, z) for `zoom`.
fn corner_fiddles(seed: i64, cx: i32, cy: i32, cz: i32) -> [f64; 3] {
    let mut r = seed;
    for c in [cx, cy, cz, cx, cy, cz] {
        r = lcg(r, c as i64);
    }
    let fx = fiddle(r);
    r = lcg(r, seed);
    let fy = fiddle(r);
    r = lcg(r, seed);
    [fx, fy, fiddle(r)]
}

/// `BiomeManager.getBiome`: the quart whose fiddled corner is closest to a
/// block.
pub fn zoom(seed: i64, x: i32, y: i32, z: i32) -> (i32, i32, i32) {
    let (ax, ay, az) = (x - 2, y - 2, z - 2);
    let (px, py, pz) = (ax >> 2, ay >> 2, az >> 2);
    let (fx, fy, fz) = (
        (ax & 3) as f64 / 4.0,
        (ay & 3) as f64 / 4.0,
        (az & 3) as f64 / 4.0,
    );
    let mut best = 0;
    let mut best_distance = f64::INFINITY;
    for i in 0..8 {
        let (xe, ye, ze) = (i & 4 == 0, i & 2 == 0, i & 1 == 0);
        let (cx, cy, cz) = (px + !xe as i32, py + !ye as i32, pz + !ze as i32);
        let (dx, dy, dz) = (
            if xe { fx } else { fx - 1.0 },
            if ye { fy } else { fy - 1.0 },
            if ze { fz } else { fz - 1.0 },
        );
        let [fx2, fy2, fz2] = corner_fiddles(seed, cx, cy, cz);
        let sq = |v: f64| v * v;
        let distance = sq(dz + fz2) + sq(dy + fy2) + sq(dx + fx2);
        if best_distance > distance {
            best = i;
            best_distance = distance;
        }
    }
    (
        px + (best & 4 != 0) as i32,
        py + (best & 2 != 0) as i32,
        pz + (best & 1 != 0) as i32,
    )
}

/// Quarts of a section and one around it, along an axis.
const WIDE: usize = 6;

/// `CachedChunkBiomeResolver`: the biomes of a chunk's blocks by section, from
/// `sections` ones of noise biomes above `min_section`; `at` a quart, one
/// outside the chunk on every side included. A section's palette starts with
/// the noise biome of its lowest quart, which no block may have.
pub fn block_biomes(
    seed: i64,
    chunk: (i32, i32),
    (min_section, sections): (i32, i32),
    at: impl Fn(i32, i32, i32) -> u16,
) -> Vec<Storage> {
    let min = [chunk.0 * 4 - 1, min_section * 4 - 1, chunk.1 * 4 - 1];
    let tall = sections as usize * 4 + 2;
    let mut biomes = Vec::with_capacity(WIDE * WIDE * tall);
    for qx in 0..WIDE as i32 {
        for qz in 0..WIDE as i32 {
            biomes.extend((0..tall as i32).map(|qy| at(min[0] + qx, min[1] + qy, min[2] + qz)));
        }
    }
    let mut quarts = Quarts {
        seed,
        min,
        tall,
        biomes,
        fiddles: vec![[f64::NAN; 3]; WIDE * WIDE * tall],
    };
    (0..sections as usize)
        .map(|section| quarts.section(section * 4))
        .collect()
}

/// The noise biomes in and around a chunk, Y fastest, then Z, then X, and the
/// fiddles of those looked at.
struct Quarts {
    seed: i64,
    min: [i32; 3],
    tall: usize,
    biomes: Vec<u16>,
    fiddles: Vec<[f64; 3]>,
}

/// The blocks of a section between one quart's corner and the next, which are
/// two blocks off its own.
fn between(quart: usize) -> std::ops::Range<usize> {
    (quart * 4).saturating_sub(2)..(quart * 4 + 2).min(16)
}

impl Quarts {
    fn slot(&self, qx: usize, qy: usize, qz: usize) -> usize {
        (qx * WIDE + qz) * self.tall + qy
    }

    /// The blocks of the section whose lowest quart around it is `bottom`.
    fn section(&mut self, bottom: usize) -> Storage {
        let noise = self.biomes[self.slot(1, bottom + 1, 1)];
        let uniform = (0..WIDE * WIDE).all(|column| {
            let column = &self.biomes[column * self.tall + bottom..][..WIDE];
            column.iter().all(|&biome| biome == noise)
        });
        if uniform {
            return Storage::Single(noise);
        }
        let mut palette = vec![noise];
        let mut cells = Box::new([0u8; VOLUME]);
        for qx in 0..WIDE - 1 {
            for qz in 0..WIDE - 1 {
                for qy in 0..WIDE - 1 {
                    self.cell([qx, qy, qz], bottom, &mut palette, &mut cells);
                }
            }
        }
        if palette.len() == 1 {
            return Storage::Single(noise);
        }
        Storage::of_cells(palette, cells)
    }

    /// The blocks between a quart's corner and the next ones.
    fn cell(
        &mut self,
        [qx, qy, qz]: [usize; 3],
        bottom: usize,
        palette: &mut Vec<u16>,
        cells: &mut [u8; VOLUME],
    ) {
        let corners: [usize; 8] = std::array::from_fn(|i| {
            self.slot(qx + (i >> 2), bottom + qy + (i >> 1 & 1), qz + (i & 1))
        });
        let first = self.biomes[corners[0]];
        if corners.iter().all(|&slot| self.biomes[slot] == first) {
            let place = self.place(corners[0], palette);
            for y in between(qy) {
                for z in between(qz) {
                    for x in between(qx) {
                        cells[section_index(x, y, z)] = place;
                    }
                }
            }
            return;
        }
        // Per corner and axis the squares of the distances from the four blocks.
        let mut squares = [[[0.0f64; 4]; 3]; 8];
        for (i, corner) in squares.iter_mut().enumerate() {
            let fiddle = self.fiddle(
                corners[i],
                [i >> 2, i >> 1 & 1, i & 1],
                [qx, bottom + qy, qz],
            );
            for (axis, squares) in corner.iter_mut().enumerate() {
                let far = (i >> (2 - axis) & 1) as f64;
                for (step, square) in squares.iter_mut().enumerate() {
                    let distance = step as f64 / 4.0 - far + fiddle[axis];
                    *square = distance * distance;
                }
            }
        }
        // Blocks from two below a quart's corner on: `step` counts from there.
        let step = |block: usize| (block + 2) & 3;
        for y in between(qy) {
            for z in between(qz) {
                for x in between(qx) {
                    let distance = |corner: &[[f64; 4]; 3]| {
                        corner[0][step(x)] + corner[1][step(y)] + corner[2][step(z)]
                    };
                    let mut best = (0, distance(&squares[0]));
                    for (i, corner) in squares.iter().enumerate().skip(1) {
                        let distance = distance(corner);
                        if best.1 > distance {
                            best = (i, distance);
                        }
                    }
                    cells[section_index(x, y, z)] = self.place(corners[best.0], palette);
                }
            }
        }
    }

    /// The place in the palette of a quart's biome, which may be new to it.
    fn place(&self, slot: usize, palette: &mut Vec<u16>) -> u8 {
        let biome = self.biomes[slot];
        let known = palette.iter().position(|&known| known == biome);
        known.unwrap_or_else(|| {
            palette.push(biome);
            palette.len() - 1
        }) as u8
    }

    fn fiddle(&mut self, slot: usize, far: [usize; 3], near: [usize; 3]) -> [f64; 3] {
        if self.fiddles[slot][0].is_nan() {
            let [x, y, z] = std::array::from_fn(|a| self.min[a] + (near[a] + far[a]) as i32);
            self.fiddles[slot] = corner_fiddles(self.seed, x, y, z);
        }
        self.fiddles[slot]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn block_biomes_equal_the_zoomed_lookup() {
        let seed = biome_zoom_seed(20261020);
        // Biomes in blobs, so that sections and cells of one biome occur.
        let at = |x: i32, y: i32, z: i32| ((x >> 3) + 3 * (y >> 4) + 7 * (z >> 2)) as u16;
        for (cx, cz) in [(0, 0), (-3, 7), (1875, -1875)] {
            let biomes = block_biomes(seed, (cx, cz), (-4, 24), at);
            let mut single = 0;
            for (s, section) in biomes.iter().enumerate() {
                single += matches!(section, Storage::Single(_)) as i32;
                section.for_each(|i, biome| {
                    let (x, y, z) = (i as i32 & 15, i as i32 >> 8, i as i32 >> 4 & 15);
                    let (x, y, z) = (cx * 16 + x, (s as i32 - 4) * 16 + y, cz * 16 + z);
                    let (qx, qy, qz) = zoom(seed, x, y, z);
                    assert_eq!(biome, at(qx, qy, qz), "{x} {y} {z}");
                });
            }
            assert!(single < 24);
        }
        let flat = block_biomes(seed, (0, 0), (0, 8), |_, y, _| (y > 20) as u16);
        assert_eq!(flat[0], Storage::Single(0));
        assert_eq!(flat[7], Storage::Single(1));
        assert_eq!(flat[5].palette(), Some(&[0, 1][..]));
    }

    #[test]
    fn zoom_stays_near_the_block() {
        let seed = biome_zoom_seed(20261020);
        for (x, y, z) in [(0, 0, 0), (-17, 70, 33), (1000, -64, -1000)] {
            let (qx, qy, qz) = zoom(seed, x, y, z);
            assert!(
                (qx - (x >> 2)).abs() <= 1
                    && (qy - (y >> 2)).abs() <= 1
                    && (qz - (z >> 2)).abs() <= 1
            );
        }
    }
}
