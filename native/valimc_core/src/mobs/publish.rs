//! What a native mob's owner is given of it (VMC-081d): the store keeps a
//! routing entry and a row of what its readers read (`NativeBody`), and the
//! tick hands back only what changed. A mob's state splits into its
//! physical part (`Physical`: position, rotations, motion and ground, which
//! the owner mirrors into the entry and its view whenever it changes), its
//! row's other fields (`RowKey`, which the owner is given again only when
//! one of them changes), what observers are shown (`Shown`, kept on the
//! slot) and its record (the section's cut).

use super::combat::Rules;
use super::living::body as living_body;
use super::living::mob::{self as living_mob, Type};
use super::model::{Attributes, Equipment, FamilyData, LeashHolder, NativeMob};
use super::sensing::Ref;
use super::term::Value;

/// A mob's physical state: what the owner's entry and view mirror.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Physical {
    pub position: [f64; 3],
    pub yaw: f64,
    pub pitch: f64,
    pub head_yaw: f64,
    pub velocity: [f64; 3],
    pub on_ground: bool,
}

impl Physical {
    pub fn of(mob: &NativeMob) -> Physical {
        let b = &mob.body;
        Physical {
            position: mob.position,
            yaw: b.yaw,
            pitch: b.pitch,
            head_yaw: b.head_yaw,
            velocity: b.velocity,
            on_ground: b.on_ground,
        }
    }

    /// Equal as Elixir's `==` compares the floats the owner holds (`0.0 ==
    /// -0.0`), so a turn that changed nothing reports nothing.
    pub fn same(&self, other: &Physical) -> bool {
        let eq = |a: f64, b: f64| a == b;
        self.position
            .iter()
            .zip(other.position)
            .all(|(&a, b)| eq(a, b))
            && eq(self.yaw, other.yaw)
            && eq(self.pitch, other.pitch)
            && eq(self.head_yaw, other.head_yaw)
            && self
                .velocity
                .iter()
                .zip(other.velocity)
                .all(|(&a, b)| eq(a, b))
            && self.on_ground == other.on_ground
    }
}

/// The attributes a row carries: knockback resistance, step height,
/// gravity (their values) and explosion knockback resistance (its base).
pub const ROW_ATTRIBUTES: [&str; 3] = [
    "minecraft:knockback_resistance",
    "minecraft:step_height",
    "minecraft:gravity",
];

/// A row's fields beside the physical ones, what is shown and the idle
/// time (which its owner reads from the section when it needs it).
#[derive(Clone, Debug, PartialEq)]
pub struct RowKey {
    pub alive: bool,
    pub dimensions: [f64; 3],
    pub custom_name: Option<Value>,
    pub preserved: Option<Vec<u8>>,
    pub portal_cooldown: i32,
    pub persistent: bool,
    pub from_bucket: bool,
    pub in_water: bool,
    pub killed_by: Option<[u8; 16]>,
    pub recent: bool,
    pub data: FamilyData,
    pub target: Option<Ref>,
    /// Who hurt it last, as long as it remembers (`getLastHurtByMob`).
    pub attacker: Option<[u8; 16]>,
    /// `ROW_ATTRIBUTES`' values, then the explosion knockback resistance.
    pub attributes: [f64; 4],
    /// The overrides and equipment those come from: while the mob holds the
    /// very same, so are its attributes.
    sources: (Attributes, Equipment),
    pub death: bool,
    pub no_ai: bool,
    pub leash: Option<(LeashHolder, Option<i32>, bool)>,
    /// The players riding it, in order.
    pub players: Vec<([u8; 16], i32)>,
    /// The first of them drives it.
    pub driven: bool,
}

/// Whether a mob's mind was hurt in the last two ticks (or is new): what
/// the row's `recent` says.
pub fn recent(mob: &NativeMob) -> bool {
    let mind = mob.body.mob.ai.as_ref();
    match (mind, mind.and_then(|m| m.state.as_ref())) {
        (None, _) => false,
        (Some(_), None) => true,
        (Some(_), Some(s)) => match s.hurt_by {
            Some((_, at)) => at >= s.tick - 2,
            None => s.tick <= 2,
        },
    }
}

fn target(mob: &NativeMob) -> Option<Ref> {
    mob.body
        .mob
        .ai
        .as_ref()
        .and_then(|m| m.state.as_ref())
        .and_then(|s| s.target)
}

/// Who hurt it last (`getLastHurtByMob`).
pub fn attacker(m: &crate::mobs::model::Mob) -> Option<[u8; 16]> {
    let state = m.ai.as_ref().and_then(|mind| mind.state.as_ref());
    m.hurt_by
        .or_else(|| state.and_then(|s| s.hurt_by).map(|(by, _)| by.uuid))
}

fn from_bucket(data: &FamilyData) -> bool {
    data.get("from_bucket").and_then(Value::as_bool) == Some(true)
}

fn attributes(rules: &Rules, ty: Type, mob: &NativeMob) -> [f64; 4] {
    let value = |name: &str| {
        rules.facts.attributes.id(name).map_or(0.0, |id| {
            living_mob::value(rules.living, rules.facts, ty, &mob.body.mob, id)
        })
    };
    [
        value(ROW_ATTRIBUTES[0]),
        value(ROW_ATTRIBUTES[1]),
        value(ROW_ATTRIBUTES[2]),
        rules
            .facts
            .attributes
            .id("minecraft:explosion_knockback_resistance")
            .map_or(0.0, |id| {
                living_mob::base(rules.living, rules.facts, ty, &mob.body.mob.attributes, id)
            }),
    ]
}

fn leash(mob: &NativeMob) -> Option<(LeashHolder, Option<i32>, bool)> {
    mob.body
        .mob
        .leash
        .as_ref()
        .map(|l| (l.holder.clone(), l.id, l.restored))
}

fn players(mob: &NativeMob) -> impl Iterator<Item = ([u8; 16], i32)> + '_ {
    let riders = mob.body.mob.riding.passengers.iter();
    riders.filter(|p| p.player).map(|p| (p.uuid, p.id))
}

impl RowKey {
    pub fn of(rules: &Rules, ty: Type, mob: &NativeMob) -> RowKey {
        let body = &mob.body;
        let m = &body.mob;
        RowKey {
            alive: living_mob::alive(m),
            dimensions: living_body::dimensions(rules, ty, body),
            custom_name: body.custom_name.clone(),
            preserved: body.preserved.clone(),
            portal_cooldown: body.portal_cooldown,
            persistent: m.persistent,
            from_bucket: from_bucket(&body.data),
            in_water: m.motion.water > 0.0,
            killed_by: m.hurt_by_player,
            recent: recent(mob),
            data: body.data.clone(),
            target: target(mob),
            attacker: attacker(m),
            attributes: attributes(rules, ty, mob),
            sources: (m.attributes.clone(), m.equipment.clone()),
            death: m.death.is_some(),
            no_ai: m.no_ai,
            leash: leash(mob),
            players: players(mob).collect(),
            driven: m.riding.driven.is_some(),
        }
    }

    /// Whether `mob`'s row is still this one (without building it).
    pub fn matches(&self, rules: &Rules, ty: Type, mob: &NativeMob) -> bool {
        let body = &mob.body;
        let m = &body.mob;
        self.alive == living_mob::alive(m)
            && self.portal_cooldown == body.portal_cooldown
            && self.persistent == m.persistent
            && self.in_water == (m.motion.water > 0.0)
            && self.killed_by == m.hurt_by_player
            && self.death == m.death.is_some()
            && self.no_ai == m.no_ai
            && self.recent == recent(mob)
            && self.target == target(mob)
            && self.attacker == attacker(m)
            && self.custom_name == body.custom_name
            && self.preserved == body.preserved
            && settled_eq(&self.data, &body.data)
            && self.from_bucket == from_bucket(&body.data)
            && self.leash.as_ref().map(|(h, i, r)| (h, *i, *r))
                == m.leash.as_ref().map(|l| (&l.holder, l.id, l.restored))
            && self.dimensions == living_body::dimensions(rules, ty, body)
            && (self.sources.0.same(&m.attributes) && self.sources.1.same(&m.equipment)
                || self.attributes == attributes(rules, ty, mob))
            && self.driven == m.riding.driven.is_some()
            && self.players.iter().copied().eq(players(mob))
    }
}

/// Family data as its owner's row needs it (VMC-081j): equal but for the
/// tick counters (`record::COUNTERS`: an age, an egg timer, a creeper's
/// swell), which count only by their sign. The owner never reads a
/// counter's value from a row (records and what observers see come from
/// the section), so a counter counting on sends no row; one crossing zero
/// (a baby grown up) does.
fn settled_eq(row: &FamilyData, now: &FamilyData) -> bool {
    if row.same(now) {
        return true;
    }
    let (a, b) = (row.fields(), now.fields());
    a.len() == b.len()
        && a.iter().zip(b).all(|((ka, va), (kb, vb))| {
            ka == kb
                && match (va, vb) {
                    (Value::Int(x), Value::Int(y))
                        if super::record::COUNTERS.contains(&ka.as_str()) =>
                    {
                        x.signum() == y.signum()
                    }
                    _ => va == vb,
                }
        })
}

/// Whether observers were last shown `shown` of the mob (`Body.shown/1`
/// unchanged), without cloning its equipment.
pub fn shows(rules: &Rules, ty: Type, mob: &NativeMob, shown: &living_body::Shown) -> bool {
    let body = &mob.body;
    shown.link == living_body::link(&body.mob)
        && shown.vehicle == body.mob.riding.vehicle_id
        && shown
            .passengers
            .iter()
            .copied()
            .eq(body.mob.riding.passengers.iter().map(|p| p.id))
        && (shown.attributes.same(&body.mob.attributes) || shown.attributes == body.mob.attributes)
        && (shown.equipment.same(&body.mob.equipment) || shown.equipment == body.mob.equipment)
        && living_body::has_values(rules, ty, body, &shown.values)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mobs::term::Atom;

    fn data(egg: i64, variant: i64) -> FamilyData {
        FamilyData::new(vec![
            (Atom::new("egg_time"), Value::Int(egg)),
            (Atom::new("variant"), Value::Int(variant)),
        ])
        .unwrap()
    }

    #[test]
    fn a_row_keeps_its_data_while_counters_only_count_on() {
        assert!(settled_eq(&data(100, 2), &data(99, 2)));
        // Crossing zero, or a field that is no counter: a new row.
        assert!(!settled_eq(&data(100, 2), &data(0, 2)));
        assert!(!settled_eq(&data(100, 2), &data(100, 3)));
    }
}
