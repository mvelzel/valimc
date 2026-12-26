//! A group's raids (VMC-044e1): one call a tick over the group's `MobWorld`
//! (`mob_world_raids_tick`), which runs `valimc_core::mobs::raids` for every
//! raid the group's sections hold, in id order.
//!
//! The raids come in as their records (`Valimc.World.Raids`) and go back
//! out as records after the tick. What a raid reads of the group: the
//! blocks of its resident sections (`spawn_world::Stores`: surface heights,
//! the ravager's spawn placement), its simulated and loaded chunks, the
//! POI claims its villagers hold (`isVillage`), its players and its mobs
//! (the raiders, found by uuid in their sections). The notes the native
//! sections kept since the last tick (joins and arrivals) are taken here.
//!
//! Changes to raiders' data (a raid's id cleared, its ticks outside a
//! raid) are made in their sections; the spawns, bar operations, horns and
//! heroes go back to the owner. The world keeps the raids as a raider's
//! turn reads them (`WorldState::raids`).

use crate::mob_section as ms;
use crate::mob_term;
use crate::mob_tick::MobWorldRes;
use crate::spawn::{self, Environment, SPAWN};
use crate::spawn_world::{self as sw, Lock, Stores};
use rustler::{Encoder, Env, NifMap, NifResult, ResourceArc, Term};
use std::cell::OnceCell;
use std::collections::HashMap;
use valimc_core::mobs::ai::pois;
use valimc_core::mobs::combat::Rules;
use valimc_core::mobs::illagers::raider;
use valimc_core::mobs::level::Difficulty;
use valimc_core::mobs::raids::{
    BarName, BarOp, Note, Output, Raid, RaidPlayer, RaidWorld, RaiderKind, Seen, Spot, Uuid,
};
use valimc_core::mobs::term::Value;
use valimc_core::spawning::level::{Level as SpawnLevel, WORLD_SURFACE};
use valimc_core::spawning::rules::World;

mod atoms {
    rustler::atoms! {
        ok, add, remove, name, progress, raid, remaining, victory, defeat,
    }
}

/// A player as the owner sends it: `{uuid, x, y, z, alive, spectator}`.
type PlayerTerm<'a> = (rustler::Binary<'a>, f64, f64, f64, bool, bool);

#[derive(NifMap)]
struct Request<'a> {
    environment: Environment,
    players: Vec<PlayerTerm<'a>>,
    /// The `raids` game rule: off stops every raid (`Raids.tick`).
    raids: bool,
    /// The raids' centre chunks a ticket holds: a section nobody holds
    /// stays a while before it unloads, its raids inactive as in a chunk
    /// vanilla unloaded.
    held: Vec<(i32, i32)>,
}

/// The group as a raid reads it.
struct Group<'w, 'g, 'r> {
    world: &'w World<'g>,
    stores: &'w Stores<'g, 'r>,
    simulated: &'w HashMap<(i32, i32), u64>,
    held: &'w [(i32, i32)],
    villages: Vec<[i32; 3]>,
    players: Vec<RaidPlayer>,
    difficulty: Difficulty,
    raiders: HashMap<Uuid, Seen>,
    health: HashMap<RaiderKind, f32>,
    ravager: Option<&'w valimc_core::spawning::facts::TypeFacts>,
    snow: Option<u16>,
    flags: &'w valimc_core::flags::BlockFlags,
}

impl RaidWorld for Group<'_, '_, '_> {
    fn difficulty(&self) -> Difficulty {
        self.difficulty
    }

    fn loaded(&self, b: [i32; 3]) -> bool {
        let chunk = (b[0] >> 4, b[2] >> 4);
        self.held.contains(&chunk) && self.stores.holds(chunk)
    }

    fn village(&self, b: [i32; 3]) -> bool {
        pois::distance_to_village(&self.villages, pois::section(b)) <= 1
    }

    fn entity_ticking(&self, b: [i32; 3]) -> bool {
        let chunk = (b[0] >> 4, b[2] >> 4);
        self.stores.holds(chunk)
            && self
                .simulated
                .get(&sw::key_of(chunk))
                .is_some_and(|m| m & sw::bit(chunk) != 0)
    }

    fn area_loaded(&self, x0: i32, z0: i32, x1: i32, z1: i32) -> bool {
        (x0 >> 4..=x1 >> 4).all(|cx| (z0 >> 4..=z1 >> 4).all(|cz| self.stores.holds((cx, cz))))
    }

    fn surface(&self, x: i32, z: i32) -> i32 {
        self.stores.height(WORLD_SURFACE, x, z)
    }

    fn spawnable(&self, b: [i32; 3]) -> bool {
        spawnable(self.world, self.ravager, self.snow, self.flags, b)
    }

    fn raider(&self, uuid: &Uuid) -> Option<Seen> {
        self.raiders.get(uuid).cloned()
    }

    fn players(&self) -> &[RaidPlayer] {
        &self.players
    }

    fn max_health(&self, kind: RaiderKind) -> f32 {
        self.health.get(&kind).copied().unwrap_or(24.0)
    }

    fn fresh_uuid(&mut self) -> Uuid {
        let mut out = [0u8; 16];
        out[..8].copy_from_slice(&ms::seed().to_be_bytes());
        out[8..].copy_from_slice(&ms::seed().to_be_bytes());
        // A version 4 uuid, as `UUID.randomUUID` makes.
        out[6] = out[6] & 0x0f | 0x40;
        out[8] = out[8] & 0x3f | 0x80;
        out
    }
}

/// `findRandomSpawnPos`'s last test: the ravager's spawn placement at the
/// block, or snow below and air at it.
pub(crate) fn spawnable(
    world: &World,
    ravager: Option<&valimc_core::spawning::facts::TypeFacts>,
    snow: Option<u16>,
    flags: &valimc_core::flags::BlockFlags,
    b: [i32; 3],
) -> bool {
    let placed = ravager.is_some_and(|k| world.position_ok(k, b));
    placed || {
        let below = world.level.state([b[0], b[1] - 1, b[2]]);
        let here = world.level.state(b);
        below.is_some_and(|s| {
            snow.is_some_and(|id| {
                ms::rules()
                    .map(|r| r.facts.blocks.block_id(s) == Some(id))
                    .unwrap_or(false)
            })
        }) && here.is_some_and(|s| flags.get(s) & valimc_core::flags::AIR != 0)
    }
}

/// A fresh raider's health by type.
pub(crate) fn healths(rules: &Rules) -> HashMap<RaiderKind, f32> {
    RaiderKind::ALL
        .into_iter()
        .filter_map(|k| {
            let ty = rules.of(k.name())?;
            let mob = valimc_core::mobs::living::mob::fresh(
                rules.living,
                rules.facts,
                ty,
                rules.family(ty),
            );
            Some((k, mob.living.health.value as f32))
        })
        .collect()
}

/// What a raider's slot shows its raid.
fn seen(slot: &valimc_core::mobs::section::Slot, idle: i64) -> Seen {
    let data = &slot.mob.body.data;
    let mind = slot.mob.body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
    let int = |k: &str| data.get(k).and_then(Value::as_int).unwrap_or(0);
    Seen {
        position: slot.mob.position,
        alive: valimc_core::mobs::living::mob::alive(&slot.mob.body.mob),
        health: slot.mob.body.mob.living.health.value as f32,
        tick_count: mind.map_or(0, |m| m.tick),
        no_action: idle,
        ticks_outside: int("ticks_outside_raid") as i32,
        patrol_leader: data
            .get("patrol_leader")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        raid: raider::raid_of(data),
        wave: int("wave") as i32,
        hero: data
            .get("raid_hero")
            .and_then(Value::as_binary)
            .and_then(|b| b.try_into().ok()),
    }
}

/// One tick of the group's raids: `raids` their records (any order),
/// `request` the tick's `environment`, `players` and `raids` rule. `{:ok,
/// {raids, spawns, bar, horns, heroes}}`: the raids still running after it,
/// as records in id order; the spawns `{type, uuid, {x, y, z}, wave,
/// leader, raid, vehicle}` (a rider's ravager uuid, else nil); the bars'
/// operations `{raid, player, op}`; the horns `{player, {x, y, z}, seed}`;
/// the heroes `{player, amplifier}`.
#[rustler::nif]
fn mob_world_raids_tick<'a>(
    env: Env<'a>,
    world: ResourceArc<MobWorldRes>,
    raids: Vec<Term<'a>>,
    request: Request<'a>,
) -> NifResult<Term<'a>> {
    let mut raids: Vec<Raid> = raids
        .into_iter()
        .map(|t| Raid::from_value(&mob_term::decode(t)?).ok_or(rustler::Error::BadArg))
        .collect::<NifResult<_>>()?;
    raids.sort_by_key(|r| r.id);
    let rules = ms::rules()?;
    let mut inner = sw::owned_world(env, &world)?;
    let (out, owners, spawners) =
        tick(&rules, &mut inner, &mut raids, &request).map_err(crate::raise)?;
    inner.raids = raids.iter().map(Raid::spot).collect();
    drop(inner);
    let records = raids
        .iter()
        .map(|r| mob_term::encode(env, &r.to_value()))
        .collect::<NifResult<Vec<_>>>()?;
    encode(env, records, out, &owners, &spawners)
}

/// The tick's output and, for each bar operation and each spawn, the raid
/// it is of.
fn tick(
    rules: &Rules,
    inner: &mut crate::mob_tick::WorldState,
    raids: &mut Vec<Raid>,
    request: &Request,
) -> Result<(Output, Vec<Uuid>, Vec<Uuid>), String> {
    let facts = SPAWN.get().ok_or("spawn facts not installed")?;
    let flags = crate::facts::FLAGS
        .get()
        .ok_or("block facts not installed")?;
    // The native sections, each locked once.
    let natives: Vec<_> = inner
        .sections
        .iter()
        .filter_map(|s| s.native.clone())
        .collect();
    let mut guards = Vec::with_capacity(natives.len());
    for n in &natives {
        guards.push(ms::read(n).map_err(|_| "poisoned mobs")?);
    }
    let notes: Vec<Note> = guards
        .iter_mut()
        .flat_map(|g| std::mem::take(&mut g.section.raid_notes))
        .collect();
    if raids.is_empty() {
        return Ok((Output::default(), Vec::new(), Vec::new()));
    }
    // The raiders of the raids, where the group holds them.
    let mut wanted: std::collections::HashSet<Uuid> = std::collections::HashSet::new();
    for r in raids.iter() {
        wanted.extend(r.members.iter().map(|m| m.uuid));
        wanted.extend(r.away.iter().copied());
    }
    for n in &notes {
        match n {
            Note::Joined { uuid, .. } | Note::Arrived { uuid, .. } | Note::Captain { uuid, .. } => {
                wanted.insert(*uuid);
            }
        }
    }
    let mut raiders = HashMap::new();
    let mut at: HashMap<Uuid, (usize, i32)> = HashMap::new();
    for (i, g) in guards.iter().enumerate() {
        for uuid in &wanted {
            if let Some(id) = g.section.id_of(uuid) {
                if let Some(slot) = g.section.get(id) {
                    let (idle, _) = g.section.counters(slot);
                    raiders.insert(*uuid, seen(slot, idle));
                    at.insert(*uuid, (i, id));
                }
            }
        }
    }
    // The POI claims the group's villagers hold, over the published blocks.
    let resident: Vec<((i32, i32), &sw::Section)> =
        inner.spawn.sections.iter().map(|(&k, s)| (k, s)).collect();
    let locks: Vec<Lock> = resident.iter().map(|_| OnceCell::new()).collect();
    let stores = Stores::of(
        &resident,
        &locks,
        flags,
        request.environment.zoom_seed,
        facts.plains,
    );
    // Read from their brains now, not from their last turns, so a section
    // just loaded counts its villagers' claims before they first tick (as
    // vanilla's saved `PoiManager` tickets do).
    let dimension = inner.level.as_ref().map(|l| l.dimension.clone());
    let mut claims = pois::Claims::default();
    for (g, native) in guards.iter().zip(&natives) {
        let held = match &dimension {
            Some(d) => pois::store_claims(rules.facts, g.section.slots().map(|(_, s)| &s.mob), d),
            None => native
                .notes
                .lock()
                .map_err(|_| "poisoned mobs")?
                .claims
                .clone(),
        };
        for (p, n) in held {
            *claims.entry(p).or_insert(0) += n;
        }
    }
    let villages = pois::village_sections_of(rules.facts, &claims, |p| stores.state(p));
    let simulated: HashMap<(i32, i32), u64> =
        resident.iter().map(|(k, s)| (*k, s.simulated)).collect();
    let world = spawn::world(&stores, &request.environment, Vec::new(), Vec::new(), None)?;
    let health = healths(rules);
    let ravager = rules
        .of("minecraft:ravager")
        .and_then(|ty| facts.kind(ty.id));
    let players = request
        .players
        .iter()
        .filter_map(|(uuid, x, y, z, alive, spectator)| {
            Some(RaidPlayer {
                uuid: uuid.as_slice().try_into().ok()?,
                position: [*x, *y, *z],
                alive: *alive,
                spectator: *spectator,
            })
        })
        .collect();
    let difficulty = match request.environment.difficulty {
        0 => Difficulty::Peaceful,
        1 => Difficulty::Easy,
        2 => Difficulty::Normal,
        _ => Difficulty::Hard,
    };
    let mut group = Group {
        world: &world,
        stores: &stores,
        simulated: &simulated,
        held: &request.held,
        villages,
        players,
        difficulty,
        raiders,
        health,
        ravager,
        snow: rules.facts.blocks.id("snow"),
        flags,
    };
    let mut spots: Vec<Spot> = raids.iter().map(Raid::spot).collect();
    let mut out = Output::default();
    let mut owners = Vec::new();
    let mut spawners = Vec::new();
    for raid in raids.iter_mut() {
        let from = out.bar.len();
        let spawned = out.spawns.len();
        if !request.raids {
            raid.stop(&mut out);
        }
        if !raid.is_stopped() {
            raid.settle(&group, &notes, &mut out);
            raid.tick(&mut group, &mut spots, &mut out);
        }
        owners.extend(std::iter::repeat_n(raid.id, out.bar.len() - from));
        spawners.extend(std::iter::repeat_n(raid.id, out.spawns.len() - spawned));
        if let Some(s) = spots.iter_mut().find(|s| s.id == raid.id) {
            *s = raid.spot();
        }
        // Its new raiders read as members from here.
        for s in &out.spawns[spawned..] {
            group.raiders.entry(s.uuid).or_insert_with(|| Seen {
                position: s.position,
                alive: true,
                health: 0.0,
                tick_count: 0,
                no_action: 0,
                ticks_outside: 0,
                patrol_leader: s.leader,
                raid: Some(raid.id),
                wave: s.wave,
                hero: None,
            });
        }
    }
    raids.retain(|r| !r.is_stopped());
    // What the raids changed of their raiders.
    for (uuid, ticks) in &out.outside {
        if let Some(&(i, id)) = at.get(uuid) {
            if let Some(slot) = guards[i].section.get_mut(id) {
                slot.mob
                    .body
                    .data
                    .set("ticks_outside_raid", Value::Int(*ticks as i64));
            }
        }
    }
    for uuid in &out.leave {
        if let Some(&(i, id)) = at.get(uuid) {
            if let Some(slot) = guards[i].section.get_mut(id) {
                slot.mob.body.data.set("raid", Value::atom("nil"));
            }
        }
    }
    Ok((out, owners, spawners))
}

fn uuid_term<'a>(env: Env<'a>, u: &Uuid) -> Term<'a> {
    crate::binary(env, u).encode(env)
}

pub(crate) fn name_term<'a>(env: Env<'a>, n: BarName) -> Term<'a> {
    match n {
        BarName::Raid => atoms::raid().encode(env),
        BarName::Remaining(k) => (atoms::remaining(), k).encode(env),
        BarName::Victory => atoms::victory().encode(env),
        BarName::Defeat => atoms::defeat().encode(env),
    }
}

/// A bar operation: `{:add, name, progress}`, `:remove`, `{:name, name}`
/// or `{:progress, p}`.
pub(crate) fn op_term<'a>(env: Env<'a>, op: &BarOp) -> Term<'a> {
    match op {
        BarOp::Add { name, progress } => {
            (atoms::add(), name_term(env, *name), *progress as f64).encode(env)
        }
        BarOp::Remove => atoms::remove().encode(env),
        BarOp::Name(n) => (atoms::name(), name_term(env, *n)).encode(env),
        BarOp::Progress(p) => (atoms::progress(), *p as f64).encode(env),
    }
}

fn encode<'a>(
    env: Env<'a>,
    records: Vec<Term<'a>>,
    out: Output,
    owners: &[Uuid],
    spawners: &[Uuid],
) -> NifResult<Term<'a>> {
    let spawns: Vec<Term> = out
        .spawns
        .iter()
        .zip(spawners)
        .map(|(s, raid)| {
            let [x, y, z] = s.position;
            let at = (x, y, z);
            let uuid = uuid_term(env, &s.uuid);
            (
                s.kind.name(),
                uuid,
                at,
                s.wave,
                s.leader,
                uuid_term(env, raid),
                s.vehicle.as_ref().map(|v| uuid_term(env, v)),
            )
                .encode(env)
        })
        .collect();
    let bar: Vec<Term> = out
        .bar
        .iter()
        .zip(owners)
        .map(|((p, op), raid)| {
            let op = op_term(env, op);
            (uuid_term(env, raid), uuid_term(env, p), op).encode(env)
        })
        .collect();
    let horns: Vec<Term> = out
        .horns
        .iter()
        .map(|h| {
            let [x, y, z] = h.position;
            (uuid_term(env, &h.player), (x, y, z), h.seed).encode(env)
        })
        .collect();
    let heroes: Vec<Term> = out
        .heroes
        .iter()
        .map(|(p, a)| (uuid_term(env, p), *a).encode(env))
        .collect();
    Ok((atoms::ok(), (records, spawns, bar, horns, heroes)).encode(env))
}

/// A raid's record for a raid made at `center` (`new Raid(center,
/// difficulty)`), with `id`.
#[rustler::nif]
fn raid_new<'a>(
    env: Env<'a>,
    id: rustler::Binary<'a>,
    center: (i32, i32, i32),
    difficulty: i32,
) -> NifResult<Term<'a>> {
    let id: Uuid = id
        .as_slice()
        .try_into()
        .map_err(|_| rustler::Error::BadArg)?;
    let difficulty = match difficulty {
        0 => Difficulty::Peaceful,
        1 => Difficulty::Easy,
        2 => Difficulty::Normal,
        _ => Difficulty::Hard,
    };
    let raid = Raid::new(id, [center.0, center.1, center.2], difficulty);
    mob_term::encode(env, &raid.to_value())
}

/// A raid's record after `absorbRaidOmen(amplifier)`.
#[rustler::nif]
fn raid_absorb_omen<'a>(env: Env<'a>, record: Term<'a>, amplifier: i32) -> NifResult<Term<'a>> {
    let mut raid = Raid::from_value(&mob_term::decode(record)?).ok_or(rustler::Error::BadArg)?;
    raid.absorb_omen(amplifier);
    mob_term::encode(env, &raid.to_value())
}
