//! Frostbites (`Valimc.AI.Mobs.Frostbite`, vanilla's `Frostbite` and
//! `RangedZombie`), a zombie (`zombie::Parts` keeps its data, babies, hits
//! and attributes):
//!
//! - **Goals**: the zombie's turtle eggs and looks, then its own: with an
//!   ice ball in its hand it throws at a target within sixteen blocks
//!   (`Throw`, `RangedAttackGoal`) while it walks to it, more often the
//!   harder it is, from five blocks on until it is within three, or closer
//!   where it cannot get to it; else it hits, every thirty ticks; it
//!   wanders. Its targets are the zombie's.
//! - **Hits** freeze for three seconds (`Parts::hit`).
//! - Powder snow neither slows it nor turns it into anything; drowned it
//!   becomes a zombie.
//! - **Spawning**: no armour; an ice ball one time in four.

use super::item;
use super::zombie::{self, FROSTBITE, Parts};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goal::{Goal, LOOK, MOVE};
use crate::mobs::ai::goals::melee_attack::within_reach;
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::{MeleeAttack, RandomStroll, RangedAttack};
use crate::mobs::ai::hooks::{Hooks, Tag, item_id};
use crate::mobs::ai::navigation;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::combat::{Event, Family, Hit};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, KindMotion, Registered, Registration};
use crate::mobs::level::Difficulty;
use crate::mobs::model::{Body, FamilyData, Hand, Mob, NativeMob, Slot};
use crate::mobs::sensing::Ref;
use crate::mobs::term::{Atom, Map, Value};
use crate::physics::mob::Ticked;

const THROW: Tag = 1;
/// `getMaxRangedAttackDistance`.
const RANGE: f64 = 16.0;

/// The frostbite family.
pub struct Frostbite {
    parts: Parts,
    types: [&'static str; 1],
    ice_ball: i32,
    preferred: Vec<i32>,
    throw: i32,
}

impl Frostbite {
    pub fn new(facts: &MobFacts) -> Result<Frostbite, String> {
        Ok(Frostbite {
            parts: Parts::new(facts)?,
            types: [FROSTBITE],
            ice_ball: item(facts, "minecraft:ice_ball")?,
            preferred: super::item_tag(facts, "minecraft:frostbite_preferred_weapons"),
            throw: super::sound(facts, "minecraft:entity.frostbite.throw")?,
        })
    }

    /// `performRangedAttack`: an ice ball (its own, or a new one) thrown from
    /// its eyes at the target's lower third, its sound and a swing.
    fn throw(&self, t: &mut Turn, target: &Seen) {
        let stack = held(t)
            .filter(|stack| item_id(stack) == Some(self.ice_ball))
            .cloned()
            .unwrap_or_else(|| super::stack(self.ice_ball));
        let from_y = t.eye_y() - 0.10000000149011612;
        let xd = target.x() - t.x();
        let yd = target.y() + target.height * 0.3333333333333333 - from_y;
        let zd = target.z() - t.z();
        // `getTrajectoryCorrectionFactor`: four times its gravity.
        let lift = (xd * xd + zd * zd).sqrt() * (0.03 * 4.0);
        // `RangedAttackMob.rangedAttackUncertainty`: `14 - difficulty * 4`.
        let level = match t.level.difficulty {
            Difficulty::Peaceful => 0,
            Difficulty::Easy => 1,
            Difficulty::Normal => 2,
            Difficulty::Hard => 3,
        };
        let throw = Map::from_atoms([
            ("stack", stack),
            ("from", Value::vec3([t.x(), from_y, t.z()])),
            ("direction", Value::vec3([xd, yd + lift, zd])),
            ("velocity", Value::Float(1.6)),
            ("uncertainty", Value::Float((14 - level * 4) as f64)),
        ]);
        t.effect(Effect::Launch("minecraft:ice_ball", Value::Map(throw)));
        let roll = t.float();
        let pitch = f(f(0.4) / f(f(roll * f(0.4)) + f(0.8)));
        t.sound_id(self.throw, 1.0, pitch);
        t.swing(Hand::MainHand);
    }
}

fn held<'a>(t: &'a Turn) -> Option<&'a Value> {
    t.mob.body.mob.equipment.get(Slot::Mainhand)
}

impl Hooks for Frostbite {
    fn voice(&self, type_id: u16, data: &FamilyData) -> f32 {
        self.parts.voice(type_id, data)
    }

    fn hit(&self, t: &mut Turn, target: &Seen) {
        self.parts.hit(t, target);
    }

    fn killed(&self, t: &mut Turn, target: &Ref) {
        self.parts.killed(t, target);
    }

    fn perform(&self, t: &mut Turn, tag: Tag, target: &Seen, _power: f64) {
        if tag == THROW {
            self.throw(t, target);
        }
    }
}

impl Family for Frostbite {
    fn hurt(&self, body: &mut Body, hit: &Hit, _events: &mut Vec<Event>) {
        zombie::call(body, hit);
    }

    fn data(&self, type_id: u16) -> FamilyData {
        FamilyData::new(self.parts.data(type_id)).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        self.parts.values(self.parts.frostbite, &body.data)
    }

    fn voice(&self, body: &Body) -> f32 {
        self.parts.voice(self.parts.frostbite, &body.data)
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        self.parts.dimensions(body)
    }
}

impl Kind for Frostbite {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Frostbite"
    }

    fn egg_baby(&self, t: &mut Turn) -> Option<Body> {
        zombie::egg_baby(t)
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    /// `makeStuckInBlock`: not in powder snow.
    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            snowproof: true,
            ..KindMotion::default()
        }
    }

    fn goals(&self, _facts: &MobFacts, type_id: u16) -> Registered {
        let p = &self.parts;
        let mut goals = p.common_goals();
        goals.extend([
            Registration::new(
                1,
                "RangedZombieRangedAttackGoal",
                MOVE | LOOK,
                Throw::new(self.ice_ball),
            ),
            Registration::new(
                2,
                "RangedZombieMeleeAttackGoal",
                MOVE | LOOK,
                MeleeAttack::new(1.0, false, true).every(30),
            ),
            Registration::new(
                3,
                "RandomStrollGoal",
                MOVE,
                RandomStroll::new(1.0, StrollOptions::default()),
            ),
        ]);
        Registered {
            goals,
            targets: p.targets(type_id),
        }
    }

    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        let equip = |_: &Parts, t: &mut Turn| {
            if spawn::level_float(t) > 0.75 {
                spawn::equip(t, Slot::Mainhand, Some(super::stack(self.ice_ball)));
            }
        };
        self.parts.finalize(t, reason, equip, true);
    }

    fn after_move(&self, mob: &mut NativeMob, ticked: &Ticked) -> Vec<Effect> {
        let p = &self.parts;
        p.converts(mob, ticked, Some((p.zombie, 1057)), None)
    }

    fn after_conversion(&self, facts: &MobFacts, body: &mut Body, _from: u16, special: f64) {
        zombie::converted(facts, self.parts.frostbite, body, special);
    }

    fn wants(&self, t: &Turn, item: i32) -> bool {
        self.parts.wants(t, item)
    }

    fn can_hold(&self, t: &Turn, item: i32) -> bool {
        self.parts.can_hold(t, item)
    }

    fn preferred_weapons(&self, _body: &Body) -> Option<&[i32]> {
        Some(&self.preferred)
    }

    fn baby(&self, body: &Body) -> bool {
        super::flag(&body.data, "baby")
    }

    fn set_baby(&self, mob: &mut Mob, data: &mut FamilyData, baby: bool) {
        zombie::set_baby(mob, data, baby);
    }

    fn fresh_data(&self, type_id: u16) -> Vec<(Atom, Value)> {
        self.parts.data(type_id)
    }
}

/// `RangedZombieRangedAttackGoal`: `RangedAttackGoal` at the difficulty's
/// interval while it should throw (`shouldDoRangedAttack`), aggressive.
#[derive(Clone, Debug, PartialEq)]
pub struct Throw {
    ranged: RangedAttack,
    ice_ball: i32,
}

impl Throw {
    fn new(ice_ball: i32) -> Throw {
        let mut ranged = RangedAttack::new(1.0, 20, 40, RANGE, THROW);
        ranged.stands = false;
        Throw { ranged, ice_ball }
    }

    /// `shouldDoRangedAttack`, from `threshold` blocks (squared) away.
    fn should(&self, t: &mut Turn, threshold: f64) -> bool {
        if held(t).and_then(item_id) != Some(self.ice_ball) {
            return false;
        }
        let Some(target) = t.target().filter(|target| target.alive) else {
            return false;
        };
        let distance = t.distance_sq(target.position);
        if distance > RANGE * RANGE {
            return false;
        }
        if distance >= threshold {
            return true;
        }
        if within_reach(t, &target) {
            return false;
        }
        let path = match navigation::path(t) {
            Some(path) => Some(path.clone()),
            None => navigation::path_to_entity(t, &target, 0),
        };
        let cell = target.position.map(|c| c.floor() as i32);
        path.is_some_and(|path| path.target == cell && !path.reached)
    }
}

impl Goal for Throw {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.ranged.can_use(t) && self.should(t, 25.0)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.ranged.can_continue(t) && self.should(t, 9.0)
    }

    fn start(&mut self, t: &mut Turn) {
        self.ranged.start(t);
        t.set_aggressive(true);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.ranged.stop(t);
        t.set_aggressive(false);
    }

    fn tick(&mut self, t: &mut Turn) {
        (self.ranged.min, self.ranged.max) = match t.level.difficulty {
            Difficulty::Easy => (60, 60),
            Difficulty::Hard => (15, 30),
            _ => (20, 40),
        };
        self.ranged.tick(t);
    }

    fn every_tick(&self) -> bool {
        self.ranged.every_tick()
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Frostbite.Throw"
    }
}
