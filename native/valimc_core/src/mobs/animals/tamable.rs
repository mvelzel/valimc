//! What an animal a player can own shares (vanilla's `TamableAnimal`,
//! VMC-043g), for a species to build on: its owner by uuid, its tame flag,
//! its sitting pose and its order to sit, all in its data; whether it can
//! follow its owner and its teleport beside it; the goals of tame animals
//! (`SitWhenOrdered`, `FollowOwner`, `AvengeOwner`) and of the ones that are
//! not (`Hunt`).
//!
//! An untamed animal pays for none of it: each goal asks the tame flag, or
//! the order to sit, before it looks at anything else.
//!
//! The owner is a player its section senses, one no mob senses (dead or
//! spectating, `Level::away`), one in another group of its dimension
//! (`Level::abroad`, always out of its sight), or missing.

use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::goals::NearestAttackableTarget;
use crate::mobs::ai::goals::target::{TargetFields, follow};
use crate::mobs::ai::navigation;
use crate::mobs::ai::random_pos;
use crate::mobs::ai::turn::{Seen, Targeting, Turn};
use crate::mobs::combat::Rules;
use crate::mobs::kinds::interact::{Done, Hand, InteractEvent, Outcome};
use crate::mobs::level::Level;
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::sensing::{Entity, Fights, Kind, Perch, Ref, SensedPlayer, Uuid};
use crate::mobs::term::{Atom, NIL, Value};
use crate::path::types;
use crate::physics::Aabb;

/// How far an owner is followed by foot; beyond, its animal teleports
/// (`shouldTryTeleportToOwner`: 12 blocks, squared).
const FAR: f64 = 144.0;

// ## Its data

/// The shared data of a fresh, untamed animal.
pub fn defaults() -> Vec<(Atom, Value)> {
    vec![
        (Atom::from_static("owner"), NIL),
        (Atom::from_static("tame"), Value::bool(false)),
        (Atom::from_static("sitting"), Value::bool(false)),
        (Atom::from_static("ordered"), Value::bool(false)),
    ]
}

/// The entity data fields `DATA_FLAGS_ID` and `DATA_OWNERUUID_ID`.
pub fn fields(data: &FamilyData) -> Vec<(Atom, Value, Value)> {
    let flags = sitting(data) as i64 + if tame(data) { 4 } else { 0 };
    vec![
        (
            Atom::from_static("tamable_flags"),
            Value::Int(flags),
            Value::Int(0),
        ),
        (
            Atom::from_static("tamable_owner"),
            data.get("owner").cloned().unwrap_or(NIL),
            NIL,
        ),
    ]
}

/// A true field of the data.
pub fn flag(data: &FamilyData, key: &str) -> bool {
    data.get(key).and_then(Value::as_bool).unwrap_or(false)
}

/// `isTame`.
pub fn tame(data: &FamilyData) -> bool {
    flag(data, "tame")
}

/// `isInSittingPose`.
pub fn sitting(data: &FamilyData) -> bool {
    flag(data, "sitting")
}

/// `isOrderedToSit`.
pub fn ordered(data: &FamilyData) -> bool {
    flag(data, "ordered")
}

/// `setOrderedToSit`.
pub fn order(data: &mut FamilyData, sit: bool) {
    data.set("ordered", Value::bool(sit));
}

/// `getOwnerReference`.
pub fn owner(data: &FamilyData) -> Option<Uuid> {
    data.get("owner")?.as_binary()?.try_into().ok()
}

/// `isOwnedBy`.
pub fn owned_by(data: &FamilyData, player: Option<Uuid>) -> bool {
    player.is_some() && owner(data) == player
}

/// `tame(player)` without the side effects its species adds.
pub fn tamed(data: &mut FamilyData, owner: Uuid) {
    data.set("tame", Value::bool(true));
    data.set("owner", Value::Binary(owner.to_vec()));
}

/// What its child takes of a tame parent's data: tame, and its owner.
pub fn child(data: &FamilyData) -> Vec<(Atom, Value)> {
    vec![
        (Atom::from_static("tame"), Value::bool(true)),
        (
            Atom::from_static("owner"),
            data.get("owner").cloned().unwrap_or(NIL),
        ),
    ]
}

// ## Its owner

/// `getOwner`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Owner {
    /// It has none, or one that is not in its dimension.
    Missing,
    /// Dead or spectating, or still looked for.
    Away,
    /// In another group, more than a section away.
    Abroad(Uuid),
    Here(Seen),
}

/// Its owner as its section senses it.
pub fn owner_of(t: &Turn) -> Owner {
    let Some(uuid) = owner(t.data()) else {
        return Owner::Missing;
    };
    let r = Ref {
        kind: Kind::Player,
        uuid,
    };
    match t.sensing.entity(&r) {
        Some(e @ Entity::Player(_)) => Owner::Here(Seen::of(e)),
        _ if t.level.away.contains(&uuid) => Owner::Away,
        _ => {
            t.level.missed.borrow_mut().insert(uuid);
            match &t.level.asked {
                _ if t.level.abroad.contains(&uuid) => Owner::Abroad(uuid),
                // It is looked for: known by the next tick.
                Some(asked) if !asked.contains(&uuid) => Owner::Away,
                _ => Owner::Missing,
            }
        }
    }
}

/// Its owner as a player of its section; None while the owner is not here.
fn player<'t>(t: &'t Turn) -> Option<&'t SensedPlayer> {
    let uuid = owner(t.data())?;
    t.sensing.players.iter().find(|p| p.uuid == uuid)
}

/// Its owner's shoulders.
pub fn perch(t: &Turn) -> Option<Perch> {
    player(t).map(|p| p.perch)
}

/// Who fought its owner.
fn fights(t: &Turn) -> Option<Fights> {
    player(t).map(|p| p.fights)
}

fn here(t: &Turn) -> Option<Seen> {
    match owner_of(t) {
        Owner::Here(seen) => Some(seen),
        _ => None,
    }
}

/// `unableToMoveToOwner`: ordered to sit, riding, leashed, or its owner
/// away.
pub fn unable_to_move(t: &Turn) -> bool {
    let mob = &t.mob.body.mob;
    ordered(t.data())
        || mob.riding.vehicle_id.is_some()
        || mob.leash.is_some()
        || owner_of(t) == Owner::Away
}

/// `shouldTryTeleportToOwner`.
pub fn far(t: &Turn) -> bool {
    match owner_of(t) {
        Owner::Here(owner) => t.distance_sq(owner.position) >= FAR,
        Owner::Abroad(_) => true,
        _ => false,
    }
}

/// `tryToTeleportToOwner`: up to ten places two or three blocks around its
/// owner and one up or down; the first it can stand on takes it.
pub fn teleport_to_owner(t: &mut Turn) {
    match owner_of(t) {
        Owner::Here(owner) => {
            if let Some(at) = place_around(t, crate::mobs::ai::fmath::block(owner.position)) {
                t.mob.position = at;
                t.mind.snapped = Some([at[0], at[2]]);
                navigation::stop(t);
            }
        }
        // Its section's owner finds the place there (`place_around`).
        Owner::Abroad(owner) => t.effect(Effect::Seek(owner)),
        _ => {}
    }
}

/// `teleportToAroundBlockPos`: where it lands around the block `[x, y, z]`.
pub fn place_around(t: &mut Turn, [x, y, z]: [i32; 3]) -> Option<[f64; 3]> {
    for _ in 0..10 {
        let xd = t.int(7) - 3;
        let zd = t.int(7) - 3;
        if xd.abs() < 2 && zd.abs() < 2 {
            continue;
        }
        let yd = t.int(3) - 1;
        let to = [x + xd, y + yd, z + zd];
        if can_teleport(t, to) {
            return Some([to[0] as f64 + 0.5, to[1] as f64, to[2] as f64 + 0.5]);
        }
    }
    None
}

// `canTeleportTo`: walkable, not on leaves unless it flies, and its box
// fits there (other entities are not asked).
fn can_teleport(t: &Turn, to: [i32; 3]) -> bool {
    if random_pos::static_type(t.level, t.paths, to) != types::WALKABLE {
        return false;
    }
    let facts = t.level.facts;
    let leaves = navigation::kind(t) != navigation::NavKind::Fly
        && t.level
            .block([to[0], to[1] - 1, to[2]])
            .and_then(|s| facts.blocks.block_id(s))
            .is_some_and(|id| facts.blocks.leaves(id));
    if leaves {
        return false;
    }
    let at = t.block();
    let by = [0, 1, 2].map(|i| (to[i] - at[i]) as f64);
    let b = t.bbox();
    t.level.fits(&Aabb::new(
        [b.min[0] + by[0], b.min[1] + by[1], b.min[2] + by[2]],
        [b.max[0] + by[0], b.max[1] + by[1], b.max[2] + by[2]],
    ))
}

/// `HurtByTargetGoal.alertOthers` of a tamable: it calls those with its own
/// owner (none, if it has none here), unless `attacker` is that other one's
/// owner or tame with the same one.
pub fn alerts(t: &Turn, other: &Seen, attacker: &Ref) -> bool {
    let present = |data: &FamilyData| {
        owner(data).filter(|uuid| {
            let r = Ref {
                kind: Kind::Player,
                uuid: *uuid,
            };
            t.sensing.entity(&r).is_some()
                || t.level.away.contains(uuid)
                || t.level.abroad.contains(uuid)
        })
    };
    let other = t
        .sensing
        .mob(&other.uuid())
        .and_then(|m| m.extra.data.as_ref())
        .and_then(present);
    other == present(t.data())
        && other.is_none_or(|o| o != attacker.uuid && !t.level.allied(&o, &attacker.uuid))
}

/// `considersEntityAsAlly`, and the team it has from its owner: its owner
/// and its owner's team are its allies.
pub fn ally(level: &Level, data: &FamilyData, target: &Uuid) -> bool {
    tame(data) && owner(data).is_some_and(|owner| owner == *target || level.allied(&owner, target))
}

// ## Food

/// `feed`'s healing: `factor` times the food's nutrition, `otherwise` for
/// what is no food.
pub fn feed(rules: &Rules, type_id: u16, body: &mut Body, item: i32, factor: f64, otherwise: f64) {
    let nutrition = rules.facts.food.get(&item).and_then(|f| f.nutrition);
    let amount = nutrition.map_or(otherwise, |n| factor * f64::from(n));
    let max = max_health(rules, type_id, body);
    let health = &mut body.mob.living.health.value;
    if *health > 0.0 {
        *health = (*health + amount).min(max);
    }
}

/// `getMaxHealth`.
pub fn max_health(rules: &Rules, type_id: u16, body: &Body) -> f64 {
    crate::mobs::ai::hooks::attribute(rules.facts, type_id, &body.mob, "minecraft:max_health")
}

/// `setBaseValue` of its maximum health, and with `heal` its health full.
pub fn set_max_health(body: &mut Body, base: f64, heal: bool) {
    crate::mobs::ai::spawn::set_base(&mut body.mob, "minecraft:max_health", base);
    if heal {
        body.mob.living.health.value = base;
    }
}

/// A use taken, which leaves the player's hand as `hand` says.
pub fn done(hand: Hand, events: Vec<InteractEvent>) -> Outcome {
    Outcome::Done(Done {
        hand: Some(hand),
        events,
        ..Done::default()
    })
}

// ## Goals

/// `SitWhenOrderedToGoal`: on the ground out of water, it sits when ordered,
/// or when its owner is missing; an owner within 12 blocks that something
/// hurt keeps it up. It sits until the order ends.
#[derive(Clone, Debug, PartialEq)]
pub struct SitWhenOrdered;

impl Goal for SitWhenOrdered {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let ordered = ordered(t.data());
        if !(ordered || tame(t.data())) || t.in_water() || !t.on_ground() {
            return false;
        }
        match owner_of(t) {
            Owner::Missing => true,
            Owner::Away | Owner::Abroad(_) => ordered,
            Owner::Here(owner) => {
                let hurt = fights(t).is_some_and(|fights| fights.hurt_by.is_some());
                let defends = t.distance_sq(owner.position) < FAR && hurt;
                ordered && !defends
            }
        }
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        ordered(t.data())
    }

    fn start(&mut self, t: &mut Turn) {
        navigation::stop(t);
        t.mob.body.data.set("sitting", Value::bool(true));
    }

    fn stop(&mut self, t: &mut Turn) {
        t.mob.body.data.set("sitting", Value::bool(false));
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Tamable.SitWhenOrdered"
    }
}

/// `FollowOwnerGoal`: an owner `start` blocks away or more is walked to,
/// water no hindrance, until within `stop` blocks; one 12 blocks away or
/// more is teleported to.
#[derive(Clone, Debug, PartialEq)]
pub struct FollowOwner {
    speed: f64,
    start: f64,
    stop: f64,
    recalculate: i64,
}

impl FollowOwner {
    pub fn new(speed: f64, start: f64, stop: f64) -> FollowOwner {
        FollowOwner {
            speed,
            start,
            stop,
            recalculate: 0,
        }
    }
}

impl Goal for FollowOwner {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let far = match owner_of(t) {
            Owner::Here(owner) => t.distance_sq(owner.position) >= self.start * self.start,
            Owner::Abroad(_) => true,
            _ => false,
        };
        far && !unable_to_move(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        if navigation::done(t) || unable_to_move(t) {
            return false;
        }
        here(t).is_some_and(|o| t.distance_sq(o.position) > self.stop * self.stop)
    }

    fn start(&mut self, t: &mut Turn) {
        self.recalculate = 0;
        t.mind.water_malus = Some(0.0);
    }

    fn stop(&mut self, t: &mut Turn) {
        navigation::stop(t);
        t.mind.water_malus = None;
    }

    fn tick(&mut self, t: &mut Turn) {
        let near = here(t).filter(|_| !far(t));
        if let Some(owner) = &near {
            let pitch = t.max_pitch();
            t.look_at([owner.x(), owner.eye_y(), owner.z()], 10.0, pitch);
        }
        self.recalculate -= 1;
        if self.recalculate <= 0 {
            self.recalculate = self.adjusted(10);
            match near {
                Some(owner) => {
                    navigation::move_to_entity(t, &owner, self.speed, 1);
                }
                None => teleport_to_owner(t),
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Tamable.FollowOwner"
    }
}

/// Which of its owner's fights an `AvengeOwner` joins.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fight {
    /// `OwnerHurtByTargetGoal`: what last hurt its owner.
    HurtBy,
    /// `OwnerHurtTargetGoal`: what its owner last hurt.
    Hurt,
}

/// `OwnerHurtByTargetGoal` and `OwnerHurtTargetGoal`: a tame animal not
/// ordered to sit targets what its owner fights, once per hurt, if it can
/// attack it and its species wants to (`Hooks::avenges`).
#[derive(Clone, Debug, PartialEq)]
pub struct AvengeOwner {
    fight: Fight,
    fields: TargetFields,
    found: Option<Ref>,
    timestamp: i64,
}

impl AvengeOwner {
    pub fn new(fight: Fight) -> AvengeOwner {
        AvengeOwner {
            fight,
            fields: TargetFields::new(false),
            found: None,
            timestamp: 0,
        }
    }

    fn of(&self, fights: &Fights) -> Option<(Ref, i64)> {
        match self.fight {
            Fight::HurtBy if !fights.avenged => None,
            Fight::HurtBy => fights.hurt_by,
            Fight::Hurt => fights.hurt,
        }
    }
}

impl Goal for AvengeOwner {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if !tame(t.data()) || ordered(t.data()) {
            return false;
        }
        let (Some(owner), Some(fights)) = (here(t), fights(t)) else {
            return false;
        };
        let Some((r, at)) = self.of(&fights) else {
            return false;
        };
        self.found = Some(r);
        if at == self.timestamp || !t.test(&r, &Targeting::new(true)) {
            return false;
        }
        let Some(target) = t.entity(Some(&r)) else {
            return false;
        };
        let hooks = t.hooks;
        random_pos::within_home(t, crate::mobs::ai::fmath::block(target.position))
            && hooks.avenges(t, &target, &owner.uuid())
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.fields.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        t.set_target(self.found);
        if let Some((_, at)) = fights(t).and_then(|fights| self.of(&fights)) {
            self.timestamp = at;
        }
        self.fields.start();
    }

    fn stop(&mut self, t: &mut Turn) {
        self.fields.stop(t);
    }

    fn name(&self) -> &'static str {
        match self.fight {
            Fight::HurtBy => "Valimc.Entity.Tamable.OwnerHurtBy",
            Fight::Hurt => "Valimc.Entity.Tamable.OwnerHurt",
        }
    }
}

/// `NonTameRandomTargetGoal` (one update in ten, not needing sight): an
/// untamed animal targets the nearest mob it hunts; it keeps it while the
/// targeting conditions hold (alive, attackable, within the follow range).
#[derive(Clone, Debug, PartialEq)]
pub struct Hunt(pub NearestAttackableTarget);

impl Goal for Hunt {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !tame(t.data()) && self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        let targeting = Targeting::new(true).range(follow(t));
        match self.0.found {
            Some(r) => t.test(&r, &targeting),
            None => false,
        }
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Tamable.Hunt"
    }
}
