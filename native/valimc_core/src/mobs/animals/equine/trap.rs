//! `SkeletonTrapGoal` (VMC-046c4): a skeleton horse that lightning left as a
//! trap waits for a player within ten blocks, then calls a bolt that only
//! shows and is four: it and three more, each with a skeleton on it.

use super::{own, put, Breed, EquineOwn};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::Turn;
use crate::mobs::animals::{self, tamable};
use crate::mobs::model::{NativeMob, Slot};
use crate::mobs::monsters;
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{GameMode, Uuid};
use crate::mobs::term::{Atom, Value};

const NEAR: f64 = 10.0;
/// How long what it called cannot be hurt, in ticks.
const SHIELDED: i32 = 60;
const SPREAD: f64 = 1.1485;

/// The goal, there for every skeleton horse and idle but in a trap.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Trap;

impl Goal for Trap {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        tamable::flag(t.data(), "trap")
            && t.sensing.players.iter().any(|p| {
                p.alive && p.mode != GameMode::Spectator && t.distance_sq(p.position) < NEAR * NEAR
            })
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.can_use(t)
    }

    fn tick(&mut self, t: &mut Turn) {
        if tamable::flag(t.data(), "trap") {
            spring(t);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Equine.Trap"
    }
}

fn spring(t: &mut Turn) {
    let data = &mut t.mob.body.data;
    data.set("trap", Value::bool(false));
    data.set("tame", Value::bool(true));
    data.set_age(0);
    let kept = own(t);
    put(
        t,
        EquineOwn {
            sprung: true,
            ..kept
        },
    );
    let at = t.pos();
    t.effect(Effect::Bolt(at));
    let reason = Atom::from_static("triggered");
    let uuid = t.uuid;
    if let Some(rider) = skeleton(t, uuid, &reason) {
        t.effect(Effect::Summon(Box::new(rider)));
        for _ in 0..3 {
            let Some(mut horse) = spawn::summon(t, Breed::SKELETON_HORSE, at, &reason) else {
                continue;
            };
            horse.body.data.set("tame", Value::bool(true));
            horse.body.data.set_age(0);
            shield(&mut horse);
            let Some(rider) = skeleton(t, horse.uuid, &reason) else {
                continue;
            };
            let mut push = || SPREAD * (t.double() - t.double());
            let (x, z) = (push(), push());
            horse.body.velocity[0] += x;
            horse.body.velocity[2] += z;
            t.effect(Effect::Summon(Box::new(horse)));
            t.effect(Effect::Summon(Box::new(rider)));
        }
    }
}

fn shield(mob: &mut NativeMob) {
    mob.body.mob.living.health.shield = SHIELDED;
    mob.body.mob.persistent = true;
}

// `createSkeleton`, on `horse`.
fn skeleton(t: &mut Turn, horse: Uuid, reason: &Atom) -> Option<NativeMob> {
    let mut mob = spawn::summon(t, "minecraft:skeleton", t.pos(), reason)?;
    shield(&mut mob);
    mob.body.mob.riding.vehicle = Some(horse);
    let equipment = &mut mob.body.mob.equipment;
    if equipment.get(Slot::Head).is_none() {
        if let Some(helmet) = animals::item(t.level.facts, "minecraft:iron_helmet") {
            equipment.set(Slot::Head, Some(monsters::stack(helmet)));
        }
    }
    // By its own random, which begins with it.
    let mut random = LegacyRandom::new(t.next_seed());
    for slot in [Slot::Mainhand, Slot::Head] {
        if let Some(stack) = mob.body.mob.equipment.get(slot).cloned() {
            let stack = spawn::enchant_anew(t, stack, &mut random);
            mob.body.mob.equipment.set(slot, Some(stack));
        }
    }
    Some(mob)
}
