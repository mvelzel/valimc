//! `/locate structure` (VMC-053o): vanilla's `ChunkGenerator.findNearestMapStructure`
//! without creating references: a caller that looks for one no map leads to
//! yet names those it knows (`Skip`). Concentric ring sets try their ring positions
//! from the nearest; random spread sets search square rings of grid cells
//! outwards and the first ring with a hit ends the search. A candidate chunk
//! has the structure when the placement's frequency allows it and the chunk's
//! own `createStructures` makes a start for it, which is what vanilla finds
//! when it loads the chunk to `STRUCTURE_STARTS`.

use super::placement::Placement;
use super::{ClimateBiomes, Start, StructureEnv};
use crate::worldgen::sampler::Context;
use std::collections::{HashMap, HashSet};

/// A found structure: its locate position and structure index.
pub type Located = ((i32, i32, i32), usize);

/// The starts an explorer map does not lead to (VMC-051d4): those another
/// map does, as structure index and chunk, and one around the search's origin.
pub struct Skip {
    pub known: HashSet<(usize, (i32, i32))>,
}

struct Search<'a> {
    env: &'a StructureEnv,
    pos: (i32, i32, i32),
    skip: Option<&'a Skip>,
    starts: HashMap<(i32, i32), Vec<Start>>,
}

impl Search<'_> {
    /// `getStructureGeneratingAt`: the first wanted structure that starts in
    /// `chunk`, at the placement's locate position.
    fn generating_at(
        &mut self,
        structures: &[usize],
        set: usize,
        chunk: (i32, i32),
    ) -> Result<Option<Located>, String> {
        let placement = &self.env.registry.sets[set].placement;
        let common = placement.common();
        if !common.frequency_allows(self.env.seed, chunk.0, chunk.1) {
            return Ok(None);
        }
        let starts = match self.starts.get(&chunk) {
            Some(starts) => starts,
            None => {
                let (starts, _) = self.env.create_structures(chunk.0, chunk.1)?;
                self.starts.entry(chunk).or_insert(starts)
            }
        };
        for &structure in structures {
            let wanted = |start: &Start| {
                start.structure == structure
                    && self.skip.is_none_or(|skip| {
                        !skip.known.contains(&(structure, chunk))
                            && !start.bbox.is_inside(self.pos.0, self.pos.1, self.pos.2)
                    })
            };
            if starts.iter().any(wanted) {
                let [ox, oy, oz] = common.locate_offset;
                let pos = (
                    (chunk.0 << 4).wrapping_add(ox),
                    oy,
                    (chunk.1 << 4).wrapping_add(oz),
                );
                return Ok(Some((pos, structure)));
            }
        }
        Ok(None)
    }
}

fn dist_sqr(a: (i32, i32, i32), b: (i32, i32, i32)) -> f64 {
    let d = |p: i32, q: i32| p as f64 - q as f64;
    d(a.0, b.0) * d(a.0, b.0) + d(a.1, b.1) * d(a.1, b.1) + d(a.2, b.2) * d(a.2, b.2)
}

impl StructureEnv {
    /// The nearest of `wanted` (structure indices in holder set order) from
    /// block `pos`, searching random spread sets up to `max_radius` grid rings.
    pub fn find_nearest_structure(
        &self,
        wanted: &[usize],
        pos: (i32, i32, i32),
        max_radius: i32,
        skip: Option<&Skip>,
    ) -> Result<Option<Located>, String> {
        // `getPlacementsForStructure`: the possible sets holding the structure,
        // when one of the structure's own biomes can occur.
        let possible_biomes = self.biomes.possible();
        let mut scans: Vec<(usize, Vec<usize>)> = Vec::new();
        for &structure in wanted {
            let def = &self.registry.structures[structure];
            if !possible_biomes.iter().any(|&b| def.biomes.contains(b)) {
                continue;
            }
            for &set in &self.possible {
                if !self.registry.sets[set]
                    .structures
                    .iter()
                    .any(|&(s, _)| s == structure)
                {
                    continue;
                }
                match scans.iter_mut().find(|(s, _)| *s == set) {
                    Some((_, structures)) if !structures.contains(&structure) => {
                        structures.push(structure)
                    }
                    Some(_) => {}
                    None => scans.push((set, vec![structure])),
                }
            }
        }
        let mut search = Search {
            env: self,
            pos,
            skip,
            starts: HashMap::new(),
        };
        let mut nearest: Option<Located> = None;
        let mut nearest_dist = f64::MAX;
        let mut spread = Vec::new();
        for (set, structures) in &scans {
            match &self.registry.sets[*set].placement {
                Placement::ConcentricRings { .. } => {
                    let Some(positions) = self.ring_positions(*set) else {
                        return Err("ring positions for a set that cannot occur".into());
                    };
                    let mut closest: Option<Located> = None;
                    let mut closest_dist = f64::MAX;
                    for &(x, z) in positions {
                        let d = dist_sqr(((x << 4) + 8, 32, (z << 4) + 8), pos);
                        if closest.is_none() || d < closest_dist {
                            if let Some(found) = search.generating_at(structures, *set, (x, z))? {
                                closest = Some(found);
                                closest_dist = d;
                            }
                        }
                    }
                    if let Some(found) = closest {
                        let d = dist_sqr(pos, found.0);
                        if d < nearest_dist {
                            nearest_dist = d;
                            nearest = Some(found);
                        }
                    }
                }
                Placement::RandomSpread { spacing, .. } => {
                    spread.push((*set, structures, *spacing))
                }
            }
        }
        if spread.is_empty() {
            return Ok(nearest);
        }
        let (origin_x, origin_z) = (pos.0 >> 4, pos.2 >> 4);
        for radius in 0..=max_radius {
            let mut found_something = false;
            for &(set, structures, spacing) in &spread {
                let placement = &self.registry.sets[set].placement;
                let mut hit = None;
                'ring: for x in -radius..=radius {
                    let x_edge = x == -radius || x == radius;
                    for z in -radius..=radius {
                        if !(x_edge || z == -radius || z == radius) {
                            continue;
                        }
                        let sector_x = origin_x.wrapping_add(spacing.wrapping_mul(x));
                        let sector_z = origin_z.wrapping_add(spacing.wrapping_mul(z));
                        let chunk = placement
                            .potential_chunk(self.seed, sector_x, sector_z)
                            .expect("random spread placement");
                        if let Some(found) = search.generating_at(structures, set, chunk)? {
                            hit = Some(found);
                            break 'ring;
                        }
                    }
                }
                if let Some(found) = hit {
                    found_something = true;
                    let d = dist_sqr(pos, found.0);
                    if d < nearest_dist {
                        nearest_dist = d;
                        nearest = Some(found);
                    }
                }
            }
            if found_something {
                return Ok(nearest);
            }
        }
        Ok(nearest)
    }
}

/// `Mth.outFromOrigin`: heights around `origin` within `low..=high`, above
/// before below at each distance; where one side ends, the other goes on.
fn heights(origin: i32, low: i32, high: i32, step: i32) -> Vec<i32> {
    let origin = origin.clamp(low, high);
    let mut out = vec![origin];
    let mut distance = step;
    while origin - distance >= low || origin + distance <= high {
        out.extend(
            [origin + distance, origin - distance]
                .into_iter()
                .filter(|y| (low..=high).contains(y)),
        );
        distance += step;
    }
    out
}

/// `/locate biome` (VMC-060b1): `BiomeSource.findClosestBiome3d` with the
/// command's own distances. Columns 32 blocks apart are asked in a square
/// spiral out to 6,400 blocks (east, south, west, north), each at heights 64
/// apart from `pos` within the level's `bounds` (lowest block and height).
pub fn closest_biome(
    biomes: &ClimateBiomes,
    wanted: &[u16],
    pos: (i32, i32, i32),
    bounds: (i32, i32),
) -> Option<((i32, i32, i32), u16)> {
    const ACROSS: i32 = 32;
    const LEGS: i32 = 4 * (6400 / ACROSS);
    let possible = biomes.possible();
    if !wanted.iter().any(|biome| possible.contains(biome)) {
        return None;
    }
    let ys = heights(pos.1, bounds.0 + 1, bounds.0 + bounds.1, 64);
    let mut ctx = Context::cached();
    let mut column = |x: i32, z: i32| {
        let (x, z) = (
            pos.0.wrapping_add(x * ACROSS),
            pos.2.wrapping_add(z * ACROSS),
        );
        ys.iter().find_map(|&y| {
            let biome = biomes.point(&mut ctx, x >> 2, y >> 2, z >> 2);
            wanted.contains(&biome).then_some(((x, y, z), biome))
        })
    };
    let (mut x, mut z) = (0, 0);
    if let Some(found) = column(x, z) {
        return Some(found);
    }
    for leg in 0..=LEGS {
        let (dx, dz) = [(1, 0), (0, 1), (-1, 0), (0, -1)][(leg % 4) as usize];
        // The last leg ends where the square is closed.
        for _ in 0..leg / 2 + i32::from(leg < LEGS) {
            (x, z) = (x + dx, z + dz);
            if let Some(found) = column(x, z) {
                return Some(found);
            }
        }
    }
    None
}
