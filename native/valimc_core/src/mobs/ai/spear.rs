//! A mob charging with a spear (`KineticWeapon`, VMC-046f3): while it holds
//! the spear lowered, everything along its look within reach is stabbed once
//! in the weapon's cooldown. How fast it goes that way, and how much faster
//! than its target, decides whether the stab throws a rider off, pushes and
//! hurts, and how hard. A rider goes as fast as what carries it.

use super::effect::Effect;
use super::fmath::{f, view_vector};
use super::random_pos;
use super::shapes::Collider;
use super::turn::{Seen, Turn};
use crate::mobs::combat;
use crate::mobs::living::facts::Spear;
use crate::mobs::living::{items, mob as living_mob};
use crate::mobs::model::{Hand, Slot};
use crate::mobs::riding::Mount;
use crate::mobs::sensing::{Entity, GameMode, Kind, Ref, Uuid};
use crate::mobs::term::Value;
use crate::physics::border::Border;
use crate::physics::table::Context;
use crate::physics::{ray, Aabb};

/// How much less a mob's charge needs of its speeds than a player's.
const MOB_FACTOR: f32 = 0.2;
/// `EntityEvent.KINETIC_HIT`.
const HIT: i32 = 2;

/// The spear `stack` is (`has(KINETIC_WEAPON)`), by its item.
fn of<'w>(t: &Turn<'_, 'w>, stack: &Value) -> Option<&'w Spear> {
    if items::removed(stack, "minecraft:kinetic_weapon") {
        return None;
    }
    let rules = t.ctx.as_ref()?.rules;
    rules.living.item(items::item_id(stack)?).spear.as_ref()
}

/// The spear in its main hand.
pub fn held<'w>(t: &Turn<'_, 'w>) -> Option<&'w Spear> {
    of(t, t.mob.body.mob.equipment.get(Slot::Mainhand)?)
}

/// The spear it uses or, using nothing, holds (`getActiveItem`).
pub fn active<'w>(t: &Turn<'_, 'w>) -> Option<&'w Spear> {
    let hand = t.mob.body.mob.using.as_ref().map(|u| u.hand);
    let slot = match hand {
        Some(Hand::OffHand) => Slot::Offhand,
        _ => Slot::Mainhand,
    };
    of(t, t.mob.body.mob.equipment.get(slot)?)
}

/// `Mob.chargeSpeedModifier` of what it rides at the bottom of its stack.
pub fn mount_speed(t: &Turn) -> f64 {
    let root = t.mob.body.mob.riding.root;
    let name = root
        .and_then(|root| t.sensing.mob(&root))
        .and_then(|mob| t.level.facts.entities.name(mob.type_id));
    f(match name {
        Some("minecraft:camel_husk") => 4.0,
        Some("minecraft:zombie_horse") => 1.4,
        _ => 1.0,
    })
}

/// How much further from its target it goes on a mount.
fn further(t: &Turn) -> f64 {
    if t.mob.body.mob.riding.is_passenger() {
        2.0
    } else {
        0.0
    }
}

/// A place 6 to 7 blocks from its target at `from`, `distance` away now.
pub fn past(t: &mut Turn, distance: f64, from: [f64; 3]) -> Option<[f64; 3]> {
    let by = further(t) - distance;
    random_pos::land_between(t, 6.0 + by, 7.0 + by, 7, from)
}

/// One 9 to 11 blocks from it, where it waits before the next charge.
pub fn away(t: &mut Turn, distance: f64, from: [f64; 3]) -> Option<[f64; 3]> {
    let by = further(t) - distance;
    random_pos::land_between(t, (9.0 + by).max(0.0), (11.0 + by).max(1.0), 7, from)
}

/// The uuid at the bottom of the stack mob `uuid` is in.
fn root(t: &Turn, uuid: Uuid) -> Uuid {
    let mut at = uuid;
    // A stack is no higher than its section's mobs are many.
    for _ in t.sensing.mobs() {
        match t.sensing.mob(&at).and_then(|m| m.vehicle) {
            Some(vehicle) => at = vehicle,
            None => break,
        }
    }
    at
}

/// How far player `uuid` came in its last tick.
fn player(t: &Turn, uuid: Uuid) -> [f64; 3] {
    let players = &t.sensing.players;
    let known = players.iter().find(|p| p.uuid == uuid);
    known.map_or([0.0; 3], |p| p.movement)
}

/// `KineticWeapon.getMotion` of the mob `root`, which rides nothing: how far
/// it came in its last tick, a second long.
fn motion(t: &mut Turn, root: Uuid) -> [f64; 3] {
    let steered = t.steer.as_ref().map(|s| &*s.mob);
    let speed = if root == t.uuid {
        t.mob.body.mob.riding.speed
    } else if let Some(mob) = steered.filter(|m| m.uuid == root) {
        mob.body.mob.riding.speed
    } else {
        let outside = t.outside.as_deref();
        match outside.and_then(|o| o.speed(&root)) {
            Some((_, Some(driver))) => player(t, driver),
            Some((speed, None)) => speed,
            None => [0.0; 3],
        }
    };
    speed.map(|v| v * 20.0)
}

fn dot(a: [f64; 3], b: [f64; 3]) -> f64 {
    a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
}

fn along(from: [f64; 3], look: [f64; 3], by: f64) -> [f64; 3] {
    std::array::from_fn(|a| from[a] + look[a] * by)
}

fn holds(b: &Aabb, p: [f64; 3]) -> bool {
    (0..3).all(|a| p[a] >= b.min[a] && p[a] < b.max[a])
}

/// Where a collider ray from `from` toward `to` ends, if a block or the
/// border stops it.
fn stopped(t: &Turn, from: [f64; 3], to: [f64; 3]) -> Option<[f64; 3]> {
    let border = t.level.border.map(|[min_x, min_z, max_x, max_z]| Border {
        min_x,
        min_z,
        max_x,
        max_z,
    });
    let source = Collider(t.level);
    let context = Context::default();
    ray::clip_including_border(
        &source,
        t.level.physics,
        from,
        to,
        &context,
        border.as_ref(),
    )
    .ok()
    .filter(|hit| !hit.miss)
    .map(|hit| hit.location)
}

/// What a stab can land on.
#[derive(Clone, Copy)]
struct Target {
    reference: Ref,
    type_id: Option<u16>,
    mode: Option<GameMode>,
    riding: bool,
    /// A boat or a minecart: nothing pushes it or throws it off.
    vehicle: bool,
}

impl Target {
    fn of(s: &Seen) -> Target {
        Target {
            reference: s.reference,
            type_id: s.type_id,
            mode: s.mode,
            riding: s.riding,
            vehicle: false,
        }
    }

    fn vehicle(mount: &Mount) -> Target {
        Target {
            reference: Ref {
                kind: Kind::Mob,
                uuid: mount.uuid,
            },
            type_id: Some(mount.type_id),
            mode: None,
            riding: false,
            vehicle: true,
        }
    }
}

/// `ProjectileUtil.getHitEntitiesAlong` with `PiercingWeapon.canHitEntity`:
/// the mobs, players, boats and minecarts its look meets within the spear's
/// reach.
fn targets(t: &Turn, spear: &Spear) -> Vec<Target> {
    let look = view_vector(t.pitch(), t.head());
    let eye = [t.x(), t.eye_y(), t.z()];
    let ahead = dot(t.velocity(), look).max(0.0);
    let from = along(eye, look, spear.reach[0] as f64);
    let mut to = along(eye, look, spear.reach[1] as f64 + ahead);
    if let Some(at) = stopped(t, eye, to) {
        to = at;
        let far = |p: [f64; 3]| {
            let d: [f64; 3] = std::array::from_fn(|a| p[a] - eye[a]);
            dot(d, d)
        };
        if far(to) < far(from) {
            return Vec::new();
        }
    }
    let half = spear.margin as f64 / 2.0;
    let area = Aabb {
        min: from.map(|v| v - half),
        max: from.map(|v| v + half),
    }
    .expand_towards(std::array::from_fn(|a| to[a] - from[a]))
    .inflate(1.0);
    let own = root(t, t.uuid);
    let players = t.sensing.players.iter();
    let players = players.filter(|p| p.mode != GameMode::Spectator);
    let mobs = t.sensing.mobs().iter();
    let mobs = mobs.filter(|m| m.uuid != t.uuid && root(t, m.uuid) != own);
    let hit = |b: &Aabb| {
        super::shapes::intersects(b, &area) && meets(t, b, from, to, spear.margin as f64)
    };
    let mut out: Vec<Target> = mobs
        .map(|m| Seen::of(Entity::Mob(m)))
        .chain(players.map(|p| Seen::of(Entity::Player(p))))
        .filter(|s| s.alive && hit(&s.bbox))
        .map(|s| Target::of(&s))
        .collect();
    let vehicles = t.outside.as_deref().map_or_else(Vec::new, |o| o.vehicles());
    let vehicles = vehicles.into_iter().map(|(_, m)| m);
    let boxed = |m: &Mount| {
        let [x0, y0, z0, x1, y1, z1] = m.bounding_box(t.level.facts)?;
        Some(Aabb::new([x0, y0, z0], [x1, y1, z1]))
    };
    out.extend(
        vehicles
            .filter(|m| m.uuid != own && boxed(m).is_some_and(|b| hit(&b)))
            .map(Target::vehicle),
    );
    out
}

/// `getManyEntityHitResult` of one box: the segment starts in it or enters
/// it, or comes within `margin` of it with nothing in between.
fn meets(t: &Turn, b: &Aabb, from: [f64; 3], to: [f64; 3], margin: f64) -> bool {
    if holds(b, from) || b.clip(from, to).is_some() {
        return true;
    }
    let Some(outside) = b.inflate(margin).clip(from, to) else {
        return false;
    };
    let center = std::array::from_fn(|a| b.min[a] + (b.max[a] - b.min[a]) * 0.5);
    let end = stopped(t, outside, center).unwrap_or(center);
    b.clip(outside, end).is_some()
}

/// `KineticWeapon.damageEntities` after `used` ticks of use.
pub fn use_tick(t: &mut Turn, stack: &Value, used: i32) {
    let Some(spear) = of(t, stack) else { return };
    // Past its last condition no stab does anything.
    let last = [&spear.dismount, &spear.knockback, &spear.damage]
        .into_iter()
        .flatten()
        .map(|c| c.ticks)
        .max();
    let used = used - spear.delay;
    if used < 0 || last.is_none_or(|last| used > last) {
        return;
    }
    let Some(rules) = t.ctx.as_ref().map(|ctx| *ctx.rules) else {
        return;
    };
    let Some(ty) = rules.of(&t.mob.body.entity_type) else {
        return;
    };
    let look = view_vector(t.pitch(), t.yaw());
    let own = root(t, t.uuid);
    let own = dot(look, motion(t, own));
    let base = f(living_mob::base(
        rules.living,
        rules.facts,
        ty,
        &t.mob.body.mob.attributes,
        rules.living.attributes.attack_damage,
    ));
    let mut affected = false;
    for target in targets(t, spear) {
        let uuid = target.reference.uuid;
        let now = t.level.time;
        let stabbed = &mut t.mind.stabbed;
        match stabbed.iter_mut().find(|(u, _)| *u == uuid) {
            Some((_, at)) if now - *at < spear.cooldown as i64 => continue,
            Some((_, at)) => *at = now,
            None => stabbed.push((uuid, now)),
        }
        let is_player = target.reference.kind == Kind::Player;
        let theirs = if is_player {
            player(t, uuid).map(|v| v * 20.0)
        } else {
            let root = root(t, uuid);
            motion(t, root)
        };
        let relative = (own - dot(look, theirs)).max(0.0);
        let holds = |c: &Option<crate::mobs::living::facts::Charge>| {
            let factor = MOB_FACTOR as f64;
            c.as_ref().is_some_and(|c| {
                used <= c.ticks
                    && own >= c.speed as f64 * factor
                    && relative >= c.relative as f64 * factor
            })
        };
        let (knocks, hurts) = (holds(&spear.knockback), holds(&spear.damage));
        if !(holds(&spear.dismount) || knocks || hurts) {
            continue;
        }
        let damage = f(base + (relative * spear.multiplier as f64).floor());
        let Some(target_type) = target
            .type_id
            .or_else(|| rules.facts.entities.id("minecraft:player"))
        else {
            continue;
        };
        let kept = "minecraft:cannot_be_dismounted_by_item_usage";
        let dismounts =
            holds(&spear.dismount) && target.riding && !rules.facts.entity_tag(target_type, kept);
        let Some(mut hit) = combat::mob_blow(&rules, t.mob, t.id, target_type, Some(damage)) else {
            return;
        };
        hit.stab = Some((hurts, knocks));
        // `causeExtraKnockback` slows the one that pushes, each time.
        if knocks && !target.vehicle {
            let extra = hit.extra_knockback.is_some_and(|(power, _)| power > 0.0);
            for _ in 0..1 + extra as usize {
                let v = &mut t.mob.body.velocity;
                (v[0], v[2]) = (v[0] * 0.6, v[2] * 0.6);
            }
        }
        let hurt = hurts
            && match is_player {
                // Its session tells whether it hurt; here, by its mode.
                true => target.mode != Some(GameMode::Creative),
                false => target.vehicle || strike(t, &target.reference, &hit),
            };
        affected |= knocks || hurt || dismounts;
        if target.vehicle && !hurts {
            continue;
        }
        t.effect(Effect::Stab {
            target: target.reference,
            hit: Box::new(hit),
            dismounts,
        });
    }
    if affected {
        t.effect(Effect::Event(HIT));
    }
}

/// Whether `hit` hurts the mob `target`, which is sensed dead if it kills
/// it; the section lands it after the turn.
fn strike(t: &mut Turn, target: &Ref, hit: &combat::Hit) -> bool {
    let Some(outside) = t.outside.as_deref() else {
        return true;
    };
    let (hurt, killed) = outside.stab(target, hit);
    if killed {
        let uuid = target.uuid;
        t.sensing.resense(&uuid, |m| m.alive = false);
        let hooks = t.hooks;
        hooks.killed(t, target);
    }
    hurt
}
