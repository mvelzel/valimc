//! An action as `Valimc.Living.Enchant` names it, for the owner of the entity in Elixir.

use super::*;
use crate::mobs::term::{Map, Value};

fn text(text: &str) -> Value {
    Value::Binary(text.as_bytes().to_vec())
}

fn int(value: impl Into<i64>) -> Value {
    Value::Int(value.into())
}

fn float(value: f32) -> Value {
    Value::Float(value.into())
}

fn provider(p: &FloatProvider) -> Value {
    let all = |kind: &'static str, values: &[f32]| {
        let values = values.iter().map(|v| float(*v)).collect();
        Value::tuple([Value::atom(kind), Value::List(values)])
    };
    match p {
        FloatProvider::Constant(v) => float(*v),
        FloatProvider::Uniform(min, max) => Value::tuple([float(*min), float(*max)]),
        FloatProvider::ClampedNormal(n) => all("clamped_normal", n),
        FloatProvider::Trapezoid(t) => all("trapezoid", t),
    }
}

fn particles(p: &Particles) -> Value {
    let position = |(in_box, offset, scale): (bool, f32, f32)| {
        Value::tuple([Value::bool(in_box), float(offset), float(scale)])
    };
    let velocity =
        |(scale, base): &(f32, FloatProvider)| Value::tuple([float(*scale), provider(base)]);
    Value::Map(Map::from_atoms([
        ("particle", int(p.particle as i64)),
        ("horizontal", position(p.horizontal)),
        ("vertical", position(p.vertical)),
        ("horizontal_velocity", velocity(&p.horizontal_velocity)),
        ("vertical_velocity", velocity(&p.vertical_velocity)),
        ("speed", provider(&p.speed)),
    ]))
}

fn answers(answers: &[Answer]) -> Value {
    let answer = |(number, level, holds): &Answer| {
        Value::tuple([int(*number as i64), int(*level), Value::bool(*holds)])
    };
    Value::List(answers.iter().map(answer).collect())
}

/// Answers as `Valimc.Living.Enchant.answers/3` gives them; None for anything else.
pub fn read_answers(value: &Value) -> Option<Vec<Answer>> {
    let answer = |value: &Value| {
        let [number, level, holds] = value.as_tuple_n::<3>()?;
        let number = usize::try_from(number.as_int()?).ok()?;
        Some((number, level.as_int()? as i32, holds.as_bool()?))
    };
    value.as_list()?.iter().map(answer).collect()
}

impl EntityView {
    /// As `Valimc.Living.Enchant.entity/1` gives it.
    pub fn value(&self) -> Value {
        let pairs = |pairs: Vec<(i64, i64)>| {
            let pair = |(a, b)| Value::tuple([Value::Int(a), Value::Int(b)]);
            Value::List(pairs.into_iter().map(pair).collect())
        };
        let effects = self.effects.iter().map(|(id, n)| (*id as i64, *n as i64));
        let worn = self
            .equipment
            .iter()
            .map(|(slot, id)| (*slot as i64, *id as i64));
        Value::Map(Map::from_atoms([
            ("type_id", int(self.type_id)),
            ("on_ground", Value::bool(self.on_ground)),
            ("in_water", Value::bool(self.in_water)),
            ("fall_flying", Value::bool(self.fall_flying)),
            ("flying", Value::bool(self.flying)),
            ("vehicle", Value::bool(self.vehicle)),
            ("can_see_sky", Value::bool(self.can_see_sky)),
            ("affected_by", Value::or_nil(self.affected_by, int)),
            ("horizontal_speed", Value::Float(self.horizontal_speed)),
            ("fall_distance", Value::Float(self.fall_distance)),
            ("tick_count", int(self.tick_count)),
            ("state", int(self.state)),
            ("effects", pairs(effects.collect())),
            ("equipment", pairs(worn.collect())),
            (
                "player",
                Value::or_nil(self.player.as_ref(), |(mode, food)| {
                    Value::tuple([text(mode), int(*food)])
                }),
            ),
            ("answers", answers(&self.answers)),
        ]))
    }

    /// `value` read back; None for anything else.
    pub fn of(value: &Value) -> Option<EntityView> {
        let map = value.as_map()?;
        let flag = |key: &str| map.get_atom(key)?.as_bool();
        let number = |key: &str| map.get_atom(key)?.as_number();
        let whole = |key: &str| map.get_atom(key)?.as_int();
        let pairs = |key: &str| -> Option<Vec<(i64, i64)>> {
            let pair = |pair: &Value| {
                let [a, b] = pair.as_tuple_n::<2>()?;
                Some((a.as_int()?, b.as_int()?))
            };
            map.get_atom(key)?.as_list()?.iter().map(pair).collect()
        };
        let player = map.get_atom("player").and_then(Value::as_tuple_n::<2>);
        Some(EntityView {
            type_id: whole("type_id")? as u16,
            on_ground: flag("on_ground")?,
            in_water: flag("in_water")?,
            fall_flying: flag("fall_flying")?,
            flying: flag("flying")?,
            vehicle: flag("vehicle")?,
            can_see_sky: flag("can_see_sky")?,
            affected_by: whole("affected_by").map(|id| id as u16),
            horizontal_speed: number("horizontal_speed")?,
            fall_distance: number("fall_distance")?,
            tick_count: whole("tick_count")? as i32,
            state: whole("state")? as u8,
            effects: pairs("effects")?
                .into_iter()
                .map(|(a, b)| (a as i32, b as i32))
                .collect(),
            equipment: pairs("equipment")?
                .into_iter()
                .map(|(a, b)| (a as u8, b as i32))
                .collect(),
            player: match player {
                Some([mode, food]) => {
                    let mode = String::from_utf8(mode.as_binary()?.to_vec()).ok()?;
                    Some((mode, food.as_int()? as i32))
                }
                None => None,
            },
            answers: map
                .get_atom("answers")
                .map_or(Some(Vec::new()), read_answers)?,
        })
    }
}

impl Action {
    pub fn value(&self) -> Value {
        match self {
            Action::MobEffect {
                effect,
                ticks,
                amplifier,
            } => Value::tuple([
                Value::atom("mob_effect"),
                text(effect),
                int(*ticks),
                int(*amplifier),
            ]),
            Action::Ignite(seconds) => Value::tuple([Value::atom("ignite"), float(*seconds)]),
            Action::Damage(amount, damage_type) => {
                Value::tuple([Value::atom("damage"), float(*amount), text(damage_type)])
            }
            Action::ItemDamage(n) => Value::tuple([Value::atom("item_damage"), int(*n)]),
            Action::Exhaustion(amount) => Value::tuple([Value::atom("exhaustion"), float(*amount)]),
            Action::Impulse(direction, scale, magnitude) => Value::tuple([
                Value::atom("impulse"),
                Value::vec3(*direction),
                Value::vec3(*scale),
                float(*magnitude),
            ]),
            Action::Sound(name, volume, pitch) => Value::tuple([
                Value::atom("sound"),
                text(name),
                float(*volume),
                float(*pitch),
            ]),
            Action::Particles(p) => Value::tuple([Value::atom("particles"), particles(p)]),
            Action::Summon(types, team) => Value::tuple([
                Value::atom("summon"),
                Value::List(types.iter().map(|t| text(t)).collect()),
                Value::bool(*team),
            ]),
            Action::Explode(number, radius, knockback) => Value::tuple([
                Value::atom("explode"),
                int(*number as i64),
                float(*radius),
                Value::or_nil(*knockback, float),
            ]),
            Action::Place {
                placer,
                offset,
                disk,
                event,
            } => Value::tuple([
                Value::atom("place"),
                Value::Map(Map::from_atoms([
                    ("placer", int(*placer as i64)),
                    ("offset", Value::ivec3(offset.map(i64::from))),
                    (
                        "disk",
                        Value::or_nil(*disk, |(radius, height)| {
                            Value::tuple([int(radius), int(height)])
                        }),
                    ),
                    ("event", Value::or_nil(event.as_deref(), text)),
                ])),
            ]),
            Action::Function(name) => Value::tuple([Value::atom("function"), text(name)]),
            Action::AddModifier(attribute, id, amount, operation) => Value::tuple([
                Value::atom("add_modifier"),
                text(attribute),
                text(id),
                float(*amount),
                int(*operation),
            ]),
            Action::RemoveModifier(attribute, id) => {
                Value::tuple([Value::atom("remove_modifier"), text(attribute), text(id)])
            }
        }
    }
}
