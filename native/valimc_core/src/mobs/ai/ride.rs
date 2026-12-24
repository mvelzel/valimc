//! A mob that gets on another or off it in its own turn (VMC-046f2), as
//! `Entity.startRiding` and `stopRiding` have it. The turn changes what the
//! mob itself says it rides and what the others sense of the two; the section
//! links them once the turn is over (`MobSection::board`).

use super::brain::{sensed_memory, Mem};
use super::{leash, Effect, Turn};
use crate::mobs::riding::BOARDING_COOLDOWN;
use crate::mobs::sensing::Uuid;

/// What it rides.
pub fn vehicle(t: &Turn) -> Option<Uuid> {
    t.mob.body.mob.riding.vehicle
}

/// `startRiding(vehicle)` of a mob on foot, on a mob with one place: whether
/// it rides now. Its lead goes.
pub fn start(t: &mut Turn, onto: Uuid) -> bool {
    let me = t.uuid;
    let mut root = onto;
    let mut at = Some(onto);
    while let Some(v) = at {
        if v == me {
            return false;
        }
        root = v;
        at = t.sensing.mob(&v).and_then(|m| m.vehicle);
    }
    let riding = &t.mob.body.mob.riding;
    let able = riding.vehicle.is_none() && riding.boarding_cooldown <= 0;
    let Some(place) = t
        .sensing
        .mob(&onto)
        .filter(|m| able && m.rider.is_none())
        .map(|m| m.position)
    else {
        return false;
    };
    t.mob.body.mob.riding.vehicle = Some(onto);
    t.mob.body.mob.riding.root = Some(root);
    t.sensing.resense(&onto, |m| m.rider = Some(me));
    t.sensing.resense(&me, |m| m.vehicle = Some(onto));
    event(t, "entity_mount", place);
    if t.mob.body.mob.leash.is_some() {
        leash::drop(t);
    }
    true
}

/// `stopRiding` of a mob on a mob: put down where that one lets it off.
pub fn stop(t: &mut Turn) {
    let Some(from) = vehicle(t) else {
        return;
    };
    let me = t.uuid;
    let to = t.outside.take().and_then(|outside| {
        let to = outside.dismount(t, &from);
        t.outside = Some(outside);
        to
    });
    let riding = &mut t.mob.body.mob.riding;
    riding.vehicle = None;
    riding.root = None;
    riding.vehicle_box = None;
    riding.boarding_cooldown = BOARDING_COOLDOWN;
    t.steer = None;
    t.sensing.resense(&me, |m| m.vehicle = None);
    if let Some(place) = t.sensing.mob(&from).map(|m| m.position) {
        t.sensing.resense(&from, |m| m.rider = None);
        event(t, "entity_dismount", place);
    }
    if let Some(to) = to {
        t.mob.position = to;
        t.mind.snapped = Some([to[0], to[2]]);
    }
}

/// Whether the brain of the mob `uuid` remembers that it was hurt.
pub fn hurt(t: &Turn, uuid: &Uuid) -> bool {
    t.sensing
        .mob(uuid)
        .is_some_and(|m| sensed_memory(m.extra.memories.as_ref(), Mem::HurtBy).is_some())
}

fn event(t: &mut Turn, event: &'static str, at: [f64; 3]) {
    t.effect(Effect::GameEvent {
        event,
        cell: at.map(|c| c.floor() as i32),
    });
}
