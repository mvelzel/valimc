//! Noise terrain (VMC-024a): vanilla's `NoiseChunk` with its aquifer. A
//! chunk's final density is sampled over the whole chunk at block resolution
//! through one cached sampling context, then each column becomes solid, fluid
//! or air as the aquifer chooses. The aquifer point-samples its noises through
//! the same context, after the surface-level volume and the density volume, so
//! the sampling order follows vanilla's.

use std::collections::HashMap;
use std::sync::Arc;

use super::bounds::Known;
use super::java::floor_f32;
use super::random::Positional;
use super::sampler::{Context, Sampler};
use super::volume::Volume;

/// `DimensionType.WAY_BELOW_MIN_Y`: the fluid level of a dry aquifer.
const WAY_BELOW_MIN_Y: i32 = -32512;
/// Below this level the global fluid is lava.
const LAVA_LEVEL: i32 = -54;

/// The block states terrain places, as global state ids.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TerrainBlocks {
    pub air: u16,
    pub water: u16,
    pub lava: u16,
    pub default_fluid: u16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct FluidStatus {
    level: i32,
    fluid: u16,
}

impl FluidStatus {
    fn at(&self, y: i32, air: u16) -> u16 {
        if y < self.level { self.fluid } else { air }
    }
}

/// The global fluid: lava below -54 (or below sea level, if that is lower),
/// the default fluid below sea level.
#[derive(Clone, Copy, Debug)]
pub struct FluidPicker {
    pub sea_level: i32,
    pub blocks: TerrainBlocks,
}

impl FluidPicker {
    fn at(&self, y: i32) -> FluidStatus {
        if y < LAVA_LEVEL.min(self.sea_level) {
            FluidStatus {
                level: LAVA_LEVEL,
                fluid: self.blocks.lava,
            }
        } else {
            FluidStatus {
                level: self.sea_level,
                fluid: self.blocks.default_fluid,
            }
        }
    }
}

/// The aquifer functions of noise settings, compiled.
#[derive(Clone, Debug)]
pub struct AquiferSamplers {
    pub barrier: Arc<Sampler>,
    pub floodedness: Arc<Sampler>,
    pub spread: Arc<Sampler>,
    pub lava: Arc<Sampler>,
    pub exclusion: Arc<Sampler>,
    pub surface_level: Arc<Sampler>,
}

fn grid_xz(block: i32) -> i32 {
    block >> 4
}

fn from_grid_xz(grid: i32, offset: i32) -> i32 {
    (grid << 4) + offset
}

fn grid_y(block: i32) -> i32 {
    block.div_euclid(12)
}

fn from_grid_y(grid: i32, offset: i32) -> i32 {
    grid * 12 + offset
}

fn quart_floor(block: i32) -> i32 {
    (block >> 2) << 2
}

fn similarity(d1: i32, d2: i32) -> f64 {
    1.0 - (d2 - d1) as f64 / 25.0
}

/// `similarity(10², 12²)`: closer aquifer pairs may flow into each other.
fn flowing_update_similarity() -> f64 {
    similarity(100, 144)
}

const SURFACE_OFFSETS: [(i32, i32); 13] = [
    (0, 0),
    (-2, -1),
    (-1, -1),
    (0, -1),
    (1, -1),
    (-3, 0),
    (-2, 0),
    (-1, 0),
    (1, 0),
    (-2, 1),
    (-1, 1),
    (0, 1),
    (1, 1),
];

/// Vanilla's `NoiseBasedAquifer` for one noise chunk.
pub struct NoiseAquifer<'a> {
    samplers: &'a AquiferSamplers,
    positional: Positional,
    picker: FluidPicker,
    status_cache: Vec<Option<FluidStatus>>,
    location_cache: Vec<Option<(i32, i32, i32)>>,
    min_grid: [i32; 3],
    grid_size_x: i32,
    grid_size_z: i32,
    skip_sampling_above_y: i32,
    surface_levels: HashMap<(i32, i32), i32>,
    should_schedule_fluid_update: bool,
    around: Around,
}

/// The twelve aquifer centres around the blocks of one grid cell.
#[derive(Default)]
struct Around {
    cell: Option<[i32; 3]>,
    index: [usize; 12],
    x: [i32; 12],
    y: [i32; 12],
    z: [i32; 12],
}

impl Around {
    fn nearest(&self, x: i32, y: i32, z: i32) -> Nearest {
        let mut keys = [0u32; 12];
        for (k, key) in keys.iter_mut().enumerate() {
            let (dx, dy, dz) = (self.x[k] - x, self.y[k] - y, self.z[k] - z);
            *key = ((dx * dx + dy * dy + dz * dz) as u32) << 4 | (11 - k as u32);
        }
        Nearest(keys)
    }
}

/// The centres from the closest outwards, the later of two equally close
/// first: a key is the squared distance (below 2²⁸ from inside the cell) and
/// the centre's place from the end, so the smallest key is the next centre.
/// Taking the minimum has no branches; most blocks need only two centres.
struct Nearest([u32; 12]);

impl Nearest {
    /// The next centre's squared distance and place.
    fn take(&mut self) -> (i32, usize) {
        let least = self.0.iter().copied().fold(u32::MAX, u32::min);
        for key in &mut self.0 {
            *key = if *key == least { u32::MAX } else { *key };
        }
        ((least >> 4) as i32, 11 - (least & 15) as usize)
    }
}

impl<'a> NoiseAquifer<'a> {
    fn new(
        ctx: &mut Context,
        samplers: &'a AquiferSamplers,
        positional: Positional,
        volume: &Volume,
        picker: FluidPicker,
    ) -> Self {
        let min_grid_x = grid_xz(volume.min[0] - 5);
        let max_grid_x = grid_xz(volume.max_block(0) - 5) + 1;
        let min_grid_y = grid_y(volume.min[1] + 1) - 1;
        let max_grid_y = grid_y(volume.max_block(1) + 1) + 1;
        let min_grid_z = grid_xz(volume.min[2] - 5);
        let max_grid_z = grid_xz(volume.max_block(2) - 5) + 1;
        let (gx, gy, gz) = (
            max_grid_x - min_grid_x + 1,
            max_grid_y - min_grid_y + 1,
            max_grid_z - min_grid_z + 1,
        );
        let total = (gx * gy * gz) as usize;
        let mut aquifer = NoiseAquifer {
            samplers,
            positional,
            picker,
            status_cache: vec![None; total],
            location_cache: vec![None; total],
            min_grid: [min_grid_x, min_grid_y, min_grid_z],
            grid_size_x: gx,
            grid_size_z: gz,
            skip_sampling_above_y: 0,
            surface_levels: HashMap::new(),
            should_schedule_fluid_update: false,
            around: Around::default(),
        };
        let max_surface = aquifer.max_surface_level(
            ctx,
            from_grid_xz(min_grid_x, 0),
            from_grid_xz(min_grid_z, 0),
            from_grid_xz(max_grid_x, 9),
            from_grid_xz(max_grid_z, 9),
        );
        let skip_grid_y = grid_y(max_surface + 8 + 12) + 1;
        aquifer.skip_sampling_above_y = from_grid_y(skip_grid_y, 11) - 1;
        aquifer
    }

    /// Samples the surface level over the aquifer's quarts and caches it.
    fn max_surface_level(
        &mut self,
        ctx: &mut Context,
        min_x: i32,
        min_z: i32,
        max_x: i32,
        max_z: i32,
    ) -> i32 {
        let (min_qx, max_qx, min_qz, max_qz) = (min_x >> 2, max_x >> 2, min_z >> 2, max_z >> 2);
        let volume = Volume {
            size: [max_qx - min_qx + 1, 1, max_qz - min_qz + 1],
            min: [min_qx << 2, 0, min_qz << 2],
            step: [4, 1, 4],
        };
        let mut buffer = vec![0.0f32; volume.len()];
        self.samplers.surface_level.fill(ctx, &mut buffer, &volume);
        let mut max_y = i32::MIN;
        for z in 0..volume.size[2] {
            for x in 0..volume.size[0] {
                let level = floor_f32(buffer[volume.index(x, 0, z)]);
                self.surface_levels
                    .insert((volume.block(0, x), volume.block(2, z)), level);
                max_y = max_y.max(level);
            }
        }
        max_y
    }

    fn surface_level(&mut self, ctx: &mut Context, x: i32, z: i32) -> i32 {
        let key = (quart_floor(x), quart_floor(z));
        if let Some(&level) = self.surface_levels.get(&key) {
            return level;
        }
        let level = floor_f32(self.samplers.surface_level.value(ctx, key.0, 0, key.1));
        self.surface_levels.insert(key, level);
        level
    }

    fn index(&self, gx: i32, gy: i32, gz: i32) -> usize {
        let (x, y, z) = (
            gx - self.min_grid[0],
            gy - self.min_grid[1],
            gz - self.min_grid[2],
        );
        ((y * self.grid_size_z + z) * self.grid_size_x + x) as usize
    }

    fn location(&mut self, gx: i32, gy: i32, gz: i32) -> (usize, (i32, i32, i32)) {
        let index = self.index(gx, gy, gz);
        if let Some(location) = self.location_cache[index] {
            return (index, location);
        }
        let mut random = self.positional.at(gx, gy, gz);
        let x = from_grid_xz(gx, random.next_int_bounded(10));
        let y = from_grid_y(gy, random.next_int_bounded(9));
        let z = from_grid_xz(gz, random.next_int_bounded(10));
        // Stored packed as a block position in vanilla; positions here stay in range.
        self.location_cache[index] = Some((x, y, z));
        (index, (x, y, z))
    }

    fn look_around(&mut self, cell: [i32; 3]) {
        let mut k = 0;
        for x1 in 0..=1 {
            for y1 in -1..=1 {
                for z1 in 0..=1 {
                    let (index, (x, y, z)) =
                        self.location(cell[0] + x1, cell[1] + y1, cell[2] + z1);
                    self.around.index[k] = index;
                    (self.around.x[k], self.around.y[k], self.around.z[k]) = (x, y, z);
                    k += 1;
                }
            }
        }
        self.around.cell = Some(cell);
    }

    fn status(&mut self, ctx: &mut Context, index: usize) -> FluidStatus {
        if let Some(status) = self.status_cache[index] {
            return status;
        }
        let (x, y, z) = self.location_cache[index].expect("located before its status");
        let status = self.compute_fluid(ctx, x, y, z);
        self.status_cache[index] = Some(status);
        status
    }

    fn compute_substance(
        &mut self,
        ctx: &mut Context,
        x: i32,
        y: i32,
        z: i32,
        density: f64,
    ) -> Option<u16> {
        let air = self.picker.blocks.air;
        let lava = self.picker.blocks.lava;
        let water = self.picker.blocks.water;
        if density > 0.0 {
            self.should_schedule_fluid_update = false;
            return None;
        }
        let global = self.picker.at(y);
        if y > self.skip_sampling_above_y {
            self.should_schedule_fluid_update = false;
            return Some(global.at(y, air));
        }
        if global.at(y, air) == lava {
            self.should_schedule_fluid_update = false;
            return Some(lava);
        }
        let (ax, ay, az) = (grid_xz(x - 5), grid_y(y + 1), grid_xz(z - 5));
        if self.around.cell != Some([ax, ay, az]) {
            self.look_around([ax, ay, az]);
        }
        let mut nearest = self.around.nearest(x, y, z);
        let (distance1, centre1) = nearest.take();
        let (distance2, centre2) = nearest.take();
        let flowing = flowing_update_similarity();
        let status1 = self.status(ctx, self.around.index[centre1]);
        let similarity12 = similarity(distance1, distance2);
        let fluid = status1.at(y, air);
        if similarity12 <= 0.0 {
            self.should_schedule_fluid_update = if similarity12 >= flowing {
                status1 != self.status(ctx, self.around.index[centre2])
            } else {
                false
            };
            return Some(fluid);
        }
        if fluid == water && self.picker.at(y - 1).at(y - 1, air) == lava {
            self.should_schedule_fluid_update = true;
            return Some(fluid);
        }
        let mut barrier = f64::NAN;
        let status2 = self.status(ctx, self.around.index[centre2]);
        let barrier12 =
            similarity12 * self.pressure(ctx, [x, y, z], &mut barrier, status1, status2);
        if density + barrier12 > 0.0 {
            self.should_schedule_fluid_update = false;
            return None;
        }
        let (distance3, centre3) = nearest.take();
        let status3 = self.status(ctx, self.around.index[centre3]);
        let similarity13 = similarity(distance1, distance3);
        if similarity13 > 0.0 {
            let barrier13 = similarity12
                * similarity13
                * self.pressure(ctx, [x, y, z], &mut barrier, status1, status3);
            if density + barrier13 > 0.0 {
                self.should_schedule_fluid_update = false;
                return None;
            }
        }
        let similarity23 = similarity(distance2, distance3);
        if similarity23 > 0.0 {
            let barrier23 = similarity12
                * similarity23
                * self.pressure(ctx, [x, y, z], &mut barrier, status2, status3);
            if density + barrier23 > 0.0 {
                self.should_schedule_fluid_update = false;
                return None;
            }
        }
        let may_flow12 = status1 != status2;
        let may_flow23 = similarity23 >= flowing && status2 != status3;
        let may_flow13 = similarity13 >= flowing && status1 != status3;
        self.should_schedule_fluid_update = if may_flow12 || may_flow23 || may_flow13 {
            true
        } else {
            similarity13 >= flowing && {
                let (distance4, centre4) = nearest.take();
                similarity(distance1, distance4) >= flowing
                    && status1 != self.status(ctx, self.around.index[centre4])
            }
        };
        Some(fluid)
    }

    fn pressure(
        &mut self,
        ctx: &mut Context,
        [x, y, z]: [i32; 3],
        barrier: &mut f64,
        first: FluidStatus,
        second: FluidStatus,
    ) -> f64 {
        let (air, lava, water) = (
            self.picker.blocks.air,
            self.picker.blocks.lava,
            self.picker.blocks.water,
        );
        let (a, b) = (first.at(y, air), second.at(y, air));
        if (a == lava && b == water) || (a == water && b == lava) {
            return 2.0;
        }
        let level_diff = (first.level - second.level).abs();
        if level_diff == 0 {
            return 0.0;
        }
        let average = 0.5 * (first.level + second.level) as f64;
        let above_average = y as f64 + 0.5 - average;
        let base = level_diff as f64 / 2.0;
        let towards_middle = base - above_average.abs();
        let gradient = if above_average > 0.0 {
            let center = 0.0 + towards_middle;
            if center > 0.0 {
                center / 1.5
            } else {
                center / 2.5
            }
        } else {
            let center = 3.0 + towards_middle;
            if center > 0.0 {
                center / 3.0
            } else {
                center / 10.0
            }
        };
        let noise = if !(-2.0..=2.0).contains(&gradient) {
            0.0
        } else {
            if barrier.is_nan() {
                *barrier = self.samplers.barrier.value(ctx, x, y, z) as f64;
            }
            *barrier
        };
        2.0 * (noise + gradient)
    }

    fn compute_fluid(&mut self, ctx: &mut Context, x: i32, y: i32, z: i32) -> FluidStatus {
        let air = self.picker.blocks.air;
        let global = self.picker.at(y);
        let mut lowest = i32::MAX;
        let (top, bottom) = (y + 12, y - 12);
        let mut center_under_fluid = false;
        for (ox, oz) in SURFACE_OFFSETS {
            let (sx, sz) = (x + (ox << 4), z + (oz << 4));
            let level = self.surface_level(ctx, sx, sz);
            let adjusted = level + 8;
            let start = ox == 0 && oz == 0;
            if start && bottom > adjusted {
                return global;
            }
            let pokes_above = top > adjusted;
            if pokes_above || start {
                let at_surface = self.picker.at(adjusted);
                if at_surface.at(adjusted, air) != air {
                    if start {
                        center_under_fluid = true;
                    }
                    if pokes_above {
                        return at_surface;
                    }
                }
            }
            lowest = lowest.min(level);
        }
        let level = self.fluid_surface_level(ctx, [x, y, z], global, lowest, center_under_fluid);
        FluidStatus {
            level,
            fluid: self.fluid_type(ctx, x, y, z, global, level),
        }
    }

    fn fluid_surface_level(
        &mut self,
        ctx: &mut Context,
        [x, y, z]: [i32; 3],
        global: FluidStatus,
        lowest: i32,
        center_under_fluid: bool,
    ) -> i32 {
        let (partially, fully) = if self.samplers.exclusion.value(ctx, x, y, z) as f64 > 0.0 {
            (-1.0, -1.0)
        } else {
            let below_surface = (lowest + 8 - y) as f64;
            let factor = if center_under_fluid {
                let t = below_surface / 64.0;
                if t < 0.0 {
                    1.0
                } else if t > 1.0 {
                    0.0
                } else {
                    1.0 + t * (0.0 - 1.0)
                }
            } else {
                0.0
            };
            let noise = self.samplers.floodedness.value(ctx, x, y, z) as f64;
            let noise = if noise < -1.0 { -1.0 } else { noise.min(1.0) };
            let map = |to_min: f64, to_max: f64| {
                let t = (factor - 1.0) / (0.0 - 1.0);
                to_min + t * (to_max - to_min)
            };
            (noise - map(-0.8, 0.4), noise - map(-0.3, 0.8))
        };
        if fully > 0.0 {
            global.level
        } else if partially > 0.0 {
            self.randomized_fluid_level(ctx, x, y, z, lowest)
        } else {
            WAY_BELOW_MIN_Y
        }
    }

    fn randomized_fluid_level(
        &mut self,
        ctx: &mut Context,
        x: i32,
        y: i32,
        z: i32,
        lowest: i32,
    ) -> i32 {
        let (cx, cy, cz) = (x.div_euclid(16), y.div_euclid(40), z.div_euclid(16));
        let middle = cy * 40 + 20;
        let spread = (self.samplers.spread.value(ctx, cx, cy, cz) * 10.0) as f64;
        let quantized = (spread / 3.0).floor() as i32 * 3;
        lowest.min(middle + quantized)
    }

    fn fluid_type(
        &mut self,
        ctx: &mut Context,
        x: i32,
        y: i32,
        z: i32,
        global: FluidStatus,
        level: i32,
    ) -> u16 {
        let lava = self.picker.blocks.lava;
        if level <= -10 && level != WAY_BELOW_MIN_Y && global.fluid != lava {
            let (cx, cy, cz) = (x.div_euclid(64), y.div_euclid(40), z.div_euclid(64));
            let noise = self.samplers.lava.value(ctx, cx, cy, cz) as f64;
            if noise.abs() > 0.3 {
                return lava;
            }
        }
        global.fluid
    }
}

/// A noise chunk's aquifer: vanilla's noise-based aquifer, or the disabled
/// one that places the global fluid wherever density is not positive.
pub enum Aquifer<'a> {
    Noise(Box<NoiseAquifer<'a>>),
    Disabled(FluidPicker),
}

impl<'a> Aquifer<'a> {
    /// Creates the aquifer as `NoiseChunk` does; the noise-based one samples
    /// the surface level around the chunk through `ctx` immediately.
    pub fn new(
        ctx: &mut Context,
        samplers: Option<(&'a AquiferSamplers, Positional)>,
        volume: &Volume,
        sea_level: i32,
        blocks: TerrainBlocks,
    ) -> Aquifer<'a> {
        let picker = FluidPicker { sea_level, blocks };
        match samplers {
            Some((samplers, positional)) => Aquifer::Noise(Box::new(NoiseAquifer::new(
                ctx, samplers, positional, volume, picker,
            ))),
            None => Aquifer::Disabled(picker),
        }
    }

    /// `computeSubstance`: `None` where it is solid.
    pub fn compute_substance(
        &mut self,
        ctx: &mut Context,
        x: i32,
        y: i32,
        z: i32,
        density: f64,
    ) -> Option<u16> {
        match self {
            Aquifer::Noise(aquifer) => aquifer.compute_substance(ctx, x, y, z, density),
            Aquifer::Disabled(picker) => {
                if density > 0.0 {
                    None
                } else {
                    Some(picker.at(y).at(y, picker.blocks.air))
                }
            }
        }
    }

    /// What is at a height where the density is not positive and only the
    /// global fluid counts.
    fn global_fluid(&self, y: i32) -> u16 {
        let picker = match self {
            Aquifer::Noise(aquifer) => &aquifer.picker,
            Aquifer::Disabled(picker) => picker,
        };
        picker.at(y).at(y, picker.blocks.air)
    }

    /// The height above which only whether the density is positive counts.
    fn weighs_density_to(&self) -> i32 {
        match self {
            Aquifer::Noise(aquifer) => aquifer.skip_sampling_above_y,
            Aquifer::Disabled(_) => i32::MIN,
        }
    }

    pub fn should_schedule_fluid_update(&self) -> bool {
        match self {
            Aquifer::Noise(aquifer) => aquifer.should_schedule_fluid_update,
            Aquifer::Disabled(_) => false,
        }
    }
}

/// How finely the top of the sampled density is chosen. Whole cells of what
/// it interpolates, so that sampling less changes nothing below.
const SKY_STEP: i32 = 16;

/// The part of `volume` from its bottom up to above which the density is
/// surely not positive, and above `weighed`.
fn below_sky(ctx: &Context, density: &Sampler, weighed: i32, volume: &Volume) -> Volume {
    let up_to = |steps: i32| {
        let mut part = *volume;
        part.size[1] = (steps * SKY_STEP).min(volume.size[1]);
        part
    };
    // With a context of its own: what `ctx` last sampled stays as it is.
    let mut known = Known::new(ctx.beardifier.clone());
    let mut is_sky_above = |steps: i32| {
        let from = steps * SKY_STEP;
        let mut above = *volume;
        above.min[1] += from;
        above.size[1] -= from;
        above.min[1] > weighed && density.bounds(&mut known, &above).1 <= 0.0
    };
    // The fewest steps with only sky above them: more steps leave less above.
    let (mut low, mut high) = (0, (volume.size[1] - 1) / SKY_STEP + 1);
    while low < high {
        let middle = (low + high) / 2;
        if is_sky_above(middle) {
            high = middle;
        } else {
            low = middle + 1;
        }
    }
    up_to(high)
}

/// What a noise column holds where it is solid, which is no state id.
pub const SOLID: u16 = u16::MAX;

/// One column of the noise terrain (`NoiseColumn`): from the bottom, `SOLID`,
/// a fluid's state or air.
pub struct NoiseColumn {
    pub min_y: i32,
    pub blocks: Vec<u16>,
    /// Which fluids are to be updated.
    pub fluid_updates: Vec<bool>,
    /// The place of the highest block that is not air; -1 without one.
    pub top: i32,
    /// How much higher the column behind it is than the one before, on X and Z.
    pub gradient: [i32; 2],
    air: u16,
}

impl NoiseColumn {
    pub fn new(min_y: i32, height: i32, air: u16) -> NoiseColumn {
        let height = height.max(0) as usize;
        NoiseColumn {
            min_y,
            blocks: vec![air; height],
            fluid_updates: vec![false; height],
            top: -1,
            gradient: [0; 2],
            air,
        }
    }

    /// The height above its highest block that is not air.
    pub fn first_free(&self) -> i32 {
        self.min_y + self.top + 1
    }

    /// The height above its highest solid block, or its bottom.
    pub fn first_free_of_solid(&self) -> i32 {
        let solid = self.blocks.iter().rposition(|&block| block == SOLID);
        self.min_y + solid.map_or(0, |top| top as i32 + 1)
    }

    /// What is at a height; air outside the column.
    pub fn block(&self, y: i32) -> u16 {
        let index = usize::try_from(y - self.min_y);
        let block = index.ok().and_then(|i| self.blocks.get(i));
        block.copied().unwrap_or(self.air)
    }

    pub fn set_solid(&mut self, y: i32) {
        let index = y - self.min_y;
        self.blocks[index as usize] = SOLID;
        self.top = self.top.max(index);
    }

    pub fn max_y(&self) -> i32 {
        self.min_y + self.blocks.len() as i32 - 1
    }

    /// The place of the lowest block of the solid run that ends below `index`;
    /// `None` when it goes on to the bottom.
    pub fn ceiling_below(&self, index: usize) -> Option<usize> {
        self.blocks[..index]
            .iter()
            .rposition(|&block| block != SOLID)
            .map(|open| open + 1)
    }
}

/// The noise terrain of `volume` (`NoiseChunk`): its density, and how high
/// each of its columns goes.
pub struct NoiseTerrain {
    volume: Volume,
    /// The part of `volume` whose density counts, from the bottom up.
    ground: Volume,
    density: Vec<f32>,
    /// The place of each column's highest block that is not air, Z then X.
    tops: Vec<i32>,
    air: u16,
}

impl NoiseTerrain {
    /// Samples `final_density` over `volume` through the noise chunk's context,
    /// after its `aquifer` was made with it.
    pub fn new(
        ctx: &mut Context,
        final_density: &Sampler,
        aquifer: &mut Aquifer,
        volume: Volume,
        air: u16,
    ) -> NoiseTerrain {
        // Above the ground only the density's sign counts, and it is not sampled.
        let ground = below_sky(ctx, final_density, aquifer.weighs_density_to(), &volume);
        let mut density = vec![0.0f32; ground.len()];
        if !ground.is_empty() {
            final_density.fill(ctx, &mut density, &ground);
        }
        let mut terrain = NoiseTerrain {
            volume,
            ground,
            density,
            tops: Vec::new(),
            air,
        };
        // Above the ground every column is alike.
        let sky = (ground.size[1]..volume.size[1])
            .rev()
            .find(|&iy| aquifer.global_fluid(volume.block(1, iy)) != air);
        let columns = (0..volume.size[2]).flat_map(|z| (0..volume.size[0]).map(move |x| (x, z)));
        terrain.tops = columns
            .map(|(x, z)| sky.unwrap_or_else(|| terrain.top(ctx, aquifer, x, z)))
            .collect();
        terrain
    }

    /// The place of the highest block of the ground that is not air.
    fn top(&self, ctx: &mut Context, aquifer: &mut Aquifer, ix: i32, iz: i32) -> i32 {
        (0..self.ground.size[1])
            .rev()
            .find(|&iy| self.substance(ctx, aquifer, [ix, iy, iz]) != Some(self.air))
            .unwrap_or(-1)
    }

    fn substance(&self, ctx: &mut Context, aquifer: &mut Aquifer, at: [i32; 3]) -> Option<u16> {
        let density = self.density[self.ground.index(at[0], at[1], at[2])] as f64;
        let [x, y, z] = std::array::from_fn(|a| self.volume.block(a, at[a]));
        aquifer.compute_substance(ctx, x, y, z, density)
    }

    fn top_at(&self, x: i32, z: i32) -> i32 {
        let (wide, long) = (self.volume.size[0], self.volume.size[2]);
        self.tops[(x.clamp(0, wide - 1) + z.clamp(0, long - 1) * wide) as usize]
    }

    /// `prepareColumn`: column (`ix`, `iz`) of the volume, into `column`.
    pub fn column(
        &self,
        ctx: &mut Context,
        aquifer: &mut Aquifer,
        (ix, iz): (i32, i32),
        column: &mut NoiseColumn,
    ) {
        let top = self.top_at(ix, iz);
        column.blocks.fill(self.air);
        column.fluid_updates.fill(false);
        column.top = top;
        column.gradient = [
            self.top_at(ix + 1, iz) - self.top_at(ix - 1, iz),
            self.top_at(ix, iz + 1) - self.top_at(ix, iz - 1),
        ];
        for iy in 0..=top {
            let index = iy as usize;
            if iy >= self.ground.size[1] {
                column.blocks[index] = aquifer.global_fluid(self.volume.block(1, iy));
                continue;
            }
            match self.substance(ctx, aquifer, [ix, iy, iz]) {
                None => column.blocks[index] = SOLID,
                Some(state) if state != self.air => {
                    column.blocks[index] = state;
                    column.fluid_updates[index] = aquifer.should_schedule_fluid_update();
                }
                Some(_) => {}
            }
        }
    }

    /// The height above the highest block that is not air.
    pub fn first_free(&self) -> i32 {
        self.volume.min[1] + self.tops.iter().copied().max().unwrap_or(-1) + 1
    }

    pub fn volume(&self) -> &Volume {
        &self.volume
    }

    /// `volumeWithBlocks`: the volume up to its highest block.
    pub fn volume_with_blocks(&self) -> Volume {
        let mut volume = self.volume;
        volume.size[1] = (self.first_free() - volume.min[1]).max(1);
        volume
    }

    /// Every column as one block of states (Y fastest from the volume's bottom,
    /// then X, then Z) with `solid` where it is solid, and the fluids to update.
    pub fn filled(&self, ctx: &mut Context, aquifer: &mut Aquifer, solid: u16) -> FilledChunk {
        let volume = &self.volume;
        let mut column = NoiseColumn::new(volume.min[1], volume.size[1], self.air);
        let mut filled = FilledChunk::default();
        for iz in 0..volume.size[2] {
            for ix in 0..volume.size[0] {
                self.column(ctx, aquifer, (ix, iz), &mut column);
                let (x, z) = (volume.block(0, ix), volume.block(2, iz));
                for (iy, (&state, &update)) in
                    column.blocks.iter().zip(&column.fluid_updates).enumerate()
                {
                    filled
                        .blocks
                        .push(if state == SOLID { solid } else { state });
                    if update {
                        filled
                            .fluid_updates
                            .push((x, volume.block(1, iy as i32), z));
                    }
                }
            }
        }
        filled
    }
}

/// A chunk's terrain.
#[derive(Clone, Debug, Default)]
pub struct FilledChunk {
    /// State ids, Y fastest from the volume's bottom, then X, then Z.
    pub blocks: Vec<u16>,
    /// Fluid positions marked for a fluid update.
    pub fluid_updates: Vec<(i32, i32, i32)>,
}

#[cfg(test)]
mod tests {
    use super::super::random::Random;
    use super::*;

    #[test]
    fn nearest_centres_come_closest_first_and_later_of_equals_first() {
        let mut random = Random::legacy(7);
        for _ in 0..500 {
            // A small box, so that many distances are equal.
            let mut around = Around::default();
            for k in 0..12 {
                around.x[k] = random.next_int_bounded(6);
                around.y[k] = random.next_int_bounded(6);
                around.z[k] = random.next_int_bounded(6);
            }
            let mut expected: Vec<(i32, usize)> = (0..12)
                .map(|k| {
                    let (x, y, z) = (around.x[k] - 2, around.y[k] - 3, around.z[k] - 1);
                    (x * x + y * y + z * z, k)
                })
                .collect();
            expected.sort_by_key(|&(distance, k)| (distance, std::cmp::Reverse(k)));
            let mut nearest = around.nearest(2, 3, 1);
            let taken: Vec<_> = (0..12).map(|_| nearest.take()).collect();
            assert_eq!(taken, expected);
        }
    }
}
