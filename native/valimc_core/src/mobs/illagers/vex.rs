//! Vexes (VMC-044d4, vanilla's `Vex`):
//!
//! - **Motion**: through blocks and without gravity (`noPhysics` during its
//!   tick, `setNoGravity(true)` after it); it pushes nothing, others push
//!   it. Its move control (`VexMoveControl`) pushes it a twentieth of the
//!   way toward where it wants to be each tick, scaled by the speed, facing
//!   its motion or its target, and halves its motion once there.
//! - **Goals**: floating, charging its target (`VexChargeAttackGoal`: at
//!   its eyes, a hit once the boxes meet), drifting to an empty spot within
//!   seven blocks of where it is bound (`VexRandomMoveGoal`), looking at
//!   players and mobs; whoever hurt it (not a raider, alerting other vexes),
//!   its owner's target (`VexCopyOwnerTargetGoal`) and players it sees as
//!   targets.
//! - **Data** (saved): its owner, the spot it is bound to, its remaining
//!   life (a summoned vex starves a point every second once it runs out),
//!   and whether it charges (synced in `vex_flags`).
//! - **Spawning**: an iron sword that never drops, the chance to enchant it,
//!   then a mob's.

use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::target::TargetFields;
use crate::mobs::ai::goals::{
    Float, HurtByTarget, LookAtPlayer, MobTypes, NearestAttackableTarget, TargetKind,
};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Targeting, Turn};
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, KindMotion, Registered, Registration};
use crate::mobs::model::{Body, FamilyData, Impulse, Slot};
use crate::mobs::monsters::{entity, fields, flag, item, put_drop_chance, stack, value};
use crate::mobs::sensing::{intersects, Kind as RefKind, Ref, Uuid};
use crate::mobs::term::{Atom, Value, NIL};

pub const VEX: &str = "minecraft:vex";

/// The vex family.
pub struct Vex {
    types: [&'static str; 1],
    vex: u16,
    raiders: Vec<u16>,
    iron_sword: i32,
    starve: u16,
}

impl Vex {
    pub fn new(facts: &MobFacts) -> Result<Vex, String> {
        Ok(Vex {
            types: [VEX],
            vex: entity(facts, VEX)?,
            raiders: facts
                .tags
                .get("minecraft:entity_type", "minecraft:raiders")
                .unwrap_or_default()
                .iter()
                .map(|&id| id as u16)
                .collect(),
            iron_sword: item(facts, "minecraft:iron_sword")?,
            starve: facts
                .damage_types
                .id("minecraft:starve")
                .ok_or("no starve damage")?,
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[
            ("owner", NIL),
            ("bound_pos", NIL),
            ("life_ticks", NIL),
            ("charging", Value::bool(false)),
        ])
    }
}

/// Its owner's uuid, if it has one (`getOwnerReference`).
pub fn owner(data: Option<&FamilyData>) -> Option<Uuid> {
    match data?.get("owner")? {
        Value::Binary(b) if b.len() == 16 => {
            let mut uuid = [0u8; 16];
            uuid.copy_from_slice(b);
            Some(uuid)
        }
        _ => None,
    }
}

/// `setOwner`, `setBoundOrigin` and `setLimitedLife` of a summoned vex.
pub fn bind(data: &mut FamilyData, owner: Uuid, bound: [i32; 3], life: i64) {
    data.set("owner", Value::Binary(owner.to_vec()));
    data.set("bound_pos", Value::ivec3(bound.map(i64::from)));
    data.set("life_ticks", Value::Int(life));
}

/// `getBoundOrigin`.
fn bound_origin(data: &FamilyData) -> Option<[i32; 3]> {
    data.get("bound_pos")
        .and_then(Value::as_ivec3)
        .map(|p| p.map(|v| v as i32))
}

/// Its move control's wanted spot and speed (`MOVE_TO`), or none (`WAIT`).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Wanted(Option<([f64; 3], f64)>);

fn wanted(t: &Turn) -> Option<([f64; 3], f64)> {
    t.mind.own.family::<Wanted>().and_then(|w| w.0)
}

fn set_wanted(t: &mut Turn, wanted: Option<([f64; 3], f64)>) {
    t.mind.own.family = Some(Box::new(Wanted(wanted)));
}

/// `MoveControl.hasWanted`.
fn has_wanted(t: &Turn) -> bool {
    wanted(t).is_some()
}

fn set_charging(t: &mut Turn, charging: bool) {
    t.mob.body.data.set("charging", Value::bool(charging));
}

impl Hooks for Vex {}

impl Family for Vex {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Vex::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let flags = if flag(&body.data, "charging") { 1 } else { 0 };
        vec![value("vex_flags", Value::Int(flags), Value::Int(0))]
    }
}

impl Kind for Vex {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Vex"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered {
            goals: vec![
                Registration::new(0, "FloatGoal", JUMP, Float::new()),
                Registration::new(4, "VexChargeAttackGoal", MOVE, Charge),
                Registration::new(8, "VexRandomMoveGoal", MOVE, RandomMove),
                Registration::new(
                    9,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(3.0, 1.0, false, None),
                ),
                Registration::new(
                    10,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(8.0, 0.02, false, Some(MobTypes::Any)),
                ),
            ],
            targets: vec![
                Registration::new(
                    1,
                    "HurtByTargetGoal",
                    TARGET,
                    HurtByTarget::new(true, vec![self.vex], self.raiders.clone()),
                ),
                Registration::new(2, "VexCopyOwnerTargetGoal", 0, CopyOwnerTarget::new()),
                Registration::new(
                    3,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Player,
                        None,
                        true,
                        Default::default(),
                    ),
                ),
            ],
        }
    }

    /// It moves through blocks and pushes nothing.
    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            pushes: false,
            no_physics: true,
            ..KindMotion::default()
        }
    }

    /// Without AI it still ticks (its gravity off, its life running out).
    fn still(&self) -> bool {
        true
    }

    /// Others read its owner (`considersEntityAsAlly` of its evoker's allies).
    fn sensed_data(&self) -> bool {
        true
    }

    /// `Vex.finalizeSpawn`: an iron sword that never drops, its enchantment
    /// chance, then a mob's.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        spawn::equip(t, Slot::Mainhand, Some(stack(self.iron_sword)));
        let facts = t.level.facts;
        put_drop_chance(facts, &mut t.mob.body.mob, Slot::Mainhand, 0.0);
        spawn::enchant_equipment(t);
        spawn::mob(t, reason);
    }

    /// `VexMoveControl.tick`.
    fn move_control(&self, t: &mut Turn) {
        let Some((target, speed)) = wanted(t) else {
            return;
        };
        let [x, y, z] = t.pos();
        let delta = [target[0] - x, target[1] - y, target[2] - z];
        let length = (delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]).sqrt();
        // `getBoundingBox().getSize()`: the mean of its sides.
        let size = (t.width + t.height + t.width) / 3.0;
        let v = t.velocity().map(dead);
        if length < size {
            set_wanted(t, None);
            t.mob.body.mob.motion.impulse = Impulse::One(v.map(|c| -(c * 0.5)));
            return;
        }
        let scale = speed * 0.05 / length;
        let push = delta.map(|c| c * scale);
        t.mob.body.mob.motion.impulse = Impulse::One(push);
        let moved = [v[0] + push[0], v[1] + push[1], v[2] + push[2]];
        let (dx, dz) = match t.entity(t.mind.target.as_ref()) {
            None => (moved[0], moved[2]),
            Some(target) => (target.x() - x, target.z() - z),
        };
        let yaw = f(-f(fmath::atan2(dx, dz)) * f(180.0 / f(std::f64::consts::PI)));
        t.mob.body.yaw = yaw;
        t.mind.body_yaw = yaw;
    }

    /// `Vex.tick` after its super: no gravity from now on, and a limited
    /// life that runs out starves it a point every twenty ticks.
    fn after_tick(&self, t: &mut Turn) {
        t.mob.body.no_gravity = true;
        let Some(life) = t.data().get("life_ticks").and_then(Value::as_int) else {
            return;
        };
        let life = life - 1;
        if life <= 0 {
            t.mob.body.data.set("life_ticks", Value::Int(20));
            let Some(ctx) = t.ctx else { return };
            let rules = ctx.rules;
            let source = self.starve;
            let (events, _) =
                t.attached(|mob| crate::mobs::combat::hurt_mob(rules, mob, source, 1.0));
            t.effects.extend(events.into_iter().map(Effect::Living));
        } else {
            t.mob.body.data.set("life_ticks", Value::Int(life));
        }
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Vex::data_of()
    }
}

/// `aiStep`'s dead zone, which its motion passed before the move control.
fn dead(v: f64) -> f64 {
    if v.abs() < 0.003 {
        0.0
    } else {
        v
    }
}

/// `MoveControl.setWantedPosition`.
fn want(t: &mut Turn, at: [f64; 3], speed: f64) {
    set_wanted(t, Some((at, speed)));
}

/// `VexChargeAttackGoal`: at random (one in four updates) while it wants
/// nowhere, a target more than two blocks off is charged at its eyes; it
/// hits once their boxes meet, and within three blocks it keeps aiming at
/// the eyes.
#[derive(Clone, Debug, PartialEq)]
pub struct Charge;

impl Goal for Charge {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let Some(target) = t.entity(t.mind.target.as_ref()) else {
            return false;
        };
        if !target.alive || has_wanted(t) || t.int(fmath::reduced(7) as i32) != 0 {
            return false;
        }
        t.distance_sq(target.position) > 4.0
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        has_wanted(t)
            && flag(t.data(), "charging")
            && t.entity(t.mind.target.as_ref()).is_some_and(|e| e.alive)
    }

    fn start(&mut self, t: &mut Turn) {
        if let Some(target) = t.entity(t.mind.target.as_ref()) {
            want(t, [target.x(), target.eye_y(), target.z()], 1.0);
        }
        set_charging(t, true);
        t.sound("minecraft:entity.vex.charge", 1.0, 1.0);
    }

    fn stop(&mut self, t: &mut Turn) {
        set_charging(t, false);
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.entity(t.mind.target.as_ref()) else {
            return;
        };
        if intersects(&t.bbox(), &target.bbox) {
            // `doHurtTarget`.
            t.effect(Effect::Attack(target.reference));
            let hooks = t.hooks;
            hooks.hit(t, &target);
            t.melee(&target.reference);
            set_charging(t, false);
        } else if t.distance_sq(target.position) < 9.0 {
            want(t, [target.x(), target.eye_y(), target.z()], 1.0);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Vex.Charge"
    }
}

/// `VexRandomMoveGoal`: at random (one in four updates) while it wants
/// nowhere, the first of three spots within seven blocks across and five
/// up or down of where it is bound (or stands) that is air, slowly, looking
/// there when it has no target.
#[derive(Clone, Debug, PartialEq)]
pub struct RandomMove;

impl Goal for RandomMove {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !has_wanted(t) && t.int(fmath::reduced(7) as i32) == 0
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        false
    }

    fn tick(&mut self, t: &mut Turn) {
        let origin = bound_origin(t.data()).unwrap_or_else(|| t.block());
        for _ in 0..3 {
            let dx = t.int(15) - 7;
            let dy = t.int(11) - 5;
            let dz = t.int(15) - 7;
            let p = [origin[0] + dx, origin[1] + dy, origin[2] + dz];
            if t.level.air(p) {
                let at = [p[0] as f64 + 0.5, p[1] as f64 + 0.5, p[2] as f64 + 0.5];
                want(t, at, 0.25);
                if t.mind.target.is_none() {
                    t.look_at(at, 180.0, 20.0);
                }
                break;
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Vex.RandomMove"
    }
}

/// `VexCopyOwnerTargetGoal`: its owner's target, while that lives (no sight
/// or invisibility needed); kept as any target goal keeps one.
#[derive(Clone, Debug, PartialEq)]
pub struct CopyOwnerTarget(TargetFields);

impl CopyOwnerTarget {
    fn new() -> CopyOwnerTarget {
        CopyOwnerTarget(TargetFields::new(false))
    }

    // The owner's target, if the owner is a mob it senses.
    fn owners_target(t: &Turn) -> Option<Ref> {
        let owner = owner(Some(t.data()))?;
        let reference = Ref {
            kind: RefKind::Mob,
            uuid: owner,
        };
        t.entity(Some(&reference))?.target
    }
}

impl Goal for CopyOwnerTarget {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let Some(target) = CopyOwnerTarget::owners_target(t) else {
            return false;
        };
        let targeting = Targeting::new(false).sight(false).invisible(false);
        t.test(&target, &targeting)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        let target = CopyOwnerTarget::owners_target(t);
        t.set_target(target);
        self.0.start();
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Vex.CopyOwnerTarget"
    }
}
