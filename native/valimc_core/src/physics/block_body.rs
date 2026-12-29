//! One tick of a block-like body (VMC-050a): a primed TNT (`PrimedTnt.tick`)
//! or a falling block (`FallingBlockEntity.tick`), 0.98 blocks wide and tall.
//! Both fall with gravity 0.04, move with `Entity.move` (collision with the
//! blocks and border, restitution, block speed) and lose 2% to air drag; a
//! TNT on the ground also slows to 0.7 and rebounds at half its speed, and a
//! current pushes it on (a TNT cannon). What blocks they pass act on both
//! (`loose`). Fuses, landing and drops stay with the owner.

use super::border::Border;
use super::facts::Facts;
use super::fluid::{Depths, Pushed, current};
use super::item::ItemFault;
use super::loose::{Met, Mover, bounded, f32r, position_ok};
use super::player::pose::Dimensions;
use super::source::BlockSource;

/// Which body's tick ends the step.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Tnt,
    FallingBlock,
}

/// A block-like body's physical state.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct BlockBody {
    pub position: [f64; 3],
    pub velocity: [f64; 3],
    pub on_ground: bool,
    pub no_gravity: bool,
    /// What slows its next move (`stuckSpeedMultiplier`), zero for nothing.
    pub stuck: [f64; 3],
    /// How far it has fallen.
    pub fall: f64,
    /// Whether a TNT was in water and in lava after its last tick; a
    /// falling block only knows water it passed.
    pub wet: bool,
    pub lava: bool,
}

/// A step's result: the body, how far it moved up, the block it landed on
/// with how far it had fallen, and what else it met.
#[derive(Clone, Debug, PartialEq)]
pub struct Stepped {
    pub body: BlockBody,
    pub moved_y: f64,
    pub fell: Option<(u16, f64)>,
    pub met: Met,
}

/// Both types' 0.98F box.
const SIZE: Dimensions = Dimensions {
    width: 0.98f32 as f64,
    height: 0.98f32 as f64,
    eye: 0.0,
};

/// One tick of `body` of `kind`, `fast_lava` in the Nether.
pub fn step(
    source: &dyn BlockSource,
    facts: &Facts,
    body: &BlockBody,
    kind: Kind,
    border: Option<&Border>,
    fast_lava: bool,
) -> Result<Stepped, ItemFault> {
    if !bounded(body.velocity) || !position_ok(body.position) {
        return Err(ItemFault::Limit);
    }
    let gravity = if body.no_gravity { 0.0 } else { 0.04 };
    let mover = Mover {
        source,
        facts,
        border,
        size: SIZE,
        gravity,
        reach: 0.500001,
        falling_block: kind == Kind::FallingBlock,
    };
    let [x, y, z] = body.velocity;
    let mut met = Met::default();
    let (mut stuck, mut fall) = (body.stuck, body.fall);
    let m = mover.travel(
        body.position,
        [x, y - gravity, z],
        &mut stuck,
        &mut fall,
        Depths {
            water: f64::from(body.wet),
            lava: f64::from(body.lava),
        },
        &mut met,
    )?;
    let mut velocity = m.velocity.map(|c| c * f32r(0.98));
    // A falling block never looks what fluid it is in: water it passed once
    // breaks its fall for good (`touchedWhileMoving`).
    let mut wet = body.wet || m.touched.water;
    let mut lava = false;
    if kind == Kind::Tnt {
        if m.on_ground {
            velocity = [velocity[0] * 0.7, velocity[1] * -0.5, velocity[2] * 0.7];
        }
        // `updateFluidInteraction` once the fuse has burned on: the current
        // moves it the next tick.
        let at = mover.body(m.position);
        let (depths, pushed) =
            current(source, facts, &at, velocity, true, fast_lava, Pushed::Item)?
                .ok_or(ItemFault::Limit)?;
        velocity = pushed;
        wet = depths.water > 0.0;
        lava = depths.lava > 0.0;
    }
    if !bounded(velocity) {
        return Err(ItemFault::Limit);
    }
    Ok(Stepped {
        body: BlockBody {
            position: m.position,
            velocity,
            on_ground: m.on_ground,
            stuck,
            fall,
            wet,
            lava,
            no_gravity: body.no_gravity,
        },
        moved_y: m.actual[1],
        fell: m.fell,
        met,
    })
}
