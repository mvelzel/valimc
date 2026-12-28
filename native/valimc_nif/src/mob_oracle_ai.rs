//! Oracle NIFs of the AI stages (VMC-081d), built only with the `parity`
//! feature: a fresh mob's `finalizeSpawn` in a scene and the equipment it
//! drops dying (`check_hostile_spawns`, `check_animals`), a breeding
//! (`check_animals`) and aquatic packs (`check_aquatic_packs`). Each mob is
//! made first and keeps its record's random, as the oracles seed a mob after
//! its constructor ran (a brain's sensors drew on its random before).

use crate::mob_section as ms;
use crate::mob_term;
use rustler::{Encoder, Env, NifResult, ResourceArc, Term};
use std::collections::HashMap;
use valimc_core::mobs::ai::effect::Effect;
use valimc_core::mobs::ai::think::{self, Ctx};
use valimc_core::mobs::ai::turn::Seen;
use valimc_core::mobs::combat;
use valimc_core::mobs::level::{Difficulty, Level, Unknown};
use valimc_core::mobs::living::difficulty::LocalDifficulty;
use valimc_core::mobs::living::items;
use valimc_core::mobs::living::mob::Type;
use valimc_core::mobs::model::NativeMob;
use valimc_core::mobs::random::LegacyRandom;
use valimc_core::mobs::sensing::{Kind as RefKind, Ref, Sensing};
use valimc_core::mobs::term::{Map, NIL, Value};
use valimc_core::physics::source::BlockSource;

fn bad() -> rustler::Error {
    rustler::Error::BadArg
}

fn field<'a>(m: &'a Map, key: &str) -> Option<&'a Value> {
    m.get_atom(key).filter(|v| !v.is_nil())
}

fn get<'a>(m: &'a Map, key: &str) -> NifResult<&'a Value> {
    field(m, key).ok_or_else(bad)
}

fn int(v: &Value) -> NifResult<i64> {
    v.as_int().ok_or_else(bad)
}

fn random(state: i64) -> NifResult<LegacyRandom> {
    LegacyRandom::from_state(state as u64).ok_or_else(bad)
}

/// Mob `record` restored with its mind made, its random the record's.
fn made(ctx: &Ctx, record: Term) -> NifResult<NativeMob> {
    let mut mob = ms::restore(&mob_term::decode(record)?)?.map_err(|_| bad())?;
    let kept = mob.body.mob.ai.as_ref().map(|m| m.random);
    think::ensure(ctx, &mut mob);
    if let (Some(random), Some(mind)) = (kept, mob.body.mob.ai.as_mut()) {
        mind.random = random;
    }
    Ok(mob)
}

/// A scene's blocks, air elsewhere.
struct Scene {
    blocks: HashMap<[i32; 3], u16>,
    air: u16,
}

impl BlockSource for Scene {
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16> {
        Some(*self.blocks.get(&[x, y, z]).unwrap_or(&self.air))
    }
}

/// One biome everywhere, no light.
fn difficulty(v: &Value) -> NifResult<Difficulty> {
    Ok(match v.as_atom().ok_or_else(bad)?.as_str() {
        "peaceful" => Difficulty::Peaceful,
        "easy" => Difficulty::Easy,
        "normal" => Difficulty::Normal,
        "hard" => Difficulty::Hard,
        _ => return Err(bad()),
    })
}

/// Mob `record`'s `finalizeSpawn` for its pending reason (its family's
/// `Kind::finalize`, run as a turn does) in `scene` (`%{random, difficulty,
/// local, biome, halloween, blocks, air, mobs}`: the level random's state;
/// the local difficulty's `{time, inhabited, moon}` or nil; a biome name or
/// nil; `[{x, y, z, state}]`; the mobs it senses, `[{id, record}]`; the
/// group's raids, `raids`, as records, optional; `before`, the records of
/// those of its pack that finish before it, optional), with
/// `loot`'s enchanting; then, where `death` is `{hit, by_player}`, the
/// equipment it drops dying of `hit` (`dropCustomDeathLoot`). `{record,
/// young, hunted_recently ttl | nil, jockey, spawned, level random, death |
/// nil}`: `jockey` `"existing"` (it rides a mob it sensed), `"new"` (it made
/// its mount) or nil, `spawned` the records of those it made, `death` `{[{item,
/// damage}], its random after}`.
#[rustler::nif]
fn mob_oracle_ai_spawn<'a>(
    env: Env<'a>,
    record: Term<'a>,
    scene: Term<'a>,
    loot: ResourceArc<crate::loot::LootRegistry>,
    death: Term<'a>,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let ctx = ms::ctx(&rules)?;
    let facts = rules.facts;
    let physics = crate::facts::PHYSICS.get().ok_or_else(bad)?;
    let states = crate::facts::STATES.get().ok_or_else(bad)?;
    let scene = mob_term::decode(scene)?;
    let m = scene.as_map().ok_or_else(bad)?;
    let mut mob = made(&ctx, record)?;
    let mut blocks = HashMap::new();
    for b in get(m, "blocks")?.as_list().ok_or_else(bad)? {
        let [x, y, z, s] = b.as_tuple_n::<4>().ok_or_else(bad)?;
        blocks.insert(
            [int(x)? as i32, int(y)? as i32, int(z)? as i32],
            int(s)? as u16,
        );
    }
    let blocks = Scene {
        blocks,
        air: int(get(m, "air")?)? as u16,
    };
    let biome = match field(m, "biome") {
        Some(name) => {
            let name = name.as_binary().ok_or_else(bad)?;
            let name = std::str::from_utf8(name).map_err(|_| bad())?;
            let id = facts.registries.id("minecraft:worldgen/biome", name);
            Some(id.ok_or_else(bad)? as u16)
        }
        None => None,
    };
    let environment = ms::OneBiome(biome);
    let difficulty = difficulty(get(m, "difficulty")?)?;
    let mut level = Level::new(
        &blocks,
        &environment,
        facts,
        physics,
        states,
        random(int(get(m, "random")?)?)?,
    );
    level.difficulty = difficulty;
    level.halloween = field(m, "halloween").and_then(Value::as_bool) == Some(true);
    level.loot = Some(&loot.loot);
    if let Some(local) = field(m, "local") {
        let [time, inhabited, moon] = local.as_tuple_n::<3>().ok_or_else(bad)?;
        let moon = moon.as_number().ok_or_else(bad)?;
        let local = LocalDifficulty::new(difficulty, int(time)?, int(inhabited)?, moon);
        level.local = Some(local.effective);
    }
    let mut sensed = Vec::new();
    for e in get(m, "mobs")?.as_list().ok_or_else(bad)? {
        let [id, record] = e.as_tuple_n::<2>().ok_or_else(bad)?;
        let other = ms::restore(record)?.map_err(|_| bad())?;
        sensed.push(think::sensed(&ctx, int(id)? as i32, &other).ok_or_else(bad)?);
    }
    if let Some(raids) = field(m, "raids") {
        for r in raids.as_list().ok_or_else(bad)? {
            let raid = valimc_core::mobs::raids::Raid::from_value(r).ok_or_else(bad)?;
            level.raids.push(raid.spot());
        }
    }
    // Its pack, in a natural spawn's order (VMC-097d).
    let before = field(m, "before").map(|b| b.as_list().ok_or_else(bad));
    let before = before.transpose()?;
    for record in before.into_iter().flatten() {
        let mut other = ms::restore(record)?.map_err(|_| bad())?;
        think::ensure(&ctx, &mut other);
        let reason = other.body.mob.finalize.take().ok_or_else(bad)?;
        think::on_turn(&ctx, &mut other, &mut level, |t, kind| {
            t.pack = Some(1);
            kind.finalize(t, &reason);
        });
    }
    let reason = mob.body.mob.finalize.take().ok_or_else(bad)?;
    let effects = think::on_turn(&ctx, &mut mob, &mut level, |t, kind| {
        *t.sensing = Sensing::new(Default::default(), Vec::new(), sensed);
        t.pack = before.map(|_| 1);
        kind.finalize(t, &reason);
        std::mem::take(&mut t.effects)
    })
    .ok_or_else(bad)?;
    let vehicle = mob.body.mob.riding.vehicle;
    let mut jockey = vehicle.map(|_| "existing");
    let mut spawned = Vec::new();
    for e in &effects {
        if let Effect::SpawnBody(m) = e {
            if vehicle == Some(m.uuid) {
                jockey = Some("new");
            }
            spawned.push(mob_term::encode(
                env,
                &valimc_core::mobs::record::record(m),
            )?);
        }
    }
    let ty = Type::of(facts, &mob.body.entity_type).ok_or_else(bad)?;
    let young = ctx
        .kinds
        .kind(ty.id)
        .and_then(|k| k.young(&mob.body))
        .unwrap_or_else(|| mob.body.data.baby().unwrap_or(false));
    let hunted = mob
        .body
        .mob
        .ai
        .as_ref()
        .and_then(|m| m.state.as_ref())
        .and_then(|s| s.brain.as_deref())
        .and_then(|b| {
            b.memories
                .0
                .iter()
                .find(|(k, _)| k.name() == "hunted_recently")
                .and_then(|(_, (_, ttl))| *ttl)
        });
    let level_random = level.random.seed;
    let record = mob_term::encode(env, &valimc_core::mobs::record::record(&mob))?;
    let death = mob_term::decode(death)?;
    let died = match death.as_tuple_n::<2>() {
        None => None,
        Some([hit, by_player]) => {
            let hit = ms::hit_of(&rules, hit)?;
            mob.body.mob.player_memory = if by_player.as_bool() == Some(true) {
                100
            } else {
                0
            };
            let uuid = mob.uuid;
            let drops: Vec<(&str, i64)> =
                combat::equipment_drops(&rules, &mut mob.body, &uuid, Some(&hit))
                    .iter()
                    .map(|s| {
                        let name = items::item_id(s).and_then(|id| facts.items.name(id));
                        let damage =
                            items::component(s, "minecraft:damage").and_then(Value::as_int);
                        (name.unwrap_or_default(), damage.unwrap_or(0))
                    })
                    .collect();
            let after = mob.body.mob.ai.as_ref().map(|m| m.random.seed);
            Some((drops, after))
        }
    };
    Ok((record, young, hunted, jockey, spawned, level_random, died).encode(env))
}

/// Nothing to read.
struct NoBlocks;

impl BlockSource for NoBlocks {
    fn state(&self, _x: i32, _y: i32, _z: i32) -> Option<u16> {
        None
    }
}

/// `Animal.breed/2` of mob `parent` with `partner` (sensed beside it) over
/// the level random's state `random`, in the plains: `{parent record,
/// partner record (`bred`), child data, orb, parent random, level random}`.
#[rustler::nif]
fn mob_oracle_ai_breed<'a>(
    env: Env<'a>,
    parent: Term<'a>,
    partner: Term<'a>,
    random_state: i64,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let ctx = ms::ctx(&rules)?;
    let physics = crate::facts::PHYSICS.get().ok_or_else(bad)?;
    let states = crate::facts::STATES.get().ok_or_else(bad)?;
    let mut mob = made(&ctx, parent)?;
    let mut partner = made(&ctx, partner)?;
    let mut level = Level::new(
        &NoBlocks,
        &Unknown,
        rules.facts,
        physics,
        states,
        random(random_state)?,
    );
    // The partner has lived: its mind shows what others read of it.
    think::on_turn(&ctx, &mut partner, &mut level, |t, kind| kind.tick_start(t));
    let sensed = think::sensed(&ctx, 2, &partner).ok_or_else(bad)?;
    let partner_ref = Ref {
        kind: RefKind::Mob,
        uuid: partner.uuid,
    };
    let effects = think::on_turn(&ctx, &mut mob, &mut level, |t, kind| {
        *t.sensing = Sensing::new(Default::default(), Vec::new(), vec![sensed]);
        if let Some(seen) = t.sensing.entity(&partner_ref).map(Seen::of) {
            kind.breed(t, None, &seen);
        }
        std::mem::take(&mut t.effects)
    })
    .ok_or_else(bad)?;
    valimc_core::mobs::animals::bred(&mut partner.body.data);
    let child = effects.iter().find_map(|e| match e {
        Effect::Offspring { data, .. } => Some(data.clone()),
        Effect::Summon(pup) => {
            let fields = pup.body.data.fields().iter();
            Map::from_pairs(
                fields
                    .map(|(k, v)| (Value::Atom(k.clone()), v.clone()))
                    .collect(),
            )
            .map(Value::Map)
        }
        _ => None,
    });
    // One made whole, as its owner adopts it.
    let whole = effects.iter().find_map(|e| match e {
        Effect::Summon(child) => Some(valimc_core::mobs::record::record(child)),
        _ => None,
    });
    let orb = effects.iter().find_map(|e| match e {
        Effect::Orb { value, .. } => Some(*value),
        _ => None,
    });
    let after = mob.body.mob.ai.as_ref().map(|m| m.random.seed);
    Ok((
        mob_term::encode(env, &valimc_core::mobs::record::record(&mob))?,
        mob_term::encode(env, &valimc_core::mobs::record::record(&partner))?,
        mob_term::encode(env, &child.ok_or_else(bad)?)?,
        mob_term::encode(env, &whole.unwrap_or(NIL))?,
        orb,
        after,
        level.random.seed,
    )
        .encode(env))
}

/// The baby `parent` has from its spawn egg (`Kind::egg_baby`) over the
/// level random's state `random`, in no biome: its record or nil.
#[rustler::nif]
fn mob_oracle_ai_egg<'a>(env: Env<'a>, parent: Term<'a>, random_state: i64) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let ctx = ms::ctx(&rules)?;
    let physics = crate::facts::PHYSICS.get().ok_or_else(bad)?;
    let states = crate::facts::STATES.get().ok_or_else(bad)?;
    let mut mob = made(&ctx, parent)?;
    let mut level = Level::new(
        &NoBlocks,
        &Unknown,
        rules.facts,
        physics,
        states,
        random(random_state)?,
    );
    let baby = think::on_turn(&ctx, &mut mob, &mut level, |t, kind| kind.egg_baby(t)).flatten();
    match baby {
        None => Ok(rustler::types::atom::nil().encode(env)),
        Some(body) => {
            mob.body = body;
            mob_term::encode(env, &valimc_core::mobs::record::record(&mob))
        }
    }
}

/// `mob_finalize/2` of mobs made before their spawn finishes, each keeping
/// its record's random (a pack's members as the oracle made them).
#[rustler::nif]
fn mob_oracle_ai_finalize<'a>(
    env: Env<'a>,
    entries: Vec<ms::Finishing<'a>>,
    randoms: Vec<u64>,
) -> NifResult<Term<'a>> {
    ms::finalize(env, entries, randoms, true)
}

/// What mobs of `type_name` register for their AI (VMC-043n), as the
/// `mob_list` stage reads it of vanilla: `{goals, targets, brain}`, each
/// goal `{priority, vanilla's name, flags, whether it is built}`, the brain
/// nil or `{how many sensors, [{activity, [memory:condition], [memory it
/// erases], [{priority, behaviour}]}]}`, a behaviour not built "inert ...".
/// Nil for a type without a family. `data` replaces fields of a new mob's
/// data (a baby's age, a villager's profession).
#[rustler::nif]
fn mob_oracle_ai_list<'a>(
    env: Env<'a>,
    type_name: &str,
    data: Vec<(String, Term<'a>)>,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::ai::brain::Cond;
    use valimc_core::mobs::ai::goals::Idle;
    use valimc_core::mobs::kinds::Registration;
    let rules = ms::rules()?;
    let ctx = ms::ctx(&rules)?;
    let id = rules.facts.entities.id(type_name).ok_or_else(bad)?;
    let Some(kind) = ctx.kinds.kind(id) else {
        return Ok(rustler::types::atom::nil().encode(env));
    };
    let list = |goals: &[Registration]| -> Vec<(i32, String, u8, bool)> {
        goals
            .iter()
            .map(|r| (r.priority, r.name.to_owned(), r.flags, !r.goal.is::<Idle>()))
            .collect()
    };
    let mut fields = kind.data(id);
    for (key, value) in data {
        if !fields.set(&key, mob_term::decode(value)?) {
            return Err(bad());
        }
    }
    let registered = kind.goals(rules.facts, id);
    let brain = kind.brain().map(|family| {
        let mut random = LegacyRandom::new(1);
        let brain = family.brain(rules.facts, &[0; 16], &fields, &mut random);
        let activities: Vec<_> = brain
            .activities
            .iter()
            .map(|rule| {
                let asks: Vec<String> = rule
                    .requirements
                    .list()
                    .iter()
                    .map(|(m, c)| {
                        let c = match c {
                            Cond::Present => "value_present",
                            Cond::Absent => "value_absent",
                            Cond::Registered => "registered",
                        };
                        format!("{}:{c}", m.name())
                    })
                    .collect();
                let erases: Vec<&str> = rule.erase.iter().map(|m| m.name()).collect();
                let behaviors: Vec<(i32, String)> = brain
                    .behaviors
                    .iter()
                    .filter(|e| e.activity == rule.name)
                    .filter_map(|e| Some((e.priority, e.behavior.as_ref()?.described())))
                    .collect();
                (rule.name.name(), asks, erases, behaviors)
            })
            .collect();
        (brain.sensors.len(), activities)
    });
    Ok((list(&registered.goals), list(&registered.targets), brain).encode(env))
}
