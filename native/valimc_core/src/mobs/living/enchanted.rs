//! What the enchantments of a mob or a stand do to it as it lives (VMC-097j, VMC-008c4):
//! every tick (`EnchantmentHelper.tickEffects`), and as it comes to another block, lands or
//! changes what it wears (`runLocationChangedEffects`), such as the ice of Frost Walker and the
//! speed of Soul Speed. What it cannot do itself waits in `Mob::spawns` for its owner.

use super::enchant::{Action, Context, EntityHook, EntityView, ON_FIRE, Own};
use super::enchantments::levels;
use super::items;
use super::mob::{Type, alive};
use crate::mobs::combat::{self, Event, Rules};
use crate::mobs::level::Level;
use crate::mobs::model::{Looked, Mob, NativeMob, Slot};
use crate::mobs::term::{NIL, Value};

/// How far below its feet the block lies whose material slows or speeds it.
const FOOTING: f64 = 0.500001;

type Planned = Vec<(Slot, Vec<(String, i32)>)>;

/// The enchantments of each slot of `mob` that `wanted` says something of.
fn planned(mob: &NativeMob, wanted: impl Fn(&str, Slot) -> bool) -> Planned {
    let equipment = &mob.body.mob.equipment;
    Slot::ALL
        .into_iter()
        .filter_map(|slot| {
            let found: Vec<(String, i32)> = levels(equipment.get(slot)?)
                .into_iter()
                .filter(|(name, _)| wanted(name, slot))
                .map(|(name, level)| (name.to_owned(), level))
                .collect();
            (!found.is_empty()).then_some((slot, found))
        })
        .collect()
}

/// What the block a sulfur cube holds does to those about it (`SulfurCubeArchetype`'s
/// `locationBasedEffects`), as levels of enchantments on it.
fn held<'a>(rules: &'a Rules, ty: Type, stack: Option<&Value>) -> Vec<(&'a str, i32)> {
    let cubes = rules.facts.ai.cubes.as_ref();
    let Some(cubes) = cubes.filter(|_| rules.facts.entities.id("sulfur_cube") == Some(ty.id))
    else {
        return Vec::new();
    };
    let traits = cubes.of(stack.and_then(items::item_id));
    traits
        .effects
        .iter()
        .map(|name| (name.as_str(), 1))
        .collect()
}

fn borrowed(levels: &[(String, i32)]) -> Vec<(&str, i32)> {
    levels.iter().map(|(n, l)| (n.as_str(), *l)).collect()
}

/// The mob as requirements read it that ask nothing of the world.
pub fn plain(ty: Type, mob: &Mob, on_ground: bool) -> EntityView {
    let effects = mob.living.effects.0.iter();
    let worn = Slot::ALL.into_iter();
    EntityView {
        type_id: ty.id,
        on_ground,
        in_water: mob.motion.water > 0.0,
        vehicle: mob.riding.vehicle_id.is_some(),
        fall_distance: mob.motion.fall_distance,
        state: if mob.living.fire_ticks > 0 {
            ON_FIRE
        } else {
            0
        },
        effects: effects
            .filter_map(|(id, rungs)| Some((*id, rungs.first()?.amplifier.into())))
            .collect(),
        equipment: worn
            .filter_map(|slot| Some((slot as u8, items::item_id(mob.equipment.get(slot)?)?)))
            .collect(),
        answers: mob.asked.answers.clone(),
        ..Default::default()
    }
}

/// The mob as requirements read it.
fn view(rules: &Rules, ty: Type, mob: &NativeMob, level: &Level) -> EntityView {
    let [x, y, z] = mob.position;
    let cell = |y: f64| [x, y, z].map(|v| v.floor() as i32);
    let speed = mob.body.mob.riding.speed;
    let mind = mob.body.mob.ai.as_ref();
    EntityView {
        can_see_sky: level.sees_sky(cell(y)),
        affected_by: level
            .block(cell(y - FOOTING))
            .and_then(|state| rules.facts.blocks.block_id(state)),
        horizontal_speed: speed[0].hypot(speed[2]) * 20.0,
        tick_count: mind.map_or(0, |mind| rules.mind.tick(mind) as i32),
        ..plain(ty, &mob.body.mob, mob.body.on_ground)
    }
}

/// `EnchantmentHelper.tickEffects`
pub fn tick(rules: &Rules, ty: Type, mob: &mut NativeMob, level: &Level) -> Vec<Event> {
    let mut events = Vec::new();
    if mob.body.mob.equipment.slots().iter().all(Option::is_none) {
        return events;
    }
    let engine = &rules.living.enchant;
    let planned = planned(mob, |name, slot| {
        engine.ticks(name) && engine.in_slot(name, slot)
    });
    if planned.is_empty() {
        return events;
    }
    let this = view(rules, ty, mob, level);
    let ctx = Context {
        this: Some(&this),
        answers: &this.answers,
        ..Default::default()
    };
    for (slot, levels) in planned {
        let levels = borrowed(&levels);
        let mut draws = Own::default();
        for action in engine.entity(rules.facts, EntityHook::Tick, &levels, &ctx, &mut draws) {
            combat::act(rules, mob, Some(slot), None, action, &mut events);
        }
    }
    events
}

/// How many ticks the answers to its enchantments' questions serve a mob.
const ANSWERED: u8 = 10;

/// Asks the owner of `mob` what the questions of its enchantments are, now and then and where
/// it `moves`; whether its place waits for the answers, which are there the next tick.
fn asks(rules: &Rules, mob: &mut NativeMob, moves: bool) -> bool {
    let engine = &rules.living.enchant;
    if !engine.asks {
        return false;
    }
    let equipment = &mob.body.mob.equipment;
    let of = &mob.body.entity_type;
    let own = rules
        .of(of)
        .map(|ty| held(rules, ty, equipment.get(Slot::Body)));
    let worn = Slot::ALL.into_iter().filter_map(|s| equipment.get(s));
    let mut questions: Vec<Value> = Vec::new();
    for levels in worn.map(levels).chain(own) {
        questions.extend(engine.questions(&levels).map(|(q, level)| {
            Value::tuple([
                Value::Int(q.number as i64),
                Value::Int(level.into()),
                Value::bool(q.strikes),
            ])
        }));
    }
    let asked = &mut mob.body.mob.asked;
    if questions.is_empty() {
        *asked = Default::default();
        return false;
    }
    asked.age = asked.age.saturating_add(1);
    let waits = moves && asked.age > 1 && !asked.waits;
    asked.waits = waits;
    if waits || asked.age > ANSWERED {
        let question = Value::tuple([Value::atom("ask"), Value::List(questions)]);
        let at = Value::vec3(mob.position);
        mob.body
            .mob
            .enchanted
            .push(Value::tuple([question, at, NIL]));
    }
    waits
}

/// `runLocationChangedEffects` where the mob's block or equipment is another than when this
/// last ran, or it `landed`.
pub fn moved(
    rules: &Rules,
    ty: Type,
    mob: &mut NativeMob,
    level: &Level,
    landed: bool,
) -> Vec<Event> {
    let mut events = Vec::new();
    let block = mob.position.map(|v| v.floor() as i32);
    let worn = &mob.body.mob.equipment;
    let before = mob.body.mob.looked.as_ref();
    let same = |looked: &Looked| looked.block == block && worn.same(&looked.worn);
    let stays = !landed && before.is_some_and(same);
    if !alive(&mob.body.mob) || asks(rules, mob, !stays) || stays {
        return events;
    }
    let engine = &rules.living.enchant;
    let mut actions: Vec<(Slot, Action)> = Vec::new();
    let mut active = Vec::new();
    let mut own = held(rules, ty, mob.body.mob.equipment.get(Slot::Body));
    if let Some(looked) = mob.body.mob.looked.take() {
        active = looked.active;
        // Another block of the same archetype does nothing new where the cube is.
        if !landed && looked.block == block {
            let before = held(rules, ty, looked.worn.get(Slot::Body));
            own.retain(|now| !before.contains(now));
        }
        // What it no longer wears stops.
        for slot in Slot::ALL {
            let (old, new) = (looked.worn.get(slot), mob.body.mob.equipment.get(slot));
            if let Some(old) = old.filter(|old| Some(*old) != new && !active.is_empty()) {
                let mut old = levels(old);
                if slot == Slot::Body {
                    old.extend(held(rules, ty, looked.worn.get(slot)));
                }
                let stopped = engine.stop_location(slot, &old, &mut active);
                actions.extend(stopped.into_iter().map(|action| (slot, action)));
            }
        }
    }
    let mut planned = planned(mob, |name, _| engine.changes_location(name));
    if !own.is_empty() {
        let own = own
            .into_iter()
            .map(|(name, level)| (name.to_owned(), level));
        planned.push((Slot::Body, own.collect()));
    }
    if !planned.is_empty() {
        let this = view(rules, ty, mob, level);
        let ctx = Context {
            this: Some(&this),
            answers: &this.answers,
            ..Default::default()
        };
        for (slot, levels) in planned {
            let mut draws = Own::default();
            let changed = engine.location_changed(
                rules.facts,
                slot,
                &borrowed(&levels),
                &mut active,
                &ctx,
                &mut draws,
            );
            actions.extend(changed.into_iter().map(|action| (slot, action)));
        }
    }
    mob.body.mob.looked = Some(Looked {
        block,
        worn: mob.body.mob.equipment.clone(),
        active,
    });
    for (slot, action) in actions {
        combat::act(rules, mob, Some(slot), None, action, &mut events);
    }
    events
}
