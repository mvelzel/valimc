//! What an item gives a mob it makes (VMC-043f): a spawn egg's components
//! (`applyComponentsFromItemStack`) and entity data
//! (`EntityType.updateCustomEntityTag`), as `Valimc.Entity.EntityTag` reads
//! them into a patch in the record's own shapes. Each field given replaces
//! the mob's; the rest stays.
//!
//! The patch is `%{custom_name, no_gravity, velocity, rotation, preserved,
//! portal_cooldown, target, data: %{key => value}, mob: %{equipment, drop_chances,
//! attributes, own_attributes, effects, no_ai, persistent, left_handed, can_pick_up_loot,
//! health, absorption, fire_ticks, air_supply, frozen_ticks, fall_distance,
//! home}, clear: [field]}`, all optional; `clear` names what `/data` took away
//! (`custom_name`, `preserved`, `equipment`, one of its slots, `drop_chances`,
//! `home`), emptied
//! before the rest. It applies in vanilla's reading order: the family's data (a
//! size and a baby flag with what comes with them), then attributes, then
//! health, which the new maximum bounds.

use super::ai::hooks;
use super::combat::Rules;
use super::kinds::Kind;
use super::living::mob::Type;
use super::model::{Body, Slot};
use super::record::{self, RecordFacts};
use super::sensing::{Kind as RefKind, Ref};
use super::term::{Map, Value};

/// Applies `patch` to `body`. A field of a wrong shape is left out, as a
/// key vanilla cannot read is.
pub fn apply(rules: &Rules, ty: Type, kind: Option<&dyn Kind>, body: &mut Body, patch: &Value) {
    let Some(patch) = patch.as_map() else { return };
    let get = |key| patch.get_atom(key);
    for field in get("clear").and_then(Value::as_list).unwrap_or_default() {
        match field.as_atom().map(|a| a.as_str()) {
            Some("custom_name") => body.custom_name = None,
            Some("preserved") => body.preserved = None,
            Some("equipment") => body.mob.equipment = Default::default(),
            Some("drop_chances") => body.mob.drop_chances = Default::default(),
            Some("home") => body.mob.home = None,
            Some(slot) => {
                if let Some(slot) = Slot::from_name(slot) {
                    body.mob.equipment.set(slot, None);
                }
            }
            None => {}
        }
    }
    if let Some(name) = get("custom_name") {
        body.custom_name = Some(name.clone());
    }
    if let Some(flag) = get("no_gravity").and_then(Value::as_bool) {
        body.no_gravity = flag;
    }
    if let Some(flag) = get("on_ground").and_then(Value::as_bool) {
        body.on_ground = flag;
    }
    if let Some(v) = get("velocity").and_then(Value::as_vec3) {
        body.velocity = v;
    }
    if let Some([Value::Float(yaw), Value::Float(pitch)]) =
        get("rotation").and_then(Value::as_tuple_n::<2>)
    {
        (body.yaw, body.head_yaw, body.pitch) = (*yaw, *yaw, *pitch);
    }
    if let Some(kept) = get("preserved").and_then(Value::as_binary) {
        body.preserved = Some(kept.to_vec());
    }
    if let Some(ticks) = int(patch, "portal_cooldown") {
        body.portal_cooldown = ticks.clamp(0, 32_767);
    }
    if let Some(data) = get("data").and_then(Value::as_map) {
        family(rules, kind, body, data);
    }
    if let Some(mob) = get("mob").and_then(Value::as_map) {
        living(rules, ty, body, mob);
    }
    if let Some(kind) = kind {
        kind.loaded(rules, body);
    }
}

/// Whom the patch sets the mob on (`target: {kind, uuid}`): its first think
/// starts with it.
pub fn target(patch: &Value) -> Option<Ref> {
    let given = patch.as_map()?.get_atom("target")?;
    let [kind, uuid] = given.as_tuple_n::<2>()?;
    Some(Ref {
        kind: match kind.as_atom()?.as_str() {
            "player" => RefKind::Player,
            "mob" => RefKind::Mob,
            _ => return None,
        },
        uuid: uuid.as_binary()?.try_into().ok()?,
    })
}

/// The pack a mob spawns in (`pack`, `ai::spawn_group::Packs`).
pub fn pack(patch: &Value) -> Option<i64> {
    patch.as_map()?.get_atom("pack")?.as_int()
}

fn int(map: &Map, key: &str) -> Option<i32> {
    map.get_atom(key)
        .and_then(Value::as_int)
        .and_then(|n| i32::try_from(n).ok())
}

fn family(rules: &Rules, kind: Option<&dyn Kind>, body: &mut Body, data: &Map) {
    for (key, value) in data.iter() {
        let Some(key) = key.as_atom().map(|a| a.as_str()) else {
            continue;
        };
        match (key, value, kind) {
            // `setSize(size, false)`: the health it had, below the new most.
            ("size", Value::Int(size), Some(kind)) => {
                let health = body.mob.living.health.value;
                body.data.set(key, value.clone());
                kind.resize(rules, body, *size);
                let h = &mut body.mob.living.health;
                h.value = health.min(h.maximum);
            }
            ("baby", value, Some(kind)) => {
                let baby = value.as_bool().unwrap_or(false);
                body.data.set(key, Value::bool(baby));
                kind.set_baby(&mut body.mob, &mut body.data, baby);
            }
            // Part of a packed variant (a tropical fish's pattern or colour).
            ("variant_part", part, _) => {
                let own = body.data.get("variant").and_then(Value::as_int);
                if let (Some(own), Some([Value::Int(mask), Value::Int(bits)])) =
                    (own, part.as_tuple_n::<2>())
                {
                    body.data.set("variant", Value::Int(own & !mask | bits));
                }
            }
            _ => {
                body.data.set(key, value.clone());
            }
        }
    }
}

fn living(rules: &Rules, ty: Type, body: &mut Body, patch: &Map) {
    let mob = &mut body.mob;
    let get = |key| patch.get_atom(key);
    let flag = |key| get(key).and_then(Value::as_bool);
    if let Some(given) = get("equipment").and_then(|e| record::restore_equipment(e).ok()) {
        for slot in Slot::ALL {
            if let Some(stack) = given.get(slot) {
                mob.equipment.set(slot, Some(stack.clone()));
            }
        }
    }
    if let Some(given) = get("drop_chances").and_then(|c| record::restore_chances(c).ok()) {
        for slot in Slot::ALL {
            if let Some(chance) = given.get(slot) {
                mob.drop_chances.0[slot as usize] = Some(chance);
            }
        }
    }
    if let Some(given) = get("attributes").and_then(|a| record::restore_attributes(a).ok()) {
        // `AttributeInstance.apply`: a modifier given replaces its id's, the
        // others stay; without a base only the modifiers join (an effect's).
        for (name, entry) in given.0.iter() {
            let own = mob.attributes.entry(name);
            own.base = entry.base.or(own.base);
            own.modifiers
                .retain(|m| entry.modifiers.iter().all(|given| given.id != m.id));
            own.modifiers.extend(entry.modifiers.iter().cloned());
        }
    }
    // `/attribute` (VMC-053q6): the whole of what these attributes have of their
    // own; one with nothing left has its type's values.
    if let Some(given) = get("own_attributes").and_then(|a| record::restore_attributes(a).ok()) {
        for (name, entry) in given.0.iter() {
            if entry.base.is_none() && entry.modifiers.is_empty() {
                mob.attributes.remove(name);
            } else {
                *mob.attributes.entry(name) = entry.clone();
            }
        }
    }
    // Which effects exist is checked where the patch is read.
    let known = RecordFacts::new(i32::MAX, 0.0);
    if let Some(given) = get("effects").and_then(|e| record::restore_effects(e, &known).ok()) {
        mob.living.effects = given;
    }
    mob.no_ai = flag("no_ai").unwrap_or(mob.no_ai);
    mob.persistent = flag("persistent").unwrap_or(mob.persistent);
    mob.left_handed = flag("left_handed").unwrap_or(mob.left_handed);
    mob.can_pick_up_loot = flag("can_pick_up_loot").unwrap_or(mob.can_pick_up_loot);
    if let Some(home) = get("home").and_then(|h| record::restore_home(h).ok()) {
        mob.home = Some(home);
    }
    if let Some(blocks) = get("fall_distance").and_then(Value::as_number) {
        mob.motion.fall_distance = blocks;
    }
    let maximum = hooks::attribute(rules.facts, ty.id, mob, "minecraft:max_health");
    let living = &mut mob.living;
    living.health.maximum = maximum;
    let health = get("health")
        .and_then(Value::as_number)
        .unwrap_or(living.health.value);
    living.health.value = (health as f32 as f64).clamp(0.0, maximum);
    if let Some(pool) = get("absorption").and_then(Value::as_number) {
        living.absorption = (pool as f32 as f64).max(0.0);
    }
    living.fire_ticks = int(patch, "fire_ticks").unwrap_or(living.fire_ticks);
    living.air_supply = int(patch, "air_supply").unwrap_or(living.air_supply);
    living.freezing.frozen_ticks =
        int(patch, "frozen_ticks").unwrap_or(living.freezing.frozen_ticks);
}
