//! One tick of a fishing hook (`FishingHook.tick`, VMC-034q): it flies until
//! it sticks to an entity, lies on the ground or meets water, where it bobs
//! and waits for a fish. The hook's own random numbers are drawn in vanilla's
//! order from the state it keeps, and those vanilla shares with the client
//! from the seed its caller gives.

use super::aabb::Aabb;
use super::border::Border;
use super::collide::{collide_with, colliders, scan_cells, Extra};
use super::facts::{Facts, EMPTY, WATER};
use super::fluid::{contacts, current_in, surface, Pushed};
use super::item::{bounded, f32r, position_ok, translated, ItemFault};
use super::mob::atan2;
use super::passage::{self, falling, Kind, Passed, Passer, States};
use super::player::contacts as touch;
use super::player::paths::{self, Path};
use super::player::pose::Dimensions;
use super::player::rules::Stuck;
use super::projectile::{
    horizontal, length_sqr, lerp_rotation, move_hit_in, normalize, outside_owner, pitch, scale,
    Hit, Projectile, Target, RADIANS_TO_DEGREES,
};
use super::ray::meets;
use super::response::{respond, Response};
use super::source::{BlockSource, Unreadable};
use super::support::{motion_at, on_pos, supporting};
use super::table::Context;
use crate::mobs::mth;
use crate::worldgen::random::Random;

/// What a hook is doing (`FishHookState`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum State {
    Flying,
    Hooked,
    Bobbing,
}

/// A hook between ticks.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Hook {
    pub position: [f64; 3],
    pub velocity: [f64; 3],
    pub yaw: f32,
    pub pitch: f32,
    /// Ticks lived (`tickCount` before this tick).
    pub age: u32,
    pub in_water: bool,
    pub on_ground: bool,
    pub left_owner: bool,
    /// The slowing block's multiplier for the next move.
    pub stuck: [f64; 3],
    pub fall: f64,
    pub state: State,
    /// Ticks it has lain on the ground.
    pub life: i32,
    pub nibble: i32,
    pub until_lured: i32,
    pub until_hooked: i32,
    pub fish_angle: f32,
    pub open_water: bool,
    pub out_of_water: i32,
    pub biting: bool,
    pub lure: i32,
    /// The entity it is stuck to, and the last that turned it back.
    pub hooked: Option<i32>,
    pub deflected: Option<i32>,
    /// The state of its `java.util.Random`.
    pub random: u64,
}

/// The angler: where it stands and whether it still fishes with this hook
/// (alive, no spectator, a rod in a hand).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Owner {
    pub position: [f64; 3],
    pub fishes: bool,
}

/// What a tick reads beside the blocks.
pub struct Around<'a> {
    pub owner: Option<Owner>,
    pub targets: &'a [Target],
    /// The targets that turn a projectile back (a breeze).
    pub deflecting: &'a [i32],
    /// The position and height of the entity it is stuck to, while it lives.
    pub hooked: Option<([f64; 3], f32)>,
    /// Whether it rains on the cell above the hook, and whether that sees
    /// the sky.
    pub rains: bool,
    pub sky: bool,
    /// The seed of the random numbers it shares with the client
    /// (`syncronizedRandom`).
    pub shared: i64,
}

/// The world a hook ticks in.
pub struct World<'a> {
    pub source: &'a dyn BlockSource,
    pub facts: &'a Facts,
    pub border: Option<&'a Border>,
    pub states: &'a States,
    /// The first of the water block's states.
    pub water: u16,
    pub fast_lava: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Particle {
    Bubble,
    Fishing,
    Splash,
}

/// What the server sends of a tick, in order.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Cue {
    /// The hook meets water: volume and pitch.
    Splash(f32, f32),
    /// A fish bites: volume and pitch.
    Bite(f32, f32),
    /// Particles at a point: count, spread and speed (`sendParticles`).
    Particles(Particle, [f64; 3], i32, [f64; 3], f64),
}

/// A tick's result.
#[derive(Clone, Debug, PartialEq)]
pub struct Stepped {
    pub hook: Hook,
    /// Whether the hook is gone (`discard`).
    pub gone: bool,
    pub hit: Hit,
    /// Whether what it hit, an entity or the border, turned it back.
    pub deflected: bool,
    pub cues: Vec<Cue>,
    /// The block it landed on and how far it fell.
    pub fell: Option<(u16, f64)>,
    pub lava: bool,
    /// The open tops of bubble columns it was in.
    pub bubbles: Vec<[i32; 3]>,
}

const SIZE: Dimensions = Dimensions {
    width: 0.25,
    height: 0.25,
    eye: 0.2125,
};
const GRAVITY: f64 = 0.03f32 as f64;
/// How far an angler's line reaches, squared.
const LINE: f64 = 1024.0;
/// Ticks a hook lies on the ground.
const LIES: i32 = 1200;
/// The server's bound on one hook's collision scan (not vanilla's).
const MAX_SCAN: u64 = 4096;

fn body(p: [f64; 3]) -> Aabb {
    Aabb {
        min: [p[0] - 0.125, p[1], p[2] - 0.125],
        max: [p[0] + 0.125, p[1] + 0.25, p[2] + 0.125],
    }
}

/// `random.triangle(mean, spread)`.
fn triangle(random: &mut Random, mean: f64, spread: f64) -> f64 {
    mean + spread * (random.next_double() - random.next_double())
}

/// `Mth.nextFloat(random, low, high)`.
fn between(random: &mut Random, low: f32, high: f32) -> f32 {
    random.next_float() * (high - low) + low
}

/// `Mth.nextInt(random, low, high)`.
fn within(random: &mut Random, low: i32, high: i32) -> i32 {
    random.next_int_bounded(high - low + 1) + low
}

const RADIANS: f32 = (std::f64::consts::PI / 180.0) as f32;

/// `new FishingHook(player, ...)`: the hook an angler at `feet` with eyes at
/// `eye` casts along its view, its throw spread by `random`.
pub fn cast(feet: [f64; 3], eye: f64, yaw: f32, tilt: f32, lure: i32, random: u64) -> Hook {
    let mut random = Random::legacy_at(random);
    let half_turn = std::f64::consts::PI as f32;
    let y_cos = mth::cos((-yaw * RADIANS - half_turn) as f64);
    let y_sin = mth::sin((-yaw * RADIANS - half_turn) as f64);
    let x_cos = -mth::cos((-tilt * RADIANS) as f64);
    let x_sin = mth::sin((-tilt * RADIANS) as f64);
    let position = [
        feet[0] - y_sin as f64 * 0.3,
        eye,
        feet[2] - y_cos as f64 * 0.3,
    ];
    let toward = [
        -y_sin as f64,
        (-(x_sin / x_cos)).clamp(-5.0, 5.0) as f64,
        -y_cos as f64,
    ];
    let distance = length_sqr(toward).sqrt();
    let velocity = toward.map(|v| v * (0.6 / distance + triangle(&mut random, 0.5, 0.0103365)));
    Hook {
        position,
        velocity,
        yaw: (atan2(velocity[0], velocity[2]) * RADIANS_TO_DEGREES) as f32,
        pitch: pitch((atan2(velocity[1], horizontal(velocity)) * RADIANS_TO_DEGREES) as f32),
        age: 0,
        in_water: false,
        on_ground: false,
        left_owner: false,
        stuck: [0.0; 3],
        fall: 0.0,
        state: State::Flying,
        life: 0,
        nibble: 0,
        until_lured: 0,
        until_hooked: 0,
        fish_angle: 0.0,
        open_water: true,
        out_of_water: 0,
        biting: false,
        lure: lure.max(0),
        hooked: None,
        deflected: None,
        random: random.legacy_state().unwrap_or(0),
    }
}

/// The cells a hook's tick may read: a bobbing one looks for fish around it.
pub fn reach(hook: &Hook) -> Aabb {
    let at = Aabb::new(hook.position, hook.position);
    match hook.state {
        State::Bobbing => at.inflate(9.0),
        _ => at.expand_towards(hook.velocity).inflate(3.0),
    }
}

struct Tick<'a> {
    w: &'a World<'a>,
    around: &'a Around<'a>,
    hook: Hook,
    random: Random,
    shared: Random,
    cues: Vec<Cue>,
    fell: Option<(u16, f64)>,
    lava: bool,
    bubbles: Vec<[i32; 3]>,
    hit: Hit,
    turned: bool,
}

/// One tick of `hook`.
pub fn step(w: &World, hook: &Hook, around: &Around) -> Result<Stepped, ItemFault> {
    if !bounded(hook.velocity) || !position_ok(hook.position) {
        return Err(ItemFault::Limit);
    }
    let mut tick = Tick {
        w,
        around,
        hook: *hook,
        random: Random::legacy_at(hook.random),
        shared: Random::legacy(around.shared),
        cues: Vec::new(),
        fell: None,
        lava: false,
        bubbles: Vec::new(),
        hit: Hit::None,
        turned: false,
    };
    let gone = tick.run()?;
    let mut hook = tick.hook;
    hook.age += 1;
    hook.random = tick.random.legacy_state().unwrap_or(0);
    if !bounded(hook.velocity) || !position_ok(hook.position) {
        return Err(ItemFault::Limit);
    }
    Ok(Stepped {
        hook,
        gone,
        hit: tick.hit,
        deflected: tick.turned,
        cues: tick.cues,
        fell: tick.fell,
        lava: tick.lava,
        bubbles: tick.bubbles,
    })
}

impl Tick<'_> {
    fn state(&self, p: [i32; 3]) -> Result<u16, Unreadable> {
        self.w.source.state(p[0], p[1], p[2]).ok_or(Unreadable(p))
    }

    /// The tick; whether the hook is gone.
    fn run(&mut self) -> Result<bool, ItemFault> {
        let turned_from = (self.hook.yaw, self.hook.pitch);
        if !self.hook.left_owner {
            let h = &self.hook;
            self.hook.left_owner =
                outside_owner(self.around.targets, &body(h.position), h.velocity);
        }
        self.fluids()?;
        let Some(owner) = self.around.owner else {
            return Ok(true);
        };
        let at = self.hook.position;
        let line: [f64; 3] = std::array::from_fn(|i| at[i] - owner.position[i]);
        if !owner.fishes || length_sqr(line) > LINE {
            return Ok(true);
        }
        if self.hook.on_ground {
            self.hook.life += 1;
            if self.hook.life >= LIES {
                return Ok(true);
            }
        } else {
            self.hook.life = 0;
        }
        let cell = at.map(|v| v.floor() as i32);
        let fluid = *self.w.facts.fluid(self.state(cell)?);
        let water = fluid.kind == WATER;
        let depth = if water {
            surface(self.w.source, self.w.facts, cell, &fluid)?
        } else {
            0.0
        };
        let mut yaw = turned_from.0;
        match self.hook.state {
            State::Flying => {
                if self.hook.hooked.is_some() {
                    self.hook.velocity = [0.0; 3];
                    self.hook.state = State::Hooked;
                    return Ok(false);
                }
                if depth > 0.0 {
                    let [x, y, z] = self.hook.velocity;
                    self.hook.velocity = [x * 0.3, y * 0.2, z * 0.3];
                    self.hook.state = State::Bobbing;
                    return Ok(false);
                }
                yaw += self.meet()?;
            }
            State::Hooked => {
                if self.hook.hooked.is_some() {
                    match self.around.hooked {
                        Some(([x, y, z], height)) => {
                            self.hook.position = [x, y + height as f64 * 0.8, z];
                        }
                        None => {
                            self.hook.hooked = None;
                            self.hook.state = State::Flying;
                        }
                    }
                }
                return Ok(false);
            }
            State::Bobbing => self.bob(cell, depth)?,
        }
        if !water && !self.hook.on_ground && self.hook.hooked.is_none() {
            self.hook.velocity[1] += -GRAVITY;
        }
        let beside = self.travel()?;
        let v = self.hook.velocity;
        self.hook.pitch = pitch(lerp_rotation(
            turned_from.1,
            (atan2(v[1], horizontal(v)) * RADIANS_TO_DEGREES) as f32,
        ));
        self.hook.yaw = lerp_rotation(yaw, (atan2(v[0], v[2]) * RADIANS_TO_DEGREES) as f32);
        if self.hook.state == State::Flying && (self.hook.on_ground || beside) {
            self.hook.velocity = [0.0; 3];
        }
        self.hook.velocity = scale(self.hook.velocity, 0.92);
        Ok(false)
    }

    /// `updateFluidInteraction`, with the splash of a hook that meets water.
    fn fluids(&mut self) -> Result<(), ItemFault> {
        let (source, facts) = (self.w.source, self.w.facts);
        let found = contacts(source, facts, &body(self.hook.position))?.ok_or(ItemFault::Limit)?;
        let hit = self.hook.velocity;
        let (depths, pushed) = current_in(
            source,
            facts,
            &found,
            hit,
            true,
            self.w.fast_lava,
            Pushed::Item,
        )?;
        let wet = depths.water > 0.0;
        if wet {
            self.hook.fall = 0.0;
            if !self.hook.in_water && self.hook.age > 0 {
                self.splash(hit);
            }
        }
        self.hook.in_water = wet;
        self.hook.velocity = pushed;
        self.lava = depths.lava > 0.0;
        if self.lava {
            self.hook.fall *= 0.5;
        }
        Ok(())
    }

    /// `doWaterSplashEffect`: the server draws for the particles only a
    /// client shows.
    fn splash(&mut self, [x, y, z]: [f64; 3]) {
        let fifth = 0.2f32 as f64;
        let speed = ((x * x * fifth + y * y + z * z * fifth).sqrt() as f32 * 0.2).min(1.0);
        let pitch = 1.0 + (self.random.next_float() - self.random.next_float()) * 0.4;
        self.cues.push(Cue::Splash(speed, pitch));
        // Six bubbles of three draws and six splashes of two.
        for _ in 0..30 {
            self.random.next_double();
        }
    }

    /// `checkCollision`: what the hook's motion meets; how far it turned.
    fn meet(&mut self) -> Result<f32, ItemFault> {
        let h = &self.hook;
        let flying = Projectile {
            position: h.position,
            velocity: h.velocity,
            yaw: h.yaw,
            pitch: h.pitch,
            age: h.age,
            in_water: h.in_water,
            in_ground: false,
            left_owner: h.left_owner,
            last_state: None,
        };
        self.hit = move_hit_in(
            self.w.source,
            self.w.facts,
            &flying,
            &body(h.position),
            self.around.targets,
            h.age + 1,
            self.w.border,
            &falling(h.position[1], h.fall),
        )?;
        match &self.hit {
            Hit::Entity(id, _) if self.around.deflecting.contains(id) => {
                let id = *id;
                if self.hook.deflected == Some(id) {
                    return Ok(0.0);
                }
                self.hook.deflected = Some(id);
                return Ok(self.turn_back(1.0));
            }
            Hit::Entity(id, _) => self.hook.hooked = Some(*id),
            Hit::Block(b) if b.border => return Ok(self.turn_back(0.2)),
            Hit::Block(b) => {
                let gap: [f64; 3] = std::array::from_fn(|i| b.location[i] - self.hook.position[i]);
                self.hook.velocity = scale(normalize(self.hook.velocity), length_sqr(gap));
            }
            _ => {}
        }
        Ok(0.0)
    }

    /// `ProjectileDeflection.REVERSE` at `power`.
    fn turn_back(&mut self, power: f64) -> f32 {
        self.turned = true;
        self.hook.velocity = scale(self.hook.velocity, -power * 0.5);
        170.0 + self.random.next_float() * 20.0
    }

    /// A hook in the water: it floats up to the surface and waits.
    fn bob(&mut self, cell: [i32; 3], depth: f64) -> Result<(), ItemFault> {
        let [x, y, z] = self.hook.velocity;
        let mut force = self.hook.position[1] + y - cell[1] as f64 - depth;
        if force.abs() < 0.01 && force != 0.0 {
            force += force.signum() * 0.1;
        }
        let lift = force * self.random.next_float() as f64 * 0.2;
        self.hook.velocity = [x * 0.9, y - lift, z * 0.9];
        self.hook.open_water = self.hook.nibble <= 0 && self.hook.until_hooked <= 0
            || self.hook.open_water && self.hook.out_of_water < 10 && self.open(cell)?;
        if depth <= 0.0 {
            self.hook.out_of_water = (self.hook.out_of_water + 1).min(10);
            return Ok(());
        }
        self.hook.out_of_water = (self.hook.out_of_water - 1).max(0);
        if self.hook.biting {
            let pull = -0.1 * self.shared.next_float() as f64 * self.shared.next_float() as f64;
            self.hook.velocity[1] += pull;
        }
        self.fish();
        Ok(())
    }

    fn particles(
        &mut self,
        kind: Particle,
        at: [f64; 3],
        count: i32,
        spread: [f64; 3],
        speed: f64,
    ) {
        self.cues
            .push(Cue::Particles(kind, at, count, spread, speed));
    }

    /// Whether a fish shows at `at`, a point on the water.
    fn shows(&self, [x, y, z]: [f64; 3]) -> bool {
        self.state([x, y - 1.0, z].map(|v| v.floor() as i32))
            .is_ok_and(|s| (self.w.water..self.w.water + 16).contains(&s))
    }

    /// `catchingFish`.
    fn fish(&mut self) {
        let mut speed = 1;
        if self.random.next_float() < 0.25 && self.around.rains {
            speed += 1;
        }
        if self.random.next_float() < 0.5 && !self.around.sky {
            speed -= 1;
        }
        let [x, y, z] = self.hook.position;
        let surface = (y.floor() as f32 + 1.0) as f64;
        if self.hook.nibble > 0 {
            self.hook.nibble -= 1;
            if self.hook.nibble <= 0 {
                self.hook.until_lured = 0;
                self.hook.until_hooked = 0;
                self.hook.biting = false;
            }
        } else if self.hook.until_hooked > 0 {
            self.hook.until_hooked -= speed;
            if self.hook.until_hooked > 0 {
                self.hook.fish_angle += triangle(&mut self.random, 0.0, 9.188) as f32;
                let angle = (self.hook.fish_angle * RADIANS) as f64;
                let (sin, cos) = (mth::sin(angle), mth::cos(angle));
                let far = self.hook.until_hooked as f32;
                let at = [
                    x + (sin * far * 0.1) as f64,
                    surface,
                    z + (cos * far * 0.1) as f64,
                ];
                if self.shows(at) {
                    let (sin, cos) = (sin as f64, cos as f64);
                    if self.random.next_float() < 0.15 {
                        let below = [at[0], at[1] - 0.1f32 as f64, at[2]];
                        self.particles(Particle::Bubble, below, 1, [sin, 0.1, cos], 0.0);
                    }
                    let along = (sin as f32 * 0.04) as f64;
                    let across = (cos as f32 * 0.04) as f64;
                    self.particles(Particle::Fishing, at, 0, [across, 0.01, -along], 1.0);
                    self.particles(Particle::Fishing, at, 0, [-across, 0.01, along], 1.0);
                }
            } else {
                let pitch = 1.0 + (self.random.next_float() - self.random.next_float()) * 0.4;
                self.cues.push(Cue::Bite(0.25, pitch));
                let at = [x, y + 0.5, z];
                let fast = 0.2f32 as f64;
                self.particles(Particle::Bubble, at, 6, [0.25, 0.0, 0.25], fast);
                self.particles(Particle::Fishing, at, 6, [0.25, 0.0, 0.25], fast);
                self.hook.nibble = within(&mut self.random, 20, 40);
                if !self.hook.biting {
                    self.hook.biting = true;
                    let dip = -0.4f32 * between(&mut self.shared, 0.6, 1.0);
                    self.hook.velocity[1] = dip as f64;
                }
            }
        } else if self.hook.until_lured > 0 {
            self.hook.until_lured -= speed;
            let left = self.hook.until_lured;
            let mut tease = 0.15f32;
            if left < 20 {
                tease += (20 - left) as f32 * 0.05;
            } else if left < 40 {
                tease += (40 - left) as f32 * 0.02;
            } else if left < 60 {
                tease += (60 - left) as f32 * 0.01;
            }
            if self.random.next_float() < tease {
                let angle = (between(&mut self.random, 0.0, 360.0) * RADIANS) as f64;
                let far = between(&mut self.random, 25.0, 60.0);
                let at = [
                    x + (mth::sin(angle) * far) as f64 * 0.1,
                    surface,
                    z + (mth::cos(angle) * far) as f64 * 0.1,
                ];
                if self.shows(at) {
                    let count = 2 + self.random.next_int_bounded(2);
                    let wide = 0.1f32 as f64;
                    self.particles(Particle::Splash, at, count, [wide, 0.0, wide], 0.0);
                }
            }
            if self.hook.until_lured <= 0 {
                self.hook.fish_angle = between(&mut self.random, 0.0, 360.0);
                self.hook.until_hooked = within(&mut self.random, 20, 80);
            }
        } else {
            self.hook.until_lured = within(&mut self.random, 100, 600) - self.hook.lure;
        }
    }

    /// `calculateOpenWater`: around the hook, five by five, only water below
    /// and only air or lily pads above.
    fn open(&self, [x, y, z]: [i32; 3]) -> Result<bool, Unreadable> {
        let mut above = None;
        for level in -1..=2 {
            let mut layer = None;
            for dx in -2..=2 {
                for dz in -2..=2 {
                    let dry = match self.dry([x + dx, y + level, z + dz])? {
                        Some(dry) => dry,
                        None => return Ok(false),
                    };
                    if *layer.get_or_insert(dry) != dry {
                        return Ok(false);
                    }
                }
            }
            match (above, layer) {
                (None, Some(true)) | (Some(true), Some(false)) => return Ok(false),
                _ => above = layer,
            }
        }
        Ok(true)
    }

    /// Whether a cell is above water (air, a lily pad) or in it (still water
    /// with nothing solid in it), or neither.
    fn dry(&self, p: [i32; 3]) -> Result<Option<bool>, Unreadable> {
        let state = self.state(p)?;
        if self.w.facts.flags(state) & 1 != 0 || state == self.w.states.lily_pad {
            return Ok(Some(true));
        }
        let fluid = self.w.facts.fluid(state);
        let free = || {
            let picked = self.w.facts.shapes.shape(state, p, &Context::default());
            picked.shape.is_empty()
        };
        Ok((fluid.kind != EMPTY && fluid.kind == WATER && fluid.source && free()).then_some(false))
    }

    /// `Entity.move` and `applyEffectsFromBlocks`: whether it ran into
    /// something beside it.
    fn travel(&mut self) -> Result<bool, ItemFault> {
        let (source, facts) = (self.w.source, self.w.facts);
        let from = self.hook.position;
        let mut requested = self.hook.velocity;
        if length_sqr(self.hook.stuck) > 1.0e-7 {
            requested = std::array::from_fn(|i| requested[i] * self.hook.stuck[i]);
            self.hook.stuck = [0.0; 3];
            self.hook.velocity = [0.0; 3];
        }
        if !bounded(requested) {
            return Err(ItemFault::Limit);
        }
        let b = body(from);
        let swept = b.expand_towards(requested);
        if scan_cells(&swept) > MAX_SCAN {
            return Err(ItemFault::Limit);
        }
        let extra = Extra {
            entities: Vec::new(),
            border: self.w.border.copied(),
            subject: [from[0], from[2]],
        };
        let shapes = colliders(
            source,
            &facts.shapes,
            &swept,
            &falling(from[1], self.hook.fall),
            &extra,
        )?;
        let actual = collide_with(&b, &shapes, requested);
        let to = translated(from, requested, actual);
        let far = length_sqr(actual);
        if self.hook.fall != 0.0 && far >= 1.0 {
            let ahead = scale(normalize(actual), far.sqrt().min(8.0));
            let end = std::array::from_fn(|i| from[i] + ahead[i]);
            let breaks = |s| {
                facts.player.climb(s).climbable
                    || matches!(touch::stuck(facts, s), Stuck::Cobweb | Stuck::BerryBush)
            };
            if meets(source, facts, from, end, &breaks)? {
                self.hook.fall = 0.0;
            }
        }
        self.hook.position = to;
        let apart = |i: usize| (requested[i] - actual[i]).abs() >= 9.999999747378752e-6;
        let (x_collision, z_collision) = (apart(0), apart(2));
        let vertical = requested[1] != actual[1];
        self.hook.on_ground = vertical && requested[1] < 0.0;
        let support = if self.hook.on_ground {
            let ctx = falling(to[1], self.hook.fall);
            supporting(source, facts, &body(to), to, actual, &ctx)?
        } else {
            None
        };
        let legacy = on_pos(source, facts, support, to, 0.2f32)?;
        if !self.hook.in_water && actual[1] < 0.0 {
            self.hook.fall -= f32r(actual[1]);
        }
        if self.hook.on_ground {
            if self.hook.fall > 0.0 {
                self.fell = Some((self.state(legacy)?, self.hook.fall));
            }
            self.hook.fall = 0.0;
        }
        if vertical || x_collision || z_collision {
            let ground = *motion_at(source, facts, legacy)?;
            self.hook.velocity = respond(
                self.hook.velocity,
                actual[1],
                &Response {
                    x_collision,
                    z_collision,
                    vertical_collision: vertical,
                    below: self.hook.on_ground,
                    block_bounciness: f32r(ground.bounciness as f64 * f32r(0.8)),
                    block_suppresses_bounce: ground.suppresses_bounce,
                    gravity: GRAVITY,
                    ..Response::default()
                },
            )
            .velocity;
        }
        let feet = *motion_at(source, facts, to.map(|v| v.floor() as i32))?;
        let speed = if feet.speed_override || feet.speed_factor != 1.0 {
            feet.speed_factor
        } else {
            motion_at(
                source,
                facts,
                on_pos(source, facts, support, to, 0.500001f32)?,
            )?
            .speed_factor
        } as f64;
        self.hook.velocity[0] *= speed;
        self.hook.velocity[2] *= speed;
        let mut moved = Vec::new();
        paths::record(&mut moved, from, actual, requested);
        let moved: Vec<Path> = paths::collect(&moved, from, to);
        let mut met = Passed::default();
        let mut passer = Passer {
            position: to,
            size: SIZE,
            on_ground: self.hook.on_ground,
            fall: self.hook.fall,
            on: if self.hook.on_ground {
                Some(self.state(legacy)?)
            } else {
                None
            },
            driven: false,
            kind: Kind::Projectile,
            velocity: &mut self.hook.velocity,
            stuck: &mut self.hook.stuck,
        };
        passage::pass(source, facts, self.w.states, &mut passer, &moved, &mut met)?;
        if met.caught {
            self.hook.fall = 0.0;
        }
        self.bubbles = met.bubbles;
        Ok(x_collision || z_collision)
    }
}
