//! A section's mobs (VMC-081d, `valimc_core::mobs::section`) for Elixir: the
//! `MobSection` resource its group process owns (as the Region resource:
//! only the owner changes it, `mob_section_give` hands it on with the
//! section), its records and rows, and the outside actions on its mobs.
//!
//! Records are `Store.record/1`'s terms. A mob's row is the
//! `%Valimc.Entity.NativeBody{}` the store keeps for it (what routing,
//! sensing and publication read), its `shown` nil where observers were last
//! shown the same. Events are the terms `Body.event_packet/3` takes (sound
//! seeds drawn here, as the Elixir's `:crypto` ones), effects the Elixir
//! effect tuples.
//!
//! The tick itself, over resident state, is `mob_tick`'s.

use crate::mob_section_level::{self, LevelEnv, SectionEnv};
use crate::mob_term;
use crate::mob_tick::Resident;
use crate::physics::{self as physics_nif, Vec3};
use crate::region::Region;
use rustler::types::tuple::get_tuple;
use rustler::{Atom, Encoder, Env, LocalPid, NifResult, ResourceArc, Term};
use std::cell::Cell;
use std::collections::HashMap;
use std::sync::atomic::AtomicBool;
use std::sync::{Mutex, OnceLock};
use valimc_core::mobs::ai::think::Ctx;
use valimc_core::mobs::ambient::armor_stand::StandHit;
use valimc_core::mobs::combat::{self, AiMind, Attacker, Event, Hit, Rules, SoundRef, Throw};
use valimc_core::mobs::kinds::gear;
use valimc_core::mobs::living::mob::{self as living_mob, Type};
use valimc_core::mobs::living::{body as living_body, effects, health};
use valimc_core::mobs::model::{MotionSet, NativeMob, Rung, Slot as EquipSlot};
use valimc_core::mobs::record::{self, RecordError, RecordFacts};
use valimc_core::mobs::section::{MobSection, Slot, Written};
use valimc_core::mobs::sensing::{Kind as RefKind, Ref};
use valimc_core::mobs::term::{Map, NIL, Value};
use valimc_core::mobs::tick::{self, Effect};

mod beside;
mod rows;
mod waypoints;

pub(crate) use rows::placed;
pub(crate) use rows::{effect, events_value, row, seed};

mod atoms {
    rustler::atoms! {
        ok, error, not_owner, poisoned, invalid, unsupported, duplicate, outside, missing,
        busy, native, fixed, done, dying, ignored,
        add, heal, ignite, extinguish, witnessed, witnesses, hurt, all, record_facts_missing, no_tick, remove, clear,
        blocked_by_item, push, answers, knock, hit_taken, provoke, thunder, raise, geyser,
        douse, rehydrate, turned,
    }
}

// ------------------------------------------------------------------ facts

static RECORD_FACTS: OnceLock<RecordFacts> = OnceLock::new();

/// Install the record codec's facts once per VM (`Valimc.Entity.NativeMobs`
/// passes `mob_record_facts/1`'s map); a second install keeps the first.
#[rustler::nif]
fn mob_section_install(facts: Term) -> NifResult<(Atom, bool)> {
    if RECORD_FACTS.get().is_some() {
        return Ok((atoms::ok(), false));
    }
    let facts = mob_term::decode(facts)?;
    let parsed = crate::mobs::parse_facts(&facts).ok_or(rustler::Error::BadArg)?;
    Ok((atoms::ok(), RECORD_FACTS.set(parsed).is_ok()))
}

fn record_facts() -> NifResult<&'static RecordFacts> {
    RECORD_FACTS.get().ok_or(rustler::Error::Term(
        Box::new(atoms::record_facts_missing()),
    ))
}

pub(crate) fn rules() -> NifResult<Rules<'static>> {
    Ok(Rules {
        facts: crate::mob_facts::facts()?,
        living: crate::mob_living::facts()?,
        families: crate::mob_facts::kinds()?,
        mind: &AiMind,
    })
}

pub(crate) fn fail(reason: Atom) -> rustler::Error {
    rustler::Error::Term(Box::new(reason))
}

// --------------------------------------------------------------- resource

/// A section's native mobs, owned by one process.
pub struct MobSectionRes {
    owner: Mutex<LocalPid>,
    inner: Mutex<Inner>,
    /// What the other sections' ticks read of its last one, apart from
    /// `inner`, so one can read it while this one ticks.
    pub(crate) notes: Mutex<Notes>,
    /// Whether `notes` say anything: most sections' do not, and every
    /// section's tick asks all of them.
    pub(crate) noted: AtomicBool,
}

/// What a section's tick leaves for the other sections of its group.
#[derive(Default)]
pub(crate) struct Notes {
    /// The POI claims its villagers hold.
    pub(crate) claims: valimc_core::mobs::ai::pois::Claims,
    /// The mobs of other sections that held one of this one's on four leads,
    /// and that tick (`Level::held_notes`).
    pub(crate) held: (Option<i64>, Vec<[u8; 16]>),
}

pub(crate) struct Inner {
    pub(crate) section: MobSection,
    /// The block view its ticks read (`mob_tick`).
    pub(crate) resident: Resident,
    /// Structure queries answered that the mob that asked has not taken
    /// yet (one whose goals did not run: NoAI), kept for its next ticks.
    pub(crate) located: HashMap<([u8; 16], u64), Option<[i32; 3]>>,
    /// The loading sounds its charging crossbows have played
    /// (`Level::crossbow_sounds`).
    pub(crate) crossbow_sounds: u8,
    /// The owners its animals missed lately (`Level::missed`), with the tick
    /// each was last looked for in.
    pub(crate) missed: HashMap<[u8; 16], i64>,
}

impl Inner {
    fn new(section: MobSection) -> Inner {
        Inner {
            section,
            resident: Resident::default(),
            located: Default::default(),
            crossbow_sounds: 0,
            missed: Default::default(),
        }
    }
}

#[rustler::resource_impl]
impl rustler::Resource for MobSectionRes {}

/// Whole mobs on their way to a sibling section of the same group.
pub struct MobParcel(Mutex<Vec<(i32, Box<Slot>)>>);

#[rustler::resource_impl]
impl rustler::Resource for MobParcel {}

pub(crate) fn read(res: &MobSectionRes) -> NifResult<std::sync::MutexGuard<'_, Inner>> {
    res.inner.lock().map_err(|_| fail(atoms::poisoned()))
}

/// A sibling section read while the caller holds its own: never waits. The
/// group's own sections are free while one of them ticks alone; one that
/// ticks beside it (`mob_tick`'s module doc), or that another group took
/// since the world's list was set, is left out rather than risk two that
/// wait on each other.
pub(crate) fn sibling(res: &MobSectionRes) -> Option<std::sync::MutexGuard<'_, Inner>> {
    res.inner.try_lock().ok()
}

/// A section beside one that ticks, both `owner`'s: its mobs may go in
/// and out of it (`section::guests`). None where another group took it.
pub(crate) fn beside(
    owner: LocalPid,
    res: &MobSectionRes,
) -> Option<std::sync::MutexGuard<'_, Inner>> {
    (owner == *res.owner.lock().ok()?).then_some(())?;
    res.inner.lock().ok()
}

pub(crate) fn owned<'a>(
    env: Env,
    res: &'a MobSectionRes,
) -> NifResult<std::sync::MutexGuard<'a, Inner>> {
    owned_by(env.pid(), res)
}

/// The section, where `owner` owns it.
pub(crate) fn owned_by(
    owner: LocalPid,
    res: &MobSectionRes,
) -> NifResult<std::sync::MutexGuard<'_, Inner>> {
    if owner != *res.owner.lock().map_err(|_| fail(atoms::poisoned()))? {
        return Err(fail(atoms::not_owner()));
    }
    read(res)
}

/// A new section `{sx, sz}` owned by the caller.
#[rustler::nif]
fn mob_section_new(env: Env, sx: i32, sz: i32) -> ResourceArc<MobSectionRes> {
    ResourceArc::new(MobSectionRes {
        owner: Mutex::new(env.pid()),
        inner: Mutex::new(Inner::new(MobSection::new((sx, sz)))),
        notes: Mutex::default(),
        noted: AtomicBool::new(false),
    })
}

/// Hand the section to `to` with its Region (`region_give`).
#[rustler::nif]
fn mob_section_give(env: Env, res: ResourceArc<MobSectionRes>, to: LocalPid) -> NifResult<Atom> {
    let mut owner = res.owner.lock().map_err(|_| fail(atoms::poisoned()))?;
    if env.pid() != *owner {
        return Err(fail(atoms::not_owner()));
    }
    *owner = to;
    Ok(atoms::ok())
}

/// The section's mob count and revision.
#[cfg(feature = "parity")]
#[rustler::nif]
fn mob_section_info(res: ResourceArc<MobSectionRes>) -> NifResult<(usize, u64)> {
    let inner = read(&res)?;
    Ok((inner.section.len(), inner.section.revision))
}

// ---------------------------------------------------------------- records

pub(crate) fn restore(value: &Value) -> NifResult<Result<NativeMob, Atom>> {
    Ok(match record::restore(value, record_facts()?) {
        Ok(mob) => Ok(mob),
        Err(RecordError::Invalid(_)) => Err(atoms::invalid()),
        Err(RecordError::Unsupported(_)) => Err(atoms::unsupported()),
    })
}

/// Adds the mobs of `entries` (`[{id, record}]`), all or none:
/// `{:ok, [{id, position, row}]}` or `{:error, {id, reason}}`. `written`:
/// a load's records, which its frames already hold.
#[rustler::nif]
fn mob_section_insert<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    entries: Vec<(i32, Term<'a>)>,
    written: bool,
) -> NifResult<Term<'a>> {
    insert(env, res, entries, written)
}

/// `mob_section_insert/3` past the normal scheduler's budget (many mobs).
#[rustler::nif(schedule = "DirtyCpu")]
fn mob_section_insert_dirty<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    entries: Vec<(i32, Term<'a>)>,
    written: bool,
) -> NifResult<Term<'a>> {
    insert(env, res, entries, written)
}

fn insert<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    entries: Vec<(i32, Term<'a>)>,
    written: bool,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let mut mobs = Vec::with_capacity(entries.len());
    for (id, term) in entries {
        let value = mob_term::decode(term)?;
        match restore(&value)? {
            Ok(mob) => {
                let w = written.then(|| Written::of_mob(&mob));
                mobs.push((id, mob, w))
            }
            Err(reason) => return Ok((atoms::error(), (id, reason)).encode(env)),
        }
    }
    let mut inner = owned(env, &res)?;
    let section = &mut inner.section;
    for (id, mob, _) in &mobs {
        let reason = if section.contains(*id)
            || mobs.iter().filter(|m| m.0 == *id).count() > 1
            || section.id_of(&mob.uuid).is_some()
        {
            Some(atoms::duplicate())
        } else if !section.holds(mob.position) && mob.body.mob.riding.vehicle.is_none() {
            Some(atoms::outside())
        } else {
            None
        };
        if let Some(reason) = reason {
            return Ok((atoms::error(), (*id, reason)).encode(env));
        }
    }
    let mut rows = Vec::with_capacity(mobs.len());
    for (id, mob, written) in mobs {
        section
            .insert(id, mob, written)
            .map_err(|_| fail(atoms::invalid()))?;
        rows.push(placed(env, &rules, section, id, true)?);
    }
    Ok((atoms::ok(), rows).encode(env))
}

/// The row of `record` (no section changes): `{:ok, {position, row,
/// record}}` (the record as the mob writes it) or `{:error, reason}`, for a
/// plan's worker that adopts a record.
#[rustler::nif]
fn mob_section_row<'a>(env: Env<'a>, term: Term<'a>) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let value = mob_term::decode(term)?;
    match restore(&value)? {
        Ok(mob) => {
            let mut slot = Slot::new(mob, None);
            let row = row(&rules, &mut slot, true);
            let p = slot.mob.position;
            let normal = record::record(&slot.mob);
            Ok((
                atoms::ok(),
                (
                    (p[0], p[1], p[2]),
                    mob_term::encode(env, &row)?,
                    mob_term::encode(env, &normal)?,
                ),
            )
                .encode(env))
        }
        Err(reason) => Ok((atoms::error(), reason).encode(env)),
    }
}

/// The body record of a fresh mob of `entity_type` (`Body.new/1`: its
/// family's data, full health, its family's air and motion), without the
/// store entry's uuid and position: `{:ok, record}`, or `{:error,
/// :invalid}` for a type that is not a mob.
#[rustler::nif]
fn mob_section_fresh<'a>(env: Env<'a>, entity_type: String) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let Some(ty) = rules.of(&entity_type).filter(|ty| ty.facts.living()) else {
        return Ok((atoms::error(), atoms::invalid()).encode(env));
    };
    let mob = NativeMob {
        uuid: [0; 16],
        position: [0.0; 3],
        hops: 0,
        body: living_body::fresh(&rules, ty),
    };
    let mut value = record::record(&mob);
    if let Value::Map(map) = &mut value {
        for key in ["kind", "uuid", "x", "y", "z", "hops"] {
            map.remove(&Value::atom(key));
        }
    }
    Ok((atoms::ok(), mob_term::encode(env, &value)?).encode(env))
}

/// `mob_section_fresh/1`'s record of a fresh mob at `size` (`setSize(size,
/// true)`: Oozing's slimes) facing `yaw`.
#[rustler::nif]
fn mob_section_fresh_sized<'a>(
    env: Env<'a>,
    entity_type: String,
    size: i64,
    yaw: f64,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let Some(ty) = rules.of(&entity_type).filter(|ty| ty.facts.living()) else {
        return Ok((atoms::error(), atoms::invalid()).encode(env));
    };
    let mut body = living_body::fresh(&rules, ty);
    if let Some(kind) = crate::mob_facts::kinds()?.kind(ty.id) {
        kind.resize(&rules, &mut body, size);
    }
    body.yaw = yaw;
    body.head_yaw = yaw;
    let mob = NativeMob {
        uuid: [0; 16],
        position: [0.0; 3],
        hops: 0,
        body,
    };
    let mut value = record::record(&mob);
    if let Value::Map(map) = &mut value {
        for key in ["kind", "uuid", "x", "y", "z", "hops"] {
            map.remove(&Value::atom(key));
        }
    }
    Ok((atoms::ok(), mob_term::encode(env, &value)?).encode(env))
}

/// What dead mob `id`'s effects do as it is removed
/// (`triggerOnDeathMobEffects`, `living::removal::removed`), from its own
/// random: `{{x, y, z}, height, actions}`, each action `{:wind_burst,
/// strength}`, `{:cobwebs, count, cells}` or `{:slimes, count}`; nil for a
/// missing mob.
#[rustler::nif]
fn mob_section_removed<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    griefing: bool,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let mut inner = owned(env, &res)?;
    let Some(slot) = inner.section.get_mut(id) else {
        return Ok(rustler::types::atom::nil().encode(env));
    };
    let mob = &mut slot.mob;
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return Ok(rustler::types::atom::nil().encode(env));
    };
    let [_, height, _] = living_body::dimensions(&rules, ty, &mob.body);
    let p = mob.position;
    let cell = [
        p[0].floor() as i32,
        p[1].floor() as i32,
        p[2].floor() as i32,
    ];
    let effects = mob.body.mob.living.effects.clone();
    let uuid = mob.uuid;
    let random = combat::random(&mut mob.body.mob, &uuid);
    let actions = removal_terms(
        &rules.living.effects,
        &effects,
        random,
        cell,
        false,
        griefing,
    );
    let actions = mob_term::encode(env, &Value::List(actions))?;
    Ok(((p[0], p[1], p[2]), height, actions).encode(env))
}

/// A player's effects `ids` as it goes (`mob_section_removed/3`'s actions,
/// Weaving whatever the rules), drawn from a random seeded with `seed`.
#[rustler::nif]
fn effect_removal<'a>(
    env: Env<'a>,
    ids: Vec<i32>,
    cell: (i32, i32, i32),
    seed: i64,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let rung = Rung {
        ticks: 1,
        amplifier: 0,
        ambient: false,
        particles: true,
        icon: true,
    };
    let mut effects = valimc_core::mobs::model::Effects::default();
    for id in ids {
        effects::add(&mut effects, id, rung);
    }
    let mut random = valimc_core::mobs::random::LegacyRandom::new(seed);
    let cell = [cell.0, cell.1, cell.2];
    let actions = removal_terms(
        &rules.living.effects,
        &effects,
        &mut random,
        cell,
        true,
        true,
    );
    mob_term::encode(env, &Value::List(actions))
}

/// `InfestedMobEffect.onMobHurt` on a player facing `pitch` and `yaw`, drawn
/// from a random seeded with `seed`: the silverfish's velocities.
#[rustler::nif]
fn effect_infested(seed: i64, pitch: f64, yaw: f64) -> Vec<(f64, f64, f64)> {
    let mut random = valimc_core::mobs::random::LegacyRandom::new(seed);
    valimc_core::mobs::living::removal::infested(&mut random, pitch, yaw)
        .into_iter()
        .map(|[x, y, z]| (x, y, z))
        .collect()
}

pub(crate) fn removal_terms(
    ids: &valimc_core::mobs::living::facts::EffectIds,
    effects: &valimc_core::mobs::model::Effects,
    random: &mut valimc_core::mobs::random::LegacyRandom,
    cell: [i32; 3],
    player: bool,
    griefing: bool,
) -> Vec<Value> {
    use valimc_core::mobs::living::removal::{self, Removed};
    removal::removed(ids, effects, random, cell, player, griefing)
        .into_iter()
        .map(|r| match r {
            Removed::WindBurst(strength) => {
                Value::tuple([Value::atom("wind_burst"), Value::Float(f64::from(strength))])
            }
            Removed::Cobwebs { count, cells } => Value::tuple([
                Value::atom("cobwebs"),
                Value::Int(i64::from(count)),
                Value::List(
                    cells
                        .into_iter()
                        .map(|[x, y, z]| Value::tuple([x, y, z].map(|c| Value::Int(i64::from(c)))))
                        .collect(),
                ),
            ]),
            Removed::Slimes(count) => {
                Value::tuple([Value::atom("slimes"), Value::Int(i64::from(count))])
            }
        })
        .collect()
}

/// The entity properties loot tables read of mob `id` (its family's: a
/// sheep's colour, a variant, a cube's size), as `[{name, value}]`; empty
/// for a missing mob.
#[rustler::nif]
fn mob_section_properties(
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<Vec<(String, String)>> {
    let rules = rules()?;
    let inner = read(&res)?;
    let Some(slot) = inner.section.get(id) else {
        return Ok(Vec::new());
    };
    let body = &slot.mob.body;
    Ok(rules
        .of(&body.entity_type)
        .map(|ty| rules.family(ty).loot_properties(body))
        .unwrap_or_default())
}

/// The living types that have a family (`Kind`), as names: what ValiMC runs.
#[rustler::nif]
fn mob_section_types() -> NifResult<Vec<String>> {
    let rules = rules()?;
    let kinds = crate::mob_facts::kinds()?;
    Ok(rules
        .facts
        .entities
        .types()
        .filter(|t| t.living() && kinds.native(t.id))
        .map(|t| t.name.clone())
        .collect())
}

/// The living types whose families take a lead (`canBeLeashed`), as
/// names.
#[rustler::nif]
fn mob_section_leashable() -> NifResult<Vec<String>> {
    let rules = rules()?;
    let kinds = crate::mob_facts::kinds()?;
    Ok(rules
        .facts
        .entities
        .types()
        .filter(|t| t.living())
        .filter(|t| kinds.kind(t.id).is_some_and(|k| k.leashable()))
        .map(|t| t.name.clone())
        .collect())
}

/// Whether mob `id` may be put on a lead now (`canBeLeashed` of a living
/// mob), and whether it is a baby: `{takes, young}`.
#[rustler::nif]
fn mob_section_leadable(res: ResourceArc<MobSectionRes>, id: i32) -> NifResult<(bool, bool)> {
    let rules = rules()?;
    let kinds = crate::mob_facts::kinds()?;
    let inner = read(&res)?;
    let Some(slot) = inner.section.get(id) else {
        return Ok((false, false));
    };
    let body = &slot.mob.body;
    let kind = rules
        .facts
        .entities
        .id(&body.entity_type)
        .and_then(|t| kinds.kind(t));
    Ok(kind.map_or((false, false), |k| {
        let young = k.young(body).unwrap_or_else(|| {
            body.data.baby().unwrap_or(false) || k.animal() && body.data.age().unwrap_or(0) < 0
        });
        let takes = k.leashable() && k.leash_allowed(body) && living_mob::alive(&body.mob);
        (takes, young)
    }))
}

/// Nothing to read: a pack finishes from its members and the level's
/// random alone.
struct NoBlocks;

impl valimc_core::physics::source::BlockSource for NoBlocks {
    fn state(&self, _x: i32, _y: i32, _z: i32) -> Option<u16> {
        None
    }
}

/// Mobs that finish their spawn as they are made (`finalizeSpawn`): a
/// natural spawn's packs, each pack as a group
/// (`mobs::ai::spawn_group`), and a bucket's release, as its family's.
/// `entries` `[{slot, pack, decision, biome, record}]` in spawn order (`slot` the
/// index of its section's level random in `randoms`, `pack` its pack's
/// number or nil, `decision` a tropical fish school's decision or nil,
/// `biome` the id of the one it stands in (a wolf's, else nil),
/// `record` a fresh mob's with its pending reason). `{:ok, {[{record,
/// school, made}], randoms}}`, `school` a pack's schooling fish's `{leader,
/// size}` (nil for others), `made` the records of the mobs its spawn made
/// (a zombie horse's rider).
#[rustler::nif]
fn mob_finalize<'a>(
    env: Env<'a>,
    entries: Vec<Finishing<'a>>,
    randoms: Vec<u64>,
) -> NifResult<Term<'a>> {
    finalize(env, entries, randoms, false)
}

/// A mob finishing its spawn, as `mob_finalize` takes it.
pub(crate) type Finishing<'a> = (usize, Option<i64>, Option<bool>, Option<u16>, Term<'a>);

/// Surroundings that know one biome and no light.
pub(crate) struct OneBiome(pub Option<u16>);

impl valimc_core::mobs::level::Environment for OneBiome {
    fn light(&self, _p: [i32; 3]) -> Option<(u8, u8)> {
        None
    }
    fn biome(&self, _p: [i32; 3]) -> Option<u16> {
        self.0
    }
}

/// `mob_finalize`'s work; `made`: each mob's mind is made before its spawn
/// finishes and keeps its record's random (an oracle's mob, whose random
/// is as its constructor left it).
pub(crate) fn finalize<'a>(
    env: Env<'a>,
    entries: Vec<Finishing<'a>>,
    randoms: Vec<u64>,
    made: bool,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::ai::{effect::Effect, spawn_group, think};
    use valimc_core::mobs::level::Level;
    use valimc_core::mobs::model::NativeMob;
    use valimc_core::mobs::random::LegacyRandom;
    let rules = rules()?;
    let ctx = ctx(&rules)?;
    let physics = crate::facts::PHYSICS.get().ok_or(rustler::Error::BadArg)?;
    let states = crate::facts::STATES.get().ok_or(rustler::Error::BadArg)?;
    let mut randoms: Vec<LegacyRandom> = randoms
        .into_iter()
        .map(|seed| LegacyRandom { seed })
        .collect();
    let mut groups: HashMap<i64, Option<spawn_group::Group>> = Default::default();
    let mut packed = std::collections::HashSet::new();
    let mut schools = spawn_group::Schools::new();
    let mut companions: HashMap<[u8; 16], Vec<Box<NativeMob>>> = HashMap::new();
    let mut mobs = Vec::with_capacity(entries.len());
    for (slot, pack, decision, biome, term) in entries {
        let mut mob = match restore(&mob_term::decode(term)?)? {
            Ok(mob) => mob,
            Err(reason) => return Ok((atoms::error(), reason).encode(env)),
        };
        if made {
            let kept = mob.body.mob.ai.as_ref().map(|m| m.random);
            think::ensure(&ctx, &mut mob);
            if let (Some(random), Some(mind)) = (kept, mob.body.mob.ai.as_mut()) {
                mind.random = random;
            }
        }
        let random = randoms.get_mut(slot).ok_or(rustler::Error::BadArg)?;
        if let Some(reason) = mob.body.mob.finalize.take() {
            let place = OneBiome(biome);
            let mut level = Level::new(&NoBlocks, &place, rules.facts, physics, states, *random);
            match pack {
                Some(pack) => {
                    packed.insert(mob.uuid);
                    let group = groups.entry(pack).or_default();
                    let effects = think::on_turn(&ctx, &mut mob, &mut level, |t, _| {
                        spawn_group::finalize(t, &reason, group, decision, &mut schools);
                        std::mem::take(&mut t.effects)
                    });
                    for e in effects.unwrap_or_default() {
                        if let Effect::SpawnBody(other) = e {
                            companions.entry(mob.uuid).or_default().push(other);
                        }
                    }
                }
                None => {
                    think::on_turn(&ctx, &mut mob, &mut level, |t, kind| {
                        kind.finalize(t, &reason)
                    });
                }
            }
            *random = level.random;
        }
        mobs.push(mob);
    }
    let mut out = Vec::with_capacity(mobs.len());
    for mob in &mobs {
        let schooling = packed.contains(&mob.uuid)
            && matches!(
                mob.body.entity_type.as_str(),
                "minecraft:cod" | "minecraft:salmon" | "minecraft:tropical_fish"
            );
        let school = schooling.then(|| {
            let s = schools.get(&mob.uuid).copied().unwrap_or_default();
            (s.leader.map(|l| l.to_vec()), s.school)
        });
        let school = match school {
            Some((leader, size)) => {
                let leader = match leader {
                    Some(bytes) => {
                        let mut b =
                            rustler::OwnedBinary::new(bytes.len()).ok_or(rustler::Error::BadArg)?;
                        b.as_mut_slice().copy_from_slice(&bytes);
                        b.release(env).encode(env)
                    }
                    None => rustler::types::atom::nil().encode(env),
                };
                (leader, size).encode(env)
            }
            None => rustler::types::atom::nil().encode(env),
        };
        let made = companions.get(&mob.uuid).into_iter().flatten();
        let made = made
            .map(|m| mob_term::encode(env, &record::record(m)))
            .collect::<NifResult<Vec<_>>>()?;
        out.push((mob_term::encode(env, &record::record(mob))?, school, made));
    }
    let randoms: Vec<u64> = randoms.iter().map(|r| r.seed).collect();
    Ok((atoms::ok(), (out, randoms)).encode(env))
}

/// The records of mobs `ids` as they are now (`:all`: every mob's, one
/// whose move out is pending where it was), by any process (a plan's worker
/// withdrawing them): `[record]` in the order asked, a missing one left
/// out.
#[rustler::nif]
fn mob_section_records<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    ids: Term<'a>,
) -> NifResult<Term<'a>> {
    let inner = read(&res)?;
    let section = &inner.section;
    let values: Vec<Value> = if ids.decode::<Atom>().ok() == Some(atoms::all()) {
        section.records()
    } else {
        ids.decode::<Vec<i32>>()?
            .into_iter()
            .filter_map(|id| section.get(id))
            .map(|s| record::record(&s.mob))
            .collect()
    };
    let terms = values
        .iter()
        .map(|v| mob_term::encode(env, v))
        .collect::<NifResult<Vec<_>>>()?;
    Ok(terms.encode(env))
}

/// Takes mobs `ids` out whole, for a sibling section of the group
/// (`mob_section_put/4`): `{:ok, parcel}`.
#[rustler::nif]
fn mob_section_take(
    env: Env,
    res: ResourceArc<MobSectionRes>,
    ids: Vec<i32>,
) -> NifResult<(Atom, ResourceArc<MobParcel>)> {
    let mut inner = owned(env, &res)?;
    let mut out = Vec::new();
    for id in ids {
        if let Some(mut slot) = inner.section.remove(id) {
            slot.before = None;
            slot.start = None;
            slot.pending = false;
            slot.written = None;
            out.push((id, slot));
        }
    }
    Ok((atoms::ok(), ResourceArc::new(MobParcel(Mutex::new(out)))))
}

/// Puts a parcel's mob in as mob `id` (the id its store gave it), handed on
/// `hops` times now: `{:ok, {id, position, row}}`, or `{:error, reason}` with
/// the parcel kept.
#[rustler::nif]
fn mob_section_put<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    parcel: ResourceArc<MobParcel>,
    id: i32,
    hops: u64,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let mut inner = owned(env, &res)?;
    let mut mobs = parcel.0.lock().map_err(|_| fail(atoms::poisoned()))?;
    let Some((_, mut slot)) = mobs.pop() else {
        return Ok((atoms::error(), atoms::missing()).encode(env));
    };
    slot.mob.hops = hops;
    let shown = slot.shown.clone();
    match inner.section.insert(id, slot.mob.clone(), None) {
        Ok(()) => {
            if let Some(s) = inner.section.peek_mut(id) {
                s.shown = shown;
                s.ticked = slot.ticked;
                s.aged = slot.aged;
                s.idle = slot.idle;
                s.lived = slot.lived;
            }
            let placed = placed(env, &rules, &mut inner.section, id, true)?;
            Ok((atoms::ok(), placed).encode(env))
        }
        Err(e) => {
            mobs.push((id, slot));
            let reason = match e {
                valimc_core::mobs::section::InsertError::Outside => atoms::outside(),
                _ => atoms::duplicate(),
            };
            Ok((atoms::error(), reason).encode(env))
        }
    }
}

/// Removes mobs `ids` (despawned, discarded, done dying): `{:ok, [{id,
/// position, row}]}`, the rows of the mobs riding changed for (VMC-044e4:
/// a vehicle's passengers put down, a rider's vehicle left empty).
#[rustler::nif]
fn mob_section_remove<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    ids: Vec<i32>,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let mut inner = owned(env, &res)?;
    let mut changed = Vec::new();
    for &id in &ids {
        changed.extend(valimc_core::mobs::riding::removed(
            &rules,
            &mut inner.section,
            id,
        ));
        inner.section.remove(id);
    }
    changed.sort_unstable();
    changed.dedup();
    let mut rows = Vec::new();
    for id in changed {
        if !ids.contains(&id) && inner.section.contains(id) {
            rows.push(placed(env, &rules, &mut inner.section, id, false)?);
        }
    }
    Ok((atoms::ok(), rows).encode(env))
}

/// The records a frame writes now: `{[{uuid, record | nil}], waiting}`.
#[rustler::nif]
fn mob_section_cut<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    full: bool,
) -> NifResult<Term<'a>> {
    let mut inner = owned(env, &res)?;
    let cut = inner.section.cut(full);
    let records = cut
        .records
        .iter()
        .map(|(uuid, value)| {
            Ok((
                crate::binary(env, uuid),
                match value {
                    Some(v) => mob_term::encode(env, v)?,
                    None => rustler::types::atom::nil().encode(env),
                },
            ))
        })
        .collect::<NifResult<Vec<_>>>()?;
    Ok((records, cut.waiting).encode(env))
}

/// Every record taken as written (a checkpoint or a load holds them).
#[rustler::nif]
fn mob_section_baseline(env: Env, res: ResourceArc<MobSectionRes>) -> NifResult<Atom> {
    owned(env, &res)?.section.baseline();
    Ok(atoms::ok())
}

// --------------------------------------------------------------------- tick

pub(crate) fn ctx<'a>(rules: &'a Rules<'a>) -> NifResult<Ctx<'a>> {
    Ok(Ctx {
        rules,
        kinds: crate::mob_facts::kinds()?,
        paths: crate::path::path_facts().ok_or(rustler::Error::BadArg)?,
    })
}

pub(crate) fn families<'a>(rules: &Rules<'a>) -> NifResult<tick::Families<'a>> {
    Ok(tick::Families {
        kinds: crate::mob_facts::kinds()?,
        facts: rules.facts,
    })
}

pub(crate) fn section_env<'a>(
    rules: &Rules<'a>,
    region: Option<&'a Region>,
    view: &'a physics_nif::View<physics_nif::SnapshotArc>,
    level: &'a LevelEnv,
) -> SectionEnv<'a> {
    SectionEnv {
        region,
        around: &[],
        view,
        facts: rules.facts,
        wet: level.wet,
        sea_level: level.sea_level,
        plains: rules
            .facts
            .registries
            .id("minecraft:worldgen/biome", "minecraft:plains")
            .unwrap_or(0) as u16,
        tops: level.tops.as_ref(),
        no_chunks: level.no_chunks,
    }
}

/// The pending moves out of the section: those of `kept` went ahead, the
/// others go back to their state before the tick.
#[rustler::nif]
fn mob_section_settle(
    env: Env,
    res: ResourceArc<MobSectionRes>,
    kept: Vec<i32>,
) -> NifResult<Atom> {
    let mut inner = owned(env, &res)?;
    tick::settle(&mut inner.section, &kept);
    Ok(atoms::ok())
}

// ------------------------------------------------------- outside actions

fn number(v: &Value) -> NifResult<f64> {
    v.as_number().ok_or(rustler::Error::BadArg)
}

fn vec2(v: &Value) -> NifResult<[f64; 2]> {
    let [x, z] = v.as_tuple_n::<2>().ok_or(rustler::Error::BadArg)?;
    Ok([number(x)?, number(z)?])
}

fn vec3(v: &Value) -> NifResult<[f64; 3]> {
    v.as_tuple_n::<3>()
        .ok_or(rustler::Error::BadArg)
        .and_then(|[x, y, z]| Ok([number(x)?, number(y)?, number(z)?]))
}

fn field<'a>(map: &'a Map, key: &str) -> Option<&'a Value> {
    map.get_atom(key).filter(|v| !v.is_nil())
}

fn damage_type(rules: &Rules, v: &Value) -> NifResult<u16> {
    let name = match v.as_map() {
        Some(m) => m.get_atom("type").and_then(|t| t.as_atom()),
        None => v.as_atom(),
    }
    .ok_or(rustler::Error::BadArg)?;
    rules
        .facts
        .damage_types
        .id(name.as_str())
        .ok_or(rustler::Error::BadArg)
}

pub(crate) fn attacker(v: &Value) -> NifResult<Attacker> {
    let m = v.as_map().ok_or(rustler::Error::BadArg)?;
    Ok(Attacker {
        uuid: m
            .get_atom("uuid")
            .and_then(Value::as_binary)
            .and_then(|b| b.try_into().ok())
            .ok_or(rustler::Error::BadArg)?,
        entity_id: m
            .get_atom("entity_id")
            .and_then(Value::as_int)
            .ok_or(rustler::Error::BadArg)? as i32,
        player: m
            .get_atom("player")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        entity_type: m
            .get_atom("type")
            .and_then(Value::as_binary)
            .map(|b| String::from_utf8_lossy(b).into_owned())
            .unwrap_or_default(),
        mainhand: field(m, "mainhand").cloned(),
        luck: field(m, "luck").and_then(Value::as_number).unwrap_or(0.0),
        owner: field(m, "owner")
            .and_then(Value::as_binary)
            .and_then(|b| b.try_into().ok()),
        properties: Vec::new(),
        creative: field(m, "creative").and_then(Value::as_bool) == Some(true),
    })
}

/// A hit as the Elixir's (`%{source, amount, attacker, direct, position,
/// direction, extra_knockback, lift, throw, bypass_immunity, killer}`).
fn hit(rules: &Rules, term: Term) -> NifResult<Hit> {
    hit_of(rules, &mob_term::decode(term)?)
}

/// `hit/2` of a decoded term.
pub(crate) fn hit_of(rules: &Rules, v: &Value) -> NifResult<Hit> {
    let m = v.as_map().ok_or(rustler::Error::BadArg)?;
    let mut hit = Hit::new(
        damage_type(rules, m.get_atom("source").ok_or(rustler::Error::BadArg)?)?,
        field(m, "amount").map(number).transpose()?.unwrap_or(0.0),
    );
    hit.attacker = field(m, "attacker").map(attacker).transpose()?;
    hit.direct = field(m, "direct").map(attacker).transpose()?;
    hit.position = field(m, "position").map(vec3).transpose()?;
    hit.direction = field(m, "direction").map(vec2).transpose()?;
    hit.extra_knockback = match field(m, "extra_knockback") {
        Some(v) => {
            let [power, direction] = v.as_tuple_n::<2>().ok_or(rustler::Error::BadArg)?;
            Some((number(power)?, vec2(direction)?))
        }
        None => None,
    };
    hit.lift = field(m, "lift").map(number).transpose()?;
    // `{power, {n, r, g}}`.
    hit.throw = match field(m, "throw") {
        Some(v) => {
            let [power, drawn] = v.as_tuple_n::<2>().ok_or(rustler::Error::BadArg)?;
            let [n, r, g] = drawn.as_tuple_n::<3>().ok_or(rustler::Error::BadArg)?;
            let n = n.as_int().ok_or(rustler::Error::BadArg)? as i32;
            Some((
                number(power)?,
                Throw(n, number(r)? as f32, number(g)? as f32),
            ))
        }
        None => None,
    };
    hit.bypass_immunity = field(m, "bypass_immunity").and_then(Value::as_bool) == Some(true);
    hit.killer = field(m, "killer").cloned();
    hit.dragon_part = field(m, "dragon_part")
        .and_then(Value::as_int)
        .map(|p| p as u8);
    hit.post_attack = field(m, "post_attack").and_then(Value::as_bool) == Some(true);
    hit.weather = match field(m, "weather").and_then(Value::as_tuple_n::<2>) {
        Some([thunders, sky]) => (
            thunders.as_bool() == Some(true),
            sky.as_bool() == Some(true),
        ),
        None => (false, false),
    };
    hit.seen = field(m, "seen")
        .and_then(valimc_core::mobs::living::enchant::EntityView::of)
        .map(Box::new);
    hit.stab = match field(m, "stab") {
        Some(v) => {
            let [damages, knockback] = v.as_tuple_n::<2>().ok_or(rustler::Error::BadArg)?;
            Some((
                damages.as_bool() == Some(true),
                knockback.as_bool() == Some(true),
            ))
        }
        None => None,
    };
    hit.stand = field(m, "stand").and_then(Value::as_map).map(|s| StandHit {
        tick: field(s, "tick").and_then(Value::as_int).unwrap_or(0),
        creative: field(s, "creative").and_then(Value::as_bool) == Some(true),
        may_build: field(s, "may_build").and_then(Value::as_bool) != Some(false),
    });
    // `{eye, {yaw, pitch}, feet}`.
    hit.aim = match field(m, "aim") {
        Some(v) => {
            let [eye, look, feet] = v.as_tuple_n::<3>().ok_or(rustler::Error::BadArg)?;
            let [yaw, pitch] = vec2(look)?;
            Some(combat::Aim {
                eye: vec3(eye)?,
                look: valimc_core::mobs::ai::fmath::view_vector(pitch, yaw),
                feet: vec3(feet)?,
            })
        }
        None => None,
    };
    hit.burning = field(m, "burning").and_then(Value::as_bool) == Some(true);
    hit.sweep = field(m, "sweep").and_then(Value::as_bool) == Some(true);
    hit.punch = match field(m, "punch") {
        Some(v) => {
            let [power, along] = v.as_tuple_n::<2>().ok_or(rustler::Error::BadArg)?;
            Some((number(power)?, vec2(along)?))
        }
        None => None,
    };
    hit.effects = field(m, "effect")
        .and_then(combat::Hit::effect_of)
        .into_iter()
        .chain(
            field(m, "effects")
                .and_then(Value::as_list)
                .into_iter()
                .flatten()
                .filter_map(combat::Hit::effect_of),
        )
        .collect();
    Ok(hit)
}

/// Runs `f` on mob `id` (its living rules, `rules`), then reports its row:
/// `{:ok, {result, events, {position, row}}}`.
pub(crate) fn act<'a, R: Encoder>(
    env: Env<'a>,
    res: &MobSectionRes,
    id: i32,
    f: impl FnOnce(&Rules, &mut NativeMob, &mut Vec<Event>) -> R,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let mut inner = owned(env, res)?;
    let section = &mut inner.section;
    let slot = section.get_mut(id).ok_or_else(|| fail(atoms::missing()))?;
    let mut events = Vec::new();
    let result = f(&rules, &mut slot.mob, &mut events);
    let row = row(&rules, slot, false);
    let p = slot.mob.position;
    section.relocate(id);
    let events = events_value(&rules, &events);
    Ok((
        atoms::ok(),
        (
            result,
            mob_term::encode(env, &events)?,
            ((p[0], p[1], p[2]), mob_term::encode(env, &row)?),
        ),
    )
        .encode(env))
}

/// `Combat.resolve/2` of `hit` on mob `id`: `{:ok, {outcome, events,
/// {position, row}}}` with `outcome` `{hurt, full, died, previous,
/// health, {resisted, absorbed}, {post-attack actions on the attacker, what
/// enchantments do around it}}`.
#[rustler::nif]
fn mob_section_hurt<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    hit_term: Term<'a>,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let hit = hit(&rules, hit_term)?;
    act(env, &res, id, |rules, mob, events| {
        let (more, r) = combat::resolve(rules, mob, &hit);
        events.extend(more);
        (
            r.hurt,
            r.full,
            r.died,
            r.previous,
            r.health,
            (r.spared.resisted, r.spared.absorbed),
            (
                crate::enchant::Actions(r.post),
                crate::enchant::Around(r.around),
            ),
        )
    })
}

/// `Combat.hit_body/3` (a mob's melee landing mid-tick): `{:ok, {hurt,
/// events, {position, row}}}`; `timers`: it has not ticked yet, so its hurt
/// timers run now.
#[rustler::nif]
fn mob_section_hit<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    hit_term: Term<'a>,
    push: Option<Vec3>,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let hit = hit(&rules, hit_term)?;
    act(env, &res, id, |rules, mob, events| {
        if let Some((x, y, z)) = push {
            living_body::push(&mut mob.body, [x, y, z]);
        }
        let (more, hurt) = if hit.amount > 0.0 {
            combat::hit_body(rules, mob, &hit)
        } else {
            (Vec::new(), false)
        };
        events.extend(more);
        (hurt, living_mob::alive(&mob.body.mob))
    })
}

/// `/kill` (`Store.kill/2`): `{:ok, {dying, events, {position, row}}}`,
/// `dying` false for one already dying.
#[rustler::nif]
fn mob_section_kill<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<Term<'a>> {
    act(env, &res, id, |rules, mob, events| {
        living_body::kill(rules, mob, events)
    })
}

/// An explosion's push alone (`Body.push/2`): `{:ok, {nil, [], {position,
/// row}}}`. One in the ground ignores it.
#[rustler::nif]
fn mob_section_push<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    impulse: Vec3,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    act(env, &res, id, |_, mob, _| {
        if !braced(&rules, mob) {
            living_body::push(&mut mob.body, [impulse.0, impulse.1, impulse.2]);
        }
    })
}

/// `Body.hurt/3` of damage type `source` (an explosion, a falling anvil),
/// caused by `attacker` when it has one (a wither's blast, VMC-045b2a), then
/// the explosion's push when given (`Explosion.change/2`).
#[rustler::nif]
fn mob_section_blast<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    source: Atom,
    amount: f64,
    impulse: Option<Vec3>,
    by: Term<'a>,
) -> NifResult<Term<'a>> {
    let by = mob_term::decode(by)?;
    let by = if by.as_map().is_some() {
        Some(attacker(&by)?)
    } else {
        None
    };
    let rules = rules()?;
    let source_name = source.encode(env).atom_to_string()?;
    let source = rules
        .facts
        .damage_types
        .id(&source_name)
        .ok_or(rustler::Error::BadArg)?;
    act(env, &res, id, |rules, mob, events| {
        if buried(rules, mob) {
            return;
        }
        let hit = Hit {
            attacker: by.clone(),
            direct: by.clone(),
            ..Hit::new(source, amount)
        };
        if let Some((more, _)) = combat::hurt_body(rules, mob, None, &hit) {
            events.extend(more);
        }
        if let Some((x, y, z)) = impulse.filter(|_| !braced(rules, mob)) {
            living_body::push(&mut mob.body, [x, y, z]);
        }
    })
}

/// The vehicle mob `id` rides fell `distance` onto block `state` (VMC-046b2):
/// `{:ok, {nil, events, {position, row}}}`.
#[rustler::nif]
fn mob_section_land<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    state: u16,
    distance: f64,
) -> NifResult<Term<'a>> {
    act(env, &res, id, |rules, mob, events| {
        if let Some(ty) = Type::of(rules.facts, &mob.body.entity_type) {
            valimc_core::mobs::vitals::landing(rules, ty, mob, events, state, distance, None);
        }
    })
}

/// Whether it is in the ground (`ignoreExplosion`).
fn buried(rules: &Rules, mob: &NativeMob) -> bool {
    rules
        .of(&mob.body.entity_type)
        .is_some_and(|ty| rules.family(ty).buried(&mob.body))
}

/// Whether nothing pushes it now (`Family::braced`).
fn braced(rules: &Rules, mob: &NativeMob) -> bool {
    rules
        .of(&mob.body.entity_type)
        .is_some_and(|ty| rules.family(ty).braced(&mob.body))
}

/// The heart that holds creaking `id` broke, by player `by` or none
/// (`living_body::tear`): `{:ok, {dying, events, {position, row}}}`.
#[rustler::nif]
fn mob_section_tear<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    by: Option<rustler::Binary<'a>>,
) -> NifResult<Term<'a>> {
    let by = by
        .map(|b| <[u8; 16]>::try_from(b.as_slice()).map_err(|_| rustler::Error::BadArg))
        .transpose()?;
    act(env, &res, id, |rules, mob, events| {
        living_body::tear(rules, mob, by, events)
    })
}

/// `Body.name/2`: a name tag's name and persistence.
#[rustler::nif]
fn mob_section_name<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    name: Term<'a>,
) -> NifResult<Term<'a>> {
    let name = mob_term::decode(name)?;
    act(env, &res, id, |_, mob, _| {
        living_body::name(&mut mob.body, name)
    })
}

/// `/data` on mob `id` (`Entity.load`): the fields `patch` gives
/// (`Valimc.Entity.EntityTag`'s, `mobs::patch::apply`) put on it while it
/// lives on, its mind as it was. `{:ok, {alive, events, {position, row}}}`.
#[rustler::nif]
fn mob_section_patch<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    patch: Term<'a>,
) -> NifResult<Term<'a>> {
    let patch = mob_term::decode(patch)?;
    let registry = crate::mob_facts::kinds()?;
    act(env, &res, id, |rules, mob, _| {
        if let Some(ty) = rules.of(&mob.body.entity_type) {
            let kind = registry.kind(ty.id);
            valimc_core::mobs::patch::apply(rules, ty, kind, &mut mob.body, &patch);
        }
        living_mob::alive(&mob.body.mob)
    })
}

/// A dispenser's equipment on mob `id` (`dispenseEquipment`): a living mob
/// that picks up loot and has nothing in `slot` wears `stack`, which it then
/// always drops unworn, and it never despawns. `{:ok, {worn, events,
/// {position, row}}}`.
#[rustler::nif]
fn mob_section_equip<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    slot: &str,
    stack: Term<'a>,
) -> NifResult<Term<'a>> {
    let slot = EquipSlot::from_name(slot).ok_or(rustler::Error::BadArg)?;
    let stack = mob_term::decode(stack)?;
    let registry = crate::mob_facts::kinds()?;
    act(env, &res, id, |rules, mob, events| {
        // One that is no mob (an armour stand) says so itself, and neither
        // its drops nor its despawning change.
        let kind = rules
            .of(&mob.body.entity_type)
            .and_then(|ty| registry.kind(ty.id));
        let own = kind.and_then(|kind| kind.dressed(&mob.body, slot));
        let takes = own.unwrap_or_else(|| {
            kind.is_none_or(|kind| kind.uses_slot(&mob.body, slot))
                && (mob.body.mob.can_pick_up_loot
                    || kind.is_some_and(|kind| kind.takes_dispensed(&mob.body, slot)))
        });
        if !living_mob::alive(&mob.body.mob) || !takes || mob.body.mob.equipment.get(slot).is_some()
        {
            return false;
        }
        events.extend(gear::equip_event(rules, kind, &mob.body, slot, &stack));
        let m = &mut mob.body.mob;
        m.equipment.set(slot, Some(stack));
        if own.is_some() {
            return true;
        }
        m.drop_chances.0[slot as usize] = Some(2.0);
        m.persistent = true;
        true
    })
}

/// `/item replace` on mob `id` (`Mob.setItemSlot` through its slot access):
/// a living mob's `slot` holds `stack` (nil empties it), its drop chance as
/// it was. `{:ok, {set, events, {position, row}}}`.
#[rustler::nif]
fn mob_section_set_slot<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    slot: &str,
    stack: Term<'a>,
) -> NifResult<Term<'a>> {
    let slot = EquipSlot::from_name(slot).ok_or(rustler::Error::BadArg)?;
    let stack = mob_term::decode(stack)?;
    let stack = (!stack.is_nil()).then_some(stack);
    let registry = crate::mob_facts::kinds()?;
    act(env, &res, id, |rules, mob, events| {
        let kind = rules
            .of(&mob.body.entity_type)
            .and_then(|ty| registry.kind(ty.id));
        let used = kind.is_none_or(|kind| kind.uses_slot(&mob.body, slot));
        if !living_mob::alive(&mob.body.mob) || (stack.is_some() && !used) {
            return false;
        }
        if let Some(stack) = &stack
            && mob.body.mob.equipment.get(slot) != Some(stack)
        {
            events.extend(gear::equip_event(rules, kind, &mob.body, slot, stack));
        }
        mob.body.mob.equipment.set(slot, stack);
        true
    })
}

/// A player's use of an item on mob `id` (`RegionData`'s `{:interact_entity}`,
/// `kinds::interact`): its lead part, then its family's. `player` is
/// `{uuid, position, entity id, width, height}` (nil: unknown, no lead
/// part), `loot` the stacks each shearing table rolled (the owner rolls its
/// tables). `{:ok, {outcome, events, {position, row}}}`, the outcome
/// `:pass`, `:consume`, `:refused` (TNT does not explode) or `{:done, hand,
/// swing, events, others, drops, convert, free, discard, then}` (`then` what
/// the player goes on to do with it: `:ride`, `:open` or false) in
/// `Valimc.Entity.Animals.Interaction`'s shapes, sounds
/// without their seeds, a throw among the drops as `{:throw, stack, from,
/// velocity}` and `convert` the record of the mob it becomes, or `{:beside,
/// record}` of a new one where it is.
#[rustler::nif]
fn mob_section_interact<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    item: Term<'a>,
    player: Option<(rustler::Binary<'a>, Vec3, i32, f64, f64)>,
    (infinite, sneaking, height, main): (bool, bool, f64, bool),
    loot: Vec<(String, Vec<Term<'a>>)>,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::ai::leash::Holder;
    use valimc_core::mobs::kinds::{self, interact as ki, leads};
    let item = if item.is_atom() {
        None
    } else {
        Some(mob_term::decode(item)?)
    };
    let player = match &player {
        None => None,
        Some((who, (x, y, z), pid, width, height)) => Some(leads::Player {
            uuid: who
                .as_slice()
                .try_into()
                .map_err(|_| rustler::Error::BadArg)?,
            holder: Holder {
                end: valimc_core::physics::lead::End {
                    position: [*x, *y, *z],
                    width: *width,
                    height: *height,
                    yaw: 0.0,
                    movement: [0.0; 3],
                },
                id: Some(*pid),
                quad: false,
            },
        }),
    };
    let mut tables = Vec::new();
    for (name, stacks) in &loot {
        let stacks = stacks
            .iter()
            .map(|s| mob_term::decode(*s))
            .collect::<NifResult<Vec<_>>>()?;
        tables.push((name.clone(), stacks));
    }
    let request = ki::Request {
        item,
        infinite,
        player: player.map(|p| p.uuid),
        feet: player.map(|p| p.holder.end.position),
        sneaking,
        height,
        main,
    };
    let registry = crate::mob_facts::kinds()?;
    act(env, &res, id, |rules, mob, _| {
        let mut roll = |table: &str, _props: &[(String, String)]| -> Vec<Value> {
            tables
                .iter()
                .find(|(n, _)| n == table)
                .map(|(_, s)| s.clone())
                .unwrap_or_default()
        };
        let kind = rules
            .facts
            .entities
            .id(&mob.body.entity_type)
            .and_then(|t| registry.kind(t));
        let outcome = match kind {
            None => ki::Outcome::Pass,
            Some(kind) => {
                let mut i = ki::Interaction {
                    rules,
                    mob,
                    request: &request,
                    loot: &mut roll,
                };
                kinds::interact(&mut i, kind, player.as_ref())
            }
        };
        let value = interact_outcome(&outcome, mob);
        mob_term::encode(env, &value).unwrap_or_else(|_| atoms::invalid().encode(env))
    })
}

fn interact_outcome(
    outcome: &valimc_core::mobs::kinds::interact::Outcome,
    mob: &NativeMob,
) -> Value {
    use valimc_core::mobs::kinds::interact::{At, Hand, InteractEvent, Launch, Outcome, Source};
    let d = match outcome {
        Outcome::Pass => return Value::atom("pass"),
        Outcome::Consume => return Value::atom("consume"),
        Outcome::Done(d) if d.refused => return Value::atom("refused"),
        Outcome::Done(d) => d,
    };
    let text = |s: &str| Value::Binary(s.as_bytes().to_vec());
    let hand = match d.hand() {
        Hand::Keep => Value::atom("keep"),
        Hand::Use(n) => Value::tuple([Value::atom("use"), Value::Int(*n as i64)]),
        Hand::Fill(stack) => Value::tuple([Value::atom("fill"), stack.clone()]),
        Hand::Wear(n) => Value::tuple([Value::atom("wear"), Value::Int(*n as i64)]),
        Hand::Set(stack) => Value::tuple([
            Value::atom("set"),
            Value::or_nil(stack.as_ref(), Value::clone),
        ]),
        Hand::Give(stack) => Value::tuple([Value::atom("give"), stack.clone()]),
    };
    let events = d
        .events
        .iter()
        .map(|e| match e {
            InteractEvent::Sound {
                sound,
                source,
                volume,
                pitch,
            } => Value::Tuple(vec![
                Value::atom("sound"),
                Value::Int(*sound as i64),
                text(source),
                Value::Float(*volume),
                Value::Float(*pitch),
            ]),
            InteractEvent::SoundBlock {
                sound,
                source,
                volume,
                pitch,
            } => Value::Tuple(vec![
                Value::atom("sound_block"),
                Value::Int(*sound as i64),
                text(source),
                Value::Float(*volume),
                Value::Float(*pitch),
            ]),
            InteractEvent::Cue(cue) => cue.value(rows::seed()),
            InteractEvent::Entity(n) => Value::tuple([Value::atom("event"), Value::Int(*n as i64)]),
            InteractEvent::Level(n) => {
                Value::tuple([Value::atom("level_event"), Value::Int(*n as i64)])
            }
            InteractEvent::Slain => Value::atom("slain"),
            InteractEvent::Swing => Value::tuple([Value::atom("swing"), Value::atom("main_hand")]),
        })
        .collect();
    let others = Value::or_nil(d.others.as_ref(), |o| {
        Value::Tuple(vec![
            Value::Int(o.sound as i64),
            match o.source {
                Source::Named(name) => text(name),
                Source::Id(id) => Value::Int(id as i64),
            },
            Value::Float(o.volume),
            Value::Float(o.pitch),
            Value::atom(match o.at {
                At::Player => "player",
                At::Animal => "animal",
            }),
        ])
    });
    let mut drops: Vec<Value> = d
        .drops
        .iter()
        .map(|x| {
            Value::tuple([
                x.stack.clone(),
                Value::vec3(x.offset),
                match x.launch {
                    Launch::Own => NIL,
                    Launch::Add(v) => Value::tuple([Value::atom("add"), Value::vec3(v)]),
                    Launch::At(v) => Value::tuple([Value::atom("at"), Value::vec3(v)]),
                },
            ])
        })
        .collect();
    drops.extend(
        d.throws
            .iter()
            .map(|v| valimc_core::mobs::tick::tagged("throw", v.clone())),
    );
    let made = |body: &valimc_core::mobs::model::Body| {
        record::record(&NativeMob {
            uuid: mob.uuid,
            position: mob.position,
            hops: 0,
            body: body.clone(),
        })
    };
    let convert = match (&d.convert, &d.spawn) {
        (Some(body), _) => made(body),
        (None, Some(body)) => Value::tuple([Value::atom("beside"), made(body)]),
        (None, None) => NIL,
    };
    let free = d
        .free
        .iter()
        .map(|c| Value::ivec3([c[0].into(), c[1].into(), c[2].into()]))
        .collect();
    Value::Tuple(vec![
        Value::atom("done"),
        hand,
        Value::bool(d.swing),
        Value::List(events),
        others,
        Value::List(drops),
        convert,
        Value::List(free),
        Value::bool(d.discard),
        match (d.ride, d.open) {
            (true, _) => Value::atom("ride"),
            (_, true) => Value::atom("open"),
            _ => Value::bool(false),
        },
    ])
}

/// A mob's hit as its target's session takes it (`Player.Hurt`).
pub(crate) fn hit_value(rules: &Rules, hit: &Hit) -> Value {
    let attacker = |a: &Attacker| -> Value {
        Value::Map(Map::from_atoms([
            ("uuid", Value::Binary(a.uuid.to_vec())),
            ("entity_id", Value::Int(a.entity_id as i64)),
            ("player", Value::bool(a.player)),
            ("type", Value::Binary(a.entity_type.as_bytes().to_vec())),
            ("mainhand", a.mainhand.clone().unwrap_or(NIL)),
            (
                "owner",
                Value::or_nil(a.owner, |o| Value::Binary(o.to_vec())),
            ),
        ]))
    };
    let name = &rules.facts.damage_types.types[hit.source as usize].name;
    let mut m = Map::from_atoms([
        (
            "source",
            Value::Atom(valimc_core::mobs::term::Atom::new(
                name.strip_prefix("minecraft:").unwrap_or(name),
            )),
        ),
        ("amount", Value::Float(hit.amount)),
    ]);
    if let Some(a) = &hit.attacker {
        m.insert_atom("attacker", attacker(a));
    }
    if let Some(a) = &hit.direct {
        m.insert_atom("direct", attacker(a));
    }
    if let Some(p) = hit.position {
        m.insert_atom("position", Value::vec3(p));
    }
    if let Some((power, [x, z])) = hit.extra_knockback {
        m.insert_atom(
            "extra_knockback",
            Value::tuple([
                Value::Float(power),
                Value::tuple([Value::Float(x), Value::Float(z)]),
            ]),
        );
    }
    if let Some(k) = &hit.killer {
        m.insert_atom("killer", k.clone());
    }
    if let Some((damages, knocks)) = hit.stab {
        m.insert_atom(
            "stab",
            Value::tuple([Value::bool(damages), Value::bool(knocks)]),
        );
    }
    if hit.post_attack {
        m.insert_atom("post_attack", Value::bool(true));
    }
    if let Some(seen) = &hit.seen {
        m.insert_atom("seen", seen.value());
    }
    Value::Map(m)
}

/// `Combat.mob_hit/3` of native mob `id` (`Mob.doHurtTarget`'s hit on a
/// target of type `target`, a player's for its melee goal): `{:ok, hit}` in
/// `Combat`'s shape, its source the damage type's name, or `{:error,
/// :dead_mob | :missing_entity}`.
#[rustler::nif]
fn mob_section_mob_hit<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    target: String,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let inner = read(&res)?;
    let Some(slot) = inner.section.get(id) else {
        return Ok((atoms::error(), Atom::from_str(env, "missing_entity")?).encode(env));
    };
    let target = rules
        .facts
        .entities
        .id(&target)
        .ok_or(rustler::Error::BadArg)?;
    let Some(hit) = combat::mob_hit(&rules, &slot.mob, id, target) else {
        return Ok((atoms::error(), Atom::from_str(env, "dead_mob")?).encode(env));
    };
    let hit = hit_value(&rules, &hit);
    Ok((atoms::ok(), mob_term::encode(env, &hit)?).encode(env))
}

/// An owner's change of a family field of mob `id` (`data[key] = value`:
/// a chicken that became a jockey's, a block an enderman could not put
/// down back in its arms). `{:ok, {true | false, events, {position, row}}}`,
/// false where its family has no such field.
#[rustler::nif]
fn mob_section_data<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    key: Atom,
    value: Term<'a>,
) -> NifResult<Term<'a>> {
    let key = key.to_term(env).atom_to_string()?;
    let value = mob_term::decode(value)?;
    act(env, &res, id, |_, mob, _| mob.body.data.set(&key, value))
}

/// `Conversion.convert/4` of mob `id` (`{:convert, type}` of its step, a
/// zombie drowning): the record of the mob of type `to` with `uuid` it
/// becomes where it stands, at the local difficulty's `special` multiplier
/// (`kinds::convert`); the owner removes this one. `{:ok, record}` or
/// `{:error, :missing | :invalid}`.
#[rustler::nif]
fn mob_section_convert<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    uuid: rustler::Binary<'a>,
    to: String,
    special: f64,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let inner = owned(env, &res)?;
    let uuid: [u8; 16] = uuid
        .as_slice()
        .try_into()
        .map_err(|_| rustler::Error::BadArg)?;
    let Some(slot) = inner.section.get(id) else {
        return Ok((atoms::error(), atoms::missing()).encode(env));
    };
    let converted = rules.facts.entities.id(&to).and_then(|to| {
        valimc_core::mobs::kinds::convert(
            &rules,
            crate::mob_facts::kinds().ok()?,
            &slot.mob.body,
            &uuid,
            to,
            special,
        )
    });
    match converted {
        None => Ok((atoms::error(), atoms::invalid()).encode(env)),
        Some(body) => {
            let record = record::record(&NativeMob {
                uuid,
                position: slot.mob.position,
                hops: 0,
                body,
            });
            Ok((atoms::ok(), mob_term::encode(env, &record)?).encode(env))
        }
    }
}

/// `AbstractCubeMob.remove` of a dead mob `id` (`Kind::split`): the mobs it
/// becomes as it goes, `[{record, {x, y, z}}]` (each record's uuid for the
/// owner to give), from its own random; none for a family that does not
/// split or a mob that is alive.
#[rustler::nif]
fn mob_section_split<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let inner = owned(env, &res)?;
    let mut out = Vec::new();
    if let Some(slot) = inner.section.get(id) {
        let mob = &slot.mob;
        let kind = rules
            .facts
            .entities
            .id(&mob.body.entity_type)
            .and_then(|t| crate::mob_facts::kinds().ok()?.kind(t));
        if let Some(kind) = kind.filter(|_| !living_mob::alive(&mob.body.mob)) {
            for (body, at) in kind.split(&rules, &mob.body, mob.position) {
                let record = record::record(&NativeMob {
                    uuid: [0; 16],
                    position: at,
                    hops: 0,
                    body,
                });
                out.push((mob_term::encode(env, &record)?, (at[0], at[1], at[2])).encode(env));
            }
        }
    }
    Ok(out.encode(env))
}

/// A lead's change by the owner (`Valimc.Entity.Leashes`' `bind`, `knot`
/// and `snip` of native mobs): `{holder, id}` leashes mob `id` to `holder`
/// (`{:player, uuid}`, `{:mob, uuid}` or `{:knot, {x, y, z}}`, network id
/// `id`) keeping its
/// momentum; nil takes its lead and home away.
#[rustler::nif]
fn mob_section_leash<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    leash: Term<'a>,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::kinds::leads;
    use valimc_core::mobs::model::LeashHolder;
    let leash = mob_term::decode(leash)?;
    let to = match leash.as_tuple_n::<2>() {
        None => None,
        Some([holder, holder_id]) => {
            let holder = match holder.as_tuple_n::<2>() {
                Some([kind, uuid]) if kind.is_atom("player") || kind.is_atom("mob") => {
                    let uuid = uuid
                        .as_binary()
                        .and_then(|b| b.try_into().ok())
                        .ok_or(rustler::Error::BadArg)?;
                    if kind.is_atom("mob") {
                        LeashHolder::Mob(uuid)
                    } else {
                        LeashHolder::Player(uuid)
                    }
                }
                Some([kind, pos]) if kind.is_atom("knot") => {
                    let [x, y, z] = pos.as_ivec3().ok_or(rustler::Error::BadArg)?;
                    let c = |v: i64| i32::try_from(v).map_err(|_| rustler::Error::BadArg);
                    LeashHolder::Knot([c(x)?, c(y)?, c(z)?])
                }
                _ => return Err(rustler::Error::BadArg),
            };
            let holder_id = holder_id
                .as_int()
                .and_then(|i| i32::try_from(i).ok())
                .ok_or(rustler::Error::BadArg)?;
            Some((holder, holder_id))
        }
    };
    act(env, &res, id, |_, mob, _| match to {
        Some((holder, holder_id)) => leads::attach(mob, holder, Some(holder_id)),
        None => {
            leads::remove(mob);
        }
    })
}

/// Where a mob stands: its position (in another section for one its owner
/// moves on at once), rotation `{yaw, pitch, head_yaw}`, velocity and ground.
#[derive(rustler::NifTuple)]
struct Stance {
    position: Vec3,
    rotation: Vec3,
    velocity: Vec3,
    on_ground: bool,
}

/// The fields its store's entry holds of mob `id` where an outside step
/// set them (a teleport, a portal, a piston): its stance and portal cooldown.
#[rustler::nif]
fn mob_section_sync<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    stance: Stance,
    cooldown: i32,
) -> NifResult<Term<'a>> {
    let Stance {
        position,
        rotation,
        velocity,
        on_ground,
    } = stance;
    act(env, &res, id, |_, mob, _| {
        mob.position = [position.0, position.1, position.2];
        mob.body.yaw = rotation.0;
        mob.body.pitch = rotation.1;
        mob.body.head_yaw = rotation.2;
        mob.body.velocity = [velocity.0, velocity.1, velocity.2];
        mob.body.on_ground = on_ground;
        mob.body.portal_cooldown = cooldown.clamp(0, 32767);
    })
}

/// The portal cooldown (`EntityPortals.renew/1`).
#[rustler::nif]
fn mob_section_cooldown<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    ticks: i32,
) -> NifResult<Term<'a>> {
    act(env, &res, id, |_, mob, _| mob.body.portal_cooldown = ticks)
}

/// A status effect action (`RegionData.mob_effect/5`): `{:add, id, {ticks,
/// amplifier, ambient, particles, icon}}` (`addEffect`), `{:remove, id}`,
/// `{:clear}` (`removeAllEffects`), `{:heal, amount}`, `{:ignite, ticks}`,
/// `{:extinguish}` (whether it burned), `{:turned}` (a command turned it:
/// `disableLookControlThisTick`), `{:witnessed, uuid}` (a villager saw
/// who murdered another), `{:push, {x, y, z}}` (`push(x, y, z)`). The result is whether anything
/// changed. `{:blocked_by_item, from, defender}` (VMC-044d5): a shield
/// blocked the mob's hit struck from `from` on the player at `defender`
/// (`Kind::blocked_by_item`); the result is the push the player takes, or
/// nil. `{:hit_taken}` (VMC-043j1): its last melee hit hurt its target
/// (`Family::hit_taken`). `{:provoke, uuid}` (VMC-043j2): with no target it
/// turns on the player `uuid` (`Mob.setTarget`). `{:thunder, first}` (VMC-039d) is what lightning does besides its
/// damage (`kinds::thunder`), `first` of its bolt, `{:raise, y}` lifts the mob to `y`,
/// `{:geyser, limit}` throws up one slower than `limit`, `{:douse}` puts out one that
/// burns, `{:rehydrate}` gives an axolotl air (VMC-097i).
#[rustler::nif]
fn mob_section_effect<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    action: Term<'a>,
) -> NifResult<Term<'a>> {
    let t = get_tuple(action)?;
    let tag: Atom = t.first().ok_or(rustler::Error::BadArg)?.decode()?;
    if tag == atoms::add() {
        let effect: i32 = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        // A rung, or `Effects.add/3`'s one-rung list.
        let term = *t.get(2).ok_or(rustler::Error::BadArg)?;
        let term = match term.decode::<Vec<Term>>() {
            Ok(list) => *list.first().ok_or(rustler::Error::BadArg)?,
            Err(_) => term,
        };
        let (ticks, amplifier, ambient, particles, icon): (i32, u8, bool, bool, bool) =
            term.decode()?;
        let rung = Rung {
            ticks,
            amplifier,
            ambient,
            particles,
            icon,
        };
        // The dragon refuses every effect; the rest refuse their immunities.
        let kinds = crate::mob_facts::kinds()?;
        act(env, &res, id, |rules, mob, events| {
            let Some(ty) = rules.of(&mob.body.entity_type) else {
                return false;
            };
            let new = mob.body.mob.living.effects.get(effect).is_none();
            let added = kinds.kind(ty.id).is_none_or(|kind| kind.affected(effect))
                && living_mob::add_effect(rules.facts, ty.id, &mut mob.body.mob, effect, rung);
            reconcile(rules, mob);
            // `MobEffect.onEffectAdded`: an omen's sound, from the mob.
            let sound = rules
                .facts
                .effect_facts
                .get(effect as usize)
                .and_then(|f| f.sound);
            if let (true, true, Some(sound)) = (added, new, sound) {
                events.push(Event::Sound {
                    sound: combat::SoundRef::Id(sound),
                    source: rules.facts.combat.mob_sounds(ty.id).source,
                    volume: 1.0,
                    pitch: 1.0,
                });
            }
            added
        })
    } else if tag == atoms::remove() {
        let effect: i32 = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        act(env, &res, id, |rules, mob, _| {
            let removed = living_mob::remove_effect(rules.facts, &mut mob.body.mob, effect);
            reconcile(rules, mob);
            removed
        })
    } else if tag == atoms::clear() {
        act(env, &res, id, |rules, mob, _| {
            let cleared = living_mob::clear_effects(rules.facts, &mut mob.body.mob);
            reconcile(rules, mob);
            cleared
        })
    } else if tag == atoms::heal() {
        let amount: f64 = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        act(env, &res, id, |_, mob, _| {
            health::heal(&mut mob.body.mob.living.health, amount)
        })
    } else if tag == atoms::push() {
        let (x, y, z): (f64, f64, f64) = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        act(env, &res, id, |_, mob, _| {
            let v = &mut mob.body.velocity;
            *v = [v[0] + x, v[1] + y, v[2] + z];
            true
        })
    } else if tag == atoms::answers() {
        let answers = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        act(env, &res, id, |_, mob, _| {
            mob.body.mob.asked.answers = answers;
            mob.body.mob.asked.age = 0;
            true
        })
    } else if tag == atoms::knock() {
        let power: f64 = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        let (x, z): (f64, f64) = t.get(2).ok_or(rustler::Error::BadArg)?.decode()?;
        act(env, &res, id, |rules, mob, _| {
            combat::knockback(rules, mob, power, [x, z]);
            true
        })
    } else if tag == atoms::blocked_by_item() {
        let from: (f64, f64, f64) = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        let at: (f64, f64, f64) = t.get(2).ok_or(rustler::Error::BadArg)?.decode()?;
        let kinds = crate::mob_facts::kinds()?;
        act(env, &res, id, |rules, mob, events| {
            let kind = rules
                .of(&mob.body.entity_type)
                .and_then(|ty| kinds.kind(ty.id))?;
            kind.blocked_by_item(
                rules.facts,
                mob,
                [from.0, from.1, from.2],
                [at.0, at.1, at.2],
                events,
            )
            .map(|[x, y, z]| (x, y, z))
        })
    } else if tag == atoms::hit_taken() {
        act(env, &res, id, |rules, mob, events| {
            if let Some(ty) = rules.of(&mob.body.entity_type) {
                rules.family(ty).hit_taken(mob, events);
            }
        })
    } else if tag == atoms::provoke() {
        let player: rustler::Binary = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        let uuid = player
            .as_slice()
            .try_into()
            .map_err(|_| rustler::Error::BadArg)?;
        act(env, &res, id, |rules, mob, _| {
            // A mob just made has no goals yet.
            if let Ok(ctx) = ctx(rules) {
                valimc_core::mobs::ai::think::ensure(&ctx, mob);
            }
            let mind = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut());
            mind.is_some_and(|state| {
                let free = state.target.is_none();
                if free {
                    state.target = Some(Ref {
                        kind: RefKind::Player,
                        uuid,
                    });
                }
                free
            })
        })
    } else if tag == atoms::thunder() {
        let first: bool = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        let kinds = crate::mob_facts::kinds()?;
        act(env, &res, id, |rules, mob, events| {
            valimc_core::mobs::kinds::thunder(rules, kinds, mob, first, events)
        })
    } else if tag == atoms::raise() {
        let y: f64 = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        act(env, &res, id, |_, mob, _| mob.position[1] = y)
    } else if tag == atoms::geyser() {
        // `LAUNCH_ENTITY_TICKER` (VMC-045d), `checkFallDistanceAccumulation` first.
        let limit: f64 = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        act(env, &res, id, |_, mob, _| {
            let v = &mut mob.body.velocity[1];
            let fall = &mut mob.body.mob.motion.fall_distance;
            if *v > -0.5 && *fall > 1.0 {
                *fall = 1.0;
            }
            let thrown = *v < limit;
            if thrown {
                *v += 0.2f32 as f64;
            }
            thrown
        })
    } else if tag == atoms::douse() {
        act(env, &res, id, |rules, mob, events| {
            valimc_core::mobs::vitals::douse(rules, mob, events)
        })
    } else if tag == atoms::rehydrate() {
        // `Axolotl.rehydrate`.
        act(env, &res, id, |_, mob, _| {
            let air = &mut mob.body.mob.living.air_supply;
            *air = (*air + 1800).min(6000);
        })
    } else if tag == atoms::ignite() {
        let ticks: i64 = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        act(env, &res, id, |rules, mob, _| {
            valimc_core::mobs::combat::ignite(rules, mob, ticks)
        })
    } else if tag == atoms::witnessed() {
        use valimc_core::mobs::village::{gossip::GossipType, merchant};
        let murderer: rustler::Binary = t.get(1).ok_or(rustler::Error::BadArg)?.decode()?;
        let murderer =
            <[u8; 16]>::try_from(murderer.as_slice()).map_err(|_| rustler::Error::BadArg)?;
        act(env, &res, id, |_, mob, _| {
            merchant::reputation_event(mob, &murderer, GossipType::MajorNegative, 25);
        })
    } else if tag == atoms::turned() {
        act(env, &res, id, |_, mob, _| {
            mob.body.mob.motion.set = Some(MotionSet::Turned);
            true
        })
    } else if tag == atoms::extinguish() {
        act(env, &res, id, |_, mob, _| {
            let fire = &mut mob.body.mob.living.fire_ticks;
            let burned = *fire > 0;
            *fire = (*fire).min(0);
            burned
        })
    } else {
        Err(rustler::Error::BadArg)
    }
}

/// Health Boost's maximum follows its modifiers at once.
fn reconcile(rules: &Rules, mob: &mut NativeMob) {
    if let Some(ty) = rules.of(&mob.body.entity_type) {
        living_mob::reconcile_max_health(rules.living, rules.facts, ty, &mut mob.body.mob);
    }
}

/// The deaths of mobs `ids` its owner has not dropped yet, taken: `[{id,
/// death, {x, y, z}}]`. A murdered villager's holds its murderer and whom of
/// other sections it saw last: `witnesses: {uuid, [uuid]}`.
#[rustler::nif]
fn mob_section_deaths<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    ids: Vec<i32>,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::village::{gossip::GossipType, merchant};
    let mut inner = owned(env, &res)?;
    let mut out = Vec::new();
    for id in ids {
        let Some(slot) = inner.section.get_mut(id) else {
            continue;
        };
        let Some(death) = slot.mob.body.mob.death.take() else {
            continue;
        };
        let [x, y, z] = slot.mob.position;
        let murder = (slot.mob.body.entity_type == merchant::VILLAGER)
            .then(|| merchant::murder(&slot.mob))
            .flatten();
        let mut death = mob_term::encode(env, &death)?;
        // `tellWitnessesThatIWasMurdered` (VMC-044c1): the villagers it last
        // saw gossip about its murderer.
        if let Some((murderer, seen)) = murder {
            let mut others = Vec::new();
            for uuid in seen {
                match inner.section.id_of(&uuid) {
                    Some(w) => witness(&mut inner.section, w, &murderer),
                    None => others.push(crate::binary(env, &uuid)),
                }
            }
            if !others.is_empty() {
                let told = (crate::binary(env, &murderer), others);
                death = death.map_put(atoms::witnesses(), told)?;
            }
        }
        out.push((id, death, (x, y, z)).encode(env));
    }
    return Ok(out.encode(env));

    fn witness(section: &mut MobSection, id: i32, murderer: &[u8; 16]) {
        let villager = section
            .get_mut(id)
            .filter(|s| s.mob.body.entity_type == merchant::VILLAGER);
        if let Some(slot) = villager {
            merchant::reputation_event(&mut slot.mob, murderer, GossipType::MajorNegative, 25);
        }
    }
}

/// Each mob's timers for `ticks` ticks (`Store.age/4`'s `Body.tick/1`, at
/// most 40, stopping when its death animation ends): `[{id, changed, row,
/// events, done}]` (`row` nil when unchanged). `commit` false only
/// foresees which would be done, changing nothing.
#[cfg(feature = "parity")]
#[rustler::nif]
fn mob_section_age<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    ages: Vec<(i32, u32)>,
    commit: bool,
) -> NifResult<Term<'a>> {
    let rules = rules()?;
    let mut inner = if commit {
        owned(env, &res)?
    } else {
        read(&res)?
    };
    let mut out = Vec::with_capacity(ages.len());
    for (id, ticks) in ages {
        let Some(slot) = inner.section.peek_mut(id) else {
            continue;
        };
        let mut mob = if commit { None } else { Some(slot.mob.clone()) };
        let target = mob.as_mut().unwrap_or(&mut slot.mob);
        let before = (
            target.body.portal_cooldown,
            target.body.mob.living.health.clone(),
            target.body.mob.player_memory,
            target.body.mob.hurt_by_player,
        );
        let mut events = Vec::new();
        let mut done = false;
        for _ in 0..ticks.clamp(1, 40) {
            done = living_body::tick(&mut target.body, &mut events);
            if done {
                break;
            }
        }
        let changed = before
            != (
                target.body.portal_cooldown,
                target.body.mob.living.health.clone(),
                target.body.mob.player_memory,
                target.body.mob.hurt_by_player,
            );
        if !commit {
            out.push(
                (
                    id,
                    changed,
                    rustler::types::atom::nil(),
                    Vec::<Term>::new(),
                    done,
                )
                    .encode(env),
            );
            continue;
        }
        let row_term = if changed || !events.is_empty() {
            slot.touched = true;
            mob_term::encode(env, &row(&rules, slot, false))?
        } else {
            rustler::types::atom::nil().encode(env)
        };
        let events = mob_term::encode(env, &events_value(&rules, &events))?;
        out.push((id, changed, row_term, events, done).encode(env));
    }
    if commit {
        inner.section.revision += 1;
    }
    Ok(out.encode(env))
}

/// A schooling fish's school as its spawn pack made it (`AI.spawn_groups`
/// in the Elixir): the leader it follows (nil) and the size it leads. Its
/// mind is made first where it has none yet.
#[rustler::nif]
fn mob_section_school(
    env: Env,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    leader: Option<rustler::Binary>,
    school: i64,
) -> NifResult<Atom> {
    use valimc_core::mobs::water::fish::School;
    let rules = rules()?;
    let ctx = ctx(&rules)?;
    let mut inner = owned(env, &res)?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| fail(atoms::missing()))?;
    valimc_core::mobs::ai::think::ensure(&ctx, &mut slot.mob);
    let leader = match leader {
        Some(b) => Some(
            b.as_slice()
                .try_into()
                .map_err(|_| rustler::Error::BadArg)?,
        ),
        None => None,
    };
    if let Some(s) = slot.mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        match s.own.family_mut::<School>() {
            Some(o) => *o = School { leader, school },
            None => s.own.family = Some(Box::new(School { leader, school })),
        }
    }
    Ok(atoms::ok())
}

/// What a tick of the section weighs, in mobs (`Native`'s `@twins`): a
/// villager's turn takes twice another mob's or more.
#[rustler::nif]
fn mob_section_weight(res: ResourceArc<MobSectionRes>) -> NifResult<usize> {
    let inner = read(&res)?;
    let slots = inner.section.slots();
    Ok(slots
        .map(|(_, s)| 1 + usize::from(s.mob.body.entity_type == "minecraft:villager"))
        .sum())
}

/// The ids of the mobs whose spawn rules read them, with what they read:
/// `[{id, type, {x, y, z}, persistent, alive}]`.
#[rustler::nif]
fn mob_section_mobs<'a>(env: Env<'a>, res: ResourceArc<MobSectionRes>) -> NifResult<Term<'a>> {
    let inner = read(&res)?;
    let rows: Vec<Term> = inner
        .section
        .slots()
        .map(|(id, s)| {
            let p = s.mob.position;
            (
                id,
                crate::binary(env, s.mob.body.entity_type.as_bytes()),
                (p[0], p[1], p[2]),
                s.mob.body.mob.persistent,
                living_mob::alive(&s.mob.body.mob),
            )
                .encode(env)
        })
        .collect();
    Ok(rows.encode(env))
}

/// Oracle entry points (the vanilla stages' native modes), built only with
/// the `parity` feature.
#[cfg(feature = "parity")]
mod oracle;

mod merchant_atoms {
    rustler::atoms! { view, start, stop, unhappy, updated, trade, offers, event, eat_and_digest, age, data, cured }
}

/// A merchant's trading, for its owner (VMC-044b2, `village::merchant`):
/// `:view` (its trading state), `{:start, uuid, hero amplifier | nil}`
/// and `:stop` (its trading player), `:unhappy`, `{:updated,
/// valid}` (`notifyTradeUpdated`'s sound; whether it played), `{:trade,
/// index, uuid}` (the result map, or `{:error, reason}`) and `{:offers,
/// list}` (its offers made). `{:ok, {result, events, {position, row}}}`.
#[rustler::nif]
fn mob_section_merchant<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    action: Term<'a>,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::village::merchant;
    let encode =
        |v: &Value| mob_term::encode(env, v).unwrap_or_else(|_| atoms::invalid().encode(env));
    if let Ok(tag) = action.decode::<Atom>() {
        return if tag == merchant_atoms::view() {
            act(env, &res, id, |_, mob, _| encode(&merchant::view(mob)))
        } else if tag == merchant_atoms::data() {
            act(env, &res, id, |_, mob, _| encode(&merchant::data(mob)))
        } else if tag == merchant_atoms::stop() {
            act(env, &res, id, |_, mob, _| merchant::set_trading(mob, None))
        } else if tag == merchant_atoms::eat_and_digest() {
            act(env, &res, id, |rules, mob, _| {
                valimc_core::mobs::village::food::eat_and_digest(rules.facts, &mut mob.body.data)
            })
        } else if tag == merchant_atoms::unhappy() {
            act(env, &res, id, |rules, mob, events| {
                merchant::unhappy(rules, mob, events)
            })
        } else {
            Err(rustler::Error::BadArg)
        };
    }
    let t = get_tuple(action)?;
    let tag: Atom = t.first().ok_or(rustler::Error::BadArg)?.decode()?;
    let arg = |i: usize| t.get(i).copied().ok_or(rustler::Error::BadArg);
    let uuid = |term: Term| -> NifResult<[u8; 16]> {
        let b: rustler::Binary = term.decode()?;
        b.as_slice().try_into().map_err(|_| rustler::Error::BadArg)
    };
    if tag == merchant_atoms::start() {
        let player = uuid(arg(1)?)?;
        let hero: Option<i64> = arg(2)?.decode()?;
        act(env, &res, id, |_, mob, _| {
            merchant::start(mob, player, hero)
        })
    } else if tag == merchant_atoms::updated() {
        let valid: bool = arg(1)?.decode()?;
        act(env, &res, id, |rules, mob, events| {
            merchant::updated(rules, mob, valid, events)
        })
    } else if tag == merchant_atoms::trade() {
        let index: usize = arg(1)?.decode()?;
        let player = uuid(arg(2)?)?;
        act(env, &res, id, |rules, mob, _| {
            match merchant::trade(rules, mob, index, player) {
                Ok(v) => encode(&v),
                Err(reason) => (
                    atoms::error(),
                    rustler::types::atom::Atom::from_str(env, reason).unwrap_or(atoms::invalid()),
                )
                    .encode(env),
            }
        })
    } else if tag == merchant_atoms::cured() {
        let player = arg(1)?;
        let player: Option<[u8; 16]> = if player.is_atom() {
            None
        } else {
            Some(uuid(player)?)
        };
        act(env, &res, id, |rules, mob, _| {
            merchant::cured(rules, mob, player)
        })
    } else if tag == merchant_atoms::event() {
        let n: i32 = arg(1)?.decode()?;
        act(env, &res, id, |_, _, events| {
            events.push(valimc_core::mobs::combat::Event::Entity(n))
        })
    } else if tag == merchant_atoms::age() {
        let n: i64 = arg(1)?.decode()?;
        act(env, &res, id, |_, mob, _| {
            mob.body.data.set("age", Value::Int(n))
        })
    } else if tag == merchant_atoms::offers() {
        let offers = mob_term::decode(arg(1)?)?;
        act(env, &res, id, |_, mob, _| merchant::set_offers(mob, offers))
    } else {
        Err(rustler::Error::BadArg)
    }
}
