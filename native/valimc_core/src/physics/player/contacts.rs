//! What the blocks a player is in or passes do to it: climbing contact,
//! slowing blocks (cobweb, berry bushes, powder snow), fire, lava and water
//! contact with the immediate block hazards, and powder snow occupancy.
//! Effects that need the player's living state (burning, damage) are
//! returned as observations for the owner to apply.

use super::Fault;
use super::paths::{Path, Visit, Walked};
use super::pose::{self, Dimensions};
use super::rules::{self, Stuck};
use crate::physics::aabb::Aabb;
use crate::physics::cells::CellSet;
use crate::physics::collide;
use crate::physics::facts::{EMPTY, Facts, Hazard, InsideKind, InsideShape, LAVA};
use crate::physics::ray;
use crate::physics::source::BlockSource;
use crate::physics::sweep::collided_along;
use crate::physics::table::Context;

fn state(source: &dyn BlockSource, p: [i32; 3]) -> Result<u16, Fault> {
    source.state(p[0], p[1], p[2]).ok_or(Fault::Unreadable(p))
}

fn floor(p: [f64; 3]) -> [i32; 3] {
    p.map(|v| v.floor() as i32)
}

/// Whether the block at `p` lets a non-flying, non-spectating player climb
/// (an open trapdoor over a ladder facing the same way counts), and whether
/// it is scaffolding.
pub fn climb(
    source: &dyn BlockSource,
    facts: &Facts,
    p: [i32; 3],
    flying: bool,
    spectator: bool,
    gliding: bool,
) -> Result<(bool, bool), Fault> {
    if flying || spectator {
        return Ok((false, false));
    }
    let c = facts.player.climb(state(source, p)?);
    let climbing = if c.glide_through && gliding {
        false
    } else if c.climbable {
        true
    } else if c.trapdoor_open && (2..=5).contains(&c.trapdoor_facing) {
        let below = facts.player.climb(state(source, [p[0], p[1] - 1, p[2]])?);
        below.ladder_facing == c.trapdoor_facing
    } else {
        false
    };
    Ok((climbing, c.scaffolding))
}

/// The slowing kind of a state.
pub fn stuck(facts: &Facts, state: u16) -> Stuck {
    match facts.player.inside(state).kind {
        InsideKind::Cobweb => Stuck::Cobweb,
        InsideKind::BerryBush => Stuck::BerryBush,
        InsideKind::PowderSnow => Stuck::PowderSnow,
        _ => Stuck::None,
    }
}

/// The last slowing block a tick's paths met.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Slowed {
    pub position: [i32; 3],
    pub state: u16,
    pub multiplier: [f64; 3],
}

/// What a body's slowing contacts set: the last block's multiplier, which
/// also resets the fall distance, whether it was inside powder snow
/// (`setIsInPowderSnow`), and the honey block it slides down (`slowed`).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Slowing {
    pub multiplier: Option<[f64; 3]>,
    pub last: Option<Slowed>,
    pub powder_snow: bool,
    /// The honey and bubble columns met, in order, each with whether the
    /// body was there or passed at speed (`isPrecise`).
    pub drifts: Vec<([i32; 3], InsideKind, bool)>,
    pub honey: Option<[i32; 3]>,
}

/// `HoneyBlock.getOldDeltaY`: a fall's speed before gravity and drag.
fn undrawn(vy: f64) -> f64 {
    vy / 0.98f32 as f64 + 0.08
}

/// Whether a body falls fast enough to slide down honey.
pub fn sinks(on_ground: bool, vy: f64) -> bool {
    !on_ground && undrawn(vy) < -0.08
}

/// Whether a body of `width` at `position` is at the side of the honey block
/// `p`, below its top.
pub fn beside(position: [f64; 3], width: f64, p: [i32; 3]) -> bool {
    let reach = 0.4375 + (width as f32 / 2.0) as f64;
    let away = |i: usize| (p[i] as f64 + 0.5 - position[i]).abs() + 1.0e-7;
    position[1] <= p[1] as f64 + 0.9375 - 1.0e-7 && (away(0) > reach || away(2) > reach)
}

/// `HoneyBlock.doSlideMovement`: the velocity honey leaves a sinking body.
pub fn slid(v: [f64; 3]) -> [f64; 3] {
    let dy = undrawn(v[1]);
    let factor = if dy < -0.13 { -0.05 / dy } else { 1.0 };
    let y = (-0.05 - 0.08) * 0.98f32 as f64;
    [v[0] * factor, y, v[2] * factor]
}

/// Facts about the body that a contact sample needs.
#[derive(Clone, Copy, Debug)]
pub struct Body {
    pub pose: u8,
    pub feet: [f64; 3],
    pub flying: bool,
    pub spectator: bool,
    pub weaving: bool,
    /// Berry bushes let it through (a fox, a bee).
    pub unpricked: bool,
    /// Powder snow does not hold it back (a frostbite).
    pub snowproof: bool,
    /// It falls fast enough to slide down honey (`sinks`).
    pub sinking: bool,
}

/// The slowing blocks met along `paths` in order (`checkInsideBlocks` for
/// cobwebs, berry bushes, powder snow and honey).
pub fn slowing(
    source: &dyn BlockSource,
    facts: &Facts,
    catalog: &[Dimensions],
    paths: &[Path],
    ctx: &Context,
    b: &Body,
) -> Result<Slowing, Fault> {
    slowing_walked(source, facts, catalog, paths, &Walked::new(), ctx, b)
}

/// `slowing` over the visits `walked` keeps for the paths (walked on first
/// use), which the tick's other contact rules share.
pub fn slowing_walked(
    source: &dyn BlockSource,
    facts: &Facts,
    catalog: &[Dimensions],
    paths: &[Path],
    walked: &Walked,
    ctx: &Context,
    b: &Body,
) -> Result<Slowing, Fault> {
    // Only honey acts on a player that flies.
    if b.flying && !b.sinking || b.spectator || paths.is_empty() {
        return Ok(Slowing::default());
    }
    pose::geometry(catalog, b.pose, b.feet)?;
    let feet = stuck(facts, state(source, floor(b.feet))?);
    if walked.clear(source, facts, catalog, paths, b.pose) {
        return Ok(Slowing::default());
    }
    let mut ctx = *ctx;
    let mut seen = CellSet::new();
    let mut last: Option<Slowed> = None;
    let mut powder_snow = false;
    let mut drifts = Vec::new();
    let mut honey = None;
    let visits = walked.visits(catalog, paths, b.pose);
    visits.replay(&mut |v: &Visit| {
        if seen.contains(&v.position) {
            return Ok(());
        }
        let s = state(source, v.position)?;
        let inside = facts.player.inside(s).kind;
        if let InsideKind::Honey | InsideKind::Rising | InsideKind::Dragging = inside {
            seen.insert(v.position);
            // Once: the first block leaves it too slow for the next.
            if b.sinking
                && honey.is_none()
                && inside == InsideKind::Honey
                && beside(b.feet, catalog[b.pose as usize].width, v.position)
            {
                honey = Some(v.position);
                ctx.fall_distance = 0.0;
            }
            drifts.push((v.position, inside, v.precise()));
            return Ok(());
        }
        if b.flying {
            return Ok(());
        }
        let kind = stuck(facts, s);
        let hit = match kind {
            Stuck::None => false,
            Stuck::Cobweb => true,
            Stuck::BerryBush => !b.unpricked,
            Stuck::PowderSnow => {
                collide::inside_shape(&facts.shapes, s, v.position, &ctx, &v.body, v.delta)
            }
        };
        let multiplier = rules::player_contact(
            if hit { kind } else { Stuck::None },
            b.weaving,
            feet == Stuck::PowderSnow,
            false,
        );
        if hit {
            seen.insert(v.position);
            powder_snow |= kind == Stuck::PowderSnow;
        }
        let kept = b.snowproof && kind == Stuck::PowderSnow;
        if let Some(m) = multiplier.filter(|_| !kept) {
            last = Some(Slowed {
                position: v.position,
                state: s,
                multiplier: m,
            });
            ctx.fall_distance = 0.0;
        }
        Ok(())
    })?;
    Ok(Slowing {
        multiplier: last.map(|l| l.multiplier),
        last,
        powder_snow,
        drifts,
        honey,
    })
}

/// A contact the burning rules order: fire, soul fire, lava (also a
/// cauldron's), water, and the powder snow or cauldron in a cell, which a
/// burning body melts or lowers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Contact {
    Fire,
    SoulFire,
    PowderSnow([i32; 3]),
    Cauldron([i32; 3]),
    Lava,
    Water,
}

/// A hazard's damage source.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    HotFloor,
    Campfire,
    Cactus,
    SweetBerryBush,
    /// No damage of its own: the ticks of Wither it gives.
    WitherRose,
    /// None either: the ticks of Poison it gives a bee.
    Eyeblossom,
}

/// What a player's paths touched: immediate damage in order, the contacts
/// grouped by crossing step (for the burning rules), and whether any of it
/// keeps acting.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Touched {
    pub immediate: Vec<(Source, f64)>,
    pub steps: Vec<Vec<Contact>>,
    pub active: bool,
    /// Its way met water (`visitedFluidDuringMovement`).
    pub water: bool,
    /// Its middle went through a block that breaks a fall
    /// (`#fall_damage_resetting`).
    pub caught: bool,
}

/// `BlockBehaviour.entityInside` hazards for a player: magma (unless
/// careful), lit campfires, cactus, and grown berry bushes while moving.
pub fn hazard(
    facts: &Facts,
    state: u16,
    careful: bool,
    movement: [f64; 3],
) -> Option<(Source, f64)> {
    const THRESHOLD: f64 = 0.003000000026077032;
    match facts.player.hazard(state)? {
        Hazard::Magma if !careful => Some((Source::HotFloor, 1.0)),
        Hazard::Campfire(amount) if amount > 0.0 => Some((Source::Campfire, amount)),
        Hazard::Cactus => Some((Source::Cactus, 1.0)),
        Hazard::Berry(age) if age > 0 => (movement[0].abs() >= THRESHOLD
            || movement[2].abs() >= THRESHOLD)
            .then_some((Source::SweetBerryBush, 1.0)),
        Hazard::WitherRose(ticks) => Some((Source::WitherRose, ticks)),
        Hazard::Eyeblossom(ticks) => Some((Source::Eyeblossom, ticks)),
        _ => None,
    }
}

/// Facts about the player a contact sample needs beyond its body.
#[derive(Clone, Copy, Debug)]
pub struct Toucher {
    pub body: Body,
    pub grounded: bool,
    pub careful: bool,
    pub known_movement: [f64; 3],
    pub support_state: u16,
}

pub(super) fn fluid_hit(
    source: &dyn BlockSource,
    facts: &Facts,
    s: u16,
    p: [i32; 3],
    body: &Aabb,
    delta: [f64; 3],
) -> Result<Option<Contact>, Fault> {
    let fluid = facts.fluid(s);
    if fluid.kind == EMPTY {
        return Ok(None);
    }
    let above = facts.fluid(state(source, [p[0], p[1] + 1, p[2]])?);
    let height = if above.kind == fluid.kind {
        1.0
    } else {
        fluid.height as f64
    };
    let (x, y, z) = (p[0] as f64, p[1] as f64, p[2] as f64);
    let cell = Aabb {
        min: [x, y, z],
        max: [x + 1.0, y + height, z + 1.0],
    };
    Ok(
        collided_along(body, delta, &[cell]).then_some(if fluid.kind == LAVA {
            Contact::Lava
        } else {
            Contact::Water
        }),
    )
}

/// `Entity.onInsideBlock`: whether the middle of a body on its way through the
/// `#fall_damage_resetting` block `s` passes it; those fill their cells.
pub(in crate::physics) fn breaks_fall(facts: &Facts, s: u16, v: &Visit) -> bool {
    let middle = |b: &Aabb| {
        [
            (b.min[0] + b.max[0]) / 2.0,
            b.min[1],
            (b.min[2] + b.max[2]) / 2.0,
        ]
    };
    facts.player.climb(s).breaks_fall && {
        let from = middle(&v.body);
        ray::through(
            v.position,
            from,
            std::array::from_fn(|i| from[i] + v.delta[i]),
        )
    }
}

/// The fire, fluid and hazard contacts along `paths` in order
/// (`checkInsideBlocks` and `stepOn`'s support hazard).
pub fn touched(
    source: &dyn BlockSource,
    facts: &Facts,
    catalog: &[Dimensions],
    paths: &[Path],
    ctx: &Context,
    t: &Toucher,
) -> Result<Touched, Fault> {
    touched_walked(source, facts, catalog, paths, &Walked::new(), ctx, t)
}

/// `touched` over the visits `walked` keeps for the paths (walked on first
/// use).
pub fn touched_walked(
    source: &dyn BlockSource,
    facts: &Facts,
    catalog: &[Dimensions],
    paths: &[Path],
    walked: &Walked,
    ctx: &Context,
    t: &Toucher,
) -> Result<Touched, Fault> {
    let b = &t.body;
    if b.spectator || paths.is_empty() {
        return Ok(Touched::default());
    }
    pose::geometry(catalog, b.pose, b.feet)?;
    let feet = stuck(facts, state(source, floor(b.feet))?);
    let support = hazard(facts, t.support_state, t.careful, t.known_movement);
    let hot = t.grounded && matches!(support, Some((Source::HotFloor, _)));
    let mut out = Touched {
        immediate: if hot {
            vec![support.expect("hot floor")]
        } else {
            Vec::new()
        },
        steps: Vec::new(),
        active: hot,
        ..Touched::default()
    };
    if walked.clear(source, facts, catalog, paths, b.pose) {
        return Ok(out);
    }
    let mut ctx = *ctx;
    let mut seen = CellSet::new();
    let mut step: Option<u32> = None;
    let mut current: Vec<Contact> = Vec::new();
    let visits = walked.visits(catalog, paths, b.pose);
    visits.replay(&mut |v: &Visit| {
        if seen.contains(&v.position) {
            return Ok(());
        }
        let s = state(source, v.position)?;
        if facts.flags(s) & crate::facts::AIR != 0 {
            return Ok(());
        }
        let inside = facts.player.inside(s);
        let block_hit = match &inside.shape {
            InsideShape::Full => true,
            InsideShape::Context => {
                collide::inside_shape(&facts.shapes, s, v.position, &ctx, &v.body, v.delta)
            }
            InsideShape::Boxes(boxes) => {
                let placed: Vec<Aabb> = boxes
                    .iter()
                    .map(|b| b.moved(v.position.map(|c| c as f64)))
                    .collect();
                collided_along(&v.body, v.delta, &placed)
            }
        };
        let fluid = fluid_hit(source, facts, s, v.position, &v.body, v.delta)?;
        // Bees are among the few berry bushes spare, and the only ones an
        // eyeblossom does not.
        let request =
            hazard(facts, s, t.careful, t.known_movement).filter(|(source, _)| match source {
                Source::SweetBerryBush => !t.body.unpricked,
                Source::Eyeblossom => t.body.unpricked,
                _ => true,
            });
        if !block_hit && fluid.is_none() {
            return Ok(());
        }
        match step {
            Some(current_step) if current_step == v.step => {}
            None => step = Some(v.step),
            Some(_) => {
                out.steps.push(std::mem::take(&mut current));
                step = Some(v.step);
            }
        }
        if block_hit {
            match inside.kind {
                InsideKind::Fire => current.push(Contact::Fire),
                InsideKind::SoulFire => current.push(Contact::SoulFire),
                InsideKind::PowderSnow => current.push(Contact::PowderSnow(v.position)),
                InsideKind::LavaCauldron => current.push(Contact::Lava),
                InsideKind::Cauldron => current.push(Contact::Cauldron(v.position)),
                _ => {}
            }
        }
        if let Some(f) = fluid {
            out.water |= f == Contact::Water;
            current.push(f);
        }
        out.caught |= block_hit && breaks_fall(facts, s, v);
        if block_hit
            && let Some(r) = request
            && r.0 != Source::HotFloor
        {
            out.immediate.push(r);
        }
        seen.insert(v.position);
        out.active = out.active
            || block_hit
                && matches!(
                    inside.kind,
                    InsideKind::Fire | InsideKind::SoulFire | InsideKind::LavaCauldron
                )
            || !out.immediate.is_empty();
        let slow = rules::player_contact(
            if block_hit {
                stuck(facts, s)
            } else {
                Stuck::None
            },
            b.weaving,
            feet == Stuck::PowderSnow,
            false,
        );
        if slow.is_some() && !b.flying {
            ctx.fall_distance = 0.0;
        }
        Ok(())
    })?;
    if step.is_some() {
        out.steps.push(current);
    }
    Ok(out)
}

/// Whether any cell the body covers holds powder snow (every cell must be
/// readable).
pub fn powder_snow(source: &dyn BlockSource, facts: &Facts, b: &Aabb) -> Result<bool, Fault> {
    const E: f64 = 9.999999747378752e-6;
    let lo: [f64; 3] = std::array::from_fn(|i| b.min[i] + E);
    let hi: [f64; 3] = std::array::from_fn(|i| b.max[i] - E);
    if !(0..3).all(|i| lo[i] < hi[i]) {
        return Err(Fault::Limit("environment_body_limit"));
    }
    let a = lo.map(|v| v.floor() as i32);
    let z = hi.map(|v| v.floor() as i32);
    let count: i64 = (0..3).map(|i| (z[i] - a[i] + 1) as i64).product();
    if !(1..=crate::physics::sweep::MAX_CELLS).contains(&count) {
        return Err(Fault::Limit("environment_body_limit"));
    }
    let mut found = false;
    for x in a[0]..=z[0] {
        for y in a[1]..=z[1] {
            for zz in a[2]..=z[2] {
                if stuck(facts, state(source, [x, y, zz])?) == Stuck::PowderSnow {
                    found = true;
                }
            }
        }
    }
    Ok(found)
}
