//! A section's boats for Elixir (VMC-046a1): one call ticks them all over the
//! published rows around them (`valimc_core::physics::boat`).

use crate::physics::{aabb, facts, t3, v3, view, BoxT, Vec3};
use crate::player::{fires, path, FiresT, PathT};
use rustler::{Atom, Encoder, Env, NifMap, NifResult, Term};
use valimc_core::physics::boat::{self, Boat, Near, Status};
use valimc_core::physics::border::Border;
use valimc_core::physics::item::ItemFault;
use valimc_core::physics::lead::End;
use valimc_core::physics::player::pose::Dimensions;
use valimc_core::physics::Aabb;

mod atoms {
    rustler::atoms! {
        ok, unreadable, limit, nil,
        in_water, under_water, under_flowing_water, on_land, in_air,
    }
}

#[derive(NifMap)]
struct BoatT {
    position: Vec3,
    velocity: Vec3,
    yaw: f64,
    on_ground: bool,
    no_gravity: bool,
    /// Width, height and eye height.
    size: Vec3,
    status: Atom,
    sunk: u32,
    spin: f64,
    land_friction: f64,
    last_yd: f64,
    bubble_time: i32,
    above_bubbles: bool,
    bubbles_drag: bool,
    stuck: Vec3,
    fall: f64,
    wet: bool,
    occupied: bool,
    driven: bool,
    moves: Vec<PathT>,
    seats: usize,
    lead: Option<LeadT>,
}

/// `{holder, quad, momentum, movement}`, the holder `{position, {width,
/// height}, yaw, movement}`.
type LeadT = (EndT, bool, f64, Option<Vec3>);
pub type EndT = (Vec3, (f64, f64), f64, Vec3);

#[derive(NifMap)]
struct NearT {
    position: Vec3,
    r#box: BoxT,
    vehicle: bool,
    boards: bool,
    rides: Option<usize>,
    boat: bool,
}

#[derive(NifMap)]
struct OutcomeT {
    ejects: bool,
    column: Option<bool>,
    eye_water: bool,
    lava: bool,
    splash: Option<Vec3>,
    slid: bool,
    pads: Vec<(i32, i32, i32)>,
    touched: Vec<FiresT>,
    pushed: Vec<(usize, Vec3)>,
    boarded: Vec<usize>,
    snapped: bool,
}

fn status(s: Atom) -> NifResult<Option<Status>> {
    Ok(if s == atoms::nil() {
        None
    } else if s == atoms::in_water() {
        Some(Status::InWater)
    } else if s == atoms::under_water() {
        Some(Status::UnderWater)
    } else if s == atoms::under_flowing_water() {
        Some(Status::UnderFlowingWater)
    } else if s == atoms::on_land() {
        Some(Status::OnLand)
    } else if s == atoms::in_air() {
        Some(Status::InAir)
    } else {
        return Err(rustler::Error::BadArg);
    })
}

fn status_t(s: Option<Status>) -> Atom {
    match s {
        None => atoms::nil(),
        Some(Status::InWater) => atoms::in_water(),
        Some(Status::UnderWater) => atoms::under_water(),
        Some(Status::UnderFlowingWater) => atoms::under_flowing_water(),
        Some(Status::OnLand) => atoms::on_land(),
        Some(Status::InAir) => atoms::in_air(),
    }
}

fn boat(b: &BoatT) -> NifResult<Boat> {
    Ok(Boat {
        position: v3(b.position),
        velocity: v3(b.velocity),
        yaw: b.yaw as f32,
        on_ground: b.on_ground,
        no_gravity: b.no_gravity,
        size: Dimensions {
            width: b.size.0,
            height: b.size.1,
            eye: b.size.2,
        },
        status: status(b.status)?,
        sunk: b.sunk,
        spin: b.spin as f32,
        land_friction: b.land_friction as f32,
        last_yd: b.last_yd,
        bubble_time: b.bubble_time,
        above_bubbles: b.above_bubbles,
        bubbles_drag: b.bubbles_drag,
        stuck: v3(b.stuck),
        fall: b.fall,
        wet: b.wet,
        occupied: b.occupied,
        driven: b.driven,
        moves: b.moves.iter().map(path).collect(),
        seats: b.seats,
        lead: b.lead.map(lead),
    })
}

fn boat_t(b: &Boat) -> BoatT {
    BoatT {
        position: t3(b.position),
        velocity: t3(b.velocity),
        yaw: b.yaw as f64,
        on_ground: b.on_ground,
        no_gravity: b.no_gravity,
        size: (b.size.width, b.size.height, b.size.eye),
        status: status_t(b.status),
        sunk: b.sunk,
        spin: b.spin as f64,
        land_friction: b.land_friction as f64,
        last_yd: b.last_yd,
        bubble_time: b.bubble_time,
        above_bubbles: b.above_bubbles,
        bubbles_drag: b.bubbles_drag,
        stuck: t3(b.stuck),
        fall: b.fall,
        wet: b.wet,
        occupied: b.occupied,
        driven: b.driven,
        moves: Vec::new(),
        seats: b.seats,
        lead: b.lead.map(lead_t),
    }
}

fn lead((holder, quad, momentum, movement): LeadT) -> boat::Lead {
    boat::Lead {
        holder: end(holder),
        quad,
        momentum,
        movement: movement.map(v3),
    }
}

fn lead_t(l: boat::Lead) -> LeadT {
    let e = l.holder;
    let end = (t3(e.position), (e.width, e.height), e.yaw, t3(e.movement));
    (end, l.quad, l.momentum, l.movement.map(t3))
}

/// A lead's end for Elixir's `{position, {width, height}, yaw, movement}`.
pub fn end((position, (width, height), yaw, movement): EndT) -> End {
    End {
        position: v3(position),
        width,
        height,
        yaw,
        movement: v3(movement),
    }
}

type Request<'a> = (
    Term<'a>,
    Vec<BoatT>,
    Vec<NearT>,
    Option<(f64, f64, f64, f64)>,
    u16,
    bool,
);

/// One tick of each boat `{view, boats, near, border, lily_pad, fast_lava}`:
/// `{:ok, results}` in input order, each `{:ok, boat, outcome}`,
/// `{:unreadable, pos}` or `:limit` (the boat keeps its state).
#[rustler::nif]
fn physics_boats<'a>(env: Env<'a>, request: Request<'a>) -> NifResult<Term<'a>> {
    step(env, request)
}

/// `physics_boats` for batches past the normal scheduler's budget.
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_boats_dirty<'a>(env: Env<'a>, request: Request<'a>) -> NifResult<Term<'a>> {
    step(env, request)
}

fn step<'a>(env: Env<'a>, request: Request<'a>) -> NifResult<Term<'a>> {
    let (view_term, boats, near, border, lily_pad, fast_lava) = request;
    let facts = facts()?;
    let mut boats = boats.iter().map(boat).collect::<NifResult<Vec<_>>>()?;
    let near: Vec<Near> = near
        .iter()
        .map(|n| Near {
            position: v3(n.position),
            bbox: aabb(n.r#box),
            vehicle: n.vehicle,
            boards: n.boards,
            rides: n.rides,
            boat: n.boat,
        })
        .collect();
    let reach: Vec<Aabb> = boats.iter().map(boat::reach).collect();
    let Some(region) = crate::physics::union(&reach) else {
        return Ok((atoms::ok(), Vec::<Term>::new()).encode(env));
    };
    let view = view(view_term, facts, &region)?;
    let border = border.map(|(min_x, min_z, max_x, max_z)| Border {
        min_x,
        min_z,
        max_x,
        max_z,
    });
    let world = boat::World {
        source: &view,
        facts,
        border: border.as_ref(),
        lily_pad,
        fast_lava,
    };
    let results = boat::tick_all(&world, &mut boats, &near);
    let results: Vec<Term> = results
        .into_iter()
        .zip(&boats)
        .map(|(result, boat)| match result {
            Ok(o) => (
                atoms::ok(),
                boat_t(boat),
                OutcomeT {
                    ejects: o.ejects,
                    column: o.bubbles,
                    eye_water: o.eye_water,
                    lava: o.lava,
                    splash: o.splash.map(t3),
                    slid: o.slid,
                    pads: o.pads.iter().map(|p| (p[0], p[1], p[2])).collect(),
                    touched: o.touched.iter().map(fires).collect(),
                    pushed: o.pushed.iter().map(|&(i, p)| (i, t3(p))).collect(),
                    boarded: o.boarded,
                    snapped: o.snapped,
                },
            )
                .encode(env),
            Err(ItemFault::Limit) => atoms::limit().encode(env),
            Err(ItemFault::Unreadable(p)) => (atoms::unreadable(), (p[0], p[1], p[2])).encode(env),
        })
        .collect();
    Ok((atoms::ok(), results).encode(env))
}
