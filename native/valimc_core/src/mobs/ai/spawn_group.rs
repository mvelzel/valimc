//! A natural spawn's pack finishing as one group (`SpawnGroupData`): the
//! members of an aquatic pack run their `finalizeSpawn` in spawn order with
//! what the group shares (an axolotl group's two common variants, the
//! babies after the first member of an ageable group, a school's leader and
//! a tropical fish school's variant), each on its section's level random.
//! Ported from `Valimc.AI.SpawnGroup` (VMC-043e9).
//!
//! The other families finish in their own first ticks, where they read the
//! world around them; what their packs share waits for them in `Packs`
//! (VMC-097d): the babies after an ageable pack's first (`ageable_member`),
//! rabbits' kind, whether a pack of zombies are babies, a pack of spiders'
//! effect.

use super::spawn;
use super::turn::Turn;
use crate::mobs::animals::{equine, fox, nautilus, panda, parrot, wolf};
use crate::mobs::brains::axolotl::COMMONS;
use crate::mobs::monsters::sulfur_cube;
use crate::mobs::sensing::Uuid;
use crate::mobs::term::{Atom, Value};
use crate::mobs::water::dolphin::MAX_AIR;
use crate::mobs::water::fish::{self, School};
use std::collections::HashMap;
use std::sync::Arc;

/// The types whose packs finish as a group.
pub const TYPES: [&str; 26] = [
    "minecraft:axolotl",
    "minecraft:turtle",
    "minecraft:cod",
    "minecraft:salmon",
    "minecraft:tropical_fish",
    "minecraft:dolphin",
    "minecraft:squid",
    "minecraft:glow_squid",
    "minecraft:wolf",
    "minecraft:ocelot",
    "minecraft:parrot",
    "minecraft:fox",
    "minecraft:panda",
    "minecraft:polar_bear",
    "minecraft:horse",
    "minecraft:donkey",
    "minecraft:mule",
    "minecraft:skeleton_horse",
    "minecraft:zombie_horse",
    "minecraft:llama",
    "minecraft:trader_llama",
    "minecraft:camel",
    "minecraft:camel_husk",
    "minecraft:nautilus",
    "minecraft:zombie_nautilus",
    "minecraft:sulfur_cube",
];

/// What a pack's members share (`SpawnGroupData`).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Group {
    /// Members finished so far.
    count: i32,
    /// An axolotl group's two common variants.
    variants: Option<(i64, i64)>,
    /// A school's leader.
    leader: Option<Uuid>,
    /// A tropical fish school's variant.
    variant: Option<i64>,
    /// A wolf pack's or a skulk of foxes' variant.
    pack: Option<Value>,
    /// A herd's size and coat.
    herd: equine::offspring::Herd,
    /// The kind of a pack of rabbits.
    pub rabbit: Option<i64>,
    /// Whether a pack of zombies are babies.
    pub babies: Option<bool>,
    /// The effect of a pack of spiders, or that they have none.
    pub effect: Option<Option<i32>>,
}

/// Packs by the number their spawn gave them: what the group knew of them, and
/// those a section's turns changed.
#[derive(Clone, Default)]
pub struct Packs {
    known: Arc<HashMap<i64, Group>>,
    own: HashMap<i64, Group>,
}

/// The most packs remembered: one whose members wait longer for their first
/// tick than this many later packs begins anew.
const REMEMBERED: usize = 512;

impl Packs {
    /// What pack `number` shares so far, to change.
    pub fn group(&mut self, number: i64) -> &mut Group {
        let known = &self.known;
        let group = self.own.entry(number);
        group.or_insert_with(|| known.get(&number).cloned().unwrap_or_default())
    }

    pub fn changed(&self) -> bool {
        !self.own.is_empty()
    }

    /// Learns what `turns`, begun with these packs, changed of theirs: one only
    /// looked at may have changed beside it. Forgets all once they are more than
    /// are worth keeping.
    pub fn learn(&mut self, turns: Packs) {
        let Packs { known: before, own } = turns;
        let changed = own.into_iter().filter(|(n, g)| before.get(n) != Some(g));
        let changed: Vec<_> = changed.collect();
        // Given up first, so that alone these need no copy.
        drop(before);
        let known = Arc::make_mut(&mut self.known);
        known.extend(changed);
        if known.len() > REMEMBERED {
            known.clear();
        }
    }
}

/// `AgeableMob.finalizeSpawn` before `Mob`'s part, for a member of a pack
/// that finishes in its own tick: after its pack's first, a baby with the
/// pack's chance. A strider's group begins anew with each member, cubes
/// have no babies, and a frog draws for one it cannot be (`canBeABaby`).
pub fn ageable_member(t: &mut Turn) {
    if t.pack.is_none() || t.mob.body.data.get("age").is_none() {
        return;
    }
    let facts = t.level.facts;
    let chance = match facts.entities.name(t.type_id) {
        Some("minecraft:strider" | "minecraft:slime" | "minecraft:magma_cube") | None => return,
        Some("minecraft:rabbit") => 1.0,
        Some(_) => facts.animal.group_baby_chance as f64,
    };
    let grown = facts.entities.name(t.type_id) == Some("minecraft:frog");
    let Some(group) = t.group() else { return };
    let first = group.count == 0;
    group.count += 1;
    if !first && spawn::level_float(t) <= chance && !grown {
        t.mob.body.data.set_age(-24_000);
    }
}

/// The schools the packs made, by fish: its leader (None for a leader) and
/// the size it leads.
pub type Schools = HashMap<Uuid, School>;

/// One member's `finalizeSpawn` for `reason` on its turn, with its pack's
/// `group` (None for the first) and, for a tropical fish, the natural-spawn
/// kernel's school decision. Its pending reason is taken first.
pub fn finalize(
    t: &mut Turn,
    reason: &Atom,
    group: &mut Option<Group>,
    decision: Option<bool>,
    schools: &mut Schools,
) {
    let facts = t.level.facts;
    let name = facts
        .entities
        .name(t.type_id)
        .unwrap_or_default()
        .to_owned();
    match name.as_str() {
        "minecraft:axolotl" => axolotl(t, reason, group),
        "minecraft:turtle" => {
            let [x, y, z] = t.block();
            t.mob
                .body
                .data
                .set("home", Value::ivec3([x as i64, y as i64, z as i64]));
            ageable(t, reason, group, facts.animal.group_baby_chance as f64);
        }
        "minecraft:dolphin" => {
            t.mob.body.mob.living.air_supply = MAX_AIR;
            t.mob.body.pitch = 0.0;
            ageable(t, reason, group, water_chance(t));
        }
        "minecraft:squid" | "minecraft:glow_squid" => ageable(t, reason, group, water_chance(t)),
        "minecraft:tropical_fish" => tropical(t, reason, group, decision, schools),
        "minecraft:cod" | "minecraft:salmon" => {
            if name == "minecraft:salmon" {
                let n = t.int(95);
                let size = if n < 30 {
                    0
                } else if n < 80 {
                    1
                } else {
                    2
                };
                t.mob.body.data.set("size", Value::Int(size));
            }
            spawn::mob(t, reason);
            school(t, group, schools);
        }
        "minecraft:wolf" => {
            let g = group.get_or_insert_with(Group::default);
            wolf::pack(t, reason, &mut g.pack);
        }
        nautilus::NAUTILUS => {
            nautilus::spawned(t, false);
            ageable(t, reason, group, facts.animal.group_baby_chance as f64);
        }
        nautilus::ZOMBIE_NAUTILUS => {
            nautilus::spawned(t, true);
            // Its group's draws, which make it no baby.
            ageable(t, reason, group, facts.animal.group_baby_chance as f64);
            t.mob.body.data.set("age", Value::Int(0));
        }
        "minecraft:ocelot" | "minecraft:polar_bear" => ageable(t, reason, group, 1.0),
        "minecraft:sulfur_cube" => {
            ageable(t, reason, group, facts.animal.group_baby_chance as f64);
            sulfur_cube::spawn_size(t);
        }
        "minecraft:panda" => {
            panda::Panda::vary(t);
            ageable(t, reason, group, panda::BABIES);
        }
        "minecraft:fox" => {
            let g = group.get_or_insert_with(Group::default);
            fox::pack(t, reason, &mut g.pack, g.count);
            g.count += 1;
        }
        "minecraft:parrot" => {
            parrot::vary(t);
            spawn::mob(t, reason);
        }
        other => match equine::Breed::of(other) {
            Some(breed) => {
                let g = group.get_or_insert_with(Group::default);
                equine::offspring::finalize(breed, t, reason, &mut g.herd);
            }
            None => spawn::mob(t, reason),
        },
    }
}

fn water_chance(t: &Turn) -> f64 {
    t.level
        .facts
        .animal
        .water_ageable
        .get(&t.type_id)
        .map_or(0.0, |(chance, _)| *chance as f64)
}

/// `Axolotl.finalizeSpawn`: nothing for a bucket's release; else its
/// group's two common variants (drawn by the first), one of them its own,
/// a baby from the third member on, then `Mob`'s part.
fn axolotl(t: &mut Turn, reason: &Atom, group: &mut Option<Group>) {
    if reason.as_str() == "bucket" {
        return;
    }
    let g = group.get_or_insert_with(|| {
        let a = spawn::level_int(t, COMMONS.len() as i32) as usize;
        let b = spawn::level_int(t, COMMONS.len() as i32) as usize;
        Group {
            variants: Some((COMMONS[a], COMMONS[b])),
            ..Group::default()
        }
    });
    let (a, b) = g.variants.unwrap_or((0, 0));
    let i = spawn::level_int(t, 2);
    t.mob
        .body
        .data
        .set("variant", Value::Int(if i == 0 { a } else { b }));
    if g.count >= 2 {
        t.mob.body.data.set("age", Value::Int(-24_000));
    }
    g.count += 1;
    spawn::mob(t, reason);
}

/// `AgeableMob.finalizeSpawn`: after its group's first, a baby with the
/// group's chance; then `Mob`'s part.
fn ageable(t: &mut Turn, reason: &Atom, group: &mut Option<Group>, chance: f64) {
    let g = group.get_or_insert_with(Group::default);
    if g.count > 0 && spawn::level_float(t) <= chance {
        t.mob.body.data.set("age", Value::Int(-24_000));
    }
    spawn::mob(t, reason);
    g.count += 1;
}

/// `AbstractSchoolingFish.finalizeSpawn`'s group: the first leads, the
/// others follow it.
fn school(t: &mut Turn, group: &mut Option<Group>, schools: &mut Schools) {
    let me = t.uuid;
    match group {
        None => {
            *group = Some(Group {
                count: 1,
                leader: Some(me),
                ..Group::default()
            });
        }
        Some(g) => {
            if let Some(leader) = g.leader {
                schools.entry(me).or_default().leader = Some(leader);
                schools.entry(leader).or_default().school += 1;
            }
            g.count += 1;
        }
    }
}

/// `TropicalFish.finalizeSpawn`: `Mob`'s part and its school, then the
/// school's variant, or its own after the school decision (the kernel's,
/// else nine in ten from the level's random); a schooling first member
/// leads the school with its variant.
fn tropical(
    t: &mut Turn,
    reason: &Atom,
    group: &mut Option<Group>,
    decision: Option<bool>,
    schools: &mut Schools,
) {
    spawn::mob(t, reason);
    school(t, group, schools);
    let Some(g) = group.as_mut() else { return };
    if let Some(variant) = g.variant {
        t.mob.body.data.set("variant", Value::Int(variant));
        return;
    }
    let schooling = match decision {
        Some(d) => d,
        None => spawn::level_float(t) < crate::mobs::ai::fmath::f(0.9),
    };
    fish::spawn_variant(t, schooling);
    if schooling {
        g.leader = Some(t.uuid);
        g.count = 1;
        g.variant = t.mob.body.data.get("variant").and_then(Value::as_int);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pack_only_looked_at_keeps_what_changed_beside_it() {
        let mut group = Packs::default();
        let mut first = group.clone();
        first.group(1).count = 1;
        group.learn(first);

        // Two sections begin with the same packs.
        let (mut a, mut b) = (group.clone(), group.clone());
        a.group(1).count = 2;
        assert_eq!(b.group(1).count, 1);
        b.group(2).count = 5;
        group.learn(a);
        group.learn(b);
        assert_eq!(group.group(1).count, 2);
        assert_eq!(group.group(2).count, 5);
    }
}
