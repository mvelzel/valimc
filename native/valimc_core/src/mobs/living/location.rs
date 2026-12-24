//! `EnchantmentHelper.runLocationChangedEffects` of a mob or a stand: the
//! ice Frost Walker leaves about whoever wears it (VMC-097j). It runs as the
//! wearer comes to another block, lands, or changes what it wears. Soul
//! Speed's part, for its attributes and wear, is not run.

use super::enchant::{disk_positions, Action, BlockPredicate, Context, EntityView, Legacy};
use super::items;
use super::mob::{alive, Type};
use crate::mobs::ai::Effect;
use crate::mobs::combat::Rules;
use crate::mobs::level::{FluidKind, Level};
use crate::mobs::model::{NativeMob, Slot};
use crate::mobs::random::LegacyRandom;

/// `onChangedBlock` where the mob's block or equipment is another than when
/// this last ran, or it `landed`.
pub fn changed(
    rules: &Rules,
    ty: Type,
    mob: &mut NativeMob,
    level: &Level,
    landed: bool,
) -> Vec<Effect> {
    let block = mob.position.map(|v| v.floor() as i32);
    let worn = &mob.body.mob.equipment;
    let same = |(at, held): &([i32; 3], _)| *at == block && worn.same(held);
    if !landed && mob.body.mob.stood.as_ref().is_some_and(same) || !alive(&mob.body.mob) {
        return Vec::new();
    }
    let worn = worn.clone();
    mob.body.mob.stood = Some((block, worn.clone()));
    if worn.slots().iter().all(Option::is_none) {
        return Vec::new();
    }
    let this = EntityView {
        type_id: ty.id,
        on_ground: mob.body.on_ground,
        vehicle: mob.body.mob.riding.vehicle_id.is_some(),
        ..Default::default()
    };
    let ctx = Context {
        this: Some(&this),
        ..Default::default()
    };
    let engine = &rules.living.enchant;
    let mut out = Vec::new();
    for slot in Slot::ALL {
        let Some(stack) = worn.get(slot) else {
            continue;
        };
        let disks: Vec<(&str, i32)> = items::enchantments(stack)
            .into_iter()
            .filter(|(name, _)| engine.replaces_disk(name))
            .map(|(name, level)| (name, level as i32))
            .collect();
        if disks.is_empty() {
            continue;
        }
        let mut random = LegacyRandom::new(0);
        let mut draws = Legacy {
            random: &mut random,
            held: None,
        };
        let mut active = Vec::new();
        for action in
            engine.location_changed(rules.facts, slot, &disks, &mut active, &ctx, &mut draws)
        {
            replace(rules, level, mob.position, action, &mut out);
        }
    }
    out
}

/// `ReplaceDisk.apply`: the cells of the disk that pass its predicate now.
fn replace(rules: &Rules, level: &Level, at: [f64; 3], action: Action, out: &mut Vec<Effect>) {
    let Action::ReplaceDisk {
        radius,
        height,
        offset,
        predicate,
        state: (name, properties),
        ..
    } = action
    else {
        return;
    };
    let properties: Vec<(&str, &str)> = properties
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let Some(to) = rules.facts.blocks.state(&name, &properties) else {
        return;
    };
    for cell in disk_positions(at, offset, radius, height) {
        let Some(from) = level.block(cell) else {
            continue;
        };
        if predicate
            .as_ref()
            .is_none_or(|p| passes(rules, level, p, cell))
        {
            out.push(Effect::Freeze { cell, from, to });
        }
    }
}

/// `BlockPredicate.test`; `unobstructed` is the owner's, as it sets the block.
fn passes(rules: &Rules, level: &Level, predicate: &BlockPredicate, cell: [i32; 3]) -> bool {
    let blocks = &rules.facts.blocks;
    let at = |offset: &[i32; 3]| level.block(std::array::from_fn(|a| cell[a] + offset[a]));
    match predicate {
        BlockPredicate::AllOf(all) => all.iter().all(|p| passes(rules, level, p, cell)),
        BlockPredicate::Tag(offset, tag) => at(offset)
            .and_then(|s| blocks.block_id(s))
            .is_some_and(|id| rules.facts.block_tag(id, tag)),
        BlockPredicate::Blocks(offset, names) => at(offset)
            .and_then(|s| blocks.block_id(s))
            .is_some_and(|id| names.iter().any(|n| blocks.id(n) == Some(id))),
        BlockPredicate::Fluids(offset, names) => at(offset).is_some_and(|s| {
            let kind = match level.fluid_of(s) {
                FluidKind::Water => "water",
                FluidKind::Lava => "lava",
                FluidKind::Empty => return false,
            };
            let flowing = if level.source(s) { "" } else { "flowing_" };
            names
                .iter()
                .any(|n| n.strip_prefix("minecraft:") == Some(&format!("{flowing}{kind}")))
        }),
        BlockPredicate::Unobstructed => true,
    }
}
