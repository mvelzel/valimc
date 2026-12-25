//! Pillagers (VMC-044d2, vanilla's `Pillager`):
//!
//! - **Goals**: a raider's (patrolling, VMC-044d1; the raid's, VMC-044e3), floating, fleeing
//!   a creaking, holding ground on patrol, the crossbow attack
//!   (`RangedCrossbowAttackGoal`, eight blocks), wandering and looking at
//!   players and mobs within fifteen; whoever hurt it (not a raider,
//!   alerting other pillagers), players, villagers (unseen too) and iron
//!   golems as targets.
//! - **Spawning**: a crossbow, the chance to enchant it, one time in three
//!   hundred Piercing (`pillager_spawn_crossbow`), then a raider's.
//! - **Charging** is synced (`pillager_charging_crossbow`); a shot makes it no
//!   longer idle. Every spot is as good to walk to as another.
//!
//! - **Looting** (VMC-044e3): banners only, the ominous one making it its
//!   raid wave's captain; its five-slot inventory never fills by looting
//!   (it wants a white banner, which a banner's branch takes first), so it
//!   is not kept.

use super::raider::{self, HoldGround, LongDistancePatrol, Raiders};
use crate::mobs::ai::goal::{JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    AvoidEntity, EntityTest, Float, HurtByTarget, LookAtPlayer, MobTypes, NearestAttackableTarget,
    RandomStroll, RangedCrossbowAttack, TargetKind,
};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::mind::MindState;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::Turn;
use crate::mobs::ai::Opaque;
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, Registered, Registration};
use crate::mobs::model::{Body, FamilyData, Slot};
use crate::mobs::monsters::{entity, fields, flag, item, item_tag, value};
use crate::mobs::sensing::Entity;
use crate::mobs::term::{Atom, Value};

pub const PILLAGER: &str = "minecraft:pillager";

/// Its family data's charging flag.
const CHARGING: &str = "charging_crossbow";

/// The pillager family.
pub struct Pillager {
    types: [&'static str; 1],
    raiders: Raiders,
    pillager: u16,
    creaking: u16,
    iron_golem: u16,
    crossbow: i32,
    preferred: Vec<i32>,
}

impl Pillager {
    pub fn new(facts: &MobFacts) -> Result<Pillager, String> {
        Ok(Pillager {
            types: [PILLAGER],
            raiders: Raiders::new(facts)?,
            pillager: entity(facts, PILLAGER)?,
            creaking: entity(facts, "minecraft:creaking")?,
            iron_golem: entity(facts, "minecraft:iron_golem")?,
            crossbow: item(facts, "minecraft:crossbow")?,
            preferred: item_tag(facts, "minecraft:pillager_preferred_weapons"),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        let mut data = raider::data();
        data.extend(fields(&[(CHARGING, Value::bool(false))]));
        data
    }
}

impl Hooks for Pillager {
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

    /// `getWalkTargetValue`: no spot is better than another.
    fn walk_value(&self, _t: &mut Turn, _pos: [i32; 3]) -> Option<f64> {
        Some(0.0)
    }
}

impl Family for Pillager {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Pillager::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![
            raider::values(body),
            value(
                "pillager_charging_crossbow",
                Value::bool(flag(&body.data, CHARGING)),
                Value::bool(false),
            ),
        ]
    }

    fn loot_properties(&self, body: &Body) -> Vec<(String, String)> {
        self.raiders.loot_properties(body)
    }
}

impl Kind for Pillager {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Pillager"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn raider(&self) -> bool {
        true
    }

    fn preferred_weapons(&self, _body: &Body) -> Option<&[i32]> {
        Some(&self.preferred)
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
                    Registration::new(
                        2,
                        "HoldGroundAttackGoal",
                        MOVE | LOOK,
                        HoldGround::new(10.0, raiders.clone()),
                    ),
                    Registration::new(
                        3,
                        "RangedCrossbowAttackGoal",
                        MOVE | LOOK,
                        RangedCrossbowAttack::new(1.0, 8.0, CHARGING),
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
                        LookAtPlayer::new(15.0, 1.0, false, None),
                    ),
                    Registration::new(
                        10,
                        "LookAtPlayerGoal",
                        LOOK,
                        LookAtPlayer::new(15.0, 0.02, false, Some(MobTypes::Any)),
                    ),
                ],
                &self.raiders.raiders.clone(),
                true,
                "minecraft:entity.pillager.celebrate",
            ),
            targets: vec![
                Registration::new(
                    1,
                    "HurtByTargetGoal",
                    TARGET,
                    HurtByTarget::new(true, vec![self.pillager], raiders),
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
                        false,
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
            ],
        }
    }

    /// `Pillager.finalizeSpawn`: a crossbow, its enchantments (a mob's
    /// chance, then `pillager_spawn_crossbow` one time in three hundred),
    /// then a raider's and a mob's.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        spawn::equip(
            t,
            Slot::Mainhand,
            Some(crate::mobs::monsters::stack(self.crossbow)),
        );
        let crossbow = self.crossbow;
        spawn::enchant_equipment_with(t, |t| {
            if spawn::level_int(t, 300) == 0 {
                let held = t.mob.body.mob.equipment.get(Slot::Mainhand).cloned();
                if let Some(mut stack) = held {
                    if crate::mobs::living::items::item_id(&stack) == Some(crossbow) {
                        spawn::upgrade_enchantment(&mut stack, "minecraft:piercing", 1);
                        spawn::equip(t, Slot::Mainhand, Some(stack));
                    }
                }
            }
        });
        raider::finalize(t, reason, true, false);
        spawn::mob(t, reason);
        // `applyRaidBuffs` (VMC-044e1): by its raid's odds a new crossbow
        // with Quick Charge I after wave 3, II after wave 5.
        if let Some((odds, wave)) = raider::raid_odds(t, reason) {
            if t.float() as f32 <= odds && wave > 3 {
                let mut stack = crate::mobs::monsters::stack(self.crossbow);
                let level = if wave > 5 { 2 } else { 1 };
                spawn::upgrade_enchantment(&mut stack, "minecraft:quick_charge", level);
                spawn::equip(t, Slot::Mainhand, Some(stack));
            }
        }
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Pillager::data_of()
    }

    /// `Pillager.pickUpItem`: a banner as a raider takes it (the ominous
    /// one to captain its wave, else `Mob.pickUpItem`); its inventory wants
    /// only a white banner in a raid, which the banner branch already took,
    /// so every other item stays where it lies.
    fn pick_up(&self, t: &mut Turn, item: &crate::mobs::sensing::SensedItem) -> bool {
        if !t.level.facts.item_tag(item.item, "minecraft:banners") {
            return true;
        }
        raider::pick_up(t, item)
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
