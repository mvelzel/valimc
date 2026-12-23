//! A section's minecarts for Elixir (VMC-046b2): one call ticks them all over
//! the published rows around them (`valimc_core::physics::cart`).

use crate::physics::{aabb, facts, t3, v3, view, BoxT, Vec3};
use crate::player::{fires, FiresT};
use crate::rules::BlockRules;
use rustler::{Atom, Encoder, Env, NifMap, NifResult, ResourceArc, Term};
use valimc_core::physics::border::Border;
use valimc_core::physics::cart::{self, Cart, Kind, Near};
use valimc_core::physics::item::ItemFault;
use valimc_core::physics::passage::States;
use valimc_core::physics::player::pose::Dimensions;
use valimc_core::physics::Aabb;

mod atoms {
    rustler::atoms! { ok, unreadable, limit, rideable, container, furnace, other }
}

#[derive(NifMap)]
struct CartT {
    position: Vec3,
    velocity: Vec3,
    yaw: f64,
    flipped: bool,
    on_ground: bool,
    no_gravity: bool,
    /// Width, height and eye height.
    size: Vec3,
    stuck: Vec3,
    fall: f64,
    wet: bool,
    first: bool,
    kind: Atom,
    guest: bool,
    /// A container's comparator signal, none before its loot is rolled.
    signal: Option<i32>,
    /// A furnace's push.
    push: Option<Vec3>,
    occupied: bool,
    intent: Option<Vec3>,
}

#[derive(NifMap)]
struct NearT {
    position: Vec3,
    r#box: BoxT,
    vehicle: bool,
    boards: bool,
    rides: Option<usize>,
    living: bool,
    boat: bool,
}

#[derive(NifMap)]
struct OutcomeT {
    on_rail: bool,
    activated: Option<bool>,
    hit: bool,
    speed: Vec3,
    fell: Option<(u16, f64)>,
    lava: bool,
    slid: bool,
    splash: Option<Vec3>,
    touched: Vec<FiresT>,
    pushed: Vec<(usize, Vec3)>,
    boarded: Vec<usize>,
}

fn cart(c: &CartT) -> NifResult<Cart> {
    let kind = if c.kind == atoms::rideable() {
        Kind::Rideable
    } else if c.kind == atoms::container() {
        Kind::Container(c.signal)
    } else if c.kind == atoms::furnace() {
        Kind::Furnace(c.push.map_or([0.0; 3], v3))
    } else if c.kind == atoms::other() {
        Kind::Other
    } else {
        return Err(rustler::Error::BadArg);
    };
    Ok(Cart {
        position: v3(c.position),
        velocity: v3(c.velocity),
        yaw: c.yaw as f32,
        flipped: c.flipped,
        on_ground: c.on_ground,
        no_gravity: c.no_gravity,
        size: Dimensions {
            width: c.size.0,
            height: c.size.1,
            eye: c.size.2,
        },
        stuck: v3(c.stuck),
        fall: c.fall,
        wet: c.wet,
        first: c.first,
        kind,
        guest: c.guest,
        occupied: c.occupied,
        intent: c.intent.map(v3),
    })
}

fn cart_t(c: &Cart, given: &CartT) -> CartT {
    CartT {
        position: t3(c.position),
        velocity: t3(c.velocity),
        yaw: c.yaw as f64,
        flipped: c.flipped,
        on_ground: c.on_ground,
        no_gravity: c.no_gravity,
        size: given.size,
        stuck: t3(c.stuck),
        fall: c.fall,
        wet: c.wet,
        first: c.first,
        kind: given.kind,
        guest: given.guest,
        signal: given.signal,
        push: match c.kind {
            Kind::Furnace(push) => Some(t3(push)),
            _ => None,
        },
        occupied: c.occupied,
        intent: given.intent,
    }
}

type Request<'a> = (
    Term<'a>,
    Vec<CartT>,
    Vec<NearT>,
    Option<(f64, f64, f64, f64)>,
    (u16, u16, u16, u16, u16),
    bool,
);

/// One tick of each minecart `{view, carts, near, border, states, fast_lava}`
/// with the rails of `rules`: `{:ok, results}` in input order, each `{:ok,
/// cart, outcome}`, `{:unreadable, pos}` or `:limit` (it keeps its state).
#[rustler::nif]
fn physics_carts<'a>(
    env: Env<'a>,
    rules: ResourceArc<BlockRules>,
    request: Request<'a>,
) -> NifResult<Term<'a>> {
    step(env, &rules, request)
}

/// `physics_carts` for batches past the normal scheduler's budget.
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_carts_dirty<'a>(
    env: Env<'a>,
    rules: ResourceArc<BlockRules>,
    request: Request<'a>,
) -> NifResult<Term<'a>> {
    step(env, &rules, request)
}

fn step<'a>(env: Env<'a>, rules: &BlockRules, request: Request<'a>) -> NifResult<Term<'a>> {
    let (view_term, given, near, border, states, fast_lava) = request;
    let facts = facts()?;
    let mut carts = given.iter().map(cart).collect::<NifResult<Vec<_>>>()?;
    let near: Vec<Near> = near
        .iter()
        .map(|n| Near {
            position: v3(n.position),
            bbox: aabb(n.r#box),
            vehicle: n.vehicle,
            boards: n.boards,
            rides: n.rides,
            living: n.living,
            boat: n.boat,
        })
        .collect();
    let reach: Vec<Aabb> = carts.iter().map(cart::reach).collect();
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
    let world = cart::World {
        source: &view,
        facts,
        rails: rules.tracks()?,
        border: border.as_ref(),
        states: &States {
            rising: states.0,
            dragging: states.1,
            honey: states.2,
            slime: states.3,
            lily_pad: states.4,
        },
        fast_lava,
    };
    let results = cart::tick_all(&world, &mut carts, &near);
    let results: Vec<Term> = results
        .into_iter()
        .zip(carts.iter().zip(&given))
        .map(|(result, (cart, given))| match result {
            Ok(o) => (
                atoms::ok(),
                cart_t(cart, given),
                OutcomeT {
                    on_rail: o.on_rail,
                    activated: o.activated,
                    hit: o.hit,
                    speed: t3(o.speed),
                    fell: o.fell,
                    lava: o.lava,
                    slid: o.slid,
                    splash: o.splash.map(t3),
                    touched: o.touched.iter().map(fires).collect(),
                    pushed: o.pushed.iter().map(|&(i, p)| (i, t3(p))).collect(),
                    boarded: o.boarded,
                },
            )
                .encode(env),
            Err(ItemFault::Limit) | Err(ItemFault::Inside) => atoms::limit().encode(env),
            Err(ItemFault::Unreadable(p)) => (atoms::unreadable(), (p[0], p[1], p[2])).encode(env),
        })
        .collect();
    Ok((atoms::ok(), results).encode(env))
}
