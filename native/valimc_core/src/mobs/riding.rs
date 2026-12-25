//! Mobs riding and ridden: vanilla's `Entity` riding of a mob on a mob
//! (VMC-044e4), of a mob on a vehicle that is not one (VMC-046a2) and of a
//! player on a mob (VMC-046c2).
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
//! - **Players** (VMC-046c2) sit among a mob's `passengers`, which alone
//!   say who rides it; their sessions follow. The first passenger drives a
//!   mob that lets it (`Kind::drivable`): it moves by its driver's word
//!   (`Riding::driven`, `physics::mob::Drive`) and does not think.
//! - **Mounts** (VMC-046a2): a vehicle that is not a mob (a boat) stands in
//!   the section as a `Mount`, which its owner gives anew before each tick;
//!   its passengers are the section's mobs and players, whom the same seats
//!   serve (`mount_seat`).
//! - **Control:** `controller` is `Mob.getControllingPassenger` with
//!   `canControlVehicle` (`#non_controlling_rider`); `control_flags` is
//!   `Mob.updateControlFlags` (`Ravager`'s keeps its goals for a raider).

use super::combat::{Place, Rules};
use super::facts::MobFacts;
use super::living::body as living_body;
use super::living::mob::Type;
use super::model::{Body, Leash, NativeMob, Seated};
use super::mth;
use super::section::MobSection;
use super::term::Value;
use crate::physics::item::ItemFault;
use crate::physics::player::World;
use crate::physics::vehicle as exits;

/// `#dismounts_underwater`: a rider whose eyes are under water gets off.
pub const DISMOUNTS_UNDERWATER: &str = "minecraft:dismounts_underwater";
/// `#non_controlling_rider`: a rider that never steers its vehicle.
pub const NON_CONTROLLING_RIDER: &str = "minecraft:non_controlling_rider";

/// The boarding cooldown a passenger takes as it gets off
/// (`removePassenger`).
pub const BOARDING_COOLDOWN: i32 = 60;

/// A vehicle that is not a mob, as its section's owner last gave it.
#[derive(Clone, Debug, PartialEq)]
pub struct Mount {
    pub uuid: [u8; 16],
    /// Its entity type.
    pub type_id: u16,
    pub position: [f64; 3],
    pub yaw: f64,
    /// How far it turned this tick (`deltaRotation`), as its mobs do.
    pub spin: f32,
    /// Whether it is under water: its riders are wet then.
    pub sunken: bool,
    /// Whether its riders tick with it now.
    pub ticks: bool,
    /// Its passengers in order, by uuid and network id.
    pub passengers: Vec<Seated>,
    pub trail: Trail,
}

/// A vehicle's last moves, for `getKnownSpeed`: what it reads in a tick is
/// how far the vehicle came in the one before.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Trail {
    pub tick: i64,
    pub at: [f64; 3],
    pub moved: [f64; 3],
    pub speed: [f64; 3],
}

impl Trail {
    /// One first seen at `at` in `tick`, moving by `velocity`.
    pub fn new(tick: i64, at: [f64; 3], velocity: [f64; 3]) -> Trail {
        Trail {
            tick,
            at,
            moved: velocity,
            speed: velocity,
        }
    }

    /// As it goes on to `next`, the same vehicle seen now.
    pub fn follow(&self, next: &Trail) -> Trail {
        if next.tick == self.tick {
            return *self;
        }
        Trail {
            moved: std::array::from_fn(|a| next.at[a] - self.at[a]),
            speed: self.moved,
            ..*next
        }
    }
}

/// The type name's parts that tell a boat's seats: whether it is a raft and
/// whether it carries a chest; None for another vehicle.
fn boat(name: &str) -> Option<(bool, bool)> {
    let raft = name.ends_with("_raft");
    (raft || name.ends_with("_boat")).then(|| (raft, name.contains("_chest_")))
}

impl Mount {
    /// Its box.
    pub fn bounding_box(&self, facts: &MobFacts) -> Option<[f64; 6]> {
        let ty = facts.entities.get(self.type_id)?;
        let half = (ty.width as f32 / 2.0) as f64;
        let [x, y, z] = self.position;
        let top = y + ty.height as f32 as f64;
        Some([x - half, y, z - half, x + half, top, z + half])
    }

    /// `getPassengerAttachmentPoint` for its passenger at `index`, an animal
    /// or not, rotated by its yaw: a boat seats two apart.
    fn passenger_point(&self, facts: &MobFacts, index: usize, animal: bool) -> Option<[f64; 3]> {
        let ty = facts.entities.get(self.type_id)?;
        let height = ty.height as f32;
        let point = match boat(&ty.name) {
            Some((raft, chest)) => {
                let mut along: f32 = if chest { 0.15 } else { 0.0 };
                if self.passengers.len() > 1 {
                    along = if index == 0 { 0.2 } else { -0.6 };
                    if animal {
                        along += 0.2;
                    }
                }
                let up = if raft {
                    height * 0.888_888_9_f32
                } else {
                    height / 3.0
                };
                [0.0, up as f64, along as f64]
            }
            None => {
                let points = &ty.passenger_attachments;
                let last = points.len().saturating_sub(1);
                points
                    .get(index.min(last))
                    .copied()
                    .unwrap_or([0.0, height as f64, 0.0])
            }
        };
        Some(rotate(point, self.yaw))
    }

    /// Where a rider with the vehicle attachment `off` (rotated by its yaw)
    /// sits at `index` (`positionRider`).
    pub fn seat(
        &self,
        facts: &MobFacts,
        index: usize,
        animal: bool,
        off: [f64; 3],
    ) -> Option<[f64; 3]> {
        let at = self.passenger_point(facts, index, animal)?;
        Some(std::array::from_fn(|i| self.position[i] + at[i] - off[i]))
    }

    /// Where a rider of type `rider`, not scaled, that sits down facing
    /// `yaw` goes at `index`.
    pub fn type_seat(
        &self,
        facts: &MobFacts,
        index: usize,
        rider: u16,
        yaw: f64,
    ) -> Option<[f64; 3]> {
        let off = facts.entities.get(rider)?.vehicle_attachment;
        self.seat(facts, index, facts.animal.animal(rider), rotate(off, yaw))
    }

    /// Where a player sits on it at `index`.
    pub fn player_seat(&self, facts: &MobFacts, index: usize) -> Option<[f64; 3]> {
        let player = facts.entities.ids.get("minecraft:player").copied()?;
        self.type_seat(facts, index, player, 0.0)
    }
}

/// `AbstractBoat.positionRider` and `LivingEntity.rideTick` of mob `p` on
/// mount `vehicle`: its seat, turned as the boat turned and facing along it
/// (an animal in a full boat across it), its head no further round than
/// `getMaxHeadYRot`, and no fall.
pub fn mount_seat(rules: &Rules, section: &mut MobSection, p: i32, vehicle: i32) {
    let (Some(mount), Some(r)) = (section.mount(vehicle), section.get(p)) else {
        return;
    };
    let Some(ty) = rules.of(&r.mob.body.entity_type) else {
        return;
    };
    let facts = rules.facts;
    let index = mount.passengers.iter().position(|x| x.id == p);
    let animal = facts.animal.animal(ty.id);
    let wide = facts.entities.get(mount.type_id).map_or(0.0, |t| t.width);
    let off = vehicle_point(rules, ty, &r.mob, wide as f32 as f64);
    let at = mount.seat(facts, index.unwrap_or(0), animal, off);
    let (Some(at), Some(vbox)) = (at, mount.bounding_box(facts)) else {
        return;
    };
    let kind = facts
        .entities
        .get(mount.type_id)
        .and_then(|t| boat(&t.name));
    let turns = kind.is_some() && !facts.entity_tag(ty.id, "minecraft:can_turn_in_boats");
    let (yaw, spin, sunken) = (mount.yaw as f32, mount.spin, mount.sunken);
    let full = mount.passengers.len() == kind.map_or(1, |(_, chest)| if chest { 1 } else { 2 });
    let Some(slot) = section.get_mut(p) else {
        return;
    };
    slot.mob.position = at;
    let body = &mut slot.mob.body;
    if turns {
        let across = if p % 2 == 0 { 90.0 } else { 270.0 };
        let along = if animal && full { yaw + across } else { yaw };
        let head = body.head_yaw as f32 + spin;
        let delta = wrap(along - head);
        body.yaw = along as f64;
        body.head_yaw = (head + delta - delta.clamp(-MAX_HEAD_YAW, MAX_HEAD_YAW)) as f64;
    }
    body.mob.motion.fall_distance = 0.0;
    let riding = &mut body.mob.riding;
    riding.vehicle_box = Some(vbox);
    riding.in_boat = kind.is_some();
    riding.dry_below = (kind.is_some() && !sunken).then_some(vbox[4]);
}

/// `Mob.getMaxHeadYRot`.
const MAX_HEAD_YAW: f32 = 75.0;

/// `Mth.wrapDegrees`.
fn wrap(degrees: f32) -> f32 {
    let mut d = degrees % 360.0;
    if d >= 180.0 {
        d -= 360.0;
    }
    if d < -180.0 {
        d += 360.0;
    }
    d
}

/// `startRiding` of mob `rider` on mount `vehicle` as the boat it met takes
/// it (`AbstractBoat.tick`, which looked at its seats): refused while it
/// rides, while its boarding cooldown lasts, and to the bosses and the
/// warden (`canRide`). With `force` (`/ride`) only while it rides.
pub fn board(section: &mut MobSection, rider: i32, vehicle: i32, force: bool) -> bool {
    let free = section.get(rider).is_some_and(|s| {
        let body = &s.mob.body;
        !body.mob.riding.is_passenger()
            && (force
                || body.mob.riding.boarding_cooldown <= 0
                    && !NEVER_RIDE.contains(&body.entity_type.as_str()))
    });
    if !free || section.mount(vehicle).is_none() {
        return false;
    }
    section.ride(rider, vehicle);
    face_down(section, rider);
    true
}

const SHULKER: &str = "minecraft:shulker";

/// `Shulker.startRiding`: one that gets on something sits on its floor.
fn face_down(section: &mut MobSection, rider: i32) {
    let slot = section.get_mut(rider);
    if let Some(slot) = slot.filter(|s| s.mob.body.entity_type == SHULKER) {
        slot.mob.body.data.set("attach_face", Value::Int(0));
    }
}

/// Puts mob `id`, just off its vehicle, at `to`: a shulker in the middle of
/// a block, its body straight (`setPos`, `Shulker.stopRiding`).
fn put_down(section: &mut MobSection, id: i32, to: [f64; 3]) {
    let Some(slot) = section.get_mut(id) else {
        return;
    };
    let mob = &mut slot.mob;
    let riding = &mut mob.body.mob.riding;
    riding.boarding_cooldown = BOARDING_COOLDOWN;
    riding.vehicle_box = None;
    mob.position = to;
    if mob.body.entity_type == SHULKER {
        let [x, y, z] = to;
        mob.position = [x.floor() + 0.5, (y + 0.5).floor(), z.floor() + 0.5];
        let mind = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut());
        if let Some(mind) = mind {
            mind.body_yaw = 0.0;
        }
    }
    section.relocate(id);
}

/// The types that never ride (`canRide` false).
const NEVER_RIDE: [&str; 3] = [
    "minecraft:ender_dragon",
    "minecraft:wither",
    "minecraft:warden",
];

/// Mob `id` gets off the mount it rides, put down at `to` (its owner found
/// the place: `physics::vehicle`). Whether it rode.
pub fn alight(section: &mut MobSection, id: i32, to: [f64; 3]) -> bool {
    let rides = section
        .get(id)
        .is_some_and(|s| s.mob.body.mob.riding.is_passenger());
    if !rides {
        return false;
    }
    section.unride(id);
    put_down(section, id, to);
    true
}

/// The attachment points of a mob (`EntityAttachments`) and how much its
/// body is scaled from the dimensions they are for: a baby with its own has
/// those, any other its type's. The dimensions are vanilla's floats, as
/// `dimensions` gives them, so an unscaled body's ratio is exactly 1.
struct Points<'a> {
    passengers: &'a [[f64; 3]],
    vehicle: [f64; 3],
    height: f64,
    wide: f64,
    tall: f64,
}

impl<'a> Points<'a> {
    fn of(rules: &Rules, ty: Type<'a>, mob: &NativeMob) -> Points<'a> {
        let data = &mob.body.data;
        let young = data.baby() == Some(true) || data.age().is_some_and(|a| a < 0);
        let (width, height, passengers, vehicle) = match ty.facts.baby.as_ref().filter(|_| young) {
            Some(b) => (
                b.width,
                b.height,
                &b.passenger_attachments,
                b.vehicle_attachment,
            ),
            None => (
                ty.facts.width,
                ty.facts.height,
                &ty.facts.passenger_attachments,
                ty.facts.vehicle_attachment,
            ),
        };
        let [w, h, _] = living_body::dimensions(rules, ty, &mob.body);
        let ratio = |d: f64, base: f64| {
            let base = base as f32 as f64;
            if base > 0.0 {
                d / base
            } else {
                1.0
            }
        };
        Points {
            passengers,
            vehicle,
            height,
            wide: ratio(w, width),
            tall: ratio(h, height),
        }
    }

    /// `point`, scaled.
    fn scaled(&self, [x, y, z]: [f64; 3]) -> [f64; 3] {
        [x * self.wide, y * self.tall, z * self.wide]
    }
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
/// (`getClamped`), an animal or not, rotated by its yaw.
pub fn passenger_point(
    rules: &Rules,
    ty: Type,
    vehicle: &NativeMob,
    index: usize,
    animal: bool,
) -> [f64; 3] {
    let [_, height, _] = living_body::dimensions(rules, ty, &vehicle.body);
    let place = Place {
        index,
        count: vehicle.body.mob.riding.passengers.len(),
        animal,
    };
    if let Some(at) = rules.family(ty).seat(&vehicle.body, height, place) {
        return rotate(at, vehicle.body.yaw);
    }
    let points = Points::of(rules, ty, vehicle);
    let last = points.passengers.len().saturating_sub(1);
    let p = match points.passengers.get(index.min(last)) {
        Some(p) => *p,
        None => [0.0, points.height, 0.0],
    };
    let [up, along] = vehicle.body.mob.riding.seat_shift;
    let at = rotate(points.scaled(p), vehicle.body.yaw);
    if up == 0.0 && along == 0.0 {
        return at;
    }
    let shift = rotate(points.scaled([0.0, up, along]), vehicle.body.yaw);
    std::array::from_fn(|i| at[i] + shift[i])
}

/// `getAttachments().getAverage(PASSENGER)`: where its rider sits, not
/// rotated.
pub fn saddle(rules: &Rules, ty: Type, mob: &NativeMob) -> [f64; 3] {
    let points = Points::of(rules, ty, mob);
    let count = points.passengers.len().max(1) as f64;
    let average = |axis: usize| points.passengers.iter().map(|p| p[axis]).sum::<f64>() / count;
    points.scaled([average(0), average(1), average(2)])
}

/// `getVehicleAttachmentPoint` of `rider` on a vehicle `wide` across,
/// rotated by its yaw: a spider sits lower on one no wider than it.
pub fn vehicle_point(rules: &Rules, ty: Type, rider: &NativeMob, wide: f64) -> [f64; 3] {
    let points = Points::of(rules, ty, rider);
    let low = match &*ty.facts.name {
        "minecraft:spider" => Some(0.3125),
        "minecraft:cave_spider" => Some(0.21875),
        _ => None,
    };
    if let Some(low) = low {
        if wide <= f64::from(ty.facts.width as f32) * points.wide {
            return [0.0, low * points.tall, 0.0];
        }
    }
    rotate(points.scaled(points.vehicle), rider.body.yaw)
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
    let animal = rules.facts.animal.animal(rider_ty.id);
    let at = passenger_point(rules, vehicle_ty, vehicle, index, animal);
    let [wide, _, _] = living_body::dimensions(rules, vehicle_ty, &vehicle.body);
    let off = vehicle_point(rules, rider_ty, rider, wide);
    let [x, y, z] = vehicle.position;
    [x + at[0] - off[0], y + at[1] - off[1], z + at[2] - off[2]]
}

/// How a rider leaves its vehicle (`dismountVehicle`).
#[derive(Clone, Copy)]
pub enum Off<'a, 'w> {
    /// The vehicle is gone.
    Gone,
    /// To a place in the world its vehicle lets it off at.
    Beside(&'a World<'w>),
}

/// `getDismountLocationForPassenger` of `vehicle` for `rider`: on a free floor
/// around an animal, beside a horse, on the shore of a strider's lava, else
/// on top of it (also where a block cannot be read).
pub fn dismount_location(
    rules: &Rules,
    world: &World,
    vehicle: &NativeMob,
    rider: &NativeMob,
) -> Option<[f64; 3]> {
    let (vty, rty) = (
        rules.of(&vehicle.body.entity_type)?,
        rules.of(&rider.body.entity_type)?,
    );
    let (at, yaw) = (vehicle.position, vehicle.body.yaw as f32);
    let [width, height, _] = living_body::dimensions(rules, vty, &vehicle.body);
    let [own, tall, _] = living_body::dimensions(rules, rty, &rider.body);
    let world = exits::World {
        source: world.source,
        facts: world.facts,
        border: world.border,
        solids: Vec::new(),
    };
    let off = exits::Rider {
        position: rider.position,
        width: own,
        heights: vec![tall],
        yaw: rider.body.yaw as f32,
    };
    let size = (width, height);
    if exits::in_portal(&world, at) {
        return exits::stranded(&world, at[1], &off).ok();
    }
    let place = match vty.facts.dismount.as_deref() {
        Some("around") => exits::animal_exit(&world, size, at, yaw, &off),
        Some("beside") => {
            let hand = (yaw, !rider.body.mob.left_handed);
            exits::beside_exit(&world, width, height, at, hand, &off)
        }
        Some("strider") => exits::strider_exit(&world, size, at, &off),
        _ => Err(ItemFault::Limit),
    };
    Some(place.map_or_else(|_| top(rules, vty, vehicle), |(to, _)| to))
}

/// `Entity.getDismountLocationForPassenger`: on top of its box, above its
/// feet.
fn top(rules: &Rules, ty: Type, vehicle: &NativeMob) -> [f64; 3] {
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
/// mob that may control it, while the vehicle has AI): the passenger's type
/// and motion.
pub fn controller(rules: &Rules, section: &MobSection, id: i32) -> Option<(u16, [f64; 3])> {
    let slot = section.get(id)?;
    if slot.mob.body.mob.no_ai {
        return None;
    }
    let first = slot.mob.body.mob.riding.passengers.first()?;
    let rider = &section.get(first.id)?.mob.body;
    let ty = rules.of(&rider.entity_type)?;
    can_control(rules, ty).then_some((ty.id, rider.velocity))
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

/// Every passenger of vehicle `id`'s stack below it, each vehicle before its
/// passengers (`getIndirectPassengers`).
pub fn indirect_passengers(section: &MobSection, id: i32) -> Vec<i32> {
    fn collect(section: &MobSection, v: i32, out: &mut Vec<i32>, depth: u8) {
        if depth > 16 {
            return;
        }
        for &Seated { id: p, .. } in section.passengers(v) {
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
/// boarding cooldown lasts or when the vehicle's seats are taken. Unless
/// `force`. It gets off what it rode first. It is not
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
    let free = v.mob.body.mob.riding.passengers.len() < seats(rules, vty, &v.mob);
    if !force && (r.mob.body.mob.riding.boarding_cooldown > 0 || !free) {
        return false;
    }
    if section
        .get(rider)
        .is_some_and(|s| s.mob.body.mob.riding.is_passenger())
    {
        stop_riding(rules, section, rider, Off::Gone);
    }
    section.ride(rider, vehicle);
    face_down(section, rider);
    true
}

/// How many `mob` carries as it is.
fn seats(rules: &Rules, ty: Type, mob: &NativeMob) -> usize {
    let [_, _, eye] = living_body::dimensions(rules, ty, &mob.body);
    rules.family(ty).seats(&mob.body, eye)
}

/// `startRiding` of a player on mob `vehicle` (VMC-046c2), before its mobs
/// unless a player sits there already: refused where its seat is taken or
/// its type is not saved, unless `force`.
pub fn seat_player(
    rules: &Rules,
    section: &mut MobSection,
    vehicle: i32,
    player: Seated,
    force: bool,
) -> bool {
    let Some(slot) = section.get_mut(vehicle) else {
        return false;
    };
    let Some(ty) = rules.of(&slot.mob.body.entity_type) else {
        return false;
    };
    let seats = seats(rules, ty, &slot.mob);
    let riding = &mut slot.mob.body.mob.riding;
    let others = riding.passengers.iter().filter(|p| p.uuid != player.uuid);
    if !ty.facts.saved || (others.count() >= seats && !force) {
        return false;
    }
    riding.passengers.retain(|p| p.uuid != player.uuid);
    let last = riding.passengers.len();
    let at = if riding.front_player().is_some() {
        last
    } else {
        0
    };
    riding.passengers.insert(at, player);
    rules.family(ty).boarded(&mut slot.mob.body, true);
    true
}

/// What player `uuid` on mob `vehicle` holds now. Whether it rides it.
pub fn hold(section: &mut MobSection, vehicle: i32, uuid: &[u8; 16], items: [i32; 2]) -> bool {
    let Some(slot) = section.get_mut(vehicle) else {
        return false;
    };
    let riders = &mut slot.mob.body.mob.riding.passengers;
    let rider = riders.iter_mut().find(|p| p.player && p.uuid == *uuid);
    rider.map(|p| p.holds = items).is_some()
}

/// Player `uuid` is no passenger of mob `vehicle` any more. Whether it was.
pub fn unseat_player(
    rules: &Rules,
    section: &mut MobSection,
    vehicle: i32,
    uuid: &[u8; 16],
) -> bool {
    let Some(slot) = section.get_mut(vehicle) else {
        return false;
    };
    let riding = &mut slot.mob.body.mob.riding;
    let before = riding.passengers.len();
    riding.passengers.retain(|p| p.uuid != *uuid);
    if riding.passengers.len() == before {
        return false;
    }
    if let Some(ty) = rules.of(&slot.mob.body.entity_type) {
        rules.family(ty).boarded(&mut slot.mob.body, false);
    }
    true
}

/// Where a player sits on `vehicle` as its passenger at `index`.
pub fn player_seat(rules: &Rules, ty: Type, vehicle: &NativeMob, index: usize) -> [f64; 3] {
    let types = &rules.facts.entities;
    let own = types
        .ids
        .get("minecraft:player")
        .and_then(|&t| types.get(t));
    let off = own.map_or([0.0; 3], |t| t.vehicle_attachment);
    let at = passenger_point(rules, ty, vehicle, index, false);
    std::array::from_fn(|i| vehicle.position[i] + at[i] - off[i])
}

/// `LivingEntity.stopRiding` of mob `id`: it leaves its vehicle (which keeps
/// it no more), takes the boarding cooldown and is put down where
/// `dismountVehicle` puts it: at its vehicle's dismount location, or, when
/// the vehicle is going (`Off::Gone`), where it is, raised to the
/// vehicle's feet (vanilla also looks for a free spot there, which an open
/// space does not change). Where it was put, if it moved.
pub fn stop_riding(rules: &Rules, section: &mut MobSection, id: i32, off: Off) -> Option<[f64; 3]> {
    let slot = section.get(id)?;
    let vehicle = slot.mob.body.mob.riding.vehicle_id;
    let was = slot.mob.body.mob.riding.vehicle;
    was?;
    // A mount's rider that leaves of its own is put on top of it (its owner
    // puts down the others, `alight`).
    let on_mount = vehicle.and_then(|v| section.mount(v)).and_then(|m| {
        Some([
            m.position[0],
            m.bounding_box(rules.facts)?[4],
            m.position[2],
        ])
    });
    let to = on_mount.or_else(|| {
        vehicle
            .and_then(|v| section.get(v))
            .and_then(|v| match off {
                Off::Gone => {
                    let p = slot.mob.position;
                    Some([p[0], p[1].max(v.mob.position[1]), p[2]])
                }
                Off::Beside(world) => dismount_location(rules, world, &v.mob, &slot.mob),
            })
    });
    section.unride(id);
    let at = section.get(id)?.mob.position;
    put_down(section, id, to.unwrap_or(at));
    // `teleportPassengers`: its own passengers follow it (seated at their
    // vehicle's next tick).
    to
}

/// `ejectPassengers` of mob `id` (its passengers, last first), from a
/// vehicle as `off` says: the riders put down, with where.
pub fn eject(rules: &Rules, section: &mut MobSection, id: i32, off: Off) -> Vec<(i32, [f64; 3])> {
    let passengers: Vec<i32> = section.get(id).map_or_else(Vec::new, |s| {
        s.mob
            .body
            .mob
            .riding
            .passengers
            .iter()
            .map(|p| p.id)
            .collect()
    });
    let mut out = Vec::new();
    for p in passengers.into_iter().rev() {
        if let Some(at) = stop_riding(rules, section, p, off) {
            out.push((p, at));
        }
    }
    out
}

/// Mob `id` is removed for good (dead, despawned, discarded; vanilla's
/// `setRemoved`): its passengers get off a vehicle that is gone, and it gets
/// off its own (where it is). The mobs whose state changed.
pub fn removed(rules: &Rules, section: &mut MobSection, id: i32) -> Vec<i32> {
    let mut changed: Vec<i32> = eject(rules, section, id, Off::Gone)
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

/// The mob that the rider controlling mob `id` steers: what that one
/// controls itself, and so on down (`getNavigation`, `getMoveControl`).
pub fn steered(section: &MobSection, mut id: i32) -> i32 {
    while let Some(under) = section
        .get(id)
        .and_then(|s| s.mob.body.mob.riding.vehicle_id)
        .and_then(|v| section.get(v).map(|s| (v, &s.mob.body.mob.riding)))
        .filter(|(_, r)| r.controller.is_some() && r.passengers.first().is_some_and(|p| p.id == id))
        .map(|(v, _)| v)
    {
        id = under;
    }
    id
}

/// What the mob `from` becomes keeps of its links (`ConversionType.SINGLE`):
/// it rides what that one rode and is leashed to who held it, once it is in
/// the section.
pub fn inherit(from: &Body, into: &mut Body) {
    into.mob.riding.vehicle = from.mob.riding.vehicle;
    into.mob.leash = from.mob.leash.as_ref().map(|leash| Leash {
        holder: leash.holder.clone(),
        id: None,
        momentum: 0.0,
        restored: true,
    });
}

/// Mob `id` turns into the mob `uuid`, still to come: its first passenger, a
/// mob, gets off it and waits for that one, last of its riders
/// (`ConversionType.SINGLE`). The passenger.
pub fn hand_over(section: &mut MobSection, id: i32, uuid: [u8; 16]) -> Option<i32> {
    let first = *section.passengers(id).first()?;
    if first.player {
        return None;
    }
    section.unride(first.id);
    let riding = &mut section.get_mut(first.id)?.mob.body.mob.riding;
    riding.boarding_cooldown = 0;
    riding.vehicle_box = None;
    riding.vehicle = Some(uuid);
    section.board(first.id);
    Some(first.id)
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
