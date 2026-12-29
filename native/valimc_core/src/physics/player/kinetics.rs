//! The player's server-side velocity (vanilla `Player.travel` from the
//! server's view): an accepted move packet's jump, collision and restitution,
//! and the server's own tick — currents, fluid controls, swimming steering,
//! climbing, sneaking at edges, collision, restitution, dry or fluid travel —
//! with the contacts the moves passed. It never moves the accepted position.

use super::contacts::{self, Body, Slowing, Touched, Toucher};
use super::paths::{self, Paths};
use super::pose;
use super::rules::{self, Air, EPSILON, FluidControls, FluidMotion, SneakEdges, Step};
use super::{Fault, Motion, Player, World};
use crate::BlockAt;
use crate::physics::aabb::Aabb;
use crate::physics::facts::{EMPTY, InsideKind};
use crate::physics::fluid::{self, Depths, Pushed};
use crate::physics::passage;
use crate::physics::response::{self, Response};
use crate::physics::stride::{self, Going, Heard, Stride, Trod};
use crate::physics::support;

/// `getOnPos(0.500001F)`'s offset below the feet.
const BELOW: f32 = 0.500001;

fn add(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
}

fn sub(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
}

fn union(a: Aabb, b: Aabb) -> Aabb {
    Aabb::new(
        std::array::from_fn(|i| a.min[i].min(b.min[i])),
        std::array::from_fn(|i| a.max[i].max(b.max[i])),
    )
}

/// What a body stands on: the movement facts below and at the feet, the
/// supporting block, and the legacy landing block.
pub struct Material {
    pub below: crate::physics::facts::Motion,
    pub feet: crate::physics::facts::Motion,
    pub support: Option<([i32; 3], u16)>,
    pub below_position: [i32; 3],
    pub legacy: ([i32; 3], u16),
}

impl World<'_> {
    /// The footing of `body` at `position` (the kernel's supporting block
    /// and `getOnPos` lookups) with its movement facts.
    pub fn material(
        &self,
        body: &Aabb,
        position: [f64; 3],
        ctx: &crate::physics::Context,
    ) -> Result<Material, Fault> {
        let support = support::supporting(self.source, self.facts, body, position, [0.0; 3], ctx)?;
        self.footing(support, position)
    }

    /// The footing after a move (`setOnGroundWithMovement`, VMC-043d): the
    /// supporting block only when grounded, found with the move's
    /// `movement` (the slab moved back when it finds nothing under it).
    pub fn material_moved(
        &self,
        body: &Aabb,
        position: [f64; 3],
        grounded: Option<[f64; 3]>,
        ctx: &crate::physics::Context,
    ) -> Result<Material, Fault> {
        let support = match grounded {
            Some(movement) => {
                support::supporting(self.source, self.facts, body, position, movement, ctx)?
            }
            None => None,
        };
        self.footing(support, position)
    }

    /// The footing at `position` on what holds it up, though that be past its
    /// edge by now; what lies below where that cannot be read.
    fn held(&self, support: Option<[i32; 3]>, position: [f64; 3]) -> Result<Material, Fault> {
        self.footing(support, position)
            .or_else(|_| self.footing(None, position))
    }

    fn footing(&self, support: Option<[i32; 3]>, position: [f64; 3]) -> Result<Material, Fault> {
        let below = support::on_pos(self.source, self.facts, support, position, BELOW)?;
        let legacy = support::on_pos(self.source, self.facts, support, position, 0.2)?;
        let feet = position.map(|v| v.floor() as i32);
        let cell = |p: [i32; 3]| -> Result<([i32; 3], u16), Fault> { Ok((p, self.state(p)?)) };
        let below_cell = cell(below)?;
        let feet_cell = cell(feet)?;
        Ok(Material {
            below: *self.facts.motion(below_cell.1),
            feet: *self.facts.motion(feet_cell.1),
            support: support.map(cell).transpose()?,
            below_position: below,
            legacy: cell(legacy)?,
        })
    }

    /// The water and lava depths over a body (at most `sweep::MAX_CELLS`).
    pub fn depths(&self, body: &Aabb) -> Result<Depths, Fault> {
        self.fluid_bounded(body)?;
        let found = fluid::contacts(self.source, self.facts, body)?
            .ok_or(Fault::Limit("invalid_fluid_box"))?;
        Ok(fluid::depths(&found))
    }

    /// Whether the eye is under water and lava.
    pub fn eyes(&self, body: &Aabb, eye: [f64; 3]) -> Result<(bool, bool), Fault> {
        self.fluid_bounded(body)?;
        fluid::eyes(self.source, self.facts, body, eye)?.ok_or(Fault::Limit("invalid_fluid_box"))
    }

    fn any_liquid(&self, body: &Aabb) -> Result<bool, Fault> {
        self.fluid_bounded(body)?;
        fluid::any_liquid(self.source, self.facts, body)?.ok_or(Fault::Limit("invalid_fluid_box"))
    }

    pub(crate) fn fluid_bounded(&self, b: &Aabb) -> Result<(), Fault> {
        const INSET: f64 = 0.001;
        if !(b.max[0] - b.min[0] > 2.0 * INSET
            && b.max[1] - b.min[1] > 2.0 * INSET
            && b.max[2] - b.min[2] > 2.0 * INSET)
        {
            return Err(Fault::Limit("invalid_fluid_box"));
        }
        let cells: i64 = (0..3)
            .map(|i| ((b.max[i] - INSET).ceil() as i64 - 1) - (b.min[i] + INSET).floor() as i64 + 1)
            .product();
        if cells > crate::physics::sweep::MAX_CELLS {
            return Err(Fault::Limit("fluid_scan_limit"));
        }
        Ok(())
    }

    /// The player's push by currents and its depths (`FluidCurrents.sample`).
    fn currents(
        &self,
        body: &Aabb,
        velocity: [f64; 3],
        pushed: bool,
    ) -> Result<(Depths, [f64; 3]), Fault> {
        if !rules::bounded(velocity, 64.0) {
            return Err(Fault::Limit("invalid_fluid_current"));
        }
        self.fluid_bounded(body)?;
        let (d, v) = fluid::current(
            self.source,
            self.facts,
            body,
            velocity,
            pushed,
            self.fast_lava,
            Pushed::Player,
        )?
        .ok_or(Fault::Limit("invalid_fluid_box"))?;
        if !rules::bounded(v, 64.0) {
            return Err(Fault::Limit("fluid_velocity_limit"));
        }
        Ok((d, v))
    }

    /// Whether `body` (offset by an escape) is free of colliders and fluid.
    pub(crate) fn free(
        &self,
        body: &Aabb,
        ctx: &crate::physics::Context,
        subject: [f64; 3],
    ) -> Result<bool, Fault> {
        Ok(!self.colliding(body, ctx, [subject[0], subject[2]])? && !self.any_liquid(body)?)
    }
}

/// A packet's or tick's effect on the player's velocity and state.
#[derive(Clone, Debug, PartialEq)]
pub struct Kinetics {
    pub velocity: [f64; 3],
    pub physical_ground: bool,
    pub settled: bool,
    /// The block it bounced on and where that is (`Block.bounceOn`).
    pub bounced: Option<([i32; 3], u16)>,
    pub water: bool,
    pub lava: bool,
    pub reset_fall: bool,
    /// A glider that does not fall fast has fallen a block at most
    /// (`checkFallDistanceAccumulation`).
    pub slow_fall: bool,
    /// Whether the player still glides (VMC-046e), and the damage of the wall
    /// it flew into.
    pub gliding: bool,
    pub wall: f64,
    pub stuck_multiplier: [f64; 3],
    pub paths: Paths,
    /// The tick's fire, fluid and hazard contacts (none for a packet).
    pub touched: Touched,
    /// The honey block the tick slid down.
    pub honey: Option<[i32; 3]>,
    /// The open tops of the bubble columns it was in.
    pub bubbles: Vec<[i32; 3]>,
    /// What the move sounded like, and the way after it (VMC-042d).
    pub heard: Option<Heard>,
    pub stride: Stride,
    /// The volume of the splash it entered water with (`doWaterSplashEffect`):
    /// after a packet's move, or as a tick begins.
    pub splash: Option<f32>,
    /// Whether it touches water after it, as the server knows.
    pub wet: bool,
    /// What held the player up where its tick began.
    pub stood: Option<[i32; 3]>,
}

/// `PlayerKinetics.apply_result`: the motion after a packet's or tick's
/// kinetics.
pub fn apply(motion: &Motion, k: &Kinetics) -> Motion {
    let mut m = motion.clone();
    m.velocity = k.velocity;
    m.physical_ground = k.physical_ground;
    m.settled = k.settled;
    m.paths = k.paths.clone();
    m.stuck_multiplier = k.stuck_multiplier;
    m.stride = k.stride;
    m.wet = Some(k.wet);
    if k.reset_fall {
        m.fall_distance = 0.0;
    } else if k.slow_fall {
        m.fall_distance = m.fall_distance.min(1.0);
    }
    m
}

impl Player {
    /// The player's collision context at `bottom` with fall distance `fall`.
    pub fn context(&self, fall: f64, bottom: f64) -> crate::physics::Context {
        crate::physics::Context {
            entity: true,
            bottom,
            descending: self.shift,
            placement: false,
            entity_present: true,
            fall_distance: fall,
            falling_block: false,
            powder_snow_walkable: false,
            lava_walker: false,
            noclip: None,
        }
    }

    pub fn spectator(&self) -> bool {
        self.mode == super::Mode::Spectator
    }

    /// Whether a glider goes on gliding (`LivingEntity.canGlide`, VMC-046e):
    /// off the ground as its client says, wearing what it glides with,
    /// without Levitation or creative flight.
    fn keeps_gliding(&self) -> bool {
        self.gliding
            && self.glider
            && !self.motion.on_ground
            && !self.flying
            && self.levitation.is_none()
    }

    /// Whether it still glides after its tick at `position`: something to
    /// climb there ends it, except in a fluid.
    pub fn glides_on(&self, w: &World, body: &Aabb, position: [f64; 3]) -> Result<bool, Fault> {
        if !self.keeps_gliding() {
            return Ok(false);
        }
        if !self.climb_contact(w, position, true)?.0 {
            return Ok(true);
        }
        let depths = w.depths(body)?;
        Ok(depths.water > 0.0 || depths.lava > 0.0)
    }

    /// The velocity its firework rockets leave it with before the tick.
    fn boosted(&self) -> [f64; 3] {
        let rockets = if self.gliding { self.rockets } else { 0 };
        (0..rockets).fold(self.motion.velocity, |v, _| {
            rules::rocket_boost(v, self.pitch, self.yaw)
        })
    }

    fn jump_held(&self) -> bool {
        self.loaded && self.jump_pressed
    }

    fn swimming_candidate(&self) -> bool {
        self.motion.swimming || self.sprint
    }

    /// `maxUpStep`.
    pub fn step_height(&self) -> f32 {
        self.attributes.step_height as f32
    }

    /// `getEffectiveGravity` at a vertical speed.
    fn gravity(&self, vy: f64) -> f64 {
        rules::gravity(self.attributes.gravity, vy, self.slow_falling)
    }

    /// `jumpFromGround` off a block of this jump `factor`.
    fn jump(&self, v: [f64; 3], factor: f64) -> Result<[f64; 3], Fault> {
        let strength = self.attributes.jump_strength;
        rules::jump(v, strength, factor, self.sprint, self.yaw, self.jump_boost)
    }

    /// Whether a packet's move is a jump: the server has it on the ground,
    /// and its client in the air and rising.
    pub fn jumping(&self, dy: f64, flags: u8) -> bool {
        self.motion.stride.ground && flags & 1 == 0 && dy > 0.0
    }

    /// The splash of coming into water with `velocity`; none before the first
    /// tick, nor of a spectator.
    fn splash(&self, water: bool, velocity: [f64; 3]) -> Option<f32> {
        (water && self.motion.wet == Some(false) && !self.spectator())
            .then(|| stride::stroke(velocity, 0.2))
    }

    /// Consume the slowing multiplier before collision (`makeStuckInBlock`).
    pub fn prepare_move(&self, requested: [f64; 3], velocity: [f64; 3]) -> Result<Step, Fault> {
        if self.spectator() {
            return Ok(Step {
                requested,
                velocity,
                multiplier: self.motion.stuck_multiplier,
            });
        }
        let step = rules::stuck_prepare(requested, velocity, self.motion.stuck_multiplier)?;
        if !rules::bounded(step.requested, 64.0) {
            return Err(Fault::Limit("kinetic_query_limit"));
        }
        Ok(step)
    }

    /// Where a move leaves the player: blocked tiny moves do not move it.
    pub fn physical_position(&self, actual: [f64; 3], requested: [f64; 3]) -> [f64; 3] {
        if self.spectator() || paths::records(actual, requested) {
            add(self.position, actual)
        } else {
            self.position
        }
    }

    /// The box a packet's or tick's collision work may read: the moves with
    /// and without a jump, an escape, a margin and the retained paths.
    pub fn query_box(
        &self,
        catalog: &[pose::Dimensions],
        body: &Aabb,
        jumping: bool,
    ) -> Result<Aabb, Fault> {
        let limit = Fault::Limit("kinetic_query_limit");
        let v = self.boosted();
        if !rules::bounded(v, 64.0) {
            return Err(limit);
        }
        let jump_v = if jumping {
            self.jump(v, 1.0).map_err(|_| limit)?
        } else {
            v
        };
        if !rules::bounded(jump_v, 64.0) {
            return Err(limit);
        }
        let scaled = self.prepare_move(v, v).map_err(|_| limit)?;
        let scaled_jump = self.prepare_move(jump_v, jump_v).map_err(|_| limit)?;
        let escape = [2.0 * v[0], v[1] + 0.6000000238418579, 2.0 * v[2]];
        if !rules::bounded(escape, 64.0) {
            return Err(limit);
        }
        let margin = if self.swimming_candidate() {
            0.25
        } else {
            0.125
        };
        // A glide turns up to a tenth of the speed to the look (VMC-046e).
        let margin = if self.gliding {
            margin + 0.25 * (1.0 + v.iter().fold(0.0, |m: f64, c| m.max(c.abs())))
        } else {
            margin
        };
        let b = union(
            union(
                union(body.expand_towards(v), body.expand_towards(jump_v)),
                body.expand_towards(scaled.requested),
            ),
            body.expand_towards(scaled_jump.requested),
        )
        .expand_towards([0.0, self.step_height().max(0.6) as f64, 0.0])
        .expand_towards([0.0, -(BELOW as f64), 0.0]);
        let b = union(b, body.expand_towards(escape)).inflate(margin);
        paths::enclose(catalog, &self.motion.paths, b)
    }

    /// The move after slowing and sneaking at an edge.
    pub fn prepare_collision(
        &self,
        w: &World,
        requested: [f64; 3],
        velocity: [f64; 3],
        body: &Aabb,
        on_ground: bool,
        fall: f64,
    ) -> Result<Step, Fault> {
        let step = self.prepare_move(requested, velocity)?;
        let ctx = self.context(fall, self.position[1]);
        let subject = [self.position[0], self.position[2]];
        let (edge, _) = rules::sneak_edges(
            body,
            step.requested,
            &SneakEdges {
                flying: self.flying || self.spectator(),
                shift: self.shift,
                on_ground,
                fall_distance: fall,
                max_step: self.step_height() as f64,
                ..SneakEdges::default()
            },
            &mut |q| Ok(!w.colliding(q, &ctx, subject)?),
        )?;
        Ok(Step {
            requested: edge,
            ..step
        })
    }

    fn record_path(&self, from: [f64; 3], actual: [f64; 3], requested: [f64; 3]) -> Paths {
        let mut p = self.motion.paths.clone();
        if !self.spectator() {
            paths::record(&mut p, from, actual, requested);
        }
        p
    }

    /// The velocity after the collisions of a move, and what it bounced on:
    /// the block 0.2 under it decides, the cell is the one it stands on.
    fn response(
        &self,
        w: &World,
        velocity: [f64; 3],
        requested: [f64; 3],
        actual: [f64; 3],
        m: &Material,
    ) -> Result<([f64; 3], Option<BlockAt>), Fault> {
        if !rules::bounded(velocity, 64.0) {
            return Err(Fault::Limit("invalid_collision_response"));
        }
        let vertical = requested[1] != actual[1];
        let ground = w.facts.motion(m.legacy.1);
        let r = response::respond(
            velocity,
            actual[1],
            &Response {
                x_collision: (requested[0] - actual[0]).abs() >= EPSILON,
                z_collision: (requested[2] - actual[2]).abs() >= EPSILON,
                vertical_collision: vertical,
                below: vertical && requested[1] < 0.0,
                suppress_bounce: self.shift,
                block_suppresses_bounce: ground.suppresses_bounce,
                entity_bounciness: self.attributes.bounciness,
                block_bounciness: ground.bounciness as f64,
                gravity: self.gravity(velocity[1]),
                air_drag: rules::modified(0.98, self.attributes.air_drag_modifier),
            },
        );
        let on = (m.below_position, m.legacy.1);
        Ok((r.velocity, r.bounced.then_some(on)))
    }

    /// `v` slowed by what it stands on or in (`Player.getBlockSpeedFactor`:
    /// not in flight).
    fn slowed(&self, [x, y, z]: [f64; 3], m: &Material, gliding: bool) -> [f64; 3] {
        let factor = if self.flying || gliding {
            1.0
        } else if m.feet.speed_factor == 1.0 {
            m.below.speed_factor
        } else {
            m.feet.speed_factor
        };
        let factor = self.attributes.speed_factor(factor) as f64;
        [x * factor, y, z * factor]
    }

    /// `setOnGroundWithMovement` of a move that went `actual` of `requested`
    /// and left `body` at `moved`, where `found` would hold it up: its `way`
    /// with the ground it has after it.
    fn grounded(
        &self,
        w: &World,
        mut way: Stride,
        [requested, actual, moved]: [[f64; 3]; 3],
        body: &Aabb,
        found: Option<([i32; 3], u16)>,
    ) -> Result<Stride, Fault> {
        // A level move does not reach it.
        if requested[1] != 0.0 {
            way.ground = requested[1] < 0.0 && requested[1] != actual[1];
            way.support = match found {
                Some((p, _)) if way.ground => Some(p),
                // Past an edge, what it came down on.
                None if way.ground => {
                    let ctx = self.context(self.motion.fall_distance, moved[1]);
                    support::supporting(w.source, w.facts, body, moved, actual, &ctx)?
                }
                _ => None,
            };
        }
        // What held it up before it was put elsewhere is out of reach, and
        // never fails a move.
        way.support = way
            .support
            .filter(|p| w.source.state(p[0], p[1], p[2]).is_some());
        Ok(way)
    }

    /// `applyMovementEmissionAndPlaySound` of a move that went `actual` to
    /// `moved`: what it is heard as, and its `way` after it.
    fn tread(
        &self,
        w: &World,
        mut way: Stride,
        [actual, moved, velocity]: [[f64; 3]; 3],
        water: bool,
    ) -> Result<(Option<Heard>, Stride), Fault> {
        // `Player.getMovementEmission`: none in flight, nor sneaking on the ground.
        if self.flying || self.spectator() || way.ground && self.shift {
            return Ok((None, way));
        }
        let state = |p: [i32; 3]| w.source.state(p[0], p[1], p[2]);
        let cell = |p: [i32; 3]| (p, state(p).unwrap_or(0));
        let below = match way.support {
            Some(p) => p,
            None => support::on_pos(w.source, w.facts, None, moved, 1.0e-5)?,
        };
        let lower = support::on_pos(w.source, w.facts, way.support, moved, 0.2)?;
        let going = Going {
            actual,
            below: cell(below),
            lower: cell(lower),
            held: way.ground || self.pose == pose::CROUCHING && actual[1] == 0.0,
            swimming: self.motion.swimming,
            water,
        };
        let trod = stride::tread(w.facts, &mut way.walked, way.next, &going);
        if trod == Trod::Nothing {
            return Ok((None, way));
        }
        way.next = stride::next(way.walked);
        let step = (trod == Trod::Step).then(|| {
            let over = state([lower[0], lower[1] + 1, lower[2]]);
            (going.lower.1, over.unwrap_or(0))
        });
        let stroke = (water && trod != Trod::Silent).then(|| stride::stroke(velocity, 0.35));
        let heard = (trod != Trod::Silent).then_some(Heard { step, stroke });
        Ok((heard, way))
    }

    /// An accepted move packet's jump, collision and restitution.
    pub fn packet(
        &self,
        w: &World,
        destination: [f64; 3],
        actual: [f64; 3],
        flags: u8,
        body: &Aabb,
    ) -> Result<Kinetics, Fault> {
        let fall = self.motion.fall_distance;
        let requested = sub(destination, self.position);
        let before = w.material(body, self.position, &self.context(fall, self.position[1]))?;
        let water = match self.motion.wet {
            Some(wet) => wet,
            None => w.depths(body)?.water > 0.0,
        };
        // `jumpFromGround`, whatever it stands in.
        let velocity = if self.jumping(requested[1], flags) {
            let factor = if before.feet.jump_factor == 1.0 {
                before.below.jump_factor
            } else {
                before.feet.jump_factor
            } as f64;
            self.jump(self.motion.velocity, factor)?
        } else {
            self.motion.velocity
        };
        let step =
            self.prepare_collision(w, requested, velocity, body, self.motion.on_ground, fall)?;
        let moved = self.physical_position(actual, step.requested);
        let moved_body = body.moved(sub(moved, self.position));
        let after = w.material(&moved_body, moved, &self.context(fall, moved[1]))?;
        let after_fluid = w.depths(&moved_body)?;
        let (velocity, bounced) =
            self.response(w, step.velocity, step.requested, actual, &after)?;
        let way = [step.requested, actual, moved];
        let way = self.grounded(w, self.motion.stride, way, &moved_body, after.support)?;
        let (heard, stride) = self.tread(w, way, [actual, moved, velocity], water)?;
        let velocity = self.slowed(velocity, &w.held(way.support, moved)?, self.gliding);
        let entered = !water && after_fluid.water > 0.0;
        Ok(Kinetics {
            velocity,
            physical_ground: after.support.is_some(),
            settled: false,
            bounced,
            water: after_fluid.water > 0.0,
            lava: false,
            reset_fall: false,
            slow_fall: false,
            gliding: self.gliding,
            wall: 0.0,
            stuck_multiplier: step.multiplier,
            paths: self.record_path(self.position, actual, step.requested),
            touched: Touched::default(),
            honey: None,
            bubbles: Vec::new(),
            heard,
            splash: self.splash(entered, velocity),
            // What leaves water still touches it until its tick.
            wet: water || entered,
            // The client's word on the ground is the player's.
            stride: Stride {
                ground: flags & 1 != 0,
                ..stride
            },
            stood: None,
        })
    }

    /// `BubbleColumnBlock.entityInside` under the open: the columns that raise
    /// bubbles there (`Player.onAboveBubbleColumn`: not for one that flies).
    fn bubbles(&self, w: &World, met: &[([i32; 3], InsideKind, bool)]) -> Vec<[i32; 3]> {
        let mut tops = Vec::new();
        for &(p, kind, precise) in met {
            if kind != InsideKind::Honey && precise && !self.flying {
                let over = w.source.state(p[0], p[1] + 1, p[2]);
                if over.is_some_and(|over| passage::opened(w.facts, over, p)) {
                    tops.push(p);
                }
            }
        }
        tops
    }

    fn climb_contact(&self, w: &World, p: [f64; 3], gliding: bool) -> Result<(bool, bool), Fault> {
        contacts::climb(
            w.source,
            w.facts,
            p.map(|v| v.floor() as i32),
            self.flying,
            self.spectator(),
            gliding,
        )
    }

    /// One server tick of the player's velocity in `pose`.
    pub fn tick(
        &self,
        w: &World,
        catalog: &[pose::Dimensions],
        pose_id: u8,
    ) -> Result<Kinetics, Fault> {
        let motion = &self.motion;
        let reset_fall = self.slow_falling || self.levitation.is_some();
        // aiStep resets the fall distance before travel observations.
        let mut fall = if reset_fall {
            0.0
        } else {
            motion.fall_distance
        };
        let position = self.position;
        let geometry = pose::geometry(catalog, pose_id, position)?;
        let body = geometry.body;
        let before = w.material(&body, position, &self.context(fall, position[1]))?;
        // `checkSupportingBlock` where the client left it: past an edge, what
        // it stood on before.
        let stood = match before.support {
            _ if !motion.stride.ground => None,
            Some((p, _)) => Some(p),
            None if motion.known_movement == [0.0; 3] => motion.stride.support,
            None => {
                let ctx = self.context(fall, position[1]);
                let known = motion.known_movement;
                support::supporting(w.source, w.facts, &body, position, known, &ctx)?
            }
        };
        let held = Stride {
            support: stood,
            ..motion.stride
        };
        let touched = contacts::touched(
            w.source,
            w.facts,
            catalog,
            &paths::collect(&motion.paths, position, position),
            &self.context(fall, position[1]),
            &Toucher {
                body: Body {
                    pose: pose_id,
                    feet: position,
                    flying: self.flying,
                    spectator: self.spectator(),
                    weaving: self.weaving,
                    unpricked: false,
                    snowproof: false,
                    sinking: false,
                },
                grounded: motion.stride.ground,
                careful: self.shift,
                known_movement: motion.known_movement,
                support_state: before.legacy.1,
            },
        )?;
        let (depths, current) = w.currents(&body, self.boosted(), !self.flying)?;
        let in_fluid = !self.flying && (depths.water > 0.0 || depths.lava > 0.0);
        let controlled = if in_fluid {
            rules::fluid_controls(
                current,
                &FluidControls {
                    water: depths.water,
                    lava: depths.lava,
                    on_ground: motion.stride.ground,
                    jump: self.jump_held(),
                    shift: self.loaded && self.shift_pressed,
                    ..FluidControls::default()
                },
            )?
            .0
        } else {
            rules::normalize(current)
        };
        let slow_fall = self.gliding && controlled[1] > -0.5;
        if slow_fall {
            fall = fall.min(1.0);
        }
        let gliding = self.keeps_gliding();
        let steered = if motion.swimming && !self.flying && !self.spectator() {
            let jump = self.jump_held();
            let look = rules::look_y(self.pitch)?;
            let above = if look <= 0.0 || jump {
                false
            } else {
                let p = [
                    position[0].floor() as i32,
                    (position[1] + 1.0 - 0.1).floor() as i32,
                    position[2].floor() as i32,
                ];
                w.facts.fluid(w.state(p)?).kind != EMPTY
            };
            rules::swim_steer(controlled, look, true, jump, above, false)?
        } else {
            controlled
        };
        let (climbing, scaffolding) = if in_fluid {
            (false, false)
        } else {
            self.climb_contact(w, position, gliding)?
        };
        // `travelFallFlying`, which a ladder ends.
        let glides = gliding && !in_fluid && !climbing;
        let (velocity, climb_reset) = if glides {
            let gravity = self.gravity(steered[1]);
            let v = rules::glide(steered, self.pitch, self.yaw, gravity);
            if !rules::bounded(v, 64.0) {
                return Err(Fault::Limit("kinetic_velocity_limit"));
            }
            (v, false)
        } else {
            rules::climb_prepare(steered, climbing, self.shift, scaffolding)?
        };
        // Dry climbing clears the fall distance before collision contexts.
        if climb_reset {
            fall = 0.0;
        }
        let spectator = self.spectator();
        let step =
            self.prepare_collision(w, velocity, velocity, &body, motion.stride.ground, fall)?;
        let actual = w.displacement(
            &body,
            step.requested,
            &self.context(fall, position[1]),
            self.step_height(),
            spectator,
        )?;
        let moved = self.physical_position(actual, step.requested);
        let moved_body = body.moved(sub(moved, position));
        let after = w.material(&moved_body, moved, &self.context(fall, moved[1]))?;
        let (resolved, bounced) =
            self.response(w, step.velocity, step.requested, actual, &after)?;
        let way = [step.requested, actual, moved];
        let way = self.grounded(w, held, way, &moved_body, after.support)?;
        let water = depths.water > 0.0;
        let (heard, stride) = self.tread(w, way, [actual, moved, resolved], water)?;
        let resolved = self.slowed(resolved, &w.held(way.support, moved)?, gliding);
        let horizontal = (step.requested[0] - actual[0]).abs() >= EPSILON
            || (step.requested[2] - actual[2]).abs() >= EPSILON;
        let wall = if glides {
            rules::wall_damage(steered, resolved, horizontal)
        } else {
            0.0
        };
        let next = if glides {
            resolved
        } else if in_fluid {
            let gravity = self.gravity(velocity[1]);
            let climbing = if horizontal && depths.water > 0.0 {
                self.climb_contact(w, moved, gliding)?.0
            } else {
                false
            };
            let (v, escape) = rules::fluid_motion(
                resolved,
                &FluidMotion {
                    lava: depths.water <= 0.0,
                    gravity,
                    falling: velocity[1] <= 0.0,
                    on_ground: motion.stride.ground,
                    sprint: self.sprint,
                    dolphins_grace: self.dolphins_grace,
                    water_efficiency: self.attributes.water_efficiency,
                    horizontal_collision: horizontal,
                    climbable: climbing,
                    shallow: depths.lava <= 0.4,
                    escapes: self.jump_held() || motion.swimming,
                    old_y: position[1],
                    new_y: moved[1],
                    ..FluidMotion::default()
                },
            )?;
            let free = match escape {
                None => false,
                Some(offset) => w.free(
                    &body.moved(sub(moved, position)).moved(offset),
                    &self.context(fall, moved[1]),
                    position,
                )?,
            };
            rules::fluid_finish(v, escape, free)
        } else {
            let gravity = self.gravity(resolved[1]);
            let jump = self.jump_held();
            let climbing = if horizontal || jump {
                self.climb_contact(w, moved, gliding)?.0
            } else {
                false
            };
            let finished = rules::climb_finish(resolved, climbing, horizontal, jump)?;
            rules::air(
                finished,
                velocity[1],
                &Air {
                    on_ground: motion.stride.ground,
                    friction: after_friction(&before),
                    friction_modifier: self.attributes.friction_modifier,
                    air_drag_modifier: self.attributes.air_drag_modifier,
                    gravity,
                    levitation: self.levitation,
                    ..Air::default()
                },
                self.flying,
            )
        };
        if !rules::bounded(next, 64.0) {
            return Err(Fault::Limit("kinetic_velocity_limit"));
        }
        let recorded = self.record_path(position, actual, step.requested);
        let grounded = actual[1] != step.requested[1] && step.requested[1] < 0.0;
        let Slowing {
            multiplier,
            last,
            honey,
            drifts,
            ..
        } = contacts::slowing(
            w.source,
            w.facts,
            catalog,
            &paths::collect(&recorded, position, moved),
            &self.context(fall, moved[1]),
            &Body {
                pose: pose_id,
                feet: moved,
                flying: self.flying,
                spectator,
                weaving: self.weaving,
                unpricked: false,
                snowproof: false,
                sinking: contacts::sinks(grounded, next[1]),
            },
        )?;
        let next = honey.map_or(next, |_| contacts::slid(next));
        Ok(Kinetics {
            velocity: next,
            physical_ground: grounded,
            settled: !in_fluid
                && last.is_none()
                && next == motion.velocity
                && (grounded || self.flying),
            bounced,
            water: depths.water > 0.0,
            lava: depths.lava > 0.0,
            reset_fall: reset_fall
                || climb_reset
                || last.is_some()
                || honey.is_some()
                || touched.caught,
            slow_fall,
            gliding: gliding && !climbing,
            wall,
            stuck_multiplier: multiplier.unwrap_or(step.multiplier),
            paths: Vec::new(),
            touched,
            honey,
            bubbles: self.bubbles(w, &drifts),
            heard,
            splash: self.splash(water, self.boosted()),
            wet: water,
            stride,
            stood,
        })
    }
}

/// Dry travel's floor friction: the block below the feet before the move.
fn after_friction(before: &Material) -> f64 {
    before.below.friction as f64
}
