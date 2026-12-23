//! Tadpoles (vanilla's `Tadpole` and `TadpoleAi`, VMC-043k4): fish by their
//! goals, flop and air, that swim by the smooth swimming controls and think
//! with a small brain besides (panic, looking at players, following slime
//! balls, swimming about).
//!
//! A tadpole counts its age up from 0 and turns into a frog at 24,000 ticks;
//! a slime ball takes a tenth off what is left, a golden dandelion locks its
//! age (or unlocks it) back at 0. It never leaves on its own (`fromBucket`).

use super::{entity, fields, fish, value};
use crate::mobs::ai::brain::behavior as b;
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::{Activity, Brain, BrainFamily, Cond, Conds, Mem, Package, Sensor};
use crate::mobs::ai::control::smooth_swimming::{self, SmoothSwimming};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::goals::panic::CAUSES;
use crate::mobs::ai::hooks::{Hooks, Tag};
use crate::mobs::ai::navigation::NavKind;
use crate::mobs::ai::turn::Turn;
use crate::mobs::animals::{self, age};
use crate::mobs::brains::animal;
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Done, Hand, Interaction, Outcome};
use crate::mobs::kinds::{Kind, KindMotion, NavSpec, Registered};
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::Uuid;
use crate::mobs::term::{Atom, Value};
use std::any::Any;

pub const TADPOLE: &str = "minecraft:tadpole";

/// `ticksToBeFrog`.
const GROWN: i64 = 24_000;

const CONTROLS: SmoothSwimming = SmoothSwimming {
    max_x: 85.0,
    max_y: 10.0,
    in_water: 0.02,
    out: 0.1,
    gravity: true,
};

// The brain's own test and sensor.
const IN_WATER: u32 = 1;
const TEMPTATIONS: u32 = 1;

pub struct Tadpole {
    types: [&'static str; 1],
    frog: u16,
    flop: i32,
    /// `#frog_food` items.
    food: Vec<i32>,
    golden_dandelion: i32,
    age_lockable: bool,
}

impl Tadpole {
    pub fn new(facts: &MobFacts) -> Result<Tadpole, String> {
        Ok(Tadpole {
            types: [TADPOLE],
            frog: entity(facts, crate::mobs::brains::frog::FROG)?,
            flop: super::sound(facts, "minecraft:entity.tadpole.flop")?,
            food: crate::mobs::monsters::item_tag(facts, "minecraft:frog_food"),
            golden_dandelion: super::item(facts, "minecraft:golden_dandelion")?,
            age_lockable: !facts.entity_tag(entity(facts, TADPOLE)?, "cannot_be_age_locked"),
        })
    }

    /// Every tadpole is one from a bucket as far as staying goes
    /// (`fromBucket`), which it never shows.
    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[
            ("age", Value::Int(0)),
            ("age_locked", Value::bool(false)),
            ("from_bucket", Value::bool(true)),
        ])
    }
}

fn locked(data: &FamilyData) -> bool {
    data.age_locked().unwrap_or(false)
}

impl Hooks for Tadpole {
    /// `canRandomSwim`.
    fn test(&self, _t: &mut Turn, _tag: Tag) -> bool {
        true
    }

    /// `SmoothSwimmingLookControl(10)`.
    fn look_control(&self, t: &mut Turn) -> bool {
        smooth_swimming::look(t, 10.0);
        true
    }

    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

impl Family for Tadpole {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Tadpole::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn own_air(&self) -> bool {
        true
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![value(
            "tadpole_age_locked",
            Value::bool(locked(&body.data)),
            Value::bool(false),
        )]
    }
}

impl Kind for Tadpole {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Tadpole"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered {
            goals: fish::common_goals(),
            targets: Vec::new(),
        }
    }

    fn navigation(&self, _type_id: u16) -> NavSpec {
        NavSpec {
            kind: NavKind::Water,
            ..NavSpec::default()
        }
    }

    fn kernel_motion(&self) -> KindMotion {
        fish::MOTION
    }

    fn before_ai(&self, t: &mut Turn) {
        fish::flop(t, self.flop);
    }

    fn move_control(&self, t: &mut Turn) {
        smooth_swimming::tick(t, &CONTROLS);
        fish::travel(t);
    }

    /// `Tadpole.aiStep` after its super: a tick older, a frog once grown.
    fn after_ai(&self, t: &mut Turn) {
        let data = &mut t.mob.body.data;
        if !locked(data) {
            let now = age(data) + 1;
            data.set_age(now);
            if now >= GROWN {
                t.effect(Effect::Convert(self.frog));
                t.play("minecraft:entity.tadpole.grow_up", 0.15, 1.0);
            }
        }
        animals::age_lock_particles(t);
    }

    fn air(&self, supply: i32, wet: bool) -> Option<(i32, f64)> {
        Some(fish::air(supply, wet))
    }

    fn dying(&self) -> bool {
        true
    }

    fn still(&self) -> bool {
        true
    }

    fn swim_sound(&self) -> Option<&'static str> {
        Some("minecraft:entity.fish.swim")
    }

    /// `Tadpole.mobInteract` before its bucket's: a slime ball ages one that
    /// is not locked, a golden dandelion locks its age or unlocks it.
    fn interact(&self, i: &mut Interaction) -> Outcome {
        let Some(item) = i.request.item_id() else {
            return Outcome::Pass;
        };
        let data = &mut i.mob.body.data;
        if self.food.contains(&item) && !locked(data) {
            let now = age(data);
            data.set_age(now + animals::speed_up_seconds((GROWN - now).max(0)) * 20);
            // Its happy particle, which only a client shows.
            for _ in 0..3 {
                i.random().double();
            }
            return Outcome::Done(Done {
                hand: Some(Hand::Use(1)),
                ..Done::default()
            });
        }
        let timer = animals::mind_timer(i.mob, false).unwrap_or(0);
        if item == self.golden_dandelion && timer == 0 && self.age_lockable {
            return animals::lock_age(i, 0);
        }
        Outcome::Pass
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Tadpole::data_of()
    }
}

// ## Its brain

impl BrainFamily for Tadpole {
    fn as_any(&self) -> &dyn Any {
        self
    }

    fn brain(
        &self,
        _facts: &MobFacts,
        _uuid: &Uuid,
        _data: &FamilyData,
        random: &mut LegacyRandom,
    ) -> Brain {
        let core = vec![
            animal::panic(2.0, CAUSES),
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            animal::count_down(Mem::TemptationCooldownTicks),
        ];
        let idle = vec![
            (0, bs::look_sometimes(Pick::Player, 6.0, (30, 60))),
            (1, animal::follow_temptation(Speed::of(1.25), (2.5, 2.5))),
            (
                2,
                b::try_all_gate(
                    Conds::new(&[(Mem::WalkTarget, Cond::Absent)]),
                    vec![
                        bs::swim_stroll(0.5),
                        bs::walk_to_look_target(Test::Always, Speed::of(0.5), 3),
                        bs::check(Test::Family(IN_WATER)),
                    ],
                ),
            ),
        ];
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::Players, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(TEMPTATIONS), 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::each(Activity::Idle, idle, Conds::NONE, &[]),
            ],
            random,
            Some(&[Mem::IsPanicking, Mem::TemptationCooldownTicks]),
            &[],
        )
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Idle]);
    }

    fn ambient_sound(&self, _t: &mut Turn) -> Option<i32> {
        None
    }

    fn scan(&self, t: &mut Turn, _tag: u32) {
        animal::tempted_by(t, |item| self.food.contains(&item));
    }

    fn test(&self, t: &mut Turn, _tag: u32) -> bool {
        t.in_water()
    }
}
