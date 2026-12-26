//! What a horse or llama wears and carries (VMC-046c3): the armour or
//! carpet and the chest a hand puts on it, and the chest's slots, which are
//! its data (`items`, the stacks by slot). A donkey's chest has five columns
//! of three slots, a llama's as many as it is strong.

use super::super::tamable::flag;
use super::{Breed, Equine, Of, int};
use crate::mobs::ai::fmath::f;
use crate::mobs::animals::Animal;
use crate::mobs::kinds::Kind;
use crate::mobs::kinds::gear;
use crate::mobs::kinds::interact::{Done, Hand, InteractEvent, Interaction, Outcome};
use crate::mobs::living::items;
use crate::mobs::model::{FamilyData, Slot};
use crate::mobs::term::{Map, Value};

/// `getInventoryColumns`.
pub fn columns(breed: Breed, data: &FamilyData) -> i32 {
    if !flag(data, "chest") {
        0
    } else if breed.llama() {
        int(data, "strength") as i32
    } else {
        5
    }
}

/// `createInventory` of a loaded one: without a chest it carries nothing,
/// and nothing past the chest's last slot.
pub fn fit_chest(breed: Breed, data: &mut FamilyData) {
    let size = i64::from(columns(breed, data) * 3);
    let mut kept = Map::new();
    if let Some(items) = data.get("items").and_then(Value::as_map) {
        for (slot, stack) in items.iter() {
            if slot.as_int().is_some_and(|slot| (0..size).contains(&slot)) {
                kept.insert(slot.clone(), stack.clone());
            }
        }
    }
    data.set("items", Value::Map(kept));
}

/// `dropEquipment`: what is in its chest, then the chest; it has neither
/// any more. What vanishes with its bearer is gone.
pub fn spill(data: &mut FamilyData, chest: i32) -> Vec<Value> {
    if !flag(data, "chest") {
        return Vec::new();
    }
    let mut held: Vec<(i64, Value)> = Vec::new();
    if let Some(items) = data.get("items").and_then(Value::as_map) {
        held.extend(
            items
                .iter()
                .filter_map(|(slot, stack)| Some((slot.as_int()?, stack.clone()))),
        );
    }
    held.sort_by_key(|(slot, _)| *slot);
    data.set("chest", Value::bool(false));
    data.set("items", Value::Map(Map::new()));
    held.into_iter()
        .map(|(_, stack)| stack)
        .filter(|stack| items::enchantment(stack, "minecraft:vanishing_curse").is_none())
        .chain([items::new_stack(chest, 1, None)])
        .collect()
}

impl<B: Of> Equine<B> {
    /// `equipChest` where it has none.
    pub(super) fn chest_on(&self, i: &mut Interaction) -> Option<Outcome> {
        let data = &mut i.mob.body.data;
        if !B::BREED.chested() || flag(data, "chest") {
            return None;
        }
        data.set("chest", Value::bool(true));
        data.set("items", Value::Map(Map::new()));
        let pitch = f(i.spread(0.2) + 1.0);
        Some(Outcome::Done(Done {
            hand: Some(Hand::Use(1)),
            events: vec![InteractEvent::Sound {
                sound: i.sound(&B::BREED.sound("chest", false)),
                source: "neutral",
                volume: 1.0,
                pitch,
            }],
            ..Done::default()
        }))
    }

    /// The held saddle, armour or carpet goes on it where it fits.
    pub(super) fn dressed(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        match gear::use_on(i, a) {
            Outcome::Pass => {}
            done => return done,
        }
        let body = &i.mob.body;
        let armour = i.request.item.as_ref().is_some_and(|item| {
            body.mob.equipment.get(Slot::Body).is_none()
                && gear::fits(i.rules.facts, a as &dyn Kind, body, item, Slot::Body)
        });
        if armour {
            gear::put_on(i, a, Slot::Body)
        } else {
            Outcome::Pass
        }
    }
}
