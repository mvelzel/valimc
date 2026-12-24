//! Illusioners (vanilla's `Illusioner`), which only a command makes:
//!
//! - **Goals**: a raider's, floating, casting, fleeing creakings within eight
//!   blocks, its two spells, its bow, wandering and looking at players and
//!   mobs; whoever hurt it (not a raider, alerting other illusioners),
//!   players, villagers and iron golems as targets, kept unseen for 300
//!   ticks.
//! - **Spells**: it turns invisible for a minute, and the client then draws
//!   its four mirror images; and it blinds each new target for twenty
//!   seconds where the local difficulty is above normal's two.
//! - **Spawning**: a bow, then a raider's.

use super::evoker::Casting;
use super::raid_goals;
use super::raider::{self, LongDistancePatrol, Raiders};
use super::spellcaster::{self, BLINDNESS, DISAPPEAR};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    AvoidEntity, EntityTest, Float, HurtByTarget, LookAtPlayer, MobTypes, NearestAttackableTarget,
    RandomStroll, RangedBowAttack, TargetKind,
};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::mind::MindState;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Eyes, Turn};
use crate::mobs::ai::{Extra, Opaque};
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, Registered, Registration};
use crate::mobs::level::Level;
use crate::mobs::model::{Body, FamilyData, Rung, Slot};
use crate::mobs::monsters::{entity, item, stack};
use crate::mobs::sensing::{Entity, Ref};
use crate::mobs::term::{Atom, Value};

pub const ILLUSIONER: &str = "minecraft:illusioner";

/// The illusioner family.
pub struct Illusioner {
    types: [&'static str; 1],
    raiders: Raiders,
    illusioner: u16,
    creaking: u16,
    iron_golem: u16,
    bow: i32,
    invisibility: i32,
    blindness: i32,
}

impl Illusioner {
    pub fn new(facts: &MobFacts) -> Result<Illusioner, String> {
        let effect = |name: &str| {
            let id = facts.effects.id(name).map(|id| id as i32);
            id.ok_or_else(|| format!("no effect {name}"))
        };
        Ok(Illusioner {
            types: [ILLUSIONER],
            raiders: Raiders::new(facts)?,
            illusioner: entity(facts, ILLUSIONER)?,
            creaking: entity(facts, "minecraft:creaking")?,
            iron_golem: entity(facts, "minecraft:iron_golem")?,
            bow: item(facts, "minecraft:bow")?,
            invisibility: effect("invisibility")?,
            blindness: effect("blindness")?,
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        let mut data = raider::data();
        data.extend(spellcaster::data());
        data
    }

    fn target(kind: TargetKind, types: Option<Vec<u16>>, sight: bool) -> NearestAttackableTarget {
        let types = types.map(MobTypes::Types);
        let mut goal = NearestAttackableTarget::new(kind, types, sight, TargetOptions::default());
        goal.fields.unseen = 300;
        goal
    }
}

impl Hooks for Illusioner {
    fn can_attack(&self, _eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        self.raiders.illager_can_attack(target)
    }

    fn ally(&self, level: &Level, eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        self.raiders.illager_ally(level, &eyes.uuid, target)
    }
}

impl Family for Illusioner {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Illusioner::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![raider::values(body), spellcaster::values(body)]
    }

    fn loot_properties(&self, body: &Body) -> Vec<(String, String)> {
        self.raiders.loot_properties(body)
    }
}

impl Kind for Illusioner {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Illusioner"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn raider(&self) -> bool {
        true
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        let raiders = self.raiders.raiders.clone();
        let nearest = "NearestAttackableTargetGoal";
        let villagers = Some(self.raiders.villagers.clone());
        let golems = Some(vec![self.iron_golem]);
        let creakings = EntityTest::Mobs(vec![self.creaking]);
        let goals = vec![
            Registration::new(
                4,
                "LongDistancePatrolGoal",
                MOVE,
                LongDistancePatrol::new(0.7, 0.595, raiders.clone()),
            ),
            Registration::new(0, "FloatGoal", JUMP, Float::new()),
            Registration::new(1, "SpellcasterCastingSpellGoal", MOVE | LOOK, Casting),
            Registration::new(
                3,
                "AvoidEntityGoal",
                MOVE,
                AvoidEntity::new(creakings, 8.0, 1.0, 1.2),
            ),
            Registration::new(
                4,
                "IllusionerMirrorSpellGoal",
                0,
                UseSpell::new(Spell::Mirror(self.invisibility)),
            ),
            Registration::new(
                5,
                "IllusionerBlindnessSpellGoal",
                0,
                UseSpell::new(Spell::Blindness(self.blindness)),
            ),
            Registration::new(
                6,
                "RangedBowAttackGoal",
                MOVE | LOOK,
                RangedBowAttack::new(0.5, 20, 15.0),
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
        ];
        Registered {
            goals: raid_goals::with(goals, &raiders, true, "minecraft:entity.illusioner.ambient"),
            targets: vec![
                Registration::new(
                    1,
                    "HurtByTargetGoal",
                    TARGET,
                    HurtByTarget::new(true, vec![self.illusioner], raiders.clone()),
                ),
                Registration::new(
                    2,
                    nearest,
                    TARGET,
                    Illusioner::target(TargetKind::Player, None, true),
                ),
                Registration::new(
                    3,
                    nearest,
                    TARGET,
                    Illusioner::target(TargetKind::Mob, villagers, false),
                ),
                Registration::new(
                    3,
                    nearest,
                    TARGET,
                    Illusioner::target(TargetKind::Mob, golems, false),
                ),
            ],
        }
    }

    /// Its bow, then a raider's `finalizeSpawn` and a mob's.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        spawn::equip(t, Slot::Mainhand, Some(stack(self.bow)));
        raider::finalize(t, reason, true, false);
        spawn::mob(t, reason);
    }

    /// `SpellcasterIllager.customServerAiStep`.
    fn custom_step(&self, t: &mut Turn) {
        spellcaster::count_down(t);
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Illusioner::data_of()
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

/// One of its spells, by the effect it gives.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Spell {
    Mirror(i32),
    Blindness(i32),
}

/// `IllusionerMirrorSpellGoal` and `IllusionerBlindnessSpellGoal`
/// (`SpellcasterUseSpellGoal`s).
#[derive(Clone, Debug, PartialEq)]
pub struct UseSpell {
    pub spell: Spell,
    /// `attackWarmupDelay`.
    pub warmup: i64,
    /// `nextAttackTickCount`.
    pub next: i64,
    /// Whom it blinded last (`lastTargetId`).
    pub last: Option<Ref>,
}

impl UseSpell {
    fn new(spell: Spell) -> UseSpell {
        UseSpell {
            spell,
            warmup: 0,
            next: 0,
            last: None,
        }
    }

    fn perform(&self, t: &mut Turn) {
        match self.spell {
            Spell::Mirror(id) => t.add_effect(
                id,
                Rung {
                    ticks: 1200,
                    amplifier: 0,
                    ambient: false,
                    particles: true,
                    icon: true,
                },
            ),
            Spell::Blindness(id) => {
                let Some(target) = t.mind.target else { return };
                let rung = Value::Tuple(vec![
                    Value::Int(400),
                    Value::Int(0),
                    Value::bool(false),
                    Value::bool(true),
                    Value::bool(true),
                ]);
                let add = Value::Tuple(vec![
                    Value::atom("add"),
                    Value::Int(i64::from(id)),
                    Value::List(vec![rung]),
                ]);
                t.effect(Effect::GiveEffect {
                    target,
                    actions: Value::List(vec![add]),
                });
            }
        }
    }
}

impl Goal for UseSpell {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if !spellcaster::may_cast(t, self.next) {
            return false;
        }
        match self.spell {
            Spell::Mirror(id) => !t
                .mob
                .body
                .mob
                .living
                .effects
                .0
                .iter()
                .any(|&(e, _)| e == id),
            // `DifficultyInstance.isHarderThan` normal's ordinal.
            Spell::Blindness(_) => t.mind.target != self.last && spawn::local(t).effective > 2.0,
        }
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        spellcaster::may_continue(t, self.warmup)
    }

    fn start(&mut self, t: &mut Turn) {
        let (interval, prepare, spell) = match self.spell {
            Spell::Mirror(_) => (340, "minecraft:entity.illusioner.prepare_mirror", DISAPPEAR),
            Spell::Blindness(_) => (
                180,
                "minecraft:entity.illusioner.prepare_blindness",
                BLINDNESS,
            ),
        };
        let warmup = self.adjusted(20);
        (self.warmup, self.next) = spellcaster::start(t, warmup, 20, interval, prepare, spell);
        if t.mind.target.is_some() {
            self.last = t.mind.target;
        }
    }

    fn tick(&mut self, t: &mut Turn) {
        self.warmup -= 1;
        if self.warmup == 0 {
            self.perform(t);
            t.sound("minecraft:entity.illusioner.cast_spell", 1.0, 1.0);
        }
    }

    fn name(&self) -> &'static str {
        match self.spell {
            Spell::Mirror(_) => "Valimc.AI.Mobs.Illusioner.Mirror",
            Spell::Blindness(_) => "Valimc.AI.Mobs.Illusioner.Blindness",
        }
    }
}
