//! One tick of a boat or raft (VMC-046a1, `AbstractBoat.tick`): where it
//! floats, currents, buoyancy and friction, `Entity.move` against blocks, the
//! border and every solid or pushable entity, what the blocks it passed do to
//! it (bubble columns, slime, honey, slowing blocks, and the fire, lava and
//! cactus contacts its owner turns into damage), and the pushes between it
//! and the entities it touches. A boat a player drives is moved by that
//! player's client: its own motion is zero, the rest of its tick runs.

use super::aabb::Aabb;
use super::border::Border;
use super::collide::{collide_with, colliders, no_collision, scan_cells, Extra};
use super::facts::{Facts, Fluid, WATER};
use super::fluid::{contacts, current_in, eyes_in, Pushed};
use super::item::ItemFault;
use super::lead::{self, End};
use super::loose::{bounded, breaks_fall, f32r, position_ok, translated, MAX_SCAN};
use super::mob::push;
use super::passage::{falling, pass, Passed, Passer};
use super::player::contacts::Touched;
use super::player::paths::{self, Path};
use super::player::pose::Dimensions;
use super::response::{respond, Response};
use super::shape::{box_shape, Place};
use super::source::{BlockSource, Unreadable};
use super::support::{motion_at, on_pos, supporting};
use super::table::Context;

/// Where a boat is (`AbstractBoat.Status`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    InWater,
    UnderWater,
    UnderFlowingWater,
    OnLand,
    InAir,
}

impl Status {
    fn under(self) -> bool {
        matches!(self, Status::UnderWater | Status::UnderFlowingWater)
    }
}

/// What a boat keeps from tick to tick.
#[derive(Clone, Debug, PartialEq)]
pub struct Boat {
    pub position: [f64; 3],
    pub velocity: [f64; 3],
    pub yaw: f32,
    pub on_ground: bool,
    pub no_gravity: bool,
    pub size: Dimensions,
    pub status: Option<Status>,
    /// Ticks spent under water; from 60 on its riders fall out.
    pub sunk: u32,
    /// `deltaRotation`: the turn its riders turn with.
    pub spin: f32,
    pub land_friction: f32,
    pub last_yd: f64,
    pub bubble_time: i32,
    pub above_bubbles: bool,
    pub bubbles_drag: bool,
    /// The slowing block's multiplier for the next move.
    pub stuck: [f64; 3],
    /// How far it has fallen (`fallDistance`): powder snow holds one that
    /// fell far.
    pub fall: f64,
    /// Whether its last fluid sample found water around it.
    pub wet: bool,
    /// Whether anyone rides it: a vehicle isn't pushed.
    pub occupied: bool,
    /// Whether a player drives it: its client moves it.
    pub driven: bool,
    /// The moves its driver made since the last tick.
    pub moves: Vec<Path>,
    /// Seats left for a mob it meets.
    pub seats: usize,
    /// Its lead, if one holds it.
    pub lead: Option<Lead>,
}

/// A lead that holds a boat.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Lead {
    pub holder: End,
    /// Whether it hangs on four leads (`supportQuadLeashAsHolder`).
    pub quad: bool,
    /// The turn the lead gave it (`angularMomentum`).
    pub momentum: f64,
    /// `getKnownMovement`: its driver's or its own.
    pub movement: Option<[f64; 3]>,
}

/// An entity near a boat: solid to it and pushed by it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Near {
    pub position: [f64; 3],
    pub bbox: Aabb,
    /// A vehicle isn't pushed.
    pub vehicle: bool,
    /// Whether it climbs into a boat it meets (`startRiding`).
    pub boards: bool,
    /// The boat it rides, which it neither blocks nor touches.
    pub rides: Option<usize>,
    /// Another boat (one that takes no turn in this batch).
    pub boat: bool,
}

/// What a tick did beyond the boat's own state.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Outcome {
    /// Its riders fall out (sunk for 60 ticks, or dragged down).
    pub ejects: bool,
    /// A bubble column let go of it: whether it drags down.
    pub bubbles: Option<bool>,
    pub eye_water: bool,
    pub lava: bool,
    /// Whether it slid down honey (a sound and particles, by chance).
    pub slid: bool,
    /// Lily pads it breaks.
    pub pads: Vec<[i32; 3]>,
    /// The speed it hit water with (`doWaterSplashEffect`).
    pub splash: Option<[f64; 3]>,
    /// The fire, fluid and cactus contacts of its two block passes.
    pub touched: Vec<Touched>,
    /// Near entities pushed, by index.
    pub pushed: Vec<(usize, [f64; 3])>,
    /// Near entities that climb in, by index, in order.
    pub boarded: Vec<usize>,
    /// Its lead broke, too far from its holder.
    pub snapped: bool,
}

fn body(size: &Dimensions, p: [f64; 3]) -> Aabb {
    // `EntityDimensions.makeBoundingBox`: the float half width, widened.
    let half = (size.width as f32 / 2.0) as f64;
    Aabb {
        min: [p[0] - half, p[1], p[2] - half],
        max: [p[0] + half, p[1] + size.height as f32 as f64, p[2] + half],
    }
}

fn state(source: &dyn BlockSource, p: [i32; 3]) -> Result<u16, Unreadable> {
    source.state(p[0], p[1], p[2]).ok_or(Unreadable(p))
}

/// The water in a cell and its height (`FluidState.getHeight`).
fn water<'f>(
    source: &dyn BlockSource,
    facts: &'f Facts,
    p: [i32; 3],
) -> Result<Option<(&'f Fluid, f32)>, Unreadable> {
    let fluid = facts.fluid(state(source, p)?);
    if fluid.kind != WATER {
        return Ok(None);
    }
    let above = facts.fluid(state(source, [p[0], p[1] + 1, p[2]])?);
    let height = if above.kind == WATER {
        1.0
    } else {
        fluid.height
    };
    Ok(Some((fluid, height)))
}

/// The cells from `lo` (floored) up to `hi` (ceiled), X then Y then Z.
fn cells(lo: [f64; 3], hi: [f64; 3]) -> impl Iterator<Item = [i32; 3]> {
    let a = lo.map(|v| v.floor() as i32);
    let b = hi.map(|v| v.ceil() as i32);
    (a[0]..b[0])
        .flat_map(move |x| (a[1]..b[1]).flat_map(move |y| (a[2]..b[2]).map(move |z| [x, y, z])))
}

/// `AbstractBoat.isUnderwater`.
fn under_water(
    source: &dyn BlockSource,
    facts: &Facts,
    b: &Aabb,
) -> Result<Option<Status>, Unreadable> {
    let top = b.max[1] + 0.001;
    let mut under = None;
    for p in cells([b.min[0], b.max[1], b.min[2]], [b.max[0], top, b.max[2]]) {
        if let Some((fluid, height)) = water(source, facts, p)? {
            if top < (p[1] as f32 + height) as f64 {
                if !fluid.source {
                    return Ok(Some(Status::UnderFlowingWater));
                }
                under = Some(Status::UnderWater);
            }
        }
    }
    Ok(under)
}

/// `AbstractBoat.checkInWater`: the water level around the boat's bottom when
/// it reaches into the boat.
fn in_water(source: &dyn BlockSource, facts: &Facts, b: &Aabb) -> Result<Option<f64>, Unreadable> {
    let mut level = -f64::MAX;
    let mut inside = false;
    for p in cells(b.min, [b.max[0], b.min[1] + 0.001, b.max[2]]) {
        if let Some((_, height)) = water(source, facts, p)? {
            let height = (p[1] as f32 + height) as f64;
            level = level.max(height);
            inside |= b.min[1] < height;
        }
    }
    Ok(inside.then_some(level))
}

/// `AbstractBoat.getGroundFriction`: the mean friction of the blocks under
/// the boat, not a number without any.
fn ground_friction(
    source: &dyn BlockSource,
    facts: &Facts,
    b: &Aabb,
    lily_pad: u16,
) -> Result<f32, Unreadable> {
    let slab = Aabb {
        min: [b.min[0], b.min[1] - 0.001, b.min[2]],
        max: [b.max[0], b.min[1], b.max[2]],
    };
    let lo = slab.min.map(|v| v.floor() as i32 - 1);
    let hi = slab.max.map(|v| v.ceil() as i32 + 1);
    let boat = box_shape(&slab);
    let ctx = Context::default();
    let mut friction = 0.0f32;
    let mut count = 0;
    for x in lo[0]..hi[0] {
        for z in lo[2]..hi[2] {
            let edges = (x == lo[0] || x == hi[0] - 1) as u8 + (z == lo[2] || z == hi[2] - 1) as u8;
            if edges == 2 {
                continue;
            }
            for y in lo[1]..hi[1] {
                if edges > 0 && (y == lo[1] || y == hi[1] - 1) {
                    continue;
                }
                let p = [x, y, z];
                let s = state(source, p)?;
                if s == lily_pad {
                    continue;
                }
                let picked = facts.shapes.shape(s, p, &ctx);
                if picked.shape.is_empty() {
                    continue;
                }
                let place = Place {
                    offset: (picked.offset != [0.0; 3]).then_some(picked.offset),
                    position: Some(p.map(|v| v as f64)),
                };
                if picked.shape.intersects(&place, &boat, &Place::ORIGIN) {
                    friction += facts.motion(s).friction;
                    count += 1;
                }
            }
        }
    }
    Ok(friction / count as f32)
}

/// `AbstractBoat.getWaterLevelAbove`: the surface of the water a falling boat
/// went into.
fn water_level_above(
    source: &dyn BlockSource,
    facts: &Facts,
    b: &Aabb,
    last_yd: f64,
) -> Result<f32, Unreadable> {
    let lo = [b.min[0], b.max[1], b.min[2]].map(|v| v.floor() as i32);
    let hi = [b.max[0], b.max[1] - last_yd, b.max[2]].map(|v| v.ceil() as i32);
    'rows: for y in lo[1]..hi[1] {
        let mut height = 0.0f32;
        for x in lo[0]..hi[0] {
            for z in lo[2]..hi[2] {
                if let Some((_, h)) = water(source, facts, [x, y, z])? {
                    height = height.max(h);
                }
                if height >= 1.0 {
                    continue 'rows;
                }
            }
        }
        return Ok(y as f32 + height);
    }
    Ok((hi[1] + 1) as f32)
}

/// The world a boat ticks in.
pub struct World<'a> {
    pub source: &'a dyn BlockSource,
    pub facts: &'a Facts,
    pub border: Option<&'a Border>,
    /// The lily pad it glides over and breaks.
    pub lily_pad: u16,
    /// The Nether's lava, which pushes harder.
    pub fast_lava: bool,
}

impl World<'_> {
    fn extra(&self, at: [f64; 3], solids: &[Aabb]) -> Extra {
        Extra {
            entities: solids.to_vec(),
            border: self.border.copied(),
            subject: [at[0], at[2]],
        }
    }
}

/// `Entity.move` for a boat: collision, the position, its ground, the
/// restitution and the block's speed factor. Gives the move it recorded.
fn travel(w: &World, boat: &mut Boat, solids: &[Aabb]) -> Result<Vec<Path>, ItemFault> {
    let mut requested = boat.velocity;
    if boat.stuck.iter().map(|v| v * v).sum::<f64>() > 1.0e-7 {
        requested = std::array::from_fn(|i| requested[i] * boat.stuck[i]);
        boat.stuck = [0.0; 3];
        boat.velocity = [0.0; 3];
    }
    if !bounded(requested) {
        return Err(ItemFault::Limit);
    }
    let from = boat.position;
    let b = body(&boat.size, from);
    let swept = b.expand_towards(requested);
    // The server's bound on one body's scan (not vanilla's).
    if scan_cells(&swept) > MAX_SCAN {
        return Err(ItemFault::Limit);
    }
    let shapes = colliders(
        w.source,
        &w.facts.shapes,
        &swept,
        &falling(from[1], boat.fall),
        &w.extra(from, solids),
    )?;
    let actual = collide_with(&b, &shapes, requested);
    let mut recorded = Vec::new();
    paths::record(&mut recorded, from, actual, requested);
    if boat.fall != 0.0 && breaks_fall(w.source, w.facts, from, actual)? {
        boat.fall = 0.0;
    }
    boat.position = translated(from, requested, actual);
    let vertical = requested[1] != actual[1];
    boat.on_ground = vertical && requested[1] < 0.0;
    // `AbstractBoat.checkFallDamage`.
    boat.last_yd = boat.velocity[1];
    let support = support(w, boat, actual)?;
    if boat.on_ground {
        boat.fall = 0.0;
    } else if actual[1] < 0.0 {
        let [x, y, z] = boat.position.map(|v| v.floor() as i32);
        if w.facts.fluid(state(w.source, [x, y - 1, z])?).kind != WATER {
            boat.fall -= f32r(actual[1]);
        }
    }
    let legacy = *motion_at(
        w.source,
        w.facts,
        on_pos(w.source, w.facts, support, boat.position, 0.2f32)?,
    )?;
    let below = *motion_at(
        w.source,
        w.facts,
        on_pos(w.source, w.facts, support, boat.position, 0.500001f32)?,
    )?;
    let feet = *motion_at(w.source, w.facts, boat.position.map(|v| v.floor() as i32))?;
    let speed = if feet.speed_override || feet.speed_factor != 1.0 {
        feet.speed_factor
    } else {
        below.speed_factor
    } as f64;
    let x_collision = (requested[0] - actual[0]).abs() >= 9.999999747378752e-6;
    let z_collision = (requested[2] - actual[2]).abs() >= 9.999999747378752e-6;
    let response = respond(
        boat.velocity,
        actual[1],
        &Response {
            x_collision,
            z_collision,
            vertical_collision: vertical,
            below: boat.on_ground,
            block_bounciness: f32r(legacy.bounciness as f64 * f32r(0.8)),
            block_suppresses_bounce: legacy.suppresses_bounce,
            gravity: if boat.no_gravity { 0.0 } else { 0.04 },
            air_drag: 1.0,
            ..Response::default()
        },
    );
    let [vx, vy, vz] = response.velocity;
    boat.velocity = [vx * speed, vy, vz * speed];
    Ok(recorded)
}

fn support(w: &World, boat: &Boat, moved: [f64; 3]) -> Result<Option<[i32; 3]>, ItemFault> {
    if !boat.on_ground {
        return Ok(None);
    }
    let b = body(&boat.size, boat.position);
    let ctx = falling(b.min[1], boat.fall);
    Ok(supporting(
        w.source,
        w.facts,
        &b,
        boat.position,
        moved,
        &ctx,
    )?)
}

/// `AbstractBoat.floatBoat`: gravity, buoyancy and friction by status.
fn float(
    w: &World,
    boat: &mut Boat,
    before: Option<Status>,
    status: &mut Status,
    level: f64,
    solids: &[Aabb],
) -> Result<(), ItemFault> {
    let b = body(&boat.size, boat.position);
    let height = boat.size.height as f32;
    if before == Some(Status::InAir) && !matches!(*status, Status::InAir | Status::OnLand) {
        let above = water_level_above(w.source, w.facts, &b, boat.last_yd)?;
        let target = (above - height) as f64 + 0.101;
        let moved = b.moved([0.0, target - boat.position[1], 0.0]);
        if no_collision(
            w.source,
            &w.facts.shapes,
            &moved,
            &falling(boat.position[1], boat.fall),
            &w.extra(boat.position, solids),
        )? {
            boat.position[1] = target;
            boat.velocity[1] *= 0.0;
            boat.last_yd = 0.0;
        }
        *status = Status::InWater;
        return Ok(());
    }
    let mut fall = if boat.no_gravity { -0.0 } else { -0.04 };
    let mut buoyancy = 0.0f64;
    let friction = match status {
        Status::InWater => {
            buoyancy = (level - boat.position[1]) / height as f64;
            0.9f32
        }
        Status::UnderFlowingWater => {
            fall = -7.0e-4;
            0.9
        }
        Status::UnderWater => {
            buoyancy = 0.01f32 as f64;
            0.45
        }
        Status::InAir => 0.9,
        Status::OnLand => {
            let friction = boat.land_friction;
            if boat.driven {
                boat.land_friction /= 2.0;
            }
            friction
        }
    };
    let [x, y, z] = boat.velocity;
    boat.velocity = [x * friction as f64, y + fall, z * friction as f64];
    boat.spin *= friction;
    if buoyancy > 0.0 {
        boat.velocity[1] = (boat.velocity[1] + buoyancy * (0.04 / 0.65)) * 0.75;
    }
    Ok(())
}

/// `applyEffectsFromBlocks` over `visited` (`passage::pass`).
fn block_effects(
    w: &World,
    boat: &mut Boat,
    visited: &[Path],
    out: &mut Outcome,
) -> Result<Touched, ItemFault> {
    let from = visited.last().map_or(boat.position, |p| p.from);
    let moved = std::array::from_fn(|i| boat.position[i] - from[i]);
    let on = if boat.on_ground {
        let at = support(w, boat, moved)?;
        let on = on_pos(w.source, w.facts, at, boat.position, 0.2f32)?;
        Some(state(w.source, on)?)
    } else {
        None
    };
    let mut met = Passed::default();
    let mut passer = Passer {
        position: boat.position,
        size: boat.size,
        on_ground: boat.on_ground,
        fall: boat.fall,
        on,
        driven: boat.driven,
        kind: super::passage::Kind::Boat(w.lily_pad),
        velocity: &mut boat.velocity,
        stuck: &mut boat.stuck,
    };
    let touched = pass(w.source, w.facts, &mut passer, visited, &mut met)?;
    if let Some(drag) = met.surfaced {
        boat.above_bubbles = true;
        boat.bubbles_drag = drag;
        if boat.bubble_time == 0 {
            boat.bubble_time = BUBBLE_TIME;
        }
    }
    out.slid |= met.slid;
    if met.caught {
        boat.fall = 0.0;
    }
    for pad in met.pads {
        if !out.pads.contains(&pad) {
            out.pads.push(pad);
        }
    }
    Ok(touched)
}

const BUBBLE_TIME: i32 = 60;
/// Ticks under water after which riders fall out.
const SINKS: u32 = 60;

/// `AbstractBoat.tickBubbleColumn`: whether the column let go of it now.
fn bubble_column(boat: &mut Boat, out: &mut Outcome) {
    if !boat.above_bubbles {
        boat.bubble_time = 0;
    }
    if boat.bubble_time > 0 {
        boat.bubble_time -= 1;
        if boat.bubble_time == 0 {
            out.bubbles = Some(boat.bubbles_drag);
            if boat.bubbles_drag {
                out.ejects = true;
            }
            if !boat.driven {
                if boat.bubbles_drag {
                    boat.velocity[1] -= 0.7;
                } else {
                    boat.velocity[1] = 0.6;
                }
            }
        }
        boat.above_bubbles = false;
    }
}

/// `Leashable.tickLeash` of a boat: the pull of its lead on it, which breaks
/// past its reach.
fn led(w: &World, boat: &mut Boat, in_liquid: bool, out: &mut Outcome) -> Result<(), ItemFault> {
    let Some(mut held) = boat.lead else {
        return Ok(());
    };
    // Its last movement, as good as: what it stood on then is what turns it.
    let moved = boat.velocity;
    let own = End {
        position: boat.position,
        width: boat.size.width,
        height: boat.size.height,
        yaw: boat.yaw as f64,
        movement: held.movement.unwrap_or(boat.velocity),
    };
    let (slack, snap) = lead::REACH;
    let distance = lead::between(&own, &held.holder);
    if distance > snap {
        out.snapped = true;
        boat.lead = None;
    } else if distance > slack - held.holder.width - own.width {
        if let Some((pull, turn)) = lead::pull(&own, own.movement, &held.holder, slack, held.quad) {
            boat.velocity = std::array::from_fn(|i| boat.velocity[i] + pull[i]);
            held.momentum += turn;
            // `Entity.checkFallDistanceAccumulation`.
            if boat.velocity[1] > -0.5 {
                boat.fall = boat.fall.min(1.0);
            }
        }
    }
    boat.yaw = (boat.yaw as f64 - held.momentum) as f32;
    let ground = if boat.on_ground {
        let at = support(w, boat, moved)?;
        let on = on_pos(w.source, w.facts, at, boat.position, 0.500001f32)?;
        Some(motion_at(w.source, w.facts, on)?.friction as f64)
    } else {
        None
    };
    held.momentum *= lead::angular_friction(ground, in_liquid);
    if !out.snapped {
        boat.lead = Some(held);
    }
    Ok(())
}

/// One boat's tick before it meets other entities.
fn step(w: &World, boat: &mut Boat, solids: &[Aabb]) -> Result<Outcome, ItemFault> {
    if !bounded(boat.velocity) || !position_ok(boat.position) {
        return Err(ItemFault::Limit);
    }
    let mut out = Outcome::default();
    let start = boat.position;
    let b = body(&boat.size, start);
    let mut level = 0.0;
    let before = boat.status;
    let mut status = if let Some(under) = under_water(w.source, w.facts, &b)? {
        under
    } else if let Some(found) = in_water(w.source, w.facts, &b)? {
        level = found;
        Status::InWater
    } else {
        let friction = ground_friction(w.source, w.facts, &b, w.lily_pad)?;
        if friction > 0.0 {
            boat.land_friction = friction;
            Status::OnLand
        } else {
            Status::InAir
        }
    };
    boat.sunk = if status.under() { boat.sunk + 1 } else { 0 };
    out.ejects = boat.sunk >= SINKS;
    // `Entity.baseTick`: the fluids around it and their currents.
    let found = contacts(w.source, w.facts, &b)?.ok_or(ItemFault::Limit)?;
    let eye = [start[0], start[1] + boat.size.eye, start[2]];
    out.eye_water = eyes_in(w.source, w.facts, &found, eye)?.0;
    let hit = boat.velocity;
    let (depths, pushed) = current_in(
        w.source,
        w.facts,
        &found,
        boat.velocity,
        true,
        w.fast_lava,
        Pushed::Item,
    )?;
    boat.velocity = pushed;
    out.lava = depths.lava > 0.0;
    if depths.water > 0.0 && !boat.wet {
        out.splash = Some(hit);
    }
    boat.wet = depths.water > 0.0;
    // Water ends a fall, lava halves it.
    if boat.wet {
        boat.fall = 0.0;
    }
    if out.lava {
        boat.fall *= 0.5;
    }
    led(w, boat, boat.wet || out.lava, &mut out)?;
    let moves = if boat.driven {
        boat.velocity = [0.0; 3];
        boat.spin = 0.0;
        std::mem::take(&mut boat.moves)
    } else {
        float(w, boat, before, &mut status, level, solids)?;
        travel(w, boat, solids)?
    };
    boat.status = Some(status);
    let first = paths::collect(&moves, start, boat.position);
    let pass = block_effects(w, boat, &first, &mut out)?;
    out.touched.push(pass);
    let again = paths::collect(&[], start, boat.position);
    let pass = block_effects(w, boat, &again, &mut out)?;
    out.touched.push(pass);
    bubble_column(boat, &mut out);
    if !bounded(boat.velocity) || !position_ok(boat.position) {
        return Err(ItemFault::Limit);
    }
    Ok(out)
}

/// The cells a boat's tick may read: its body, its move and what falls short
/// of the water above it.
pub fn reach(boat: &Boat) -> Aabb {
    let mut b = body(&boat.size, boat.position).expand_towards(boat.velocity);
    for path in &boat.moves {
        let from = body(&boat.size, path.from);
        b = Aabb {
            min: std::array::from_fn(|i| b.min[i].min(from.min[i])),
            max: std::array::from_fn(|i| b.max[i].max(from.max[i])),
        };
    }
    b.inflate(2.0 + boat.last_yd.abs())
}

/// `AbstractBoat.push`: whether a boat with box `own` pushes one with `other`.
fn pushes(own: &Aabb, other: &Aabb, boat: bool) -> bool {
    if boat {
        other.min[1] < own.max[1]
    } else {
        other.min[1] <= own.min[1]
    }
}

/// One tick of every boat in order: each moves among the others and the near
/// entities as they stand, then pushes those it touches or takes them aboard.
/// A boat the kernel cannot step keeps its state (`Err`).
pub fn tick_all(w: &World, boats: &mut [Boat], near: &[Near]) -> Vec<Result<Outcome, ItemFault>> {
    let mut boxes: Vec<Aabb> = boats.iter().map(|b| body(&b.size, b.position)).collect();
    let mut taken = vec![false; near.len()];
    let mut results = Vec::with_capacity(boats.len());
    for i in 0..boats.len() {
        let reach = boxes[i]
            .expand_towards(boats[i].velocity)
            .inflate(2.0 + boats[i].velocity[1].abs());
        let mut solids: Vec<Aabb> = near
            .iter()
            .filter(|n| n.rides != Some(i) && n.bbox.intersects(&reach))
            .map(|n| n.bbox)
            .collect();
        solids.extend(
            boxes
                .iter()
                .enumerate()
                .filter(|&(j, b)| j != i && b.intersects(&reach))
                .map(|(_, b)| *b),
        );
        let mut next = boats[i].clone();
        let result = step(w, &mut next, &solids).map(|mut out| {
            let own = body(&next.size, next.position);
            boxes[i] = own;
            meet(
                i, &mut next, &own, boats, &boxes, near, &mut taken, &mut out,
            );
            boats[i] = next;
            out
        });
        results.push(result);
    }
    results
}

/// The entities in a boat's box, a little wider and lower: one it has a seat
/// for climbs in, the rest are pushed.
#[allow(clippy::too_many_arguments)]
fn meet(
    i: usize,
    boat: &mut Boat,
    own: &Aabb,
    boats: &mut [Boat],
    boxes: &[Aabb],
    near: &[Near],
    taken: &mut [bool],
    out: &mut Outcome,
) {
    let (side, low) = (0.2f32 as f64, -0.01f32 as f64);
    let area = Aabb::new(
        [own.min[0] - side, own.min[1] - low, own.min[2] - side],
        [own.max[0] + side, own.max[1] + low, own.max[2] + side],
    );
    for (j, n) in near.iter().enumerate() {
        if n.rides == Some(i) || taken[j] || !n.bbox.intersects(&area) {
            continue;
        }
        if n.boards && !boat.driven && boat.seats > 0 {
            // `canAddPassenger`: no one climbs in under water.
            if !out.eye_water {
                boat.seats -= 1;
                boat.occupied = true;
                taken[j] = true;
                out.boarded.push(j);
            }
            continue;
        }
        if !pushes(own, &n.bbox, n.boat) {
            continue;
        }
        if let Some(p) = push(boat.position, n.position) {
            if !boat.occupied {
                boat.velocity = [
                    boat.velocity[0] - p[0],
                    boat.velocity[1],
                    boat.velocity[2] - p[2],
                ];
            }
            if !n.vehicle {
                out.pushed.push((j, p));
            }
        }
    }
    for (j, other) in boxes.iter().enumerate() {
        if j == i || !other.intersects(&area) || !pushes(own, other, true) {
            continue;
        }
        if let Some(p) = push(boat.position, boats[j].position) {
            if !boat.occupied {
                boat.velocity = [
                    boat.velocity[0] - p[0],
                    boat.velocity[1],
                    boat.velocity[2] - p[2],
                ];
            }
            if !boats[j].occupied {
                let v = boats[j].velocity;
                boats[j].velocity = [v[0] + p[0], v[1], v[2] + p[2]];
            }
        }
    }
}
