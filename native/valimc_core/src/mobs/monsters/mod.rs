//! Hostile families (VMC-081d), ported from `Valimc.AI.Mobs`' monster
//! modules: zombies (husks, zombie villagers), drowned and frostbites,
//! skeletons (strays, bogged), creepers, spiders (cave spiders), endermen, witches,
//! and the cubes (slimes, magma cubes). Each is a `Kind` built as the
//! farm animals are (`animals`), its own data the Elixir family's
//! atom-keyed map.
//!
//! What several share lives here: reading and writing their data, a
//! Halloween head, the drop chance of a slot and the protocol ids they
//! look up once.

pub mod blaze;
pub mod creeper;
pub mod cube;
pub mod drowned;
pub mod enderman;
pub mod endermite;
pub mod frostbite;
pub mod ghast;
pub mod phantom;
pub mod shulker;
pub mod silverfish;
pub mod skeleton;
pub mod spider;
pub mod sulfur_cube;
pub mod witch;
pub mod wither_skeleton;
pub mod zombie;
pub mod zombified_piglin;

use crate::mobs::ai::fmath::f;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::Turn;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::Kind;
use crate::mobs::living::items;
use crate::mobs::model::{FamilyData, Mob, Slot};
use crate::mobs::term::{Atom, Value};

/// Every ported hostile family.
pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn Kind>>, String> {
    Ok(vec![
        Box::new(zombie::Zombie::new(facts)?),
        Box::new(drowned::Drowned::new(facts)?),
        Box::new(frostbite::Frostbite::new(facts)?),
        Box::new(skeleton::Skeleton::new(facts)?),
        Box::new(creeper::Creeper::new(facts)?),
        Box::new(spider::Spider::new(facts)?),
        Box::new(enderman::Enderman::new(facts)?),
        Box::new(witch::Witch::new(facts)?),
        Box::new(cube::Cube::new(facts, cube::CubeKind::Slime)?),
        Box::new(cube::Cube::new(facts, cube::CubeKind::MagmaCube)?),
        Box::new(sulfur_cube::SulfurCube::new(facts)?),
        Box::new(zombified_piglin::ZombifiedPiglin::new(facts)?),
        Box::new(wither_skeleton::WitherSkeleton::new(facts)?),
        Box::new(endermite::Endermite::new(facts)?),
        Box::new(silverfish::Silverfish::new(facts)?),
        Box::new(blaze::Blaze::new(facts)?),
        Box::new(ghast::Ghast::new(facts)?),
        Box::new(phantom::Phantom::new(facts)?),
        Box::new(shulker::Shulker::new(facts)?),
    ])
}

/// An entity type's id, which the families' facts must hold.
pub fn entity(facts: &MobFacts, name: &str) -> Result<u16, String> {
    facts
        .entities
        .id(name)
        .ok_or_else(|| format!("unknown entity type {name}"))
}

/// An item's protocol id, which the facts must hold.
pub fn item(facts: &MobFacts, name: &str) -> Result<i32, String> {
    facts
        .items
        .id(name)
        .ok_or_else(|| format!("unknown item {name}"))
}

/// An effect's id, which the facts must hold.
pub fn effect(facts: &MobFacts, name: &str) -> Result<i32, String> {
    facts
        .effects
        .id(name)
        .map(|id| id as i32)
        .ok_or_else(|| format!("unknown effect {name}"))
}

/// A sound's id, which the facts must hold.
pub fn sound(facts: &MobFacts, name: &str) -> Result<i32, String> {
    facts
        .sounds
        .id(name)
        .ok_or_else(|| format!("unknown sound {name}"))
}

/// Every state of block `name` (`Blocks.states/1`).
pub fn states(facts: &MobFacts, name: &str) -> Result<Vec<u16>, String> {
    let id = facts
        .blocks
        .id(name)
        .ok_or_else(|| format!("unknown block {name}"))?;
    let block = facts.blocks.block(id).ok_or("bad block id")?;
    Ok((block.first..=block.last).collect())
}

/// The ids of item tag `tag`.
pub fn item_tag(facts: &MobFacts, tag: &str) -> Vec<i32> {
    facts
        .tags
        .get("minecraft:item", tag)
        .map(<[i32]>::to_vec)
        .unwrap_or_default()
}

/// A field of the data, as `data` lists it.
pub fn fields(pairs: &[(&'static str, Value)]) -> Vec<(Atom, Value)> {
    pairs
        .iter()
        .map(|(k, v)| (Atom::from_static(k), v.clone()))
        .collect()
}

/// An integer field (0 when absent).
pub fn int(data: &FamilyData, key: &str) -> i64 {
    data.get(key).and_then(Value::as_int).unwrap_or(0)
}

/// A boolean field (false when absent).
pub fn flag(data: &FamilyData, key: &str) -> bool {
    data.get(key).and_then(Value::as_bool).unwrap_or(false)
}

/// A field's value as an entity data value `(field, value, default)`.
pub fn value(field: &'static str, value: Value, default: Value) -> (Atom, Value, Value) {
    (Atom::from_static(field), value, default)
}

/// `Mob.put_drop_chance/3`: a slot's drop chance, kept only where it
/// differs from the default.
pub fn put_drop_chance(facts: &MobFacts, mob: &mut Mob, slot: Slot, chance: f64) {
    let default = facts.hostile.drop_chance as f64;
    mob.drop_chances.0[slot as usize] = if chance == default {
        None
    } else {
        Some(chance)
    };
}

/// A fresh stack of one item.
pub fn stack(id: i32) -> Value {
    items::new_stack(id, 1, None)
}

/// `ConversionTracker`: the fields of what a mob becomes something else by,
/// and how many ticks of it start its conversion.
pub struct Track {
    pub time: &'static str,
    pub converting: &'static str,
    pub left: &'static str,
    pub needed: i64,
}

impl Track {
    /// `tick` while `afflicted` or not: whether it is due.
    pub fn tick(&self, data: &mut FamilyData, afflicted: bool) -> bool {
        if !afflicted {
            data.set(self.time, Value::Int(-1));
            data.set(self.converting, Value::bool(false));
        } else if flag(data, self.converting) {
            let left = int(data, self.left) - 1;
            data.set(self.left, Value::Int(left));
            return left < 0;
        } else {
            let time = int(data, self.time) + 1;
            data.set(self.time, Value::Int(time));
            if time >= self.needed {
                data.set(self.converting, Value::bool(true));
                data.set(self.left, Value::Int(300));
            }
        }
        false
    }
}

/// `isWearingFreezeImmuneWearables`, `warm` the ids of
/// `#freeze_immune_wearables`.
pub fn warmed(mob: &Mob, warm: &[i32]) -> bool {
    items::worn(&mob.equipment).any(|id| warm.contains(&id))
}

/// The Halloween head of zombies and skeletons: at Halloween, a quarter of
/// those with a bare head wear a carved pumpkin (a jack o'lantern one time
/// in ten) that never drops, drawn from the level's random.
pub fn halloween(t: &mut Turn) {
    if t.mob.body.mob.equipment.get(Slot::Head).is_some() || !t.level.halloween {
        return;
    }
    if spawn::level_float(t) < f(0.25) {
        let name = if spawn::level_float(t) < f(0.1) {
            "minecraft:jack_o_lantern"
        } else {
            "minecraft:carved_pumpkin"
        };
        let id = t.level.facts.items.id(name);
        spawn::equip(t, Slot::Head, id.map(stack));
        let facts = t.level.facts;
        put_drop_chance(facts, &mut t.mob.body.mob, Slot::Head, 0.0);
    }
}

/// `setCanPickUpLoot(f < 0.55 * special)` from a level random draw `roll`.
pub fn loot(t: &mut Turn, roll: f64, special: f64) {
    t.mob.body.mob.can_pick_up_loot = roll < f(f(0.55) * special);
}

/// The sound source of a type's sounds.
pub fn source(facts: &MobFacts, type_id: u16) -> i32 {
    facts.combat.mob_sounds(type_id).source
}
