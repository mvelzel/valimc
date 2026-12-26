//! A mob section's oracle entry points (the vanilla stages' native modes),
//! built only with the `parity` feature.

use super::rows::reference;
use super::*;
use valimc_core::mobs::ai::think;
use valimc_core::mobs::kinds::interact::InteractEvent;

mod oracle_atoms {
    rustler::atoms! { love, feed, rest, held, event }
}

/// Mob `id` as `record` restores it (a test's change of what its record
/// holds), with its health's `{cooldown, last_hurt}` beside the record;
/// the rest of its slot stays. `{position, row}`.
#[rustler::nif]
fn mob_section_oracle_put<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    record: Term<'a>,
    health: (i32, f64),
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let mut mob = restore(&mob_term::decode(record)?)?.map_err(fail)?;
    mob.body.mob.living.health.cooldown = health.0;
    mob.body.mob.living.health.last_hurt = health.1;
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    slot.mob = mob;
    slot.touched = true;
    let p = slot.mob.position;
    let row = row(&rules, slot, false);
    inner.section.relocate(id);
    Ok(((p[0], p[1], p[2]), mob_term::encode(env, &row)?).encode(env))
}

/// A brain mob `id` as an oracle seeded it after making its mind
/// (`mob_section_oracle_prepare`): its mind's random the state `random`,
/// its gates' (`RunOne`'s) randoms the states `gates` in their order, its
/// sensors' countdowns `sensors` in theirs.
#[rustler::nif]
fn mob_section_oracle_brain(
    env: Env,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    random: u64,
    gates: Vec<u64>,
    sensors: Vec<i32>,
) -> NifResult<Atom> {
    use valimc_core::mobs::ai::brain::behavior::{Gate, TriggerGate};
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    let mind = slot
        .mob
        .body
        .mob
        .ai
        .as_mut()
        .ok_or_else(|| fail(atoms::missing()))?;
    mind.random = valimc_core::mobs::random::LegacyRandom::from_state(random)
        .ok_or(rustler::Error::BadArg)?;
    let brain = mind
        .state
        .as_mut()
        .and_then(|s| s.brain.as_deref_mut())
        .ok_or_else(|| fail(atoms::missing()))?;
    let mut seeds = gates.into_iter();
    for entry in &mut brain.behaviors {
        let Some(b) = entry.behavior.as_mut() else {
            continue;
        };
        let b = b.as_any_mut();
        let random = if b.is::<Gate>() {
            b.downcast_mut::<Gate>().map(|g| &mut g.random)
        } else {
            b.downcast_mut::<TriggerGate>().map(|g| &mut g.random)
        };
        if let Some(random) = random {
            match seeds.next() {
                Some(seed) => {
                    *random = valimc_core::mobs::random::LegacyRandom::from_state(seed)
                        .ok_or(rustler::Error::BadArg)?
                }
                None => break,
            }
        }
    }
    for (slot, time) in brain.sensors.iter_mut().zip(sensors) {
        slot.time = time;
    }
    Ok(atoms::ok())
}

/// A brain as the village oracle made it: its gates (`[{key, random state}]`)
/// and activity order (`[{priority, [activity]}]`), its sensors' countdowns
/// and the gates each remade brain takes.
#[derive(rustler::NifTuple)]
struct OracleBrain {
    gates: Vec<(String, u64)>,
    order: Vec<(i32, Vec<String>)>,
    sensors: Vec<i32>,
    refresh: Vec<Vec<(String, u64)>>,
}

/// A villager `id` as the village oracle made it (after
/// `mob_section_oracle_prepare`): its brain, at the `scheduled` activity from game time
/// `time`; then its mind's random the state `random` and, where given,
/// when it last slept.
#[rustler::nif]
fn mob_section_oracle_villager(
    env: Env,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    brain: OracleBrain,
    timing: (String, i64, u64, Option<i64>),
) -> NifResult<Atom> {
    use valimc_core::mobs::ai::brain::{Activity, Mem, MemValue};
    use valimc_core::mobs::brains::villager::Villager;
    use valimc_core::mobs::random::LegacyRandom;
    let OracleBrain {
        gates,
        order,
        sensors,
        refresh,
    } = brain;
    let (scheduled, time, random, slept) = timing;
    let rules = rules()?;
    let kinds = crate::mob_facts::kinds()?;
    let state = |s: u64| LegacyRandom::from_state(s).ok_or(rustler::Error::BadArg);
    let keyed = |rows: Vec<(String, u64)>| -> NifResult<Vec<(String, LegacyRandom)>> {
        rows.into_iter().map(|(k, s)| Ok((k, state(s)?))).collect()
    };
    let gates = keyed(gates)?;
    let refresh = refresh
        .into_iter()
        .map(keyed)
        .collect::<NifResult<Vec<_>>>()?;
    let order: Vec<(i32, Vec<Activity>)> = order
        .into_iter()
        .map(|(p, acts)| (p, acts.iter().filter_map(|a| Activity::of(a)).collect()))
        .collect();
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    let ty = rules
        .facts
        .entities
        .id(&slot.mob.body.entity_type)
        .ok_or(rustler::Error::BadArg)?;
    let villager = kinds
        .kind(ty)
        .and_then(|k| k.brain())
        .and_then(|b| b.as_any().downcast_ref::<Villager>())
        .ok_or(rustler::Error::BadArg)?;
    let data = slot.mob.body.data.clone();
    let mut brain = villager.build(&data, &mut LegacyRandom::new(0), &gates, &order);
    for (s, t) in brain.sensors.iter_mut().zip(sensors) {
        s.time = t;
    }
    brain.refresh = refresh;
    Villager::start(&mut brain, &scheduled, time);
    if let Some(slept) = slept {
        brain
            .memories
            .set(Mem::LastSlept, MemValue::Int(slept), None);
    }
    // A bed claimed at the start: its home (as `Villager::started`).
    if let Some(pos) = data.get("home_bed").and_then(Value::as_ivec3) {
        let home = valimc_core::mobs::ai::brain::Global {
            dimension: valimc_core::mobs::term::Atom::new("minecraft:overworld"),
            pos: pos.map(|v| v as i32),
        };
        brain.memories.set(Mem::Home, MemValue::Global(home), None);
        slot.mob.body.data.set("home_bed", NIL);
    }
    let mind = slot
        .mob
        .body
        .mob
        .ai
        .as_mut()
        .ok_or_else(|| fail(atoms::missing()))?;
    mind.random = state(random)?;
    let s = mind.state.as_mut().ok_or_else(|| fail(atoms::missing()))?;
    s.brain = Some(Box::new(brain));
    Ok(atoms::ok())
}

/// What the AI stages compare of brain mob `id`'s brain: `{running,
/// activity | nil, gate seeds, memories}` (`Brain.running/1`'s
/// `"priority:activity"`, the first active activity not core, each
/// gate's random state, `[{name, value, ttl | :never}]`), nil without a
/// brain.
#[rustler::nif]
fn mob_section_oracle_brain_view<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::ai::brain::behavior::{Gate, TriggerGate};
    let inner = read(&res)?;
    let slot = inner
        .section
        .get(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    let Some(brain) = slot
        .mob
        .body
        .mob
        .ai
        .as_ref()
        .and_then(|m| m.state.as_ref())
        .and_then(|s| s.brain.as_deref())
    else {
        return Ok(rustler::types::atom::nil().encode(env));
    };
    let gates: Vec<u64> = brain
        .behaviors
        .iter()
        .filter_map(|e| e.behavior.as_ref())
        .filter_map(|b| {
            let b = b.as_any();
            let gate = b.downcast_ref::<Gate>().map(|g| g.random.seed);
            gate.or_else(|| Some(b.downcast_ref::<TriggerGate>()?.random.seed))
        })
        .collect();
    let activity = brain
        .activity()
        .map(|a| rustler::Atom::from_str(env, a.name()))
        .transpose()?;
    let view = crate::mob_oracle::brain(env, Some(brain))?;
    let memories = rustler::types::tuple::get_tuple(view)?[0];
    Ok((brain.running(), activity, gates, memories).encode(env))
}

/// A test's change of mob `id` beside its record: `{:no_ai, flag}`,
/// `{:cooldown, ticks}` (its hurt cooldown), `{:velocity, {x, y, z}}` or
/// `{:move_to, {x, y, z}, speed}` (`MobMotion.move_to/3`: its move
/// control's wanted position). `{position, row}`.
#[rustler::nif]
fn mob_section_oracle_set<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    change: Term<'a>,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::model::Control;
    let rules = rules()?;
    let change = mob_term::decode(change)?;
    let items = change.as_tuple().ok_or(rustler::Error::BadArg)?;
    let tag = items
        .first()
        .and_then(Value::as_atom)
        .ok_or(rustler::Error::BadArg)?;
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    let motion = &mut slot.mob.body.mob.motion;
    match (tag.as_str(), &items[1..]) {
        ("no_ai", [flag]) => {
            slot.mob.body.mob.no_ai = flag.as_bool().ok_or(rustler::Error::BadArg)?;
        }
        ("cooldown", [ticks]) => {
            slot.mob.body.mob.living.health.cooldown =
                ticks.as_int().ok_or(rustler::Error::BadArg)? as i32;
        }
        ("velocity", [velocity]) => slot.mob.body.velocity = vec3(velocity)?,
        ("move_to", [target, speed]) => {
            let speed = number(speed)?;
            motion.control = match motion.control {
                Control::Jumping { .. } => Control::Jumping { speed },
                _ => Control::MoveTo {
                    target: vec3(target)?,
                    speed,
                },
            };
        }
        _ => return Err(rustler::Error::BadArg),
    }
    slot.touched = true;
    let p = slot.mob.position;
    let row = row(&rules, slot, false);
    Ok(((p[0], p[1], p[2]), mob_term::encode(env, &row)?).encode(env))
}

/// The nodes of mob `id`'s navigation path (`[{x, y, z}]`), nil without
/// one.
#[rustler::nif]
fn mob_section_oracle_path(
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<Option<Vec<(i32, i32, i32)>>> {
    let inner = read(&res)?;
    let slot = inner
        .section
        .get(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    Ok(slot
        .mob
        .body
        .mob
        .ai
        .as_ref()
        .and_then(|m| m.state.as_ref())
        .and_then(|s| s.navigation.path.as_ref())
        .map(|p| p.nodes.iter().map(|n| (n[0], n[1], n[2])).collect()))
}

/// A section holding mobs anywhere (a scene around the origin), owned by
/// the caller.
#[rustler::nif]
fn mob_section_oracle_new(env: Env) -> ResourceArc<MobSectionRes> {
    let mut section = MobSection::new((0, 0));
    section.anywhere = true;
    ResourceArc::new(MobSectionRes {
        owner: Mutex::new(env.pid()),
        inner: Mutex::new(Inner::new(section)),
        notes: Mutex::default(),
        noted: Default::default(),
    })
}

/// Mob `id` thinks with a mind now (`AI.ensure/2`), its body (and a
/// cube's move control) facing `body_yaw`, and holds its lead's holder `leash_id` as it does once it
/// found it.
#[rustler::nif]
fn mob_section_oracle_prepare(
    env: Env,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    body_yaw: f64,
    leash_id: Option<i32>,
) -> NifResult<Atom> {
    let rules = rules()?;
    let ctx = ctx(&rules)?;
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    think::ensure(&ctx, &mut slot.mob);
    let cube = matches!(
        slot.mob.body.entity_type.as_str(),
        "minecraft:slime" | "minecraft:magma_cube" | "minecraft:sulfur_cube"
    );
    if let Some(s) = slot.mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        s.body_yaw = body_yaw;
        // A cube's move control faces its spawn yaw, as the oracle sets it.
        if cube && s.own.family.is_none() {
            s.own.family = Some(Box::new(valimc_core::mobs::monsters::cube::CubeOwn {
                y_rot: body_yaw,
                ..Default::default()
            }));
        }
    }
    if let (Some(leash), Some(lid)) = (slot.mob.body.mob.leash.as_mut(), leash_id) {
        leash.restored = false;
        leash.id = Some(lid);
    }
    Ok(atoms::ok())
}

/// `StandUp.bed/4` natively over a view (`{:rows, ...}` or supplied
/// states), for its test against the players' `StandUp.bed/4`: `{x,
/// y, z}` or nil.
#[rustler::nif]
fn mob_stand_up_parity(
    view: Term,
    head: (i32, i32, i32),
    facing: usize,
    yaw: f64,
) -> NifResult<Option<(f64, f64, f64)>> {
    let physics = physics_nif::facts()?;
    let (x, y, z) = head;
    let region = valimc_core::physics::Aabb::new(
        [x as f64 - 6.0, y as f64 - 4.0, z as f64 - 6.0],
        [x as f64 + 6.0, y as f64 + 4.0, z as f64 + 6.0],
    );
    let view = physics_nif::owned_view(view, physics, &region)?;
    let facts = crate::mob_facts::facts()?;
    Ok(
        mob_section_level::stand_up(&view, facts, [x, y, z], facing & 3, yaw)
            .map(|p| (p[0], p[1], p[2])),
    )
}

/// A squid's tentacle speed as the oracle's scene drew it (vanilla
/// seeds it from its own entity id).
#[rustler::nif]
fn mob_section_oracle_tentacle(
    env: Env,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    speed: f64,
) -> NifResult<Atom> {
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    use valimc_core::mobs::water::squid::SquidOwn;
    if let Some(s) = slot.mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        match s.own.family_mut::<SquidOwn>() {
            Some(o) => o.tentacle_speed = speed,
            None => {
                let mut o = SquidOwn::fresh(id);
                o.tentacle_speed = speed;
                s.own.family = Some(Box::new(o));
            }
        }
    }
    Ok(atoms::ok())
}

/// The waits a bee drew when the oracle's scene made it: for a flower,
/// and between its checks of its hive and its flower.
#[rustler::nif]
fn mob_section_oracle_bee(
    env: Env,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    waits: (i64, i64, i64),
) -> NifResult<Atom> {
    use valimc_core::mobs::animals::bee::BeeOwn;
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    if let Some(s) = slot.mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        s.own.family = Some(Box::new(BeeOwn::with_waits(waits.0, waits.1, waits.2)));
    }
    Ok(atoms::ok())
}

/// What a scene does to mob `id` before a tick: `:love` (`fall_in_love`,
/// its events), `:feed` (a baby fed), `:rest` (a fox ready to sleep) or
/// `:held` (a sulfur cube's block acts on it, as its first tick has it).
#[rustler::nif]
fn mob_section_oracle_act<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    what: Atom,
) -> NifResult<Term<'a>> {
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    let mut events = Vec::new();
    if what == oracle_atoms::love() {
        for e in valimc_core::mobs::animals::feed_love(&mut slot.mob, None) {
            if let InteractEvent::Entity(n) = e {
                events.push((oracle_atoms::event(), n).encode(env));
            }
        }
    } else if what == oracle_atoms::feed() {
        valimc_core::mobs::animals::feed_baby(&mut slot.mob);
    } else if what == oracle_atoms::rest() {
        valimc_core::mobs::animals::fox::rest(&mut slot.mob);
    } else if what == oracle_atoms::held() {
        let rules = rules()?;
        think::ensure(&ctx(&rules)?, &mut slot.mob);
        valimc_core::mobs::monsters::sulfur_cube::SulfurCube::new(rules.facts)
            .map_err(|_| rustler::Error::BadArg)?
            .hold(&mut slot.mob.body.mob);
    } else {
        return Err(rustler::Error::BadArg);
    }
    Ok(events.encode(env))
}

/// The mind of mob `id` as the AI stage compares it (nil without one):
/// `%{body_yaw, goals, targets, target, aggressive, path, ambient,
/// no_action, own}`, goals `[{index, name}]`, `own` a cube's move
/// control (nil for others), `target` a `{kind, uuid}` and `path` `{x, y, z, speed}` of
/// its next node.
#[rustler::nif]
fn mob_section_oracle_mind<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<Term<'a>> {
    let inner = read(&res)?;
    let slot = inner
        .section
        .get(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    let Some(s) = slot
        .mob
        .body
        .mob
        .ai
        .as_ref()
        .and_then(|m| m.state.as_deref())
    else {
        return mob_term::encode(env, &NIL);
    };
    // The running goals by their index in the type's registration; a
    // skeleton's weapon goal by the vanilla goal it stands for.
    let names = |sel: &valimc_core::mobs::ai::selector::Selector| {
        use valimc_core::mobs::monsters::skeleton::Weapon;
        Value::List(
            sel.entries
                .iter()
                .enumerate()
                .filter(|(_, e)| e.running)
                .filter_map(|(i, e)| Some((i, e.goal.as_deref()?)))
                .map(|(i, g)| {
                    let name = match g.as_any().downcast_ref::<Weapon>() {
                        Some(w) if format!("{w:?}").contains("mode: Bow") => "RangedBowAttackGoal",
                        Some(_) => "MeleeAttackGoal",
                        None => g.name(),
                    };
                    Value::tuple([
                        Value::Int(i as i64),
                        Value::Binary(name.as_bytes().to_vec()),
                    ])
                })
                .collect(),
        )
    };
    let path = s.navigation.path.as_ref().and_then(|p| {
        p.nodes.get(p.index).map(|n| {
            Value::Tuple(vec![
                Value::Int(n[0].into()),
                Value::Int(n[1].into()),
                Value::Int(n[2].into()),
                Value::Float(s.navigation.speed),
            ])
        })
    });
    let map = Map::from_atoms([
        ("body_yaw", Value::Float(s.body_yaw)),
        ("goals", names(&s.goals)),
        ("targets", names(&s.targets)),
        ("target", Value::or_nil(s.target.as_ref(), reference)),
        ("aggressive", Value::bool(s.aggressive)),
        ("path", path.unwrap_or(NIL)),
        ("ambient", Value::Int(s.ambient)),
        ("no_action", Value::Int(s.no_action)),
        ("pose", Value::or_nil(s.pose, Value::atom)),
        (
            "own",
            Value::or_nil(
                s.own.family::<valimc_core::mobs::monsters::cube::CubeOwn>(),
                |o| {
                    Map::from_atoms([
                        ("y_rot", Value::Float(o.y_rot)),
                        ("jump_delay", Value::Int(o.jump_delay)),
                        ("aggressive", Value::bool(o.aggressive)),
                    ])
                    .into()
                },
            ),
        ),
    ]);
    let term = mob_term::encode(env, &Value::Map(map))?;
    // Another family's own state as the Elixir keeps it (a squid's
    // tentacle, a bat's spot, a turtle's travel, a school).
    if s.own
        .family::<valimc_core::mobs::monsters::cube::CubeOwn>()
        .is_none()
    {
        let own = crate::mob_oracle::mind_own(env, s)?;
        return term.map_put(rustler::Atom::from_str(env, "own")?, own);
    }
    Ok(term)
}

/// Mob `id`'s health with what a record leaves out (its hurt cooldown
/// and last hurt): `{value, maximum, hurt_ticks, death_ticks, cooldown,
/// last_hurt}`.
#[rustler::nif]
fn mob_section_oracle_health(
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<(f64, f64, i32, i32, i32, f64)> {
    let inner = read(&res)?;
    let slot = inner
        .section
        .get(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    let h = &slot.mob.body.mob.living.health;
    Ok((
        h.value,
        h.maximum,
        h.hurt_ticks,
        h.death_ticks,
        h.cooldown,
        h.last_hurt,
    ))
}

/// What a record leaves out of mobs `ids`: `[{body_yaw, running goals,
/// leash, home, move disabled}]`, `leash` nil or `{holder id,
/// momentum}`.
#[rustler::nif]
fn mob_section_oracle_minds<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    ids: Vec<i32>,
) -> NifResult<Vec<Term<'a>>> {
    let inner = read(&res)?;
    ids.iter()
        .map(|&id| {
            let slot = inner
                .section
                .get(id)
                .ok_or_else(|| fail(atoms::missing()))?;
            let state = slot
                .mob
                .body
                .mob
                .ai
                .as_ref()
                .and_then(|m| m.state.as_deref());
            let goals: Vec<&str> = state
                .map(|s| s.goals.running().map(|g| g.name()).collect())
                .unwrap_or_default();
            let leash = slot
                .mob
                .body
                .mob
                .leash
                .as_ref()
                .map(|l| (l.id.unwrap_or(-1), l.momentum));
            let home = slot
                .mob
                .body
                .mob
                .home
                .as_ref()
                .map(|h| (h.center[0], h.center[1], h.center[2], h.radius));
            Ok((
                state.map_or(0.0, |s| s.body_yaw),
                goals,
                leash,
                home,
                state.is_some_and(|s| s.disabled & valimc_core::mobs::ai::goal::MOVE != 0),
            )
                .encode(env))
        })
        .collect()
}
