//! What a player puts on a mob and takes off it (`Equippable`, VMC-046c3):
//! a saddle, horse armour, a llama's carpet. Where an item goes, who may
//! wear it, its sounds and how it comes on and off are the items' facts;
//! which slots a mob uses is its kind's (`Kind::uses_slot`).

use super::Kind;
use super::interact::{Done, Drop, Hand, InteractEvent, Interaction, Launch, Outcome};
use crate::mobs::combat::{Event, Rules, SoundRef};
use crate::mobs::facts::{Equippable, MobFacts, Slot as FactSlot};
use crate::mobs::living::{items, mob as living_mob};
use crate::mobs::model::{Body, Slot};
use crate::mobs::riding;
use crate::mobs::term::Value;

/// A mount's menu (`HorseInventoryMenu`): whether its owner's hand opens it
/// (`isTamed`), and its chest's columns of three slots, 0 without one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Mount {
    pub tame: bool,
    pub columns: i32,
}

pub fn slot_of(slot: FactSlot) -> Slot {
    match slot {
        FactSlot::MainHand => Slot::Mainhand,
        FactSlot::OffHand => Slot::Offhand,
        FactSlot::Feet => Slot::Feet,
        FactSlot::Legs => Slot::Legs,
        FactSlot::Chest => Slot::Chest,
        FactSlot::Head => Slot::Head,
        FactSlot::Body => Slot::Body,
        FactSlot::Saddle => Slot::Saddle,
    }
}

fn worn<'f>(facts: &'f MobFacts, stack: &Value) -> Option<&'f Equippable> {
    if items::removed(stack, "minecraft:equippable") {
        return None;
    }
    facts.hostile.equippable.get(&items::item_id(stack)?)
}

/// `isEquippableInSlot` for a slot something is made for.
pub fn fits(facts: &MobFacts, kind: &dyn Kind, body: &Body, stack: &Value, slot: Slot) -> bool {
    let Some(item) = worn(facts, stack) else {
        return false;
    };
    slot_of(item.slot) == slot
        && kind.uses_slot(body, slot)
        && item.types.as_ref().is_none_or(|types| {
            facts
                .entities
                .id(&body.entity_type)
                .is_some_and(|id| types.contains(&id))
        })
}

/// `onEquipItem`: the sound of `stack` put in `slot` of a body of `kind`,
/// where it belongs there.
fn equip_sound<'f>(
    facts: &'f MobFacts,
    kind: Option<&dyn Kind>,
    body: &Body,
    slot: Slot,
    stack: &Value,
) -> Option<&'f str> {
    let item = worn(facts, stack).filter(|item| slot_of(item.slot) == slot)?;
    // `Saddleable`: a mob has its own for the sound a saddle comes with.
    let own = kind
        .filter(|_| slot != Slot::Saddle || item.sound == SADDLED)
        .and_then(|kind| kind.equip_sound(body, slot));
    Some(own.unwrap_or(item.sound.as_str()))
}

/// `Saddleable.DEFAULT_EQUIP_SOUND`.
const SADDLED: &str = "minecraft:entity.horse.saddle";

/// That sound as the mob's own.
pub fn equip_event(
    rules: &Rules,
    kind: Option<&dyn Kind>,
    body: &Body,
    slot: Slot,
    stack: &Value,
) -> Option<Event> {
    let id = rules.facts.entities.id(&body.entity_type)?;
    let sound = equip_sound(rules.facts, kind, body, slot, stack)?;
    Some(Event::Sound {
        sound: SoundRef::Name(sound.to_owned()),
        source: rules.facts.combat.mob_sounds(id).source,
        volume: 1.0,
        pitch: 1.0,
    })
}

/// One of the held item goes in `slot` and drops as it is when the mob dies
/// (`setItemSlotAndDropWhenKilled`).
pub fn put_on(i: &mut Interaction, kind: &dyn Kind, slot: Slot) -> Outcome {
    let Some(stack) = i.request.item.as_ref().map(|s| items::with_count(s, 1)) else {
        return Outcome::Pass;
    };
    let body = &i.mob.body;
    let sound = equip_sound(i.rules.facts, Some(kind), body, slot, &stack).map(str::to_owned);
    // Its seed is drawn from the mob's random.
    i.random().long();
    let mob = &mut i.mob.body.mob;
    mob.equipment.set(slot, Some(stack));
    living_mob::put_drop_chance(i.rules.living, mob, slot, 2.0);
    let events = sound.map(|name| own_sound(i, &name)).into_iter().collect();
    Outcome::Done(Done {
        hand: Some(Hand::Use(1)),
        events,
        ..Done::default()
    })
}

/// `Equippable.equipOnTarget`: a saddle goes on by the hand that holds it.
pub fn use_on(i: &mut Interaction, kind: &dyn Kind) -> Outcome {
    let facts = i.rules.facts;
    let Some(item) = i.request.item.as_ref() else {
        return Outcome::Pass;
    };
    let Some(slot) = worn(facts, item)
        .filter(|e| e.by_hand)
        .map(|e| slot_of(e.slot))
    else {
        return Outcome::Pass;
    };
    let body = &i.mob.body;
    if body.mob.equipment.get(slot).is_some()
        || !living_mob::alive(&body.mob)
        || !fits(facts, kind, body, item, slot)
    {
        return Outcome::Pass;
    }
    put_on(i, kind, slot)
}

/// `attemptToShearEquipment`: the first thing it wears that shears take off,
/// unless a curse binds it, falls from where its rider would sit.
pub fn shear(i: &mut Interaction) -> Outcome {
    let facts = i.rules.facts;
    let infinite = i.request.infinite;
    let equipment = &i.mob.body.mob.equipment;
    let found = Slot::ALL.into_iter().find_map(|slot| {
        let stack = equipment.get(slot)?;
        let sound = worn(facts, stack)?.sheared.as_deref()?;
        let bound = items::enchantment(stack, "minecraft:binding_curse").is_some();
        (infinite || !bound).then(|| (slot, stack.clone(), sound.to_owned()))
    });
    let Some((slot, stack, sound)) = found else {
        return Outcome::Pass;
    };
    let offset = i
        .rules
        .of(&i.mob.body.entity_type)
        .map_or([0.0; 3], |ty| riding::saddle(i.rules, ty, i.mob));
    i.mob.body.mob.equipment.set(slot, None);
    Outcome::Done(Done {
        hand: Some(Hand::Wear(1)),
        events: vec![own_sound(i, &sound)],
        drops: vec![Drop {
            stack,
            offset,
            launch: Launch::Own,
        }],
        ..Done::default()
    })
}

fn own_sound(i: &Interaction, name: &str) -> InteractEvent {
    InteractEvent::Sound {
        sound: i.sound(name),
        source: "neutral",
        volume: 1.0,
        pitch: 1.0,
    }
}
