//! What a mob section's owner gets of its mobs: rows, events and effects
//! as terms.

use super::*;

const NATIVE_BODY: &str = "Elixir.Valimc.Entity.NativeBody";

thread_local! {
    static SEEDS: Cell<u64> = Cell::new({
        use std::hash::{BuildHasher, Hasher};
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u64(0x5EED);
        h.finish() | 1
    });
}

/// A sound's seed (the client's), as the Elixir's `:crypto` draw.
pub(crate) fn seed() -> i64 {
    SEEDS.with(|s| {
        let mut x = s.get();
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        s.set(x);
        x as i64
    })
}

pub(super) fn damage_name(rules: &Rules, id: u16) -> Value {
    let name = &rules.facts.damage_types.types[id as usize].name;
    Value::Atom(valimc_core::mobs::term::Atom::new(
        name.strip_prefix("minecraft:").unwrap_or(name),
    ))
}

/// An event as `Body.event_packet/3` takes it.
pub(super) fn event(rules: &Rules, e: &Event) -> Value {
    let int = |i: Option<i32>| i.map_or(NIL, |i| Value::Int(i as i64));
    match e {
        Event::Entity(n) => Value::tuple([Value::atom("event"), Value::Int(*n as i64)]),
        Event::Damage {
            source,
            cause,
            direct,
        } => Value::Tuple(vec![
            Value::atom("damage"),
            damage_name(rules, *source),
            int(*cause),
            int(*direct),
            NIL,
        ]),
        Event::Killed => Value::tuple([Value::atom("damage"), Value::atom("generic_kill")]),
        Event::Sound {
            sound,
            source,
            volume,
            pitch,
        } => Value::Tuple(vec![
            Value::atom("sound"),
            match sound {
                SoundRef::Name(n) => Value::Binary(n.as_bytes().to_vec()),
                SoundRef::Id(i) => Value::Int(*i as i64),
            },
            Value::Int(*source as i64),
            Value::Float(*volume),
            Value::Float(*pitch),
            Value::Int(seed()),
        ]),
        Event::Cue(cue) => cue.value(seed()),
        Event::Other(v) => v.clone(),
    }
}

pub(crate) fn events_value(rules: &Rules, events: &[Event]) -> Value {
    Value::List(events.iter().map(|e| event(rules, e)).collect())
}

pub(crate) fn effect(rules: &Rules, e: &Effect) -> Option<Value> {
    let cell = |c: &[i32; 3]| Value::ivec3([c[0].into(), c[1].into(), c[2].into()]);
    Some(match e {
        Effect::Trample(c) => Value::tuple([Value::atom("trample"), cell(c)]),
        Effect::Douse(c) => Value::tuple([Value::atom("douse"), cell(c)]),
        Effect::CrackIce(c) => Value::tuple([Value::atom("crack"), cell(c)]),
        Effect::CrackEgg(c, s) => {
            Value::tuple([Value::atom("crack_egg"), cell(c), Value::Int(*s as i64)])
        }
        Effect::LightOre(c, s) => {
            Value::tuple([Value::atom("light_ore"), cell(c), Value::Int(*s as i64)])
        }
        Effect::Ai(e) => return mob_section_level::effect(rules.facts, e),
        Effect::Raw(v) => v.clone(),
    })
}

pub(super) fn uuid_value(u: &[u8; 16]) -> Value {
    Value::Binary(u.to_vec())
}

pub(super) fn reference(r: &valimc_core::mobs::sensing::Ref) -> Value {
    use valimc_core::mobs::sensing::Kind;
    let kind = match r.kind {
        Kind::Player => "player",
        Kind::Mob => "mob",
        Kind::Item => "item",
    };
    Value::tuple([Value::atom(kind), Value::Binary(r.uuid.to_vec())])
}

/// `Body.shown/1` as a term: `{values, synced, equipment, link, passengers,
/// vehicle}`.
pub(super) fn shown_value(rules: &Rules, ty: Type, shown: &living_body::Shown) -> Value {
    let values = shown
        .values
        .iter()
        .map(|(k, v, d)| Value::Tuple(vec![Value::Atom(k.clone()), v.clone(), d.clone()]))
        .collect();
    let synced = living_mob::synced(rules.living, rules.facts, ty, &shown.attributes)
        .into_iter()
        .map(|s| {
            Value::tuple([
                Value::Int(s.id as i64),
                Value::Float(s.base),
                Value::List(
                    s.modifiers
                        .iter()
                        .map(|m| {
                            Value::tuple([
                                Value::Binary(m.id.as_bytes().to_vec()),
                                match m.amount {
                                    valimc_core::mobs::model::Number::Int(i) => Value::Int(i),
                                    valimc_core::mobs::model::Number::Float(f) => Value::Float(f),
                                },
                                Value::Int(m.operation as i64),
                            ])
                        })
                        .collect(),
                ),
            ])
        })
        .collect();
    let equipment = EquipSlot::ALL
        .into_iter()
        .filter_map(|s| Some((Value::atom(s.name()), shown.equipment.get(s)?.clone())))
        .collect();
    Value::tuple([
        Value::List(values),
        Value::List(synced),
        Value::Map(Map::from_pairs(equipment).unwrap_or_default()),
        shown.link.map_or(NIL, |l| Value::Int(l as i64)),
        Value::List(
            shown
                .passengers
                .iter()
                .map(|&p| Value::Int(p as i64))
                .collect(),
        ),
        shown.vehicle.map_or(NIL, |v| Value::Int(v as i64)),
    ])
}

/// A mob's row (`%NativeBody{}`); `shown` nil where observers saw the same
/// (unless `fresh`: a new entry's). The slot remembers it as what its
/// owner's store holds (`publish::RowKey`), so a tick reports it again only
/// once it changes.
pub(crate) fn row(rules: &Rules, slot: &mut Slot, fresh: bool) -> Value {
    let Some(ty) = rules.of(&slot.mob.body.entity_type) else {
        return NIL;
    };
    let shown = living_body::shown(rules, ty, &slot.mob.body);
    let shown_value = if !fresh && slot.shown.as_ref() == Some(&shown) {
        NIL
    } else {
        let v = shown_value(rules, ty, &shown);
        slot.shown = Some(shown);
        v
    };
    let key = valimc_core::mobs::publish::RowKey::of(rules, ty, &slot.mob);
    let mob = &slot.mob;
    let body = &mob.body;
    let m = &body.mob;
    let state = m.ai.as_ref().and_then(|mind| mind.state.as_ref());
    let data = Map::from_pairs(
        key.data
            .fields()
            .iter()
            .map(|(k, v)| (Value::Atom(k.clone()), v.clone()))
            .collect(),
    )
    .unwrap_or_default();
    // A dragon's boss bar reads its health (`Arena.sync_bar/2`); its row
    // changes every tick its actor runs.
    let mut data = data;
    if tick::dragon(mob) {
        let h = &m.living.health;
        data.insert_atom(
            "health",
            Value::tuple([Value::Float(h.value), Value::Float(h.maximum)]),
        );
    }
    let mut map = Map::with_capacity(31);
    map.insert_atom("__struct__", Value::atom(NATIVE_BODY));
    map.insert_atom("type", Value::Binary(body.entity_type.as_bytes().to_vec()));
    map.insert_atom("yaw", Value::Float(body.yaw));
    map.insert_atom("pitch", Value::Float(body.pitch));
    map.insert_atom("head_yaw", Value::Float(body.head_yaw));
    map.insert_atom("velocity", Value::vec3(body.velocity));
    map.insert_atom("on_ground", Value::bool(body.on_ground));
    map.insert_atom("no_gravity", Value::bool(body.no_gravity));
    map.insert_atom("alive", Value::bool(key.alive));
    map.insert_atom("dimensions", Value::vec3(key.dimensions));
    map.insert_atom("custom_name", key.custom_name.clone().unwrap_or(NIL));
    map.insert_atom(
        "preserved",
        key.preserved.clone().map_or(NIL, Value::Binary),
    );
    map.insert_atom("portal_cooldown", Value::Int(key.portal_cooldown as i64));
    map.insert_atom("persistent", Value::bool(key.persistent));
    map.insert_atom("from_bucket", Value::bool(key.from_bucket));
    map.insert_atom("shown", shown_value);
    map.insert_atom("in_water", Value::bool(key.in_water));
    map.insert_atom(
        "killed_by",
        key.killed_by.map_or(NIL, |u| {
            Value::tuple([Value::atom("player"), uuid_value(&u)])
        }),
    );
    map.insert_atom("recent", Value::bool(key.recent));
    map.insert_atom("data", Value::Map(data));
    map.insert_atom("attacker", key.attacker.map_or(NIL, |u| uuid_value(&u)));
    map.insert_atom("target", key.target.as_ref().map_or(NIL, reference));
    map.insert_atom("knockback_resistance", Value::Float(key.attributes[0]));
    map.insert_atom("step_height", Value::Float(key.attributes[1]));
    map.insert_atom("gravity", Value::Float(key.attributes[2]));
    map.insert_atom("explosion_resistance", Value::Float(key.attributes[3]));
    map.insert_atom("death", Value::bool(key.death));
    map.insert_atom("no_ai", Value::bool(key.no_ai));
    map.insert_atom("idle", state.map_or(NIL, |s| Value::Int(s.no_action)));
    map.insert_atom(
        "leash",
        Value::or_nil(key.leash.as_ref(), |(holder, id, restored)| {
            use valimc_core::mobs::model::LeashHolder;
            let holder = match holder {
                LeashHolder::Player(u) => Value::tuple([Value::atom("player"), uuid_value(u)]),
                LeashHolder::Mob(u) => Value::tuple([Value::atom("mob"), uuid_value(u)]),
                LeashHolder::Knot([x, y, z]) => Value::tuple([
                    Value::atom("knot"),
                    Value::ivec3([(*x).into(), (*y).into(), (*z).into()]),
                ]),
            };
            Map::from_atoms([
                ("holder", holder),
                ("id", Value::or_nil(*id, |i| Value::Int(i as i64))),
                ("restored", Value::bool(*restored)),
            ])
            .into()
        }),
    );
    let players = key.players.iter().map(|(uuid, id)| {
        Value::tuple([
            uuid_value(uuid),
            Value::Int((*id).into()),
            Value::atom("player"),
        ])
    });
    map.insert_atom("players", Value::List(players.collect()));
    map.insert_atom("driven", Value::bool(key.driven));
    slot.row = Some(Box::new(key));
    Value::Map(map)
}

/// `{id, position, row}` of mob `id`.
pub(crate) fn placed<'a>(
    env: Env<'a>,
    rules: &Rules,
    section: &mut MobSection,
    id: i32,
    fresh: bool,
) -> NifResult<Term<'a>> {
    let slot = section.peek_mut(id).ok_or_else(|| fail(atoms::missing()))?;
    let p = slot.mob.position;
    let row = row(rules, slot, fresh);
    Ok((id, (p[0], p[1], p[2]), mob_term::encode(env, &row)?).encode(env))
}
