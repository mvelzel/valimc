//! A parrot (vanilla's `Parrot` and `ShoulderRidingEntity`, VMC-043h). It
//! flies: its own move control and navigation, wandering to trees and just
//! above the ground, following other mobs. Seeds tame it one time in ten;
//! a cookie kills it. Tame, it follows its owner, sits when told, and now
//! and then lands on the owner's shoulder, which takes it out of the world
//! (`Effect::Perch`). It imitates the monsters around it. It has no babies.
//!
//! Dancing to a jukebox is the client's own.
//!
//! Its wings and how long it may not sit on a shoulder yet are its mind's
//! (`Wings`); vanilla saves neither.

use super::tamable::{self, done, FollowOwner, SitWhenOrdered};
use super::{Animal, Species};
use crate::mobs::ai::control::flying;
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE};
use crate::mobs::ai::goals::panic;
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::{Float, FollowMob, LookAtPlayer, Panic, RandomStroll};
use crate::mobs::ai::hooks::Tag;
use crate::mobs::ai::navigation::NavKind;
use crate::mobs::ai::spawn::level_int;
use crate::mobs::ai::turn::{Eyes, Kinds, Turn};
use crate::mobs::ai::{random_pos, Extra};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Hand, InteractEvent, Interaction, Outcome};
use crate::mobs::kinds::{KindMotion, NavSpec, Registered, Registration};
use crate::mobs::level::{Difficulty, Level};
use crate::mobs::model::{Body, FamilyData, Rung, TravelKind};
use crate::mobs::sensing::{Entity, Kind, Uuid};
use crate::mobs::term::{Atom, Value};

const VARIANTS: i32 = 5;
/// `ParrotWanderGoal.getPosition`.
const WANDER: Tag = 1;
/// `RIDE_COOLDOWN`.
const COOLDOWN: i32 = 100;
/// The poison of a cookie: how long.
const POISON: i32 = 900;

pub struct Parrot {
    /// Each mob type it imitates and the sound it makes of it.
    sounds: Vec<(u16, i32)>,
    imitated: Vec<u16>,
    ambient: i32,
    eat: i32,
    poison: i32,
}

/// Its wings (`flapping`, `flapSpeed`, `flyDist`, `nextFlap`) and
/// `rideCooldownCounter`.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Wings {
    waited: i32,
    speed: f64,
    flown: f64,
    next: f64,
}

impl Default for Wings {
    fn default() -> Wings {
        Wings {
            waited: 0,
            speed: 0.0,
            flown: 0.0,
            next: 1.0,
        }
    }
}

fn wings<'a>(t: &'a mut Turn) -> &'a mut Wings {
    if t.mind.own.family::<Wings>().is_none() {
        t.mind.own.family = Some(Box::new(Wings::default()));
    }
    t.mind.own.family_mut().expect("a parrot's wings")
}

impl Parrot {
    pub fn new(facts: &MobFacts) -> Result<Parrot, String> {
        let sound = |n: &str| facts.sounds.id(n).ok_or_else(|| format!("no sound {n}"));
        let sounds = facts
            .animal
            .parrot_sounds
            .iter()
            .map(|(ty, name)| Ok((*ty, sound(name)?)))
            .collect::<Result<Vec<_>, String>>()?;
        Ok(Parrot {
            imitated: sounds.iter().map(|(ty, _)| *ty).collect(),
            sounds,
            ambient: sound("minecraft:entity.parrot.ambient")?,
            eat: sound("minecraft:entity.parrot.eat")?,
            poison: facts.effects.id("minecraft:poison").ok_or("no poison")? as i32,
        })
    }

    fn sound_of(&self, ty: u16) -> i32 {
        self.sounds
            .iter()
            .find(|(t, _)| *t == ty)
            .map_or(self.ambient, |(_, sound)| *sound)
    }

    /// `imitateNearbyMobs`, every draw the level's.
    fn imitate(&self, t: &mut Turn) {
        if level_int(t, 2) != 0 {
            return;
        }
        let near = t.bbox().inflate(20.0);
        let mobs = t.mobs_in(Kinds::Types(&self.imitated), &near);
        if mobs.is_empty() {
            return;
        }
        let picked = mobs[level_int(t, mobs.len() as i32) as usize];
        let ty = t.sensing.mob(&picked.uuid()).map_or(0, |m| m.type_id);
        let pitch = t.level.random.voice_pitch(1.0) as f64;
        t.sound_id(self.sound_of(ty), f(0.7), pitch);
    }

    /// `getTreePos`: the first place on leaves or a log with room above it.
    fn tree(&self, t: &Turn) -> Option<[f64; 3]> {
        let facts = t.level.facts;
        let own = t.block();
        let low = [t.x() - 3.0, t.y() - 6.0, t.z() - 3.0].map(fmath::floor);
        let high = [t.x() + 3.0, t.y() + 6.0, t.z() + 3.0].map(fmath::floor);
        for z in low[2]..=high[2] {
            for y in low[1]..=high[1] {
                for x in low[0]..=high[0] {
                    let sits = [x, y, z] != own
                        && t.level.air([x, y, z])
                        && t.level.air([x, y + 1, z])
                        && t.level
                            .block([x, y - 1, z])
                            .and_then(|s| facts.blocks.block_id(s))
                            .is_some_and(|id| {
                                facts.block_tag(id, "minecraft:leaves")
                                    || facts.block_tag(id, "minecraft:logs")
                            });
                    if sits {
                        return Some([x as f64 + 0.5, y as f64, z as f64 + 0.5]);
                    }
                }
            }
        }
        None
    }
}

/// `Parrot.finalizeSpawn`'s own part: any variant, from the level's random.
pub fn vary(t: &mut Turn) {
    let variant = level_int(t, VARIANTS);
    t.mob
        .body
        .data
        .set("variant", Value::Int(i64::from(variant)));
}

impl Species for Parrot {
    const TYPE: &'static str = "minecraft:parrot";
    const MODULE: &'static str = "Valimc.Entity.Animals.Parrot";

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        Registered {
            goals: vec![
                Registration::new(
                    0,
                    "TamableAnimalPanicGoal",
                    MOVE,
                    Panic::tamable(1.25, panic::CAUSES),
                ),
                Registration::new(0, "FloatGoal", JUMP, Float::new()),
                Registration::new(
                    1,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(8.0, 0.02, false, None),
                ),
                Registration::new(2, "SitWhenOrderedToGoal", MOVE | JUMP, SitWhenOrdered),
                Registration::new(
                    2,
                    "FollowOwnerGoal",
                    MOVE | LOOK,
                    FollowOwner::new(1.0, 5.0, 1.0),
                ),
                Registration::new(
                    2,
                    "ParrotWanderGoal",
                    MOVE,
                    RandomStroll::new(
                        1.0,
                        StrollOptions {
                            position: Some(WANDER),
                            ..StrollOptions::default()
                        },
                    ),
                ),
                Registration::new(3, "LandOnOwnersShoulderGoal", 0, LandOnShoulder),
                Registration::new(
                    3,
                    "FollowMobGoal",
                    MOVE | LOOK,
                    FollowMob::new(1.0, 3.0, 7.0),
                ),
            ],
            targets: Vec::new(),
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let mut data = tamable::defaults();
        data.push((Atom::from_static("variant"), Value::Int(0)));
        data
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let mut out = tamable::fields(data);
        out.push((
            Atom::from_static("parrot_variant"),
            data.get("variant").cloned().unwrap_or(Value::Int(0)),
            Value::Int(0),
        ));
        out
    }

    fn offspring(
        &self,
        _a: &Animal<Self>,
        _t: &mut Turn,
        _partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        Vec::new()
    }

    fn young(&self) -> bool {
        false
    }

    fn spawn_part(&self, _a: &Animal<Self>, t: &mut Turn, _reason: &Atom) {
        vary(t);
    }

    fn navigation(&self) -> NavSpec {
        NavSpec {
            kind: NavKind::Fly,
            can_float: true,
            ..NavSpec::default()
        }
    }

    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            travel: (TravelKind::Flyer, false),
            pushes_players: false,
            ..KindMotion::default()
        }
    }

    fn move_control(&self, _a: &Animal<Self>, t: &mut Turn) {
        flying::tick(t, 10.0);
    }

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        wings(t).waited += 1;
    }

    fn before_ai(&self, _a: &Animal<Self>, t: &mut Turn) {
        if level_int(t, 400) == 0 {
            self.imitate(t);
        }
    }

    /// `onFlap`: over air, once it flew past its next flap.
    fn flown(&self, _a: &Animal<Self>, t: &mut Turn, (distance, over_air): (f64, bool)) {
        let w = wings(t);
        w.flown = f(w.flown + distance);
        if over_air && w.flown > w.next {
            w.next = f(w.flown + f(w.speed / 2.0));
            t.play("minecraft:entity.parrot.fly", 0.15, 1.0);
        }
    }

    /// `calculateFlapping`: its wings beat in the air, and slow its fall.
    fn settle(&self, _a: &Animal<Self>, t: &mut Turn) {
        let airborne = !t.on_ground();
        let beats = airborne && t.mob.body.mob.riding.vehicle_id.is_none();
        let change = f(if beats { 4.0 } else { -1.0 } * f(0.3));
        let w = wings(t);
        w.speed = fmath::clamp(f(w.speed + change), 0.0, 1.0);
        let v = &mut t.mob.body.velocity;
        if airborne && v[1] < 0.0 {
            v[1] *= 0.6;
        }
    }

    fn step_sound(&self, _a: &Animal<Self>, t: &mut Turn) {
        t.play("minecraft:entity.parrot.step", 0.15, 1.0);
    }

    /// `getAmbient`: now and then any mob's it knows, drawn from the
    /// level's random (which of them, vanilla leaves to its map's order).
    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        let sound = if t.level.difficulty != Difficulty::Peaceful && level_int(t, 1000) == 0 {
            self.sounds[level_int(t, self.sounds.len() as i32) as usize].1
        } else {
            self.ambient
        };
        Some(Some(sound))
    }

    fn position(&self, _a: &Animal<Self>, t: &mut Turn, _tag: Tag) -> Option<[f64; 3]> {
        let mut found = if t.in_water() {
            random_pos::land(t, 15, 15)
        } else {
            None
        };
        if t.float() >= f(0.001) {
            found = self.tree(t);
        }
        found.or_else(|| {
            let view = fmath::view_vector(t.pitch(), t.head());
            let ahead = [view[0], view[2]];
            random_pos::hover(t, 8, 7, ahead, [1, 3])
                .or_else(|| random_pos::air_and_water(t, 8, 4, -2, ahead))
        })
    }

    fn interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let facts = i.rules.facts;
        let item = i.request.item_id();
        let is = |tag: &str| item.is_some_and(|id| facts.item_tag(id, tag));
        let player = i.request.player;
        let data = &i.mob.body.data;
        if !tamable::tame(data) && is("minecraft:parrot_food") {
            let hand = a.fed(facts, item.unwrap_or(0), i.request.infinite);
            let pitch = f(1.0 + i.spread(0.2));
            let mut events = vec![InteractEvent::Sound {
                sound: self.eat,
                source: "neutral",
                volume: 1.0,
                pitch,
            }];
            let won = i.random().int(10) == 0;
            if let (true, Some(owner)) = (won, player) {
                tamable::tamed(&mut i.mob.body.data, owner);
            }
            events.push(InteractEvent::Entity(if won { 7 } else { 6 }));
            return done(hand, events);
        }
        if is("minecraft:parrot_poisonous_food") {
            let hand = a.fed(facts, item.unwrap_or(0), i.request.infinite);
            let rung = Rung {
                ticks: POISON,
                amplifier: 0,
                ambient: false,
                particles: true,
                icon: true,
            };
            let mob = &mut i.mob.body.mob;
            crate::mobs::living::mob::add_effect(facts, a.type_id, mob, self.poison, rung);
            return done(hand, vec![InteractEvent::Slain]);
        }
        if i.mob.body.on_ground && tamable::tame(data) && tamable::owned_by(data, player) {
            let sit = !tamable::ordered(data);
            tamable::order(&mut i.mob.body.data, sit);
            return done(Hand::Keep, Vec::new());
        }
        Outcome::Pass
    }

    fn struck(&self, body: &mut Body) {
        tamable::order(&mut body.data, false);
    }

    fn ally(&self, level: &Level, eyes: &Eyes, target: &Uuid) -> bool {
        tamable::ally(level, eyes.data, target)
    }

    /// `canAttack`: never its owner.
    fn can_attack(&self, eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        !(target.kind() == Kind::Player && tamable::owner(eyes.data) == Some(target.uuid()))
    }
}

/// `LandOnOwnersShoulderGoal`: a tame parrot not told to sit, more than five
/// seconds in the world, that touches its owner sits down on a free
/// shoulder. Its section hands it over (`Effect::Perch`); while the owner
/// has not taken it, it is where it was.
#[derive(Clone, Debug, PartialEq)]
struct LandOnShoulder;

impl Goal for LandOnShoulder {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if !tamable::tame(t.data()) || tamable::ordered(t.data()) || wings(t).waited <= COOLDOWN {
            return false;
        }
        tamable::perch(t).is_some_and(|p| p.open)
    }

    fn tick(&mut self, t: &mut Turn) {
        if tamable::sitting(t.data()) || t.mob.body.mob.leash.is_some() {
            return;
        }
        let Some(owner) = tamable::owner(t.data()) else {
            return;
        };
        let touches = tamable::perch(t).is_some_and(|p| p.free)
            && t.sensing
                .players
                .iter()
                .find(|p| p.uuid == owner)
                .is_some_and(|p| crate::mobs::sensing::intersects(&t.bbox(), &p.bbox()));
        if touches {
            t.effect(Effect::Perch(owner));
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Parrot.LandOnShoulder"
    }
}
