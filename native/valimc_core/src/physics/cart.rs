//! One tick of a minecart (VMC-046b2, `AbstractMinecart.tick` with
//! `OldMinecartBehavior`): along its rail or off the track, `Entity.move`
//! against blocks, the border and what it collides with, what the blocks it
//! is in do to it, its yaw, and the pushes between it and the entities it
//! touches. Its sample of the water it is in is a tick old, as vanilla's.

use super::aabb::Aabb;
use super::border::Border;
use super::collide::{Extra, collide_with, colliders, scan_cells};
use super::facts::Facts;
use super::fluid::{Depths, Pushed, contacts, current_in, normalize};
use super::item::ItemFault;
use super::loose::{MAX_SCAN, bounded, f32r, fallen, position_ok, translated};
use super::mob::{atan2, push};
use super::passage::{Passed, Passer, falling, pass};
use super::player::contacts::Touched;
use super::player::paths::{self, Path};
use super::player::pose::Dimensions;
use super::response::{Response, respond};
use super::source::{BlockSource, Unreadable};
use super::support::{motion_at, on_pos, supporting};
use super::vehicle::body;
use crate::mobs::mth;
use crate::rules::rails::Shape;

/// What a rail does to the minecart on it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Track {
    Plain,
    /// A powered rail: whether it has power.
    Powered(bool),
    /// An activator rail: whether it has power.
    Activator(bool),
}

/// The rail states the kernel asks the owner's block table for.
pub trait Rails {
    /// The shape and effect of a rail's state, none for another block's.
    fn rail(&self, state: u16) -> Option<(Shape, Track)>;

    /// Whether the state is in `#rails`, which another block can be too.
    fn tagged(&self, state: u16) -> bool;
    /// `isRedstoneConductor`.
    fn conducts(&self, state: u16) -> bool;
}

/// How a minecart slows down (`applyNaturalSlowdown`) and meets others.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    /// `isRideable`: it takes in what it meets.
    Rideable,
    /// It carries a container, with the comparator signal of what is in it;
    /// none while its loot isn't rolled.
    Container(Option<i32>),
    /// A furnace and the push of its fire.
    Furnace([f64; 3]),
    Other,
}

/// What a minecart keeps from tick to tick.
#[derive(Clone, Debug, PartialEq)]
pub struct Cart {
    pub position: [f64; 3],
    pub velocity: [f64; 3],
    pub yaw: f32,
    pub flipped: bool,
    pub on_ground: bool,
    pub no_gravity: bool,
    pub size: Dimensions,
    /// The slowing block's multiplier for the next move.
    pub stuck: [f64; 3],
    pub fall: f64,
    /// Whether its last fluid sample found water around it.
    pub wet: bool,
    /// Whether it was in lava after its last tick.
    pub lava: bool,
    /// Whether it has yet to tick once (`firstTick`): water makes no splash.
    pub first: bool,
    pub kind: Kind,
    /// One that doesn't tick with the others, only stands in their way and
    /// couples with them.
    pub guest: bool,
    /// Whether anyone rides it.
    pub occupied: bool,
    /// Where the player who rides it first wants to go
    /// (`getLastClientMoveIntent`).
    pub intent: Option<[f64; 3]>,
}

/// An entity near a minecart that is not one of the batch's.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Near {
    pub position: [f64; 3],
    pub bbox: Aabb,
    /// Whether it has passengers: it isn't pushed then.
    pub vehicle: bool,
    /// Whether it may get into a minecart it meets.
    pub boards: bool,
    /// The minecart it rides, which it neither blocks nor touches.
    pub rides: Option<usize>,
    /// A living entity pushes the minecarts its body touches
    /// (`LivingEntity.pushEntities`).
    pub living: bool,
    /// A boat only pushes what is no higher than itself.
    pub boat: bool,
    /// An armour stand, which is in no minecart's way and only pushes the
    /// rideable ones it all but shares a place with (`ArmorStand.pushEntities`).
    pub stand: bool,
}

/// What a tick did beyond the minecart's own state.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Outcome {
    /// Whether it ran on a rail, and the power of the activator rail it
    /// began the tick on (`activateMinecart`).
    pub on_rail: bool,
    pub activated: Option<bool>,
    /// Whether it hit something beside it, and the speed its own tick ended
    /// with, before the next ones push it.
    pub hit: bool,
    pub speed: [f64; 3],
    /// The blocks it landed on and how far it fell: off its track once with
    /// what it had fallen, then with its last step.
    pub fell: Vec<(u16, f64)>,
    pub lava: bool,
    /// The fluids it was in as its tick began.
    pub fluids: Depths,
    /// Whether it slid down honey (a sound and particles, by chance).
    pub slid: bool,
    /// The open tops of bubble columns it was in.
    pub bubbles: Vec<[i32; 3]>,
    /// The speed it touched water with (`doWaterSplashEffect`).
    pub splash: Option<[f64; 3]>,
    /// The fire, fluid and cactus contacts of its block passes.
    pub touched: Vec<Touched>,
    /// Near entities pushed, by index.
    pub pushed: Vec<(usize, [f64; 3])>,
    /// Near entities that get in, by index.
    pub boarded: Vec<usize>,
}

/// The world a minecart ticks in.
pub struct World<'a> {
    pub source: &'a dyn BlockSource,
    pub facts: &'a Facts,
    pub rails: &'a dyn Rails,
    pub border: Option<&'a Border>,
    /// The Nether's lava, which pushes harder.
    pub fast_lava: bool,
}

const MAX_ON_LAND: f64 = 0.4;
const MAX_IN_WATER: f64 = 0.2;
/// `WATER_SLOWDOWN_FACTOR` and the drag off the track.
const DRAG: f32 = 0.95;
/// The squared speed from which a rideable minecart takes riders in.
const TAKES: f64 = 0.01;
/// How far off, squared, an armour stand still pushes.
const STAND_REACH: f64 = 0.2;

fn distance2(a: [f64; 3], b: [f64; 3]) -> f64 {
    let [x, y, z] = std::array::from_fn(|i| a[i] - b[i]);
    x * x + y * y + z * z
}

fn floor(p: [f64; 3]) -> [i32; 3] {
    p.map(|v| v.floor() as i32)
}

fn flat(v: [f64; 3]) -> f64 {
    v[0] * v[0] + v[2] * v[2]
}

fn square(v: [f64; 3]) -> f64 {
    v[0] * v[0] + v[1] * v[1] + v[2] * v[2]
}

fn cart_box(cart: &Cart) -> Aabb {
    body(cart.size.width, cart.size.height, cart.position)
}

/// `AbstractMinecart.exits`: the two ways out of a rail.
fn exits(shape: Shape) -> [[i32; 3]; 2] {
    let (north, south) = ([0, 0, -1], [0, 0, 1]);
    let (west, east) = ([-1, 0, 0], [1, 0, 0]);
    let below = |d: [i32; 3]| [d[0], -1, d[2]];
    match shape {
        Shape::NorthSouth => [north, south],
        Shape::EastWest => [west, east],
        Shape::AscendingEast => [below(west), east],
        Shape::AscendingWest => [west, below(east)],
        Shape::AscendingNorth => [north, below(south)],
        Shape::AscendingSouth => [below(north), south],
        Shape::SouthEast => [south, east],
        Shape::SouthWest => [south, west],
        Shape::NorthWest => [north, west],
        Shape::NorthEast => [north, east],
    }
}

/// How far `at` (relative to the rail's cell) is along the line from `from`
/// to its other end, `along` away.
fn progress(at: [f64; 2], from: [f64; 2], along: [f64; 2]) -> f64 {
    if along[0] == 0.0 {
        at[1]
    } else if along[1] == 0.0 {
        at[0]
    } else {
        ((at[0] - from[0]) * along[0] + (at[1] - from[1]) * along[1]) * 2.0
    }
}

impl World<'_> {
    fn state(&self, p: [i32; 3]) -> Result<u16, Unreadable> {
        self.source.state(p[0], p[1], p[2]).ok_or(Unreadable(p))
    }

    fn rail(&self, p: [i32; 3]) -> Result<Option<(Shape, Track)>, Unreadable> {
        Ok(self.rails.rail(self.state(p)?))
    }

    /// The cell of `at`, or the rail right below it.
    fn track_cell(&self, at: [f64; 3]) -> Result<[i32; 3], Unreadable> {
        let [x, y, z] = floor(at);
        let below = self.rails.tagged(self.state([x, y - 1, z])?);
        Ok([x, if below { y - 1 } else { y }, z])
    }

    /// `OldMinecartBehavior.getPos`: the place on the track nearest to `at`,
    /// none off the rails.
    fn on_track(&self, at: [f64; 3]) -> Result<Option<[f64; 3]>, Unreadable> {
        let cell = self.track_cell(at)?;
        let Some((shape, _)) = self.rail(cell)? else {
            return Ok(None);
        };
        let ends = exits(shape).map(|e| {
            [
                cell[0] as f64 + 0.5 + e[0] as f64 * 0.5,
                cell[1] as f64 + 0.0625 + e[1] as f64 * 0.5,
                cell[2] as f64 + 0.5 + e[2] as f64 * 0.5,
            ]
        });
        let along = [ends[1][0] - ends[0][0], ends[1][2] - ends[0][2]];
        let rise = (ends[1][1] - ends[0][1]) * 2.0;
        let far = self.progress(cell, at, ends[0], along);
        let mut y = ends[0][1] + rise * far;
        if rise < 0.0 {
            y += 1.0;
        } else if rise > 0.0 {
            y += 0.5;
        }
        Ok(Some([
            ends[0][0] + along[0] * far,
            y,
            ends[0][2] + along[1] * far,
        ]))
    }

    fn progress(&self, cell: [i32; 3], at: [f64; 3], from: [f64; 3], along: [f64; 2]) -> f64 {
        if along[0] == 0.0 || along[1] == 0.0 {
            let inside = [at[0] - cell[0] as f64, at[2] - cell[2] as f64];
            progress(inside, [0.0; 2], along)
        } else {
            progress([at[0], at[2]], [from[0], from[2]], along)
        }
    }
}

/// `getMaxSpeed`.
fn max_speed(cart: &Cart) -> f64 {
    let speed = if cart.wet { MAX_IN_WATER } else { MAX_ON_LAND };
    match (cart.kind, cart.wet) {
        (Kind::Furnace(_), true) => speed * 0.75,
        (Kind::Furnace(_), false) => speed * 0.5,
        _ => speed,
    }
}

/// `applyNaturalSlowdown`.
fn slow_down(cart: &mut Cart) {
    let mut v = cart.velocity;
    if let Kind::Container(signal) = cart.kind {
        let mut keep = 0.98f32;
        if let Some(signal) = signal {
            keep += (15 - signal) as f32 * 0.001;
        }
        if cart.wet {
            keep *= DRAG;
        }
        cart.velocity = [v[0] * keep as f64, 0.0 * v[1], v[2] * keep as f64];
        return;
    }
    if let Kind::Furnace(push) = &mut cart.kind {
        if square(*push) > 1.0e-7 {
            *push = push_along(*push, v);
            v = [
                v[0] * 0.8 + push[0],
                v[1] * 0.0 + push[1],
                v[2] * 0.8 + push[2],
            ];
            if cart.wet {
                v = v.map(|c| c * 0.1);
            }
        } else {
            v = [v[0] * 0.98, v[1] * 0.0, v[2] * 0.98];
        }
    }
    let keep = if cart.occupied { 0.997 } else { 0.96 };
    v = [v[0] * keep, v[1] * 0.0, v[2] * keep];
    if cart.wet {
        v = v.map(|c| c * DRAG as f64);
    }
    cart.velocity = v;
}

/// `MinecartFurnace.calculateNewPushAlong`: its push turns with the track.
fn push_along(push: [f64; 3], moving: [f64; 3]) -> [f64; 3] {
    if flat(push) <= 1.0e-4 || flat(moving) <= 0.001 {
        return push;
    }
    let length = square(moving);
    let onto = if length == 0.0 {
        moving
    } else {
        let dot = push[0] * moving[0] + push[1] * moving[1] + push[2] * moving[2];
        moving.map(|c| c * dot * (1.0 / length))
    };
    let strength = square(push).sqrt();
    normalize(onto).map(|c| c * strength)
}

/// `Entity.move` by `delta`, then `applyEffectsFromBlocks` where it ends.
fn travel(
    w: &World,
    cart: &mut Cart,
    delta: [f64; 3],
    solids: &[Aabb],
    out: &mut Outcome,
) -> Result<(), ItemFault> {
    let mut requested = delta;
    if square(cart.stuck) > 1.0e-7 {
        requested = std::array::from_fn(|i| requested[i] * cart.stuck[i]);
        cart.stuck = [0.0; 3];
        cart.velocity = [0.0; 3];
    }
    if !bounded(requested) {
        return Err(ItemFault::Limit);
    }
    let from = cart.position;
    let b = cart_box(cart);
    let swept = b.expand_towards(requested);
    // The server's bound on one body's scan (not vanilla's).
    if scan_cells(&swept) > MAX_SCAN {
        return Err(ItemFault::Limit);
    }
    let extra = Extra {
        entities: solids.to_vec(),
        border: w.border.copied(),
        subject: [from[0], from[2]],
    };
    let shapes = colliders(
        w.source,
        &w.facts.shapes,
        &swept,
        &falling(from[1], cart.fall),
        &extra,
    )?;
    let actual = collide_with(&b, &shapes, requested);
    cart.position = translated(from, requested, actual);
    let apart = |i: usize| (requested[i] - actual[i]).abs() >= 9.999999747378752e-6;
    let (x_collision, z_collision) = (apart(0), apart(2));
    if x_collision || z_collision {
        out.hit = true;
    }
    let vertical = requested[1] != actual[1];
    cart.on_ground = vertical && requested[1] < 0.0;
    let support = support(w, cart, actual)?;
    let legacy = on_pos(w.source, w.facts, support, cart.position, 0.2f32)?;
    if vertical || x_collision || z_collision {
        let ground = *motion_at(w.source, w.facts, legacy)?;
        cart.velocity = respond(
            cart.velocity,
            actual[1],
            &Response {
                x_collision,
                z_collision,
                vertical_collision: vertical,
                below: cart.on_ground,
                block_bounciness: f32r(ground.bounciness as f64 * f32r(0.8)),
                block_suppresses_bounce: ground.suppresses_bounce,
                gravity: gravity(cart),
                air_drag: DRAG as f64,
                ..Response::default()
            },
        )
        .velocity;
    }
    let speed = speed_factor(w, cart, support)?;
    cart.velocity = [
        cart.velocity[0] * speed,
        cart.velocity[1],
        cart.velocity[2] * speed,
    ];
    // Once more with the way it went (`AbstractMinecart.move`).
    let water = block_effects(w, cart, support, out)?;
    let passed = Touched {
        water,
        ..Touched::default()
    };
    let dy = cart.position[1] - from[1];
    let landed = fallen(
        &mut cart.fall,
        dy,
        cart.on_ground,
        out.fluids,
        (&passed, false),
    );
    if let Some(distance) = landed {
        out.fell.push((w.state(legacy)?, distance));
    }
    Ok(())
}

fn gravity(cart: &Cart) -> f64 {
    match (cart.no_gravity, cart.wet) {
        (true, _) => 0.0,
        (_, true) => 0.005,
        (_, false) => 0.04,
    }
}

/// `getBlockSpeedFactor`: a rail slows nothing.
fn speed_factor(w: &World, cart: &Cart, support: Option<[i32; 3]>) -> Result<f64, Unreadable> {
    let cell = floor(cart.position);
    if w.rails.tagged(w.state(cell)?) {
        return Ok(1.0);
    }
    let feet = *motion_at(w.source, w.facts, cell)?;
    if feet.speed_override || feet.speed_factor != 1.0 {
        return Ok(feet.speed_factor as f64);
    }
    let below = on_pos(w.source, w.facts, support, cart.position, 0.500001f32)?;
    Ok(motion_at(w.source, w.facts, below)?.speed_factor as f64)
}

/// The block that carries it after it moved by `moved`.
fn support(w: &World, cart: &Cart, moved: [f64; 3]) -> Result<Option<[i32; 3]>, ItemFault> {
    if !cart.on_ground {
        return Ok(None);
    }
    let at = cart.position;
    Ok(supporting(
        w.source,
        w.facts,
        &cart_box(cart),
        at,
        moved,
        &falling(at[1], cart.fall),
    )?)
}

/// `applyEffectsFromBlocks(position, position)`: whether it touched water.
fn block_effects(
    w: &World,
    cart: &mut Cart,
    support: Option<[i32; 3]>,
    out: &mut Outcome,
) -> Result<bool, ItemFault> {
    let on = if cart.on_ground {
        let on = on_pos(w.source, w.facts, support, cart.position, 0.2f32)?;
        Some(w.state(on)?)
    } else {
        None
    };
    let here: Vec<Path> = paths::collect(&[], cart.position, cart.position);
    let mut met = Passed::default();
    let mut passer = Passer {
        position: cart.position,
        size: cart.size,
        on_ground: cart.on_ground,
        fall: cart.fall,
        on,
        driven: false,
        kind: super::passage::Kind::Entity,
        velocity: &mut cart.velocity,
        stuck: &mut cart.stuck,
    };
    let touched = pass(w.source, w.facts, &mut passer, &here, &mut met)?;
    let landed = fallen(
        &mut cart.fall,
        0.0,
        cart.on_ground,
        out.fluids,
        (&touched, met.caught),
    );
    if let (Some(on), Some(distance)) = (on, landed) {
        out.fell.push((on, distance));
    }
    let water = touched.water;
    out.touched.push(touched);
    out.slid |= met.slid;
    out.bubbles.append(&mut met.bubbles);
    Ok(water)
}

/// `OldMinecartBehavior.moveAlongTrack`.
fn along_track(
    w: &World,
    cart: &mut Cart,
    cell: [i32; 3],
    (shape, track): (Shape, Track),
    solids: &[Aabb],
    out: &mut Outcome,
) -> Result<(), ItemFault> {
    cart.fall = 0.0;
    let before = w.on_track(cart.position)?;
    let [x, _, z] = cart.position;
    let mut y = cell[1] as f64;
    let mut slide = 0.0078125;
    if cart.wet {
        slide *= 0.2;
    }
    let ways = exits(shape);
    if shape.climbs().is_some() {
        y += 1.0;
        // Down the way that leaves below.
        let low = if ways[0][1] != 0 { ways[0] } else { ways[1] };
        cart.velocity[0] += slide * low[0] as f64;
        cart.velocity[2] += slide * low[2] as f64;
    }
    let mut dx = (ways[1][0] - ways[0][0]) as f64;
    let mut dz = (ways[1][2] - ways[0][2]) as f64;
    let length = (dx * dx + dz * dz).sqrt();
    let [vx, vy, vz] = cart.velocity;
    if vx * dx + vz * dz < 0.0 {
        dx = -dx;
        dz = -dz;
    }
    let speed = flat(cart.velocity).sqrt().min(2.0);
    cart.velocity = [speed * dx / length, vy, speed * dz / length];
    let mut halts = track == Track::Powered(false);
    // A rider's keys give a slow minecart a nudge.
    if let Some(intent) = cart.intent.filter(|i| square(*i) > 0.0)
        && square(normalize(intent)) > 0.0
        && flat(cart.velocity) < 0.01
    {
        cart.velocity[0] += intent[0] * 0.001;
        cart.velocity[2] += intent[2] * 0.001;
        halts = false;
    }
    if halts {
        cart.velocity = if flat(cart.velocity).sqrt() < 0.03 {
            [0.0; 3]
        } else {
            let [vx, vy, vz] = cart.velocity;
            [vx * 0.5, vy * 0.0, vz * 0.5]
        };
    }
    let end = |way: [i32; 3]| {
        [
            cell[0] as f64 + 0.5 + way[0] as f64 * 0.5,
            0.0,
            cell[2] as f64 + 0.5 + way[2] as f64 * 0.5,
        ]
    };
    let ends = ways.map(end);
    let line = [ends[1][0] - ends[0][0], ends[1][2] - ends[0][2]];
    let far = w.progress(cell, [x, y, z], ends[0], line);
    cart.position = [ends[0][0] + line[0] * far, y, ends[0][2] + line[1] * far];
    let scale = if cart.occupied { 0.75 } else { 1.0 };
    let max = max_speed(cart);
    let step = |v: f64| (scale * v).clamp(-max, max);
    let delta = [step(cart.velocity[0]), 0.0, step(cart.velocity[2])];
    travel(w, cart, delta, solids, out)?;
    let moved = |cart: &Cart| {
        let at = floor(cart.position);
        [at[0] - cell[0], at[2] - cell[2]]
    };
    let gone = moved(cart);
    if let Some(way) = ways
        .iter()
        .find(|way| way[1] != 0 && gone == [way[0], way[2]])
    {
        cart.position[1] += way[1] as f64;
    }
    slow_down(cart);
    if let (Some(new), Some(old)) = (w.on_track(cart.position)?, before) {
        let gain = (old[1] - new[1]) * 0.05;
        let speed = flat(cart.velocity).sqrt();
        if speed > 0.0 {
            let factor = (speed + gain) / speed;
            cart.velocity[0] *= factor;
            cart.velocity[2] *= factor;
        }
        cart.position[1] = new[1];
    }
    let gone = moved(cart);
    if gone != [0, 0] {
        let speed = flat(cart.velocity).sqrt();
        cart.velocity[0] = speed * gone[0] as f64;
        cart.velocity[2] = speed * gone[1] as f64;
    }
    if track == Track::Powered(true) {
        let speed = flat(cart.velocity).sqrt();
        if speed > 0.01 {
            cart.velocity[0] += cart.velocity[0] / speed * 0.06;
            cart.velocity[2] += cart.velocity[2] / speed * 0.06;
        } else {
            start(w, cart, cell, shape)?;
        }
    }
    Ok(())
}

/// A powered rail starts a standing minecart away from the block at its end.
fn start(w: &World, cart: &mut Cart, cell: [i32; 3], shape: Shape) -> Result<(), Unreadable> {
    let axis = match shape {
        Shape::EastWest => 0,
        Shape::NorthSouth => 2,
        _ => return Ok(()),
    };
    for (side, speed) in [(-1, 0.02), (1, -0.02)] {
        let mut beside = cell;
        beside[axis] += side;
        if w.rails.conducts(w.state(beside)?) {
            cart.velocity[axis] = speed;
            break;
        }
    }
    Ok(())
}

/// `comeOffTrack`.
fn off_track(
    w: &World,
    cart: &mut Cart,
    solids: &[Aabb],
    out: &mut Outcome,
) -> Result<(), ItemFault> {
    let max = max_speed(cart);
    cart.velocity[0] = cart.velocity[0].clamp(-max, max);
    cart.velocity[2] = cart.velocity[2].clamp(-max, max);
    if cart.on_ground {
        cart.velocity = cart.velocity.map(|v| v * 0.5);
    }
    travel(w, cart, cart.velocity, solids, out)?;
    if !cart.on_ground {
        cart.velocity = cart.velocity.map(|v| v * DRAG as f64);
    }
    Ok(())
}

/// `Mth.wrapDegrees` of a float.
fn wrap(degrees: f32) -> f32 {
    let mut d = degrees % 360.0;
    if d >= 180.0 {
        d -= 360.0;
    }
    if d < -180.0 {
        d += 360.0;
    }
    d
}

/// The yaw after a move from `from`: the way it went, its other end first
/// once it turned back.
fn turn(cart: &mut Cart, from: [f64; 3]) {
    let before = cart.yaw;
    let (dx, dz) = (from[0] - cart.position[0], from[2] - cart.position[2]);
    if dx * dx + dz * dz > 0.001 {
        cart.yaw = (atan2(dz, dx) * 180.0 / std::f64::consts::PI) as f32;
        if cart.flipped {
            cart.yaw += 180.0;
        }
    }
    let turned = wrap(cart.yaw - before) as f64;
    if !(-170.0..170.0).contains(&turned) {
        cart.yaw += 180.0;
        cart.flipped = !cart.flipped;
    }
    cart.yaw %= 360.0;
}

/// One minecart's tick until it meets other entities.
fn step(w: &World, cart: &mut Cart, solids: &[Aabb], out: &mut Outcome) -> Result<(), ItemFault> {
    if !bounded(cart.velocity) || !position_ok(cart.position) {
        return Err(ItemFault::Limit);
    }
    let from = cart.position;
    out.fluids = Depths {
        water: f64::from(cart.wet),
        lava: f64::from(cart.lava),
    };
    cart.velocity[1] -= gravity(cart);
    let cell = w.track_cell(from)?;
    match w.rail(cell)? {
        Some(rail) => {
            out.on_rail = true;
            along_track(w, cart, cell, rail, solids, out)?;
            if let Track::Activator(power) = rail.1 {
                out.activated = Some(power);
            }
        }
        None => off_track(w, cart, solids, out)?,
    }
    let moved = std::array::from_fn(|i| cart.position[i] - from[i]);
    let support = support(w, cart, moved)?;
    block_effects(w, cart, support, out)?;
    turn(cart, from);
    if !bounded(cart.velocity) || !position_ok(cart.position) {
        return Err(ItemFault::Limit);
    }
    Ok(())
}

/// `updateFluidInteraction` and the lava after it.
fn fluids(w: &World, cart: &mut Cart, out: &mut Outcome) -> Result<(), ItemFault> {
    let found = contacts(w.source, w.facts, &cart_box(cart))?.ok_or(ItemFault::Limit)?;
    let hit = cart.velocity;
    let (depths, pushed) = current_in(
        w.source,
        w.facts,
        &found,
        cart.velocity,
        true,
        w.fast_lava,
        Pushed::Item,
    )?;
    let wet = depths.water > 0.0;
    if wet && !cart.wet && !cart.first {
        out.splash = Some(hit);
    }
    cart.velocity = pushed;
    cart.wet = wet;
    cart.lava = depths.lava > 0.0;
    out.lava = cart.lava;
    if out.lava {
        cart.fall *= 0.5;
    }
    cart.first = false;
    Ok(())
}

/// The cells a minecart's tick may read.
pub fn reach(cart: &Cart) -> Aabb {
    cart_box(cart).expand_towards(cart.velocity).inflate(2.0)
}

/// `AbstractMinecart.push` from `from` to `to`: the push the other gets
/// before it is shared out, none too close together.
fn shove(from: [f64; 3], to: [f64; 3]) -> Option<[f64; 2]> {
    let mut d = [to[0] - from[0], to[2] - from[2]];
    let mut dd = d[0] * d[0] + d[1] * d[1];
    if dd < 1.0e-4f32 as f64 {
        return None;
    }
    dd = dd.sqrt();
    let pow = (1.0 / dd).min(1.0);
    for v in &mut d {
        *v /= dd;
        *v *= pow;
        *v *= 0.1f32 as f64;
        *v *= 0.5;
    }
    Some(d)
}

fn add(v: &mut [f64; 3], by: [f64; 2]) {
    v[0] += by[0];
    v[2] += by[1];
}

fn scaled(v: [f64; 3], by: f64) -> [f64; 3] {
    [v[0] * by, v[1], v[2] * by]
}

/// Minecart `a` pushes `b` (`pushOtherMinecart`): the two share their speed
/// when `a` faces `b`; a furnace minecart hands its own on.
fn couple(a: &mut Cart, b: &mut Cart) {
    let Some(p) = shove(a.position, b.position) else {
        return;
    };
    let way = normalize([
        b.position[0] - a.position[0],
        0.0,
        b.position[2] - a.position[2],
    ]);
    let radians = (a.yaw * (std::f64::consts::PI / 180.0) as f32) as f64;
    let faces = normalize([mth::cos(radians) as f64, 0.0, mth::sin(radians) as f64]);
    let dot = (way[0] * faces[0] + way[1] * faces[1] + way[2] * faces[2]).abs();
    if dot < 0.8f32 as f64 {
        return;
    }
    let (va, vb) = (a.velocity, b.velocity);
    let furnace = |c: &Cart| matches!(c.kind, Kind::Furnace(_));
    match (furnace(a), furnace(b)) {
        (false, true) => {
            a.velocity = scaled(va, 0.2);
            add(&mut a.velocity, [vb[0] - p[0], vb[2] - p[1]]);
            b.velocity = scaled(vb, 0.95);
        }
        (true, false) => {
            b.velocity = scaled(vb, 0.2);
            add(&mut b.velocity, [va[0] + p[0], va[2] + p[1]]);
            a.velocity = scaled(va, 0.95);
        }
        _ => {
            let mean = [(vb[0] + va[0]) / 2.0, (vb[2] + va[2]) / 2.0];
            a.velocity = scaled(va, 0.2);
            add(&mut a.velocity, [mean[0] - p[0], mean[1] - p[1]]);
            b.velocity = scaled(vb, 0.2);
            add(&mut b.velocity, [mean[0] + p[0], mean[1] + p[1]]);
        }
    }
}

/// One tick of every minecart in order: the living entities it touches push
/// it, it moves among them all as they stand, then takes in, pushes or
/// couples with those beside it. One the kernel cannot step keeps its state
/// (`Err`).
pub fn tick_all(w: &World, carts: &mut [Cart], near: &[Near]) -> Vec<Result<Outcome, ItemFault>> {
    let mut boxes: Vec<Aabb> = carts.iter().map(cart_box).collect();
    let mut taken = vec![false; near.len()];
    let mut results = Vec::with_capacity(carts.len());
    for i in 0..carts.len() {
        if carts[i].guest {
            results.push(Ok(Outcome::default()));
            continue;
        }
        let mut next = carts[i].clone();
        let mut out = Outcome::default();
        for (j, n) in near.iter().enumerate() {
            let pushes = if n.stand {
                next.kind == Kind::Rideable && distance2(n.position, next.position) <= STAND_REACH
            } else {
                n.living && n.rides != Some(i)
            };
            if pushes
                && n.bbox.intersects(&boxes[i])
                && let Some(p) = shove(next.position, n.position)
            {
                add(&mut next.velocity, [-p[0], -p[1]]);
                out.pushed.push((j, [p[0] / 4.0, 0.0, p[1] / 4.0]));
            }
        }
        // Not vanilla's order: what it may reach, sideways at its top speed.
        let [vx, vy, vz] = next.velocity;
        let reach = boxes[i]
            .expand_towards([vx.clamp(-1.0, 1.0), vy, vz.clamp(-1.0, 1.0)])
            .inflate(2.0);
        let mut solids: Vec<Aabb> = near
            .iter()
            .filter(|n| !n.stand && n.rides != Some(i) && n.bbox.intersects(&reach))
            .map(|n| n.bbox)
            .collect();
        solids.extend(
            boxes
                .iter()
                .enumerate()
                .filter(|&(j, b)| j != i && b.intersects(&reach))
                .map(|(_, b)| *b),
        );
        let result = step(w, &mut next, &solids, &mut out).and_then(|()| {
            let own = cart_box(&next);
            meet(i, &mut next, carts, &boxes, near, &mut taken, &mut out);
            fluids(w, &mut next, &mut out)?;
            out.speed = next.velocity;
            boxes[i] = own;
            carts[i] = next;
            Ok(out)
        });
        results.push(result);
    }
    results
}

/// `pushAndPickupEntities`.
fn meet(
    i: usize,
    cart: &mut Cart,
    carts: &mut [Cart],
    boxes: &[Aabb],
    near: &[Near],
    taken: &mut [bool],
    out: &mut Outcome,
) {
    let own = cart_box(cart);
    let side = 0.2f32 as f64;
    let area = Aabb::new(
        [own.min[0] - side, own.min[1], own.min[2] - side],
        [own.max[0] + side, own.max[1], own.max[2] + side],
    );
    if cart.kind == Kind::Rideable && flat(cart.velocity) >= TAKES {
        for (j, n) in near.iter().enumerate() {
            if n.stand || n.rides == Some(i) || taken[j] || !n.bbox.intersects(&area) {
                continue;
            }
            if n.boards && !cart.occupied {
                cart.occupied = true;
                taken[j] = true;
                out.boarded.push(j);
            } else if n.boat && own.min[1] > n.bbox.min[1] {
                continue;
            } else if let Some(p) = push(n.position, cart.position) {
                if !n.vehicle {
                    out.pushed.push((j, p.map(|v| -v)));
                }
                if !cart.occupied {
                    add(&mut cart.velocity, [p[0], p[2]]);
                }
            }
        }
    }
    for j in 0..carts.len() {
        if j != i && boxes[j].intersects(&area) {
            couple(&mut carts[j], cart);
        }
    }
}
