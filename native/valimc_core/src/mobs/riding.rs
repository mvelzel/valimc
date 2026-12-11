//! A mob riding a mob (VMC-044e4): vanilla's `Entity` riding for mobs, the
//! part raids need (a raider on a ravager) and VMC-046 extends to players,
//! boats and saddles.
//!
//! - **Links** (`MobSection`): a rider saves its vehicle's uuid
//!   (`Riding::vehicle`); the section links the two while it holds both, and
//!   a stack lives whole in its vehicle's section. A rider whose vehicle is
//!   not there when the section next ticks stands alone (`stand_alone`).
//! - **Getting on and off:** `start_riding` (`Entity.startRiding` without
//!   force: no loop, a free seat, the boarding cooldown, a saved type),
//!   `stop_riding` (`LivingEntity.stopRiding` and `dismountVehicle`: the
//!   vehicle's dismount location, or, from a vehicle that is gone, where the
//!   rider is, raised to the vehicle's feet) and `eject` (every passenger,
//!   last first).
//! - **Seats:** `seat` is `positionRider`: the vehicle's passenger
//!   attachment for the rider's index, rotated by the vehicle's yaw, less the
//!   rider's own vehicle attachment, rotated by its yaw (the entity facts'
//!   attachments, scaled with the body).
//! - **Control:** `controller` is `Mob.getControllingPassenger` with
//!   `canControlVehicle` (`#non_controlling_rider`); `control_flags` is
//!   `Mob.updateControlFlags` (`Ravager`'s keeps its goals for a raider).

use super::combat::Rules;
use super::facts::MobFacts;
use super::living::body as living_body;
use super::living::mob::Type;
use super::model::NativeMob;
use super::mth;
use super::section::MobSection;

/// `#dismounts_underwater`: a rider whose eyes are under water gets off.
pub const DISMOUNTS_UNDERWATER: &str = "minecraft:dismounts_underwater";
/// `#non_controlling_rider`: a rider that never steers its vehicle.
pub const NON_CONTROLLING_RIDER: &str = "minecraft:non_controlling_rider";

/// The boarding cooldown a passenger takes as it gets off
/// (`removePassenger`).
pub const BOARDING_COOLDOWN: i32 = 60;

/// How much its body is scaled from its type's dimensions (a baby's or a
/// scaled mob's attachments scale with it). The type's dimensions are
/// vanilla's floats, as `dimensions` gives them, so an unscaled body's
/// ratio is exactly 1.
fn scale(rules: &Rules, ty: Type, mob: &NativeMob) -> (f64, f64) {
    let [w, h, _] = living_body::dimensions(rules, ty, &mob.body);
    let ratio = |d: f64, base: f64| {
        let base = base as f32 as f64;
        if base > 0.0 {
            d / base
        } else {
            1.0
        }
    };
    (ratio(w, ty.facts.width), ratio(h, ty.facts.height))
}

/// `EntityAttachments.transformPoint`: `point.yRot(-yaw * DEG_TO_RAD)` with
/// vanilla's float angle and sine table.
fn rotate(point: [f64; 3], yaw: f64) -> [f64; 3] {
    let radians = -(yaw as f32) * (std::f64::consts::PI / 180.0) as f32;
    let cos = mth::cos(radians as f64) as f64;
    let sin = mth::sin(radians as f64) as f64;
    let [x, y, z] = point;
    [x * cos + z * sin, y, z * cos - x * sin]
}

/// `getPassengerAttachmentPoint` of `vehicle` for its passenger at `index`
/// (`getClamped`), rotated by its yaw.
pub fn passenger_point(rules: &Rules, ty: Type, vehicle: &NativeMob, index: usize) -> [f64; 3] {
    let points = &ty.facts.passenger_attachments;
    let p = match points.get(index.min(points.len().saturating_sub(1))) {
        Some(p) => *p,
        None => [0.0, ty.facts.height, 0.0],
    };
    let (sx, sy) = scale(rules, ty, vehicle);
    rotate([p[0] * sx, p[1] * sy, p[2] * sx], vehicle.body.yaw)
}

/// `getVehicleAttachmentPoint` of `rider`, rotated by its yaw.
pub fn vehicle_point(rules: &Rules, ty: Type, rider: &NativeMob) -> [f64; 3] {
    let p = ty.facts.vehicle_attachment;
    let (sx, sy) = scale(rules, ty, rider);
    rotate([p[0] * sx, p[1] * sy, p[2] * sx], rider.body.yaw)
}

/// `positionRider`: where `rider`, its vehicle's passenger at `index`, sits.
pub fn seat(
    rules: &Rules,
    vehicle_ty: Type,
    vehicle: &NativeMob,
    index: usize,
    rider_ty: Type,
    rider: &NativeMob,
) -> [f64; 3] {
    let at = passenger_point(rules, vehicle_ty, vehicle, index);
    let off = vehicle_point(rules, rider_ty, rider);
    let [x, y, z] = vehicle.position;
    [x + at[0] - off[0], y + at[1] - off[1], z + at[2] - off[2]]
}

/// `Entity.getDismountLocationForPassenger`: on top of its box, above its
/// feet (every mob vehicle this slice makes; horses, striders and camels
/// have their own, VMC-046).
pub fn dismount_location(rules: &Rules, ty: Type, vehicle: &NativeMob) -> [f64; 3] {
    let b = living_body::bounding_box(rules, ty, &vehicle.body, vehicle.position);
    [vehicle.position[0], b[4], vehicle.position[2]]
}

/// `canControlVehicle`.
pub fn can_control(rules: &Rules, ty: Type) -> bool {
    !rules.facts.entity_tag(ty.id, NON_CONTROLLING_RIDER)
}

/// `dismountsUnderwater`.
pub fn dismounts_underwater(rules: &Rules, ty: Type) -> bool {
    rules.facts.entity_tag(ty.id, DISMOUNTS_UNDERWATER)
}

/// `Mob.getControllingPassenger` of vehicle `id` (its first passenger, a
/// mob that may control it, while the vehicle has AI): the passenger's type.
pub fn controller(rules: &Rules, section: &MobSection, id: i32) -> Option<u16> {
    let slot = section.get(id)?;
    if slot.mob.body.mob.no_ai {
        return None;
    }
    let &(_, first) = slot.mob.body.mob.riding.passengers.first()?;
    let ty = rules.of(&section.get(first)?.mob.body.entity_type)?;
    can_control(rules, ty).then_some(ty.id)
}

/// `Mob.updateControlFlags` of a vehicle of type `vehicle` whose
/// controlling passenger is of type `controller`: the goal flags it loses
/// (move, jump and look; `Ravager`'s also its target flag, and none while a
/// raider controls it).
pub fn control_flags(facts: &MobFacts, vehicle: u16, controller: Option<u16>) -> u8 {
    use super::ai::goal::{JUMP, LOOK, MOVE, TARGET};
    let Some(c) = controller else { return 0 };
    let ravager = facts
        .entities
        .get(vehicle)
        .is_some_and(|t| t.name == "minecraft:ravager");
    match (ravager, facts.entity_tag(c, "minecraft:raiders")) {
        (true, true) => 0,
        (true, false) => MOVE | JUMP | LOOK | TARGET,
        (false, _) => MOVE | JUMP | LOOK,
    }
}

/// The root of mob `id`'s stack (itself when it rides nothing here).
pub fn root(section: &MobSection, id: i32) -> i32 {
    let mut at = id;
    for _ in 0..64 {
        match section
            .get(at)
            .and_then(|s| s.mob.body.mob.riding.vehicle_id)
        {
            Some(v) => at = v,
            None => break,
        }
    }
    at
}

/// Every passenger of mob `id`'s stack below it, each vehicle before its
/// passengers (`getIndirectPassengers`).
pub fn indirect_passengers(section: &MobSection, id: i32) -> Vec<i32> {
    fn collect(section: &MobSection, v: i32, out: &mut Vec<i32>, depth: u8) {
        let Some(slot) = section.get(v) else { return };
        if depth > 16 {
            return;
        }
        for &(_, p) in &slot.mob.body.mob.riding.passengers {
            out.push(p);
            collect(section, p, out, depth + 1);
        }
    }
    let mut out = Vec::new();
    collect(section, id, &mut out, 0);
    out
}

/// `Entity.startRiding(vehicle, force = false)` of mob `rider` on mob
/// `vehicle`, both here: refused when it rides it already, when the vehicle
/// rides it (a loop), when the vehicle's type is not saved, while its
/// boarding cooldown lasts or when the vehicle's seat is taken (a mob holds
/// one passenger). Unless `force`. It gets off what it rode first. It is not
/// moved: its vehicle's next tick seats it.
pub fn start_riding(
    rules: &Rules,
    section: &mut MobSection,
    rider: i32,
    vehicle: i32,
    force: bool,
) -> bool {
    let (Some(r), Some(v)) = (section.get(rider), section.get(vehicle)) else {
        return false;
    };
    if rider == vehicle || r.mob.body.mob.riding.vehicle_id == Some(vehicle) {
        return false;
    }
    let Some(vty) = rules.of(&v.mob.body.entity_type) else {
        return false;
    };
    if !vty.facts.saved {
        return false;
    }
    let mut at = Some(vehicle);
    while let Some(x) = at {
        if x == rider {
            return false;
        }
        at = section
            .get(x)
            .and_then(|s| s.mob.body.mob.riding.vehicle_id);
    }
    let free = v.mob.body.mob.riding.passengers.is_empty();
    if !force && (r.mob.body.mob.riding.boarding_cooldown > 0 || !free) {
        return false;
    }
    if section
        .get(rider)
        .is_some_and(|s| s.mob.body.mob.riding.is_passenger())
    {
        stop_riding(rules, section, rider, false);
    }
    section.ride(rider, vehicle);
    true
}

/// `LivingEntity.stopRiding` of mob `id`: it leaves its vehicle (which keeps
/// it no more), takes the boarding cooldown and is put down where
/// `dismountVehicle` puts it: at its vehicle's dismount location, or, when
/// the vehicle is going (`vehicle_gone`), where it is, raised to the
/// vehicle's feet (vanilla also looks for a free spot there, which an open
/// space does not change). Where it was put, if it moved.
pub fn stop_riding(
    rules: &Rules,
    section: &mut MobSection,
    id: i32,
    vehicle_gone: bool,
) -> Option<[f64; 3]> {
    let slot = section.get(id)?;
    let vehicle = slot.mob.body.mob.riding.vehicle_id;
    let was = slot.mob.body.mob.riding.vehicle;
    was?;
    let to = vehicle.and_then(|v| section.get(v)).and_then(|v| {
        let vty = rules.of(&v.mob.body.entity_type)?;
        Some(if vehicle_gone {
            let p = slot.mob.position;
            [p[0], p[1].max(v.mob.position[1]), p[2]]
        } else {
            dismount_location(rules, vty, &v.mob)
        })
    });
    section.unride(id);
    let slot = section.get_mut(id)?;
    slot.mob.body.mob.riding.boarding_cooldown = BOARDING_COOLDOWN;
    slot.mob.body.mob.riding.vehicle_box = None;
    let to = to?;
    slot.mob.position = to;
    section.relocate(id);
    // `teleportPassengers`: its own passengers follow it (seated at their
    // vehicle's next tick).
    Some(to)
}

/// `ejectPassengers` of mob `id` (its passengers, last first), from a
/// vehicle that is going when `gone`: the riders put down, with where.
pub fn eject(rules: &Rules, section: &mut MobSection, id: i32, gone: bool) -> Vec<(i32, [f64; 3])> {
    let passengers: Vec<i32> = section.get(id).map_or_else(Vec::new, |s| {
        s.mob
            .body
            .mob
            .riding
            .passengers
            .iter()
            .map(|&(_, p)| p)
            .collect()
    });
    let mut out = Vec::new();
    for p in passengers.into_iter().rev() {
        if let Some(at) = stop_riding(rules, section, p, gone) {
            out.push((p, at));
        }
    }
    out
}

/// Mob `id` is removed for good (dead, despawned, discarded; vanilla's
/// `setRemoved`): its passengers get off a vehicle that is gone, and it gets
/// off its own (where it is). The mobs whose state changed.
pub fn removed(rules: &Rules, section: &mut MobSection, id: i32) -> Vec<i32> {
    let mut changed: Vec<i32> = eject(rules, section, id, true)
        .into_iter()
        .map(|(p, _)| p)
        .collect();
    if let Some(v) = section
        .get(id)
        .and_then(|s| s.mob.body.mob.riding.vehicle_id)
    {
        changed.push(v);
    }
    if section
        .get(id)
        .is_some_and(|s| s.mob.body.mob.riding.is_passenger())
    {
        section.unride(id);
    }
    changed
}

/// The riders whose vehicle never came (a record whose vehicle's is
/// missing): each stands alone where it is. Their ids.
pub fn stand_alone(section: &mut MobSection) -> Vec<i32> {
    let ids = section.waiting();
    for &id in &ids {
        section.unride(id);
    }
    ids
}

/// The box of mob `mob` of type `ty`.
pub fn bounding_box(rules: &Rules, ty: Type, mob: &NativeMob) -> [f64; 6] {
    living_body::bounding_box(rules, ty, &mob.body, mob.position)
}

#[cfg(test)]
mod tests;
