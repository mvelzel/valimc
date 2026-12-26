//! A mob's crossbow (VMC-044d2): vanilla's `CrossbowItem` and
//! `ProjectileWeaponItem` as a mob holds them, and
//! `CrossbowAttackMob.performCrossbowAttack`.
//!
//! - **Charging** (`onUseTick`, each tick of its use and once more on its
//!   release, `useOnRelease`): past a fifth of the charge time the start
//!   sound, past half the middle one (both in the players' source, unpitched),
//!   and at the full time, if nothing is loaded, it loads: `Monster.getProjectile`
//!   (an arrow or rocket in the off hand, else a fresh arrow), as many as
//!   `projectile_count` gives (Multishot: three, the extras intangible), into
//!   `charged_projectiles`; the end sound's pitch draws on the level random.
//!   The charge time is 1.25 seconds less Quick Charge's.
//! - **Shooting** (`performShooting`): the loaded projectiles leave the
//!   crossbow, each turned by its angle in Multishot's spread, aimed at the
//!   target's third of its height raised for the distance; each is a
//!   `{:shoot_crossbow, ...}` the owner makes into an arrow (power 1.6, the
//!   difficulty's spread, the crossbow's hit sound) with the shot sound's pitch
//!   from the mob's random past the first; the crossbow wears a point each
//!   (three for a rocket) and shoots no more once broken.
//!
//! Vanilla keeps the loading sounds' flags on the crossbow item, shared by
//! every holder in the game; here the section's mobs share them
//! (`Level::crossbow_sounds`, kept on the section).

use super::effect::Effect;
use super::fmath::f;
use super::turn::{Seen, Turn};
use crate::mobs::level::Difficulty;
use crate::mobs::living::durability::{self, Wear};
use crate::mobs::living::enchant::{Legacy, Unconditioned, ValueHook};
use crate::mobs::living::items;
use crate::mobs::model::{Hand, Slot};
use crate::mobs::term::{Map, Value};

pub const CROSSBOW: &str = "minecraft:crossbow";
const CHARGED: &str = "minecraft:charged_projectiles";
const FIREWORK: &str = "minecraft:firework_rocket";
const START: u8 = 1;
const MIDDLE: u8 = 2;

fn crossbow_id(t: &Turn) -> Option<i32> {
    t.level.facts.items.id(CROSSBOW)
}

/// Whether `stack` is a crossbow.
pub fn is(t: &Turn, stack: &Value) -> bool {
    let id = items::item_id(stack);
    id.is_some() && id == crossbow_id(t)
}

/// `isHolding(Items.CROSSBOW)`.
pub fn holding(t: &Turn) -> bool {
    crossbow_id(t).is_some_and(|c| t.holding(c))
}

/// `ProjectileUtil.getWeaponHoldingHand`: the main hand when it holds a
/// crossbow, else the off hand.
pub fn hand(t: &Turn) -> Hand {
    match t.mob.body.mob.equipment.get(Slot::Mainhand) {
        Some(s) if is(t, s) => Hand::MainHand,
        _ => Hand::OffHand,
    }
}

fn slot(hand: Hand) -> Slot {
    match hand {
        Hand::MainHand => Slot::Mainhand,
        Hand::OffHand => Slot::Offhand,
    }
}

/// `getUseItem()`: the hand slot in use and its stack.
pub fn used(t: &Turn) -> Option<(Slot, Value)> {
    let slot = slot(t.mob.body.mob.using.as_ref()?.hand);
    Some((slot, t.mob.body.mob.equipment.get(slot)?.clone()))
}

fn levels(stack: &Value) -> Vec<(String, i32)> {
    items::enchantments(stack)
        .into_iter()
        .map(|(n, l)| (n.to_owned(), l as i32))
        .collect()
}

/// `CrossbowItem.getChargeDuration`: `floor(time * 20)` of 1.25 seconds as
/// the stack's `crossbow_charge_time` effects modify it.
pub fn charge_duration(t: &mut Turn, stack: &Value) -> i32 {
    let levels = levels(stack);
    let levels: Vec<(&str, i32)> = levels.iter().map(|(n, l)| (n.as_str(), *l)).collect();
    let seconds = match t.ctx {
        Some(ctx) => {
            let mut draws = Legacy {
                random: &mut t.level.random,
                held: None,
            };
            ctx.rules.living.enchant.unconditioned(
                Unconditioned::CrossbowChargeTime,
                &levels,
                &mut draws,
                1.25,
            )
        }
        None => 1.25,
    };
    (seconds * 20.0).floor() as i32
}

/// `CrossbowItem.isCharged`: something loaded.
pub fn charged(stack: &Value) -> bool {
    items::component(stack, CHARGED)
        .and_then(Value::as_list)
        .is_some_and(|l| !l.is_empty())
}

/// The stack with `projectiles` loaded.
fn with_loaded(stack: &Value, projectiles: Vec<Value>) -> Value {
    let mut stack = stack.clone();
    items::put_component(&mut stack, CHARGED, Value::List(projectiles));
    stack
}

/// The crossbow in `slot` emptied (`set(CHARGED_PROJECTILES, EMPTY)`), when
/// it held anything.
pub fn unload(t: &mut Turn, slot: Slot) {
    if let Some(stack) = t.mob.body.mob.equipment.get(slot).cloned() {
        if is(t, &stack) && items::component(&stack, CHARGED).is_some() {
            t.mob
                .body
                .mob
                .equipment
                .set(slot, Some(with_loaded(&stack, Vec::new())));
        }
    }
}

/// A sound at the mob in `source` (a sound source's id).
fn sound(t: &mut Turn, name: &str, source: Option<i32>, volume: f64, pitch: f64) {
    let (Some(id), Some(source)) = (t.level.facts.sounds.id(name), source) else {
        return;
    };
    let seed = t.next_seed();
    t.effect(Effect::Sound {
        id,
        source,
        volume,
        pitch,
        seed,
    });
}

fn players(t: &Turn) -> Option<i32> {
    t.level.facts.sounds.source("player")
}

/// `getSoundSource`: its type's.
fn own_source(t: &Turn) -> Option<i32> {
    Some(t.level.facts.combat.mob_sounds(t.type_id).source)
}

/// `CrossbowItem.onUseTick` of the crossbow `stack` in `slot`, `elapsed`
/// ticks into its use.
pub fn use_tick(t: &mut Turn, slot: Slot, stack: &Value, elapsed: i32) {
    let duration = charge_duration(t, stack);
    let percent = elapsed as f32 / duration as f32;
    let levels = levels(stack);
    let levels: Vec<(&str, i32)> = levels.iter().map(|(n, l)| (n.as_str(), *l)).collect();
    let (start, middle, end) = t
        .ctx
        .and_then(|ctx| ctx.rules.living.enchant.charging_sounds(&levels).cloned())
        .unwrap_or((
            Some("minecraft:item.crossbow.loading_start".into()),
            Some("minecraft:item.crossbow.loading_middle".into()),
            Some("minecraft:item.crossbow.loading_end".into()),
        ));
    if percent < 0.2 {
        t.level.crossbow_sounds = 0;
    }
    if percent >= 0.2 && t.level.crossbow_sounds & START == 0 {
        t.level.crossbow_sounds |= START;
        if let Some(s) = start {
            {
                let source = players(t);
                sound(t, &s, source, f(0.5), 1.0);
            }
        }
    }
    if percent >= 0.5 && t.level.crossbow_sounds & MIDDLE == 0 {
        t.level.crossbow_sounds |= MIDDLE;
        if let Some(s) = middle {
            {
                let source = players(t);
                sound(t, &s, source, f(0.5), 1.0);
            }
        }
    }
    if percent >= 1.0 && !charged(stack) && load(t, slot, stack) {
        if let Some(s) = end {
            let r = t.level.random.float();
            let pitch = 1.0f32 / (r * 0.5 + 1.0) + 0.2;
            let source = own_source(t);
            sound(t, &s, source, 1.0, pitch as f64);
        }
    }
}

/// `LivingEntity.releaseUsingItem`: a crossbow in use ticks once more
/// (`useOnRelease`), which loads it at its full time; then it stops using
/// it.
pub fn release(t: &mut Turn) {
    if let Some(using) = t.mob.body.mob.using.clone() {
        let slot = slot(using.hand);
        if let Some(stack) = t.mob.body.mob.equipment.get(slot).cloned() {
            if is(t, &stack) {
                use_tick(t, slot, &stack, using.ticks);
            }
        }
    }
    t.stop_using();
}

/// `CrossbowItem.tryLoadProjectiles`: `Monster.getProjectile` drawn as many
/// times as `projectile_count` gives; the first takes one from the held
/// stack (none is held: a fresh arrow), the rest are intangible copies.
fn load(t: &mut Turn, slot: Slot, stack: &Value) -> bool {
    let facts = t.level.facts;
    let Some(arrow) = facts.items.id("minecraft:arrow") else {
        return false;
    };
    let firework = facts.items.id(FIREWORK);
    // `getHeldProjectile(ARROW_OR_FIREWORK)`: the off hand, then the main.
    let supported = |s: &Value| {
        items::item_id(s)
            .is_some_and(|id| facts.item_tag(id, "minecraft:arrows") || Some(id) == firework)
    };
    let held = [Slot::Offhand, Slot::Mainhand]
        .into_iter()
        .find(|s| t.mob.body.mob.equipment.get(*s).is_some_and(supported));
    let projectile = held
        .and_then(|s| t.mob.body.mob.equipment.get(s).cloned())
        .unwrap_or_else(|| items::new_stack(arrow, 1, None));
    let count = projectile_count(t, stack);
    let mut drawn = Vec::new();
    for i in 0..count {
        if i == 0 {
            // `useAmmo`: one taken from the held stack.
            if items::count(&projectile) < 1 {
                continue;
            }
            drawn.push(items::with_count(&projectile, 1));
            if let Some(s) = held {
                let left = items::count(&projectile) - 1;
                let rest = (left > 0).then(|| items::with_count(&projectile, left));
                t.mob.body.mob.equipment.set(s, rest);
            }
        } else {
            let mut copy = items::with_count(&projectile, 1);
            items::put_component(
                &mut copy,
                "minecraft:intangible_projectile",
                Value::atom("unit"),
            );
            drawn.push(copy);
        }
    }
    if drawn.is_empty() {
        return false;
    }
    let stack = t
        .mob
        .body
        .mob
        .equipment
        .get(slot)
        .cloned()
        .unwrap_or_else(|| stack.clone());
    t.mob
        .body
        .mob
        .equipment
        .set(slot, Some(with_loaded(&stack, drawn)));
    true
}

fn value_hook(t: &mut Turn, stack: &Value, hook: ValueHook, value: f32) -> f32 {
    let Some(ctx) = t.ctx else { return value };
    let levels = levels(stack);
    let levels: Vec<(&str, i32)> = levels.iter().map(|(n, l)| (n.as_str(), *l)).collect();
    let tool = items::item_id(stack);
    let context = crate::mobs::living::enchant::Context {
        tool,
        ..Default::default()
    };
    let mut draws = Legacy {
        random: &mut t.level.random,
        held: None,
    };
    ctx.rules
        .living
        .enchant
        .value(ctx.rules.facts, hook, &levels, &context, &mut draws, value)
}

/// `processProjectileCount(weapon, shooter, 1)`.
fn projectile_count(t: &mut Turn, stack: &Value) -> i32 {
    value_hook(t, stack, ValueHook::ProjectileCount, 1.0).max(0.0) as i32
}

/// `CrossbowAttackMob.performCrossbowAttack(power)` at `target`: the loaded
/// projectiles shot (`performShooting` with the difficulty's uncertainty),
/// then `onCrossbowAttackPerformed` (it is no longer idle).
pub fn attack(t: &mut Turn, target: &Seen, power: f32) {
    let hand = hand(t);
    let slot = slot(hand);
    if let Some(weapon) = t.mob.body.mob.equipment.get(slot).cloned() {
        if is(t, &weapon) {
            shoot(t, slot, &weapon, target, power);
        }
    }
    t.mind.no_action = 0;
}

/// `CrossbowState`, of a goal's or a behaviour's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Uncharged,
    Charging,
    Charged,
    ReadyToAttack,
}

/// Where a mob is with its crossbow: `crossbowAttack` of
/// `RangedCrossbowAttackGoal` and `CrossbowAttack`.
#[derive(Clone, Debug, PartialEq)]
pub struct Shooter {
    pub state: State,
    /// `attackDelay`.
    pub delay: i32,
    /// The data flag its charging sets (`setChargingCrossbow`).
    flag: &'static str,
}

impl Shooter {
    pub fn new(flag: &'static str) -> Shooter {
        Shooter {
            state: State::Uncharged,
            delay: 0,
            flag,
        }
    }

    /// `setChargingCrossbow`.
    pub fn charging(&self, t: &mut Turn, on: bool) {
        t.mob.body.data.set(self.flag, Value::bool(on));
    }

    /// One tick at `target`: charging, where it `may`; one to two seconds'
    /// wait once it is loaded; the shot, once it `sees` it.
    pub fn tick(&mut self, t: &mut Turn, target: &Seen, may: bool, sees: bool) {
        match self.state {
            State::Uncharged if may => {
                let hand = hand(t);
                t.start_using(hand);
                self.state = State::Charging;
                self.charging(t, true);
            }
            State::Charging => {
                if !t.using() {
                    self.state = State::Uncharged;
                }
                let pull = t.ticks_using();
                // `getUseItem()`: empty once it stopped, whose charge time
                // is 1.25 seconds' too.
                let duration = match used(t) {
                    Some((_, stack)) => charge_duration(t, &stack),
                    None => (f(1.25) * 20.0).floor() as i32,
                };
                if pull >= duration {
                    release(t);
                    self.state = State::Charged;
                    self.delay = 20 + t.int(20);
                    self.charging(t, false);
                }
            }
            State::Charged => {
                self.delay -= 1;
                if self.delay == 0 {
                    self.state = State::ReadyToAttack;
                }
            }
            State::ReadyToAttack if sees => {
                // `performRangedAttack(target, 1.0F)`: a crossbow's
                // `performCrossbowAttack(this, 1.6F)`.
                attack(t, target, 1.6);
                self.state = State::Uncharged;
            }
            State::Uncharged | State::ReadyToAttack => {}
        }
    }
}

fn shoot(t: &mut Turn, slot: Slot, weapon: &Value, target: &Seen, power: f32) {
    let projectiles = match items::component(weapon, CHARGED).and_then(Value::as_list) {
        Some(l) if !l.is_empty() => l.to_vec(),
        _ => return,
    };
    let mut weapon = with_loaded(weapon, Vec::new());
    t.mob.body.mob.equipment.set(slot, Some(weapon.clone()));
    let difficulty = match t.level.difficulty {
        Difficulty::Peaceful => 0,
        Difficulty::Easy => 1,
        Difficulty::Normal => 2,
        Difficulty::Hard => 3,
    };
    let uncertainty = (14 - difficulty * 4) as f32;
    // `ProjectileWeaponItem.shoot`: the angles of Multishot's spread.
    let max_angle = value_hook(t, &weapon, ValueHook::ProjectileSpread, 0.0);
    let n = projectiles.len();
    let step = if n == 1 {
        0.0
    } else {
        2.0 * max_angle / (n - 1) as f32
    };
    let offset = ((n - 1) % 2) as f32 * step / 2.0;
    let mut direction = 1.0f32;
    let firework = t.level.facts.items.id(FIREWORK);
    for (i, projectile) in projectiles.iter().enumerate() {
        let angle = offset + direction * ((i as i32 + 1) / 2) as f32 * step;
        direction = -direction;
        let rocket = items::item_id(projectile).is_some_and(|id| Some(id) == firework);
        // `AbstractArrow(mob)`: at its eyes less a tenth (a rocket's 0.15).
        let lower = if rocket { 0.15f32 } else { 0.1f32 };
        let from = [t.x(), t.eye_y() - lower as f64, t.z()];
        let vector = shot_vector(t, target, from[1], angle);
        let pitch = shot_pitch(t, i);
        let mut m = Map::new();
        m.insert_atom("from", Value::vec3(from));
        m.insert_atom("vector", Value::vec3(vector.map(f64::from)));
        m.insert_atom("power", Value::Float(power as f64));
        m.insert_atom("uncertainty", Value::Float(uncertainty as f64));
        m.insert_atom("projectile", projectile.clone());
        m.insert_atom("weapon", weapon.clone());
        m.insert_atom("pitch", Value::Float(pitch as f64));
        m.insert_atom("at", Value::vec3(t.pos()));
        t.effect(Effect::ShootCrossbow(Value::Map(m)));
        // `hurtAndBreak(getDurabilityUse)`: Unbreaking draws on the level's
        // random.
        let cost = if rocket { 3 } else { 1 };
        let Some(ctx) = t.ctx else { continue };
        let mut draws = Legacy {
            random: &mut t.level.random,
            held: None,
        };
        let (living, facts) = (ctx.rules.living, ctx.rules.facts);
        let answers = &t.mob.body.mob.asked.answers;
        let wear = durability::hurt_and_break(living, facts, (&weapon, answers), cost, &mut draws);
        match wear {
            Wear::Worn(next) => {
                weapon = next;
                t.mob.body.mob.equipment.set(slot, Some(weapon.clone()));
            }
            Wear::Broken(_) => {
                t.mob.body.mob.equipment.set(slot, None);
                break;
            }
            Wear::Unchanged => {}
        }
    }
}

/// `CrossbowItem.getShotPitch`: the first unpitched, the others from the
/// mob's random, high and low in turn.
fn shot_pitch(t: &mut Turn, index: usize) -> f32 {
    if index == 0 {
        return 1.0;
    }
    let decider = if index & 1 == 1 { 0.63f32 } else { 0.43f32 };
    let r = t.random.float();
    1.0f32 / (r * 0.5 + 1.8) + decider
}

/// `CrossbowItem.shootProjectile`'s aim at a target: toward a third of its
/// height, raised a fifth of the horizontal distance, from the projectile's
/// height, then `getProjectileShotVector` turned by `angle` degrees.
fn shot_vector(t: &Turn, target: &Seen, from_y: f64, angle: f32) -> [f32; 3] {
    let xd = target.x() - t.x();
    let zd = target.z() - t.z();
    let distance = (xd * xd + zd * zd).sqrt();
    let yd = target.y() + target.height * 0.3333333333333333 - from_y + distance * f(0.2);
    projectile_shot_vector(t, [xd as f32, yd as f32, zd as f32], angle)
}

/// JOML's `Vector3f.normalize` (no fused multiply-add).
fn normalize(v: [f32; 3]) -> [f32; 3] {
    let scalar = 1.0f32 / ((v[0] * v[0] + (v[1] * v[1] + v[2] * v[2])) as f64).sqrt() as f32;
    v.map(|c| c * scalar)
}

fn cross(a: [f32; 3], b: [f32; 3]) -> [f32; 3] {
    [
        a[1] * b[2] + -a[2] * b[1],
        a[2] * b[0] + -a[0] * b[2],
        a[0] * b[1] + -a[1] * b[0],
    ]
}

/// JOML's `Vector3f.rotateAxis(angle, axis)`.
fn rotate_axis(v: [f32; 3], angle: f32, [ax, ay, az]: [f32; 3]) -> [f32; 3] {
    let one = |c: f32| c.abs() == 1.0;
    if ay == 0.0 && az == 0.0 && one(ax) {
        return rotate_x(v, ax * angle);
    }
    if ax == 0.0 && az == 0.0 && one(ay) {
        return rotate_y(v, ay * angle);
    }
    if ax == 0.0 && ay == 0.0 && one(az) {
        return rotate_z(v, az * angle);
    }
    let [x, y, z] = v;
    let half = angle * 0.5;
    let sin = (half as f64).sin() as f32;
    let (qx, qy, qz) = (ax * sin, ay * sin, az * sin);
    let qw = cos_from_sin(sin, half);
    let (w2, x2, y2, z2, zw) = (qw * qw, qx * qx, qy * qy, qz * qz, qz * qw);
    let (xy, xz, yw, yz, xw) = (qx * qy, qx * qz, qy * qw, qy * qz, qx * qw);
    [
        (w2 + x2 - z2 - y2) * x + (-zw + xy - zw + xy) * y + (yw + xz + xz + yw) * z,
        (xy + zw + zw + xy) * x + (y2 - z2 + w2 - x2) * y + (yz + yz - xw - xw) * z,
        (xz - yw + xz - yw) * x + (yz + yz + xw + xw) * y + (z2 - y2 - x2 + w2) * z,
    ]
}

/// JOML's `Math.cosFromSin(sin, angle)` without fast math.
fn cos_from_sin(sin: f32, angle: f32) -> f32 {
    use std::f32::consts::PI;
    let cos = ((1.0f32 - sin * sin) as f64).sqrt() as f32;
    let a = angle + PI / 2.0;
    let mut b = a - ((a / (2.0 * PI)) as i32) as f32 * (2.0 * PI);
    if (b as f64) < 0.0 {
        b += 2.0 * PI;
    }
    if b >= PI {
        -cos
    } else {
        cos
    }
}

fn sin_cos(angle: f32) -> (f32, f32) {
    let sin = (angle as f64).sin() as f32;
    (sin, cos_from_sin(sin, angle))
}

fn rotate_x(v: [f32; 3], angle: f32) -> [f32; 3] {
    let (sin, cos) = sin_cos(angle);
    [v[0], v[1] * cos - v[2] * sin, v[1] * sin + v[2] * cos]
}

fn rotate_y(v: [f32; 3], angle: f32) -> [f32; 3] {
    let (sin, cos) = sin_cos(angle);
    [v[0] * cos + v[2] * sin, v[1], -v[0] * sin + v[2] * cos]
}

fn rotate_z(v: [f32; 3], angle: f32) -> [f32; 3] {
    let (sin, cos) = sin_cos(angle);
    [v[0] * cos - v[1] * sin, v[0] * sin + v[1] * cos, v[2]]
}

/// `CrossbowItem.getProjectileShotVector`: the aim turned by `angle` degrees
/// about its own up (the aim turned a quarter about its right).
fn projectile_shot_vector(t: &Turn, aim: [f32; 3], angle: f32) -> [f32; 3] {
    let view = normalize(aim);
    let mut right = cross(view, [0.0, 1.0, 0.0]);
    if (right[0] * right[0] + (right[1] * right[1] + right[2] * right[2])) as f64 <= 1.0e-7 {
        // `getUpVector(1.0F)`: the view of its pitch less 90.
        let up = super::fmath::view_vector(t.pitch() - 90.0, t.yaw()).map(|c| c as f32);
        right = cross(view, up);
    }
    let up = rotate_axis(view, std::f32::consts::FRAC_PI_2, right);
    rotate_axis(view, angle * (std::f64::consts::PI / 180.0) as f32, up)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unturned_shot_keeps_its_aim() {
        let v = normalize([3.0, 1.0, 4.0]);
        let right = cross(v, [0.0, 1.0, 0.0]);
        let up = rotate_axis(v, std::f32::consts::FRAC_PI_2, right);
        assert_eq!(rotate_axis(v, 0.0, up), v);
        // A quarter turn about the right axis points the aim up.
        assert!(up[1] > 0.9);
    }

    #[test]
    fn multishot_turns_ten_degrees_each_way() {
        let v = normalize([1.0, 0.0, 0.0]);
        let right = cross(v, [0.0, 1.0, 0.0]);
        let up = rotate_axis(v, std::f32::consts::FRAC_PI_2, right);
        let a = rotate_axis(v, 10f32.to_radians(), up);
        let b = rotate_axis(v, -10f32.to_radians(), up);
        let dot = |p: [f32; 3]| p[0] * v[0] + p[1] * v[1] + p[2] * v[2];
        assert!((dot(a) - 10f32.to_radians().cos()).abs() < 1e-5);
        assert!((a[2] + b[2]).abs() < 1e-6 && a[2] != 0.0);
    }
}
