//! Crevasses (`CrevasseFeature`): a winding cleft with its floor under fluid,
//! hidden under a thin surface.

use std::collections::{BTreeMap, HashSet};
use std::sync::Arc;

use super::blocks::{BlockTable, FLUID_EMPTY};
use super::feature::Decoration;
use super::java::{cos, sin};
use super::json::Json;
use super::predicate::{BlockPredicate, offset};
use super::providers::IntProvider;
use super::random::Random;
use super::region::Region;
use super::state_provider::StateProvider;

/// `Direction.Plane.HORIZONTAL`: north, east, south, west.
const HORIZONTAL: [[i32; 3]; 4] = [[0, 0, -1], [1, 0, 0], [0, 0, 1], [-1, 0, 0]];
const DOWN: [i32; 3] = [0, -1, 0];

#[derive(Debug)]
pub struct Crevasse {
    max_width: i32,
    max_length: i32,
    min_footprint: i32,
    /// How far up and down the surface is looked for: along the way, and to
    /// the sides of it.
    cursor_search: i32,
    column_search: i32,
    twistiness: f32,
    tapering: f32,
    turn_factor: f32,
    carve_depth: IntProvider,
    fill_depth: IntProvider,
    surface: Arc<StateProvider>,
    fill: Arc<StateProvider>,
    carvable: BlockPredicate,
    barrier: BlockPredicate,
}

/// A column to carve: the surface's height and block, and how deep below it.
#[derive(Clone, Copy)]
struct Column {
    surface_y: i32,
    block: u16,
    depth: i32,
}

impl Column {
    fn bottom_y(&self) -> i32 {
        self.surface_y - self.depth
    }
}

/// The columns by place, which are carved in this order.
type Columns = BTreeMap<(i32, i32), Column>;

/// One of the two ways out from the origin.
struct Branch {
    origin: [i32; 3],
    carve_depth: i32,
    yaw: f32,
}

impl Crevasse {
    pub fn parse(
        json: &Json,
        table: &BlockTable,
        provider: &mut dyn FnMut(&Json) -> Result<Arc<StateProvider>, String>,
    ) -> Result<Crevasse, String> {
        let i = |k: &str| json.field(k)?.as_i32();
        let f = |k: &str| Ok::<f32, String>(json.field(k)?.as_f64()? as f32);
        let ints = |k: &str| IntProvider::parse(json.field(k)?);
        let predicate = |k: &str| BlockPredicate::parse(json.field(k)?, table);
        Ok(Crevasse {
            max_width: i("max_width")?,
            max_length: i("max_length")?,
            min_footprint: i("min_footprint")?,
            cursor_search: i("cursor_surface_search_range")?,
            column_search: i("column_surface_search_range")?,
            twistiness: f("twistiness")?,
            tapering: f("tapering")?,
            turn_factor: f("turn_factor")?,
            carve_depth: ints("carve_depth")?,
            fill_depth: ints("fill_depth")?,
            surface: provider(json.field("surface_block")?)?,
            fill: provider(json.field("fill_block")?)?,
            carvable: predicate("carvable_blocks")?,
            barrier: predicate("acceptable_barrier")?,
        })
    }

    pub fn place(
        &self,
        d: &Decoration,
        region: &mut Region,
        random: &mut Random,
        origin: [i32; 3],
    ) -> Result<bool, String> {
        let carve_depth = self.carve_depth.sample(random);
        if origin[1] <= region.min_y() + carve_depth {
            return Ok(false);
        }
        let yaw = random.next_float() * (std::f64::consts::PI * 2.0) as f32;
        let fill_depth = self.fill_depth.sample(random);
        let mut columns = Columns::new();
        for direction in 0..2 {
            let branch = Branch {
                origin,
                carve_depth,
                yaw: yaw + direction as f32 * std::f64::consts::PI as f32,
            };
            self.add_branch(d, region, random, &mut columns, branch);
        }
        let columns = connected(&columns, (origin[0], origin[2]));
        if (columns.len() as i32) < self.min_footprint {
            return Ok(false);
        }
        let lowest = columns.values().map(|column| column.surface_y).min();
        let fill_level = lowest.map_or(i32::MIN, |y| (y - 1).min(origin[1] - fill_depth));
        for &place in columns.keys() {
            self.carve(d, region, random, &columns, place, fill_level);
        }
        Ok(true)
    }

    /// `findCarvableSurface`: the first carvable block below air from half the
    /// range above on.
    fn surface(
        &self,
        d: &Decoration,
        region: &mut Region,
        [x, y, z]: [i32; 3],
        range: i32,
    ) -> Option<(i32, u16)> {
        let top = y + range / 2;
        let mut below_air = region.is_air_at([x, top + 1, z]);
        for y in (region.min_y().max(top - range)..=top).rev() {
            let block = region.get([x, y, z]);
            if self.carvable.test(d, region, [x, y, z]) && below_air {
                return Some((y, block));
            }
            below_air = d.table.is_air(block);
        }
        None
    }

    /// `appendBranchColumns`.
    fn add_branch(
        &self,
        d: &Decoration,
        region: &mut Region,
        random: &mut Random,
        columns: &mut Columns,
        branch: Branch,
    ) {
        let length = self.max_length / 2;
        let [x, mut surface_y, z] = branch.origin;
        let (mut x, mut z) = (x as f64, z as f64);
        let mut yaw = branch.yaw;
        let mut turn = 0.0f32;
        for step in 0..length {
            x += cos(yaw as f64);
            z += sin(yaw as f64);
            let direction = random.next_gaussian() as f32;
            let strength = random.next_float();
            turn = turn * 0.5 + direction * strength * self.twistiness;
            yaw += turn * self.turn_factor;
            let (bx, bz) = (x.floor() as i32, z.floor() as i32);
            let from = [bx, surface_y, bz];
            let Some((y, _)) = self.surface(d, region, from, self.cursor_search) else {
                continue;
            };
            surface_y = y;
            let taper = 1.0 - step as f32 / length as f32 * self.tapering;
            let radius = (self.max_width as f32 * 0.5 * taper).max(0.5);
            let max_depth = ((branch.carve_depth as f32 * taper) as i32).max(1);
            let reach = radius.ceil() as i32;
            for dx in -reach..=reach {
                for dz in -reach..=reach {
                    let place = (bx + dx, bz + dz);
                    if (dx * dx + dz * dz) as f32 > radius * radius || columns.contains_key(&place)
                    {
                        continue;
                    }
                    let from = [place.0, y, place.1];
                    let Some((y, block)) = self.surface(d, region, from, self.column_search) else {
                        continue;
                    };
                    let column = Column {
                        surface_y: y,
                        block,
                        depth: (1..max_depth)
                            .take_while(|depth| {
                                let pos = [place.0, y - depth, place.1];
                                self.carvable.test(d, region, pos)
                            })
                            .count() as i32,
                    };
                    columns.insert(place, column);
                }
            }
        }
    }

    /// `carveColumn`: from the surface down until fluid would run in, with
    /// fluid from the fill level on, and the hiding surface last.
    fn carve(
        &self,
        d: &Decoration,
        region: &mut Region,
        random: &mut Random,
        columns: &Columns,
        place: (i32, i32),
        fill_level: i32,
    ) {
        let column = columns[&place];
        let table = &d.table;
        let mut carved = false;
        for y in (column.bottom_y()..=column.surface_y).rev() {
            let pos = [place.0, y, place.1];
            let fill = self.fill.optional_state(d, region, random, pos);
            let fill = fill.filter(|_| y <= fill_level);
            let beside_fluid = |region: &mut Region| {
                let mut sides = HORIZONTAL.iter().map(|side| offset(pos, *side));
                sides.any(|side| table.fluid(region.get(side)) != FLUID_EMPTY)
            };
            if fill.is_none() && beside_fluid(region) {
                break;
            }
            let state = fill.unwrap_or(region.air);
            for side in HORIZONTAL {
                let side = offset(pos, side);
                let beside = columns.get(&(side[0], side[2]));
                let within = |c: &Column| (c.bottom_y()..=c.surface_y).contains(&y);
                if !beside.is_some_and(within) {
                    self.seal(d, region, side, (state, column.block));
                }
            }
            region.set(pos, state, 2);
            if fill.is_some() && y == column.bottom_y() {
                self.seal(d, region, offset(pos, DOWN), (state, column.block));
            }
            carved = true;
        }
        let surface = [place.0, column.surface_y, place.1];
        if carved && let Some(state) = self.surface.optional_state(d, region, random, surface) {
            region.set(surface, state, 2);
        }
    }

    /// Puts `block` at `pos` unless it is a barrier already or has what the
    /// column was given there.
    fn seal(&self, d: &Decoration, region: &mut Region, pos: [i32; 3], (given, block): (u16, u16)) {
        let same =
            |region: &mut Region| d.table.block_of(region.get(pos)) == d.table.block_of(given);
        if !self.barrier.test(d, region, pos) && !same(region) {
            region.set(pos, block, 2);
        }
    }
}

/// `removeDisconnectedColumns`: the columns reached from the origin's without
/// one that has a neighbour more than a block higher or lower.
fn connected(columns: &Columns, origin: (i32, i32)) -> Columns {
    let beside = |(x, z): (i32, i32)| HORIZONTAL.map(|[dx, _, dz]| (x + dx, z + dz));
    let level = |place: (i32, i32)| {
        columns.get(&place).is_some_and(|column| {
            let mut around = beside(place).into_iter().filter_map(|p| columns.get(&p));
            around.all(|other| (column.surface_y - other.surface_y).abs() <= 1)
        })
    };
    if !level(origin) {
        return Columns::new();
    }
    let mut seen = HashSet::from([origin]);
    let mut open = vec![origin];
    while let Some(place) = open.pop() {
        for next in beside(place) {
            if !seen.contains(&next) && level(next) {
                seen.insert(next);
                open.push(next);
            }
        }
    }
    let kept = columns.iter().filter(|(place, _)| seen.contains(place));
    kept.map(|(&place, &column)| (place, column)).collect()
}
