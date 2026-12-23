//! Vindicators (VMC-044d1, vanilla's `Vindicator`):
//!
//! - **Goals**: a raider's (patrolling; the raid's, VMC-044e3), floating,
//!   fleeing a creaking, breaking (normal and hard) and opening doors in an
//!   active raid (`goals::door`), holding
//!   ground on patrol, melee, wandering and looking at players and mobs;
//!   whoever hurt it (not a raider, alerting other vindicators), players,
//!   villagers and iron golems as targets, and any living thing once it is
//!   named Johnny.
//! - **Spawning**: a raider's, then an iron axe (outside raids) and the
//!   chance to enchant it.

use super::raider::{self, HoldGround, LongDistancePatrol, Raiders};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    AvoidEntity, BreakDoor, EntityTest, Float, HurtByTarget, LookAtPlayer, MeleeAttack, MobTypes,
    NearestAttackableTarget, OpenDoor, RandomStroll, TargetKind,
};
use crate::mobs::ai::hooks::{Hooks, Tag};
use crate::mobs::ai::mind::MindState;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::Turn;
use crate::mobs::ai::Opaque;
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, Registered, Registration};
use crate::mobs::model::{Body, FamilyData, Slot};
use crate::mobs::monsters::{entity, fields, flag, item};
use crate::mobs::sensing::Entity;
use crate::mobs::term::{Atom, Value};

pub const VINDICATOR: &str = "minecraft:vindicator";

/// Its Johnny target goal's condition.
const JOHNNY: Tag = 1;

/// The vindicator family.
pub struct Vindicator {
    types: [&'static str; 1],
    raiders: Raiders,
    vindicator: u16,
    creaking: u16,
    iron_golem: u16,
    iron_axe: i32,
}

impl Vindicator {
    pub fn new(facts: &MobFacts) -> Result<Vindicator, String> {
        Ok(Vindicator {
            types: [VINDICATOR],
            raiders: Raiders::new(facts)?,
            vindicator: entity(facts, VINDICATOR)?,
            creaking: entity(facts, "minecraft:creaking")?,
            iron_golem: entity(facts, "minecraft:iron_golem")?,
            iron_axe: item(facts, "minecraft:iron_axe")?,
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        let mut data = raider::data();
        data.extend(fields(&[("johnny", Value::bool(false))]));
        data
    }
}

impl Hooks for Vindicator {
    fn test(&self, t: &mut Turn, tag: Tag) -> bool {
        tag == JOHNNY && flag(t.data(), "johnny")
    }

    fn can_attack(
        &self,
        _eyes: &crate::mobs::ai::turn::Eyes,
        target: Entity<'_, crate::mobs::ai::Extra>,
    ) -> bool {
        self.raiders.illager_can_attack(target)
    }

    fn ally(
        &self,
        level: &crate::mobs::level::Level,
        eyes: &crate::mobs::ai::turn::Eyes,
        target: Entity<'_, crate::mobs::ai::Extra>,
    ) -> bool {
        self.raiders.illager_ally(level, &eyes.uuid, target)
    }
}

impl Family for Vindicator {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Vindicator::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![raider::values(body)]
    }

    fn loot_properties(&self, body: &Body) -> Vec<(String, String)> {
        self.raiders.loot_properties(body)
    }
}

impl Kind for Vindicator {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Vindicator"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn raider(&self) -> bool {
        true
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        let raiders = self.raiders.raiders.clone();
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
                        1,
                        "AvoidEntityGoal",
                        MOVE,
                        AvoidEntity::new(EntityTest::Mobs(vec![self.creaking]), 8.0, 1.0, 1.2),
                    ),
                    Registration::new(2, "VindicatorBreakDoorGoal", MOVE, BreakDoor::vindicator()),
                    Registration::new(3, "RaiderOpenDoorGoal", 0, OpenDoor::new(false, true)),
                    Registration::new(
                        4,
                        "HoldGroundAttackGoal",
                        MOVE | LOOK,
                        HoldGround::new(10.0, raiders.clone()),
                    ),
                    Registration::new(
                        5,
                        "MeleeAttackGoal",
                        MOVE | LOOK,
                        MeleeAttack::new(1.0, false, false),
                    ),
                    Registration::new(
                        8,
                        "RandomStrollGoal",
                        MOVE,
                        RandomStroll::new(0.6, StrollOptions::default()),
                    ),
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
                &self.raiders.raiders.clone(),
                true,
                "minecraft:entity.vindicator.celebrate",
            ),
            targets: vec![
                Registration::new(
                    1,
                    "HurtByTargetGoal",
                    TARGET,
                    HurtByTarget::new(true, vec![self.vindicator], raiders),
                ),
                Registration::new(
                    2,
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
                    3,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Mob,
                        Some(MobTypes::Types(self.raiders.villagers.clone())),
                        true,
                        TargetOptions::default(),
                    ),
                ),
                Registration::new(
                    3,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Mob,
                        Some(MobTypes::Types(vec![self.iron_golem])),
                        true,
                        TargetOptions::default(),
                    ),
                ),
                Registration::new(4, "VindicatorJohnnyAttackGoal", TARGET, Johnny::new()),
            ],
        }
    }

    /// `customServerAiStep`: a ground navigation (its own, or the
    /// vehicle's it steers) opens doors only where a raid is.
    fn custom_step(&self, t: &mut Turn) {
        use crate::mobs::ai::navigation::{self, NavKind};
        if navigation::kind(t) == NavKind::Ground {
            let raided = crate::mobs::raids::raid_at(&t.level.raids, t.block()).is_some();
            navigation::set_can_open_doors(t, raided);
        }
    }

    /// A raider's `finalizeSpawn` and `Mob`'s, then an iron axe (outside a
    /// raid) and its enchantment chance; a wave's vindicator then takes a
    /// new iron axe (`applyRaidBuffs`, VMC-044e1), by its raid's odds
    /// Sharpness I, or II after wave 5.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        crate::mobs::ai::navigation::set_can_open_doors(t, true);
        raider::finalize(t, reason, true, false);
        spawn::mob(t, reason);
        if raider::current_raid(t).is_none() {
            spawn::equip(
                t,
                Slot::Mainhand,
                Some(crate::mobs::monsters::stack(self.iron_axe)),
            );
        }
        spawn::enchant_equipment(t);
        if let Some((odds, wave)) = raider::raid_odds(t, reason) {
            let mut axe = crate::mobs::monsters::stack(self.iron_axe);
            if t.float() as f32 <= odds {
                let level = if wave > 5 { 2 } else { 1 };
                spawn::upgrade_enchantment(&mut axe, "minecraft:sharpness", level);
            }
            spawn::equip(t, Slot::Mainhand, Some(axe));
        }
    }

    /// `setCustomName`: named Johnny, it is Johnny for good.
    fn before_ai(&self, t: &mut Turn) {
        if !flag(t.data(), "johnny")
            && t.mob
                .body
                .custom_name
                .as_ref()
                .map(Value::text_string)
                .as_deref()
                == Some("Johnny")
        {
            t.mob.body.data.set("johnny", Value::bool(true));
        }
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Vindicator::data_of()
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

/// `VindicatorJohnnyAttackGoal`: once Johnny, the nearest attackable living
/// thing in sight, looked for every update; its start resets its idle time.
#[derive(Clone, Debug, PartialEq)]
pub struct Johnny(NearestAttackableTarget);

impl Johnny {
    fn new() -> Johnny {
        Johnny(NearestAttackableTarget::new(
            TargetKind::Living,
            Some(MobTypes::Any),
            true,
            TargetOptions {
                interval: 0,
                when: Some(JOHNNY),
                ..TargetOptions::default()
            },
        ))
    }
}

impl Goal for Johnny {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
        t.mind.no_action = 0;
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Vindicator.Johnny"
    }
}
