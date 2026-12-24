//! How a body's way is told in steps and strokes (vanilla
//! `Entity.applyMovementEmissionAndPlaySound`): the distance it has gone, and
//! past the next whole block a step on what it stands on or a stroke in water.

use super::facts::Facts;
use super::player::{contacts, rules};

/// What a move is heard as.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Trod {
    Nothing,
    /// A step on the block a little lower (`getOnPosLegacy`).
    Step,
    /// A step nobody hears: only what holds it up was stepped on.
    Silent,
    Stroke,
}

/// One move as its steps read it.
pub struct Going {
    /// The way it went, as clipped.
    pub actual: [f64; 3],
    /// `getOnPos` and its state.
    pub below: ([i32; 3], u16),
    /// `getOnPosLegacy` and its state.
    pub lower: ([i32; 3], u16),
    /// Whether it steps on what does not hold it like a ladder: on the
    /// ground, or crouched and level.
    pub held: bool,
    pub swimming: bool,
    pub water: bool,
}

/// `isStateClimbable`: a ladder and its like, or powder snow.
fn climbable(facts: &Facts, state: u16) -> bool {
    facts.player.climb(state).climbable || contacts::stuck(facts, state) == rules::Stuck::PowderSnow
}

fn air(facts: &Facts, state: u16) -> bool {
    facts.flags(state) & 1 != 0
}

fn scaled(way: f64) -> f32 {
    (way * 0.6_f32 as f64) as f32
}

/// The whole way of a move, as it counts (`flyDist`).
pub fn flown([x, y, z]: [f64; 3]) -> f32 {
    scaled((x * x + y * y + z * z).sqrt())
}

/// Count a move into `walked` (all of it while climbing, else across), and
/// what it is heard as past `next`.
pub fn tread(facts: &Facts, walked: &mut f32, next: f32, g: &Going) -> Trod {
    let [x, _, z] = g.actual;
    let (_, state) = g.below;
    *walked += if climbable(facts, state) {
        flown(g.actual)
    } else {
        scaled((x * x + z * z).sqrt())
    };
    if *walked <= next || air(facts, state) {
        return Trod::Nothing;
    }
    // `vibrationAndSoundEffectsFromBlock`.
    let steps = |state| !air(facts, state) && (g.held || climbable(facts, state)) && !g.swimming;
    if steps(g.lower.1) {
        Trod::Step
    } else if g.lower.0 != g.below.0 && steps(state) {
        Trod::Silent
    } else if g.water {
        Trod::Stroke
    } else {
        Trod::Nothing
    }
}

/// `Entity.nextStep`: the next whole block.
pub fn next(walked: f32) -> f32 {
    (walked as i32 + 1) as f32
}

/// `waterSwimSound`'s volume at velocity `v`; `loud` is 0.35 for the body's
/// own strokes and 0.4 for its rider's.
pub fn stroke([x, y, z]: [f64; 3], loud: f32) -> f32 {
    let speed = (x * x * 0.2_f32 as f64 + y * y + z * z * 0.2_f32 as f64).sqrt();
    (speed as f32 * loud).min(1.0)
}

/// A player's way so far: what `Entity.move` carries from one move to the
/// next.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Stride {
    pub walked: f32,
    pub next: f32,
    /// `onGround`: the client's report after its move, and the server's own
    /// finding after a tick.
    pub ground: bool,
    /// `mainSupportingBlockPos`, which a level move leaves as it was.
    pub support: Option<[i32; 3]>,
}

impl Default for Stride {
    fn default() -> Stride {
        Stride {
            walked: 0.0,
            next: 1.0,
            ground: false,
            support: None,
        }
    }
}

/// What a player's move sounds like to those around it
/// (`Player.playStepSound`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Heard {
    /// The block stepped on and the one over it (a carpet or snow layer
    /// sounds with it or instead of it), none for a stroke alone.
    pub step: Option<(u16, u16)>,
    /// The stroke's volume, in water.
    pub stroke: Option<f32>,
}
