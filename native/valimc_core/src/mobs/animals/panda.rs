//! A panda (vanilla's `Panda`, VMC-043i). Two genes, a main and a hidden
//! one, give it its personality (`Gene`): a lazy one is slow and lies on its
//! back, a worried one flees and hides its face in a thunderstorm, a playful
//! one rolls about, a weak one has half the health and sneezes, an
//! aggressive one keeps fighting and answers the calls of others. It sits
//! down to eat bamboo it finds or is given, and breeds only with bamboo
//! growing near it, else it is unhappy a while.
//!
//! What it does (sitting, on its back, rolling, sneezing, eating) and for
//! how long is its data's, which the client reads; none of it is saved, so a
//! fresh mind starts it over. `Moods` is what only it knows.

use super::{age, item_near, launch, take, tamable, Animal, Species};
use crate::mobs::ai::control::jump;
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f, reduced};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::{
    AvoidEntity, Breed, EntityTest, Float, FollowParent, HurtByTarget, ItemTest, LookAtPlayer,
    MeleeAttack, Panic, RandomLookAround, RandomStroll, Tempt,
};
use crate::mobs::ai::turn::{Kinds, Seen, Targeting, Turn};
use crate::mobs::ai::{navigation, spawn};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Done, Drop, Interaction, Launch, Outcome};
use crate::mobs::kinds::{Registered, Registration};
use crate::mobs::living::items;
use crate::mobs::model::{Body, FamilyData, Mob, MotionSet, Slot};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{inflate, Ref, SensedItem};
use crate::mobs::term::{Atom, Value};

/// What it picks up and eats.
const EATS: &str = "minecraft:panda_eats_from_ground";
/// `TOTAL_UNHAPPY_TIME`, `TOTAL_ROLL_STEPS`.
const UNHAPPY: i64 = 32;
const ROLL: i32 = 32;
const RADIANS: f64 = (std::f32::consts::PI / 180.0) as f64;
/// The chance of a baby after a pack's first (`AgeableMobGroupData`).
pub const BABIES: f64 = 0.2_f32 as f64;

/// `Panda.Gene`, by id.
const GENES: [&str; 7] = [
    "normal",
    "lazy",
    "worried",
    "playful",
    "brown",
    "weak",
    "aggressive",
];
const NORMAL: usize = 0;
const LAZY: usize = 1;
const WORRIED: usize = 2;
const PLAYFUL: usize = 3;
const BROWN: usize = 4;
const WEAK: usize = 5;
const AGGRESSIVE: usize = 6;

/// A gene by chance: one in sixteen lazy, worried, playful or aggressive,
/// five weak, two brown.
fn any_gene(random: &mut LegacyRandom) -> usize {
    match random.int(16) {
        0 => LAZY,
        1 => WORRIED,
        2 => PLAYFUL,
        4 => AGGRESSIVE,
        n if n < 9 => WEAK,
        n if n < 11 => BROWN,
        _ => NORMAL,
    }
}

fn gene(data: &FamilyData, key: &str) -> usize {
    let name = data.get(key).and_then(Value::as_binary);
    let id = name.and_then(|n| GENES.iter().position(|g| g.as_bytes() == n));
    id.unwrap_or(NORMAL)
}

fn gene_value(id: usize) -> Value {
    Value::Binary(GENES[id].as_bytes().to_vec())
}

/// `getVariant`: its main gene, a recessive one only with the same hidden.
fn personality(data: &FamilyData) -> usize {
    let main = gene(data, "main_gene");
    if matches!(main, BROWN | WEAK) && gene(data, "hidden_gene") != main {
        NORMAL
    } else {
        main
    }
}

/// `setAttributes`: a weak one's health and a lazy one's speed; whether it
/// changed any.
fn build(mob: &mut Mob, data: &FamilyData) -> bool {
    match personality(data) {
        WEAK => {
            spawn::set_base(mob, "minecraft:max_health", 10.0);
            let health = &mut mob.living.health;
            health.maximum = 10.0;
            health.value = health.value.min(10.0);
        }
        LAZY => spawn::set_base(mob, "minecraft:movement_speed", f(0.07)),
        _ => return false,
    }
    true
}

/// A panda's own fields of its mind.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Moods {
    /// It was fed, or bit once, while it had a target: it lets go of it.
    got_bamboo: bool,
    did_bite: bool,
    /// `rollCounter`, `rollDelta`.
    roll: i32,
    push: [f64; 2],
    /// `isScared` and `isInWater` after its last tick, which an interaction
    /// reads.
    scared: bool,
    wet: bool,
    /// The player its unhappiness turned its look goal to, not taken yet.
    stare: Option<Option<Ref>>,
}

fn moods(t: &Turn) -> Moods {
    t.mind.own.family::<Moods>().copied().unwrap_or_default()
}

fn change(t: &mut Turn, f: impl FnOnce(&mut Moods)) {
    if t.mind.own.family::<Moods>().is_none() {
        t.mind.own.family = Some(Box::new(Moods::default()));
    }
    if let Some(m) = t.mind.own.family_mut::<Moods>() {
        f(m);
    }
}

fn count(data: &FamilyData, key: &str) -> i64 {
    data.get(key).and_then(Value::as_int).unwrap_or(0)
}

fn put(t: &mut Turn, key: &str, on: bool) {
    t.mob.body.data.set(key, Value::bool(on));
}

fn put_count(t: &mut Turn, key: &str, n: i64) {
    t.mob.body.data.set(key, Value::Int(n));
}

fn flag(t: &Turn, key: &str) -> bool {
    tamable::flag(t.data(), key)
}

fn is(t: &Turn, gene: usize) -> bool {
    personality(t.data()) == gene
}

fn baby(t: &Turn) -> bool {
    age(t.data()) < 0
}

/// `isScared`: a worried one in a thunderstorm.
fn scared(level: &crate::mobs::level::Level, data: &FamilyData) -> bool {
    level.thundering && personality(data) == WORRIED
}

/// `canPerformAction`.
fn free(level: &crate::mobs::level::Level, data: &FamilyData) -> bool {
    !tamable::flag(data, "on_back")
        && count(data, "eating") == 0
        && !tamable::flag(data, "rolling")
        && !tamable::flag(data, "sitting")
        && !scared(level, data)
}

fn can_act(t: &Turn) -> bool {
    free(t.level, t.data())
}

fn held<'t>(t: &'t Turn<'_, '_>) -> Option<&'t Value> {
    t.mob.body.mob.equipment.get(Slot::Mainhand)
}

/// `tryToSit`: unless in water, it stops and sits down.
fn sit_down(t: &mut Turn) {
    if !t.in_water() {
        t.mob.body.mob.motion.forward = 0.0;
        navigation::stop(t);
        put(t, "sitting", true);
    }
}

fn edible(t: &Turn, item: i32) -> bool {
    t.level.facts.item_tag(item, EATS)
}

/// The first item within `range` it may pick up and eat.
fn meal(t: &Turn, range: f64) -> Option<Seen> {
    item_near(t, range, |i| edible(t, i.item))
}

pub struct Panda {
    type_id: u16,
    bamboo: u16,
    dandelion: i32,
}

impl Panda {
    pub fn new(facts: &MobFacts) -> Result<Panda, String> {
        Ok(Panda {
            type_id: facts
                .entities
                .id("minecraft:panda")
                .ok_or("no minecraft:panda")?,
            bamboo: facts
                .blocks
                .id("minecraft:bamboo")
                .ok_or("no minecraft:bamboo")?,
            dandelion: super::item(facts, "minecraft:golden_dandelion")
                .ok_or("no minecraft:golden_dandelion")?,
        })
    }

    /// `handleEating`: sitting with something in its hand it starts to eat
    /// sooner or later; it chews every fifth tick, and after five seconds
    /// what it ate is gone.
    fn eat(&self, t: &mut Turn) {
        let sitting = flag(t, "sitting");
        let holds = held(t).is_some();
        let mut eating = count(t.data(), "eating");
        if eating == 0 && sitting && !scared(t.level, t.data()) && holds && t.int(80) == 1 {
            eating = 1;
        } else if !holds || !sitting {
            eating = 0;
        }
        if eating > 0 {
            if eating % 5 == 0 {
                self.chew(t);
            }
            if eating > 80 && t.int(20) == 1 {
                let gone = eating > 100
                    && held(t)
                        .and_then(items::item_id)
                        .is_some_and(|id| edible(t, id));
                if gone {
                    t.mob.body.mob.equipment.set(Slot::Mainhand, None);
                    let cell = t.block();
                    t.effect(Effect::GameEvent { event: "eat", cell });
                    put(t, "sitting", false);
                }
                eating = 0;
            } else {
                eating += 1;
            }
        }
        put_count(t, "eating", eating);
    }

    // Its sound, and the draws of six crumbs (six floats each).
    fn chew(&self, t: &mut Turn) {
        let volume = f(0.5) + f(0.5) * f64::from(t.int(2));
        let (a, b) = (t.float(), t.float());
        let pitch = f(f(f(a - b) * f(0.2)) + 1.0);
        t.play("minecraft:entity.panda.eat", volume, pitch);
        if held(t).is_some() {
            for _ in 0..36 {
                t.float();
            }
        }
    }

    /// `handleRoll`: three hops ahead over 32 ticks.
    fn roll(&self, t: &mut Turn) {
        let step = moods(t).roll + 1;
        change(t, |m| m.roll = step);
        if step > ROLL {
            put(t, "rolling", false);
            return;
        }
        let [x, y, z] = t.velocity();
        let push = moods(t).push;
        t.mob.body.velocity = match step {
            1 => {
                let angle = f(t.yaw() * RADIANS);
                let speed = if baby(t) { f(0.1) } else { f(0.2) };
                let push = [
                    x + f(-fmath::sin(angle) * speed),
                    z + f(fmath::cos(angle) * speed),
                ];
                change(t, |m| m.push = push);
                [push[0], 0.27, push[1]]
            }
            7 | 15 | 23 => [0.0, if t.on_ground() { 0.27 } else { y }, 0.0],
            _ => [push[0], y, push[1]],
        };
    }

    /// `afterSneeze`: the grown pandas around it jump, and sometimes it
    /// leaves a slimeball.
    fn sneeze(&self, t: &mut Turn) {
        t.play("minecraft:entity.panda.sneeze", 1.0, 1.0);
        let b = inflate(&t.bbox(), 10.0, 10.0, 10.0);
        for other in t.mobs_in(Kinds::Types(&[self.type_id]), &b) {
            let startled = other.uuid() != t.uuid
                && other.age >= 0
                && t.sensing.mob(&other.uuid()).is_some_and(|m| {
                    !m.in_water && m.extra.data.as_ref().is_some_and(|d| free(t.level, d))
                });
            if startled {
                t.effect(Effect::Hop(other.uuid()));
            }
        }
        if !baby(t) && t.on_ground() && !t.in_water() && can_act(t) {
            jump::from_ground(t);
        }
        if t.level.rules.mob_drops {
            let velocity = launch(t);
            t.effect(Effect::Gift {
                table: "minecraft:gameplay/panda_sneeze".to_owned(),
                velocity,
            });
        }
    }

    /// `finalizeSpawn` before `AgeableMob`'s: both genes from the level's
    /// random, and what they make of it.
    pub fn vary(t: &mut Turn) {
        let main = any_gene(&mut t.level.random);
        let hidden = any_gene(&mut t.level.random);
        let body = &mut t.mob.body;
        body.data.set("main_gene", gene_value(main));
        body.data.set("hidden_gene", gene_value(hidden));
        build(&mut body.mob, &body.data);
    }
}

impl Species for Panda {
    const TYPE: &'static str = "minecraft:panda";
    const MODULE: &'static str = "Valimc.Entity.Animals.Panda";

    fn goals(&self, a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        let avoid = |select: EntityTest, distance: f64| {
            Registration::new(
                6,
                "PandaAvoidGoal",
                MOVE,
                Shy(AvoidEntity::new(select, distance, 2.0, 2.0)),
            )
        };
        Registered {
            goals: vec![
                Registration::new(0, "FloatGoal", JUMP, Float::new()),
                Registration::new(
                    2,
                    "PandaPanicGoal",
                    MOVE,
                    PandaPanic(Panic {
                        causes: "minecraft:panic_environmental_causes",
                        ..Panic::new(2.0, None)
                    }),
                ),
                Registration::new(
                    2,
                    "PandaBreedGoal",
                    MOVE | LOOK,
                    ByBamboo {
                        breed: Breed::new(1.0, None, None),
                        bamboo: self.bamboo,
                        cooldown: 0,
                    },
                ),
                Registration::new(
                    3,
                    "PandaAttackGoal",
                    MOVE | LOOK,
                    Bite(MeleeAttack::new(f(1.2), true, false)),
                ),
                Registration::new(
                    4,
                    "TemptGoal",
                    MOVE | LOOK,
                    Tempt::new(1.0, ItemTest::Food(a.type_id), false, 2.5),
                ),
                avoid(EntityTest::Players, 8.0),
                avoid(EntityTest::Monsters, 4.0),
                Registration::new(7, "PandaSitGoal", MOVE, SitToEat { cooldown: 0 }),
                Registration::new(8, "PandaLieOnBackGoal", 0, LieOnBack { cooldown: 0 }),
                Registration::new(8, "PandaSneezeGoal", 0, Sneeze),
                Registration::new(
                    9,
                    "PandaLookAtPlayerGoal",
                    LOOK,
                    Stare(LookAtPlayer::new(6.0, 0.02, false, None)),
                ),
                Registration::new(
                    10,
                    "RandomLookAroundGoal",
                    MOVE | LOOK,
                    RandomLookAround::new(),
                ),
                Registration::new(12, "PandaRollGoal", MOVE | LOOK | JUMP, Roll),
                Registration::new(13, "FollowParentGoal", 0, FollowParent::new(1.25)),
                Registration::new(
                    14,
                    "WaterAvoidingRandomStrollGoal",
                    MOVE,
                    RandomStroll::new(
                        1.0,
                        StrollOptions {
                            water_avoiding: true,
                            ..StrollOptions::default()
                        },
                    ),
                ),
            ],
            targets: vec![Registration::new(
                1,
                "PandaHurtByTargetGoal",
                TARGET,
                Grudge(HurtByTarget::new(true, vec![self.type_id], Vec::new())),
            )],
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let key = Atom::from_static;
        vec![
            (key("main_gene"), gene_value(NORMAL)),
            (key("hidden_gene"), gene_value(NORMAL)),
            (key("unhappy"), Value::Int(0)),
            (key("sneezes"), Value::Int(0)),
            (key("eating"), Value::Int(0)),
            (key("sneezing"), Value::bool(false)),
            (key("rolling"), Value::bool(false)),
            (key("sitting"), Value::bool(false)),
            (key("on_back"), Value::bool(false)),
        ]
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let bit = |key: &str, bit: i64| if tamable::flag(data, key) { bit } else { 0 };
        let flags = bit("sneezing", 2) | bit("rolling", 4) | bit("sitting", 8) | bit("on_back", 16);
        let field =
            |name: &'static str, n: i64| (Atom::from_static(name), Value::Int(n), Value::Int(0));
        vec![
            field("panda_unhappy", count(data, "unhappy")),
            field("panda_sneeze", count(data, "sneezes")),
            field("panda_eat", count(data, "eating")),
            field("panda_main_gene", gene(data, "main_gene") as i64),
            field("panda_hidden_gene", gene(data, "hidden_gene") as i64),
            field("panda_flags", flags),
        ]
    }

    /// `setGeneFromParents`: a gene of either parent each, which is the main
    /// one by chance, and one in 32 anything at all; from the child's own
    /// random but for this parent's pick. (The partner's pick is drawn from
    /// the child's random too, not its own.)
    fn offspring(
        &self,
        _a: &Animal<Self>,
        t: &mut Turn,
        partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        let mut random = LegacyRandom::new(t.next_seed());
        let first = random.boolean();
        let own = if t.boolean() {
            "main_gene"
        } else {
            "hidden_gene"
        };
        let own = gene(t.data(), own);
        let key = if random.boolean() {
            "main_gene"
        } else {
            "hidden_gene"
        };
        let other = gene(partner, key);
        genes(&mut random, if first { [own, other] } else { [other, own] })
    }

    // Its egg makes a child of it with itself: both picks are its own.
    fn egg_offspring(&self, _a: &Animal<Self>, t: &mut Turn) -> Vec<(Atom, Value)> {
        let mut random = LegacyRandom::new(t.next_seed());
        random.boolean();
        let mut pick = || {
            let key = if t.boolean() {
                "main_gene"
            } else {
                "hidden_gene"
            };
            gene(t.data(), key)
        };
        let picks = [pick(), pick()];
        genes(&mut random, picks)
    }

    fn raised(&self, body: &mut Body, _made: &[(Atom, Value)]) -> bool {
        build(&mut body.mob, &body.data)
    }

    fn finalize(&self, _a: &Animal<Self>, t: &mut Turn, reason: &Atom) {
        Panda::vary(t);
        spawn::mob(t, reason);
    }

    fn leash_allowed(&self, _body: &Body) -> bool {
        false
    }

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        if t.mind.own.family.is_some() {
            return;
        }
        t.mind.own.family = Some(Box::new(Moods::default()));
        for key in ["sneezing", "rolling", "sitting", "on_back"] {
            put(t, key, false);
        }
        for key in ["unhappy", "sneezes", "eating"] {
            put_count(t, key, 0);
        }
    }

    /// `PandaMoveControl`: it only moves while it does nothing else.
    fn move_control(&self, _a: &Animal<Self>, t: &mut Turn) {
        if !can_act(t) {
            t.mob.body.mob.motion.set = Some(MotionSet::Hold);
        }
    }

    /// `Panda.tick` after its super.
    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        if is(t, WORRIED) {
            if t.level.thundering && !t.in_water() {
                put(t, "sitting", true);
                put_count(t, "eating", 0);
            } else if count(t.data(), "eating") == 0 {
                put(t, "sitting", false);
            }
        }
        let target = t.target();
        if target.is_none() {
            change(t, |m| (m.got_bamboo, m.did_bite) = (false, false));
        }
        let unhappy = count(t.data(), "unhappy");
        if unhappy > 0 {
            if let Some(target) = target {
                t.look_at_entity(&target, 90.0, 90.0);
            }
            if unhappy == 29 || unhappy == 14 {
                t.play("minecraft:entity.panda.cant_breed", 1.0, 1.0);
            }
            put_count(t, "unhappy", unhappy - 1);
        }
        if flag(t, "sneezing") {
            let ticks = count(t.data(), "sneezes") + 1;
            put_count(t, "sneezes", ticks);
            if ticks > 20 {
                put(t, "sneezing", false);
                put_count(t, "sneezes", 0);
                self.sneeze(t);
            } else if ticks == 1 {
                t.play("minecraft:entity.panda.pre_sneeze", 1.0, 1.0);
            }
        }
        if flag(t, "rolling") {
            self.roll(t);
        } else {
            change(t, |m| m.roll = 0);
        }
        if flag(t, "sitting") {
            t.mob.body.pitch = 0.0;
        }
        self.eat(t);
        let (scared, wet) = (scared(t.level, t.data()), t.in_water());
        change(t, |m| (m.scared, m.wet) = (scared, wet));
    }

    fn hit(&self, _a: &Animal<Self>, t: &mut Turn, _target: &Seen) {
        if !is(t, AGGRESSIVE) {
            change(t, |m| m.did_bite = true);
        }
        t.play("minecraft:entity.panda.bite", 1.0, 1.0);
    }

    fn struck(&self, body: &mut Body) {
        body.data.set("sitting", Value::bool(false));
    }

    /// `alertOther`: only an aggressive one joins the fight.
    fn alerts(&self, t: &Turn, other: &Seen, _attacker: &Ref) -> bool {
        let data = t.sensing.mob(&other.uuid());
        data.and_then(|m| m.extra.data.as_ref())
            .is_some_and(|d| personality(d) == AGGRESSIVE)
    }

    fn loots(&self) -> bool {
        true
    }

    /// `pickUpItem`: what it eats, whole into its empty hand.
    fn pick_up(&self, t: &mut Turn, item: &SensedItem) -> bool {
        if held(t).is_none() && edible(t, item.item) {
            take(t, item, item.count);
        }
        true
    }

    fn step_sound(&self, _a: &Animal<Self>, t: &mut Turn) {
        t.play("minecraft:entity.panda.step", 0.15, 1.0);
    }

    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        let name = match personality(t.data()) {
            AGGRESSIVE => "minecraft:entity.panda.aggressive_ambient",
            WORRIED => "minecraft:entity.panda.worried_ambient",
            _ => "minecraft:entity.panda.ambient",
        };
        Some(t.level.facts.sounds.id(name))
    }

    /// Its food goes through its own `interact`; a dandelion only to a baby
    /// that is not scared.
    fn shares(&self, i: &Interaction) -> bool {
        let state = i.mob.body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
        let scared = state
            .and_then(|s| s.own.family::<Moods>())
            .is_some_and(|m| m.scared);
        !scared && i.request.item_id() == Some(self.dandelion)
    }

    /// `mobInteract`: whatever is used on it, one on its back gets up; food
    /// calms a fighting one, ages a baby, makes a grown one fall in love, or
    /// is taken to eat, sitting down.
    fn interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let facts = i.rules.facts;
        let body = &mut i.mob.body;
        let mut state = body.mob.ai.as_mut().and_then(|m| m.state.as_mut());
        let mood = state
            .as_ref()
            .and_then(|s| s.own.family::<Moods>())
            .copied()
            .unwrap_or_default();
        if mood.scared {
            return Outcome::Pass;
        }
        if tamable::flag(&body.data, "on_back") {
            body.data.set("on_back", Value::bool(false));
            return Outcome::Done(Done::default());
        }
        let Some(id) = i.request.item_id() else {
            return Outcome::Pass;
        };
        if !facts.animal.food(self.type_id, Some(id)) {
            return Outcome::Pass;
        }
        if let Some(s) = state.as_mut().filter(|s| s.target.is_some()) {
            if let Some(m) = s.own.family_mut::<Moods>() {
                m.got_bamboo = true;
            }
        }
        let infinite = i.request.infinite;
        let mut done = Done {
            hand: Some(a.fed(facts, id, infinite)),
            swing: true,
            ..Done::default()
        };
        if super::can_age_up(&body.data) {
            super::feed_baby(i.mob);
        } else if age(&body.data) < 0 {
            return Outcome::Pass;
        } else if age(&body.data) == 0 && super::can_fall_in_love(&body.data) {
            done.events = super::feed_love(i.mob, i.request.player);
        } else {
            if tamable::flag(&body.data, "sitting") || mood.wet {
                return Outcome::Pass;
            }
            if let Some(s) = state {
                s.navigation.path = None;
            }
            body.mob.motion.forward = 0.0;
            body.data.set("sitting", Value::bool(true));
            body.data.set("eating", Value::Int(1));
            let old = body.mob.equipment.get(Slot::Mainhand).cloned();
            let meal = items::new_stack(id, 1, None);
            body.mob.equipment.set(Slot::Mainhand, Some(meal));
            done.drops = old
                .filter(|_| !infinite)
                .map(|stack| Drop {
                    stack,
                    offset: [0.0; 3],
                    launch: Launch::Own,
                })
                .into_iter()
                .collect();
        }
        Outcome::Done(done)
    }
}

// Both genes of a child from its parents' picks, each one in 32 any other.
fn genes(random: &mut LegacyRandom, mut picks: [usize; 2]) -> Vec<(Atom, Value)> {
    for pick in &mut picks {
        if random.int(32) == 0 {
            *pick = any_gene(random);
        }
    }
    vec![
        (Atom::from_static("main_gene"), gene_value(picks[0])),
        (Atom::from_static("hidden_gene"), gene_value(picks[1])),
    ]
}

// ## Goals

// Whether a sitting or lying panda stays: ever less likely for one that is
// not lazy.
fn stays(t: &mut Turn) -> bool {
    !t.in_water()
        && (is(t, LAZY) || t.int(reduced(600) as i32) != 1)
        && t.int(reduced(2000) as i32) != 1
}

/// `PandaPanicGoal`: one that sits stops running.
#[derive(Clone, Debug, PartialEq)]
struct PandaPanic(Panic);

impl Goal for PandaPanic {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        if flag(t, "sitting") {
            navigation::stop(t);
            return false;
        }
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn panics(&self) -> bool {
        true
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.Panic"
    }
}

/// `PandaBreedGoal`: in love beside another, it breeds with bamboo within
/// seven blocks and up to two above; without, it is unhappy, at most twice a
/// minute, and stares at a player near it.
#[derive(Clone, Debug, PartialEq)]
struct ByBamboo {
    breed: Breed,
    bamboo: u16,
    cooldown: i64,
}

impl ByBamboo {
    fn bamboo_near(&self, t: &Turn) -> bool {
        let blocks = &t.level.facts.blocks;
        let [x, y, z] = t.block();
        (0..3).any(|dy| {
            (-7..=7).any(|dx| {
                (-7..=7).any(|dz| {
                    let state = t.level.block([x + dx, y + dy, z + dz]);
                    state.is_some_and(|s| blocks.block_id(s) == Some(self.bamboo))
                })
            })
        })
    }
}

impl Goal for ByBamboo {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if !self.breed.can_use(t) || count(t.data(), "unhappy") != 0 {
            return false;
        }
        if self.bamboo_near(t) {
            return true;
        }
        if self.cooldown <= t.mind.tick {
            put_count(t, "unhappy", UNHAPPY);
            self.cooldown = t.mind.tick + 600;
            let at = t.pos();
            let player = t.nearest_player(&Targeting::new(false).range(8.0), at);
            change(t, |m| m.stare = Some(player.map(|p| p.reference)));
        }
        false
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.breed.can_continue(t)
    }

    fn stop(&mut self, t: &mut Turn) {
        self.breed.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.breed.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.Breed"
    }
}

/// `PandaAttackGoal`.
#[derive(Clone, Debug, PartialEq)]
struct Bite(MeleeAttack);

impl Goal for Bite {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        can_act(t) && self.0.can_use(t)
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

    fn every_tick(&self) -> bool {
        true
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.Bite"
    }
}

/// `PandaAvoidGoal`: a worried one keeps away from players and monsters.
#[derive(Clone, Debug, PartialEq)]
struct Shy(AvoidEntity);

impl Goal for Shy {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        is(t, WORRIED) && can_act(t) && self.0.can_use(t)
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

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.Shy"
    }
}

/// `PandaSitGoal`: with bamboo in its hand it sits down to eat; with some on
/// the ground near it, it goes there first. When it gets up it drops what is
/// left and is not hungry for a while.
#[derive(Clone, Debug, PartialEq)]
struct SitToEat {
    cooldown: i64,
}

impl Goal for SitToEat {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.cooldown <= t.mind.tick
            && !baby(t)
            && !t.in_water()
            && can_act(t)
            && count(t.data(), "unhappy") == 0
            && (held(t).is_some() || meal(t, 6.0).is_some())
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        stays(t)
    }

    fn start(&mut self, t: &mut Turn) {
        if held(t).is_some() {
            sit_down(t);
        } else if let Some(meal) = meal(t, 8.0) {
            navigation::move_to_entity(t, &meal, f(1.2), 1);
        }
        self.cooldown = 0;
    }

    fn stop(&mut self, t: &mut Turn) {
        if let Some(stack) = held(t).cloned() {
            t.effect(Effect::Drop(stack));
            t.mob.body.mob.equipment.set(Slot::Mainhand, None);
            let seconds = t.int(if is(t, LAZY) { 50 } else { 150 }) + 10;
            self.cooldown = t.mind.tick + i64::from(seconds) * 20;
        }
        put(t, "sitting", false);
    }

    fn tick(&mut self, t: &mut Turn) {
        if !flag(t, "sitting") && held(t).is_some() {
            sit_down(t);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.SitToEat"
    }
}

/// `PandaLieOnBackGoal`: a lazy one lies down for a while.
#[derive(Clone, Debug, PartialEq)]
struct LieOnBack {
    cooldown: i64,
}

impl Goal for LieOnBack {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.cooldown < t.mind.tick && is(t, LAZY) && can_act(t) && t.int(reduced(400) as i32) == 1
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        stays(t)
    }

    fn start(&mut self, t: &mut Turn) {
        put(t, "on_back", true);
        self.cooldown = 0;
    }

    fn stop(&mut self, t: &mut Turn) {
        put(t, "on_back", false);
        self.cooldown = t.mind.tick + 200;
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.LieOnBack"
    }
}

/// `PandaSneezeGoal`: a baby sneezes now and then, a weak one more often.
#[derive(Clone, Debug, PartialEq)]
struct Sneeze;

impl Goal for Sneeze {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        baby(t)
            && can_act(t)
            && (is(t, WEAK) && t.int(reduced(500) as i32) == 1 || t.int(reduced(6000) as i32) == 1)
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        false
    }

    fn start(&mut self, t: &mut Turn) {
        put(t, "sneezing", true);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.Sneeze"
    }
}

/// `PandaLookAtPlayerGoal`: whom it found it keeps until it is free to look,
/// and one it could not breed before is given to it.
#[derive(Clone, Debug, PartialEq)]
struct Stare(LookAtPlayer);

impl Stare {
    fn given(&mut self, t: &mut Turn) {
        if let Some(player) = moods(t).stare {
            self.0.look_at = player;
            change(t, |m| m.stare = None);
        }
    }
}

impl Goal for Stare {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.given(t);
        if t.float() >= self.0.probability {
            return false;
        }
        if self.0.look_at.is_none() {
            let targeting = Targeting::new(false).range(self.0.distance);
            let eyes = [t.x(), t.eye_y(), t.z()];
            let player = t.nearest_player(&targeting, eyes);
            self.0.look_at = player.map(|p| p.reference);
        }
        can_act(t) && self.0.look_at.is_some()
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.given(t);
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
        "Valimc.Entity.Animals.Panda.Stare"
    }
}

/// `PandaRollGoal`: a baby or a playful one rolls down where the ground
/// ends ahead of it, else by chance.
#[derive(Clone, Debug, PartialEq)]
struct Roll;

impl Goal for Roll {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let playful = is(t, PLAYFUL);
        if !(baby(t) || playful) || !t.on_ground() || !can_act(t) {
            return false;
        }
        let angle = f(t.yaw() * RADIANS);
        let step = |v: f64| if v.abs() > 0.5 { v.signum() as i32 } else { 0 };
        let [x, y, z] = t.block();
        let ahead = [
            x + step(-fmath::sin(angle)),
            y - 1,
            z + step(fmath::cos(angle)),
        ];
        t.level.air(ahead)
            || playful && t.int(reduced(60) as i32) == 1
            || t.int(reduced(500) as i32) == 1
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        false
    }

    fn start(&mut self, t: &mut Turn) {
        put(t, "rolling", true);
    }

    fn interruptable(&self) -> bool {
        false
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.Roll"
    }
}

/// `PandaHurtByTargetGoal`: fed, or having bitten once, it lets go.
#[derive(Clone, Debug, PartialEq)]
struct Grudge(HurtByTarget);

impl Goal for Grudge {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        let m = moods(t);
        if m.got_bamboo || m.did_bite {
            t.set_target(None);
            return false;
        }
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Panda.Grudge"
    }
}
