//! Piglin brutes (vanilla's `PiglinBrute` and `PiglinBruteAi`, VMC-043n1):
//!
//! - **The mob**: a bastion's guard with a golden axe, and the only thing it
//!   picks up is another. It opens doors, and outside the Nether it turns
//!   into a zombified piglin (`piglins`).
//! - **Core**: the look and walk sinks, doors on its way, and anger at a
//!   dead one ends.
//! - **Idle**: attacks whom it is angry at, a player, gold or not, or a
//!   wither skeleton or wither it sees; looks at players, piglins and
//!   others; strolls, to a piglin or brute, home when it is over two blocks
//!   away or about it within five; looks at a player close by. Its home is
//!   where it spawned.
//! - **Fight**: until another is the one to attack; walks to it; melee every
//!   20 ticks, with an angry sound now and then.
//!
//! Hurt by any but its kind and piglins, it is angry with the adults around
//! it.

use super::piglins::{self, Band};
use crate::mobs::ai::brain::behavior as b;
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::fight;
use crate::mobs::ai::brain::poi;
use crate::mobs::ai::brain::sensors;
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Reaction, Sensor,
};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::ai::{spawn, think, Opaque};
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, NavSpec, Registered};
use crate::mobs::living::items;
use crate::mobs::model::{Body, FamilyData, Slot};
use crate::mobs::monsters::{entity, fields, flag, item, value};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{Entity, Uuid};
use crate::mobs::term::{Atom, Value};
use std::any::Any;

pub const BRUTE: &str = "minecraft:piglin_brute";
const ANGRY: &str = "minecraft:entity.piglin_brute.angry";

// Its finder, stop test and sensor (tags).
const FIND_TARGET: u32 = 1;
const NOT_NEAREST: u32 = 1;
const SENSOR: u32 = 1;

pub struct PiglinBrute {
    band: Band,
    nemeses: [u16; 2],
    golden_axe: i32,
}

impl PiglinBrute {
    pub fn new(facts: &MobFacts) -> Result<PiglinBrute, String> {
        Ok(PiglinBrute {
            band: Band::new(facts)?,
            nemeses: [
                entity(facts, "minecraft:wither_skeleton")?,
                entity(facts, "minecraft:wither")?,
            ],
            golden_axe: item(facts, "minecraft:golden_axe")?,
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[
            ("immune", Value::bool(false)),
            ("time_in_overworld", Value::Int(0)),
        ])
    }

    /// `PiglinBruteAi.findNearestValidAttackTarget`.
    fn find_target(t: &mut Turn) -> Option<Seen> {
        if let Some(angry) = t.remembered(Mem::AngryAt) {
            if sensors::attackable_ignoring_sight(t, &angry.reference) {
                return Some(angry);
            }
        }
        t.remembered(Mem::NearestVisibleAttackablePlayer)
            .or_else(|| t.remembered(Mem::NearestVisibleNemesis))
    }

    // `playActivitySound`: only a fight has one.
    fn activity_sound(t: &mut Turn) {
        if t.active(Activity::Fight) {
            if let Some(sound) = t.level.facts.sounds.id(ANGRY) {
                think::make_sound(t, sound);
            }
        }
    }
}

impl BrainFamily for PiglinBrute {
    fn as_any(&self) -> &dyn Any {
        self
    }

    fn brain(
        &self,
        _facts: &MobFacts,
        uuid: &Uuid,
        _data: &FamilyData,
        random: &mut LegacyRandom,
    ) -> Brain {
        let [look_gate, move_gate] = super::gates(uuid, [0x4C61, 0x71F3]);
        let meet = |ty| b::one_shot(bs::interact_with(Pick::Type(ty), 8, 0.6, 2));
        let core = vec![
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            bs::interact_with_door(),
            fight::stop_angry_if_target_dead(),
        ];
        let idle = vec![
            fight::start_attacking(Test::Always, FIND_TARGET),
            b::run_one(
                vec![
                    (bs::look_target(Pick::Player, 8.0), 1),
                    (bs::look_target(Pick::Type(self.band.piglin), 8.0), 1),
                    (bs::look_target(Pick::Type(self.band.brute), 8.0), 1),
                    (bs::look_target(Pick::Any, 8.0), 1),
                    (b::do_nothing(30, 60), 1),
                ],
                look_gate,
                Conds::NONE,
            ),
            b::run_one(
                vec![
                    (bs::stroll(0.6, 10, 7, Test::Always), 2),
                    (meet(self.band.piglin), 2),
                    (meet(self.band.brute), 2),
                    (poi::stroll_to(Mem::Home, 0.6, 2, 100), 2),
                    (b::one_shot(poi::stroll_around(Mem::Home, 0.6, 5)), 2),
                    (b::do_nothing(30, 60), 1),
                ],
                move_gate,
                Conds::NONE,
            ),
            bs::look_and_interact(Pick::Player, 4),
        ];
        let fight_list = vec![
            fight::stop_if_invalid(Some(NOT_NEAREST), true, None),
            fight::walk_to_target(Speed::of(1.0)),
            fight::melee(Test::Always, 20),
        ];
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::Players, 20),
                (Sensor::Items, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(SENSOR), 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::from(Activity::Idle, 10, idle, Conds::NONE, &[]),
                Package::from(
                    Activity::Fight,
                    10,
                    fight_list,
                    Conds::new(&[(Mem::AttackTarget, Cond::Present)]),
                    &[Mem::AttackTarget],
                ),
            ],
            random,
            Some(&[Mem::Home, Mem::AngryAt]),
            &[Mem::HurtBy],
        )
    }

    /// `PiglinBruteAi.updateActivity`, then `maybePlayActivitySound`.
    fn update_activity(&self, t: &mut Turn) {
        let old = t.activity();
        t.first_valid(&[Activity::Fight, Activity::Idle]);
        if t.activity() != old {
            PiglinBrute::activity_sound(t);
        }
        let target = t.mem_ref(Mem::AttackTarget);
        t.set_aggressive(target.is_some());
        t.put_target(target);
        if t.level_float() < 0.0125 {
            PiglinBrute::activity_sound(t);
        }
    }

    /// `AbstractPiglin.playAmbientSound`: only an idle one's.
    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        let name = t.facts.ambient_sound.as_deref()?;
        t.active(Activity::Idle)
            .then(|| t.level.facts.sounds.id(name))?
    }

    fn reacts(&self) -> bool {
        true
    }

    /// `PiglinBruteAi.wasHurtBy`.
    fn react(&self, t: &mut Turn, event: Reaction) {
        if let Reaction::HurtBy(r) = event {
            if let Some(attacker) = t.entity(Some(&r)) {
                let own = [self.band.piglin, self.band.brute];
                if !attacker.type_id.is_some_and(|ty| own.contains(&ty)) {
                    self.band.retaliate(t, &attacker);
                }
            }
            fight::follow_brain(t);
        }
    }

    fn brain_change(&self, t: &mut Turn, change: &dyn Opaque) {
        if let Some(change) = change.as_any().downcast_ref::<piglins::Change>() {
            self.band.change(t, change);
        }
        fight::follow_brain(t);
    }

    /// `PiglinBruteSpecificSensor`: the nearest wither skeleton or wither it
    /// sees, and the adult piglins and brutes near it.
    fn scan(&self, t: &mut Turn, _tag: u32) {
        let nemesis = sensors::visible_closest(
            t,
            |_, e| matches!(e, Entity::Mob(m) if self.nemeses.contains(&m.type_id)),
        );
        let near = self.band.nearby(t);
        t.remember_opt(
            Mem::NearestVisibleNemesis,
            nemesis.map(|n| MemValue::Ref(n.reference)),
        );
        t.remember(Mem::NearbyAdultPiglins, MemValue::Refs(near));
    }

    fn find(&self, t: &mut Turn, _tag: u32) -> Option<Seen> {
        PiglinBrute::find_target(t)
    }

    /// `isNearestValidAttackTarget`'s negation.
    fn stop_when(&self, t: &mut Turn, _tag: u32, target: &Seen) -> bool {
        let found = PiglinBrute::find_target(t);
        !found.is_some_and(|f| f.reference == target.reference)
    }
}

impl Hooks for PiglinBrute {
    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

impl Family for PiglinBrute {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(PiglinBrute::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![value(
            "piglin_immune",
            Value::bool(flag(&body.data, "immune")),
            Value::bool(false),
        )]
    }
}

impl Kind for PiglinBrute {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.PiglinBrute"
    }

    fn types(&self) -> &[&'static str] {
        &[BRUTE]
    }

    /// A brain mob registers no goals.
    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    /// `AbstractPiglin.applyOpenDoorsAbility`.
    fn navigation(&self, _type_id: u16) -> NavSpec {
        NavSpec {
            can_open_doors: true,
            ..NavSpec::default()
        }
    }

    fn loots(&self) -> bool {
        true
    }

    fn wants(&self, _t: &Turn, item: i32) -> bool {
        item == self.golden_axe
    }

    fn custom_step(&self, t: &mut Turn) {
        const TURNED: &str = "minecraft:entity.piglin_brute.converted_to_zombified";
        piglins::step(t, self.band.zombified, TURNED, |_| {});
    }

    /// `PiglinBrute.finalizeSpawn`: its home, and a golden axe.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        // It picks up loot from the start (`AbstractPiglin`).
        t.mob.body.mob.can_pick_up_loot = true;
        if t.brain().is_some() {
            let home = poi::global(t, t.block());
            t.remember(Mem::Home, MemValue::Global(home));
        }
        let axe = items::new_stack(self.golden_axe, 1, None);
        spawn::equip(t, Slot::Mainhand, Some(axe));
        spawn::mob(t, reason);
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        PiglinBrute::data_of()
    }
}
