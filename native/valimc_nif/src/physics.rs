//! The entity physics kernel (VMC-077l, `valimc_core::physics`) for Elixir:
//! views over published chunk rows, region owners' item ticks, placement and
//! spawn obstruction and the border; the player's calls are in `player`, the
//! initial mob fluid and eye samples live here, and the oracle checks'
//! remaining one-by-one entry points in `physics_checks`.
//!
//! A view is `{:rows, snapshots, outside}` (`snapshots` the published chunk
//! handles `World.View` holds, VMC-077p, read in place; `outside` the state
//! outside the stored height) or `{:states, packed}` (supplied
//! `<<x::32, y::32, z::32, state::16>>` records, for oracles) or `{:scene,
//! scene}` (such records kept in a resource, `physics_scene`, for the checks
//! that tick a scene). A cell it cannot read answers `{:error, {:unreadable,
//! {x, y, z}}}`.
//!
//! Boxes are `{x0, y0, z0, x1, y1, z1}`, vectors `{x, y, z}`. A context is
//! `{{entity, bottom, descending, placement}, {present, fall_distance,
//! falling_block, powder_snow_walkable}}`. Extra colliders are `{entity_boxes,
//! border}` with `border` nil or the stationary border's
//! `{min_x, min_z, max_x, max_z}`.

use crate::facts::PHYSICS;
use crate::snapshot::Snapshot;
use rustler::{Atom, Binary, Encoder, Env, NifResult, ResourceArc, Term};
use valimc_core::physics::block_body;
use valimc_core::physics::border::Border;
use valimc_core::physics::collide::{self, Extra};
use valimc_core::physics::explosion;
use valimc_core::physics::facts::Facts;
use valimc_core::physics::fluid;
use valimc_core::physics::item::{self, ItemBody, ItemFault};
use valimc_core::physics::loose::Met;
use valimc_core::physics::orb::{self, OrbBody};
use valimc_core::physics::source::{BlockSource, Rows, Scene, States};
use valimc_core::physics::{Aabb, Context, Unreadable};

pub(crate) mod atoms {
    rustler::atoms! {
        ok, error, rows, states, scene, unreadable, inside, limit, facts_missing, invalid_view,
        water, lava, soft, only,
    }
}

pub(crate) type BoxT = (f64, f64, f64, f64, f64, f64);
pub(crate) type Vec3 = (f64, f64, f64);
pub(crate) type ContextT = ((bool, f64, bool, bool), (bool, f64, bool, bool));

pub(crate) fn aabb(b: BoxT) -> Aabb {
    Aabb::new([b.0, b.1, b.2], [b.3, b.4, b.5])
}

pub(crate) fn v3(v: Vec3) -> [f64; 3] {
    [v.0, v.1, v.2]
}

pub(crate) fn t3(v: [f64; 3]) -> Vec3 {
    (v[0], v[1], v[2])
}

pub(crate) fn context(c: ContextT) -> Context {
    let ((entity, bottom, descending, placement), (present, fall, falling, walkable)) = c;
    Context {
        entity,
        bottom,
        descending,
        placement,
        entity_present: present,
        fall_distance: fall,
        falling_block: falling,
        powder_snow_walkable: walkable,
        lava_walker: false,
        noclip: None,
    }
}

pub(crate) fn facts() -> NifResult<&'static Facts> {
    PHYSICS
        .get()
        .ok_or(rustler::Error::Term(Box::new(atoms::facts_missing())))
}

fn invalid() -> rustler::Error {
    rustler::Error::Term(Box::new(atoms::invalid_view()))
}

/// A view decoded for the cells of `region` (inflated a little by callers).
#[derive(Clone)]
pub(crate) enum View<S> {
    Rows(Rows<S>),
    States(States),
    Scene(ResourceArc<SceneRes>),
}

/// An oracle scene's blocks (`physics_scene`), never changed.
pub(crate) struct SceneRes(pub(crate) Scene);

#[rustler::resource_impl]
impl rustler::Resource for SceneRes {}

/// `{:states, ...}`'s records.
pub(crate) fn records(packed: Binary) -> NifResult<Vec<([i32; 3], u16)>> {
    let (records, rest) = packed.as_slice().as_chunks::<14>();
    if !rest.is_empty() {
        return Err(invalid());
    }
    Ok(records
        .iter()
        .map(|r| {
            let at = |i: usize| i32::from_be_bytes([r[i], r[i + 1], r[i + 2], r[i + 3]]);
            ([at(0), at(4), at(8)], u16::from_be_bytes([r[12], r[13]]))
        })
        .collect())
}

impl<S: std::ops::Deref<Target = valimc_core::snapshot::ChunkSnapshot>> BlockSource for View<S> {
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16> {
        match self {
            View::Rows(r) => r.state(x, y, z),
            View::States(s) => s.state(x, y, z),
            View::Scene(s) => s.0.state(x, y, z),
        }
    }

    fn special_near(&self, x: i32, y: i32, z: i32) -> bool {
        match self {
            View::Rows(r) => r.special_near(x, y, z),
            View::States(s) => s.special_near(x, y, z),
            View::Scene(s) => s.0.special_near(x, y, z),
        }
    }

    fn fluid_near(&self, x: i32, y: i32, z: i32) -> bool {
        match self {
            View::Rows(r) => r.fluid_near(x, y, z),
            View::States(_) | View::Scene(_) => true,
        }
    }

    fn moving(&self, x: i32, y: i32, z: i32) -> Option<valimc_core::piston::Moving> {
        match self {
            View::Rows(r) => r.moving(x, y, z),
            View::States(_) | View::Scene(_) => None,
        }
    }
}

/// A view for the cells of `region` (two blocks of margin).
pub(crate) fn view<'a>(
    term: Term<'a>,
    facts: &Facts,
    region: &Aabb,
) -> NifResult<View<&'a valimc_core::snapshot::ChunkSnapshot>> {
    let tuple = rustler::types::tuple::get_tuple(term)?;
    let tag: Atom = tuple.first().ok_or(invalid())?.decode()?;
    if tag == atoms::states() && tuple.len() == 2 {
        let map = records(tuple[1].decode()?)?.into_iter().collect();
        return Ok(View::States(States(map)));
    }
    if tag == atoms::scene() && tuple.len() == 2 {
        return Ok(View::Scene(tuple[1].decode()?));
    }
    if tag != atoms::rows() || tuple.len() != 3 {
        return Err(invalid());
    }
    let snapshots: Vec<&'a Snapshot> = tuple[1].decode()?;
    let outside: u16 = tuple[2].decode()?;
    let snapshots: Vec<&'a valimc_core::snapshot::ChunkSnapshot> =
        snapshots.into_iter().map(|s| &s.0).collect();
    // Special colliders are looked up in the sections near the region only.
    let lowest = ((region.min[1] - 2.0).floor() as i32 + 64).max(0) >> 4;
    let highest = ((region.max[1] + 2.0).floor() as i32 + 64).clamp(0, 383) >> 4;
    let mut rows = Rows::new(outside);
    for snapshot in snapshots {
        rows.insert(snapshot, lowest as usize..=highest as usize, facts);
    }
    Ok(View::Rows(rows))
}

pub(crate) fn unreadable<'a>(env: Env<'a>, u: Unreadable) -> Term<'a> {
    (
        atoms::error(),
        (atoms::unreadable(), (u.0[0], u.0[1], u.0[2])),
    )
        .encode(env)
}

pub(crate) fn ok<'a, T: Encoder>(env: Env<'a>, value: T) -> Term<'a> {
    (atoms::ok(), value).encode(env)
}

pub(crate) fn union(boxes: &[Aabb]) -> Option<Aabb> {
    let first = *boxes.first()?;
    Some(boxes.iter().skip(1).fold(first, |a, b| {
        Aabb::new(
            std::array::from_fn(|i| a.min[i].min(b.min[i])),
            std::array::from_fn(|i| a.max[i].max(b.max[i])),
        )
    }))
}

pub(crate) type ExtraT = (Vec<BoxT>, Option<(f64, f64, f64, f64)>);

pub(crate) fn extra(e: ExtraT, subject: [f64; 2]) -> Extra {
    Extra {
        entities: e.0.into_iter().map(aabb).collect(),
        border: e.1.map(|(min_x, min_z, max_x, max_z)| Border {
            min_x,
            min_z,
            max_x,
            max_z,
        }),
        subject,
    }
}

/// Whether each box meets a collider (blocks, entity boxes, the border):
/// `{:ok, [colliding?]}`. Live: where a player stands up from a bed
/// (`World.StandUp`, VMC-040a).
#[rustler::nif]
fn physics_colliding<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    boxes: Vec<BoxT>,
    ctx: ContextT,
    extra_t: ExtraT,
    subject: (f64, f64),
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let boxes: Vec<Aabb> = boxes.into_iter().map(aabb).collect();
    let Some(region) = union(&boxes) else {
        return Ok(ok(env, Vec::<bool>::new()));
    };
    let view = view(view_term, facts, &region)?;
    let ctx = context(ctx);
    let extra = extra(extra_t, [subject.0, subject.1]);
    let result: Result<Vec<bool>, Unreadable> = boxes
        .iter()
        .map(|b| collide::no_collision(&view, &facts.shapes, b, &ctx, &extra).map(|free| !free))
        .collect();
    Ok(match result {
        Ok(v) => ok(env, v),
        Err(u) => unreadable(env, u),
    })
}

/// Whether the collision shape of `state` at `position` (for `ctx`) meets
/// any of `bodies`: a placement's obstruction by entities, a spawn's.
#[rustler::nif]
fn physics_obstructs(
    state: u16,
    position: (i32, i32, i32),
    ctx: ContextT,
    bodies: Vec<BoxT>,
) -> NifResult<bool> {
    let facts = facts()?;
    let bodies: Vec<Aabb> = bodies.into_iter().map(aabb).collect();
    let pos = [position.0, position.1, position.2];
    Ok(collide::obstructs(
        &facts.shapes,
        state,
        pos,
        &context(ctx),
        &bodies,
    ))
}

#[rustler::nif]
fn physics_border_clear(
    border: (f64, f64, f64, f64),
    subject: Option<(f64, f64)>,
    body: BoxT,
) -> bool {
    let (min_x, min_z, max_x, max_z) = border;
    let border = Border {
        min_x,
        min_z,
        max_x,
        max_z,
    };
    subject.is_none_or(|(x, z)| border.collider(x, z, &aabb(body)).is_none())
}

/// What a tick did to a loose body besides moving it (`loose::Met`).
#[derive(rustler::NifMap)]
struct MetT {
    slid: bool,
    bounced: Option<((i32, i32, i32), u16)>,
    bubbles: Vec<(i32, i32, i32)>,
    splash: Option<Vec3>,
}

/// `met`, or nil for nothing worth telling.
fn met_t(met: &Met) -> Option<MetT> {
    let cell = |p: [i32; 3]| (p[0], p[1], p[2]);
    (*met != Met::default()).then(|| MetT {
        slid: met.slid,
        bounced: met.bounced.map(|(p, state)| (cell(p), state)),
        bubbles: met.bubbles.iter().map(|&p| cell(p)).collect(),
        splash: met.splash.map(t3),
    })
}

/// A loose body's slowing (nil for none).
fn stuck(given: Option<Vec3>) -> [f64; 3] {
    given.map_or([0.0; 3], v3)
}

fn stuck_t(stuck: [f64; 3]) -> Option<Vec3> {
    (stuck != [0.0; 3]).then(|| t3(stuck))
}

/// The push out of a block of the `i`th body of a batch: a 24-bit draw, the
/// first one's `seed` itself.
fn push_draw(seed: u32, i: usize) -> u32 {
    seed.wrapping_add((i as u32).wrapping_mul(0x9e37_79b1)) & 0xff_ffff
}

type OrbT = (
    Vec3,
    Vec3,
    (bool, bool, bool),
    Option<Vec3>,
    f64,
    Option<Vec3>,
    (u32, u32, u32, u32),
);

/// One tick for each orb `{position, velocity, {on_ground, no_gravity,
/// wet}, stuck, fallen,
/// target, draws}` (`ExperienceOrb.tick` with `Entity.move`, pulled toward
/// `target` when it follows a player; `draws` are the jump in lava's four
/// 24-bit float draws): results as `physics_items`'.
#[rustler::nif]
fn physics_orbs<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    orbs: Vec<OrbT>,
    border: Option<(f64, f64, f64, f64)>,
    world: (bool, u32),
) -> NifResult<Term<'a>> {
    orbs_step(env, view_term, orbs, border, world)
}

/// `physics_orbs` for batches past the normal scheduler's budget.
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_orbs_dirty<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    orbs: Vec<OrbT>,
    border: Option<(f64, f64, f64, f64)>,
    world: (bool, u32),
) -> NifResult<Term<'a>> {
    orbs_step(env, view_term, orbs, border, world)
}

fn orbs_step<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    orbs: Vec<OrbT>,
    border: Option<(f64, f64, f64, f64)>,
    world: (bool, u32),
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let bodies: Vec<(OrbBody, Option<[f64; 3]>, [u32; 4])> = orbs
        .into_iter()
        .map(
            |(p, v, (on_ground, no_gravity, wet), slows, fall, target, (a, b, c, d))| {
                (
                    OrbBody {
                        fall,
                        position: v3(p),
                        velocity: v3(v),
                        on_ground,
                        no_gravity,
                        stuck: stuck(slows),
                        wet,
                    },
                    target.map(v3),
                    [a, b, c, d],
                )
            },
        )
        .collect();
    let Some(region) = union(
        &bodies
            .iter()
            .map(|(b, _, _)| {
                let p = b.position;
                Aabb::new(
                    [p[0] - 1.0, p[1] - 2.0, p[2] - 1.0],
                    [p[0] + 1.0, p[1] + 2.0, p[2] + 1.0],
                )
                .expand_towards(b.velocity)
            })
            .collect::<Vec<_>>(),
    ) else {
        return Ok(ok(env, Vec::<Term>::new()));
    };
    let view = view(view_term, facts, &region)?;
    let border = border.map(|(min_x, min_z, max_x, max_z)| Border {
        min_x,
        min_z,
        max_x,
        max_z,
    });
    let results: Vec<Term> = bodies
        .iter()
        .enumerate()
        .map(|(i, (b, target, draws))| {
            let draws = (*draws, push_draw(world.1, i));
            match orb::step(&view, facts, b, *target, draws, border.as_ref(), world.0) {
                Ok(s) => (
                    atoms::ok(),
                    t3(s.body.position),
                    t3(s.body.velocity),
                    (s.body.on_ground, s.lava, s.body.wet, s.body.fall),
                    crate::player::fires(&s.touched),
                    stuck_t(s.body.stuck),
                    met_t(&s.met),
                )
                    .encode(env),
                Err(ItemFault::Limit) => atoms::limit().encode(env),
                Err(ItemFault::Unreadable(p)) => {
                    (atoms::unreadable(), (p[0], p[1], p[2])).encode(env)
                }
            }
        })
        .collect();
    Ok(ok(env, results))
}

type ItemT = (Vec3, Vec3, (bool, bool, bool, bool), Option<Vec3>, f64);

/// One tick for each item `{position, velocity, {on_ground, no_gravity, wet,
/// first}, stuck, fallen}` (`ItemEntity.tick` with `Entity.move`) in a `world`
/// `{fast_lava, seed}`, its seed drawing the pushes out of blocks: `{:ok,
/// results}` in input order, each `{:ok, position, velocity, {on_ground, lava,
/// wet, fallen}, fire_contacts, stuck, met}`, `{:unreadable, pos}` or `:limit` (the
/// item keeps its state).
#[rustler::nif]
fn physics_items<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    items: Vec<ItemT>,
    border: Option<(f64, f64, f64, f64)>,
    world: (bool, u32),
) -> NifResult<Term<'a>> {
    items_step(env, view_term, items, border, world)
}

/// `physics_items` for batches past the normal scheduler's budget.
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_items_dirty<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    items: Vec<ItemT>,
    border: Option<(f64, f64, f64, f64)>,
    world: (bool, u32),
) -> NifResult<Term<'a>> {
    items_step(env, view_term, items, border, world)
}

fn items_step<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    items: Vec<ItemT>,
    border: Option<(f64, f64, f64, f64)>,
    world: (bool, u32),
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let bodies: Vec<ItemBody> = items
        .into_iter()
        .map(|(p, v, flags, slows, fall)| ItemBody {
            fall,
            position: v3(p),
            velocity: v3(v),
            on_ground: flags.0,
            no_gravity: flags.1,
            stuck: stuck(slows),
            wet: flags.2,
            first: flags.3,
        })
        .collect();
    let Some(region) = union(
        &bodies
            .iter()
            .map(|b| {
                let p = b.position;
                Aabb::new(
                    [p[0] - 1.0, p[1] - 2.0, p[2] - 1.0],
                    [p[0] + 1.0, p[1] + 2.0, p[2] + 1.0],
                )
                .expand_towards(b.velocity)
            })
            .collect::<Vec<_>>(),
    ) else {
        return Ok(ok(env, Vec::<Term>::new()));
    };
    let view = view(view_term, facts, &region)?;
    let border = border.map(|(min_x, min_z, max_x, max_z)| Border {
        min_x,
        min_z,
        max_x,
        max_z,
    });
    let results: Vec<Term> = bodies
        .iter()
        .enumerate()
        .map(|(i, b)| {
            let draw = push_draw(world.1, i);
            match item::step(&view, facts, b, draw, border.as_ref(), world.0) {
                Ok(s) => (
                    atoms::ok(),
                    t3(s.body.position),
                    t3(s.body.velocity),
                    (s.body.on_ground, s.lava, s.body.wet, s.body.fall),
                    crate::player::fires(&s.touched),
                    stuck_t(s.body.stuck),
                    met_t(&s.met),
                )
                    .encode(env),
                Err(ItemFault::Limit) => atoms::limit().encode(env),
                Err(ItemFault::Unreadable(p)) => {
                    (atoms::unreadable(), (p[0], p[1], p[2])).encode(env)
                }
            }
        })
        .collect();
    Ok(ok(env, results))
}

// ---- mobs (VMC-015i) ----

mod mob_atoms {
    rustler::atoms! { wait, move_to, jumping, set, set_lift, hold, ground, fish, guardian, squid, strafe, flying, flyer, hovering, dolphin }
}

/// A mob as its owner keeps it (`Valimc.Entity.MobMotion`): position, yaw
/// and head yaw, motion and its flags, the relative input and speed, the
/// move control `{operation, target, speed}`, its size `{width, height,
/// eye}`, the travel attributes `{movement_speed, jump_strength, gravity,
/// step_height, water_efficiency, friction_modifier, air_drag_modifier}` and
/// its travel effects.
#[derive(rustler::NifMap)]
#[cfg(feature = "parity")]
pub(crate) struct MobT {
    position: Vec3,
    yaw: f64,
    head_yaw: f64,
    velocity: Vec3,
    on_ground: bool,
    horizontal_collision: bool,
    fall_distance: f64,
    no_jump_delay: i32,
    stuck_multiplier: Vec3,
    strafe: f64,
    up: f64,
    forward: f64,
    speed: f64,
    control: (Atom, Option<Vec3>, f64),
    /// A move control's own inputs with `:set` (`xxa`, `yya`, `zza`).
    set_inputs: (Option<f64>, Option<f64>, Option<f64>),
    pre_move: Option<(f64, f64)>,
    step_gap: Option<f64>,
    size: Vec3,
    attributes: (f64, f64, f64, f64, f64, f64, f64),
    no_gravity: bool,
    slow_falling: bool,
    levitation: Option<i32>,
    jump_boost: i32,
    alive: bool,
    jump: bool,
    fall_scale: f64,
    rise: bool,
    powder_snow_walkable: bool,
    was_powder_snow: bool,
    fixed: bool,
    pushable: bool,
    pushes: bool,
    /// A wall climber's climbing (VMC-043b4), nil for the others.
    wall_climb: Option<bool>,
    /// A rabbit's hop (VMC-043c), or nil.
    hop: Option<HopT>,
    travel: (Atom, bool),
    fluid_pushed: bool,
    impulse: Vec<Vec3>,
    vertical_collision: bool,
    emits: bool,
    /// It stands on lava (a strider, VMC-043d).
    lava_walker: bool,
    move_dist: f64,
    next_step: f64,
    /// A ghast's move control: `%{wanted, duration, random, speed}`, or nil.
    float: Option<FloatT>,
    /// A cube's jumps: `{bonus, lava}` (lava nil but a magma cube's), or nil.
    cube: Option<(f64, Option<f64>)>,
}

/// A ghast's move control (`valimc_core::physics::mob::Float`).
#[derive(rustler::NifMap)]
#[cfg(feature = "parity")]
pub(crate) struct FloatT {
    wanted: Option<Vec3>,
    duration: i32,
    random: i64,
    speed: f64,
}

/// A rabbit's hopping controls (`valimc_core::physics::mob::Hop`).
#[derive(rustler::NifMap)]
#[cfg(feature = "parity")]
pub(crate) struct HopT {
    jumping: bool,
    wanted: Vec3,
    speed: f64,
    next_speed: f64,
    path_up: bool,
    baby: bool,
    started: bool,
    jumped: bool,
    nav_speed: Option<f64>,
}

/// A mob's tick: the mob after it and what its living rules read.
#[derive(rustler::NifMap)]
#[cfg(feature = "parity")]
pub(crate) struct TickedT {
    mob: MobT,
    water: bool,
    lava: bool,
    eye_water: bool,
    eye_state: u16,
    pre_swim: Option<f64>,
    step: bool,
    on_block: Option<((i32, i32, i32), u16)>,
    landing: Option<(u16, f64)>,
    landing_pos: Option<(i32, i32, i32)>,
    fire_contacts: crate::player::FiresT,
    climbing: bool,
    powder_snow: bool,
    /// The water and lava heights the move left.
    depths: (f64, f64),
    /// A swim sound's volume, when the move made one.
    swim: Option<f64>,
    /// The block it stands on after the move (`getBlockStateOnLegacy`).
    support: u16,
}

#[cfg(feature = "parity")]
pub(crate) fn mob(m: &MobT) -> NifResult<valimc_core::physics::mob::Mob> {
    use valimc_core::physics::mob::{Attributes, Control, Mob, Travel};
    let (op, target, speed) = m.control;
    let control = if op == mob_atoms::wait() {
        Control::Wait
    } else if op == mob_atoms::move_to() {
        Control::MoveTo {
            target: v3(target.ok_or(rustler::Error::BadArg)?),
            speed,
        }
    } else if op == mob_atoms::jumping() {
        Control::Jumping { speed }
    } else if op == mob_atoms::hold() {
        Control::Hold
    } else if op == mob_atoms::set() || op == mob_atoms::set_lift() {
        Control::Set {
            speed,
            lift: op == mob_atoms::set_lift(),
        }
    } else if op == mob_atoms::strafe() {
        let [forward, right, _] = v3(target.ok_or(rustler::Error::BadArg)?);
        Control::Strafe {
            forward: forward as f32,
            right: right as f32,
            speed,
        }
    } else {
        return Err(rustler::Error::BadArg);
    };
    let (kind, sink) = m.travel;
    let travel = if kind == mob_atoms::ground() {
        Travel::Ground
    } else if kind == mob_atoms::fish() {
        Travel::Fish { sink }
    } else if kind == mob_atoms::guardian() {
        Travel::Guardian { sink }
    } else if kind == mob_atoms::squid() {
        Travel::Squid
    } else if kind == mob_atoms::flying() {
        Travel::Flying
    } else if kind == mob_atoms::flyer() {
        Travel::Flyer
    } else if kind == mob_atoms::hovering() {
        Travel::Hovering
    } else if kind == mob_atoms::dolphin() {
        Travel::Dolphin { sink }
    } else {
        return Err(rustler::Error::BadArg);
    };
    let a = m.attributes;
    Ok(Mob {
        position: v3(m.position),
        yaw: m.yaw as f32,
        head_yaw: m.head_yaw as f32,
        velocity: v3(m.velocity),
        on_ground: m.on_ground,
        horizontal_collision: m.horizontal_collision,
        fall_distance: m.fall_distance,
        no_jump_delay: m.no_jump_delay,
        stuck_multiplier: v3(m.stuck_multiplier),
        strafe: m.strafe as f32,
        up: m.up as f32,
        forward: m.forward as f32,
        speed: m.speed as f32,
        set_inputs: [
            m.set_inputs.0.map(|v| v as f32),
            m.set_inputs.1.map(|v| v as f32),
            m.set_inputs.2.map(|v| v as f32),
        ],
        turned: false,
        pre_move: m.pre_move.map(|(yaw, speed)| [yaw as f32, speed as f32]),
        step_gap: m.step_gap.map(|g| g as f32),
        stepped: None,
        leaps: false,
        rooted: false,
        herd: None,
        dry_below: None,
        rider_motion: None,
        control,
        size: valimc_core::physics::player::pose::Dimensions {
            width: m.size.0,
            height: m.size.1,
            eye: m.size.2,
        },
        attributes: Attributes {
            movement_speed: a.0,
            jump_strength: a.1,
            gravity: a.2,
            step_height: a.3,
            water_efficiency: a.4,
            friction_modifier: a.5,
            air_drag_modifier: a.6,
            ..Attributes::default()
        },
        ball: None,
        no_gravity: m.no_gravity,
        weaving: false,
        unpricked: false,
        snowproof: false,
        unstuck: false,
        slow_falling: m.slow_falling,
        levitation: m.levitation,
        jump_boost: m.jump_boost,
        alive: m.alive,
        jump: m.jump,
        fall_scale: m.fall_scale,
        rise: m.rise,
        powder_snow_walkable: m.powder_snow_walkable,
        was_powder_snow: m.was_powder_snow,
        fixed: m.fixed,
        pushable: m.pushable,
        pushes: m.pushes,
        pushes_players: travel != Travel::Flyer,
        stack: None,
        flown: (0.0, false),
        vehicle: false,
        side: valimc_core::physics::mob::Side::default(),
        buoyant: Default::default(),
        driven: None,
        wall_climb: m.wall_climb,
        hop: m.hop.as_ref().map(|h| valimc_core::physics::mob::Hop {
            jumping: h.jumping,
            wanted: v3(h.wanted),
            speed: h.speed,
            next_speed: h.next_speed,
            path_up: h.path_up,
            baby: h.baby,
            started: h.started,
            jumped: h.jumped,
            nav_speed: h.nav_speed,
        }),
        travel,
        fluid_pushed: m.fluid_pushed,
        impulse: m.impulse.iter().map(|&p| v3(p)).collect(),
        vertical_collision: m.vertical_collision,
        emits: m.emits,
        lava_walker: m.lava_walker,
        no_physics: false,
        launched: false,
        discard_friction: false,
        slow_down: 0.8,
        liquid_jump: 0.04_f32 as f64,
        wades: false,
        move_dist: m.move_dist as f32,
        next_step: m.next_step as f32,
        float: m.float.as_ref().map(|f| valimc_core::physics::mob::Float {
            wanted: f.wanted.map(v3),
            duration: f.duration,
            random: f.random as u64,
            speed: f.speed,
        }),
        cube: m
            .cube
            .map(|(bonus, lava)| valimc_core::physics::mob::CubeJump {
                bonus: bonus as f32,
                lava: lava.map(|l| l as f32),
            }),
    })
}

#[cfg(feature = "parity")]
pub(crate) fn mob_t(m: &valimc_core::physics::mob::Mob) -> MobT {
    use valimc_core::physics::mob::{Control, Travel};
    let a = &m.attributes;
    let control = match m.control {
        Control::Wait => (mob_atoms::wait(), None, 0.0),
        Control::MoveTo { target, speed } => (mob_atoms::move_to(), Some(t3(target)), speed),
        Control::Jumping { speed } => (mob_atoms::jumping(), None, speed),
        Control::Set { speed, lift } => (
            if lift {
                mob_atoms::set_lift()
            } else {
                mob_atoms::set()
            },
            None,
            speed,
        ),
        Control::Strafe {
            forward,
            right,
            speed,
        } => (
            mob_atoms::strafe(),
            Some((forward as f64, right as f64, 0.0)),
            speed,
        ),
        Control::Hold => (mob_atoms::hold(), None, 0.0),
    };
    let travel = match m.travel {
        Travel::Ground => (mob_atoms::ground(), false),
        Travel::Fish { sink } => (mob_atoms::fish(), sink),
        Travel::Guardian { sink } => (mob_atoms::guardian(), sink),
        Travel::Squid => (mob_atoms::squid(), false),
        Travel::Flying | Travel::Soaring { .. } => (mob_atoms::flying(), false),
        Travel::Flyer => (mob_atoms::flyer(), false),
        Travel::Hovering => (mob_atoms::hovering(), false),
        Travel::Dolphin { sink } => (mob_atoms::dolphin(), sink),
    };
    MobT {
        position: t3(m.position),
        yaw: m.yaw as f64,
        head_yaw: m.head_yaw as f64,
        velocity: t3(m.velocity),
        on_ground: m.on_ground,
        horizontal_collision: m.horizontal_collision,
        fall_distance: m.fall_distance,
        no_jump_delay: m.no_jump_delay,
        stuck_multiplier: t3(m.stuck_multiplier),
        strafe: m.strafe as f64,
        up: m.up as f64,
        forward: m.forward as f64,
        speed: m.speed as f64,
        control,
        set_inputs: (
            m.set_inputs[0].map(|v| v as f64),
            m.set_inputs[1].map(|v| v as f64),
            m.set_inputs[2].map(|v| v as f64),
        ),
        pre_move: m.pre_move.map(|[yaw, speed]| (yaw as f64, speed as f64)),
        step_gap: m.step_gap.map(|g| g as f64),
        size: (m.size.width, m.size.height, m.size.eye),
        attributes: (
            a.movement_speed,
            a.jump_strength,
            a.gravity,
            a.step_height,
            a.water_efficiency,
            a.friction_modifier,
            a.air_drag_modifier,
        ),
        no_gravity: m.no_gravity,
        slow_falling: m.slow_falling,
        levitation: m.levitation,
        jump_boost: m.jump_boost,
        alive: m.alive,
        jump: m.jump,
        fall_scale: m.fall_scale,
        rise: m.rise,
        powder_snow_walkable: m.powder_snow_walkable,
        was_powder_snow: m.was_powder_snow,
        fixed: m.fixed,
        pushable: m.pushable,
        pushes: m.pushes,
        wall_climb: m.wall_climb,
        hop: m.hop.map(|h| HopT {
            jumping: h.jumping,
            wanted: t3(h.wanted),
            speed: h.speed,
            next_speed: h.next_speed,
            path_up: h.path_up,
            baby: h.baby,
            started: h.started,
            jumped: h.jumped,
            nav_speed: h.nav_speed,
        }),
        travel,
        fluid_pushed: m.fluid_pushed,
        impulse: m.impulse.iter().map(|&p| t3(p)).collect(),
        vertical_collision: m.vertical_collision,
        emits: m.emits,
        lava_walker: m.lava_walker,
        move_dist: m.move_dist as f64,
        next_step: m.next_step as f64,
        float: m.float.map(|f| FloatT {
            wanted: f.wanted.map(t3),
            duration: f.duration,
            random: f.random as i64,
            speed: f.speed,
        }),
        cube: m.cube.map(|c| (c.bonus as f64, c.lava.map(|l| l as f64))),
    }
}

/// A shared snapshot a kernel resource holds for its whole tick.
#[derive(Clone)]
pub(crate) struct SnapshotArc(pub(crate) rustler::ResourceArc<Snapshot>);

impl SnapshotArc {
    /// Whether both hold the same publication.
    pub(crate) fn same(&self, other: &rustler::ResourceArc<Snapshot>) -> bool {
        std::ptr::eq::<Snapshot>(&*self.0, &**other)
    }
}

impl std::ops::Deref for SnapshotArc {
    type Target = valimc_core::snapshot::ChunkSnapshot;
    fn deref(&self) -> &Self::Target {
        &self.0.0
    }
}

/// `view` with its snapshots held, not borrowed (a resource's).
pub(crate) fn owned_view(term: Term, facts: &Facts, region: &Aabb) -> NifResult<View<SnapshotArc>> {
    let tuple = rustler::types::tuple::get_tuple(term)?;
    let tag: Atom = tuple.first().ok_or(invalid())?.decode()?;
    if tag != atoms::rows() {
        return match view(term, facts, region)? {
            View::States(states) => Ok(View::States(states)),
            View::Scene(scene) => Ok(View::Scene(scene)),
            View::Rows(_) => Err(invalid()),
        };
    }
    if tuple.len() != 3 {
        return Err(invalid());
    }
    let snapshots: Vec<rustler::ResourceArc<Snapshot>> = tuple[1].decode()?;
    let outside: u16 = tuple[2].decode()?;
    let lowest = ((region.min[1] - 2.0).floor() as i32 + 64).max(0) >> 4;
    let highest = ((region.max[1] + 2.0).floor() as i32 + 64).clamp(0, 383) >> 4;
    let mut rows = Rows::new(outside);
    for snapshot in snapshots {
        rows.insert(
            SnapshotArc(snapshot),
            lowest as usize..=highest as usize,
            facts,
        );
    }
    Ok(View::Rows(rows))
}

/// Mobs ticking one at a time over the kernel (VMC-043e), for the oracle
/// checks that drive it step by step: the view read once, the mobs' motion
/// and the push grid kept between the steps (`valimc_core::physics::mob::
/// Ticker`). A section's tick holds its ticker in Rust (`mob_tick`).
#[cfg(feature = "parity")]
pub struct MobTicker(std::sync::Mutex<Option<TickerState>>);

#[cfg(feature = "parity")]
pub(crate) struct TickerState {
    pub(crate) view: View<SnapshotArc>,
    pub(crate) border: Option<(f64, f64, f64, f64)>,
    pub(crate) players: Vec<valimc_core::physics::mob::Pusher>,
    pub(crate) ticker: valimc_core::physics::mob::Ticker,
}

#[cfg(feature = "parity")]
#[rustler::resource_impl]
impl rustler::Resource for MobTicker {}

#[cfg(feature = "parity")]
fn ticker_begin(
    view_term: Term,
    mobs: Vec<MobT>,
    players: Vec<(Vec3, BoxT)>,
    border: Option<(f64, f64, f64, f64)>,
    colliders: Vec<(usize, Option<BoxT>)>,
) -> NifResult<rustler::ResourceArc<MobTicker>> {
    let bodies = mobs.iter().map(mob).collect::<NifResult<Vec<_>>>()?;
    ticker_of(view_term, bodies, players, border, colliders)
}

/// A mob ticker over `view_term` for `bodies` in ticker order.
#[cfg(feature = "parity")]
pub(crate) fn ticker_of(
    view_term: Term,
    bodies: Vec<valimc_core::physics::mob::Mob>,
    players: Vec<(Vec3, BoxT)>,
    border: Option<(f64, f64, f64, f64)>,
    colliders: Vec<(usize, Option<BoxT>)>,
) -> NifResult<rustler::ResourceArc<MobTicker>> {
    let facts = facts()?;
    let region = union(
        &bodies
            .iter()
            .map(|m| {
                let p = m.position;
                let half = m.size.width / 2.0 + 2.0;
                Aabb::new(
                    [p[0] - half, p[1] - 2.0, p[2] - half],
                    [p[0] + half, p[1] + m.size.height + 2.0, p[2] + half],
                )
                .expand_towards(m.velocity)
            })
            .collect::<Vec<_>>(),
    )
    .ok_or(invalid())?;
    let view = owned_view(view_term, facts, &region)?;
    let players = players
        .into_iter()
        .map(|(f, b)| valimc_core::physics::mob::Pusher::new(v3(f), aabb(b)))
        .collect();
    let colliders = colliders
        .into_iter()
        .map(|(index, bbox)| (index, bbox.map(aabb)))
        .collect();
    Ok(rustler::ResourceArc::new(ticker_over(
        view, bodies, players, border, colliders,
    )?))
}

/// A mob ticker over a view already held (a native mob section's resident
/// one, VMC-081d) for `bodies` in ticker order.
#[cfg(feature = "parity")]
pub(crate) fn ticker_over(
    view: View<SnapshotArc>,
    bodies: Vec<valimc_core::physics::mob::Mob>,
    players: Vec<valimc_core::physics::mob::Pusher>,
    border: Option<(f64, f64, f64, f64)>,
    colliders: Vec<(usize, Option<Aabb>)>,
) -> NifResult<MobTicker> {
    let mut ticker = valimc_core::physics::mob::Ticker::new(bodies);
    for (index, bbox) in colliders {
        if index >= ticker.current.len() {
            return Err(invalid());
        }
        ticker.collider(index, ticker.current[index].position, bbox);
    }
    Ok(MobTicker(std::sync::Mutex::new(Some(TickerState {
        view,
        border,
        players,
        ticker,
    }))))
}

/// Begin an owner's mob tick over `view` (the cells around every mob),
/// `mobs` as they start it, the `players` that push them and the border.
#[cfg(feature = "parity")]
#[rustler::nif]
fn physics_mobs_begin(
    view_term: Term,
    mobs: Vec<MobT>,
    players: Vec<(Vec3, BoxT)>,
    border: Option<(f64, f64, f64, f64)>,
    colliders: Vec<(usize, Option<BoxT>)>,
) -> NifResult<rustler::ResourceArc<MobTicker>> {
    ticker_begin(view_term, mobs, players, border, colliders)
}

/// `physics_mobs_begin` for views past the normal scheduler's budget.
#[cfg(feature = "parity")]
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_mobs_begin_dirty(
    view_term: Term,
    mobs: Vec<MobT>,
    players: Vec<(Vec3, BoxT)>,
    border: Option<(f64, f64, f64, f64)>,
    colliders: Vec<(usize, Option<BoxT>)>,
) -> NifResult<rustler::ResourceArc<MobTicker>> {
    ticker_begin(view_term, mobs, players, border, colliders)
}

#[cfg(feature = "parity")]
pub(crate) fn ticked_t(t: &valimc_core::physics::mob::Ticked) -> TickedT {
    TickedT {
        mob: mob_t(&t.mob),
        water: t.water,
        lava: t.lava,
        eye_water: t.eye_water,
        eye_state: t.eye_state,
        pre_swim: t.pre_swim.map(|v| v as f64),
        step: t.step.is_some(),
        on_block: t.on_block.map(|(p, s)| ((p[0], p[1], p[2]), s)),
        landing: t.landing,
        landing_pos: t.landing_pos.map(|p| (p[0], p[1], p[2])),
        fire_contacts: crate::player::fires(&t.touched),
        climbing: t.climbing,
        powder_snow: t.powder_snow,
        depths: (t.depths.water, t.depths.lava),
        swim: t.swim.map(|v| v as f64),
        support: t.support,
    }
}

/// Mob `index`'s tick with `input` (its AI's): `{result, pushed}`, the
/// result `{:ok, ticked}` or `{:error, reason}` (it keeps its state) and
/// the mobs it pushed, `[{index, velocity}]`.
#[cfg(feature = "parity")]
#[rustler::nif]
fn physics_mobs_step<'a>(
    env: Env<'a>,
    resource: rustler::ResourceArc<MobTicker>,
    index: usize,
    input: MobT,
) -> NifResult<Term<'a>> {
    ticker_step(env, resource, index, input)
}

/// `physics_mobs_step` for a step past the normal scheduler's budget.
#[cfg(feature = "parity")]
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_mobs_step_dirty<'a>(
    env: Env<'a>,
    resource: rustler::ResourceArc<MobTicker>,
    index: usize,
    input: MobT,
) -> NifResult<Term<'a>> {
    ticker_step(env, resource, index, input)
}

#[cfg(feature = "parity")]
fn ticker_step<'a>(
    env: Env<'a>,
    resource: rustler::ResourceArc<MobTicker>,
    index: usize,
    input: MobT,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let input = mob(&input)?;
    let mut guard = resource.0.lock().map_err(|_| invalid())?;
    let state = guard.as_mut().ok_or(invalid())?;
    if index >= state.ticker.current.len() {
        return Err(invalid());
    }
    let TickerState {
        view,
        border,
        players,
        ticker,
    } = state;
    let world = valimc_core::physics::player::World {
        source: view,
        facts,
        border: crate::player::border(*border),
        entities: &[],
        fast_lava: false,
    };
    let (result, pushed) = ticker.step(&world, index, input, players);
    let result = match &result {
        Ok(t) => ok(env, ticked_t(t)),
        Err(f) => crate::player::fault(env, *f),
    };
    let pushed: Vec<(usize, Vec3)> = pushed.into_iter().map(|(j, v)| (j, t3(v))).collect();
    Ok((result, pushed).encode(env))
}

/// An external lid move interleaved with the owner's mob turns.
#[cfg(feature = "parity")]
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_mobs_displace<'a>(
    env: Env<'a>,
    resource: rustler::ResourceArc<MobTicker>,
    index: usize,
    input: MobT,
    delta: Vec3,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let input = mob(&input)?;
    if !valimc_core::physics::player::rules::bounded(v3(delta), 1.0) {
        return Err(invalid());
    }
    let mut guard = resource.0.lock().map_err(|_| invalid())?;
    let state = guard.as_mut().ok_or(invalid())?;
    if index >= state.ticker.current.len() {
        return Err(invalid());
    }
    let world = valimc_core::physics::player::World {
        source: &state.view,
        facts,
        border: crate::player::border(state.border),
        entities: &[],
        fast_lava: false,
    };
    Ok(
        match state.ticker.displace(&world, index, input, v3(delta)) {
            Ok(m) => ok(env, (t3(m.position), t3(m.velocity), m.on_ground)),
            Err(f) => crate::player::fault(env, f),
        },
    )
}

/// Pure observation of a goal's own move against this ticker's live colliders.
#[cfg(feature = "parity")]
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_mobs_goal_position<'a>(
    env: Env<'a>,
    resource: rustler::ResourceArc<MobTicker>,
    index: usize,
    input: MobT,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let input = mob(&input)?;
    let guard = resource.0.lock().map_err(|_| invalid())?;
    let state = guard.as_ref().ok_or(invalid())?;
    if index >= state.ticker.current.len() {
        return Err(invalid());
    }
    let world = valimc_core::physics::player::World {
        source: &state.view,
        facts,
        border: crate::player::border(state.border),
        entities: &[],
        fast_lava: false,
    };
    Ok(match state.ticker.goal_position(&world, index, &input) {
        Ok(at) => ok(env, t3(at)),
        Err(f) => crate::player::fault(env, f),
    })
}

/// A solid family's box and position as its owner just left them.
#[cfg(feature = "parity")]
#[rustler::nif]
fn physics_mobs_collider(
    resource: rustler::ResourceArc<MobTicker>,
    index: usize,
    position: Vec3,
    bbox: Option<BoxT>,
) -> NifResult<Atom> {
    let mut guard = resource.0.lock().map_err(|_| invalid())?;
    let state = guard.as_mut().ok_or(invalid())?;
    if index >= state.ticker.current.len() {
        return Err(invalid());
    }
    state.ticker.collider(index, v3(position), bbox.map(aabb));
    Ok(atoms::ok())
}

/// The tick's end: the players push, and every mob's motion for its next
/// tick, in order. The resource is spent.
#[cfg(feature = "parity")]
#[rustler::nif]
fn physics_mobs_finish(resource: rustler::ResourceArc<MobTicker>) -> NifResult<Vec<Vec3>> {
    let mut guard = resource.0.lock().map_err(|_| invalid())?;
    let state = guard.take().ok_or(invalid())?;
    Ok(state
        .ticker
        .finish(&state.players)
        .into_iter()
        .map(t3)
        .collect())
}

/// An explosion's reach (VMC-050a, `ServerExplosion.calculateExplodedPositions`):
/// `{:ok, {cells, unreadable}}` with the cells its rays reach (sorted, as
/// `{{x, y, z}, state}`, air included) and
/// whether a ray stopped at a cell the view cannot read. `seed` seeds the
/// `LegacyRandomSource` its rays draw from; the world spans `{min_y,
/// height}` cells. Always dirty: about 30,000 cell reads at radius 4.
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_explosion<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    center: Vec3,
    radius: f64,
    seed: i64,
    (min_y, height): (i32, i32),
    resist: (Atom, Vec<u16>),
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let c = v3(center);
    // A ray reaches at most radius × 1.3 / 0.225 steps of 0.3 blocks.
    let reach = radius * 1.3 / 0.225 * 0.3 + 2.0;
    let region = Aabb::new(
        [c[0] - reach, c[1] - reach, c[2] - reach],
        [c[0] + reach, c[1] + reach, c[2] + reach],
    );
    let view = view(view_term, facts, &region)?;
    let mut random = valimc_core::worldgen::random::Random::legacy(seed);
    let found = explosion::exploded(
        &view,
        facts,
        c,
        radius as f32,
        &mut random,
        explosion::Height { min_y, height },
        match &resist {
            (kind, states) if *kind == atoms::soft() => explosion::Resist::Soft(states),
            (kind, states) if *kind == atoms::only() => explosion::Resist::Only(states),
            (_, states) => explosion::Resist::Blocks(states),
        },
    );
    let cells: Vec<((i32, i32, i32), u16)> = found
        .cells
        .iter()
        .map(|(p, s)| ((p[0], p[1], p[2]), *s))
        .collect();
    Ok(ok(env, (cells, found.unreadable)))
}

/// How much of each body sees an explosion's centre
/// (`ServerExplosion.getSeenPercent`): `{:ok, [exposure]}` in body order.
#[rustler::nif]
fn physics_exposure<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    center: Vec3,
    bodies: Vec<BoxT>,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let c = v3(center);
    let boxes: Vec<Aabb> = bodies.into_iter().map(aabb).collect();
    let mut all = boxes.clone();
    all.push(Aabb::new(c, c));
    let Some(region) = union(&all) else {
        return Ok(ok(env, Vec::<f64>::new()));
    };
    let view = view(view_term, facts, &region)?;
    let seen: Vec<f64> = boxes
        .iter()
        .map(|b| explosion::seen(&view, facts, c, b) as f64)
        .collect();
    Ok(ok(env, seen))
}

/// `{position, velocity, {on_ground, no_gravity, wet}, stuck, fallen, kind}`, kind
/// `:tnt` or `:falling_block`.
type BlockBodyT<'a> = (
    Vec3,
    Vec3,
    (bool, bool, (bool, bool)),
    Option<Vec3>,
    f64,
    Atom,
);

mod kinds {
    rustler::atoms! { tnt, falling_block }
}

/// One tick for each primed TNT or falling block (VMC-050a): `{:ok,
/// results}` in input order, each `{:ok, position, velocity, {on_ground,
/// moved_y, fallen, fell, {wet, lava}}, stuck, met}`, `{:unreadable, pos}` or `:limit` (the body keeps its
/// state).
#[rustler::nif]
fn physics_block_bodies<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    bodies: Vec<BlockBodyT<'a>>,
    border: Option<(f64, f64, f64, f64)>,
    fast_lava: bool,
) -> NifResult<Term<'a>> {
    block_bodies_step(env, view_term, bodies, border, fast_lava)
}

/// `physics_block_bodies` for batches past the normal scheduler's budget.
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_block_bodies_dirty<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    bodies: Vec<BlockBodyT<'a>>,
    border: Option<(f64, f64, f64, f64)>,
    fast_lava: bool,
) -> NifResult<Term<'a>> {
    block_bodies_step(env, view_term, bodies, border, fast_lava)
}

fn block_bodies_step<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    bodies: Vec<BlockBodyT<'a>>,
    border: Option<(f64, f64, f64, f64)>,
    fast_lava: bool,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let mut inputs = Vec::with_capacity(bodies.len());
    for (p, v, (on_ground, no_gravity, (wet, lava)), slows, fall, kind) in bodies {
        let kind = if kind == kinds::tnt() {
            block_body::Kind::Tnt
        } else if kind == kinds::falling_block() {
            block_body::Kind::FallingBlock
        } else {
            return Err(rustler::Error::BadArg);
        };
        let body = block_body::BlockBody {
            position: v3(p),
            velocity: v3(v),
            on_ground,
            no_gravity,
            stuck: stuck(slows),
            fall,
            wet,
            lava,
        };
        inputs.push((body, kind));
    }
    let Some(region) = union(
        &inputs
            .iter()
            .map(|(b, _)| {
                let p = b.position;
                Aabb::new(
                    [p[0] - 1.5, p[1] - 2.0, p[2] - 1.5],
                    [p[0] + 1.5, p[1] + 3.0, p[2] + 1.5],
                )
                .expand_towards(b.velocity)
            })
            .collect::<Vec<_>>(),
    ) else {
        return Ok(ok(env, Vec::<Term>::new()));
    };
    let view = view(view_term, facts, &region)?;
    let border = border.map(|(min_x, min_z, max_x, max_z)| Border {
        min_x,
        min_z,
        max_x,
        max_z,
    });
    let results: Vec<Term> = inputs
        .iter()
        .map(|(b, kind)| {
            match block_body::step(&view, facts, b, *kind, border.as_ref(), fast_lava) {
                Ok(s) => (
                    atoms::ok(),
                    t3(s.body.position),
                    t3(s.body.velocity),
                    (
                        s.body.on_ground,
                        s.moved_y,
                        s.body.fall,
                        s.fell,
                        (s.body.wet, s.body.lava),
                    ),
                    stuck_t(s.body.stuck),
                    met_t(&s.met),
                )
                    .encode(env),
                Err(ItemFault::Limit) => atoms::limit().encode(env),
                Err(ItemFault::Unreadable(p)) => {
                    (atoms::unreadable(), (p[0], p[1], p[2])).encode(env)
                }
            }
        })
        .collect();
    Ok(ok(env, results))
}

/// A body moving pistons may push (VMC-048b): feet, `{half width, height}`,
/// velocity, `{on_ground, max_step, simulates, ignored}` and `{bounciness,
/// suppresses_bounce, living, gravity, air_drag}`.
type PushBodyT = (
    Vec3,
    (f64, f64),
    Vec3,
    (bool, f32, bool, bool),
    (f64, bool, bool, f64, f64),
);

fn push_body(input: PushBodyT) -> valimc_core::physics::piston::PushBody {
    let (
        p,
        (half_width, height),
        v,
        (on_ground, step, simulates, ignored),
        (bounciness, suppress_bounce, living, gravity, air_drag),
    ) = input;
    valimc_core::physics::piston::PushBody {
        position: v3(p),
        half_width,
        height,
        velocity: v3(v),
        on_ground,
        step,
        simulates,
        authoritative: simulates,
        ignored,
        bounciness,
        suppress_bounce,
        living,
        gravity,
        air_drag,
        pushed: false,
    }
}

/// Bounded external moves for non-ticking bodies and hosted players.
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_displace<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    input: PushBodyT,
    delta: Vec3,
    boxes: Vec<BoxT>,
    border: Option<(f64, f64, f64, f64)>,
    authoritative: bool,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let mut body = push_body(input);
    body.authoritative = authoritative;
    if boxes.len() > 256
        || !valimc_core::physics::player::rules::bounded(v3(delta), 1.0)
        || !valimc_core::physics::player::rules::bounded(body.position, 59_999_999.0)
        || !valimc_core::physics::player::rules::bounded(body.velocity, 64.0)
        || !body.half_width.is_finite()
        || !body.height.is_finite()
        || !(0.0..=16.0).contains(&body.half_width)
        || !(0.0..=32.0).contains(&body.height)
        || !body.step.is_finite()
        || !(0.0..=16.0).contains(&body.step)
    {
        return Err(invalid());
    }
    let region = body
        .aabb()
        .expand_towards(v3(delta))
        .inflate(2.0 + body.step as f64);
    let view = view(view_term, facts, &region)?;
    let boxes = boxes.into_iter().map(aabb).collect::<Vec<_>>();
    let world = valimc_core::physics::player::World {
        source: &view,
        facts,
        border: crate::player::border(border),
        entities: &boxes,
        fast_lava: false,
    };
    let ctx = valimc_core::physics::table::Context {
        entity: true,
        entity_present: true,
        bottom: body.aabb().min[1],
        ..Default::default()
    };
    Ok(
        match valimc_core::physics::piston::displace(&world, &mut body, v3(delta), ctx) {
            Ok(()) => ok(env, (t3(body.position), t3(body.velocity), body.on_ground)),
            Err(f) => unreadable(env, f),
        },
    )
}

/// A tick's moving-block pushes (VMC-048b) on `bodies` over a view:
/// `pushes` are `piston::Moving` records each followed by its new progress
/// (float bits), `states` the slime and honey block states. Each body
/// comes back as `{feet, velocity, on_ground, pushed}`.
#[rustler::nif]
fn physics_pistons<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    pushes: rustler::Binary<'a>,
    bodies: Vec<PushBodyT>,
    states: (u16, u16),
    border: Option<(f64, f64, f64, f64)>,
    authoritative: bool,
) -> NifResult<Term<'a>> {
    use valimc_core::physics::piston::{Push, PushBody, PushStates, World, push_all};
    let facts = facts()?;
    let packed = pushes.as_slice();
    let record = valimc_core::piston::PACKED;
    if !packed.len().is_multiple_of(record + 7) {
        return Err(invalid());
    }
    let mut list = Vec::new();
    for chunk in packed.chunks_exact(record + 7) {
        let (pos, moving) = valimc_core::piston::Moving::unpack(&chunk[..record])
            .and_then(|v| v.into_iter().next())
            .ok_or_else(invalid)?;
        let progress = f32::from_bits(u32::from_be_bytes(
            chunk[record..record + 4].try_into().unwrap(),
        ));
        list.push(Push {
            pos,
            moving,
            progress,
            state: u16::from_be_bytes([chunk[record + 4], chunk[record + 5]]),
            landed: chunk[record + 6] != 0,
        });
    }
    let mut bodies: Vec<PushBody> = bodies
        .into_iter()
        .map(|input| {
            let mut body = push_body(input);
            body.authoritative = authoritative && body.simulates;
            body
        })
        .collect();
    let mut areas: Vec<Aabb> = list
        .iter()
        .filter(|p| !p.landed)
        .map(|p| {
            let c = p.pos.map(|v| v as f64);
            Aabb::new(
                [c[0] - 3.0, c[1] - 3.0, c[2] - 3.0],
                [c[0] + 4.0, c[1] + 4.0, c[2] + 4.0],
            )
        })
        .collect();
    areas.extend(bodies.iter().map(|b| {
        let p = b.position;
        Aabb::new(
            [
                p[0] - b.half_width - 2.0,
                p[1] - 2.0,
                p[2] - b.half_width - 2.0,
            ],
            [
                p[0] + b.half_width + 2.0,
                p[1] + b.height + 2.0,
                p[2] + b.half_width + 2.0,
            ],
        )
    }));
    let Some(region) = union(&areas) else {
        return Ok(ok(env, Vec::<Term>::new()));
    };
    let view = view(view_term, facts, &region)?;
    let border = border.map(|(min_x, min_z, max_x, max_z)| Border {
        min_x,
        min_z,
        max_x,
        max_z,
    });
    let world = World {
        source: &view,
        facts,
        border: border.as_ref(),
        states: PushStates {
            slime: states.0,
            honey: states.1,
        },
    };
    push_all(&world, &list, &mut bodies);
    let out: Vec<Term> = bodies
        .iter()
        .map(|b| (t3(b.position), t3(b.velocity), b.on_ground, b.pushed).encode(env))
        .collect();
    Ok(ok(env, out))
}

/// The fluid a body touches: `{:ok, nil}` for a degenerate body, else
/// `{:ok, {water_depth, lava_depth, contacts}}` with contacts
/// `{{x, y, z}, kind, amount, height, source, falling, depth}`.
#[rustler::nif]
fn physics_fluids<'a>(env: Env<'a>, view_term: Term<'a>, body: BoxT) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let body = aabb(body);
    let view = view(view_term, facts, &body)?;
    Ok(match fluid::contacts(&view, facts, &body) {
        Ok(None) => ok(env, rustler::types::atom::nil()),
        Ok(Some(found)) => {
            let d = fluid::depths(&found);
            let contacts: Vec<Term> = found
                .iter()
                .map(|c| {
                    (
                        (c.position[0], c.position[1], c.position[2]),
                        kind(c.fluid.kind),
                        c.fluid.amount,
                        c.fluid.height as f64,
                        (c.fluid.source, c.fluid.falling),
                        c.depth,
                    )
                        .encode(env)
                })
                .collect();
            ok(env, (d.water, d.lava, contacts))
        }
        Err(u) => unreadable(env, u),
    })
}

fn kind(k: u8) -> Atom {
    match k {
        fluid_kind::WATER => atoms::water(),
        fluid_kind::LAVA => atoms::lava(),
        _ => rustler::types::atom::nil(),
    }
}

mod fluid_kind {
    pub use valimc_core::physics::facts::{LAVA, WATER};
}
