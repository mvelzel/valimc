//! Vanilla's `upscale` density function: its input sampled at the corners of
//! cells and spread over the blocks between them, on each axis by a mode of
//! its own. A volume and a single point round differently, as in vanilla.

use super::interval::Interval;
use super::java::{floor_div, floor_mod, mth_cos};
use super::json::Json;
use super::volume::{Volume, X, Y, Z};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Mode {
    Nearest,
    Linear,
    Cosine,
    Cubic,
    BSpline,
}

impl Mode {
    /// The samples it needs before and after a cell's own corner.
    fn reach(self) -> (i32, i32) {
        match self {
            Mode::Nearest => (0, 0),
            Mode::Linear | Mode::Cosine => (0, 1),
            Mode::Cubic | Mode::BSpline => (1, 2),
        }
    }

    fn samples(self) -> usize {
        let (before, after) = self.reach();
        (before + 1 + after) as usize
    }

    /// Whether a corner's value is the sample taken there.
    fn exact(self) -> bool {
        self != Mode::BSpline
    }

    /// What each sample counts for at `alpha` of the way through a cell.
    fn weights(self, alpha: f32) -> Weights {
        let square = alpha * alpha;
        let cube = alpha * alpha * alpha;
        match self {
            Mode::Nearest => [1.0, 0.0, 0.0, 0.0],
            Mode::Linear => [1.0 - alpha, alpha, 0.0, 0.0],
            Mode::Cosine => {
                let eased = -(mth_cos((std::f32::consts::PI * alpha) as f64) - 1.0) / 2.0;
                [1.0 - eased, eased, 0.0, 0.0]
            }
            Mode::Cubic => [
                -0.5 * cube + square - 0.5 * alpha,
                1.5 * cube - 2.5 * square + 1.0,
                -1.5 * cube + 2.0 * square + 0.5 * alpha,
                0.5 * cube - 0.5 * square,
            ],
            Mode::BSpline => {
                let rest = 1.0 - alpha;
                [
                    rest * rest * rest / 6.0,
                    (3.0 * cube - 6.0 * square + 4.0) / 6.0,
                    (-3.0 * cube + 3.0 * square + 3.0 * alpha + 1.0) / 6.0,
                    cube / 6.0,
                ]
            }
        }
    }
}

type Weights = [f32; 4];

/// How one axis is spread: `Upscale` has them in the order X, Y, Z.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct AxisCells {
    pub mode: Mode,
    pub cell: i32,
}

impl AxisCells {
    pub fn parse(json: &Json) -> Result<AxisCells, String> {
        let cell = json.field("cell_size")?.as_i32()?;
        if !(1..=64).contains(&cell) {
            return Err("an upscale cell is 1 to 64 blocks".into());
        }
        Ok(AxisCells {
            mode: match json.field("mode")?.as_str()? {
                "nearest_neighbor" => Mode::Nearest,
                "interpolate_linear" => Mode::Linear,
                "interpolate_cosine" => Mode::Cosine,
                "interpolate_cubic" => Mode::Cubic,
                "b_spline_cubic" => Mode::BSpline,
                other => return Err(format!("unknown upscale mode {other}")),
            },
            cell,
        })
    }

    fn table(self) -> Vec<Weights> {
        let weights = |i| self.mode.weights(i as f32 / self.cell as f32);
        (0..self.cell).map(weights).collect()
    }

    /// The range after this axis, of what is in `input` before it.
    pub fn range(self, input: Interval) -> Interval {
        let ranges: Vec<Interval> = self
            .table()
            .iter()
            .map(|weights| {
                weights[..self.mode.samples()]
                    .iter()
                    .fold(Interval::exact(0.0), |sum, &weight| {
                        sum + Interval::exact(weight) * input
                    })
            })
            .collect();
        Interval::encapsulating(&ranges)
    }

    /// How `size` places from block `min`, `step` apart, lie in the cells;
    /// `None` when a cell does not divide into such steps.
    fn plan(self, min: i32, size: i32, step: i32) -> Option<Plan> {
        let (mode, cell) = (self.mode, self.cell);
        let step = if size == 1 { cell } else { step };
        let max = min + (size - 1) * step;
        if step % cell == 0 && floor_mod(min, cell) == 0 && mode.exact() {
            return Some(Plan {
                mode: Mode::Nearest,
                exact: true,
                samples: size,
                first_sample: min,
                sample_step: step,
                first_cell: 0,
                cell: 1,
            });
        }
        if cell % step != 0 {
            return None;
        }
        let (min_cell, max_cell) = (floor_div(min, cell), floor_div(max, cell));
        let (before, after) = mode.reach();
        let spared = i32::from(mode.exact() && floor_mod(max, cell) == 0);
        let first = min_cell - before;
        let last = max_cell + (after - spared).max(0);
        // Where the first cell begins, counted in places.
        let begin = min_cell * cell - min;
        let apart = if size == 1 { 1 } else { step };
        if begin % apart != 0 {
            return None;
        }
        Some(Plan {
            mode,
            exact: false,
            samples: last - first + 1,
            first_sample: first * cell,
            sample_step: cell,
            first_cell: begin / apart,
            cell: cell / apart,
        })
    }
}

struct Plan {
    mode: Mode,
    /// Every place is a corner of a cell.
    exact: bool,
    samples: i32,
    first_sample: i32,
    sample_step: i32,
    first_cell: i32,
    cell: i32,
}

impl Plan {
    /// The cell a place is in and how far into it.
    fn place(&self, i: i32) -> (i32, i32) {
        let within = i - self.first_cell;
        (within / self.cell, within % self.cell)
    }

    /// The samples of cell `cell`, the last one standing in for those beyond.
    fn sample(&self, cell: i32, k: usize) -> usize {
        (cell + k as i32).min(self.samples - 1) as usize
    }

    /// The weights at each step into a cell: `table` when it is of this cell.
    fn weights(&self, axis: &AxisCells, table: &[Weights], offset: i32) -> Weights {
        if self.cell == axis.cell && self.mode == axis.mode {
            table[offset as usize]
        } else {
            self.mode.weights(offset as f32 / self.cell as f32)
        }
    }
}

#[derive(Clone, Debug)]
pub struct Upscale {
    axes: [AxisCells; 3],
    tables: [Vec<Weights>; 3],
}

impl Upscale {
    pub fn new(axes: [AxisCells; 3]) -> Upscale {
        Upscale {
            axes,
            tables: axes.map(AxisCells::table),
        }
    }

    fn nearest(&self) -> bool {
        self.axes.iter().all(|a| a.mode == Mode::Nearest)
    }

    fn plan(&self, v: &Volume) -> Option<([Plan; 3], Volume)> {
        let plan = |a: usize| self.axes[a].plan(v.min[a], v.size[a], v.step[a]);
        let plans = [plan(X)?, plan(Y)?, plan(Z)?];
        let cells = Volume {
            size: std::array::from_fn(|a| plans[a].samples),
            min: std::array::from_fn(|a| plans[a].first_sample),
            step: std::array::from_fn(|a| plans[a].sample_step),
        };
        Some((plans, cells))
    }

    /// The corners whose values everything over `volume` lies between, when
    /// its modes do not overshoot.
    pub fn corners(&self, volume: &Volume) -> Option<Volume> {
        let within = |a: &AxisCells| !matches!(a.mode, Mode::Cubic);
        if !self.axes.iter().all(within) {
            return None;
        }
        Some(self.plan(volume)?.1)
    }

    /// The values over `v`, from `input`, which fills a buffer over a volume.
    pub fn fill(&self, out: &mut [f32], v: &Volume, input: &mut dyn FnMut(&mut [f32], &Volume)) {
        if self.nearest() {
            return self.fill_nearest(out, v, input);
        }
        if let Some((plans, cells)) = self.plan(v) {
            return self.spread(out, v, &plans, &cells, input);
        }
        let block = Volume {
            size: std::array::from_fn(|a| (v.size[a] - 1) * v.step[a] + 1),
            min: v.min,
            step: [1; 3],
        };
        let mut buffer = vec![0.0f32; block.len()];
        if let Some((plans, cells)) = self.plan(&block) {
            self.spread(&mut buffer, &block, &plans, &cells, input);
        }
        for z in 0..v.size[Z] {
            for x in 0..v.size[X] {
                for y in 0..v.size[Y] {
                    out[v.index(x, y, z)] =
                        buffer[block.index(x * v.step[X], y * v.step[Y], z * v.step[Z])];
                }
            }
        }
    }

    fn fill_nearest(
        &self,
        out: &mut [f32],
        v: &Volume,
        input: &mut dyn FnMut(&mut [f32], &Volume),
    ) {
        let cell = self.axes.map(|a| a.cell);
        let on_grid = |a: usize| {
            (v.size[a] == 1 || v.step[a] % cell[a] == 0) && floor_mod(v.min[a], cell[a]) == 0
        };
        if (0..3).all(on_grid) {
            return input(out, v);
        }
        let first: [i32; 3] = std::array::from_fn(|a| floor_div(v.min[a], cell[a]));
        let at = |a: usize, i: i32| floor_div(v.block(a, i), cell[a]) - first[a];
        let cells = Volume {
            size: std::array::from_fn(|a| at(a, v.size[a] - 1) + 1),
            min: std::array::from_fn(|a| first[a] * cell[a]),
            step: cell,
        };
        let mut buffer = vec![0.0f32; cells.len()];
        input(&mut buffer, &cells);
        for z in 0..v.size[Z] {
            for x in 0..v.size[X] {
                for y in 0..v.size[Y] {
                    out[v.index(x, y, z)] = buffer[cells.index(at(X, x), at(Y, y), at(Z, z))];
                }
            }
        }
    }

    /// Spreads the samples over `cells` along X, then Z, then Y.
    fn spread(
        &self,
        out: &mut [f32],
        v: &Volume,
        plans: &[Plan; 3],
        cells: &Volume,
        input: &mut dyn FnMut(&mut [f32], &Volume),
    ) {
        if plans.iter().all(|plan| plan.exact) {
            return input(out, v);
        }
        let mut samples = vec![0.0f32; cells.len()];
        input(&mut samples, cells);
        let [along_x, along_y, along_z] = plans;
        let rows = cells.size[Y] as usize;
        // Along X: a column of samples per place on X and sample on Z.
        let columns = v.size[X] as usize;
        let mut sides = vec![0.0f32; columns * cells.size[Z] as usize * rows];
        for (i, side) in sides.chunks_exact_mut(rows).enumerate() {
            let (x, z) = ((i % columns) as i32, (i / columns) as i32);
            let (cell, offset) = along_x.place(x);
            let weights = along_x.weights(&self.axes[X], &self.tables[X], offset);
            let column = |k: usize| {
                let start = cells.index(along_x.sample(cell, k) as i32, 0, z);
                &samples[start..start + rows]
            };
            mix(side, along_x.mode, weights, column);
        }
        let mut column = vec![0.0f32; rows];
        for z in 0..v.size[Z] {
            let (cell, offset) = along_z.place(z);
            let weights = along_z.weights(&self.axes[Z], &self.tables[Z], offset);
            let steps = along_y.mode == Mode::Nearest && along_z.mode == Mode::Linear;
            for x in 0..v.size[X] {
                let side = |k: usize| {
                    let start = (x as usize + along_z.sample(cell, k) * columns) * rows;
                    &sides[start..start + rows]
                };
                if steps {
                    let share = 1.0 / along_z.cell as f32;
                    for ((c, &a), &b) in column.iter_mut().zip(side(0)).zip(side(1)) {
                        *c = a + (b - a) * share * offset as f32;
                    }
                } else {
                    mix(&mut column, along_z.mode, weights, side);
                }
                let start = v.index(x, 0, z);
                self.rise(
                    along_y,
                    &mut out[start..start + v.size[Y] as usize],
                    &column,
                );
            }
        }
    }

    /// Spreads a column's samples over its places on Y.
    fn rise(&self, plan: &Plan, out: &mut [f32], column: &[f32]) {
        let (mut cell, mut offset) = plan.place(0);
        let mut out = out;
        while !out.is_empty() {
            let count = ((plan.cell - offset) as usize).min(out.len());
            let (part, rest) = out.split_at_mut(count);
            match plan.mode {
                Mode::Nearest => part.fill(column[plan.sample(cell, 0)]),
                Mode::Linear => {
                    let (low, high) = (column[plan.sample(cell, 0)], column[plan.sample(cell, 1)]);
                    let step = (high - low) * (1.0 / plan.cell as f32);
                    for (i, o) in part.iter_mut().enumerate() {
                        *o = low + step * (offset + i as i32) as f32;
                    }
                }
                mode => {
                    for (i, o) in part.iter_mut().enumerate() {
                        let at = offset + i as i32;
                        let weights = plan.weights(&self.axes[Y], &self.tables[Y], at);
                        *o = weigh(mode, weights, |k| column[plan.sample(cell, k)]);
                    }
                }
            }
            out = rest;
            cell += 1;
            offset = 0;
        }
    }

    /// The value at one block.
    pub fn value(
        &self,
        at: [i32; 3],
        input: &mut dyn FnMut(&mut [f32], &Volume),
        point: &mut dyn FnMut([i32; 3]) -> f32,
    ) -> f32 {
        let axes = &self.axes;
        let within: [i32; 3] = std::array::from_fn(|a| floor_mod(at[a], axes[a].cell));
        let corner: [i32; 3] = std::array::from_fn(|a| at[a] - within[a]);
        if self.nearest() {
            return point(corner);
        }
        if (0..3).all(|a| within[a] == 0 && axes[a].mode.exact()) {
            return point(at);
        }
        let volume = Volume {
            size: axes.map(|a| a.mode.samples() as i32),
            min: std::array::from_fn(|a| corner[a] - axes[a].mode.reach().0 * axes[a].cell),
            step: axes.map(|a| a.cell),
        };
        let mut samples = [0.0f32; 64];
        let samples = &mut samples[..volume.len()];
        input(samples, &volume);
        let weights = |a: usize| self.tables[a][within[a] as usize];
        weigh(axes[Y].mode, weights(Y), |y| {
            weigh(axes[Z].mode, weights(Z), |z| {
                weigh(axes[X].mode, weights(X), |x| {
                    samples[volume.index(x as i32, y as i32, z as i32)]
                })
            })
        })
    }
}

/// The samples of a mode by their weights.
fn weigh(mode: Mode, w: Weights, at: impl Fn(usize) -> f32) -> f32 {
    match mode.samples() {
        1 => at(0),
        2 => w[0] * at(0) + w[1] * at(1),
        _ => w[0] * at(0) + w[1] * at(1) + w[2] * at(2) + w[3] * at(3),
    }
}

/// `weigh` for each of a row.
fn mix<'a>(out: &mut [f32], mode: Mode, w: Weights, at: impl Fn(usize) -> &'a [f32]) {
    match mode.samples() {
        1 => out.copy_from_slice(at(0)),
        2 => {
            for ((o, &a), &b) in out.iter_mut().zip(at(0)).zip(at(1)) {
                *o = w[0] * a + w[1] * b;
            }
        }
        _ => {
            let (a, b, c, d) = (at(0), at(1), at(2), at(3));
            for (i, o) in out.iter_mut().enumerate() {
                *o = w[0] * a[i] + w[1] * b[i] + w[2] * c[i] + w[3] * d[i];
            }
        }
    }
}

/// Corners `xz` and `y` apart with straight lines between them.
#[cfg(test)]
pub fn linear(xz: i32, y: i32) -> Upscale {
    let axis = |cell| AxisCells {
        mode: Mode::Linear,
        cell,
    };
    Upscale::new([axis(xz), axis(y), axis(xz)])
}
