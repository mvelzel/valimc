//! Ravagers (VMC-044d5, vanilla's `Ravager`):
//!
//! - **Goals**: a raider's (patrolling; the raid's, VMC-044e3), floating, melee,
//!   wandering away from water and looking at players and mobs; whoever
//!   hurt it (not a raider, alerting other ravagers), players, grown
//!   villagers and iron golems as targets. It never leads a patrol.
//! - **Its tick** (`aiStep` after its super): its speed eases toward 0.35
//!   with a target and 0.3 without, and is none while it is immobile; while
//!   mobs may grief, walking into leaves breaks them, and into anything else
//!   on the ground makes it jump; then its roar, attack and stun ticks (all
//!   saved) count down. A stun's end roars: ten ticks later every living
//!   thing within four blocks but ravagers takes 6 damage (illagers none)
//!   and is thrown back (players throw themselves, on event 69).
//! - **Immobile** while it attacks, is stunned or roars: no AI step and no
//!   move input (`Kind::immobile`).
//! - **Its hit** (`doHurtTarget`): ten attack ticks, event 4 and its attack
//!   sound; it slows as its knockback lands (`causeExtraKnockback`). Its
//!   melee box is 0.05 narrower on each side (`getAttackBoundingBox`).
//! - **A shield's block** (`blockedByItem`): the player's owner resolves the
//!   block and hands it back (`blocked_by_item`): unless it roars, half the
//!   time it is stunned for 40 ticks (event 39), pushing apart from the
//!   player, else it throws the player back.
//!
//! A raider riding it steers it through its navigation and move control
//! (VMC-044e3, `Turn::steer`).

use super::raider::{self, LongDistancePatrol, Raiders};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goal::{JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    Float, HurtByTarget, LookAtPlayer, MeleeAttack, MobTypes, NearestAttackableTarget,
    RandomStroll, TargetKind, TargetTest,
};
use crate::mobs::ai::hooks::{Hooks, Tag};
use crate::mobs::ai::mind::MindState;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Eyes, Kinds, Seen, Turn};
use crate::mobs::ai::{Extra, Opaque};
use crate::mobs::combat::{Event, Family, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, Registered, Registration};
use crate::mobs::level::Level;
use crate::mobs::model::{Body, FamilyData, NativeMob};
use crate::mobs::monsters::{entity, fields, int};
use crate::mobs::sensing::{inflate, intersects, Entity};
use crate::mobs::term::{Atom, Map, Value};

pub const RAVAGER: &str = "minecraft:ravager";

const ATTACK: &str = "attack_tick";
const STUN: &str = "stun_tick";
const ROAR: &str = "roar_tick";
const SPEED: &str = "minecraft:movement_speed";

/// Its villager target goal's selector: not a baby.
const GROWN: Tag = 1;

/// The ravager family.
pub struct Ravager {
    types: [&'static str; 1],
    raiders: Raiders,
    ravager: u16,
    iron_golem: u16,
    /// `AbstractIllager`s (`#illager`): the roar does not hurt them.
    illagers: Vec<u16>,
    /// `LeavesBlock`s (`#leaves`), by block id.
    leaves: Vec<u16>,
    jump_boost: Option<i32>,
}

impl Ravager {
    pub fn new(facts: &MobFacts) -> Result<Ravager, String> {
        let tag = |registry: &str, name: &str| -> Vec<u16> {
            facts
                .tags
                .get(registry, name)
                .unwrap_or_default()
                .iter()
                .map(|&id| id as u16)
                .collect()
        };
        Ok(Ravager {
            types: [RAVAGER],
            raiders: Raiders::new(facts)?,
            ravager: entity(facts, RAVAGER)?,
            iron_golem: entity(facts, "minecraft:iron_golem")?,
            illagers: tag("minecraft:entity_type", "minecraft:illager"),
            leaves: tag("minecraft:block", "minecraft:leaves"),
            jump_boost: facts.effects.id("minecraft:jump_boost").map(|id| id as i32),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        let mut data = raider::data();
        data.extend(fields(&[
            (ATTACK, Value::Int(0)),
            (STUN, Value::Int(0)),
            (ROAR, Value::Int(0)),
        ]));
        data
    }

    /// The ravager's tick of `key`, counted down by one when above 0; the
    /// new value.
    fn count_down(data: &mut FamilyData, key: &str) -> i64 {
        let n = int(data, key);
        if n > 0 {
            data.set(key, Value::Int(n - 1));
        }
        (n - 1).max(0)
    }

    /// `roar`: everything living within four blocks of its box but
    /// ravagers (and armor stands while mobs may not grief: none is sensed)
    /// takes 6 mob attack damage, illagers none, and all but players are
    /// thrown back; event 69 makes players' clients throw themselves.
    fn roar(&self, t: &mut Turn) {
        let b = inflate(&t.bbox(), 4.0, 4.0, 4.0);
        let from = t.pos();
        let players: Vec<_> = t
            .sensing
            .players
            .iter()
            .map(Entity::<Extra>::Player)
            .filter(|e| e.alive() && intersects(&e.bounding_box(), &b))
            .map(|e| e.reference())
            .collect();
        for target in players {
            t.effect(Effect::Hurt {
                target,
                kind: Value::atom("mob_attack"),
                amount: 6.0,
                actions: Value::List(Vec::new()),
            });
        }
        let me = t.uuid;
        let mobs: Vec<Seen> = t
            .mobs_in(Kinds::Any, &b)
            .into_iter()
            .filter(|m| m.alive && m.uuid() != me && m.type_id != Some(self.ravager))
            .collect();
        for m in mobs {
            if !m.type_id.is_some_and(|id| self.illagers.contains(&id)) {
                t.effect(Effect::Hurt {
                    target: m.reference,
                    kind: Value::atom("mob_attack"),
                    amount: 6.0,
                    actions: Value::List(Vec::new()),
                });
            }
            t.effect(Effect::Push {
                target: m.reference,
                velocity: strong_knockback(from, m.position),
            });
        }
        t.effect(Effect::Event(69));
    }

    /// While mobs may grief, a ravager that walked into something breaks
    /// the leaves its box (widened by 0.2) meets, or jumps from the ground
    /// when there are none.
    fn grief(&self, t: &mut Turn) {
        if !t.mob.body.mob.motion.horizontal_collision || !t.level.rules.mob_griefing {
            return;
        }
        let b = inflate(&t.bbox(), 0.2, 0.2, 0.2);
        let (min, max) = (
            b.min.map(|v| v.floor() as i32),
            b.max.map(|v| v.floor() as i32),
        );
        let mut destroyed = false;
        // `BlockPos.betweenClosed`: x fastest, then y, then z.
        for z in min[2]..=max[2] {
            for y in min[1]..=max[1] {
                for x in min[0]..=max[0] {
                    let Some(state) = t.level.block([x, y, z]) else {
                        continue;
                    };
                    let leaves = t
                        .level
                        .facts
                        .blocks
                        .block_id(state)
                        .is_some_and(|id| self.leaves.contains(&id));
                    if leaves {
                        t.effect(Effect::DestroyBlock {
                            cell: [x, y, z],
                            state,
                        });
                        destroyed = true;
                    }
                }
            }
        }
        if !destroyed && t.on_ground() {
            jump_from_ground(t, self.jump_boost);
        }
    }
}

/// `strongKnockback`: from `from` to `at`, four blocks' worth over the
/// square distance, and up 0.2.
fn strong_knockback(from: [f64; 3], at: [f64; 3]) -> [f64; 3] {
    let xd = at[0] - from[0];
    let zd = at[2] - from[2];
    let dd = (xd * xd + zd * zd).max(0.001);
    [xd / dd * 4.0, 0.2, zd / dd * 4.0]
}

/// `jumpFromGround`: up at its jump power over the block's jump factor
/// (the one at its feet, else below), plus Jump Boost's.
fn jump_from_ground(t: &mut Turn, jump_boost: Option<i32>) {
    let [x, y, z] = t.pos();
    let at = |y: f64| [x.floor() as i32, y.floor() as i32, z.floor() as i32];
    let factor = |t: &Turn, p: [i32; 3]| {
        t.level
            .block(p)
            .map_or(1.0, |s| t.level.physics.motion(s).jump_factor)
    };
    let feet = factor(t, at(y));
    let factor = if feet == 1.0 {
        factor(t, at(y - 0.500001_f32 as f64))
    } else {
        feet
    };
    let boost = jump_boost
        .and_then(|id| t.mob.body.mob.living.effects.amplifier(id))
        .map_or(-1, i32::from);
    let power =
        crate::physics::mob::jump_power(t.attribute("minecraft:jump_strength"), factor, boost);
    if power > 1.0e-5 {
        let v = &mut t.mob.body.velocity;
        v[1] = v[1].max(power as f64);
    }
}

/// `Entity.push(entity)` of `this` at `at` by `other` at `by`: the push
/// `this` takes (`other` takes its opposite), none when they are within
/// 0.01 of each other.
fn push_apart(at: [f64; 3], by: [f64; 3]) -> [f64; 3] {
    let (mut xa, mut za) = (by[0] - at[0], by[2] - at[2]);
    let dd = xa.abs().max(za.abs());
    if dd < 0.01_f32 as f64 {
        return [0.0; 3];
    }
    let dd = dd.sqrt();
    xa /= dd;
    za /= dd;
    let pow = (1.0 / dd).min(1.0);
    xa *= pow;
    za *= pow;
    xa *= 0.05_f32 as f64;
    za *= 0.05_f32 as f64;
    [-xa, 0.0, -za]
}

impl Hooks for Ravager {
    /// Its villager target: not a baby.
    fn target(&self, _level: &Level, _eyes: &Eyes, tag: Tag, target: Entity<'_, Extra>) -> bool {
        tag == GROWN && !matches!(target, Entity::Mob(m) if m.baby)
    }

    /// `getAttackBoundingBox`: 0.05 narrower on each side.
    fn attack_narrowing(&self, _type_id: u16) -> f64 {
        0.05
    }

    /// `doHurtTarget`: ten attack ticks, event 4 and its attack sound; where
    /// it struck from, for a shield's block to hand back; and, as its hit's
    /// knockback lands (`causeExtraKnockback`), it slows.
    fn hit(&self, t: &mut Turn, target: &Seen) {
        t.mob.body.data.set(ATTACK, Value::Int(10));
        t.effect(Effect::Event(4));
        t.sound("minecraft:entity.ravager.attack", 1.0, 1.0);
        let from = Value::vec3(t.pos());
        let extras = Map::from_atoms([("shield_from", from)]);
        t.effect(Effect::AttackExtra(target.reference, Value::Map(extras)));
        if f(t.attribute("minecraft:attack_knockback")) > 0.0 {
            let v = &mut t.mob.body.velocity;
            v[0] *= 0.6;
            v[2] *= 0.6;
        }
    }
}

impl Family for Ravager {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Ravager::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![raider::values(body)]
    }

    fn loot_properties(&self, body: &Body) -> Vec<(String, String)> {
        self.raiders.loot_properties(body)
    }
}

impl Kind for Ravager {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Ravager"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn raider(&self) -> bool {
        true
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        let raiders = self.raiders.raiders.clone();
        let villagers = self.raiders.villagers.clone();
        Registered {
            goals: crate::mobs::illagers::raid_goals::with(
                vec![
                    Registration::new(
                        4,
                        "LongDistancePatrolGoal",
                        MOVE,
                        LongDistancePatrol::new(0.7, 0.595, raiders.clone()),
                    ),
                    Registration::new(0, "FloatGoal", JUMP, Float::new()),
                    Registration::new(
                        4,
                        "MeleeAttackGoal",
                        MOVE | LOOK,
                        MeleeAttack::new(1.0, true, false),
                    ),
                    Registration::new(
                        5,
                        "WaterAvoidingRandomStrollGoal",
                        MOVE,
                        RandomStroll::new(
                            0.4,
                            StrollOptions {
                                water_avoiding: true,
                                ..StrollOptions::default()
                            },
                        ),
                    ),
                    Registration::new(
                        6,
                        "LookAtPlayerGoal",
                        LOOK,
                        LookAtPlayer::new(6.0, 0.02, false, None),
                    ),
                    Registration::new(
                        10,
                        "LookAtPlayerGoal",
                        LOOK,
                        LookAtPlayer::new(8.0, 0.02, false, Some(MobTypes::Any)),
                    ),
                ],
                &self.raiders.raiders.clone(),
                false,
                "minecraft:entity.ravager.celebrate",
            ),
            targets: vec![
                Registration::new(
                    2,
                    "HurtByTargetGoal",
                    TARGET,
                    HurtByTarget::new(true, vec![self.ravager], raiders),
                ),
                Registration::new(
                    3,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Player,
                        None,
                        true,
                        TargetOptions::default(),
                    ),
                ),
                Registration::new(
                    4,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Mob,
                        Some(MobTypes::Types(villagers)),
                        true,
                        TargetOptions {
                            selector: Some(TargetTest::Family(GROWN)),
                            ..TargetOptions::default()
                        },
                    ),
                ),
                Registration::new(
                    4,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Mob,
                        Some(MobTypes::Types(vec![self.iron_golem])),
                        true,
                        TargetOptions::default(),
                    ),
                ),
            ],
        }
    }

    /// A raider's `finalizeSpawn` (it never leads) and `Mob`'s.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        raider::finalize(t, reason, false, false);
        spawn::mob(t, reason);
    }

    /// `isImmobile`: while it attacks, is stunned or roars.
    fn immobile(&self, body: &Body) -> bool {
        [ATTACK, STUN, ROAR]
            .iter()
            .any(|key| int(&body.data, key) > 0)
    }

    /// `aiStep` after its super: its speed, leaves, then its roar, attack
    /// and stun ticks.
    fn after_ai(&self, t: &mut Turn) {
        let speed = if self.immobile(&t.mob.body) {
            0.0
        } else {
            let wanted = if t.target().is_some() { 0.35 } else { 0.3 };
            let base = t
                .mob
                .body
                .mob
                .attributes
                .get(SPEED)
                .and_then(|o| o.base)
                .or_else(|| {
                    t.level
                        .facts
                        .entities
                        .get(t.type_id)
                        .and_then(|e| e.attribute(SPEED))
                })
                .unwrap_or(0.3);
            base + 0.1 * (wanted - base)
        };
        spawn::set_base(&mut t.mob.body.mob, SPEED, speed);
        self.grief(t);
        let data = &mut t.mob.body.data;
        if int(data, ROAR) > 0 && Ravager::count_down(data, ROAR) == 10 {
            self.roar(t);
        }
        Ravager::count_down(&mut t.mob.body.data, ATTACK);
        if int(t.data(), STUN) > 0 {
            let left = Ravager::count_down(&mut t.mob.body.data, STUN);
            stun_effect(&mut t.random);
            if left == 0 {
                t.sound("minecraft:entity.ravager.roar", 1.0, 1.0);
                t.mob.body.data.set(ROAR, Value::Int(20));
            }
        }
    }

    /// `blockedByItem`, handed back by the player's owner once a shield
    /// blocked its hit struck from `from` (VMC-044d5): unless it roars, its
    /// random draws whether it is stunned for 40 ticks (its sound, event
    /// 39, pushing apart from the defender) or throws the defender back.
    /// A stun takes its first tick at once, as the rest of the hit's tick
    /// would have. The push the defender at `defender` takes.
    fn blocked_by_item(
        &self,
        facts: &MobFacts,
        mob: &mut NativeMob,
        from: [f64; 3],
        defender: [f64; 3],
        events: &mut Vec<Event>,
    ) -> Option<[f64; 3]> {
        if int(&mob.body.data, ROAR) != 0 {
            return None;
        }
        let random = &mut mob.body.mob.ai.as_mut()?.random;
        if random.double() >= 0.5 {
            return Some(strong_knockback(from, defender));
        }
        mob.body.data.set(STUN, Value::Int(40));
        if let Some(id) = facts.sounds.id("minecraft:entity.ravager.stunned") {
            events.push(Event::Sound {
                sound: SoundRef::Id(id),
                source: facts.combat.mob_sounds(self.ravager).source,
                volume: 1.0,
                pitch: 1.0,
            });
        }
        events.push(Event::Entity(39));
        let push = push_apart(defender, from);
        let v = &mut mob.body.velocity;
        v[0] -= push[0];
        v[2] -= push[2];
        // The rest of the hit's tick: the stun's first.
        Ravager::count_down(&mut mob.body.data, STUN);
        if let Some(mind) = mob.body.mob.ai.as_mut() {
            stun_effect(&mut mind.random);
        }
        Some(push)
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Ravager::data_of()
    }

    fn data_change(&self, data: &mut FamilyData, change: &dyn Opaque) {
        if let Some(c) = change.as_any().downcast_ref::<raider::RaiderChange>() {
            c.apply(data);
        }
    }

    fn remote_change(&self, mind: &mut MindState, change: &dyn Opaque) {
        raider::remote_change(mind, change);
    }
}

/// `stunEffect`'s draws: one time in six a particle at its head, placed by
/// two more (the particle is the client's).
fn stun_effect(random: &mut crate::mobs::random::LegacyRandom) {
    if random.int(6) == 0 {
        random.double();
        random.double();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strong_knockback_scales_by_square_distance() {
        let v = strong_knockback([0.0, 64.0, 0.0], [2.0, 64.0, 0.0]);
        assert_eq!(v, [2.0, 0.2, 0.0]);
        // At the same spot the distance is held at 0.001.
        let v = strong_knockback([0.0, 64.0, 0.0], [0.0, 64.0, 0.0]);
        assert_eq!(v, [0.0, 0.2, 0.0]);
    }

    #[test]
    fn push_apart_is_none_within_a_hundredth() {
        assert_eq!(push_apart([0.0; 3], [0.005, 0.0, -0.005]), [0.0; 3]);
        // Four blocks east: 0.05 / 2 west for the one pushed.
        let p = push_apart([0.0; 3], [4.0, 0.0, 0.0]);
        assert_eq!(p[1], 0.0);
        assert_eq!(p[0], -(0.05_f32 as f64));
    }
}
