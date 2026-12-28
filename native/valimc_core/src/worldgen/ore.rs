//! Ores in blobs (`OreFeature`) and in single blocks (`ScatteredOreFeature`,
//! ancient debris).

use super::blocks::{BlockTable, Heightmap};
use super::feature::Decoration;
use super::java::{cos, mth_sin, sin};
use super::json::Json;
use super::predicate::{RuleTest, offset};
use super::random::Random;
use super::region::Region;

const DIRECTIONS: [[i32; 3]; 6] = [
    [0, -1, 0],
    [0, 1, 0],
    [0, 0, -1],
    [0, 0, 1],
    [-1, 0, 0],
    [1, 0, 0],
];

/// `AbstractOreFeature`: what replaces what, how much of it, and how likely a
/// block next to air is left as it is.
#[derive(Debug)]
struct Config {
    targets: Vec<(RuleTest, u16)>,
    size: i32,
    discard_on_air: f32,
}

impl Config {
    fn parse(json: &Json, table: &BlockTable) -> Result<Config, String> {
        let targets = json
            .field("targets")?
            .as_array()?
            .iter()
            .map(|t| {
                Ok((
                    RuleTest::parse(t.field("target")?, table)?,
                    table.state(t.field("state")?)?,
                ))
            })
            .collect::<Result<_, String>>()?;
        Ok(Config {
            targets,
            size: json.field("size")?.as_i32()?,
            discard_on_air: match json.get("discard_chance_on_air_exposure") {
                Some(v) => v.as_f64()? as f32,
                None => 0.0,
            },
        })
    }

    /// The ore for a block: that of the first target it is, unless it is left
    /// for the air next to it, which `is_air` tells.
    fn ore(
        &self,
        table: &BlockTable,
        region: &mut Region,
        random: &mut Random,
        pos: [i32; 3],
        is_air: impl Fn(&mut Region, [i32; 3]) -> bool,
    ) -> Option<u16> {
        let state = region.get(pos);
        let mut targets = self.targets.iter();
        let (_, ore) = targets.find(|(target, _)| target.test(table, state, pos, random))?;
        let skips_air_check = if self.discard_on_air <= 0.0 {
            true
        } else if self.discard_on_air >= 1.0 {
            false
        } else {
            random.next_float() >= self.discard_on_air
        };
        let mut around = DIRECTIONS.iter().map(|step| offset(pos, *step));
        (skips_air_check || !around.any(|pos| is_air(region, pos))).then_some(*ore)
    }
}

/// `OreFeature`: a vein of spheres along a line.
#[derive(Debug)]
pub struct Ore(Config);

/// A sphere of a vein; one inside another has no radius left.
struct Sphere {
    centre: [f64; 3],
    radius: f64,
}

/// The square a vein stays in, and the lowest and highest block it takes of
/// each of its columns, X outer.
struct Columns {
    start: [i32; 2],
    size: i32,
    heights: Vec<(i32, i32)>,
}

impl Ore {
    pub fn parse(json: &Json, table: &BlockTable) -> Result<Ore, String> {
        Ok(Ore(Config::parse(json, table)?))
    }

    /// `OreFeature.place`.
    pub fn place(
        &self,
        d: &Decoration,
        region: &mut Region,
        random: &mut Random,
        origin: [i32; 3],
    ) -> bool {
        let size = self.0.size;
        let dir = (random.next_float() * std::f64::consts::PI as f32) as f64;
        let spread = size as f32 / 8.0;
        let max_radius = ((size as f32 / 16.0 * 2.0 + 1.0) / 2.0).ceil() as i32;
        let (dx, dz) = (sin(dir) * spread as f64, cos(dir) * spread as f64);
        let [x, y, z] = origin;
        let y0 = (y + random.next_int_bounded(3) - 2) as f64;
        let y1 = (y + random.next_int_bounded(3) - 2) as f64;
        let from = [x as f64 + dx, y0, z as f64 + dz];
        let to = [x as f64 - dx, y1, z as f64 - dz];
        let reach = spread.ceil() as i32 + max_radius;
        let columns = Columns {
            start: [x - reach, z - reach],
            size: 2 * reach,
            heights: vec![(i32::MAX, i32::MIN); (4 * reach * reach) as usize],
        };
        // `anyHeightMatches`.
        let lowest = y - 2 - max_radius;
        let ground = (0..columns.heights.len())
            .map(|index| columns.place(index))
            .any(|[x, z]| region.height_at(Heightmap::OceanFloorWg, x, z) >= lowest);
        ground && self.place_vein(&d.table, region, random, (from, to), columns)
    }

    /// `OreFeature.doPlace`.
    fn place_vein(
        &self,
        table: &BlockTable,
        region: &mut Region,
        random: &mut Random,
        (from, to): ([f64; 3], [f64; 3]),
        mut columns: Columns,
    ) -> bool {
        let heights = (region.min_y(), region.min_y() + region.height() - 1);
        for sphere in self.spheres(random, from, to) {
            if sphere.radius >= 0.0 {
                columns.add(&sphere, heights);
            }
        }
        // `BulkSectionAccess.getBlockState`: air outside the world's height.
        let is_air = |region: &mut Region, pos: [i32; 3]| {
            region.is_outside_build_height(pos[1]) || region.is_air_at(pos)
        };
        let mut placed = false;
        for (index, &(low, high)) in columns.heights.iter().enumerate() {
            let [x, z] = columns.place(index);
            if low > high || !region.can_write([x, low, z]) {
                continue;
            }
            for y in low..=high {
                let pos = [x, y, z];
                if let Some(ore) = self.0.ore(table, region, random, pos, is_air) {
                    region.set_raw(pos, ore);
                    placed = true;
                }
            }
        }
        placed
    }

    fn spheres(&self, random: &mut Random, from: [f64; 3], to: [f64; 3]) -> Vec<Sphere> {
        let size = self.0.size;
        let mut spheres: Vec<Sphere> = (0..size)
            .map(|i| {
                let step = i as f32 / size as f32;
                let thickness = random.next_double() * size as f64 / 16.0;
                let bulge = mth_sin((std::f64::consts::PI as f32 * step) as f64) + 1.0;
                Sphere {
                    centre: std::array::from_fn(|a| from[a] + step as f64 * (to[a] - from[a])),
                    radius: (bulge as f64 * thickness + 1.0) / 2.0,
                }
            })
            .collect();
        let widest = spheres.iter().fold(0.0f64, |r, s| r.max(s.radius));
        let [dx, dy, dz] = std::array::from_fn(|a| to[a] - from[a]);
        let step = (dx * dx + dy * dy + dz * dz).sqrt() / size as f64;
        for i in 0..spheres.len() {
            let radius = spheres[i].radius;
            if radius <= 0.0 {
                continue;
            }
            for j in i + 1..spheres.len() {
                if spheres[j].radius <= 0.0 {
                    continue;
                }
                let apart = (j - i) as f64 * step;
                let wider = radius - spheres[j].radius;
                if wider * wider > apart * apart {
                    if wider <= 0.0 {
                        spheres[i].radius = -1.0;
                        break;
                    }
                    spheres[j].radius = -1.0;
                }
                if apart > widest {
                    break;
                }
            }
        }
        spheres
    }
}

impl Columns {
    fn place(&self, index: usize) -> [i32; 2] {
        let index = index as i32;
        [
            self.start[0] + index / self.size,
            self.start[1] + index % self.size,
        ]
    }

    /// Takes the blocks of a sphere whose centres are inside it, and any
    /// between it and what was taken before.
    fn add(&mut self, sphere: &Sphere, (min_y, max_y): (i32, i32)) {
        let [cx, cy, cz] = sphere.centre;
        let radius = sphere.radius;
        let square = radius * radius;
        let range = |centre: f64, start: i32| {
            let low = ((centre - radius).floor() as i32).max(start);
            let high = ((centre + radius).floor() as i32).min(start + self.size - 1);
            low..=high.max(low)
        };
        let (across, along) = (range(cx, self.start[0]), range(cz, self.start[1]));
        for x in across {
            let dx = x as f64 + 0.5 - cx;
            let after_x = square - dx * dx;
            if after_x <= 0.0 {
                continue;
            }
            for z in along.clone() {
                let dz = z as f64 + 0.5 - cz;
                let left = after_x - dz * dz;
                if left <= 0.0 {
                    continue;
                }
                let half = left.sqrt();
                let low = ((cy - 0.5 - half).floor() as i32 + 1).max(min_y);
                let high = ((cy - 0.5 + half).ceil() as i32 - 1).min(max_y);
                if low <= high {
                    let index = (x - self.start[0]) * self.size + z - self.start[1];
                    let taken = &mut self.heights[index as usize];
                    *taken = (taken.0.min(low), taken.1.max(high));
                }
            }
        }
    }
}

/// `ScatteredOreFeature`: up to `size` single blocks around the origin,
/// spreading out with each try.
#[derive(Debug)]
pub struct ScatteredOre(Config);

impl ScatteredOre {
    pub fn parse(json: &Json, table: &BlockTable) -> Result<ScatteredOre, String> {
        Ok(ScatteredOre(Config::parse(json, table)?))
    }

    /// `getRandomPlacementInOneAxisRelativeToOrigin`: `Math.round` of a float.
    fn axis(random: &mut Random, max: i32) -> i32 {
        let value = (random.next_float() - random.next_float()) * max as f32;
        (value as f64 + 0.5).floor() as i32
    }

    pub fn place(
        &self,
        d: &Decoration,
        region: &mut Region,
        random: &mut Random,
        origin: [i32; 3],
    ) -> bool {
        let tries = random.next_int_bounded(self.0.size + 1);
        for i in 0..tries {
            let max = i.min(7);
            let by = std::array::from_fn(|_| Self::axis(random, max));
            let pos = offset(origin, by);
            let is_air = |region: &mut Region, pos| region.is_air_at(pos);
            if let Some(ore) = self.0.ore(&d.table, region, random, pos, is_air) {
                region.set(pos, ore, 2);
            }
        }
        true
    }
}
