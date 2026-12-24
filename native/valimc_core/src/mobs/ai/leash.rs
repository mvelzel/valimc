//! A mob on a lead (VMC-081d), ported from `Valimc.AI.Leash`: vanilla's
//! `Leashable.tickLeash` at the end of `Entity.baseTick`.
//!
//! The mob's `leash` names its holder: a player its AI senses, a mob
//! (VMC-043n4) of its own section or, over the border, of another of its
//! group (`Sensing::holders`), a boat (`Level::boats`), or a fence knot at a
//! block (`Level::knots`).
//! A saved lead names whom it had by uuid alone, player or mob. A lead
//! restored from a record looks for its holder (a missing knot is made
//! again) and drops after 100 ticks without one. A holder gone, dead or
//! broken drops the lead (an item while `entity_drops` is on), and so does
//! the death of the mob itself. With its holder its home is the holder's
//! block (radius 5); past 12 blocks between the boxes' centres (more for a
//! happy ghast) the lead breaks; past the slack the lead pulls it as a
//! damped spring; closer, it walks toward the holder unless panicking. Its
//! yaw turns by the lead's angular momentum, which friction slows.
//!
//! What a ghast holds of a horse or a sniffer hangs on four leads, one at
//! each corner of the two (`Kind::quad_lead`, `Kind::quad_holder`), and a
//! happy ghast shows that it holds such a one (`Held`).

use super::brain::Mem;
use super::effect::Effect;
use super::fmath::{self, emax, f};
use super::goal::MOVE;
use super::navigation;
use super::turn::Turn;
use super::Extra;
use crate::mobs::kinds::Kind;
use crate::mobs::model::{Home, Leash, LeashHolder};
use crate::mobs::sensing::{Entity, Kind as RefKind, Ref, SensedMob, Uuid};
use crate::physics::lead::{self, normalize, End};
pub use crate::physics::lead::{between, REACH};

const KNOT_WIDTH: f64 = 0.375;
const KNOT_HEIGHT: f64 = 0.5;

/// A holder as the lead reads it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Holder {
    pub end: End,
    pub id: Option<i32>,
    /// `supportQuadLeashAsHolder`.
    pub quad: bool,
}

/// `notifyLeashHolder` of a mob on four leads, to the mob that holds it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Held;

/// `LeashFenceKnotEntity` at block `pos`: its centre, 0.375 up.
pub fn knot(pos: [i32; 3], id: Option<i32>) -> Holder {
    Holder {
        end: End {
            position: [
                pos[0] as f64 + 0.5,
                pos[1] as f64 + 0.375,
                pos[2] as f64 + 0.5,
            ],
            width: KNOT_WIDTH,
            height: KNOT_HEIGHT,
            yaw: 0.0,
            movement: [0.0; 3],
        },
        id,
        quad: false,
    }
}

/// The mob `uuid` as its leads read it: of this section, else of another
/// (`Sensing::holders`).
pub fn row<'t>(t: &'t Turn, uuid: &Uuid) -> Option<&'t SensedMob<Extra>> {
    t.sensing.mob(uuid).or_else(|| {
        let mut holders = t.sensing.holders.iter();
        holders.find(|(h, _)| h == uuid)?.1.as_ref()
    })
}

/// Whether the section of the mob `uuid` is not at hand: nothing can be said
/// of what it holds.
fn away(t: &Turn, uuid: &Uuid) -> bool {
    let mut holders = t.sensing.holders.iter();
    t.sensing.mob(uuid).is_none()
        && t.level.boat(uuid).is_none()
        && holders.any(|(h, row)| h == uuid && row.is_none())
}

/// `getKnownMovement` of a mob that moves by `velocity`: its driver's, if it
/// has one.
fn known(t: &Turn, driver: Option<Uuid>, velocity: [f64; 3]) -> [f64; 3] {
    driver
        .and_then(|d| t.sensing.players.iter().find(|p| p.uuid == d))
        .map_or(velocity, |p| p.movement)
}

/// `holder/2`: the holder the lead names, or None where it cannot interact
/// with the level.
pub fn holder(t: &Turn, holder: &LeashHolder) -> Option<Holder> {
    match holder {
        LeashHolder::Player(uuid) => {
            let r = Ref {
                kind: RefKind::Player,
                uuid: *uuid,
            };
            match t.sensing.entity(&r) {
                Some(Entity::Player(p)) if p.alive => Some(Holder {
                    end: End {
                        position: p.position,
                        width: p.width,
                        height: p.height,
                        yaw: p.yaw,
                        movement: p.movement,
                    },
                    id: Some(p.id),
                    quad: false,
                }),
                _ => None,
            }
        }
        LeashHolder::Mob(uuid) => match row(t, uuid) {
            Some(m) if m.alive => Some(Holder {
                end: End {
                    position: m.position,
                    width: m.width,
                    height: m.height,
                    yaw: f64::from(m.yaw),
                    movement: known(t, m.rider.filter(|_| m.driven), m.movement),
                },
                id: Some(m.id),
                quad: t
                    .ctx
                    .and_then(|c| c.kinds.kind(m.type_id))
                    .is_some_and(|k| k.quad_holder()),
            }),
            Some(_) => None,
            None => t.level.boat(uuid),
        },
        LeashHolder::Knot(pos) => t.level.knot(*pos).map(|id| knot(*pos, Some(id))),
    }
}

/// What a mob that leads others (a wandering trader) shows them of itself
/// (`Kind::own_sensed`): how long it stays and who last hurt it, with the
/// tick.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Leader {
    pub despawn_delay: i64,
    pub hurt_by: Option<(Ref, i64)>,
}

/// The leader the mob of the turn is led by, if it is one.
pub fn leader(t: &Turn) -> Option<Leader> {
    let leash = t.mob.body.mob.leash.as_ref().filter(|l| !l.restored)?;
    let LeashHolder::Mob(uuid) = &leash.holder else {
        return None;
    };
    let own = row(t, uuid)?.extra.own.as_deref()?;
    own.as_any().downcast_ref().copied()
}

/// `tickLeash`: one tick of the mob's lead, if it has one.
pub fn tick(kind: &dyn Kind, t: &mut Turn) {
    let Some(leash) = t.mob.body.mob.leash.clone() else {
        return;
    };
    if let LeashHolder::Mob(uuid) = &leash.holder {
        if away(t, uuid) {
            return;
        }
    }
    let found = restore(t, &leash);
    match t.mob.body.mob.leash.clone() {
        Some(leash) if !leash.restored => held(kind, t, leash, found),
        _ => {}
    }
}

// `restoreLeashFromSave`.
fn restore(t: &mut Turn, leash: &Leash) -> Option<Holder> {
    if !leash.restored {
        return holder(t, &leash.holder);
    }
    // The uuid of a saved lead may be a mob's.
    let mut by = leash.holder.clone();
    let mut found = holder(t, &by);
    if let (None, LeashHolder::Player(uuid)) = (&found, &by) {
        by = LeashHolder::Mob(*uuid);
        found = holder(t, &by);
    }
    match (found, &leash.holder) {
        (Some(h), _) => {
            put_leash(
                t,
                Some(Leash {
                    holder: by,
                    id: h.id,
                    restored: false,
                    ..leash.clone()
                }),
            );
            Some(h)
        }
        (None, LeashHolder::Knot(pos)) => {
            let h = knot(*pos, None);
            t.effect(Effect::MakeKnot(*pos));
            put_leash(
                t,
                Some(Leash {
                    restored: false,
                    ..leash.clone()
                }),
            );
            Some(h)
        }
        (None, _) if t.mind.tick > 100 => {
            drop_item(t);
            put_leash(t, None);
            None
        }
        (None, _) => None,
    }
}

fn held(kind: &dyn Kind, t: &mut Turn, leash: Leash, holder: Option<Holder>) {
    let Some(holder) = holder else {
        return let_go(t);
    };
    let leash = Leash {
        id: holder.id,
        ..leash
    };
    put_leash(t, Some(leash.clone()));
    let distance = between(&end(t), &holder.end);
    let (stretch, snap) = kind.leash_reach();
    // `whenLeashedTo`: home at the holder's block.
    t.mob.body.mob.home = Some(Home {
        center: fmath::block(holder.end.position),
        radius: stretch as i32 - 1,
    });
    let quad = holder.quad && kind.quad_lead();
    if quad {
        notify(t, &leash.holder);
    }
    let mut leash = leash;
    if distance > snap {
        if let Some(id) = t.level.facts.sounds.id("minecraft:item.lead.break") {
            t.effect(Effect::SoundAt {
                id,
                source: "neutral",
                at: holder.end.position,
                volume: 1.0,
                pitch: 1.0,
            });
        }
        // `leashTooFarBehaviour`: the lead drops, `:move` goals stop.
        drop(t);
        t.mind.disabled |= MOVE;
    } else if distance > stretch - holder.end.width - t.width {
        match elastic(t, &holder, &leash, stretch, quad) {
            None => close(kind, t, &holder),
            Some(pulled) => {
                leash = pulled;
                pull(t);
                kind.pulled(t);
            }
        }
    } else {
        close(kind, t, &holder);
    }
    yaw(t, &leash);
}

/// The lead of a mob that died, or whose holder did (`tickLeash`): it drops
/// as anything does.
pub fn let_go(t: &mut Turn) {
    if t.level.rules.entity_drops {
        drop(t);
    } else {
        remove(t);
    }
}

// `notifyLeashHolder`: at once in its own section, at that one's next tick
// in another.
fn notify(t: &mut Turn, holder: &LeashHolder) {
    let LeashHolder::Mob(uuid) = *holder else {
        return;
    };
    if t.sensing.mob(&uuid).is_some() {
        t.effect(Effect::Own {
            mob: uuid,
            change: Box::new(Held),
        });
    } else {
        t.level.held_notes.push(uuid);
    }
}

// The yaw turns by the angular momentum, which friction slows.
fn yaw(t: &mut Turn, leash: &Leash) {
    t.mob.body.yaw = f(t.yaw() - leash.momentum);
    if t.mob.body.mob.leash.is_some() {
        let momentum = leash.momentum * angular_friction(t);
        if let Some(now) = &mut t.mob.body.mob.leash {
            now.momentum = momentum;
        }
    }
}

fn angular_friction(t: &Turn) -> f64 {
    let ground = t.on_ground().then(|| {
        let [x, y, z] = t.pos();
        let below = [fmath::floor(x), fmath::floor(y - 0.500001), fmath::floor(z)];
        t.level
            .block(below)
            .map_or(0.6, |state| t.level.physics.motion(state).friction as f64)
    });
    lead::angular_friction(ground, t.in_liquid())
}

// The mob as an end of its lead, moved by its driver or itself.
fn end(t: &Turn) -> End {
    let riding = &t.mob.body.mob.riding;
    let driver = riding.driven.as_ref().and(riding.front_player());
    End {
        position: t.pos(),
        width: t.width,
        height: t.height,
        yaw: t.yaw(),
        movement: known(t, driver, t.velocity()),
    }
}

// `checkElasticInteractions`: the leash with the pull applied to the mob, or
// None within the slack of every lead.
fn elastic(t: &mut Turn, holder: &Holder, leash: &Leash, slack: f64, quad: bool) -> Option<Leash> {
    let led = end(t);
    let own = if t.mob.body.mob.no_ai {
        [0.0; 3]
    } else {
        led.movement
    };
    let (pull, turn) = lead::pull(&led, own, &holder.end, slack, quad)?;
    let leash = Leash {
        momentum: leash.momentum + turn,
        ..leash.clone()
    };
    let [vx, vy, vz] = t.velocity();
    t.mob.body.velocity = [vx + pull[0], vy + pull[1], vz + pull[2]];
    put_leash(t, Some(leash.clone()));
    Some(leash)
}

// `onElasticLeashPull`: `checkFallDistanceAccumulation`.
fn pull(t: &mut Turn) {
    let vy = t.velocity()[1];
    let motion = &mut t.mob.body.mob.motion;
    if vy > -0.5 && motion.fall_distance > 1.0 {
        motion.fall_distance = 1.0;
    }
}

// `PathfinderMob.closeRangeLeashBehaviour`: toward the holder, two blocks
// short.
fn close(kind: &dyn Kind, t: &mut Turn, holder: &Holder) {
    if !kind.follows_lead() || panicking(t) {
        return;
    }
    t.mind.disabled &= !MOVE;
    let [x, y, z] = t.pos();
    let [hx, hy, hz] = holder.end.position;
    let (dx, dy, dz) = (hx - x, hy - y, hz - z);
    let sq = |v: f64| {
        let v = f(v);
        f(v * v)
    };
    let d = f(f(f(sq(dx) + sq(dy)) + sq(dz)).sqrt());
    let scale = emax(f(d - 2.0), 0.0);
    let [nx, ny, nz] = normalize([dx, dy, dz]);
    let target = [x + nx * scale, y + ny * scale, z + nz * scale];
    navigation::move_to(t, target, kind.leash_speed());
}

// `PathfinderMob.isPanicking`: its brain's memory or a running panic goal.
fn panicking(t: &Turn) -> bool {
    t.mind.goals.panics() || t.has(Mem::IsPanicking)
}

/// `dropLeash`: the lead goes, an item where the mob stands; a knot it held
/// checks whether it holds any other mob.
pub fn drop(t: &mut Turn) {
    drop_item(t);
    remove(t);
}

// `removeLeash`: no item; `onLeashRemoved`: no home.
fn remove(t: &mut Turn) {
    if let Some(Leash {
        holder: LeashHolder::Knot(pos),
        ..
    }) = &t.mob.body.mob.leash
    {
        let pos = *pos;
        t.effect(Effect::KnotFree(pos));
    }
    put_leash(t, None);
    t.mob.body.mob.home = None;
}

// `spawnAtLocation(LEAD)`.
fn drop_item(t: &mut Turn) {
    let at = t.pos();
    t.effect(Effect::Lead(at));
}

fn put_leash(t: &mut Turn, leash: Option<Leash>) {
    t.mob.body.mob.leash = leash;
}

/// `Mob.updateControlFlags` every fifth tick (after the tick): the goal
/// selector's flags enabled again, but those a controlling passenger takes
/// (VMC-044e4, `riding::control_flags`).
pub fn control_flags(t: &mut Turn) {
    if t.mind.tick % 5 == 0 {
        let controller = t.mob.body.mob.riding.controller;
        t.mind.disabled = crate::mobs::riding::control_flags(t.level.facts, t.type_id, controller);
        // It does not jump in a boat.
        if t.mob.body.mob.riding.in_boat {
            t.mind.disabled |= crate::mobs::ai::goal::JUMP;
        }
    }
}
