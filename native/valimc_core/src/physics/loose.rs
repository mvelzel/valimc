//! What the bodies without a will share: an item, an experience orb, a primed
//! TNT and a falling block move with `Entity.move` (collision with the blocks
//! and border, bounce, block speed), and the blocks they passed act on them
//! (`applyEffectsFromBlocks`, `passage`) before their own tick slows them.

use super::aabb::Aabb;
use super::border::Border;
use super::collide::{collide_with, colliders, scan_cells, Collider, Extra};
use super::facts::Facts;
use super::item::ItemFault;
use super::passage::{pass, Kind, Passed, Passer};
use super::player::contacts::{stuck, Touched};
use super::player::paths;
use super::player::pose::Dimensions;
use super::player::rules::Stuck;
use super::projectile::{normalize, scale};
use super::ray::meets;
use super::response::{respond, Response};
use super::source::{BlockSource, Unreadable};
use super::support::{motion_at, on_pos, supporting};
use super::table::Context;

#[inline]
pub(super) fn f32r(v: f64) -> f64 {
    v as f32 as f64
}

/// The most cells one body's movement scan reads (the server's bound, not
/// vanilla's).
pub(super) const MAX_SCAN: u64 = 1024;
const MAX_HORIZONTAL: f64 = 30_000_000.0;

pub(super) fn bounded(v: [f64; 3]) -> bool {
    v.iter().all(|c| c.abs() <= 64.0)
}

pub(super) fn position_ok(p: [f64; 3]) -> bool {
    p[0].abs() <= MAX_HORIZONTAL && p[2].abs() <= MAX_HORIZONTAL && p[1].abs() <= 1_000_128.0
}

/// What a tick did to a body besides moving it, for its owner to show.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Met {
    /// Whether it slid down honey (a sound and particles, by chance).
    pub slid: bool,
    /// The block it bounced on and where that is.
    pub bounced: Option<([i32; 3], u16)>,
    /// The open tops of bubble columns it was in.
    pub bubbles: Vec<[i32; 3]>,
    /// The speed it touched water with (`doWaterSplashEffect`).
    pub splash: Option<[f64; 3]>,
}

/// A body's move: the world, its size and how it falls.
pub(super) struct Mover<'a> {
    pub source: &'a dyn BlockSource,
    pub facts: &'a Facts,
    pub border: Option<&'a Border>,
    pub size: Dimensions,
    pub gravity: f64,
    /// How far under its feet the block lies that slows it
    /// (`getBlockPosBelowThatAffectsMyMovement`).
    pub reach: f32,
    pub falling_block: bool,
}

/// Where a move took a body and how fast it goes on, before its own drag.
pub(super) struct Moved {
    pub position: [f64; 3],
    pub velocity: [f64; 3],
    pub actual: [f64; 3],
    pub on_ground: bool,
    /// The friction of the block that slows it.
    pub friction: f32,
    /// The block it landed on and how far it had fallen (`fallOn`), if it did.
    pub fell: Option<(u16, f64)>,
    pub touched: Touched,
}

fn square(v: [f64; 3]) -> f64 {
    v[0] * v[0] + v[1] * v[1] + v[2] * v[2]
}

impl Mover<'_> {
    pub fn body(&self, p: [f64; 3]) -> Aabb {
        let half = self.size.width / 2.0;
        Aabb {
            min: [p[0] - half, p[1], p[2] - half],
            max: [p[0] + half, p[1] + self.size.height, p[2] + half],
        }
    }

    fn context(&self, bottom: f64, fall: f64) -> Context {
        Context {
            entity: true,
            bottom,
            entity_present: true,
            falling_block: self.falling_block,
            fall_distance: fall,
            ..Context::default()
        }
    }

    fn shapes(
        &self,
        query: &Aabb,
        at: [f64; 3],
        fall: f64,
    ) -> Result<Vec<Collider<'_>>, ItemFault> {
        let extra = Extra {
            entities: Vec::new(),
            border: self.border.copied(),
            subject: [at[0], at[2]],
        };
        Ok(colliders(
            self.source,
            &self.facts.shapes,
            query,
            &self.context(at[1], fall),
            &extra,
        )?)
    }

    /// Whether `body` of a body at `at` is in a block or the border (`!noCollision`).
    pub fn blocked(&self, body: &Aabb, at: [f64; 3], fall: f64) -> Result<bool, ItemFault> {
        Ok(!self.shapes(&body.deflate(1.0e-7), at, fall)?.is_empty())
    }

    /// `Entity.moveTowardsClosestSpace` of a body at `at`: the velocity out of
    /// the block it is in, `draw` a `nextFloat` of 24 bits.
    pub fn out_of_block(
        &self,
        at: [f64; 3],
        velocity: [f64; 3],
        draw: u32,
    ) -> Result<[f64; 3], ItemFault> {
        let body = self.body(at);
        let middle = [at[0], (body.min[1] + body.max[1]) / 2.0, at[2]];
        let cell = middle.map(|c| c.floor() as i32);
        let inner: [f64; 3] = std::array::from_fn(|i| middle[i] - cell[i] as f64);
        let mut way = (1, 1.0f32);
        let mut closest = f64::MAX;
        for (axis, step) in [(2, -1), (2, 1), (0, -1), (0, 1), (1, 1)] {
            let mut p = cell;
            p[axis] += step;
            let state = self
                .source
                .state(p[0], p[1], p[2])
                .ok_or(ItemFault::Unreadable(p))?;
            let shape = self.facts.shapes.shape(state, p, &Context::default());
            if shape.shape.full_block && shape.offset == [0.0; 3] {
                continue;
            }
            let distance = if step > 0 {
                1.0 - inner[axis]
            } else {
                inner[axis]
            };
            if distance < closest {
                closest = distance;
                way = (axis, step as f32);
            }
        }
        let speed = (draw & 0xff_ffff) as f32 / 16_777_216.0 * 0.2f32 + 0.1f32;
        let mut out = velocity.map(|c| c * 0.75);
        out[way.0] = (way.1 * speed) as f64;
        Ok(out)
    }

    /// The friction of the block under a body at `at`.
    pub fn friction(&self, support: Option<[i32; 3]>, at: [f64; 3]) -> Result<f32, ItemFault> {
        let below = on_pos(self.source, self.facts, support, at, self.reach)?;
        Ok(motion_at(self.source, self.facts, below)?.friction)
    }

    /// `Entity.move` by `velocity` from `from`, then `applyEffectsFromBlocks`.
    /// `stuck` slows the move and is used up; the blocks it passes set it anew.
    /// `fall` is how far it has fallen, before and after, and `wet` whether it
    /// is in water, where it falls no further.
    pub fn travel(
        &self,
        from: [f64; 3],
        velocity: [f64; 3],
        stuck: &mut [f64; 3],
        fall: &mut f64,
        wet: bool,
        met: &mut Met,
    ) -> Result<Moved, ItemFault> {
        let (source, facts) = (self.source, self.facts);
        let mut velocity = velocity;
        let mut requested = velocity;
        if square(*stuck) > 1.0e-7 {
            requested = std::array::from_fn(|i| requested[i] * stuck[i]);
            *stuck = [0.0; 3];
            velocity = [0.0; 3];
        }
        let b = self.body(from);
        let swept = b.expand_towards(requested);
        if !bounded(requested) || scan_cells(&swept) > MAX_SCAN {
            return Err(ItemFault::Limit);
        }
        let shapes = self.shapes(&swept, from, *fall)?;
        let actual = collide_with(&b, &shapes, requested);
        let to = translated(from, requested, actual);
        if !position_ok(to) {
            return Err(ItemFault::Limit);
        }
        let vertical = requested[1] != actual[1];
        let on_ground = vertical && requested[1] < 0.0;
        if *fall != 0.0 && breaks_fall(source, facts, from, actual)? {
            *fall = 0.0;
        }
        let support = if on_ground {
            let ctx = self.context(to[1], *fall);
            supporting(source, facts, &self.body(to), to, actual, &ctx)?
        } else {
            None
        };
        let legacy = on_pos(source, facts, support, to, 0.2f32)?;
        let under = source
            .state(legacy[0], legacy[1], legacy[2])
            .ok_or(ItemFault::Unreadable(legacy))?;
        let ground = *facts.motion(under);
        // `checkFallDamage`.
        if !wet && actual[1] < 0.0 {
            *fall -= f32r(actual[1]);
        }
        let mut fell = None;
        if on_ground {
            fell = (*fall > 0.0).then_some((under, *fall));
            *fall = 0.0;
        }
        let slows = on_pos(source, facts, support, to, self.reach)?;
        let below = *motion_at(source, facts, slows)?;
        let feet = *motion_at(source, facts, to.map(|c| c.floor() as i32))?;
        let speed = if feet.speed_override || feet.speed_factor != 1.0 {
            feet.speed_factor
        } else {
            below.speed_factor
        } as f64;
        let response = respond(
            velocity,
            actual[1],
            &Response {
                x_collision: (requested[0] - actual[0]).abs() >= 9.999999747378752e-6,
                z_collision: (requested[2] - actual[2]).abs() >= 9.999999747378752e-6,
                vertical_collision: vertical,
                below: on_ground,
                block_bounciness: f32r(ground.bounciness as f64 * f32r(0.8)),
                block_suppresses_bounce: ground.suppresses_bounce,
                gravity: self.gravity,
                ..Response::default()
            },
        );
        if response.bounced {
            met.bounced = Some((slows, under));
        }
        let [vx, vy, vz] = response.velocity;
        let mut velocity = [vx * speed, vy, vz * speed];
        let mut recorded = Vec::new();
        paths::record(&mut recorded, from, actual, requested);
        let visited = paths::collect(&recorded, from, to);
        let mut passed = Passed::default();
        let touched = pass(
            source,
            facts,
            &mut Passer {
                position: to,
                size: self.size,
                on_ground,
                fall: *fall,
                on: on_ground.then_some(under),
                driven: false,
                kind: Kind::Entity,
                velocity: &mut velocity,
                stuck,
            },
            &visited,
            &mut passed,
        )?;
        met.slid = passed.slid;
        if passed.caught {
            *fall = 0.0;
        }
        met.bubbles = passed.bubbles;
        Ok(Moved {
            position: to,
            velocity,
            actual,
            on_ground,
            friction: below.friction,
            fell,
            touched,
        })
    }
}

/// Whether a move of a block or more from `from` meets water or a block that
/// breaks a fall (`#fall_damage_resetting`), as `Entity.move` looks for them.
pub(super) fn breaks_fall(
    source: &dyn BlockSource,
    facts: &Facts,
    from: [f64; 3],
    actual: [f64; 3],
) -> Result<bool, Unreadable> {
    let far = square(actual);
    if far < 1.0 {
        return Ok(false);
    }
    let ahead = scale(normalize(actual), far.sqrt().min(8.0));
    let end = std::array::from_fn(|i| from[i] + ahead[i]);
    meets(source, facts, from, end, &|s| {
        facts.player.climb(s).climbable
            || matches!(stuck(facts, s), Stuck::Cobweb | Stuck::BerryBush)
    })
}

/// `Entity.move`'s position update: a movement too small to register keeps
/// the position.
pub(super) fn translated(position: [f64; 3], requested: [f64; 3], actual: [f64; 3]) -> [f64; 3] {
    let length = square(actual);
    if length > 1.0e-7 || square(requested) - length < 1.0e-7 {
        std::array::from_fn(|i| position[i] + actual[i])
    } else {
        position
    }
}
