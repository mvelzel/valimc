//! What mobs ask of the enchantment engine (`super::enchant`) about a hit:
//! the protection and immunity their equipment gives, an attack's damage and
//! knockback after the weapon's enchantments, what a weapon leaves of armour,
//! and what an item's enchantments leave of its wear.

use super::super::combat::{Attacker, Hit};
use super::super::facts::MobFacts;
use super::super::model::{Equipment, Slot};
use super::super::term::Value;
use super::enchant::{Answer, Context, Draws, EntityView, Own, ValueHook};
use super::facts::LivingFacts;
use super::items;

/// Everyone in a hit, as requirements read them (`Enchantment.damageContext`).
#[derive(Default)]
pub struct Parties {
    pub this: Option<EntityView>,
    pub attacker: Option<EntityView>,
    pub direct: Option<EntityView>,
    /// The damage type and whether its source deals it itself.
    pub damage: Option<(u16, bool)>,
    pub thundering: bool,
}

impl Parties {
    /// `hit` on `victim`.
    pub fn new(mob: &MobFacts, victim: EntityView, hit: &Hit) -> Self {
        let own = |a: &Attacker| hit.attacker.as_ref().is_some_and(|b| a.uuid == b.uuid);
        let view = |a: &Attacker| match &hit.seen {
            Some(seen) if own(a) => (**seen).clone(),
            _ => EntityView {
                type_id: mob.entities.ids.get(&a.entity_type).copied().unwrap_or(0),
                player: a.player.then(|| ("survival".to_owned(), 20)),
                ..Default::default()
            },
        };
        let direct = match (&hit.attacker, &hit.direct) {
            (Some(a), Some(d)) => a.uuid == d.uuid,
            _ => false,
        };
        Parties {
            this: Some(victim),
            attacker: hit.attacker.as_ref().map(view),
            direct: hit.direct.as_ref().map(view),
            damage: Some((hit.source, direct)),
            thundering: hit.weather.0,
        }
    }

    /// Damage type `source` from nothing.
    pub fn alone(source: u16) -> Self {
        Parties {
            damage: Some((source, false)),
            ..Default::default()
        }
    }

    pub fn source(&self) -> u16 {
        self.damage.map_or(0, |(source, _)| source)
    }

    pub fn context(&self) -> Context<'_> {
        Context {
            this: self.this.as_ref(),
            attacker: self.attacker.as_ref(),
            direct: self.direct.as_ref(),
            damage: self.damage,
            thundering: self.thundering,
            answers: self.this.as_ref().map_or(&[], |this| &this.answers),
            ..Default::default()
        }
    }

    /// `context` as the attacker's enchantments ask in it.
    pub fn striking(&self) -> Context<'_> {
        Context {
            answers: self.attacker.as_ref().map_or(&[], |a| &a.answers),
            ..self.context()
        }
    }
}

/// A stack's enchantments, as the engine takes them.
pub fn levels(stack: &Value) -> Vec<(&str, i32)> {
    items::enchantments(stack)
        .into_iter()
        .map(|(name, level)| (name, level as i32))
        .collect()
}

/// Each piece's enchantments that work where it is worn or held.
fn worn<'a>(
    facts: &'a LivingFacts,
    equipment: &'a Equipment,
) -> impl Iterator<Item = Vec<(&'a str, i32)>> {
    Slot::ALL.into_iter().filter_map(move |slot| {
        let mut levels = levels(equipment.get(slot)?);
        levels.retain(|(name, _)| facts.enchant.in_slot(name, slot));
        (!levels.is_empty()).then_some(levels)
    })
}

/// `EnchantmentHelper.getDamageProtection`: the protection points of the
/// equipment in the hit.
pub fn protection(
    facts: &LivingFacts,
    mob: &MobFacts,
    equipment: &Equipment,
    hit: &Parties,
) -> f64 {
    let (context, mut draws) = (hit.context(), Own::default());
    let points = worn(facts, equipment).fold(0.0, |points, levels| {
        let hook = ValueHook::DamageProtection;
        facts
            .enchant
            .value(mob, hook, &levels, &context, &mut draws, points)
    });
    points as f64
}

/// `EnchantmentHelper.isImmuneToDamage` (Frost Walker on hot floors).
pub fn immune(facts: &LivingFacts, mob: &MobFacts, equipment: &Equipment, hit: &Parties) -> bool {
    let (context, mut draws) = (hit.context(), Own::default());
    worn(facts, equipment).any(|levels| facts.enchant.immune(mob, &levels, &context, &mut draws))
}

/// `value` after what a weapon's enchantments `levels` do in the hit
/// (`modifyDamage`, `modifyKnockback`, `modifyArmorEffectiveness`). Float.
pub fn weapon(
    facts: &LivingFacts,
    mob: &MobFacts,
    hook: ValueHook,
    levels: &[(&str, i32)],
    hit: &Parties,
    value: f64,
) -> f64 {
    let mut draws = Own::default();
    facts
        .enchant
        .value(mob, hook, levels, &hit.striking(), &mut draws, value as f32) as f64
}

/// `EnchantmentHelper.processDurabilityChange`: what is left of `cost`
/// points of wear on `item`, with the answers to its enchantments' questions; a
/// repair is as it is.
pub fn wear(
    facts: &LivingFacts,
    mob: &MobFacts,
    levels: &[(&str, i32)],
    (item, answers): (i32, &[Answer]),
    cost: i32,
    draws: &mut dyn Draws,
) -> i32 {
    if cost <= 0 {
        return cost;
    }
    let context = Context {
        tool: Some(item),
        answers,
        ..Default::default()
    };
    let hook = ValueHook::ItemDamage;
    facts
        .enchant
        .value(mob, hook, levels, &context, draws, cost as f32) as i32
}
