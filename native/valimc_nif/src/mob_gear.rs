//! The menu of a horse's or llama's gear and chest (`HorseInventoryMenu`,
//! VMC-046c3) for `Valimc.World.Section.Saddlebags`: what it holds, and a
//! player's or a command's change of it.

use crate::mob_section::{self as ms, MobSectionRes};
use crate::mob_term;
use rustler::{Encoder, Env, NifResult, ResourceArc, Term};
use valimc_core::mobs::kinds::{Kind, gear};
use valimc_core::mobs::living::mob as living_mob;
use valimc_core::mobs::model::{Body, Slot};
use valimc_core::mobs::term::{Map, Value};

mod atoms {
    rustler::atoms! { ok, none }
}

/// The menu's own two slots, before its chest's.
const GEAR: [Slot; 2] = [Slot::Saddle, Slot::Body];

fn kind_of(body: &Body) -> NifResult<Option<&'static dyn Kind>> {
    let facts = ms::rules()?.facts;
    let registry = crate::mob_facts::kinds()?;
    Ok(facts
        .entities
        .id(&body.entity_type)
        .and_then(|id| registry.kind(id)))
}

fn items(body: &Body) -> Option<&Map> {
    body.data.get("items").and_then(Value::as_map)
}

/// `{:ok, {tame, saddled, columns, stacks}}` of mob `id`: whether it is
/// alive and tame, whether it uses its saddle slot, its chest's columns (0
/// without one) and the stacks (nil: none) of its saddle, its body and its
/// chest; `:none` for what has no such menu.
#[rustler::nif]
fn mob_section_mount<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<Term<'a>> {
    let inner = ms::owned(env, &res)?;
    let Some(slot) = inner.section.get(id) else {
        return Ok(atoms::none().encode(env));
    };
    let body = &slot.mob.body;
    let kind = kind_of(body)?;
    let Some((kind, mount)) = kind.and_then(|k| Some((k, k.mount(body)?))) else {
        return Ok(atoms::none().encode(env));
    };
    let gear = GEAR.map(|slot| body.mob.equipment.get(slot).cloned());
    let chest = (0..i64::from(mount.columns * 3))
        .map(|n| items(body).and_then(|items| items.get(&Value::Int(n)).cloned()));
    let stacks = gear
        .into_iter()
        .chain(chest)
        .map(|stack| mob_term::encode(env, &stack.unwrap_or(Value::atom("nil"))))
        .collect::<NifResult<Vec<_>>>()?;
    let tame = mount.tame && living_mob::alive(&body.mob);
    let saddled = kind.uses_slot(body, Slot::Saddle);
    Ok((atoms::ok(), (tame, saddled, mount.columns, stacks)).encode(env))
}

/// `changes` of that menu's slots, `{slot, stack | nil}` each, and `{-1,
/// true | false}` for the chest itself, given or taken with what is in it:
/// `{:ok, {done, events, {position, row}}}`. What goes on it drops when it
/// dies and keeps it from despawning (`createEquipmentSlotContainer`), and
/// is heard twice, from the slot and from the mob. Nothing changes where
/// `done` is false: a slot it has not, or it is dead.
#[rustler::nif]
fn mob_section_load<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    changes: Vec<(i64, Term<'a>)>,
) -> NifResult<Term<'a>> {
    let changes = changes
        .into_iter()
        .map(|(slot, stack)| Ok((slot, mob_term::decode(stack)?)))
        .collect::<NifResult<Vec<_>>>()?;
    let registry = crate::mob_facts::kinds()?;
    ms::act(env, &res, id, |rules, mob, events| {
        let kind = rules.facts.entities.id(&mob.body.entity_type);
        let Some(kind) = kind.and_then(|id| registry.kind(id)) else {
            return false;
        };
        let Some(mount) = kind.mount(&mob.body) else {
            return false;
        };
        let size = 2 + i64::from(mount.columns * 3);
        let body = &mut mob.body;
        if !living_mob::alive(&body.mob) || changes.iter().any(|(n, _)| !(-1..size).contains(n)) {
            return false;
        }
        for (n, value) in &changes {
            let stack = (!value.is_nil()).then_some(value);
            match n {
                -1 => {
                    if !kind.set_chest(body, value.as_bool() == Some(true)) {
                        return false;
                    }
                }
                0 | 1 => {
                    let slot = GEAR[*n as usize];
                    body.mob.equipment.set(slot, stack.cloned());
                    if let Some(stack) = stack {
                        let heard = gear::equip_event(rules, Some(kind), body, slot, stack);
                        events.extend(heard.clone());
                        events.extend(heard);
                        living_mob::put_drop_chance(rules.living, &mut body.mob, slot, 2.0);
                        body.mob.persistent = true;
                    }
                }
                n => {
                    let mut items = items(body).cloned().unwrap_or_else(Map::new);
                    let key = Value::Int(n - 2);
                    match stack {
                        Some(stack) => {
                            items.insert(key, stack.clone());
                        }
                        None => {
                            items.remove(&key);
                        }
                    }
                    body.data.set("items", Value::Map(items));
                }
            }
        }
        true
    })
}
