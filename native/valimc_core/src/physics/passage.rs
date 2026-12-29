//! What the blocks a body without a will passes do to it (a boat, a minecart,
//! a hook, an item, an orb, a primed TNT, a falling block;
//! `applyEffectsFromBlocks`): slime under it, bubble columns, honey, lily
//! pads, the blocks that slow its next move, and the fire, lava and cactus
//! contacts its owner turns into damage.

use super::collide::inside_shape;
use super::facts::{EMPTY, Facts, InsideKind};
use super::item::{ItemFault, context};
use super::player::contacts::{self, Body, Source, Touched, Toucher};
use super::player::paths::{Path, Visits, Walked};
use super::player::pose::Dimensions;
use super::player::rules::Stuck;
use super::source::{BlockSource, Unreadable};
use super::table::Context;

/// What passes: how a bubble column moves it, and whether it breaks lily pads.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    /// It rocks on an open bubble column and breaks lily pads (their state).
    Boat(u16),
    /// Thrown up or dragged under, up to a speed.
    Entity,
    /// The same, at any speed (`Projectile.onInsideBubbleColumn`).
    Projectile,
}

/// The vehicle or hook that passes.
pub struct Passer<'a> {
    pub position: [f64; 3],
    pub size: Dimensions,
    pub on_ground: bool,
    /// How far it has fallen: powder snow gives way to a slow one.
    pub fall: f64,
    /// The block it stands on, when it is on the ground.
    pub on: Option<u16>,
    /// Whether a player's client moves it: its motion isn't touched.
    pub driven: bool,
    pub kind: Kind,
    pub velocity: &'a mut [f64; 3],
    pub stuck: &'a mut [f64; 3],
}

/// What it met.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Passed {
    /// Whether it slid down honey (a sound and particles, by chance).
    pub slid: bool,
    /// Lily pads a boat breaks.
    pub pads: Vec<[i32; 3]>,
    /// A boat over an open bubble column: whether that drags down.
    pub surfaced: Option<bool>,
    /// The open tops of bubble columns it was in, but a boat.
    pub bubbles: Vec<[i32; 3]>,
    /// Whether something broke its fall.
    pub caught: bool,
}

fn state(source: &dyn BlockSource, p: [i32; 3]) -> Result<u16, Unreadable> {
    source.state(p[0], p[1], p[2]).ok_or(Unreadable(p))
}

/// The context of a body at `bottom` that has fallen `fall`.
pub(super) fn falling(bottom: f64, fall: f64) -> Context {
    Context {
        fall_distance: fall,
        ..context(bottom)
    }
}

/// `applyEffectsFromBlocks` over `visited`: the block it stands on, then each
/// block it passed. `met` gathers over the passes of one tick.
pub fn pass(
    source: &dyn BlockSource,
    facts: &Facts,
    it: &mut Passer,
    visited: &[Path],
    met: &mut Passed,
) -> Result<Touched, ItemFault> {
    let from = visited.last().map_or(it.position, |p| p.from);
    let moved = std::array::from_fn(|i| it.position[i] - from[i]);
    // `SlimeBlock.stepOn`.
    if it.on_ground && !it.driven {
        step_on(facts, it.on, it.velocity);
    }
    let catalog = [it.size];
    let walked = Walked::new();
    let feet = Body {
        pose: 0,
        feet: it.position,
        flying: false,
        spectator: false,
        weaving: false,
        unpricked: false,
        snowproof: false,
        sinking: false,
    };
    let ctx = falling(it.position[1], it.fall);
    let visits = walked.visits(&catalog, visited, 0);
    if meets(source, facts, it.kind, visits) {
        columns(source, facts, it, visits, met)?;
    }
    let mut touched = contacts::touched_walked(
        source,
        facts,
        &catalog,
        visited,
        &walked,
        &ctx,
        &Toucher {
            body: feet,
            grounded: false,
            careful: false,
            known_movement: moved,
            support_state: 0,
        },
    )?;
    touched.immediate.retain(|&(s, _)| s == Source::Cactus);
    Ok(touched)
}

/// Whether a bubble column at `p` ends below `over`.
pub(super) fn opened(facts: &Facts, over: u16, p: [i32; 3]) -> bool {
    let shape = facts.shapes.shape(over, p, &Context::default());
    shape.shape.is_empty() && facts.fluid(over).kind == EMPTY
}

/// Whether a visited block is one `columns` knows, or cannot be read. Most
/// bodies are in the air or on plain ground.
fn meets(source: &dyn BlockSource, facts: &Facts, kind: Kind, visits: &Visits) -> bool {
    visits.any(
        &mut |v| match source.state(v.position[0], v.position[1], v.position[2]) {
            None => true,
            Some(s) => {
                kind == Kind::Boat(s)
                    || matches!(
                        facts.player.inside(s).kind,
                        InsideKind::Cobweb
                            | InsideKind::PowderSnow
                            | InsideKind::Honey
                            | InsideKind::Rising
                            | InsideKind::Dragging
                    )
            }
        },
    )
}

/// The cobwebs, powder snow, bubble columns, honey and lily pads it passes
/// (`entityInside` of their blocks), in the order it meets them. Berry bushes
/// hold only the living.
fn columns(
    source: &dyn BlockSource,
    facts: &Facts,
    it: &mut Passer,
    visits: &Visits,
    met: &mut Passed,
) -> Result<(), ItemFault> {
    let unreadable = |u: Unreadable| super::player::Fault::Unreadable(u.0);
    let mut seen: Vec<[i32; 3]> = Vec::new();
    visits.replay(&mut |v| {
        if seen.contains(&v.position) {
            return Ok(());
        }
        let s = state(source, v.position).map_err(unreadable)?;
        if contacts::breaks_fall(facts, s, v) {
            it.fall = 0.0;
        }
        let inside = facts.player.inside(s).kind;
        let slows = match contacts::stuck(facts, s) {
            Stuck::Cobweb => Some([0.25, 0.05f32 as f64, 0.25]),
            Stuck::PowderSnow => {
                let ctx = falling(it.position[1], it.fall);
                inside_shape(&facts.shapes, s, v.position, &ctx, &v.body, v.delta).then_some([
                    0.9f32 as f64,
                    1.5,
                    0.9f32 as f64,
                ])
            }
            _ => None,
        };
        if let Some(multiplier) = slows {
            seen.push(v.position);
            *it.stuck = multiplier;
            it.fall = 0.0;
            met.caught = true;
            return Ok(());
        }
        if inside == InsideKind::Honey {
            seen.push(v.position);
            if !it.on_ground && slide(it.velocity, it.position, it.size.width, v.position) {
                met.slid = true;
                it.fall = 0.0;
                met.caught = true;
            }
            return Ok(());
        }
        if it.kind == Kind::Boat(s) {
            if !met.pads.contains(&v.position) {
                met.pads.push(v.position);
            }
            return Ok(());
        }
        if !matches!(inside, InsideKind::Rising | InsideKind::Dragging) {
            return Ok(());
        }
        seen.push(v.position);
        if !v.precise() {
            return Ok(());
        }
        let drag = inside == InsideKind::Dragging;
        let above = [v.position[0], v.position[1] + 1, v.position[2]];
        let over = state(source, above).map_err(unreadable)?;
        let open = opened(facts, over, v.position);
        if open && matches!(it.kind, Kind::Boat(_)) {
            met.surfaced = Some(drag);
        } else {
            if open {
                met.bubbles.push(v.position);
            }
            if it.kind == Kind::Projectile {
                it.velocity[1] = flung(it.velocity[1], open, drag);
            } else if !it.driven {
                it.velocity[1] = bubbled(it.velocity[1], open, drag);
            }
        }
        if !open {
            it.fall = 0.0;
            met.caught = true;
        }
        Ok(())
    })?;
    Ok(())
}

/// `SlimeBlock.stepOn`: slime slows a body that walks on it.
fn sink_in(velocity: &mut [f64; 3]) {
    let fall = velocity[1].abs();
    if fall < 0.1 {
        let scale = 0.4 + fall * 0.2;
        velocity[0] *= scale;
        velocity[2] *= scale;
    }
}

/// `Entity.handleOnAboveBubbleColumn` (`open`) and
/// `handleOnInsideBubbleColumn`: the speed up a bubble column gives.
pub(super) fn bubbled(y: f64, open: bool, drag: bool) -> f64 {
    match (open, drag) {
        (true, true) => (y - 0.03).max(-0.9),
        (true, false) => (y + 0.1).min(1.8),
        (false, true) => (y - 0.03).max(-0.3),
        (false, false) => (y + 0.06).min(0.7),
    }
}

/// `Projectile.onAboveBubbleColumn` (`open`) and `onInsideBubbleColumn`: the
/// same without a bound.
pub(super) fn flung(y: f64, open: bool, drag: bool) -> f64 {
    y + match (open, drag) {
        (_, true) => -0.03,
        (true, false) => 0.1,
        (false, false) => 0.06,
    }
}

/// `HoneyBlock.entityInside` for a body off the ground: sliding down a honey
/// block's side.
pub(super) fn slide(velocity: &mut [f64; 3], position: [f64; 3], width: f64, p: [i32; 3]) -> bool {
    let slides = contacts::sinks(false, velocity[1]) && contacts::beside(position, width, p);
    if slides {
        *velocity = contacts::slid(*velocity);
    }
    slides
}

/// What the blocks a living body passes do to its speed
/// (`applyEffectsFromBlocks`): slime it stands on, honey it slides down and
/// bubble columns.
pub struct Drift<'a> {
    pub position: [f64; 3],
    pub width: f64,
    /// The block it stands on, when it is on the ground.
    pub on: Option<u16>,
    pub velocity: &'a mut [f64; 3],
}

/// What `drift` met: honey it slid down, whether something broke its fall,
/// and the open tops of bubble columns.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Drifted {
    pub slid: bool,
    pub caught: bool,
    pub bubbles: Vec<[i32; 3]>,
}

/// Only slime bounces all the way.
pub fn slime(facts: &Facts, state: u16) -> bool {
    facts.motion(state).bounciness == 1.0
}

/// `applyEffectsFromBlocks`'s `stepOn`, before the blocks it passed.
pub fn step_on(facts: &Facts, on: Option<u16>, velocity: &mut [f64; 3]) {
    if on.is_some_and(|s| slime(facts, s)) {
        sink_in(velocity);
    }
}

/// The honey and bubble columns among `cells` (in the order it met them,
/// each with whether its body was there: `isPrecise`).
pub fn drift(
    source: &dyn BlockSource,
    facts: &Facts,
    it: &mut Drift,
    cells: &[([i32; 3], InsideKind, bool)],
) -> Result<Drifted, Unreadable> {
    let mut met = Drifted::default();
    for &(p, kind, precise) in cells {
        if kind == InsideKind::Honey {
            if it.on.is_none() && slide(it.velocity, it.position, it.width, p) {
                met.slid = true;
                met.caught = true;
            }
        } else if precise {
            let over = state(source, [p[0], p[1] + 1, p[2]])?;
            let open = opened(facts, over, p);
            let drag = kind == InsideKind::Dragging;
            it.velocity[1] = bubbled(it.velocity[1], open, drag);
            if open {
                met.bubbles.push(p);
            } else {
                met.caught = true;
            }
        }
    }
    Ok(met)
}
