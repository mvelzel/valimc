//! What every vehicle a player rides shares (VMC-046a2): the check of a
//! `move_vehicle` packet (`handleMoveVehicle`), and where a rider gets off
//! (`getDismountLocationForPassenger` of a boat and a minecart,
//! `dismountVehicle` from a vehicle that is gone).

use super::aabb::Aabb;
use super::border::Border;
use super::collide::{
    Extra, Footing, block_colliders, collide, colliders, new_collision, no_collision,
};
use super::facts::{Facts, LAVA, WATER};
use super::item::{ItemFault, context};
use super::loose::{MAX_SCAN, position_ok, translated};
use super::player::paths::{self, Path};
use super::shape::Place;
use super::source::{BlockSource, Unreadable};
use super::table::Context;

/// The world around a vehicle: its blocks, the border, and the boxes it
/// cannot pass (`canCollideWith`, without its own riders).
pub struct World<'a> {
    pub source: &'a dyn BlockSource,
    pub facts: &'a Facts,
    pub border: Option<Border>,
    pub solids: Vec<Aabb>,
}

impl World<'_> {
    fn extra(&self, at: [f64; 3]) -> Extra {
        Extra {
            entities: self.solids.clone(),
            border: self.border,
            subject: [at[0], at[2]],
        }
    }
}

/// A vehicle as its driver's move finds it.
#[derive(Clone, Debug)]
pub struct Driven {
    pub position: [f64; 3],
    pub width: f64,
    pub height: f64,
    pub velocity: [f64; 3],
    pub on_ground: bool,
    /// `maxUpStep`.
    pub step: f32,
    /// The slowing block's multiplier for its next move.
    pub stuck: [f64; 3],
    /// Where it was as the server's tick began.
    pub first: [f64; 3],
}

/// What becomes of a driver's move.
#[derive(Clone, Debug, PartialEq)]
pub enum Verdict {
    /// Moved too far since the tick began: nothing changes.
    TooFast,
    /// Moved into something: it stays, turned as the client says.
    Wrong,
    /// It is where the client says, along `path` for the blocks it passed,
    /// its own move having taken it by `actual`; `rests` whether it stood on
    /// something below.
    Moved {
        path: Vec<Path>,
        actual: [f64; 3],
        rests: bool,
    },
}

/// `Entity.makeBoundingBox` of float dimensions.
pub fn body(width: f64, height: f64, p: [f64; 3]) -> Aabb {
    let half = (width as f32 / 2.0) as f64;
    Aabb {
        min: [p[0] - half, p[1], p[2] - half],
        max: [p[0] + half, p[1] + height as f32 as f64, p[2] + half],
    }
}

fn square(v: [f64; 3]) -> f64 {
    v[0] * v[0] + v[1] * v[1] + v[2] * v[2]
}

/// The box a driver's move reads.
pub fn reach(v: &Driven, target: [f64; 3]) -> Aabb {
    let d = std::array::from_fn(|i| target[i] - v.position[i]);
    body(v.width, v.height, v.position)
        .expand_towards(d)
        .inflate(1.0 + v.step as f64)
}

/// `handleMoveVehicle`'s decision on a move of `v` to `target`.
pub fn drive(w: &World, v: &Driven, target: [f64; 3]) -> Result<Verdict, ItemFault> {
    if !position_ok(target) || !position_ok(v.position) {
        return Err(ItemFault::Limit);
    }
    let far = std::array::from_fn(|i| target[i] - v.first[i]);
    if square(far) - square(v.velocity) > 100.0 {
        return Ok(Verdict::TooFast);
    }
    let old = body(v.width, v.height, v.position);
    let mut delta: [f64; 3] = std::array::from_fn(|i| target[i] - v.position[i]);
    if square(v.stuck) > 1.0e-7 {
        delta = std::array::from_fn(|i| delta[i] * v.stuck[i]);
    }
    // The server's bound on one body's scan (not vanilla's).
    if super::collide::scan_cells(&old.expand_towards(delta)) > MAX_SCAN {
        return Ok(Verdict::TooFast);
    }
    let ctx = context(v.position[1]);
    let extra = w.extra(v.position);
    let shapes = &w.facts.shapes;
    let moved = collide(
        w.source,
        shapes,
        &old,
        delta,
        &ctx,
        &extra,
        Footing {
            max_step: v.step,
            on_ground: v.on_ground,
        },
    )?;
    let at = translated(v.position, delta, moved.actual);
    // Only the horizontal error counts (vanilla's vertical test holds for
    // any difference).
    let off = [target[0] - at[0], 0.0, target[2] - at[2]];
    let wrongly = square(off) > 0.0625;
    let new = body(v.width, v.height, target);
    if (wrongly && no_collision(w.source, shapes, &old, &ctx, &extra)?)
        || new_collision(w.source, shapes, &old, &new, &ctx, &extra)?
    {
        return Ok(Verdict::Wrong);
    }
    let mut path = Vec::new();
    paths::record(&mut path, v.position, moved.actual, delta);
    Ok(Verdict::Moved {
        path,
        actual: moved.actual,
        rests: moved.below,
    })
}

/// A rider getting off: its width, its yaw and the heights it may take in
/// the order it tries them (`getDismountPoses`).
#[derive(Clone, Debug)]
pub struct Rider {
    pub position: [f64; 3],
    pub width: f64,
    pub heights: Vec<f64>,
    pub yaw: f32,
}

/// `BlockGetter.getBlockFloorHeight` when `isBlockFloorValid`.
/// With `climb` false what is climbed counts as air (`nonClimbableShape`).
fn floor_height(w: &World, p: [i32; 3], climb: bool) -> Result<Option<f64>, Unreadable> {
    let top = |p: [i32; 3]| -> Result<Option<f64>, Unreadable> {
        let state = w.source.state(p[0], p[1], p[2]).ok_or(Unreadable(p))?;
        let ladder = w.facts.player.climb(state);
        if !climb && (ladder.climbable || ladder.trapdoor_open) {
            return Ok(None);
        }
        let picked = w.facts.shapes.shape(state, p, &Context::default());
        Ok(picked.shape.bounds().map(|b| b.max[1] + picked.offset[1]))
    };
    let height = match top(p)? {
        Some(h) => h,
        None => match top([p[0], p[1] - 1, p[2]])? {
            Some(h) if h >= 1.0 => h - 1.0,
            _ => return Ok(None),
        },
    };
    Ok((height < 1.0).then_some(height))
}

/// `DismountHelper.canDismountTo`: no block in the way, inside the border.
fn fits(w: &World, b: &Aabb, bottom: f64) -> Result<bool, Unreadable> {
    if let Some(border) = &w.border {
        let inside = |x: f64, z: f64| {
            x >= border.min_x && x < border.max_x && z >= border.min_z && z < border.max_z
        };
        let e = 1.0e-5f32 as f64;
        if !inside(b.min[0], b.min[2]) || !inside(b.max[0] - e, b.max[2] - e) {
            return Ok(false);
        }
    }
    Ok(block_colliders(w.source, &w.facts.shapes, b, &context(bottom))?.is_empty())
}

/// The cells a rider's way off reads.
pub fn dismount_reach(width: f64, height: f64, at: [f64; 3], rider: &Rider) -> Aabb {
    let tall = rider.heights.iter().fold(0.0f64, |a, h| a.max(*h));
    let own = body(rider.width, tall, rider.position);
    let b = body(width, height, at).inflate(width + rider.width + 2.0);
    Aabb {
        min: std::array::from_fn(|i| b.min[i].min(own.min[i] - tall - 1.0)),
        max: std::array::from_fn(|i| b.max[i].max(own.max[i] + tall + 1.0)),
    }
}

/// `AbstractBoat.getDismountLocationForPassenger`: beside the boat, the way
/// the rider looks, on the floor there or a block lower, unless that is
/// water; else on top of it. With the index of the height it stands with.
pub fn boat_exit(
    w: &World,
    width: f64,
    height: f64,
    at: [f64; 3],
    rider: &Rider,
) -> Result<([f64; 3], Option<usize>), ItemFault> {
    let b = body(width, height, at);
    let wide = (width as f32 * std::f32::consts::SQRT_2) as f64;
    let reach = (wide + rider.width as f32 as f64 + 1.0e-5f32 as f64) / 2.0;
    let radians = rider.yaw * (std::f64::consts::PI / 180.0) as f32;
    let dx = -crate::mobs::mth::sin(radians as f64);
    let dz = crate::mobs::mth::cos(radians as f64);
    let scale = dx.abs().max(dz.abs()) as f64;
    let x = at[0] + dx as f64 * reach / scale;
    let z = at[2] + dz as f64 * reach / scale;
    let beside = [x, b.max[1], z].map(|v| v.floor() as i32);
    let below = [beside[0], beside[1] - 1, beside[2]];
    let under = w
        .source
        .state(below[0], below[1], below[2])
        .ok_or(Unreadable(below))?;
    if w.facts.fluid(under).kind != WATER {
        let mut places = Vec::with_capacity(2);
        for cell in [beside, below] {
            if let Some(h) = floor_height(w, cell, true)? {
                places.push([x, cell[1] as f64 + h, z]);
            }
        }
        for (i, tall) in rider.heights.iter().enumerate() {
            for place in &places {
                if fits(w, &body(rider.width, *tall, *place), rider.position[1])? {
                    return Ok((*place, Some(i)));
                }
            }
        }
    }
    Ok(([at[0], b.max[1], at[2]], None))
}

/// `AbstractHorse.getDismountLocationForPassenger` of a horse facing `yaw`:
/// on its rider's main hand's side (`right`), else on the other, on the
/// lowest floor up to a little over its back; else where it stands.
pub fn beside_exit(
    w: &World,
    width: f64,
    height: f64,
    at: [f64; 3],
    (yaw, right): (f32, bool),
    rider: &Rider,
) -> Result<([f64; 3], Option<usize>), ItemFault> {
    let limit = body(width, height, at).max[1] + 0.75;
    let reach = (width as f32 as f64 + rider.width as f32 as f64 + 1.0e-5f32 as f64) / 2.0;
    let quarter = if right { 90.0 } else { -90.0 };
    for turn in [quarter, -quarter] {
        let radians = (yaw + turn) * (std::f64::consts::PI / 180.0) as f32;
        let dx = -crate::mobs::mth::sin(radians as f64);
        let dz = crate::mobs::mth::cos(radians as f64);
        let scale = dx.abs().max(dz.abs()) as f64;
        let x = at[0] + dx as f64 * reach / scale;
        let z = at[2] + dz as f64 * reach / scale;
        for (i, tall) in rider.heights.iter().enumerate() {
            let mut cell = [x, at[1], z].map(|v| v.floor() as i32);
            loop {
                if let Some(floor) = floor_height(w, cell, true)? {
                    let place = [x, cell[1] as f64 + floor, z];
                    if place[1] > limit {
                        break;
                    }
                    if fits(w, &body(rider.width, *tall, place), rider.position[1])? {
                        return Ok((place, Some(i)));
                    }
                }
                cell[1] += 1;
                if cell[1] as f64 >= limit {
                    break;
                }
            }
        }
    }
    Ok((at, None))
}

/// The cells around one that faces `forward`
/// (`DismountHelper.offsetsForDirection`), in the order riders try them.
fn around([fx, fz]: [i32; 2]) -> [[i32; 2]; 8] {
    let (rx, rz) = (-fz, fx);
    [
        [rx, rz],
        [-rx, -rz],
        [rx - fx, rz - fz],
        [-rx - fx, -rz - fz],
        [rx + fx, rz + fz],
        [fx - rx, fz - rz],
        [-fx, -fz],
        [fx, fz],
    ]
}

/// `Direction.fromYRot`, as its step across.
fn facing(yaw: f32) -> [i32; 2] {
    match (yaw as f64 / 90.0 + 0.5).floor() as i32 & 3 {
        0 => [0, 1],
        1 => [-1, 0],
        2 => [0, -1],
        _ => [1, 0],
    }
}

/// `Animal.getDismountLocationForPassenger` of one facing `yaw`: on the
/// floor of a cell around it at its feet, else on top of it.
pub fn animal_exit(
    w: &World,
    (width, height): (f64, f64),
    at: [f64; 3],
    yaw: f32,
    rider: &Rider,
) -> Result<([f64; 3], Option<usize>), ItemFault> {
    let cell = at.map(|v| v.floor() as i32);
    for (i, tall) in rider.heights.iter().enumerate() {
        for [dx, dz] in around(facing(yaw)) {
            let to = [cell[0] + dx, cell[1], cell[2] + dz];
            if let Some(place) = stands(w, to, *tall, rider)? {
                return Ok((place, Some(i)));
            }
        }
    }
    Ok(([at[0], body(width, height, at).max[1], at[2]], None))
}

/// `Strider.getDismountLocationForPassenger`: the way its rider looks, then
/// a little to either side, on the first floor below its back that is not
/// lava; else on top of it.
pub fn strider_exit(
    w: &World,
    (width, height): (f64, f64),
    at: [f64; 3],
    rider: &Rider,
) -> Result<([f64; 3], Option<usize>), ItemFault> {
    let b = body(width, height, at);
    let reach = (width as f32 as f64 + rider.width as f32 as f64 + 1.0e-5f32 as f64) / 2.0;
    for turn in [0.0, -22.5, 22.5, -45.0, 45.0f32] {
        let radians = (rider.yaw + turn) * (std::f64::consts::PI / 180.0) as f32;
        let dx = -crate::mobs::mth::sin(radians as f64);
        let dz = crate::mobs::mth::cos(radians as f64);
        let scale = dx.abs().max(dz.abs()) as f64;
        let x = at[0] + dx as f64 * reach / scale;
        let z = at[2] + dz as f64 * reach / scale;
        let mut cell = [x, b.max[1], z].map(|v| v.floor() as i32);
        let mut y = b.max[1];
        while y > b.min[1] - 0.5 {
            let state = w.source.state(cell[0], cell[1], cell[2]);
            if w.facts.fluid(state.ok_or(Unreadable(cell))?).kind != LAVA {
                for (i, tall) in rider.heights.iter().enumerate() {
                    if let Some(place) = stands(w, cell, *tall, rider)? {
                        return Ok((place, Some(i)));
                    }
                }
            }
            cell[1] -= 1;
            y -= 1.0;
        }
    }
    Ok(([at[0], b.max[1], at[2]], None))
}

/// Where `rider`, `tall` high, stands in the middle of `cell`, if it can.
fn stands(
    w: &World,
    cell: [i32; 3],
    tall: f64,
    rider: &Rider,
) -> Result<Option<[f64; 3]>, ItemFault> {
    let Some(floor) = floor_height(w, cell, true)? else {
        return Ok(None);
    };
    let place = [
        cell[0] as f64 + 0.5,
        cell[1] as f64 + floor,
        cell[2] as f64 + 0.5,
    ];
    let there = body(rider.width, tall, place);
    Ok(fits(w, &there, rider.position[1])?.then_some(place))
}

/// `AbstractMinecart.getDismountLocationForPassenger`: the cells around the
/// minecart that faces `forward` (`DismountHelper.offsetsForDirection`), on
/// its own height, one up and one down; else on top of it, as tall as the
/// ceiling lets it.
pub fn cart_exit(
    w: &World,
    height: f64,
    at: [f64; 3],
    forward: [i32; 2],
    rider: &Rider,
) -> Result<([f64; 3], Option<usize>), ItemFault> {
    let cell = at.map(|v| v.floor() as i32);
    let wide = (rider.width as f32).min(1.0) as f64;
    for (i, tall) in rider.heights.iter().enumerate() {
        // Swimming, the third pose, tries no cell below.
        let ups: &[i32] = if i == 2 { &[0, 1] } else { &[0, 1, -1] };
        for up in ups {
            for [dx, dz] in around(forward) {
                let to = [cell[0] + dx, cell[1] + up, cell[2] + dz];
                let Some(floor) = floor_height(w, to, false)? else {
                    continue;
                };
                let place = [to[0] as f64 + 0.5, to[1] as f64 + floor, to[2] as f64 + 0.5];
                if fits(w, &body(wide, *tall, place), rider.position[1])? {
                    return Ok((place, Some(i)));
                }
            }
        }
    }
    let top = at[1] + height as f32 as f64;
    let base = top.floor() as i32;
    let mut pose = None;
    for (i, tall) in rider.heights.iter().enumerate() {
        let tall = *tall as f32 as f64;
        let cells = (top - base as f64 + tall).ceil() as i32;
        if top + tall <= ceiling(w, [cell[0], base, cell[2]], cells)? {
            pose = Some(i);
            break;
        }
    }
    Ok(([at[0], top, at[2]], pose))
}

/// `DismountHelper.findCeilingFrom`: the lowest block over `p` in `cells`.
fn ceiling(w: &World, p: [i32; 3], cells: i32) -> Result<f64, Unreadable> {
    for y in p[1]..p[1] + cells {
        let at = [p[0], y, p[2]];
        let state = w.source.state(at[0], at[1], at[2]).ok_or(Unreadable(at))?;
        let picked = w.facts.shapes.shape(state, at, &Context::default());
        if let Some(b) = picked.shape.bounds() {
            return Ok(y as f64 + b.min[1] + picked.offset[1]);
        }
    }
    Ok(f64::INFINITY)
}

/// `#portals` (flag bit 53).
const PORTAL: u64 = 1 << 53;

/// Whether a vehicle at `at` stands in a portal: its riders get off as from
/// one that is gone (`LivingEntity.dismountVehicle`).
pub fn in_portal(w: &World, at: [f64; 3]) -> bool {
    let [x, y, z] = at.map(|v| v.floor() as i32);
    let state = w.source.state(x, y, z);
    state.is_some_and(|s| w.facts.flags(s) & PORTAL != 0)
}

/// `LivingEntity.dismountVehicle` from a vehicle that is gone: where the
/// rider is, no lower than the vehicle's feet, moved to the nearest place
/// within its own size where it fits (`findFreePosition`).
pub fn stranded(w: &World, vehicle_y: f64, rider: &Rider) -> Result<[f64; 3], ItemFault> {
    let tall = rider.heights.first().copied().unwrap_or(0.0) as f32 as f64;
    let wide = rider.width as f32 as f64;
    let at = [
        rider.position[0],
        rider.position[1].max(vehicle_y),
        rider.position[2],
    ];
    if wide > 4.0 || tall > 4.0 {
        return Ok(at);
    }
    let size = [wide, tall, wide];
    let center = [at[0], at[1] + tall / 2.0, at[2]];
    let half = size.map(|s| s / 2.0);
    let allowed = Aabb {
        min: std::array::from_fn(|i| center[i] - half[i]),
        max: std::array::from_fn(|i| center[i] + half[i]),
    };
    let area = Aabb {
        min: std::array::from_fn(|i| allowed.min[i] - size[i]),
        max: std::array::from_fn(|i| allowed.max[i] + size[i]),
    };
    let found = colliders(
        w.source,
        &w.facts.shapes,
        &area,
        &context(rider.position[1]),
        &Extra::default(),
    )?;
    // Every block box, grown by half the rider: no centre fits inside.
    let mut full = Vec::new();
    for c in &found {
        let Place { offset, position } = c.place;
        let (o, p) = (offset.unwrap_or([0.0; 3]), position.unwrap_or([0.0; 3]));
        for cell in c.shape.cells() {
            full.push(Aabb {
                min: std::array::from_fn(|i| cell.min[i] + o[i] + p[i] - half[i]),
                max: std::array::from_fn(|i| cell.max[i] + o[i] + p[i] + half[i]),
            });
        }
    }
    let cuts: [Vec<f64>; 3] = std::array::from_fn(|i| {
        let mut cuts = vec![allowed.min[i], allowed.max[i]];
        for b in &full {
            for v in [b.min[i], b.max[i]] {
                if v > allowed.min[i] && v < allowed.max[i] {
                    cuts.push(v);
                }
            }
        }
        cuts.sort_by(|a, b| a.total_cmp(b));
        cuts.dedup_by(|a, b| (*a - *b).abs() < 1.0e-7);
        cuts
    });
    let mut best: Option<(f64, [f64; 3])> = None;
    for x in cuts[0].array_windows() {
        for y in cuts[1].array_windows() {
            for z in cuts[2].array_windows() {
                let mid = [x, y, z].map(|[a, b]| (a + b) / 2.0);
                let taken = full
                    .iter()
                    .any(|b| (0..3).all(|i| mid[i] > b.min[i] && mid[i] < b.max[i]));
                if taken {
                    continue;
                }
                let near: [f64; 3] =
                    std::array::from_fn(|i| center[i].clamp([x, y, z][i][0], [x, y, z][i][1]));
                let far = square(std::array::from_fn(|i| near[i] - center[i]));
                if best.is_none_or(|(d, _)| far < d) {
                    best = Some((far, near));
                }
            }
        }
    }
    Ok(best.map_or(at, |(_, p)| [p[0], p[1] - half[1], p[2]]))
}
