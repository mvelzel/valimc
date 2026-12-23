//! A polar bear (vanilla's `PolarBear`, VMC-043i): neutral, it turns on what
//! hurts it with the grown bears around it and stays angry for a while; a
//! cub only calls them and flees. One grown attacks any player that comes
//! within half its sight while a cub is near, and hunts foxes. Before it
//! strikes it rears up and growls. It swims almost without drag.
//!
//! Its anger is its data's too (`anger`); how long it stays quiet after a
//! warning is its mind's (`Warned`).

use super::{age, anger, Animal, Species};
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::melee_attack::strike;
use crate::mobs::ai::goals::neutral::{self, ResetUniversalAnger};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    panic, Float, FollowParent, HurtByTarget, LookAtPlayer, MeleeAttack, MobTypes,
    NearestAttackableTarget, Panic, RandomLookAround, RandomStroll, TargetKind, TargetTest,
};
use crate::mobs::ai::turn::{Kinds, Seen, Turn};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{KindMotion, Registered, Registration};
use crate::mobs::model::FamilyData;
use crate::mobs::sensing::{inflate, Ref};
use crate::mobs::term::{Atom, Value};

/// `PERSISTENT_ANGER_TIME`: 20 to 39 seconds.
const ANGER: (i64, i64) = (400, 780);
const CUB_CAUSES: &str = panic::CAUSES;
const GROWN_CAUSES: &str = "minecraft:panic_environmental_causes";

pub struct PolarBear {
    type_id: u16,
    fox: u16,
}

/// `warningSoundTicks`.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Warned(i32);

impl PolarBear {
    pub fn new(facts: &MobFacts) -> Result<PolarBear, String> {
        let id = |name: &str| facts.entities.id(name).ok_or_else(|| format!("no {name}"));
        Ok(PolarBear {
            type_id: id("minecraft:polar_bear")?,
            fox: id("minecraft:fox")?,
        })
    }
}

fn warned(t: &Turn) -> i32 {
    t.mind.own.family::<Warned>().map_or(0, |w| w.0)
}

fn put_warned(t: &mut Turn, ticks: i32) {
    match t.mind.own.family_mut::<Warned>() {
        Some(w) => w.0 = ticks,
        None => t.mind.own.family = Some(Box::new(Warned(ticks))),
    }
}

fn cub(t: &Turn) -> bool {
    age(t.data()) < 0
}

fn stand(t: &mut Turn, standing: bool) {
    t.mob.body.data.set("standing", Value::bool(standing));
}

impl Species for PolarBear {
    const TYPE: &'static str = "minecraft:polar_bear";
    const MODULE: &'static str = "Valimc.Entity.Animals.PolarBear";

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        let mut guard = NearestAttackableTarget::new(
            TargetKind::Player,
            None,
            true,
            TargetOptions {
                interval: 20,
                ..TargetOptions::default()
            },
        );
        guard.fields.share = 0.5;
        Registered {
            goals: vec![
                Registration::new(0, "FloatGoal", JUMP, Float::new()),
                Registration::new(
                    1,
                    "PolarBearMeleeAttackGoal",
                    MOVE | LOOK,
                    Maul(MeleeAttack::new(1.25, true, false)),
                ),
                Registration::new(1, "PanicGoal", MOVE, BearPanic(Panic::new(2.0, None))),
                Registration::new(4, "FollowParentGoal", 0, FollowParent::new(1.25)),
                Registration::new(
                    5,
                    "RandomStrollGoal",
                    MOVE,
                    RandomStroll::new(1.0, StrollOptions::default()),
                ),
                Registration::new(
                    6,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(6.0, 0.02, false, None),
                ),
                Registration::new(
                    7,
                    "RandomLookAroundGoal",
                    MOVE | LOOK,
                    RandomLookAround::new(),
                ),
            ],
            targets: vec![
                Registration::new(
                    1,
                    "PolarBearHurtByTargetGoal",
                    TARGET,
                    Retaliate(HurtByTarget::new(false, vec![self.type_id], Vec::new())),
                ),
                Registration::new(
                    2,
                    "PolarBearAttackPlayersGoal",
                    TARGET,
                    GuardCubs {
                        near: guard,
                        bear: self.type_id,
                    },
                ),
                Registration::new(
                    3,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Player,
                        None,
                        true,
                        TargetOptions {
                            selector: Some(TargetTest::AngryAt),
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
                        Some(MobTypes::Types(vec![self.fox])),
                        true,
                        TargetOptions {
                            selector: Some(TargetTest::Grown),
                            ..TargetOptions::default()
                        },
                    ),
                ),
                Registration::new(
                    5,
                    "ResetUniversalAngerTargetGoal",
                    0,
                    ResetUniversalAnger::new(ANGER),
                ),
            ],
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let mut data = vec![(Atom::from_static("standing"), Value::bool(false))];
        data.extend(anger::defaults());
        data
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        vec![(
            Atom::from_static("polar_bear_standing"),
            Value::bool(super::tamable::flag(data, "standing")),
            Value::bool(false),
        )]
    }

    /// `getBreedOffspring`: a spawn egg's cub (it has no food to breed on).
    fn offspring(
        &self,
        _a: &Animal<Self>,
        _t: &mut Turn,
        _partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        Vec::new()
    }

    /// `getWaterSlowDown`.
    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            slow_down: 0.98,
            ..KindMotion::default()
        }
    }

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        anger::restore(t);
    }

    /// `PolarBear.tick` after its super.
    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        let ticks = warned(t);
        if ticks > 0 {
            put_warned(t, ticks - 1);
        }
        neutral::update(t, true, ANGER);
        anger::mirror(t);
    }

    fn step_sound(&self, _a: &Animal<Self>, t: &mut Turn) {
        t.play("minecraft:entity.polar_bear.step", 0.15, 1.0);
    }

    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        let name = if cub(t) {
            "minecraft:entity.polar_bear.ambient_baby"
        } else {
            "minecraft:entity.polar_bear.ambient"
        };
        Some(t.level.facts.sounds.id(name))
    }

    /// `alertOther`: a bear hurt calls only the grown ones.
    fn alerts(&self, _t: &Turn, other: &Seen, _attacker: &Ref) -> bool {
        other.age >= 0
    }
}

// ## Goals

/// `PolarBearMeleeAttackGoal`: near its target it rears up over the last ten
/// ticks before it may strike, growling, and comes down as it strikes.
#[derive(Clone, Debug, PartialEq)]
struct Maul(MeleeAttack);

impl Goal for Maul {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        stand(t, false);
        self.0.stop(t);
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.target() else {
            return;
        };
        self.0.approach(t, &target);
        let near = f(target.width + 3.0);
        if self.0.ready(t, &target) {
            self.0.cool_down();
            strike(t, &target);
            stand(t, false);
        } else if t.distance_sq(target.position) < f(near * near) {
            if self.0.cooldown <= 0 {
                stand(t, false);
                self.0.cool_down();
            }
            if self.0.cooldown <= 10 {
                stand(t, true);
                if warned(t) <= 0 {
                    let base = if cub(t) { 1.5 } else { 1.0 };
                    t.make_sound("minecraft:entity.polar_bear.warning", base);
                    put_warned(t, 40);
                }
            }
        } else {
            self.0.cool_down();
            stand(t, false);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.PolarBear.Maul"
    }
}

/// Its `PanicGoal`: a cub flees whatever hurts it, a grown bear only its
/// surroundings.
#[derive(Clone, Debug, PartialEq)]
struct BearPanic(Panic);

impl Goal for BearPanic {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.causes = if cub(t) { CUB_CAUSES } else { GROWN_CAUSES };
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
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

    fn panics(&self) -> bool {
        true
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.PolarBear.Panic"
    }
}

/// `PolarBearHurtByTargetGoal`: a cub calls the grown bears and fights
/// nobody itself.
#[derive(Clone, Debug, PartialEq)]
struct Retaliate(HurtByTarget);

impl Goal for Retaliate {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
        if cub(t) {
            if let Some((attacker, _)) = t.mind.hurt_by {
                self.0.alert(t, attacker);
            }
            self.0.stop(t);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.PolarBear.Retaliate"
    }
}

/// `PolarBearAttackPlayersGoal`: a grown bear with a cub within eight blocks
/// goes for a player it sees within half its follow range.
#[derive(Clone, Debug, PartialEq)]
struct GuardCubs {
    near: NearestAttackableTarget,
    bear: u16,
}

impl Goal for GuardCubs {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if cub(t) || !self.near.can_use(t) {
            return false;
        }
        let b = inflate(&t.bbox(), 8.0, 4.0, 8.0);
        t.mobs_in(Kinds::Types(&[self.bear]), &b)
            .iter()
            .any(|bear| bear.age < 0)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.near.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.near.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.near.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.PolarBear.GuardCubs"
    }
}
