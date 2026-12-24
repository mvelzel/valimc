//! The long jumps of goats and frogs: vanilla's `LongJumpToRandomPos`,
//! `LongJumpToPreferredBlock`, `LongJumpMidJump` and `LongJumpUtil`.
//!
//! A mob whose cooldown ran out stands still and picks, by weight (the
//! farther, the likelier), a place around it that it cannot walk to and a
//! jump clear of blocks reaches; after two seconds it leaps, slowed by
//! nothing until it lands.

use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer};
use crate::mobs::ai::brain::{Cond, Conds, Mem, MemValue, Tracker};
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::turn::Turn;
use crate::mobs::ai::{navigation, random_pos, resize, shapes};
use crate::physics::Aabb;
use std::fmt::Debug;

use Cond::{Absent, Present, Registered};

/// The pose of a mob in a long jump.
pub const POSE: &str = "long_jumping";

/// `UniformInt.sample` of the level's random.
pub fn sample(t: &mut Turn, (min, max): (i32, i32)) -> i64 {
    (min + t.level_int(max - min + 1)) as i64
}

fn cooldown(t: &mut Turn, ticks: i64) {
    t.remember(Mem::LongJumpCooldownTicks, MemValue::Int(ticks));
}

// ## In the air

/// `LongJumpMidJump(timeBetweenLongJumps, landingSound)`.
#[derive(Clone, Debug, PartialEq)]
pub struct MidJump {
    between: (i32, i32),
    landing: &'static str,
    scale: f32,
}

/// The jump of a mob that lands with the sound `landing`, in the air
/// `scale` its size.
pub fn mid_jump(between: (i32, i32), landing: &'static str, scale: f32) -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::LookTarget, Registered),
            (Mem::LongJumpMidJump, Present),
        ]),
        100,
        100,
        MidJump {
            between,
            landing,
            scale,
        },
    )
}

impl Timer for MidJump {
    fn name(&self) -> &'static str {
        "LongJumpMidJump"
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        !t.on_ground()
    }

    fn start(&mut self, t: &mut Turn) {
        t.mind.discard_friction = true;
        if t.mind.pose != Some(POSE) {
            t.mind.pose = Some(POSE);
            let size = [t.width, t.height, t.eye].map(|v| f(v * f(self.scale as f64)));
            resize::refresh(t, size);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        if t.on_ground() {
            let [x, y, z] = t.velocity();
            let slow = 0.1_f32 as f64;
            t.mob.body.velocity = [x * slow, y, z * slow];
            t.sound(self.landing, 2.0, 1.0);
        }
        t.mind.discard_friction = false;
        if t.mind.pose.take().is_some() {
            let size = resize::standing(t);
            resize::refresh(t, size);
        }
        t.forget(Mem::LongJumpMidJump);
        let n = sample(t, self.between);
        cooldown(t, n);
    }
}

// ## The jump

/// `defaultAcceptableLandingSpot`.
pub fn may_land(t: &Turn, [x, y, z]: [i32; 3]) -> bool {
    t.level.solid_render([x, y - 1, z]) && !random_pos::malus(t, [x, y, z])
}

/// What a mob's long jump is its own in.
pub trait Jumper: Clone + Debug + PartialEq + Send + Sync + 'static {
    /// Its size in the air against its standing one's.
    const SCALE: f32;
    /// `LongJumpToPreferredBlock`: the chance that a jump looks for a block
    /// it `prefers` first; None: it has none.
    const PREFERS: Option<f32> = None;

    /// Whether it prefers to land on the block at `pos`.
    fn prefers(&self, _t: &Turn, _pos: [i32; 3]) -> bool {
        false
    }

    /// The sound it jumps with.
    fn sound(&self, t: &Turn) -> &'static str;

    /// `acceptableLandingSpot` (`defaultAcceptableLandingSpot`): over a full
    /// block, where it walks freely.
    fn lands(&self, t: &Turn, [x, y, z]: [i32; 3]) -> bool {
        may_land(t, [x, y, z])
    }
}

/// `LongJumpToRandomPos(timeBetweenLongJumps, height, width,
/// maxJumpVelocityMultiplier, sound, acceptableLandingSpot)`, and
/// `LongJumpToPreferredBlock` of a jumper with a preference.
#[derive(Clone, Debug, PartialEq)]
pub struct ToRandomPos<J> {
    between: (i32, i32),
    height: i32,
    width: i32,
    multiplier: f32,
    jumper: J,
    candidates: Candidates,
    /// Whether this jump looks for what it prefers, and the first place it
    /// passed over for it.
    wants_preferred: bool,
    passed_over: Option<[i32; 3]>,
    from: Option<[f64; 3]>,
    chosen: Option<[f64; 3]>,
    tries: i32,
    prepared: i64,
}

pub fn to_random_pos<J: Jumper>(
    between: (i32, i32),
    height: i32,
    width: i32,
    multiplier: f32,
    jumper: J,
) -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::LookTarget, Registered),
            (Mem::LongJumpCooldownTicks, Absent),
            (Mem::LongJumpMidJump, Absent),
        ]),
        200,
        200,
        ToRandomPos {
            between,
            height,
            width,
            multiplier,
            jumper,
            candidates: Candidates::default(),
            wants_preferred: false,
            passed_over: None,
            from: None,
            chosen: None,
            tries: 0,
            prepared: 0,
        },
    )
}

impl<J: Jumper> ToRandomPos<J> {
    fn give_up(&self, t: &mut Turn) {
        let n = sample(t, self.between) / 2;
        cooldown(t, n);
    }

    /// `getJumpCandidate`: the next place. A jump looking for what it
    /// prefers passes the others over; when all are drawn it takes the
    /// first of them (and with none left to draw, no other).
    fn candidate(&mut self, t: &mut Turn) -> Option<[i32; 3]> {
        while let Some(to) = self.candidates.draw(t) {
            if !self.wants_preferred || self.jumper.prefers(t, [to[0], to[1] - 1, to[2]]) {
                return Some(to);
            }
            self.passed_over.get_or_insert(to);
        }
        self.passed_over.take()
    }

    /// `pickCandidate`: places drawn until one is a jump away and no walk.
    fn pick(&mut self, t: &mut Turn) {
        let max = f(t.attribute("minecraft:jump_strength") * self.multiplier as f64);
        while self.candidates.left > 0 {
            let Some(to) = self.candidate(t) else {
                return;
            };
            let at = t.block();
            if (at[0] == to[0] && at[2] == to[2]) || !self.jumper.lands(t, to) {
                continue;
            }
            let center = to.map(|v| v as f64 + 0.5);
            let Some(jump) = optimal(t, J::SCALE, center, max) else {
                continue;
            };
            t.remember(Mem::LookTarget, MemValue::Tracker(Tracker::block(to)));
            let path = navigation::path_within(t, to, 0, 8.0);
            if path.is_none_or(|p| !p.reached) {
                self.chosen = Some(jump);
                self.prepared = t.level.time;
                return;
            }
        }
    }
}

impl<J: Jumper> Timer for ToRandomPos<J> {
    fn name(&self) -> &'static str {
        if J::PREFERS.is_some() {
            "LongJumpToPreferredBlock"
        } else {
            "LongJumpToRandomPos"
        }
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let honey = t
            .level
            .block(t.block())
            .is_some_and(|s| t.level.facts.blocks.is(s, "honey_block"));
        let may = t.on_ground() && !t.in_liquid() && !honey;
        if !may {
            self.give_up(t);
        }
        may
    }

    fn start(&mut self, t: &mut Turn) {
        self.chosen = None;
        self.tries = 20;
        self.from = Some(t.pos());
        self.candidates = Candidates::around(t.block(), self.width, self.height);
        self.passed_over = None;
        self.wants_preferred = J::PREFERS.is_some_and(|chance| t.random.float() < chance);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        let valid = self.from == Some(t.pos())
            && self.tries > 0
            && !t.in_water()
            && (self.chosen.is_some() || self.candidates.left > 0);
        if !valid && !t.has(Mem::LongJumpMidJump) {
            self.give_up(t);
            t.forget(Mem::LookTarget);
        }
        valid
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(jump) = self.chosen else {
            self.tries -= 1;
            self.pick(t);
            return;
        };
        if t.level.time - self.prepared < 40 {
            return;
        }
        t.mob.body.yaw = t.mind.body_yaw;
        t.mind.discard_friction = true;
        let length = length(jump);
        let scale = (length + jump_boost(t)) / length;
        t.mob.body.velocity = jump.map(|v| v * scale);
        t.mind.launched = true;
        t.remember(Mem::LongJumpMidJump, MemValue::True);
        let sound = self.jumper.sound(t);
        t.sound(sound, 1.0, 1.0);
    }
}

/// `getJumpBoostPower`.
pub fn jump_boost(t: &Turn) -> f64 {
    t.level
        .facts
        .effects
        .id("jump_boost")
        .and_then(|id| t.mob.body.mob.living.effects.amplifier(id as i32))
        .map_or(0.0, |a| (0.1_f32 * (a as f32 + 1.0)) as f64)
}

// ## Where to

/// The places around a block with their weights (`PossibleJump`), as a
/// binary indexed tree: each is drawn once, the farther the likelier.
#[derive(Clone, Debug, Default, PartialEq)]
struct Candidates {
    from: [i32; 3],
    side: i32,
    /// Sums of weights, in the box's order (x first, then y, then z).
    sums: Vec<i32>,
    total: i32,
    left: usize,
}

impl Candidates {
    /// Every block at most `width` and `height` away from `center` but
    /// itself, weighing its squared distance.
    fn around(center: [i32; 3], width: i32, height: i32) -> Candidates {
        let mut weights = Vec::new();
        for dz in -width..=width {
            for dy in -height..=height {
                for dx in -width..=width {
                    weights.push(dx * dx + dy * dy + dz * dz);
                }
            }
        }
        let total = weights.iter().sum();
        let left = weights.len() - 1;
        // In place: each cell's sum goes to its parent's.
        let mut sums = weights;
        for i in 1..=sums.len() {
            let parent = i + i.isolate_lowest_one();
            if parent <= sums.len() {
                sums[parent - 1] += sums[i - 1];
            }
        }
        Candidates {
            from: [center[0] - width, center[1] - height, center[2] - width],
            side: 2 * width + 1,
            sums,
            total,
            left,
        }
    }

    /// `WeightedRandom.getRandomItem` of the level's random, taken out.
    fn draw(&mut self, t: &mut Turn) -> Option<[i32; 3]> {
        if self.left == 0 || self.total == 0 {
            self.left = 0;
            return None;
        }
        let n = t.level_int(self.total);
        Some(self.take(n))
    }

    /// Takes out the place the `n`th of the total weight falls on.
    fn take(&mut self, n: i32) -> [i32; 3] {
        let size = self.sums.len();
        let (mut index, mut rest) = (0, n);
        let mut step = size.next_power_of_two();
        while step > 0 {
            let next = index + step;
            if next <= size && self.sums[next - 1] <= rest {
                index = next;
                rest -= self.sums[next - 1];
            }
            step /= 2;
        }
        let height = (size as i32 / (self.side * self.side)).max(1);
        let i = index as i32;
        let place = [
            i % self.side,
            i / self.side % height,
            i / self.side / height,
        ];
        let d = [
            place[0] - self.side / 2,
            place[1] - height / 2,
            place[2] - self.side / 2,
        ];
        let weight = d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
        let mut at = index + 1;
        while at <= size {
            self.sums[at - 1] -= weight;
            at += at.isolate_lowest_one();
        }
        self.total -= weight;
        self.left -= 1;
        std::array::from_fn(|a| self.from[a] + place[a])
    }
}

// ## The jump's motion

/// `calculateOptimalJumpVector`: the angles in a random order, the first
/// that reaches. (Vanilla shuffles them by a random no one seeds; here a
/// copy of the level's, which draws nothing from it.)
fn optimal(t: &Turn, scale: f32, to: [f64; 3], max: f64) -> Option<[f64; 3]> {
    let mut angles = [65, 70, 75, 80];
    let mut random = t.level.random;
    for i in (1..angles.len()).rev() {
        angles.swap(i, random.int(i as i32 + 1) as usize);
    }
    angles
        .into_iter()
        .find_map(|angle| jump_vector(t, Some(scale), to, max, angle))
}

/// `LongJumpUtil.calculateJumpVectorForAngle`, checking collisions of the mob
/// `scale` its size (None: not at all).
pub fn jump_vector(
    t: &Turn,
    scale: Option<f32>,
    to: [f64; 3],
    max: f64,
    angle: i32,
) -> Option<[f64; 3]> {
    let from = t.pos();
    let ahead = normalize([to[0] - from[0], 0.0, to[2] - from[2]]).map(|v| v * 0.5);
    let d: [f64; 3] = std::array::from_fn(|a| to[a] - ahead[a] - from[a]);
    let rad = angle as f32 * std::f32::consts::PI / 180.0;
    let (sin_xz, cos_xz) = fmath::java_sin_cos(crate::worldgen::java::atan2(d[2], d[0]));
    let r2 = d[0] * d[0] + d[2] * d[2];
    let r = r2.sqrt();
    let y = d[1];
    let g = t.attribute("minecraft:gravity");
    let (sin2, _) = fmath::java_sin_cos((2.0 * rad) as f64);
    let (sin, cos) = fmath::java_sin_cos(rad as f64);
    let v0sq = r2 * g / (r * sin2 - 2.0 * y * (cos * cos));
    if v0sq < 0.0 {
        return None;
    }
    let v0 = v0sq.sqrt();
    if v0 > max {
        return None;
    }
    let (flat, up) = (v0 * cos, v0 * sin);
    if let Some(scale) = scale {
        let samples = (r / flat).ceil() as i32 * 2;
        let size = [t.width, t.height].map(|v| f(v * f(scale as f64)));
        let mut ri = 0.0;
        let mut last: Option<[f64; 3]> = None;
        for _ in 0..samples - 1 {
            ri += r / samples as f64;
            let yi = sin / cos * ri - ri * ri * g / (2.0 * v0sq * (cos * cos));
            let at = [from[0] + ri * cos_xz, from[1] + yi, from[2] + ri * sin_xz];
            if last.is_some_and(|last| !clear(t, size, last, at)) {
                return None;
            }
            last = Some(at);
        }
    }
    let scale = 0.95_f32 as f64;
    Some([flat * cos_xz, up, flat * sin_xz].map(|v| v * scale))
}

/// `isClearTransition`: the mob's jumping box fits all the way.
fn clear(t: &Turn, [width, height]: [f64; 2], from: [f64; 3], to: [f64; 3]) -> bool {
    let way: [f64; 3] = std::array::from_fn(|a| to[a] - from[a]);
    let least = fmath::emin(width, height);
    let checks = (length(way) / least).ceil() as i32;
    let step = normalize(way).map(|v| v * (least * 0.9_f32 as f64));
    let half = width / 2.0;
    let mut at = from;
    (0..checks).all(|i| {
        at = if i == checks - 1 {
            to
        } else {
            std::array::from_fn(|a| at[a] + step[a])
        };
        shapes::free(
            t.level,
            &Aabb {
                min: [at[0] - half, at[1], at[2] - half],
                max: [at[0] + half, at[1] + height, at[2] + half],
            },
        )
    })
}

fn length(v: [f64; 3]) -> f64 {
    (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).sqrt()
}

/// `Vec3.normalize`.
pub fn normalize(v: [f64; 3]) -> [f64; 3] {
    let length = length(v);
    if length < 1.0e-5_f32 as f64 {
        [0.0; 3]
    } else {
        v.map(|c| c / length)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The tree draws what a walk along the list of weights draws.
    #[test]
    fn candidates_draw_as_a_list() {
        let center = [10, 64, -3];
        let mut tree = Candidates::around(center, 5, 5);
        let mut list: Vec<([i32; 3], i32)> = Vec::new();
        for z in -5..=5 {
            for y in -5..=5 {
                for x in -5..=5 {
                    if [x, y, z] != [0; 3] {
                        let at = [center[0] + x, center[1] + y, center[2] + z];
                        list.push((at, x * x + y * y + z * z));
                    }
                }
            }
        }
        let mut random = crate::mobs::random::LegacyRandom::new(5);
        while !list.is_empty() {
            let total: i32 = list.iter().map(|(_, w)| w).sum();
            assert_eq!((tree.total, tree.left), (total, list.len()));
            let n = random.int(total);
            let mut rest = n;
            let i = list
                .iter()
                .position(|(_, w)| {
                    rest -= w;
                    rest < 0
                })
                .unwrap();
            assert_eq!(tree.take(n), list.remove(i).0);
        }
        assert_eq!((tree.total, tree.left), (0, 0));
    }
}
