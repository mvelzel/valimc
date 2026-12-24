//! `Mob.finalizeSpawn` (VMC-081d), ported from `Valimc.AI.Spawn`: what a mob
//! decides as it enters the world, run before anything else in its first
//! tick (`think::think`) for the reason it was made. The level's random
//! draws what vanilla draws from `level.getRandom()`, the mob's own what it
//! draws from `this.random`. `mob` is `Mob`'s own part (a follow range
//! bonus, handedness); families add theirs (`Kind::finalize`).

use super::effect::Effect;
use super::turn::Turn;
use crate::mobs::ai::fmath::f;
use crate::mobs::facts::Slot as FactSlot;
use crate::mobs::level::Difficulty;
use crate::mobs::living::difficulty::LocalDifficulty;
use crate::mobs::living::items;
use crate::mobs::model::{Mob, Modifier, NativeMob, Number, Slot};
use crate::mobs::random::LegacyRandom;
use crate::mobs::term::{Atom, Map, Value};

pub const FOLLOW: &str = "minecraft:follow_range";
pub const BONUS: &str = "minecraft:random_spawn_bonus";

/// `Spawn.mob/2` on a turn: a pack's baby, then `mob_parts` with the level's
/// random.
pub fn mob(t: &mut Turn, _reason: &Atom) {
    super::spawn_group::ageable_member(t);
    mob_parts(&mut t.mob.body.mob, &mut t.level.random);
}

/// `Spawn.mob/2`: a follow range bonus (a triangle of two doubles) unless
/// it has one, and left-handedness one time in twenty, from the level's
/// `random`.
pub fn mob_parts(mob: &mut Mob, random: &mut LegacyRandom) {
    if !has_modifier(mob, FOLLOW, BONUS) {
        let a = random.double();
        let b = random.double();
        add_modifier(mob, FOLLOW, BONUS, 0.11485000000000001 * (a - b), 1);
    }
    let roll = random.float() as f64;
    mob.left_handed = roll < f(0.05);
}

/// `has_modifier?/3`: attribute `name` has modifier `id`.
pub fn has_modifier(mob: &Mob, name: &str, id: &str) -> bool {
    mob.attributes
        .get(name)
        .is_some_and(|o| o.modifiers.iter().any(|m| m.id == id))
}

/// `addOrReplacePermanentModifier`: `{id, amount, operation}` on attribute
/// `name`, after its others.
pub fn add_modifier(mob: &mut Mob, name: &str, id: &str, amount: f64, operation: i32) {
    let entry = mob.attributes.entry(name);
    entry.modifiers.retain(|m| m.id != id);
    entry.modifiers.push(Modifier {
        id: id.to_owned(),
        amount: Number::Float(amount),
        operation,
    });
}

/// `setBaseValue` of attribute `name`.
pub fn set_base(mob: &mut Mob, name: &str, base: f64) {
    mob.attributes.entry(name).base = Some(base);
}

/// `level.getRandom().nextInt(bound)` (`Spawn.level_int/2`).
pub fn level_int(t: &mut Turn, bound: i32) -> i32 {
    t.level.random.int(bound)
}

/// `level.getRandom().nextFloat()`, widened.
pub fn level_float(t: &mut Turn) -> f64 {
    t.level.random.float() as f64
}

/// `level.getRandom().nextDouble()`.
pub fn level_double(t: &mut Turn) -> f64 {
    t.level.random.double()
}

/// `level.getRandom().nextBoolean()`.
pub fn level_boolean(t: &mut Turn) -> bool {
    t.level.random.boolean()
}

/// `Spawn.local/1`: the local difficulty at the mob (`getCurrentDifficultyAt`;
/// the level's own where it holds everywhere).
pub fn local(t: &Turn) -> LocalDifficulty {
    match t.level.local {
        Some(effective) => LocalDifficulty {
            difficulty: t.level.difficulty,
            effective,
        },
        None => {
            let [x, _, z] = t.pos().map(|v| v.floor() as i32);
            let inhabited = t.level.environment.inhabited((x >> 4, z >> 4));
            // The moon goes through its phases over the overworld only.
            let moon = !t.level.fixed_time;
            LocalDifficulty::at(t.level.difficulty, t.level.day, inhabited, moon)
        }
    }
}

/// `getSpecialMultiplier` of the mob's local difficulty.
pub fn special(t: &Turn) -> f64 {
    local(t).special()
}

/// `setItemSlot`.
pub fn equip(t: &mut Turn, slot: Slot, stack: Option<Value>) {
    t.mob.body.mob.equipment.set(slot, stack);
}

/// `Mob.populateDefaultEquipmentSlots`: by chance (scaled by the special
/// multiplier) a material, upgraded three times by chance, then a piece for
/// each armour slot from the head down until a draw stops it (each after
/// the first; more often on hard); an occupied slot keeps its item.
pub fn armour(t: &mut Turn) {
    let roll = level_float(t);
    if roll >= f(f(0.15) * special(t)) {
        return;
    }
    let mut material = level_int(t, 3);
    for _ in 0..3 {
        if level_float(t) < f(0.1087) {
            material += 1;
        }
    }
    let partial = f(if t.level.difficulty == Difficulty::Hard {
        0.1
    } else {
        0.25
    });
    let slots = [
        (Slot::Head, FactSlot::Head),
        (Slot::Chest, FactSlot::Chest),
        (Slot::Legs, FactSlot::Legs),
        (Slot::Feet, FactSlot::Feet),
    ];
    for (i, (slot, fact)) in slots.into_iter().enumerate() {
        if i > 0 && level_float(t) < partial {
            break;
        }
        if t.mob.body.mob.equipment.get(slot).is_none() {
            let item = t.level.facts.hostile.armour(fact, material as usize);
            equip(t, slot, item.map(|id| items::new_stack(id, 1, None)));
        }
    }
}

/// `Mob.populateDefaultEquipmentEnchantments`: the main hand's item a
/// quarter of the time and each armour piece half of it (scaled by the
/// special multiplier), feet first, enchanted by cost
/// (`EnchantmentsByCostWithDifficulty`) from the level's random.
pub fn enchant_equipment(t: &mut Turn) {
    enchant_equipment_with(t, |_| {});
}

/// `populateDefaultEquipmentEnchantments` with a family's
/// `enchantSpawnedWeapon` after the main hand's draw (a pillager's
/// crossbow).
pub fn enchant_equipment_with(t: &mut Turn, weapon: impl FnOnce(&mut Turn)) {
    let special = special(t);
    let mut weapon = Some(weapon);
    for (slot, chance) in [
        (Slot::Mainhand, 0.25),
        (Slot::Feet, 0.5),
        (Slot::Legs, 0.5),
        (Slot::Chest, 0.5),
        (Slot::Head, 0.5),
    ] {
        if let Some(stack) = t.mob.body.mob.equipment.get(slot).cloned() {
            if level_float(t) < f(f(chance) * special) {
                let stack = enchant(t, stack, special);
                equip(t, slot, Some(stack));
            }
        }
        if slot == Slot::Mainhand {
            if let Some(weapon) = weapon.take() {
                weapon(t);
            }
        }
    }
}

/// `EnchantmentHelper.enchantItemFromProvider` of a `single` provider: the
/// enchantment raised to at least `level` (`ItemEnchantments.Mutable.upgrade`).
pub fn upgrade_enchantment(stack: &mut Value, name: &str, level: i64) {
    let mut map = items::component(stack, "minecraft:enchantments")
        .and_then(Value::as_map)
        .cloned()
        .unwrap_or_else(Map::new);
    let key = Value::Binary(name.as_bytes().to_vec());
    let current = map.get(&key).and_then(Value::as_int).unwrap_or(0);
    map.insert(key, Value::Int(current.max(level)));
    items::put_component(stack, "minecraft:enchantments", Value::Map(map));
}

// By the level's random, whose draws happen in the loot engine's enchanting.
fn enchant(t: &mut Turn, stack: Value, special: f64) -> Value {
    let mut random = LegacyRandom {
        seed: t.level.random.seed,
    };
    let stack = enchant_by(t, stack, special, &mut random);
    t.level.random = random;
    stack
}

/// `stack` bare of its enchantments and enchanted for the local difficulty,
/// by `random` (a skeleton trap's rider, `SkeletonTrapGoal.enchant`).
pub fn enchant_anew(t: &mut Turn, mut stack: Value, random: &mut LegacyRandom) -> Value {
    items::put_component(&mut stack, "minecraft:enchantments", Value::Map(Map::new()));
    enchant_by(t, stack, special(t), random)
}

fn enchant_by(t: &mut Turn, stack: Value, special: f64, by: &mut LegacyRandom) -> Value {
    let Some(loot) = t.level.loot else {
        return stack;
    };
    let facts = t.level.facts;
    let (min, span, tag) = &facts.hostile.enchanting;
    let Some(name) = items::item_id(&stack).and_then(|id| facts.items.name(id)) else {
        return stack;
    };
    let current: Vec<(String, i32)> = items::enchantments(&stack)
        .into_iter()
        .map(|(n, l)| (n.to_owned(), l as i32))
        .collect();
    let mut random = crate::worldgen::random::Random::legacy_at(by.seed);
    let Ok(enchantments) = loot.enchant_by_cost(
        name,
        &current,
        *min,
        *span,
        special as f32,
        tag,
        &mut random,
    ) else {
        return stack;
    };
    if let Some(state) = random.legacy_state().and_then(LegacyRandom::from_state) {
        *by = state;
    }
    if enchantments.is_empty() {
        return stack;
    }
    let map = Map::from_pairs(
        enchantments
            .into_iter()
            .map(|(n, l)| (Value::Binary(n.into_bytes()), Value::Int(l as i64)))
            .collect(),
    );
    let mut stack = stack;
    if let Some(map) = map {
        items::put_component(&mut stack, "minecraft:enchantments", Value::Map(map));
    }
    stack
}

/// A mob of type `name` this one's spawn makes and finalizes at once, for
/// `reason`, from the same level random: a fresh body where this one stands,
/// facing as it does, with a fresh uuid (from the turn's own stream) and a
/// mind of its own; what its finalize made stays its own. The caller
/// finishes it and hands it on as `Effect::SpawnBody`, which the owner
/// adopts, or this one rides it (`mount`). None outside a section's tick (no
/// families to make it with).
pub fn beside(t: &mut Turn, name: &str, reason: &Atom) -> Option<NativeMob> {
    made(t, name, t.pos(), t.yaw(), reason, |_| {})
}

/// A mob made like one `beside` that rides this one as both appear;
/// `before` changes it before its `finalizeSpawn`.
pub fn rider(
    t: &mut Turn,
    name: &str,
    reason: &Atom,
    before: impl FnOnce(&mut Turn),
) -> Option<NativeMob> {
    let mut mob = made(t, name, t.pos(), t.yaw(), reason, before)?;
    mob.body.mob.riding.vehicle = Some(t.uuid);
    Some(mob)
}

/// This mob rides `mob`, just made `beside` it: the section seats it once
/// both are there (`MobSection::board`).
pub fn mount(t: &mut Turn, mob: NativeMob) {
    t.mob.body.mob.riding.vehicle = Some(mob.uuid);
    t.effect(Effect::SpawnBody(Box::new(mob)));
}

/// A mob this one summons (an evoker's vex): made whole at `at`, facing
/// south, for the caller to finish and hand on as `Effect::Summon`.
pub fn summon(t: &mut Turn, name: &str, at: [f64; 3], reason: &Atom) -> Option<NativeMob> {
    made(t, name, at, 0.0, reason, |_| {})
}

// A fresh mob of `name` at `at`, finalized for `reason` after `before`.
fn made(
    t: &mut Turn,
    name: &str,
    at: [f64; 3],
    yaw: f64,
    reason: &Atom,
    before: impl FnOnce(&mut Turn),
) -> Option<NativeMob> {
    let ctx = t.ctx?;
    let facts = t.level.facts;
    let ty = crate::mobs::living::mob::Type::of(facts, name)?;
    let (Some(kind), Some(ai)) = (ctx.kinds.kind(ty.id), facts.ai.mob(ty.id)) else {
        return None;
    };
    let mut body = crate::mobs::living::body::fresh(ctx.rules, ty);
    body.yaw = yaw;
    body.head_yaw = yaw;
    let mut uuid = [0u8; 16];
    uuid[..8].copy_from_slice(&t.next_seed().to_be_bytes());
    uuid[8..].copy_from_slice(&t.next_seed().to_be_bytes());
    let mut mob = NativeMob {
        uuid,
        position: at,
        hops: 0,
        body,
    };
    let dims = crate::mobs::living::body::dimensions(ctx.rules, ty, &mob.body);
    {
        let mut made = Turn::new(
            &mut mob, 0, ty.id, ai, dims, t.level, t.sensing, t.paths, kind,
        );
        made.ctx = Some(ctx);
        before(&mut made);
        kind.finalize(&mut made, reason);
    }
    Some(mob)
}
