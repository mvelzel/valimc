//! The player's travel rules for Elixir (VMC-077l2): one call validates a
//! move packet and one samples a resting player, each over the published
//! rows of the chunks around the player (as `physics` takes views). A player
//! is a map of its position, look, pose id, `Valimc.PlayerMotion` (paths as
//! `{from, to, axis}` tuples), input flags, mode and travel effects; results
//! are maps the connection applies.

use crate::physics::{BoxT, Vec3, aabb, facts, t3, v3, view};
use rustler::{Atom, Encoder, Env, NifMap, NifResult, NifUntaggedEnum, ResourceArc, Term};
use std::borrow::Cow;
use valimc_core::physics::Aabb;
use valimc_core::physics::border::Border;
use valimc_core::physics::facts::Facts;
use valimc_core::physics::mob::Attributes;
use valimc_core::physics::player::contacts::{Contact, Source, Touched};
use valimc_core::physics::player::frame::{self, Moved, Rested};
use valimc_core::physics::player::kinetics::Kinetics;
use valimc_core::physics::player::paths::Path;
use valimc_core::physics::player::pose::{self, Dimensions};
use valimc_core::physics::player::rules::Way;
use valimc_core::physics::player::{Fault, Mode, Motion, Player, World};
use valimc_core::physics::stride::Stride;

mod atoms {
    rustler::atoms! {
        ok, error, unreadable, survival, creative, adventure, spectator,
        fire, soul_fire, powder_snow, cauldron, lava, water,
        hot_floor, campfire, cactus, sweet_berry_bush, wither_rose, eyeblossom,
        swim_one_cm, walk_under_water_one_cm, walk_on_water_one_cm, climb_one_cm,
        sprint_one_cm, crouch_one_cm, walk_one_cm, aviate_one_cm, fly_one_cm,
    }
}

pub(crate) type PathT = (Vec3, Vec3, Option<Vec3>);

#[derive(NifMap)]
pub(crate) struct MotionT {
    fall_distance: f64,
    velocity: Vec3,
    physical_ground: bool,
    settled: bool,
    swimming: bool,
    paths: Vec<PathT>,
    stuck_multiplier: Vec3,
    known_movement: Vec3,
    on_ground: bool,
    horizontal_collision: bool,
    received: bool,
    stride: StrideT,
    wet: Option<bool>,
}

/// The distance walked and the next step's, `onGround` and what holds it up.
type StrideT = (f64, f64, bool, Option<(i32, i32, i32)>);

/// What of a player's attributes its travel reads (`Valimc.Player.Kinetics.attributes/1`).
#[derive(NifMap)]
pub(crate) struct AttributesT {
    jump_strength: f64,
    gravity: f64,
    step_height: f64,
    water_efficiency: f64,
    friction_modifier: f64,
    air_drag_modifier: f64,
    bounciness: f64,
    movement_efficiency: f64,
}

#[derive(NifMap)]
pub(crate) struct PlayerT {
    position: Vec3,
    yaw: f64,
    pitch: f64,
    pose: u8,
    pub scale: f64,
    motion: MotionT,
    shift: bool,
    sprint: bool,
    loaded: bool,
    jump: bool,
    sneak: bool,
    flying: bool,
    mode: Atom,
    invulnerable: bool,
    jump_boost: i32,
    slow_falling: bool,
    levitation: Option<i32>,
    dolphins_grace: bool,
    weaving: bool,
    attributes: AttributesT,
    gliding: bool,
    glider: bool,
    rockets: u32,
    pub fast_lava: bool,
}

pub(crate) fn path(p: &PathT) -> Path {
    Path {
        from: v3(p.0),
        to: v3(p.1),
        axis: p.2.map(v3),
    }
}

pub(crate) fn path_t(p: &Path) -> PathT {
    (t3(p.from), t3(p.to), p.axis.map(t3))
}

pub(crate) fn motion(m: &MotionT) -> Motion {
    Motion {
        fall_distance: m.fall_distance,
        velocity: v3(m.velocity),
        physical_ground: m.physical_ground,
        settled: m.settled,
        swimming: m.swimming,
        paths: m.paths.iter().map(path).collect(),
        stuck_multiplier: v3(m.stuck_multiplier),
        known_movement: v3(m.known_movement),
        on_ground: m.on_ground,
        horizontal_collision: m.horizontal_collision,
        received: m.received,
        stride: Stride {
            walked: m.stride.0 as f32,
            next: m.stride.1 as f32,
            ground: m.stride.2,
            support: m.stride.3.map(|(x, y, z)| [x, y, z]),
        },
        wet: m.wet,
    }
}

pub(crate) fn motion_t(m: &Motion) -> MotionT {
    MotionT {
        fall_distance: m.fall_distance,
        velocity: t3(m.velocity),
        physical_ground: m.physical_ground,
        settled: m.settled,
        swimming: m.swimming,
        paths: m.paths.iter().map(path_t).collect(),
        stuck_multiplier: t3(m.stuck_multiplier),
        known_movement: t3(m.known_movement),
        on_ground: m.on_ground,
        horizontal_collision: m.horizontal_collision,
        received: m.received,
        stride: (
            m.stride.walked as f64,
            m.stride.next as f64,
            m.stride.ground,
            m.stride.support.map(|p| (p[0], p[1], p[2])),
        ),
        wet: m.wet,
    }
}

/// The rockets that push one glider in a tick, at most (past a few they
/// change its velocity no more).
const MAX_ROCKETS: u32 = 64;

fn attributes(a: &AttributesT) -> Attributes {
    Attributes {
        jump_strength: a.jump_strength,
        gravity: a.gravity,
        step_height: a.step_height,
        water_efficiency: a.water_efficiency,
        friction_modifier: a.friction_modifier,
        air_drag_modifier: a.air_drag_modifier,
        bounciness: a.bounciness,
        movement_efficiency: a.movement_efficiency,
        ..Attributes::default()
    }
}

pub(crate) fn player(p: &PlayerT) -> NifResult<Player> {
    let mode = if p.mode == atoms::survival() {
        Mode::Survival
    } else if p.mode == atoms::creative() {
        Mode::Creative
    } else if p.mode == atoms::adventure() {
        Mode::Adventure
    } else if p.mode == atoms::spectator() {
        Mode::Spectator
    } else {
        return Err(rustler::Error::BadArg);
    };
    Ok(Player {
        position: v3(p.position),
        yaw: p.yaw,
        pitch: p.pitch,
        pose: p.pose,
        motion: motion(&p.motion),
        shift: p.shift,
        sprint: p.sprint,
        loaded: p.loaded,
        jump_pressed: p.jump,
        shift_pressed: p.sneak,
        flying: p.flying,
        mode,
        invulnerable: p.invulnerable,
        jump_boost: p.jump_boost,
        slow_falling: p.slow_falling,
        levitation: p.levitation,
        dolphins_grace: p.dolphins_grace,
        weaving: p.weaving,
        attributes: attributes(&p.attributes),
        gliding: p.gliding,
        glider: p.glider,
        rockets: p.rockets.min(MAX_ROCKETS),
    })
}

#[derive(NifMap)]
pub(crate) struct FiresT {
    immediate: Vec<(Atom, f64)>,
    steps: Vec<Vec<ContactT>>,
    active: bool,
}

/// A contact's name, with its cell where a burning body changes the block.
#[derive(NifUntaggedEnum)]
pub(crate) enum ContactT {
    Plain(Atom),
    At((Atom, (i32, i32, i32))),
}

pub(crate) fn contact(c: Contact) -> ContactT {
    let at = |name, [x, y, z]: [i32; 3]| ContactT::At((name, (x, y, z)));
    match c {
        Contact::Fire => ContactT::Plain(atoms::fire()),
        Contact::SoulFire => ContactT::Plain(atoms::soul_fire()),
        Contact::PowderSnow(cell) => at(atoms::powder_snow(), cell),
        Contact::Cauldron(cell) => at(atoms::cauldron(), cell),
        Contact::Lava => ContactT::Plain(atoms::lava()),
        Contact::Water => ContactT::Plain(atoms::water()),
    }
}

pub(crate) fn source(s: Source) -> Atom {
    match s {
        Source::HotFloor => atoms::hot_floor(),
        Source::Campfire => atoms::campfire(),
        Source::Cactus => atoms::cactus(),
        Source::SweetBerryBush => atoms::sweet_berry_bush(),
        Source::WitherRose => atoms::wither_rose(),
        Source::Eyeblossom => atoms::eyeblossom(),
    }
}

pub(crate) fn fires(t: &Touched) -> FiresT {
    FiresT {
        immediate: t.immediate.iter().map(|&(s, a)| (source(s), a)).collect(),
        steps: steps(&t.steps),
        active: t.active,
    }
}

/// The contacts of each step of a path.
pub(crate) fn steps(steps: &[Vec<Contact>]) -> Vec<Vec<ContactT>> {
    steps
        .iter()
        .map(|step| step.iter().map(|&c| contact(c)).collect())
        .collect()
}

#[derive(NifMap)]
struct KineticsT {
    velocity: Vec3,
    physical_ground: bool,
    settled: bool,
    bounced: Option<((i32, i32, i32), u16)>,
    water: bool,
    lava: bool,
    reset_fall: bool,
    gliding: bool,
    wall: f64,
    stuck_multiplier: Vec3,
    paths: Vec<PathT>,
    fire_contacts: FiresT,
    honey: Option<(i32, i32, i32)>,
    bubbles: Vec<(i32, i32, i32)>,
    heard: Option<HeardT>,
    /// The volume of its splash into water.
    splash: Option<f64>,
}

/// The block stepped on with the one over it, and a stroke's volume.
type HeardT = (Option<(u16, u16)>, Option<f64>);

fn kinetics(k: &Kinetics) -> KineticsT {
    KineticsT {
        velocity: t3(k.velocity),
        physical_ground: k.physical_ground,
        settled: k.settled,
        bounced: k.bounced.map(|(p, state)| ((p[0], p[1], p[2]), state)),
        water: k.water,
        lava: k.lava,
        reset_fall: k.reset_fall,
        gliding: k.gliding,
        wall: k.wall,
        stuck_multiplier: t3(k.stuck_multiplier),
        paths: k.paths.iter().map(path_t).collect(),
        fire_contacts: fires(&k.touched),
        honey: k.honey.map(|p| (p[0], p[1], p[2])),
        bubbles: k.bubbles.iter().map(|p| (p[0], p[1], p[2])).collect(),
        heard: k.heard.map(|h| (h.step, h.stroke.map(f64::from))),
        splash: k.splash.map(f64::from),
    }
}

#[derive(NifMap)]
struct ExhaustionT {
    jump: f64,
    travel: f64,
}

#[derive(NifMap)]
struct MovedT {
    accepted: bool,
    accepted_unchecked: bool,
    pose: u8,
    swimming: bool,
    moved: Vec3,
    powder_snow: bool,
    eye_water: bool,
    eye_state: u16,
    top: f64,
    exhaustion: ExhaustionT,
    jumped: bool,
    travelled: Option<(Atom, i32)>,
    packet: KineticsT,
    tick: KineticsT,
    landing: Option<(u16, f64)>,
    landing_pos: Option<(i32, i32, i32)>,
    motion: MotionT,
    ticked: MotionT,
}

/// The custom statistic of a way.
pub(crate) fn way(way: Way) -> Atom {
    match way {
        Way::Swim => atoms::swim_one_cm(),
        Way::WalkUnderWater => atoms::walk_under_water_one_cm(),
        Way::WalkOnWater => atoms::walk_on_water_one_cm(),
        Way::Climb => atoms::climb_one_cm(),
        Way::Sprint => atoms::sprint_one_cm(),
        Way::Crouch => atoms::crouch_one_cm(),
        Way::Walk => atoms::walk_one_cm(),
        Way::Aviate => atoms::aviate_one_cm(),
        Way::Fly => atoms::fly_one_cm(),
    }
}

fn moved_t(m: &Moved) -> MovedT {
    MovedT {
        accepted: m.accepted,
        accepted_unchecked: m.accepted_unchecked,
        pose: m.pose,
        swimming: m.swimming,
        moved: t3(m.moved),
        powder_snow: m.powder_snow,
        eye_water: m.eye_water,
        eye_state: m.eye_state,
        top: m.top,
        exhaustion: ExhaustionT {
            jump: m.exhaustion.0,
            travel: m.exhaustion.1,
        },
        jumped: m.jumped,
        travelled: m.travelled.map(|(w, cm)| (way(w), cm)),
        packet: kinetics(&m.packet),
        tick: kinetics(&m.tick),
        landing: m.landing,
        landing_pos: m.landing_pos.map(|p| (p[0], p[1], p[2])),
        motion: motion_t(&m.motion),
        ticked: motion_t(&m.ticked),
    }
}

#[derive(NifMap)]
struct RestedT {
    pose: u8,
    swimming: bool,
    powder_snow: bool,
    eye_water: bool,
    eye_state: u16,
    top: f64,
    tick: KineticsT,
    ticked: MotionT,
}

fn rested_t(r: &Rested) -> RestedT {
    RestedT {
        pose: r.pose,
        swimming: r.swimming,
        powder_snow: r.powder_snow,
        eye_water: r.eye_water,
        eye_state: r.eye_state,
        top: r.top,
        tick: kinetics(&r.tick),
        ticked: motion_t(&r.ticked),
    }
}

/// `{:error, {:unreadable, position}}` or `{:error, reason}`.
pub(crate) fn fault<'a>(env: Env<'a>, f: Fault) -> Term<'a> {
    match f {
        Fault::Unreadable(p) => {
            (atoms::error(), (atoms::unreadable(), (p[0], p[1], p[2]))).encode(env)
        }
        Fault::Limit(name) => match Atom::from_str(env, name) {
            Ok(atom) => (atoms::error(), atom).encode(env),
            Err(_) => (atoms::error(), atoms::error()).encode(env),
        },
    }
}

pub(crate) fn reply<'a, T: Encoder>(env: Env<'a>, r: Result<T, Fault>) -> Term<'a> {
    match r {
        Ok(v) => (atoms::ok(), v).encode(env),
        Err(f) => fault(env, f),
    }
}

pub(crate) fn border(b: Option<(f64, f64, f64, f64)>) -> Option<Border> {
    b.map(|(min_x, min_z, max_x, max_z)| Border {
        min_x,
        min_z,
        max_x,
        max_z,
    })
}

/// A player as one move (with a target) or rest asks about it, read once for
/// the box its owner loads and for the answer.
pub struct Asked {
    player: Player,
    catalog: Option<Vec<Dimensions>>,
    target: Option<[f64; 3]>,
    flags: u8,
    region: Aabb,
    fast_lava: bool,
}

#[rustler::resource_impl]
impl rustler::Resource for Asked {}

impl Asked {
    /// The poses at the player's size, the facts' own at the usual one.
    fn catalog<'a>(&'a self, facts: &'a Facts) -> &'a [Dimensions] {
        self.catalog.as_deref().unwrap_or(&facts.player.poses)
    }
}

/// The box a move (with a target) or a rest reads and what answers it over
/// that box: `{:ok, {box, asked}}` or `{:error, reason}` past the query
/// bounds.
#[rustler::nif]
fn physics_player_ask<'a>(
    env: Env<'a>,
    p: PlayerT,
    target: Option<Vec3>,
    flags: u8,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let catalog = match pose::scaled(&facts.player.poses, p.scale as f32) {
        Cow::Borrowed(_) => None,
        Cow::Owned(sized) => Some(sized),
    };
    let player = player(&p)?;
    let target = target.map(v3);
    let poses = catalog.as_deref().unwrap_or(&facts.player.poses);
    let found = frame::query(poses, &player, target, flags).map(|region| {
        let (low, high) = (region.min, region.max);
        let asked = Asked {
            player,
            catalog,
            target,
            flags,
            region,
            fast_lava: p.fast_lava,
        };
        (
            (low[0], low[1], low[2], high[0], high[1], high[2]),
            ResourceArc::new(asked),
        )
    });
    Ok(reply(env, found))
}

/// What an `Asked` finds in the world its owner loaded for it: the move
/// packet to its target validated with its flags (`handleMovePlayer`),
/// `{:ok, outcome}` with the acceptance, the pose and swimming, the fluid,
/// powder snow and eye contact, the packet's and the tick's kinetics, the
/// landing, the exhaustion and the motion after the packet and after the
/// tick; without a target a resting player's tick where it stands, with the
/// same of its pose and contacts, the tick's kinetics and the motion after
/// it; or `{:error, reason}`.
#[rustler::nif]
fn physics_player_answer<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    asked: ResourceArc<Asked>,
    border_t: Option<(f64, f64, f64, f64)>,
    entities: Vec<BoxT>,
) -> NifResult<Term<'a>> {
    if entities.len() > 256 {
        return Err(rustler::Error::BadArg);
    }
    let entities: Vec<Aabb> = entities.into_iter().map(aabb).collect();
    let facts = facts()?;
    let catalog = asked.catalog(facts);
    let view = view(view_term, facts, &asked.region)?;
    let world = World {
        source: &view,
        facts,
        border: border(border_t),
        entities: &entities,
        fast_lava: asked.fast_lava,
    };
    let p = &asked.player;
    Ok(match asked.target {
        Some(target) => reply(
            env,
            frame::validate(&world, catalog, p, target, asked.flags).map(|m| moved_t(&m)),
        ),
        None => reply(env, frame::rest(&world, catalog, p).map(|r| rested_t(&r))),
    })
}
