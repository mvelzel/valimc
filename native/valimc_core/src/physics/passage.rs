//! What the blocks a boat or minecart passes do to it
//! (`applyEffectsFromBlocks`): slime under it, bubble columns, honey, lily
//! pads, the blocks that slow its next move, and the fire, lava and cactus
//! contacts its owner turns into damage.

use super::collide::inside_shape;
use super::facts::{Facts, InsideKind, EMPTY};
use super::item::{context, ItemFault};
use super::player::contacts::{self, Body, Source, Touched, Toucher};
use super::player::paths::{self, Path, Walked};
use super::player::pose::Dimensions;
use super::player::rules::Stuck;
use super::source::{BlockSource, Unreadable};
use super::table::Context;

/// The states a vehicle's tick knows by name: a bubble column rising and one
/// dragging down, honey, slime, and the lily pad a boat glides over.
#[derive(Clone, Copy, Debug)]
pub struct States {
    pub rising: u16,
    pub dragging: u16,
    pub honey: u16,
    pub slime: u16,
    pub lily_pad: u16,
}

/// The vehicle that passes.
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
    /// A boat rocks on an open bubble column and breaks lily pads; anything
    /// else is thrown up or dragged under.
    pub boat: bool,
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
    states: &States,
    it: &mut Passer,
    visited: &[Path],
    met: &mut Passed,
) -> Result<Touched, ItemFault> {
    let from = visited.last().map_or(it.position, |p| p.from);
    let moved = std::array::from_fn(|i| it.position[i] - from[i]);
    // `SlimeBlock.stepOn`.
    if it.on_ground && it.on == Some(states.slime) && !it.driven {
        sink_in(it.velocity);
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
    };
    let ctx = falling(it.position[1], it.fall);
    columns(source, facts, states, it, &catalog, visited, met)?;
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
fn opened(facts: &Facts, over: u16, p: [i32; 3]) -> bool {
    let shape = facts.shapes.shape(over, p, &Context::default());
    shape.shape.is_empty() && facts.fluid(over).kind == EMPTY
}

/// The cobwebs, powder snow, bubble columns, honey and lily pads it passes
/// (`entityInside` of their blocks), in the order it meets them. Berry bushes
/// hold only the living.
fn columns(
    source: &dyn BlockSource,
    facts: &Facts,
    states: &States,
    it: &mut Passer,
    catalog: &[Dimensions],
    visited: &[Path],
    met: &mut Passed,
) -> Result<(), ItemFault> {
    let unreadable = |u: Unreadable| super::player::Fault::Unreadable(u.0);
    let mut seen: Vec<[i32; 3]> = Vec::new();
    paths::visit(catalog, visited, 0, &mut |v| {
        if seen.contains(&v.position) {
            return Ok(());
        }
        let s = state(source, v.position).map_err(unreadable)?;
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
            met.caught = true;
            return Ok(());
        }
        if s == states.honey {
            seen.push(v.position);
            if !it.on_ground && slide(it.velocity, it.position, it.size.width, v.position) {
                met.slid = true;
                met.caught = true;
            }
            return Ok(());
        }
        if s == states.lily_pad && it.boat {
            if !met.pads.contains(&v.position) {
                met.pads.push(v.position);
            }
            return Ok(());
        }
        if s != states.rising && s != states.dragging {
            return Ok(());
        }
        seen.push(v.position);
        if !v.precise() {
            return Ok(());
        }
        let drag = s == states.dragging;
        let above = [v.position[0], v.position[1] + 1, v.position[2]];
        let over = state(source, above).map_err(unreadable)?;
        let open = opened(facts, over, v.position);
        if open && it.boat {
            met.surfaced = Some(drag);
        } else if !it.driven {
            it.velocity[1] = bubbled(it.velocity[1], open, drag);
        }
        met.caught |= !open;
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
fn bubbled(y: f64, open: bool, drag: bool) -> f64 {
    match (open, drag) {
        (true, true) => (y - 0.03).max(-0.9),
        (true, false) => (y + 0.1).min(1.8),
        (false, true) => (y - 0.03).max(-0.3),
        (false, false) => (y + 0.06).min(0.7),
    }
}

/// `HoneyBlock.entityInside` for a body off the ground: sliding down a honey
/// block's side.
fn slide(velocity: &mut [f64; 3], position: [f64; 3], width: f64, p: [i32; 3]) -> bool {
    let old = |dy: f64| dy / 0.98f32 as f64 + 0.08;
    let new = |dy: f64| (dy - 0.08) * 0.98f32 as f64;
    let [x, y, z] = position;
    if y > p[1] as f64 + 0.9375 - 1.0e-7 || old(velocity[1]) >= -0.08 {
        return false;
    }
    let reach = 0.4375 + (width as f32 / 2.0) as f64;
    let dx = (p[0] as f64 + 0.5 - x).abs();
    let dz = (p[2] as f64 + 0.5 - z).abs();
    if !(dx + 1.0e-7 > reach || dz + 1.0e-7 > reach) {
        return false;
    }
    let dy = old(velocity[1]);
    if dy < -0.13 {
        let factor = -0.05 / dy;
        velocity[0] *= factor;
        velocity[2] *= factor;
    }
    velocity[1] = new(-0.05);
    true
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

/// What `drift` met: honey it slid down, and whether something broke its fall.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Drifted {
    pub slid: bool,
    pub caught: bool,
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
                met = Drifted {
                    slid: true,
                    caught: true,
                };
            }
        } else if precise {
            let over = state(source, [p[0], p[1] + 1, p[2]])?;
            let open = opened(facts, over, p);
            let drag = kind == InsideKind::Dragging;
            it.velocity[1] = bubbled(it.velocity[1], open, drag);
            met.caught |= !open;
        }
    }
    Ok(met)
}
