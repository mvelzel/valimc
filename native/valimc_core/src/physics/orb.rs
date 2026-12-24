//! One experience orb tick (vanilla's `ExperienceOrb.tick` with
//! `Entity.move`): fluid currents, water drag or gravity, the random jump in
//! lava, the pull toward the player it follows, collision with the blocks and
//! border, block speed and friction, the bounce off the ground, and what the
//! blocks it passed do to it (as an item's). Choosing the player, merging,
//! ageing, burning and pickup stay with the owner.

use super::border::Border;
use super::facts::{Facts, LAVA};
use super::fluid::{current, eyes, normalize, Pushed};
use super::item::{fallen, ItemFault, Stepped};
use super::loose::{bounded, f32r, position_ok, Met, Mover};
use super::player::pose::Dimensions;
use super::source::BlockSource;

/// An orb's physical state.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct OrbBody {
    pub position: [f64; 3],
    pub velocity: [f64; 3],
    pub on_ground: bool,
    pub no_gravity: bool,
    /// What slows its next move (`stuckSpeedMultiplier`), zero for nothing.
    pub stuck: [f64; 3],
    /// How far it has fallen: a long fall ends on powder snow.
    pub fall: f64,
    /// Whether its last tick began in water.
    pub wet: bool,
    /// Whether this is its first tick: water it is made in makes no splash.
    pub first: bool,
}

const GRAVITY: f64 = 0.03;
/// `EntityType.EXPERIENCE_ORB`'s eye: 0.85F of its 0.5F height.
const EYE: f32 = 0.425;
const SIZE: Dimensions = Dimensions {
    width: 0.5,
    height: 0.5,
    eye: EYE as f64,
};
/// The distance at which an orb stops following a player (`followNearbyPlayer`).
pub const FOLLOW_RANGE: f64 = 8.0;

/// One tick of an orb pulled toward `target` (the followed player's position
/// at half its eye height), if it follows one, `fast_lava` in the Nether.
/// `draws` are supplied `nextFloat` draws as 24-bit integers: four read only
/// by the jump in lava, one by the push out of a block.
pub fn step(
    source: &dyn BlockSource,
    facts: &Facts,
    orb: &OrbBody,
    target: Option<[f64; 3]>,
    (jump, push): ([u32; 4], u32),
    border: Option<&Border>,
    fast_lava: bool,
) -> Result<Stepped<OrbBody>, ItemFault> {
    if !bounded(orb.velocity) || !position_ok(orb.position) {
        return Err(ItemFault::Limit);
    }
    let gravity = if orb.no_gravity { 0.0 } else { GRAVITY };
    let mover = Mover {
        source,
        facts,
        border,
        size: SIZE,
        gravity,
        reach: 0.999999,
        falling_block: false,
    };
    let mut met = Met::default();
    let b = mover.body(orb.position);
    let inside = mover.blocked(&b, orb.position, orb.fall)?;
    // `Entity.baseTick`: the currents push every entity, normalized for all but players.
    let (depths, velocity) = current(
        source,
        facts,
        &b,
        orb.velocity,
        true,
        fast_lava,
        Pushed::Item,
    )?
    .ok_or(ItemFault::Limit)?;
    let wet = depths.water > 0.0;
    if wet && !orb.wet && !orb.first {
        met.splash = Some(orb.velocity);
    }
    let [x, y, z] = velocity;
    let eye = [
        orb.position[0],
        orb.position[1] + EYE as f64,
        orb.position[2],
    ];
    let (eye_in_water, _) = eyes(source, facts, &b, eye)?.ok_or(ItemFault::Limit)?;
    let mut v = if eye_in_water {
        // `setUnderwaterMovement`: a slow rise, capped at 0.06F.
        [
            x * f32r(0.99),
            (y + f32r(5.0e-4)).min(f32r(0.06)),
            z * f32r(0.99),
        ]
    } else if !inside && !orb.no_gravity {
        // `Vec3.add` turns a negative zero positive.
        [x + 0.0, y - GRAVITY, z + 0.0]
    } else {
        [x, y, z]
    };
    // An orb whose block holds lava jumps at random (`ExperienceOrb.tick`).
    let cell = orb.position.map(|c| c.floor() as i32);
    let state = source
        .state(cell[0], cell[1], cell[2])
        .ok_or(ItemFault::Unreadable(cell))?;
    if facts.fluid(state).kind == LAVA {
        let f = jump.map(|n| (n & 0xff_ffff) as f32 / 16_777_216.0);
        v = [
            ((f[0] - f[1]) * 0.2f32) as f64,
            0.2f32 as f64,
            ((f[2] - f[3]) * 0.2f32) as f64,
        ];
    }
    match target {
        Some(t) => {
            let to = [
                t[0] - orb.position[0],
                t[1] - orb.position[1],
                t[2] - orb.position[2],
            ];
            let length = (to[0] * to[0] + to[1] * to[1] + to[2] * to[2]).sqrt();
            let e = 1.0 - length / FOLLOW_RANGE;
            let pull = normalize(to).map(|c| c * (e * e * 0.1));
            v = [v[0] + pull[0], v[1] + pull[1], v[2] + pull[2]];
        }
        // One in a block that its next step leaves in one goes toward the
        // closest space.
        None if inside && mover.blocked(&b.moved(v), orb.position, orb.fall)? => {
            v = mover.out_of_block(orb.position, v, push)?;
        }
        None => {}
    }
    if !bounded(v) {
        return Err(ItemFault::Limit);
    }
    let down = v[1];
    let mut stuck = orb.stuck;
    let mut fall = fallen(orb.fall, &depths);
    let m = mover.travel(orb.position, v, &mut stuck, &mut fall, wet, &mut met)?;
    // `getAirDrag` 0.98F, times the friction of the block below on the ground.
    let drag = if m.on_ground {
        (0.98f32 * m.friction) as f64
    } else {
        0.98f32 as f64
    };
    let mut next = m.velocity.map(|c| c * drag);
    if m.on_ground && down < -gravity {
        next[1] = -down * 0.4;
    }
    if !bounded(next) {
        return Err(ItemFault::Limit);
    }
    Ok(Stepped {
        body: OrbBody {
            position: m.position,
            velocity: next,
            on_ground: m.on_ground,
            no_gravity: orb.no_gravity,
            stuck,
            fall,
            wet,
            first: false,
        },
        lava: depths.lava > 0.0,
        touched: m.touched,
        met,
    })
}
