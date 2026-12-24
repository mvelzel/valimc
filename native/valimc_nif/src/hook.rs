//! A section's fishing hooks for Elixir (VMC-034q): one call casts one, one
//! ticks them all over the published rows (`valimc_core::physics::hook`).

use crate::physics::{aabb, atoms, facts, ok, t3, union, v3, view, BoxT, Vec3};
use crate::projectile::{encode_hit, TargetT};
use rustler::{Atom, Encoder, Env, NifMap, NifResult, Term};
use valimc_core::physics::border::Border;
use valimc_core::physics::hook::{self, Around, Cue, Hook, Owner, Particle, State, Stepped};
use valimc_core::physics::item::ItemFault;
use valimc_core::physics::passage::States;
use valimc_core::physics::projectile::Target;
use valimc_core::physics::Aabb;

mod names {
    rustler::atoms! { flying, hooked, bobbing, splash, bite, particles, bubble, fishing }
}

/// What a hook keeps between ticks.
#[derive(NifMap)]
struct HookT {
    position: Vec3,
    velocity: Vec3,
    yaw: f64,
    pitch: f64,
    age: u32,
    in_water: bool,
    on_ground: bool,
    left_owner: bool,
    stuck: Vec3,
    fall: f64,
    state: Atom,
    life: i32,
    nibble: i32,
    until_lured: i32,
    until_hooked: i32,
    fish_angle: f64,
    open_water: bool,
    out_of_water: i32,
    biting: bool,
    lure: i32,
    hooked: Option<i32>,
    deflected: Option<i32>,
    random: u64,
}

/// What its tick reads beside the blocks.
#[derive(NifMap)]
struct AroundT {
    /// Where its angler stands, and whether they still fish with it.
    owner: Option<(Vec3, bool)>,
    /// The targets it does not hit until it left them: its angler, and what
    /// they ride with whom.
    kin: Vec<i32>,
    /// The position and height of what it holds.
    held: Option<(Vec3, f64)>,
    rains: bool,
    sky: bool,
    shared: i64,
}

type Request<'a> = (
    Term<'a>,
    Vec<(HookT, AroundT)>,
    Vec<TargetT>,
    Vec<i32>,
    Option<BoundsT>,
    ((u16, u16, u16, u16, u16), u16, bool),
);
type BoundsT = (f64, f64, f64, f64);

fn hook(h: &HookT) -> NifResult<Hook> {
    Ok(Hook {
        position: v3(h.position),
        velocity: v3(h.velocity),
        yaw: h.yaw as f32,
        pitch: h.pitch as f32,
        age: h.age,
        in_water: h.in_water,
        on_ground: h.on_ground,
        left_owner: h.left_owner,
        stuck: v3(h.stuck),
        fall: h.fall,
        state: if h.state == names::flying() {
            State::Flying
        } else if h.state == names::hooked() {
            State::Hooked
        } else if h.state == names::bobbing() {
            State::Bobbing
        } else {
            return Err(rustler::Error::BadArg);
        },
        life: h.life,
        nibble: h.nibble,
        until_lured: h.until_lured,
        until_hooked: h.until_hooked,
        fish_angle: h.fish_angle as f32,
        open_water: h.open_water,
        out_of_water: h.out_of_water,
        biting: h.biting,
        lure: h.lure,
        hooked: h.hooked,
        deflected: h.deflected,
        random: h.random,
    })
}

fn hook_t(h: &Hook) -> HookT {
    HookT {
        position: t3(h.position),
        velocity: t3(h.velocity),
        yaw: h.yaw as f64,
        pitch: h.pitch as f64,
        age: h.age,
        in_water: h.in_water,
        on_ground: h.on_ground,
        left_owner: h.left_owner,
        stuck: t3(h.stuck),
        fall: h.fall,
        state: match h.state {
            State::Flying => names::flying(),
            State::Hooked => names::hooked(),
            State::Bobbing => names::bobbing(),
        },
        life: h.life,
        nibble: h.nibble,
        until_lured: h.until_lured,
        until_hooked: h.until_hooked,
        fish_angle: h.fish_angle as f64,
        open_water: h.open_water,
        out_of_water: h.out_of_water,
        biting: h.biting,
        lure: h.lure,
        hooked: h.hooked,
        deflected: h.deflected,
        random: h.random,
    }
}

fn cue<'a>(env: Env<'a>, cue: &Cue) -> Term<'a> {
    match *cue {
        Cue::Splash(volume, pitch) => (names::splash(), volume as f64, pitch as f64).encode(env),
        Cue::Bite(volume, pitch) => (names::bite(), volume as f64, pitch as f64).encode(env),
        Cue::Particles(kind, at, count, spread, speed) => {
            let kind = match kind {
                Particle::Bubble => names::bubble(),
                Particle::Fishing => names::fishing(),
                Particle::Splash => names::splash(),
            };
            (names::particles(), kind, t3(at), count, t3(spread), speed).encode(env)
        }
    }
}

fn stepped<'a>(env: Env<'a>, s: &Stepped) -> Term<'a> {
    let bubbles: Vec<_> = s.bubbles.iter().map(|p| (p[0], p[1], p[2])).collect();
    let cues: Vec<Term> = s.cues.iter().map(|c| cue(env, c)).collect();
    (
        atoms::ok(),
        hook_t(&s.hook),
        (
            s.gone,
            encode_hit(env, &s.hit),
            s.deflected,
            cues,
            s.fell,
            s.lava,
            bubbles,
        ),
    )
        .encode(env)
}

/// The hook an angler casts: `feet`, the height of the eyes, `{yaw, pitch}`,
/// the lure's ticks and the state of the hook's random.
#[rustler::nif]
fn physics_hook_cast(feet: Vec3, eye: f64, look: (f64, f64), lure: i32, random: u64) -> HookT {
    let cast = hook::cast(v3(feet), eye, look.0 as f32, look.1 as f32, lure, random);
    hook_t(&cast)
}

/// One tick of each hook: `{:ok, results}` in order, each `{:ok, hook,
/// {gone, hit, deflected, cues, fell, lava, bubbles}}`, `{:unreadable, position}` or
/// `:limit` (it keeps its state).
#[rustler::nif]
fn physics_hooks<'a>(env: Env<'a>, request: Request<'a>) -> NifResult<Term<'a>> {
    run(env, request)
}

/// `physics_hooks` for batches past the normal scheduler's budget.
#[rustler::nif(schedule = "DirtyCpu")]
fn physics_hooks_dirty<'a>(env: Env<'a>, request: Request<'a>) -> NifResult<Term<'a>> {
    run(env, request)
}

fn run<'a>(env: Env<'a>, request: Request<'a>) -> NifResult<Term<'a>> {
    let (view_term, given, targets, deflecting, border, (states, water, fast_lava)) = request;
    let facts = facts()?;
    let hooks = given
        .iter()
        .map(|(h, _)| hook(h))
        .collect::<NifResult<Vec<_>>>()?;
    let Some(region) = union(&hooks.iter().map(hook::reach).collect::<Vec<_>>()) else {
        return Ok(ok(env, Vec::<Term>::new()));
    };
    let view = view(view_term, facts, &region)?;
    let border = border.map(|(min_x, min_z, max_x, max_z)| Border {
        min_x,
        min_z,
        max_x,
        max_z,
    });
    let world = hook::World {
        source: &view,
        facts,
        border: border.as_ref(),
        states: &States {
            rising: states.0,
            dragging: states.1,
            honey: states.2,
            slime: states.3,
            lily_pad: states.4,
        },
        water,
        fast_lava,
    };
    let targets: Vec<(i32, Vec3, BoxT)> = targets;
    let all: Vec<(i32, [f64; 3], Aabb)> = targets
        .into_iter()
        .map(|(id, p, b)| (id, v3(p), aabb(b)))
        .collect();
    let results: Vec<Term> = hooks
        .iter()
        .zip(&given)
        .map(|(hook, (_, around))| {
            let near: Vec<Target> = all
                .iter()
                .map(|&(id, position, bbox)| Target {
                    id,
                    position,
                    bbox,
                    owner: around.kin.contains(&id),
                })
                .collect();
            let around = Around {
                owner: around.owner.map(|(at, fishes)| Owner {
                    position: v3(at),
                    fishes,
                }),
                targets: &near,
                deflecting: &deflecting,
                hooked: around.held.map(|(at, height)| (v3(at), height as f32)),
                rains: around.rains,
                sky: around.sky,
                shared: around.shared,
            };
            match hook::step(&world, hook, &around) {
                Ok(s) => stepped(env, &s),
                Err(ItemFault::Unreadable(p)) => {
                    (atoms::unreadable(), (p[0], p[1], p[2])).encode(env)
                }
                Err(_) => atoms::limit().encode(env),
            }
        })
        .collect();
    Ok(ok(env, results))
}
