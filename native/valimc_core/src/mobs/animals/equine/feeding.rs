//! What a player's hand does to a horse, donkey, mule or llama
//! (`mobInteract`), its gear aside (`gear`): its food heals it, ages a foal,
//! betters an untamed one's temper and, tamed, makes it fall in love;
//! anything else held to an untamed one makes it mad.

use super::{int, modify_temper, rear, Breed, Equine, Of};
use crate::mobs::ai::fmath::f;
use crate::mobs::animals::{self, age, age_up, can_fall_in_love, tamable, Animal};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Done, Hand, InteractEvent, Interaction, Outcome};
use crate::mobs::model::{Body, FamilyData, LeashHolder};
use crate::mobs::term::Value;

/// What one item does (`handleEating`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Food {
    heal: f64,
    /// Seconds a foal grows older.
    age: i64,
    temper: i64,
    love: bool,
}

/// The items `handleEating` names, by breed.
pub fn foods(facts: &MobFacts, breed: Breed) -> Result<Vec<(i32, Food)>, String> {
    let food = |name: &str, heal, age, temper, love| {
        let id = animals::item(facts, name).ok_or_else(|| format!("no {name}"))?;
        Ok((
            id,
            Food {
                heal,
                age,
                temper,
                love,
            },
        ))
    };
    if breed.camel() {
        // What it eats all does the same (`camel`).
        return Ok(Vec::new());
    }
    if breed.llama() {
        return vec![
            food("minecraft:wheat", 2.0, 10, 3, false),
            food("minecraft:hay_block", 10.0, 90, 6, true),
        ]
        .into_iter()
        .collect();
    }
    vec![
        food("minecraft:wheat", 2.0, 20, 3, false),
        food("minecraft:sugar", 1.0, 30, 3, false),
        food("minecraft:hay_block", 20.0, 180, 0, false),
        food("minecraft:apple", 3.0, 60, 3, false),
        food("minecraft:red_mushroom", 3.0, 0, 3, false),
        food("minecraft:carrot", 3.0, 60, 3, false),
        food("minecraft:golden_carrot", 4.0, 60, 5, true),
        food("minecraft:golden_apple", 10.0, 240, 10, true),
        food("minecraft:enchanted_golden_apple", 10.0, 240, 10, true),
    ]
    .into_iter()
    .collect()
}

/// `heal` up to `max`.
pub fn heal(max: f64, body: &mut Body, amount: f64) {
    let health = &mut body.mob.living.health.value;
    if *health > 0.0 {
        *health = (*health + amount).min(max);
    }
}

fn foal(data: &FamilyData) -> bool {
    age(data) < 0
}

/// `InteractionResult.SUCCESS`: the client swings by itself.
pub(super) fn success(events: Vec<InteractEvent>) -> Outcome {
    Outcome::Done(Done {
        hand: Some(Hand::Keep),
        events,
        ..Done::default()
    })
}

impl<B: Of> Equine<B> {
    /// A player's hand on it: `mobInteract`, then what the held item does by
    /// itself (`Player.interactOn`: a saddle goes on a ridden one too).
    pub(super) fn handled(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let touched = if B::BREED.camel() {
            self.camel_touched(a, i)
        } else {
            self.touched(a, i)
        };
        match touched {
            Outcome::Pass => crate::mobs::kinds::gear::use_on(i, a),
            done => done,
        }
    }

    fn touched(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let data = &i.mob.body.data;
        let tame = tamable::tame(data);
        if B::BREED == Breed::Skeleton && !tame {
            return Outcome::Pass;
        }
        let baby = foal(data);
        let ridden = i.mob.body.mob.riding.is_vehicle();
        let opens = !baby && tame && i.request.sneaking;
        let item = i.request.item_id();
        // The undead do not let a golden dandelion by.
        let dandelion = baby && item == Some(self.dandelion) && B::BREED != Breed::Zombie;
        if B::BREED != Breed::Skeleton && !ridden && !opens && !dandelion {
            if let Some(id) = item {
                if i.rules.facts.animal.food(self.type_id, Some(id)) {
                    return self.fed(i, id);
                }
                if !tame {
                    return success(self.make_mad(i));
                }
                if id == self.chest {
                    if let Some(done) = self.chest_on(i) {
                        return done;
                    }
                }
            }
        }
        if ridden || baby {
            return a.shared_interact(i);
        }
        if opens {
            return Outcome::Done(Done {
                hand: Some(Hand::Keep),
                open: true,
                ..Done::default()
            });
        }
        match self.dressed(a, i) {
            Outcome::Pass => {}
            done => return done,
        }
        // `doPlayerRide`.
        let data = &mut i.mob.body.data;
        data.set("eating", Value::bool(false));
        data.set("standing", Value::bool(false));
        super::change(&mut i.mob.body, |own| own.stand = 0);
        // `TraderLlama.doPlayerRide`: not one its trader leads.
        let leash = i.mob.body.mob.leash.as_ref();
        let led = leash.is_some_and(|l| matches!(l.holder, LeashHolder::Mob(_)));
        Outcome::Done(Done {
            hand: Some(Hand::Keep),
            // Nor does who sneaks get on (`Entity.canRide`).
            ride: !led && !i.request.sneaking,
            ..Done::default()
        })
    }

    /// `makeMad`.
    fn make_mad(&self, i: &mut Interaction) -> Vec<InteractEvent> {
        if tamable::flag(&i.mob.body.data, "standing") {
            return Vec::new();
        }
        rear(B::BREED, &mut i.mob.body);
        if B::BREED == Breed::Skeleton {
            return Vec::new();
        }
        let baby = foal(&i.mob.body.data);
        let pitch = f64::from(i.random().voice_pitch(if baby { 1.5 } else { 1.0 }));
        vec![InteractEvent::Sound {
            sound: i.sound(&B::BREED.sound("angry", baby)),
            source: "neutral",
            volume: f(0.8),
            pitch,
        }]
    }

    /// `fedFood`: the item is used up if it did anything.
    fn fed(&self, i: &mut Interaction, id: i32) -> Outcome {
        let Some(&(_, food)) = self.foods.iter().find(|(item, _)| *item == id) else {
            return Outcome::Pass;
        };
        let data = &i.mob.body.data;
        let tame = tamable::tame(data);
        let mut used = false;
        let mut events = Vec::new();
        if food.love && tame && age(data) == 0 && can_fall_in_love(data) {
            used = true;
            events = animals::feed_love(i.mob, i.request.player);
        }
        let max = tamable::max_health(i.rules, self.type_id, &i.mob.body);
        if i.mob.body.mob.living.health.value < max {
            heal(max, &mut i.mob.body, food.heal);
            used = true;
        }
        let data = &i.mob.body.data;
        if foal(data) && food.age > 0 && !data.age_locked().unwrap_or(false) {
            // Where its happy particle is.
            for _ in 0..3 {
                i.random().double();
            }
            age_up(&mut i.mob.body.data, food.age, false, 0);
            used = true;
        }
        let data = &mut i.mob.body.data;
        let calm = int(data, "temper") >= i64::from(B::BREED.max_temper());
        if food.temper > 0 && (used || !tame) && !calm {
            modify_temper(B::BREED, data, food.temper);
            used = true;
        }
        if !used {
            return Outcome::Pass;
        }
        if !B::BREED.llama() {
            i.mob.body.data.set("mouth", Value::bool(true));
            super::change(&mut i.mob.body, |own| own.mouth = 1);
        }
        if B::BREED != Breed::Skeleton {
            let name = B::BREED.sound("eat", foal(&i.mob.body.data));
            let pitch = f(1.0 + i.spread(0.2));
            events.push(InteractEvent::Sound {
                sound: i.sound(&name),
                source: "neutral",
                volume: 1.0,
                pitch,
            });
        }
        Outcome::Done(Done {
            hand: Some(Hand::Use(1)),
            swing: true,
            events,
            ..Done::default()
        })
    }
}
