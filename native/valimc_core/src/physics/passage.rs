//! What the blocks a boat or minecart passes do to it
//! (`applyEffectsFromBlocks`): slime under it, bubble columns, honey, lily
//! pads, the blocks that slow its next move, and the fire, lava and cactus
//! contacts its owner turns into damage.

use super::aabb::Aabb;
use super::collide::inside_shape;
use super::facts::{Facts, EMPTY};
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
        let fall = it.velocity[1].abs();
        if fall < 0.1 {
            let scale = 0.4 + fall * 0.2;
            it.velocity[0] *= scale;
            it.velocity[2] *= scale;
        }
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

/// `Mth.square(0.9999900000002526)`.
const FAR: f64 = 0.9999900000002526 * 0.9999900000002526;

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
            if slide(it, v.position) {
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
        // `isPrecise`: a short step meets a block only with its body there.
        let at = v.body.moved(v.delta).deflate(9.999999747378752e-6);
        let far = v.delta.iter().map(|d| d * d).sum::<f64>() > FAR;
        if !far && !at.intersects(&Aabb::block(v.position[0], v.position[1], v.position[2])) {
            return Ok(());
        }
        let drag = s == states.dragging;
        let above = [v.position[0], v.position[1] + 1, v.position[2]];
        let over = state(source, above).map_err(unreadable)?;
        let open = facts
            .shapes
            .shape(over, v.position, &Context::default())
            .shape
            .is_empty()
            && facts.fluid(over).kind == EMPTY;
        if open && it.boat {
            met.surfaced = Some(drag);
        } else if !it.driven {
            let y = it.velocity[1];
            it.velocity[1] = match (open, drag) {
                (true, true) => (y - 0.03).max(-0.9),
                (true, false) => (y + 0.1).min(1.8),
                (false, true) => (y - 0.03).max(-0.3),
                (false, false) => (y + 0.06).min(0.7),
            };
        }
        met.caught |= !open;
        Ok(())
    })?;
    Ok(())
}

/// `HoneyBlock.entityInside`: sliding down a honey block's side.
fn slide(it: &mut Passer, p: [i32; 3]) -> bool {
    let old = |dy: f64| dy / 0.98f32 as f64 + 0.08;
    let new = |dy: f64| (dy - 0.08) * 0.98f32 as f64;
    let [x, y, z] = it.position;
    if it.on_ground || y > p[1] as f64 + 0.9375 - 1.0e-7 || old(it.velocity[1]) >= -0.08 {
        return false;
    }
    let reach = 0.4375 + (it.size.width as f32 / 2.0) as f64;
    let dx = (p[0] as f64 + 0.5 - x).abs();
    let dz = (p[2] as f64 + 0.5 - z).abs();
    if !(dx + 1.0e-7 > reach || dz + 1.0e-7 > reach) {
        return false;
    }
    let dy = old(it.velocity[1]);
    if dy < -0.13 {
        let factor = -0.05 / dy;
        it.velocity[0] *= factor;
        it.velocity[2] *= factor;
    }
    it.velocity[1] = new(-0.05);
    true
}
