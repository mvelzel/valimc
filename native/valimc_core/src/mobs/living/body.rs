//! `Valimc.Entity.Body`'s rules for a mob body: a fresh body, its timers
//! (the portal cooldown, hurt and death timers, the poof one tick before
//! removal), `/kill`, a push, a name tag, its entity data values (common,
//! living and mob fields, then its family's), dimensions, bounding box and
//! what observers are shown of it.

use super::super::brains::creaking;
use super::super::combat::{self, Event, Rules};
use super::super::model::{Body, Equipment, Mob, NativeMob};
use super::super::term::{Atom, NIL, Value};
use super::mob::{self as living_mob, Synced, Type};
use super::{f, mob};

/// `Body.new/1` of a mob type: its family's data and a fresh mob.
pub fn fresh(rules: &Rules, ty: Type) -> Body {
    let family = rules.family(ty);
    Body {
        entity_type: ty.facts.name.clone(),
        yaw: 0.0,
        pitch: 0.0,
        head_yaw: 0.0,
        velocity: [0.0; 3],
        on_ground: false,
        no_gravity: false,
        data: family.data(ty.id),
        mob: mob::fresh(rules.living, rules.facts, ty, family),
        custom_name: None,
        preserved: None,
        portal_cooldown: 0,
    }
}

/// `Body.tick/1` of a mob: the portal cooldown and its mob's timers, the
/// poof (entity event 60) one tick before its removal; true once its death
/// animation ended.
pub fn tick(body: &mut Body, events: &mut Vec<Event>) -> bool {
    if body.portal_cooldown > 0 {
        body.portal_cooldown -= 1;
    }
    let done = living_mob::tick(&mut body.mob);
    if let Some(done) = creaking::twitch(body) {
        return done;
    }
    let h = &body.mob.living.health;
    if h.value <= 0.0 && h.death_ticks == 19 {
        events.push(Event::Entity(60));
    }
    done
}

/// `Body.kill/1` then `Combat.died(body, %{})` (`Store.kill/2`): it dies as
/// any death does, with the hurt and death events; false for one already
/// dying.
pub fn kill(rules: &Rules, mob: &mut NativeMob, events: &mut Vec<Event>) -> bool {
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return false;
    };
    if !living_mob::kill(&mut mob.body.mob) {
        return false;
    }
    events.push(Event::Killed);
    events.push(Event::Entity(3));
    let uuid = mob.uuid;
    combat::died(rules, ty, rules.family(ty), &mut mob.body, &uuid, None);
    true
}

/// What held it breaks (`CreakingHeartBlockEntity.removeProtector` with a
/// damage source): it dies of it as its family does (`Family::torn`), the
/// player `by` to blame; false for one already dying.
pub fn tear(
    rules: &Rules,
    mob: &mut NativeMob,
    by: Option<[u8; 16]>,
    events: &mut Vec<Event>,
) -> bool {
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return false;
    };
    if !living_mob::alive(&mob.body.mob) {
        return false;
    }
    if by.is_some() {
        mob.body.mob.hurt_by_player = by;
        mob.body.mob.player_memory = living_mob::PLAYER_MEMORY;
    }
    let (family, uuid) = (rules.family(ty), mob.uuid);
    mob.body.mob.living.health.value = 0.0;
    events.extend(family.torn(rules, &mut mob.body, &uuid));
    combat::died(rules, ty, family, &mut mob.body, &uuid, None);
    true
}

/// `Body.push/2` (`Entity.push`).
pub fn push(body: &mut Body, impulse: [f64; 3]) {
    for (v, d) in body.velocity.iter_mut().zip(impulse) {
        *v += d;
    }
}

/// `Body.name/2`: a name tag's name, and persistence.
pub fn name(body: &mut Body, name: Value) {
    body.custom_name = Some(name);
    body.mob.persistent = true;
}

/// `Body.dimensions/1`: `[width, height, eye height]` as floats.
///
/// Its `scale` attribute sizes it (`LivingEntity.getDimensions`).
pub fn dimensions(rules: &Rules, ty: Type, body: &Body) -> [f64; 3] {
    let family = rules.family(ty);
    let own = match family.dimensions(body) {
        Some(d) => [d[0] as f64, d[1] as f64, d[2] as f64],
        None => [
            f(ty.facts.width),
            f(ty.facts.height),
            f(ty.facts.eye_height),
        ],
    };
    if body.mob.attributes.get(SCALE).is_none() {
        return own;
    }
    let scale = rules.living.attributes.scale;
    let scale = living_mob::value(rules.living, rules.facts, ty, &body.mob, scale);
    let scale = family.scale(body, scale as f32);
    own.map(|side| f64::from(side as f32 * scale))
}

const SCALE: &str = "minecraft:scale";

/// `Body.box/2`: `[x0, y0, z0, x1, y1, z1]` at `position`.
pub fn bounding_box(rules: &Rules, ty: Type, body: &Body, position: [f64; 3]) -> [f64; 6] {
    if let Some(b) = rules.family(ty).bounding_box(body, position) {
        return b;
    }
    let [w, h, _] = dimensions(rules, ty, body);
    let [x, y, z] = position;
    [x - w / 2.0, y, z - w / 2.0, x + w / 2.0, y + h, z + w / 2.0]
}

/// One entity data value: `(field, value, vanilla's default)`.
pub type DataValue = (Atom, Value, Value);

fn flag(data: &super::super::model::FamilyData, key: &str) -> bool {
    data.get(key).is_some_and(|v| v.as_bool() == Some(true))
}

/// `Body.values/1` of a mob: every modelled entity data field in index
/// order.
pub fn values(rules: &Rules, ty: Type, body: &Body) -> Vec<DataValue> {
    let mut out = Vec::with_capacity(24);
    each_value(rules, ty, body, |value| {
        out.push(value);
        true
    });
    out
}

/// Whether `values` would give `known`, without a list of them.
pub fn has_values(rules: &Rules, ty: Type, body: &Body, known: &[DataValue]) -> bool {
    let mut known = known.iter();
    each_value(rules, ty, body, |value| known.next() == Some(&value)) && known.next().is_none()
}

/// Hands each of `values` to `take` until that says no: whether it took all.
fn each_value(
    rules: &Rules,
    ty: Type,
    body: &Body,
    mut take: impl FnMut(DataValue) -> bool,
) -> bool {
    let mob = &body.mob;
    let living = &mob.living;
    let immune = ty.facts.fire_immune || rules.family(ty).fire_proof(body);
    let fire = if living.fire_ticks > 0 && !immune {
        1
    } else {
        0
    };
    let sprinting = if flag(&body.data, "sprinting") { 8 } else { 0 };
    // `updateInvisibilityStatus` and `updateGlowingStatus` (a wandering
    // trader's own flag follows its potion as its data syncs).
    let e = &rules.living.effects;
    let invisible = if flag(&body.data, "invisible") || living.effects.get(e.invisibility).is_some()
    {
        32
    } else {
        0
    };
    let glowing = if living.effects.get(e.glowing).is_some() {
        64
    } else {
        0
    };
    let (particles, ambience) = effect_particles(rules, &living.effects);
    let swimming = if flag(&body.data, "swimming") { 16 } else { 0 };
    let sleeping = body.data.get("sleeping").cloned().unwrap_or(NIL);
    let own = mob.ai.as_ref().and_then(|m| m.state.as_ref());
    let pose = if living.health.value <= 0.0 {
        "dying"
    } else if let Some(pose) = own.and_then(|s| s.pose) {
        pose
    } else if flag(&body.data, "crouching") {
        "crouching"
    } else if sleeping.truthy() {
        "sleeping"
    } else {
        "standing"
    };
    // A family's own (a warden's), while it lives.
    let pose = match body.data.get("pose") {
        Some(Value::Atom(own)) if living.health.value > 0.0 => Value::Atom(own.clone()),
        _ => Value::atom(pose),
    };
    let living_flags = match &mob.using {
        Some(u) if u.hand == super::super::model::Hand::OffHand => 3,
        Some(_) => 1,
        None => 0,
    };
    let aggressive = mob.ai.as_ref().is_some_and(|m| rules.mind.aggressive(m));
    let mob_flags =
        mob.no_ai as i64 + if mob.left_handed { 2 } else { 0 } + if aggressive { 4 } else { 0 };
    let atom = Atom::from_static;
    let common = [
        (
            atom("shared_flags"),
            Value::Int(fire + sprinting + swimming + invisible + glowing),
            Value::Int(0),
        ),
        (
            atom("air_supply"),
            Value::Int(living.air_supply as i64),
            Value::Int(300),
        ),
        (
            atom("custom_name"),
            body.custom_name.clone().unwrap_or(NIL),
            NIL,
        ),
        (
            atom("no_gravity"),
            Value::bool(body.no_gravity),
            Value::bool(false),
        ),
        (atom("pose"), pose, Value::atom("standing")),
        (
            atom("frozen_ticks"),
            Value::Int(living.freezing.frozen_ticks as i64),
            Value::Int(0),
        ),
        (
            atom("living_flags"),
            Value::Int(living_flags),
            Value::Int(0),
        ),
        (
            atom("health"),
            Value::Float(living.health.value),
            Value::Float(1.0),
        ),
        (atom("effect_particles"), particles, Value::List(Vec::new())),
        (
            atom("effect_ambience"),
            Value::bool(ambience),
            Value::bool(false),
        ),
        (atom("sleeping_pos"), sleeping, NIL),
    ];
    let family = rules.family(ty);
    let flags = (atom("mob_flags"), Value::Int(mob_flags), Value::Int(0));
    common.into_iter().all(&mut take)
        && (!family.mob() || take(flags))
        && family.values(body).into_iter().all(take)
}

/// `Living.Effects.particles/1`: each active effect with visible particles
/// gives `{particle id, ARGB}` (its tint, faint when ambient) or `{particle
/// id, nil}`, in id order, and whether every visible one is ambient; none
/// without effects.
pub fn effect_particles(rules: &Rules, effects: &super::super::model::Effects) -> (Value, bool) {
    if effects.0.is_empty() {
        return (Value::List(Vec::new()), false);
    }
    let facts = &rules.facts.effect_facts;
    let mut ambient = true;
    let list = effects
        .0
        .iter()
        .filter(|(_, rungs)| rungs[0].particles)
        .filter_map(|(id, rungs)| {
            let fact = facts.get(*id as usize)?;
            ambient &= rungs[0].ambient;
            let color = if fact.tinted {
                let alpha: u32 = if rungs[0].ambient { 38 } else { 255 };
                Value::Int(i64::from((alpha << 24) | fact.color))
            } else {
                NIL
            };
            Some(Value::tuple([Value::Int(i64::from(fact.particle)), color]))
        })
        .collect();
    (Value::List(list), ambient)
}

/// Elixir's `==`: numbers compare arithmetically (`0.0 == -0.0`, `1 ==
/// 1.0`), anything else exactly.
pub fn loose_eq(a: &Value, b: &Value) -> bool {
    match (a.as_number(), b.as_number()) {
        (Some(x), Some(y)) => x == y,
        _ => a == b,
    }
}

/// What observers are shown of a mob beyond its motion (`Body.shown/1`):
/// its entity data, attribute overrides, equipment and the holder it is
/// leashed to.
#[derive(Clone, Debug, PartialEq)]
pub struct Shown {
    pub values: Vec<DataValue>,
    pub attributes: super::super::model::Attributes,
    pub equipment: Equipment,
    pub link: Option<i32>,
    /// Its passengers' network ids, and the vehicle it rides (VMC-044e4):
    /// observers are sent `set_passengers` of each.
    pub passengers: Vec<i32>,
    pub vehicle: Option<i32>,
}

/// `Body.shown/1`.
pub fn shown(rules: &Rules, ty: Type, body: &Body) -> Shown {
    Shown {
        values: values(rules, ty, body),
        attributes: body.mob.attributes.clone(),
        equipment: body.mob.equipment.clone(),
        link: link(&body.mob),
        passengers: passengers(&body.mob),
        vehicle: body.mob.riding.vehicle_id,
    }
}

/// The network ids of its passengers, in order.
pub fn passengers(mob: &Mob) -> Vec<i32> {
    mob.riding.passengers.iter().map(|p| p.id).collect()
}

/// The holder observers see a mob leashed to.
pub fn link(mob: &Mob) -> Option<i32> {
    mob.leash.as_ref().and_then(|l| l.id)
}

/// `Body.shown_changes/3`'s parts: the data values that changed, the synced
/// attributes that changed and the equipment changes.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Changes {
    pub values: Vec<(Atom, Value)>,
    pub attributes: Vec<Synced>,
    pub equipment: Vec<(i32, Option<Value>)>,
    /// The new link where it changed (`Some(None)`: unleashed).
    pub link: Option<Option<i32>>,
}

/// `Body.changes/3` of a mob from `old` to `new`.
pub fn changes(rules: &Rules, ty: Type, old: &Shown, new: &Shown) -> Changes {
    if old == new {
        return Changes::default();
    }
    let values = new
        .values
        .iter()
        .zip(&old.values)
        .filter(|((_, value, _), (_, before, _))| !loose_eq(value, before))
        .map(|((field, value, _), _)| (field.clone(), value.clone()))
        .collect();
    let before = living_mob::synced(rules.living, rules.facts, ty, &old.attributes);
    let attributes = living_mob::synced(rules.living, rules.facts, ty, &new.attributes)
        .into_iter()
        .filter(|s| !before.contains(s))
        .collect();
    Changes {
        values,
        attributes,
        equipment: living_mob::equipment_changes(&new.equipment, &old.equipment),
        link: (old.link != new.link).then_some(new.link),
    }
}
