//! An ocelot (vanilla's `Ocelot`, VMC-043h): it creeps toward a player
//! holding cod or salmon and flees the others, as a stray cat does, hunts
//! chickens and baby turtles, and breeds. Fed while it is tempted, by a
//! player within three blocks, one time in three it trusts players from
//! then on: it no longer flees them, and never leaves for being far away.

use super::cat;
use super::tamable::{done, flag};
use super::{Animal, Species};
use crate::mobs::ai::fmath;
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    AvoidEntity, Breed, EntityTest, Float, ItemTest, LeapAtTarget, LookAtPlayer, MobTypes,
    NearestAttackableTarget, OcelotAttack, RandomStroll, TargetKind, TargetTest, Tempt,
};
use crate::mobs::ai::turn::Turn;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{InteractEvent, Interaction, Outcome};
use crate::mobs::kinds::{Registered, Registration};
use crate::mobs::model::{FamilyData, NativeMob};
use crate::mobs::term::{Atom, Value};

pub struct Ocelot {
    chicken: u16,
    turtle: u16,
}

impl Ocelot {
    pub fn new(facts: &MobFacts) -> Result<Ocelot, String> {
        let id = |name: &str| facts.entities.id(name).ok_or_else(|| format!("no {name}"));
        Ok(Ocelot {
            chicken: id("minecraft:chicken")?,
            turtle: id("minecraft:turtle")?,
        })
    }
}

fn trusting(data: &FamilyData) -> bool {
    flag(data, "trusting")
}

fn tempted(mob: &NativeMob) -> bool {
    let state = mob.body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
    state.is_some_and(|s| s.goals.runs::<OcelotTempt>())
}

/// `spawnTrustingParticles`: seven particles' speeds and places.
fn particles(i: &mut Interaction) {
    let uuid = i.mob.uuid;
    let mut held = mind_gaussian(i.mob).and_then(Option::take);
    let random = crate::mobs::combat::random(&mut i.mob.body.mob, &uuid);
    for _ in 0..7 {
        for _ in 0..3 {
            random.gaussian(&mut held);
        }
        for _ in 0..3 {
            random.double();
        }
    }
    if let Some(slot) = mind_gaussian(i.mob) {
        *slot = held;
    }
}

fn mind_gaussian(mob: &mut NativeMob) -> Option<&mut Option<f64>> {
    let state = mob.body.mob.ai.as_mut()?.state.as_mut()?;
    Some(&mut state.gaussian)
}

impl Species for Ocelot {
    const TYPE: &'static str = "minecraft:ocelot";
    const MODULE: &'static str = "Valimc.Entity.Animals.Ocelot";

    fn goals(&self, a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        let hunt = |prey: u16, selector: Option<TargetTest>| {
            Registration::new(
                1,
                "NearestAttackableTargetGoal",
                TARGET,
                NearestAttackableTarget::new(
                    TargetKind::Mob,
                    Some(MobTypes::Types(vec![prey])),
                    false,
                    TargetOptions {
                        selector,
                        ..TargetOptions::default()
                    },
                ),
            )
        };
        Registered {
            goals: vec![
                Registration::new(1, "FloatGoal", JUMP, Float::new()),
                Registration::new(
                    3,
                    "OcelotTemptGoal",
                    MOVE | LOOK,
                    OcelotTempt(Tempt::new(0.6, ItemTest::Food(a.type_id), true, 2.5)),
                ),
                Registration::new(7, "LeapAtTargetGoal", MOVE | JUMP, LeapAtTarget::new(0.3)),
                Registration::new(8, "OcelotAttackGoal", MOVE | LOOK, OcelotAttack::new()),
                Registration::new(9, "BreedGoal", MOVE | LOOK, Breed::new(0.8, None, None)),
                Registration::new(
                    10,
                    "WaterAvoidingRandomStrollGoal",
                    MOVE,
                    RandomStroll::new(
                        0.8,
                        StrollOptions {
                            water_avoiding: true,
                            probability: 1.0000001e-5,
                            ..StrollOptions::default()
                        },
                    ),
                ),
                Registration::new(
                    11,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(10.0, 0.02, false, None),
                ),
                // `reassessTrustingGoals`, after the rest.
                Registration::new(
                    4,
                    "OcelotAvoidEntityGoal",
                    MOVE,
                    OcelotAvoid(AvoidEntity::new(EntityTest::Players, 16.0, 0.8, 1.33)),
                ),
            ],
            targets: vec![
                hunt(self.chicken, None),
                hunt(self.turtle, Some(TargetTest::BabyOnLand)),
            ],
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        ["trusting", "crouching", "sprinting"]
            .map(|key| (Atom::from_static(key), Value::bool(false)))
            .into()
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        vec![(
            Atom::from_static("ocelot_trusting"),
            Value::bool(trusting(data)),
            Value::bool(false),
        )]
    }

    /// `getBreedOffspring`: a fresh one, which trusts nobody.
    fn offspring(
        &self,
        _a: &Animal<Self>,
        _t: &mut Turn,
        _partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        Vec::new()
    }

    fn server_ai_step(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        cat::creep(t);
        true
    }

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        cat::sprint_particles(t);
    }

    /// `Ocelot.mobInteract` before the shared part: whoever feeds it while
    /// it is tempted, close by, may win its trust.
    fn interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let at = i.mob.position;
        let close = i
            .request
            .feet
            .is_some_and(|feet| fmath::distance_sq(feet, at) < 9.0);
        let item = i.request.item_id();
        if !close
            || trusting(&i.mob.body.data)
            || !i.rules.facts.animal.food(a.type_id, item)
            || !tempted(i.mob)
        {
            return Outcome::Pass;
        }
        let won = i.random().int(3) == 0;
        if won {
            i.mob.body.data.set("trusting", Value::bool(true));
        }
        particles(i);
        let hand = a.fed(i.rules.facts, item.unwrap_or(0), i.request.infinite);
        done(hand, vec![InteractEvent::Entity(if won { 41 } else { 40 })])
    }
}

/// `OcelotTemptGoal`: a moving player scares only one that trusts nobody.
#[derive(Clone, Debug, PartialEq)]
struct OcelotTempt(Tempt);

impl Goal for OcelotTempt {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.scare = !trusting(t.data());
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Ocelot.Tempt"
    }
}

/// `OcelotAvoidEntityGoal`: one that trusts players does not flee them.
#[derive(Clone, Debug, PartialEq)]
struct OcelotAvoid(AvoidEntity);

impl Goal for OcelotAvoid {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        !trusting(t.data()) && self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        !trusting(t.data()) && self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Ocelot.Avoid"
    }
}
