//! Its foals and the attributes it is born with: what `finalizeSpawn` draws
//! from the level's random and what a foal takes after its parents, from its
//! mother's.

use super::{
    base, fresh, int, other, set_health, Bases, Breed, Equine, Of, HEALTH, JUMP_STRENGTH, SPEED,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::animals;
use crate::mobs::facts::MobFacts;
use crate::mobs::model::{Body, Slot};
use crate::mobs::random::LegacyRandom;
use crate::mobs::term::{Atom, Value};

/// Coats and markings, a llama's coats.
const COATS: i32 = 7;
const MARKINGS: i32 = 5;
const LLAMA_COATS: i32 = 4;

/// `generateMaxHealth(i -> 0)` and `(i -> i - 1)`, and the like for a jump's
/// strength and a speed: what a foal's stay within.
fn bounds() -> [(&'static str, f64, f64); 3] {
    [
        (HEALTH, 15.0, 30.0),
        (JUMP_STRENGTH, f(jump(|| 0.0)), f(jump(|| 1.0))),
        (SPEED, f(speed(|| 0.0)), f(speed(|| 1.0))),
    ]
}

/// `generateJumpStrength`.
fn jump(mut draw: impl FnMut() -> f64) -> f64 {
    f(0.4) + draw() * 0.2 + draw() * 0.2 + draw() * 0.2
}

/// `generateSpeed`.
fn speed(mut draw: impl FnMut() -> f64) -> f64 {
    (f(0.45) + draw() * 0.3 + draw() * 0.3 + draw() * 0.3) * 0.25
}

/// `generateMaxHealth`.
fn health(random: &mut LegacyRandom) -> f64 {
    let a = random.int(8);
    let b = random.int(9);
    f64::from(15 + a + b)
}

/// `createOffspringAttribute`: about the parents' average, by how far apart
/// they are and a margin, mirrored at the bounds.
pub fn inherited(a: f64, b: f64, min: f64, max: f64, random: &mut LegacyRandom) -> f64 {
    let (a, b) = (a.clamp(min, max), b.clamp(min, max));
    let margin = 0.15 * (max - min);
    let range = (a - b).abs() + margin * 2.0;
    let average = (a + b) / 2.0;
    let quality = (random.double() + random.double() + random.double()) / 3.0 - 0.5;
    let value = average + range * quality;
    if value > max {
        max - (value - max)
    } else if value < min {
        min + (min - value)
    } else {
        value
    }
}

/// What a herd that spawns together shares (`AgeableMobGroupData`): its size
/// so far and its coat.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Herd {
    size: i32,
    coat: Option<i64>,
}

/// `finalizeSpawn` of a `breed` in a herd.
pub fn finalize(breed: Breed, t: &mut Turn, reason: &Atom, herd: &mut Herd) {
    // A zombie horse that spawns by itself comes with a horseman.
    if breed == Breed::Zombie && reason.as_str() == "natural" {
        if let Some(mut rider) = spawn::rider(t, "minecraft:zombie", reason, |_| {}) {
            if let Some(spear) = animals::item(t.level.facts, "minecraft:iron_spear") {
                let spear = crate::mobs::monsters::stack(spear);
                rider.body.mob.equipment.set(Slot::Mainhand, Some(spear));
            }
            t.effect(Effect::SpawnBody(Box::new(rider)));
        }
    }
    if breed.camel() {
        super::camel::spawned(t);
    }
    if breed == Breed::TraderLlama && reason.as_str() == "event" {
        t.mob.body.data.set_age(0);
    }
    if breed.llama() {
        let most = if spawn::level_float(t) < f(0.04) {
            5
        } else {
            3
        };
        let strength = i64::from(1 + spawn::level_int(t, most));
        t.mob.body.data.set("strength", Value::Int(strength));
        let coat = shared(t, herd, LLAMA_COATS);
        t.mob.body.data.set("variant", Value::Int(coat));
    }
    if breed == Breed::Horse {
        let coat = shared(t, herd, COATS);
        let markings = i64::from(spawn::level_int(t, MARKINGS));
        let variant = coat | markings << 8;
        t.mob.body.data.set("variant", Value::Int(variant));
    }
    draw_attributes(breed, t);
    // `AgeableMobGroupData`: a coat's herd has its own chance of foals.
    let chance = if herd.coat.is_some() {
        f64::from(t.level.facts.animal.group_baby_chance)
    } else {
        f(0.2)
    };
    if herd.size > 0 && spawn::level_float(t) <= chance {
        t.mob.body.data.set_age(-24_000);
    }
    herd.size += 1;
    spawn::mob(t, reason);
}

/// `randomizeAttributes`.
fn draw_attributes(breed: Breed, t: &mut Turn) {
    let random = &mut t.level.random;
    let body = &mut t.mob.body;
    match breed {
        Breed::Horse => {
            set_health(body, health(random));
            spawn::set_base(&mut body.mob, SPEED, speed(|| random.double()));
            spawn::set_base(&mut body.mob, JUMP_STRENGTH, jump(|| random.double()));
        }
        Breed::Skeleton => {
            spawn::set_base(&mut body.mob, JUMP_STRENGTH, jump(|| random.double()));
        }
        Breed::Zombie => {
            let mut sum = |from: f64, by: f64| {
                from + random.double() * by + random.double() * by + random.double() * by
            };
            let jump = sum(0.5, 0.06666666666666667);
            let speed = sum(9.0, 1.0) / f(42.16);
            spawn::set_base(&mut body.mob, JUMP_STRENGTH, jump);
            spawn::set_base(&mut body.mob, SPEED, speed);
        }
        Breed::Camel | Breed::CamelHusk => {}
        _ => set_health(body, health(random)),
    }
}

impl<B: Of> Equine<B> {
    /// `getBreedOffspring` with `partner` (itself for a spawn egg): a horse
    /// and a donkey have a mule. The undead's and a mule's, which only eggs
    /// make, take after nobody.
    pub(super) fn foal(&self, t: &mut Turn, partner: Option<&Seen>) -> Option<Body> {
        let with = partner.and_then(|p| p.type_id).unwrap_or(self.type_id);
        let kind = match B::BREED {
            Breed::Horse if with == self.donkey => self.mule,
            Breed::Donkey if with == self.horse => self.mule,
            _ => self.type_id,
        };
        let mut body = fresh(t, kind)?;
        let theirs = match partner {
            Some(p) => t.sensing.mob(&p.uuid())?.extra.data.clone()?,
            None => t.data().clone(),
        };
        let coat = |t: &Turn| (int(t.data(), "variant"), int(&theirs, "variant"));
        if B::BREED == Breed::Horse && kind == self.horse {
            let (a, b) = coat(t);
            let skin = t.int(9);
            let skin = match skin {
                0..=3 => a & 0xFF,
                4..=7 => b & 0xFF,
                _ => i64::from(t.int(COATS)),
            };
            let markings = match t.int(5) {
                0..=1 => a >> 8 & 0xFF,
                2..=3 => b >> 8 & 0xFF,
                _ => i64::from(t.int(MARKINGS)),
            };
            body.data.set("variant", Value::Int(skin | markings << 8));
        }
        let takes_after = !matches!(B::BREED, Breed::Mule | Breed::Skeleton | Breed::Zombie);
        if takes_after && !B::BREED.camel() {
            let bases = match partner {
                Some(p) => other(t, &p.uuid())?.bases,
                None => self.bases(t.level.facts, &t.mob.body),
            };
            self.take_after(t, &bases, &mut body);
        }
        if B::BREED.llama() {
            let strongest = int(t.data(), "strength").max(int(&theirs, "strength"));
            let mut strength = t.int(strongest.max(1) as i32) + 1;
            if t.float() < f(0.03) {
                strength += 1;
            }
            body.data
                .set("strength", Value::Int(i64::from(strength.clamp(1, 5))));
            let (a, b) = coat(t);
            let coat = if t.boolean() { a } else { b };
            body.data.set("variant", Value::Int(coat));
        }
        body.mob.persistent |= B::BREED == Breed::TraderLlama;
        body.data.set_age(-24_000);
        Some(body)
    }

    pub(super) fn bases(&self, facts: &MobFacts, body: &Body) -> Bases {
        let of = |name| base(facts, self.type_id, body, name);
        Bases {
            health: of(HEALTH),
            jump: of(JUMP_STRENGTH),
            speed: of(SPEED),
        }
    }

    /// `setOffspringAttributes`.
    fn take_after(&self, t: &mut Turn, theirs: &Bases, body: &mut Body) {
        let mine = self.bases(t.level.facts, &t.mob.body);
        let [health, jump, speed] = bounds();
        let mut take =
            |(_, min, max): (&str, f64, f64), a, b| inherited(a, b, min, max, &mut t.random);
        let value = take(health, mine.health, theirs.health);
        let strength = take(jump, mine.jump, theirs.jump);
        let pace = take(speed, mine.speed, theirs.speed);
        set_health(body, value);
        spawn::set_base(&mut body.mob, JUMP_STRENGTH, strength);
        spawn::set_base(&mut body.mob, SPEED, pace);
    }
}

// Its herd's coat, drawn by the first.
fn shared(t: &mut Turn, herd: &mut Herd, coats: i32) -> i64 {
    match herd.coat {
        Some(coat) => coat,
        None => {
            let coat = i64::from(spawn::level_int(t, coats));
            herd.coat = Some(coat);
            coat
        }
    }
}
