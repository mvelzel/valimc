//! A section's native mob tick over resident state (VMC-081d).
//!
//! What the turns read lives in Rust and is refreshed only where it
//! changed: the group's `MobWorld` holds the level (set once per group tick),
//! its sensed players and the push boxes they make, the loot registry and
//! the group's sections (their Region resources and native mob sections);
//! each `MobSection` keeps a resident block view over the published chunk
//! snapshots of its own and its neighbouring Region resources, synced by
//! their publication counters. The owner names only what the section cannot
//! know: the game tick, the simulated chunks (a 64-bit mask), the level
//! random, the items its mobs sense and a few rare extras.
//!
//! Sections of a group at least three apart touch none of the same mobs, so
//! the group may tick them at once, on several threads
//! (`mob_turns`): a call over the group's world asks that the section and
//! the world have one owner, not that the caller is it. What such
//! ticks share is locked for a moment only (`WorldState`, `ms::Notes`); a
//! section with a dragon, which reads every other, ticks alone.
//!
//! One call (`mob_section_tick`) runs every turn in id order: the mobs'
//! ageing is its own call (`mob_section_age_tick`), earlier in the entity
//! phase.
//!
//! What comes back is what changed: the mobs whose physical state moved as
//! one packed binary (`<<id::32, x, y, z, yaw, pitch, head_yaw, vx, vy, vz ::
//! float-64, on_ground::8>>` each), and for each mob with a new row, events,
//! effects or a move out of the section `{id, row | nil, events, effects,
//! outside}` (`outside` its position there, nil while it stays, its move
//! left out of the binary); and what the players near hear and see them do
//! (`mobs::cue`) as one packed binary; and `{id, position, row, events}` of each
//! mob of a section around that a turn changed (`section::guests`). A mob's body
//! stays here; its owner reads it on demand.

use crate::mob_section::{self as ms, MobSectionRes};
use crate::mob_section_level::{self, LevelEnv};
use crate::mob_term;
use crate::physics::{self as physics_nif, SnapshotArc, Vec3, View};
use crate::region::Region;
use crate::share::{Helpers, share};
use rustler::{Atom, Encoder, Env, LocalPid, NifResult, ResourceArc, Term};
use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use valimc_core::ColumnStore;
use valimc_core::cell_count::CONTACT;
use valimc_core::hash::{CellMap, CellSet};
use valimc_core::mobs::ai::brain::Reaction;
use valimc_core::mobs::ai::pois::Claims;
use valimc_core::mobs::ai::think::{self, SectionAi};
use valimc_core::mobs::ai::{Effect, Extra, leash, spawn_group};
use valimc_core::mobs::combat::{Event, Rules};
use valimc_core::mobs::cue::Cue;
use valimc_core::mobs::golems::carry::{ChestView, Chests};
use valimc_core::mobs::level::Vibration;
use valimc_core::mobs::living::body as living_body;
use valimc_core::mobs::model::{LeashHolder, NativeMob};
use valimc_core::mobs::publish;
use valimc_core::mobs::random::LegacyRandom;
use valimc_core::mobs::section::guests::{Guest, Reach};
use valimc_core::mobs::section::{MobSection, Owed};
use valimc_core::mobs::sensing::{Kind as RefKind, Ref, SensedItem, SensedMob, SensedPlayer};
use valimc_core::mobs::teams::{Team, Teams};
use valimc_core::mobs::term::Value;
use valimc_core::mobs::tick::{self, Entrant, Tick, TurnWorld};
use valimc_core::physics::Aabb;
use valimc_core::physics::mob::{self as kernel, Collision, Pusher, Side, Ticker};
use valimc_core::physics::player::World;
use valimc_core::physics::source::{AirWhereUnreadable, Rows};

mod atoms {
    rustler::atoms! {
        teams,
        always,
        never,
        push_other_teams,
        push_own_team,
        ok, world, scene, all, anger, died, player, portal, only,
        level, players, sections, loot, items, knots, goals, solids, events, located, vibrations,
        loot_seeds, missing, invalid, not_owner, dragon, crystals, previous_kill,
        crystal_bodies, raids, pois, chests, hives, boats, carts, holding, still,
    }
}

fn bad() -> rustler::Error {
    rustler::Error::BadArg
}

// -------------------------------------------------------------- the world

/// A group's level, players and sections, owned by the group process and
/// read by its sections' ticks.
pub struct MobWorldRes {
    pub(crate) owner: Mutex<LocalPid>,
    pub(crate) inner: Mutex<WorldState>,
}

#[rustler::resource_impl]
impl rustler::Resource for MobWorldRes {}

#[derive(Default)]
pub(crate) struct WorldState {
    pub(crate) level: Option<LevelEnv>,
    pub(crate) players: Arc<[SensedPlayer]>,
    /// The players' standing boxes, which push the mobs they touch.
    pub(crate) pushers: Arc<[Pusher]>,
    pub(crate) sections: Arc<[WorldSection]>,
    pub(crate) loot: Option<Arc<valimc_core::loot::Loot>>,
    /// Natural spawning's resident inputs (VMC-081g2).
    pub(crate) spawn: crate::spawn_world::Resident,
    /// The group's raids as its raiders' turns read them (VMC-044e1), set
    /// by its raid tick.
    pub(crate) raids: Vec<valimc_core::mobs::raids::Spot>,
    /// The scoreboard's teams (VMC-052b); None: there are none.
    pub(crate) teams: Option<Arc<Teams>>,
    /// What the packs share whose members finish their spawn in their first
    /// ticks (VMC-097d).
    pub(crate) packs: spawn_group::Packs,
}

#[derive(Clone)]
pub(crate) struct WorldSection {
    pub(crate) key: (i32, i32),
    pub(crate) region: ResourceArc<Region>,
    pub(crate) native: Option<ResourceArc<MobSectionRes>>,
}

/// A new world owned by the caller (a group process).
#[rustler::nif]
fn mob_world_new(env: Env) -> ResourceArc<MobWorldRes> {
    ResourceArc::new(MobWorldRes {
        owner: Mutex::new(env.pid()),
        inner: Mutex::new(WorldState::default()),
    })
}

fn pushers(players: &[SensedPlayer], teams: Option<&Teams>) -> Arc<[Pusher]> {
    players
        .iter()
        .map(|p| Pusher {
            feet: p.position,
            bbox: p.bbox(),
            asleep: p.sleep.asleep,
            riding: p.riding,
            side: teams.map_or(Side::default(), |t| t.side(&p.uuid)),
        })
        .collect()
}

/// The teams, `{[{name, collision, friendly_fire}], [{uuid, index}]}`;
/// None without any.
fn decode_teams(term: Term) -> NifResult<Option<Arc<Teams>>> {
    let (teams, members) = term.decode::<(Vec<(String, Atom, bool)>, Vec<(Term, u16)>)>()?;
    if teams.is_empty() {
        return Ok(None);
    }
    let teams = teams
        .into_iter()
        .map(|(name, collision, friendly_fire)| {
            let collision = match collision {
                c if c == atoms::always() => Collision::Always,
                c if c == atoms::never() => Collision::Never,
                c if c == atoms::push_other_teams() => Collision::PushOtherTeams,
                c if c == atoms::push_own_team() => Collision::PushOwnTeam,
                _ => return Err(bad()),
            };
            Ok(Team {
                name,
                collision,
                friendly_fire,
            })
        })
        .collect::<NifResult<Vec<_>>>()?;
    let members = members
        .into_iter()
        .map(|(uuid, team)| Ok((uuid16(uuid)?, team)))
        .collect::<NifResult<Vec<_>>>()?;
    Ok(Some(Arc::new(Teams::new(teams, members))))
}

/// Changes what the world holds: a map of any of `level` (the map
/// `LevelEnv::decode` reads), `players` (sensed players), `sections`
/// (`[{sx, sz, region, native | nil}]`), `loot` (the loot registry) and
/// `teams` (`decode_teams`). The owners its animals missed in their last
/// ticks come back: `level`'s `abroad` and `away` name those that are elsewhere.
#[rustler::nif]
fn mob_world_set<'a>(
    env: Env<'a>,
    world: ResourceArc<MobWorldRes>,
    changes: Term<'a>,
) -> NifResult<Vec<Term<'a>>> {
    if env.pid() != *world.owner.lock().map_err(|_| bad())? {
        return Err(rustler::Error::Term(Box::new(atoms::not_owner())));
    }
    let level = match changes.map_get(atoms::level()) {
        Ok(t) => Some(LevelEnv::decode(t)?),
        Err(_) => None,
    };
    let players = match changes.map_get(atoms::players()) {
        Ok(t) => Some(
            t.decode::<Vec<Term>>()?
                .into_iter()
                .map(mob_section_level::player)
                .collect::<NifResult<Vec<_>>>()?,
        ),
        Err(_) => None,
    };
    let sections = match changes.map_get(atoms::sections()) {
        Ok(t) => Some(
            t.decode::<Vec<(
                i32,
                i32,
                ResourceArc<Region>,
                Option<ResourceArc<MobSectionRes>>,
            )>>()?
            .into_iter()
            .map(|(sx, sz, region, native)| WorldSection {
                key: (sx, sz),
                region,
                native,
            })
            .collect::<Arc<[_]>>(),
        ),
        Err(_) => None,
    };
    let loot = match changes.map_get(atoms::loot()) {
        Ok(t) => Some(
            t.decode::<ResourceArc<crate::loot::LootRegistry>>()?
                .loot
                .clone(),
        ),
        Err(_) => None,
    };
    let teams = match changes.map_get(atoms::teams()) {
        Ok(t) => Some(decode_teams(t)?),
        Err(_) => None,
    };
    let mut inner = world.inner.lock().map_err(|_| bad())?;
    if let Some(level) = level {
        inner.level = Some(level);
    }
    let changed = players.is_some() || teams.is_some();
    if let Some(teams) = teams {
        inner.teams = teams;
    }
    if let Some(players) = players {
        inner.players = players.into();
    }
    if changed {
        inner.pushers = pushers(&inner.players, inner.teams.as_deref());
    }
    if let Some(sections) = sections {
        inner.sections = sections;
    }
    if let Some(loot) = loot {
        inner.loot = Some(loot);
    }
    let mut missed: std::collections::BTreeSet<[u8; 16]> = Default::default();
    for native in inner.sections.iter().filter_map(|s| s.native.as_ref()) {
        if let Some(section) = ms::sibling(native) {
            missed.extend(section.missed.keys());
        }
    }
    Ok(missed
        .iter()
        .map(|u| crate::binary(env, u).to_term(env))
        .collect())
}

// ------------------------------------------------------- resident blocks

/// A section's resident block view: the published snapshots of its own and
/// its neighbouring Region resources, with the publication each was synced
/// at.
#[derive(Default)]
pub(crate) struct Resident {
    view: Option<View<SnapshotArc>>,
    synced: Vec<((i32, i32), usize, u64)>,
    /// The chunks that changed in it since the last tick (`Slot::quiet`).
    changed: std::collections::HashSet<(i32, i32)>,
}

fn region_id(region: &ResourceArc<Region>) -> usize {
    &**region as *const Region as usize
}

/// The section `key`'s view, synced with the group's `sections`.
pub(crate) fn sync<'r>(
    resident: &'r mut Resident,
    key: (i32, i32),
    sections: &[WorldSection],
) -> NifResult<&'r View<SnapshotArc>> {
    let facts = physics_nif::facts()?;
    let near: Vec<&WorldSection> = sections
        .iter()
        .filter(|s| (s.key.0 - key.0).abs() <= 1 && (s.key.1 - key.1).abs() <= 1)
        .collect();
    let mut wanted = Vec::with_capacity(near.len());
    for s in &near {
        let revision = s.region.published.lock().map_err(|_| bad())?.revision;
        wanted.push((s.key, region_id(&s.region), revision));
    }
    wanted.sort_unstable();
    let fresh = resident.view.is_none();
    if !fresh && resident.synced == wanted {
        return Ok(resident.view.as_ref().expect("view"));
    }
    let view = resident
        .view
        .get_or_insert_with(|| View::Rows(Rows::new(0)));
    if !matches!(view, View::Rows(_)) {
        *view = View::Rows(Rows::new(0));
    }
    let View::Rows(rows) = view else {
        unreachable!()
    };
    let section_of = |c: (i32, i32)| (c.0 >> 3, c.1 >> 3);
    // The chunks of regions gone or changed.
    let gone: Vec<(i32, i32)> = resident
        .synced
        .iter()
        .filter(|old| !wanted.iter().any(|w| w.0 == old.0 && w.1 == old.1))
        .map(|old| old.0)
        .collect();
    if !gone.is_empty() {
        let drop: Vec<(i32, i32)> = rows
            .chunks()
            .filter(|c| gone.contains(&section_of(*c)))
            .collect();
        for c in drop {
            resident.changed.insert(c);
            rows.remove(c);
        }
    }
    for s in &near {
        let current = (s.key, region_id(&s.region));
        let unchanged = resident
            .synced
            .iter()
            .any(|old| (old.0, old.1) == current && wanted.contains(old));
        if unchanged {
            continue;
        }
        let published = s.region.published.lock().map_err(|_| bad())?;
        for (&chunk, handle) in &published.chunks {
            if rows.snapshot(chunk).is_some_and(|held| held.same(handle)) {
                continue;
            }
            resident.changed.insert(chunk);
            rows.insert(
                SnapshotArc(handle.clone()),
                0..=valimc_core::column::SECTIONS - 1,
                facts,
            );
        }
    }
    resident.synced = wanted;
    Ok(resident.view.as_ref().expect("view"))
}

// ------------------------------------------------------------- the tick

/// What a tick reads beside its section: the group's world, or a scene an
/// oracle supplies (its view, level map, players and region).
enum Source<'a> {
    World(ResourceArc<MobWorldRes>),
    Scene {
        view: Term<'a>,
        level: Term<'a>,
        players: Vec<Term<'a>>,
        region: Option<ResourceArc<Region>>,
    },
}

fn source(term: Term) -> NifResult<Source> {
    let t = rustler::types::tuple::get_tuple(term)?;
    let tag: Atom = t.first().ok_or_else(bad)?.decode()?;
    if tag == atoms::world() && t.len() == 2 {
        Ok(Source::World(t[1].decode()?))
    } else if tag == atoms::scene() && t.len() == 5 {
        Ok(Source::Scene {
            view: t[1],
            level: t[2],
            players: t[3].decode()?,
            region: t[4].decode()?,
        })
    } else {
        Err(bad())
    }
}

/// The section's extras: its items, the knots (where the group has any),
/// whether goals run, what players did, structure queries
/// answered and loot seeds.
#[derive(Default)]
pub(crate) struct Extras {
    items: Vec<SensedItem>,
    knots: Option<HashMap<[i32; 3], i32>>,
    /// How many bees each hive with bees near its bees holds.
    hives: HashMap<[i32; 3], u8>,
    goals: Option<bool>,
    events: Vec<Reaction>,
    located: HashMap<([u8; 16], u64), Option<[i32; 3]>>,
    vibrations: HashMap<[u8; 16], Vibration>,
    loot_seeds: Vec<i64>,
    /// POI claims no mob of the group holds (an oracle scene's).
    pois: Claims,
    /// The native mobs that take turns (an oracle's live ones); None: every
    /// one in the simulated chunks.
    only: Option<Vec<i32>>,
    /// A dragon's arena (`dragon_world`), where the group holds one.
    dragon: Option<tick::DragonWorld>,
    /// Solid entities that are not mobs (boats, VMC-046a1).
    solids: Vec<Aabb>,
    /// The group's minecarts, which crowd a place (VMC-097i).
    carts: Vec<Aabb>,
    /// The chests copper golems are at (VMC-043m3).
    chests: HashMap<[u8; 16], ChestView>,
    /// The group's boats, which may lead mobs, and the mobs that lead boats
    /// (VMC-097b).
    boats: Vec<([u8; 16], leash::Holder)>,
    holding: Vec<[u8; 16]>,
    /// The sections beside this one whose mobs hold still for now (a plan
    /// runs on them): they are only seen (`section::guests`).
    still: Vec<(i32, i32)>,
}

/// A box `{x0, y0, z0, x1, y1, z1}`.
type Box6 = (f64, f64, f64, f64, f64, f64);

fn box6(b: Box6) -> [f64; 6] {
    [b.0, b.1, b.2, b.3, b.4, b.5]
}

/// A dragon's arena from its owner: `%{crystals: n | nil, previous_kill,
/// crystal_bodies: [{uuid, {x, y, z}, box}]}`.
fn dragon_world(term: Term) -> NifResult<tick::DragonWorld> {
    use valimc_core::mobs::boss::dragon::Crystal;
    let crystal_bodies = term
        .map_get(atoms::crystal_bodies())?
        .decode::<Vec<(Term, Vec3, Box6)>>()?
        .into_iter()
        .map(|(uuid, p, b)| {
            Ok(Crystal {
                uuid: uuid16(uuid)?,
                position: [p.0, p.1, p.2],
                bbox: box6(b),
            })
        })
        .collect::<NifResult<_>>()?;
    Ok(tick::DragonWorld {
        crystals: term.map_get(atoms::crystals())?.decode()?,
        previous_kill: term.map_get(atoms::previous_kill())?.decode()?,
        crystal_bodies,
        others: Vec::new(),
        flame_uuid: [0; 16],
    })
}

/// 16 fresh bytes: a breath's cloud uuid.
fn fresh_uuid() -> [u8; 16] {
    let mut out = [0u8; 16];
    out[..8].copy_from_slice(&ms::seed().to_be_bytes());
    out[8..].copy_from_slice(&ms::seed().to_be_bytes());
    out
}

/// The native mobs of `section` the dragon may touch, where they are.
fn dragon_targets(
    rules: &Rules,
    section: &MobSection,
) -> Vec<valimc_core::mobs::boss::dragon::MobTarget> {
    use valimc_core::mobs::boss::dragon::{MobTarget, recent};
    section
        .slots()
        .filter_map(|(_, slot)| {
            let m = &slot.mob;
            let ty = rules.of(&m.body.entity_type)?;
            let [width, height, _] =
                valimc_core::mobs::living::body::dimensions(rules, ty, &m.body);
            Some(MobTarget {
                uuid: m.uuid,
                position: m.position,
                width,
                height,
                bbox: rules.family(ty).bounding_box(&m.body, m.position),
                recent: recent(&m.body.mob),
            })
        })
        .collect()
}

fn uuid16(t: Term) -> NifResult<[u8; 16]> {
    let b: rustler::Binary = t.decode()?;
    b.as_slice().try_into().map_err(|_| bad())
}

/// `{:player | :mob, uuid}` or nil.
fn living_ref(t: Term) -> NifResult<Option<Ref>> {
    if t.is_atom() {
        return Ok(None);
    }
    let (kind, uuid): (Atom, Term) = t.decode()?;
    Ok(Some(Ref {
        kind: if kind == atoms::player() {
            RefKind::Player
        } else {
            RefKind::Mob
        },
        uuid: uuid16(uuid)?,
    }))
}

fn extras(term: Term) -> NifResult<Extras> {
    let mut x = Extras::default();
    let get = |a: Atom| {
        term.map_get(a).ok().filter(|t| {
            !t.is_atom()
                || t.decode::<Atom>()
                    .map_or(true, |a| a != rustler::types::atom::nil())
        })
    };
    if let Some(t) = get(atoms::items()) {
        x.items = t
            .decode::<Vec<Term>>()?
            .into_iter()
            .map(mob_section_level::item)
            .collect::<NifResult<_>>()?;
    }
    if let Some(t) = get(atoms::knots()) {
        x.knots = Some(
            t.decode::<Vec<((i32, i32, i32), i32)>>()?
                .into_iter()
                .map(|((a, b, c), id)| ([a, b, c], id))
                .collect(),
        );
    }
    if let Some(t) = get(atoms::boats()) {
        for (uuid, id, end) in t.decode::<Vec<(Term, i32, crate::boat::EndT)>>()? {
            let holder = leash::Holder {
                end: crate::boat::end(end),
                id: Some(id),
                quad: false,
            };
            x.boats.push((uuid16(uuid)?, holder));
        }
    }
    if let Some(t) = get(atoms::holding()) {
        x.holding = t
            .decode::<Vec<Term>>()?
            .into_iter()
            .map(uuid16)
            .collect::<NifResult<_>>()?;
    }
    if let Some(t) = get(atoms::hives()) {
        x.hives = t
            .decode::<Vec<((i32, i32, i32), u8)>>()?
            .into_iter()
            .map(|((a, b, c), n)| ([a, b, c], n))
            .collect();
    }
    if let Some(t) = get(atoms::solids()) {
        x.solids = t
            .decode::<Vec<Box6>>()?
            .into_iter()
            .map(|b| aabb6(box6(b)))
            .collect();
    }
    if let Some(t) = get(atoms::carts()) {
        x.carts = t
            .decode::<Vec<Box6>>()?
            .into_iter()
            .map(|b| aabb6(box6(b)))
            .collect();
    }
    if let Some(t) = get(atoms::chests()) {
        // `{uuid, cell, filled, takes, fits, others with it open,
        // locked}`.
        type Chest<'a> = (Term<'a>, (i32, i32, i32), bool, bool, bool, i32, bool);
        for (uuid, (a, b, c), filled, takes, fits, open, locked) in t.decode::<Vec<Chest>>()? {
            let view = ChestView {
                cell: [a, b, c],
                filled,
                takes,
                fits,
                open,
                locked,
            };
            x.chests.insert(uuid16(uuid)?, view);
        }
    }
    if let Some(t) = get(atoms::goals()) {
        x.goals = Some(t.decode()?);
    }
    if let Some(t) = get(atoms::pois()) {
        x.pois = t
            .decode::<Vec<((i32, i32, i32), i32)>>()?
            .into_iter()
            .map(|((a, b, c), n)| ([a, b, c], n))
            .collect();
    }
    if let Some(t) = get(atoms::events()) {
        for e in t.decode::<Vec<Term>>()? {
            let (tag, (kind, uuid), what): (Atom, (Atom, Term), Term) = e.decode()?;
            if kind != atoms::player() {
                continue;
            }
            let player = Ref {
                kind: RefKind::Player,
                uuid: uuid16(uuid)?,
            };
            if tag == atoms::anger() {
                let seen = what.decode()?;
                x.events.push(Reaction::Anger { player, seen });
            } else if tag == atoms::died() {
                let (a, b, c) = what.decode()?;
                let at = [a, b, c];
                x.events.push(Reaction::Died { player, at });
            }
        }
    }
    if let Some(t) = get(atoms::located()) {
        for (uuid, token, result) in t.decode::<Vec<(Term, i64, Option<(i32, i32, i32)>)>>()? {
            // Its request's number as the effect gave it: signed.
            x.located.insert(
                (uuid16(uuid)?, token as u64),
                result.map(|(a, b, c)| [a, b, c]),
            );
        }
    }
    if let Some(t) = get(atoms::vibrations()) {
        for (uuid, (a, b, c), source, owner) in
            t.decode::<Vec<(Term, (i32, i32, i32), Term, Term)>>()?
        {
            let heard = Vibration {
                at: [a, b, c],
                source: living_ref(source)?,
                owner: living_ref(owner)?,
            };
            x.vibrations.insert(uuid16(uuid)?, heard);
        }
    }
    if let Some(t) = get(atoms::loot_seeds()) {
        x.loot_seeds = t.decode()?;
    }
    if let Some(t) = get(atoms::only()) {
        let mut only: Vec<i32> = t.decode()?;
        only.sort_unstable();
        x.only = Some(only);
    }
    if let Some(t) = get(atoms::still()) {
        x.still = t.decode()?;
    }
    if let Some(t) = get(atoms::dragon()) {
        x.dragon = Some(dragon_world(t)?);
    }
    Ok(x)
}

/// What a tick's level is made from between its runs: the level's scalars
/// and the parts its turns use up.
pub(crate) struct LevelParts {
    pub(crate) env: LevelEnv,
    pub(crate) moving: Moving,
    pub(crate) loot: Option<Arc<valimc_core::loot::Loot>>,
}

/// The parts of a level its turns use up or change: the players' events,
/// the POI claims, structure queries answered, loot seeds and the
/// crossbows' loading sounds.
#[derive(Default)]
pub(crate) struct Moving {
    events: Vec<Reaction>,
    pois: Claims,
    located: HashMap<([u8; 16], u64), Option<[i32; 3]>>,
    vibrations: HashMap<[u8; 16], Vibration>,
    loot_seeds: std::collections::VecDeque<i64>,
    crossbow_sounds: u8,
    chests: Chests,
}

impl Moving {
    fn give(&mut self, level: &mut valimc_core::mobs::level::Level) {
        level.events = std::mem::take(&mut self.events);
        level.pois = std::mem::take(&mut self.pois);
        level.villages.take();
        level.located = std::mem::take(&mut self.located);
        level.vibrations = std::mem::take(&mut self.vibrations);
        level.loot_seeds = std::mem::take(&mut self.loot_seeds);
        level.crossbow_sounds = self.crossbow_sounds;
        level.chests = std::mem::take(&mut self.chests);
    }

    fn keep(&mut self, level: &mut valimc_core::mobs::level::Level) {
        self.events = std::mem::take(&mut level.events);
        self.pois = std::mem::take(&mut level.pois);
        self.located = std::mem::take(&mut level.located);
        self.vibrations = std::mem::take(&mut level.vibrations);
        self.loot_seeds = std::mem::take(&mut level.loot_seeds);
        self.crossbow_sounds = level.crossbow_sounds;
        self.chests = std::mem::take(&mut level.chests);
    }
}

/// The structure queries answered this tick that no mob took: kept for
/// their mobs' next ticks where they are still the section's; and the
/// crossbows' loading sounds.
fn keep_located(inner: &mut ms::Inner, moving: &mut Moving) {
    inner.crossbow_sounds = moving.crossbow_sounds;
    let mut left = std::mem::take(&mut moving.located);
    left.retain(|(uuid, _), _| inner.section.id_of(uuid).is_some());
    inner.located = left;
}

/// The types whose AI moves them far within a turn (a teleport).
const TELEPORTERS: [&str; 2] = ["minecraft:enderman", "minecraft:shulker"];

/// Whether a native mob's turn may leave the section or meet a chunk the
/// view cannot read: it keeps its state before the tick as its fallback.
fn keeps(section: &MobSection, view: &View<SnapshotArc>, mob: &NativeMob) -> bool {
    let View::Rows(rows) = view else {
        return true;
    };
    if TELEPORTERS.contains(&mob.body.entity_type.as_str()) {
        return true;
    }
    let v = mob.body.velocity;
    let margin = 8.0 + v[0].abs().max(v[1].abs()).max(v[2].abs());
    let [x, _, z] = mob.position;
    if !section.anywhere {
        let (sx, sz) = section.section;
        let (x0, z0) = ((sx * 128) as f64, (sz * 128) as f64);
        if x - margin < x0
            || x + margin >= x0 + 128.0
            || z - margin < z0
            || z + margin >= z0 + 128.0
        {
            return true;
        }
    }
    let chunk = |c: f64| (c.floor() as i64 >> 4) as i32;
    for cx in chunk(x - margin)..=chunk(x + margin) {
        for cz in chunk(z - margin)..=chunk(z + margin) {
            if !rows.contains((cx, cz)) {
                return true;
            }
        }
    }
    false
}

fn aabb6(b: [f64; 6]) -> Aabb {
    Aabb::new([b[0], b[1], b[2]], [b[3], b[4], b[5]])
}

fn merge(into: &mut Claims, more: &Claims) {
    for (p, n) in more {
        *into.entry(*p).or_insert(0) += n;
    }
}

/// A kernel map as a fixed collider: it takes no turn and neither pushes
/// nor is pushed.
fn fix(m: &mut valimc_core::physics::mob::Mob) {
    m.fixed = true;
    m.pushable = false;
    m.pushes = false;
    m.velocity = [0.0; 3];
}

/// Where animal `id` lands as it teleports to its owner at `owner`
/// (`tamable::place_around`), who another group hosts: `view` holds the
/// blocks there. nil where no place it drew takes it.
#[rustler::nif]
fn mob_section_seek<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    world: ResourceArc<MobWorldRes>,
    id: i32,
    view: Term<'a>,
    owner: Vec3,
) -> NifResult<Option<Vec3>> {
    let rules = ms::rules()?;
    let owner = [owner.0, owner.1, owner.2];
    let around = Aabb::new(owner.map(|v| v - 8.0), owner.map(|v| v + 8.0));
    let view = physics_nif::owned_view(view, physics_nif::facts()?, &around)?;
    let level = world.inner.lock().map_err(|_| bad())?.level.clone();
    let level = level.ok_or_else(bad)?;
    let mut inner = ms::owned(env, &res)?;
    let slot = inner.section.get_mut(id).ok_or_else(bad)?;
    let section_env = ms::section_env(&rules, None, &view, &level);
    let air = AirWhereUnreadable(&view);
    let blocks = level.blocks(&view, &air);
    let random = LegacyRandom::from_state(0).ok_or_else(bad)?;
    let mut level = level.level(blocks, &section_env, rules.facts, random)?;
    let ctx = ms::ctx(&rules)?;
    let block = owner.map(|v| v.floor() as i32);
    let at = think::on_turn(&ctx, &mut slot.mob, &mut level, |t, _| {
        valimc_core::mobs::animals::tamable::place_around(t, block)
    });
    Ok(at.flatten().map(|[x, y, z]| (x, y, z)))
}

/// Runs a section's tick: every mob takes its turn in id order.
///
/// `source` is `{:world, world}` or `{:scene, view, level, players,
/// region}`; `tick` the game tick (nil in scenes without one); `mask` the
/// simulated chunks of the section (bit `z * 8 + x` of its local chunk) or
/// `:all`; `random` the section's level random (its state); `extra` a map
/// of the section's extras (`Extras`).
///
/// `{random, moved, changes, cues, visited}` (see the module docs).
#[rustler::nif]
fn mob_section_tick<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    source_term: Term<'a>,
    tick: Option<i64>,
    mask: Term<'a>,
    random: i64,
    extra: Term<'a>,
) -> NifResult<Term<'a>> {
    tick_section(env, res, source_term, tick, mask, random, extra)
}

/// `mob_section_tick/6` past the normal scheduler's budget (many mobs).
#[rustler::nif(schedule = "DirtyCpu")]
fn mob_section_tick_dirty<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    source_term: Term<'a>,
    tick: Option<i64>,
    mask: Term<'a>,
    random: i64,
    extra: Term<'a>,
) -> NifResult<Term<'a>> {
    tick_section(env, res, source_term, tick, mask, random, extra)
}

/// A scene's raid: its centre `{x, y, z}`, `{x, y, z, groups_spawned,
/// between_waves, status}` or `%{center:, status:, groups_spawned:,
/// omen_level:, groups:, leaders: [{wave, uuid}]}`.
fn scene_raid<'a>(
    env: Env<'a>,
    id: [u8; 16],
    entry: Term<'a>,
) -> NifResult<valimc_core::mobs::raids::Spot> {
    use valimc_core::mobs::raids::{Spot, Status};
    let field = |name: &str| -> NifResult<Term<'a>> { entry.map_get(Atom::from_str(env, name)?) };
    let mut spot = Spot {
        id,
        center: [0; 3],
        active: true,
        started: false,
        groups_spawned: 0,
        omen_level: 0,
        groups: 0,
        status: Status::Ongoing,
        between_waves: false,
        leaders: Vec::new(),
    };
    if let Ok((x, y, z)) = entry.decode::<(i32, i32, i32)>() {
        spot.center = [x, y, z];
        return Ok(spot);
    }
    if let Ok((x, y, z, g, b, s)) = entry.decode::<(i32, i32, i32, i32, bool, String)>() {
        spot.center = [x, y, z];
        spot.groups_spawned = g;
        spot.started = g > 0;
        spot.between_waves = b;
        spot.status = Status::of(&s).ok_or(rustler::Error::BadArg)?;
        spot.active = spot.status != Status::Stopped;
        return Ok(spot);
    }
    let (x, y, z) = field("center")?.decode::<(i32, i32, i32)>()?;
    spot.center = [x, y, z];
    spot.status = Status::of(&field("status")?.atom_to_string()?).ok_or(rustler::Error::BadArg)?;
    spot.started = true;
    spot.groups_spawned = field("groups_spawned")?.decode()?;
    spot.omen_level = field("omen_level")?.decode()?;
    spot.groups = field("groups")?.decode()?;
    for (wave, uuid) in field("leaders")?.decode::<Vec<(i32, rustler::Binary)>>()? {
        let uuid: [u8; 16] = uuid
            .as_slice()
            .try_into()
            .map_err(|_| rustler::Error::BadArg)?;
        spot.leaders.push((wave, uuid));
    }
    Ok(spot)
}

/// What a section's turns read beside it and its extras: the group's world as
/// it is when they start, or an oracle's scene.
struct Around {
    owner: LocalPid,
    level: LevelEnv,
    players: Arc<[SensedPlayer]>,
    pushers: Arc<[Pusher]>,
    sections: Arc<[WorldSection]>,
    loot: Option<Arc<valimc_core::loot::Loot>>,
    raids: Vec<valimc_core::mobs::raids::Spot>,
    teams: Option<Arc<Teams>>,
    packs: spawn_group::Packs,
    /// The world itself (None: a scene), which learns what the packs share.
    world: Option<ResourceArc<MobWorldRes>>,
    /// The scene's region.
    region: Option<ResourceArc<Region>>,
}

impl Around {
    fn of(world: &ResourceArc<MobWorldRes>) -> NifResult<Around> {
        let owner = *world.owner.lock().map_err(|_| bad())?;
        let w = world.inner.lock().map_err(|_| bad())?;
        Ok(Around {
            owner,
            level: w.level.clone().ok_or_else(bad)?,
            players: w.players.clone(),
            pushers: w.pushers.clone(),
            sections: w.sections.clone(),
            loot: w.loot.clone(),
            raids: w.raids.clone(),
            teams: w.teams.clone(),
            packs: w.packs.clone(),
            world: Some(world.clone()),
            region: None,
        })
    }

    fn scene<'a>(
        env: Env<'a>,
        level: Term<'a>,
        players: Vec<Term<'a>>,
        region: Option<ResourceArc<Region>>,
    ) -> NifResult<Around> {
        let players = players
            .into_iter()
            .map(mob_section_level::player)
            .collect::<NifResult<Vec<_>>>()?;
        let teams = match level.map_get(atoms::teams()) {
            Ok(t) => decode_teams(t)?,
            Err(_) => None,
        };
        // An oracle scene's raids (VMC-044e5): active ones at these
        // centres, for `getRaidAt`; `{x, y, z, groups_spawned,
        // between_waves, status}` gives its waves and status
        // (VMC-044e6), and a map its captains too (VMC-044e3).
        let mut raids = Vec::new();
        if let Ok(entries) = level.map_get(atoms::raids()) {
            for (n, entry) in entries.decode::<Vec<Term>>()?.into_iter().enumerate() {
                let mut id = [0u8; 16];
                id[15] = n as u8 + 1;
                raids.push(scene_raid(env, id, entry)?);
            }
        }
        Ok(Around {
            owner: env.pid(),
            level: LevelEnv::decode(level)?,
            pushers: pushers(&players, teams.as_deref()),
            players: players.into(),
            sections: Arc::default(),
            loot: None,
            raids,
            teams,
            packs: Default::default(),
            world: None,
            region,
        })
    }
}

/// A section's turns to take, its terms read.
pub(crate) struct Turns {
    res: ResourceArc<MobSectionRes>,
    tick: Option<i64>,
    /// The simulated chunks; None: every one.
    mask: Option<u64>,
    random: i64,
    extras: Extras,
}

impl Turns {
    pub(crate) fn decode(
        res: ResourceArc<MobSectionRes>,
        tick: Option<i64>,
        mask: Term,
        random: i64,
        extra: Term,
    ) -> NifResult<Turns> {
        let all = mask.decode::<Atom>().ok() == Some(atoms::all());
        Ok(Turns {
            res,
            tick,
            mask: if all { None } else { Some(mask.decode()?) },
            random,
            extras: extras(extra)?,
        })
    }

    /// Takes them over the group's `world`; calls nothing of the BEAM's that
    /// needs a process, so any thread may.
    pub(crate) fn take(self, world: &ResourceArc<MobWorldRes>) -> NifResult<Turned> {
        take_turns(self, Around::of(world)?, None)
    }
}

/// What a section's turns did (see the module docs), its terms still to make.
#[derive(Default)]
pub(crate) struct Turned {
    random: i64,
    moved: Vec<u8>,
    changes: Vec<Change>,
    cues: Vec<u8>,
    visited: Vec<Visited>,
    crammed: Vec<([u8; 16], usize)>,
    /// The POI tickets its villagers hold now; None where none took a turn.
    claims: Option<Vec<Claim>>,
}

struct Change {
    id: i32,
    row: Option<Value>,
    events: Value,
    effects: Value,
    outside: Option<Vec3>,
}

struct Visited {
    id: i32,
    at: Vec3,
    row: Value,
    events: Value,
}

impl Turned {
    pub(crate) fn encode(self, env: Env) -> NifResult<Term> {
        let mut changes = Vec::with_capacity(self.changes.len());
        for c in &self.changes {
            let row = match &c.row {
                Some(row) => mob_term::encode(env, row)?,
                None => rustler::types::atom::nil().encode(env),
            };
            let events = mob_term::encode(env, &c.events)?;
            let effects = mob_term::encode(env, &c.effects)?;
            changes.push((c.id, row, events, effects, c.outside).encode(env));
        }
        let mut visited = Vec::with_capacity(self.visited.len());
        for v in &self.visited {
            let row = mob_term::encode(env, &v.row)?;
            visited.push((v.id, v.at, row, mob_term::encode(env, &v.events)?).encode(env));
        }
        let crammed: Vec<(Term, usize)> = self
            .crammed
            .iter()
            .map(|(uuid, n)| (crate::binary(env, uuid).to_term(env), *n))
            .collect();
        let moved = crate::bytes(env, self.moved);
        let cues = crate::bytes(env, self.cues);
        let did = (moved, changes, cues, visited, crammed, self.claims);
        Ok((self.random, did).encode(env))
    }
}

/// The blocks of a scene within a box.
type SceneView<'t> = &'t dyn Fn(&Aabb) -> NifResult<View<SnapshotArc>>;

fn tick_section<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    source_term: Term<'a>,
    tick: Option<i64>,
    mask: Term<'a>,
    random: i64,
    extra: Term<'a>,
) -> NifResult<Term<'a>> {
    let turns = Turns::decode(res, tick, mask, random, extra)?;
    match source(source_term)? {
        Source::World(world) => turns.take(&world)?,
        Source::Scene {
            view,
            level,
            players,
            region,
        } => {
            let around = Around::scene(env, level, players, region)?;
            let view = |b: &Aabb| physics_nif::owned_view(view, physics_nif::facts()?, b);
            take_turns(turns, around, Some(&view))?
        }
    }
    .encode(env)
}

fn take_turns(turns: Turns, around: Around, scene: Option<SceneView>) -> NifResult<Turned> {
    let rules = ms::rules()?;
    let physics = physics_nif::facts()?;
    let families = ms::families(&rules)?;
    let Turns {
        res,
        tick,
        mask,
        random,
        mut extras,
    } = turns;
    let Around {
        owner,
        level: env_level,
        players,
        pushers,
        sections,
        loot,
        raids,
        teams,
        packs,
        world: group,
        region: scene_region,
    } = around;

    let mut guard = ms::owned_by(owner, &res)?;
    let inner = &mut *guard;
    let key = inner.section.section;
    let in_mask = |chunk: (i32, i32)| {
        let Some(mask) = mask else {
            return true;
        };
        let (lx, lz) = (chunk.0 - key.0 * 8, chunk.1 - key.1 * 8);
        (0..8).contains(&lx) && (0..8).contains(&lz) && mask & (1u64 << (lz * 8 + lx)) != 0
    };
    // Riders whose vehicle never came stand alone (VMC-044e4).
    valimc_core::mobs::riding::stand_alone(&mut inner.section);
    let natives: Vec<i32> = inner
        .section
        .slots()
        .filter(|(_, s)| in_mask(s.chunk) && (tick.is_none() || s.ticked != tick) && !s.pending)
        .filter(|(id, _)| {
            extras
                .only
                .as_ref()
                .is_none_or(|only| only.binary_search(id).is_ok())
        })
        .map(|(id, _)| id)
        .collect();
    // A stack ticks whole, as its vehicle does (`tickPassenger`).
    let mut natives = stacks(&inner.section, natives, tick);
    if scene.is_none() && !natives.is_empty() {
        sync(&mut inner.resident, key, &sections)?;
        let changed = std::mem::take(&mut inner.resident.changed);
        inner.section.wake(&changed);
        natives = inner.section.turning(natives, tick);
    }
    if natives.is_empty() {
        return Ok(Turned {
            random,
            ..Turned::default()
        });
    }
    // The POI claims (`World.pois`): this section's villagers' and its
    // siblings' as they keep them.
    let mut pois = std::mem::take(&mut extras.pois);
    merge(
        &mut pois,
        &valimc_core::mobs::ai::pois::store_claims(
            rules.facts,
            inner.section.slots().map(|(_, s)| &s.mob),
            &env_level.dimension,
        ),
    );
    let mut held: Vec<i32> = Vec::new();
    held.extend(extras.holding.iter().filter_map(|u| inner.section.id_of(u)));
    for s in sections.iter() {
        if s.key != key
            && let Some(native) = &s.native
            && native.noted.load(Ordering::Acquire)
        {
            let notes = native.notes.lock().map_err(|_| bad())?;
            merge(&mut pois, &notes.claims);
            // Not those of a section that has stopped ticking.
            let (noted, by) = &notes.held;
            if !by.is_empty() && noted.zip(tick).is_none_or(|(n, now)| now - n <= 1) {
                held.extend(by.iter().filter_map(|u| inner.section.id_of(u)));
            }
        }
    }
    // The mobs of the sections around are here for the tick
    // (`section::guests`); after it they go back (`finish_out`).
    let guests = take_in(
        owner,
        &mut inner.section,
        &natives,
        &sections,
        &extras.still,
    );
    let mut present: Vec<i32> = natives.clone();
    present.extend(guests.iter().map(|g| g.id));
    present.sort_unstable();
    let guest = |id: i32| guests.binary_search_by_key(&id, |g| g.id).is_ok();
    // A dragon's arena: its owner's, with the native mobs of the group's
    // other sections it may touch.
    let dragon = natives
        .iter()
        .any(|id| inner.section.get(*id).is_some_and(|s| tick::dragon(&s.mob)))
        .then(|| {
            let mut dw = extras.dragon.take().unwrap_or_default();
            for s in sections.iter() {
                if s.key == key {
                    continue;
                }
                if let Some(other) = s.native.as_ref().and_then(|n| ms::sibling(n)) {
                    dw.others.extend(dragon_targets(&rules, &other.section));
                }
            }
            dw.flame_uuid = fresh_uuid();
            dw
        });
    let region = scene_region.or_else(|| {
        sections
            .iter()
            .find(|s| s.key == key)
            .map(|s| s.region.clone())
    });

    let side = |uuid: &[u8; 16]| teams.as_ref().map_or(Side::default(), |t| t.side(uuid));
    // Every mob present in id order, then the solids that take no turn.
    let mut order: Vec<Entrant> = Vec::with_capacity(present.len());
    let mut bodies = Vec::with_capacity(present.len());
    let mut colliders: Vec<(usize, Option<Aabb>)> = Vec::new();
    let travel = valimc_core::physics::cells::CellMap::default();
    for &id in &present {
        let i = order.len();
        let mob = &inner.section.get(id).ok_or_else(bad)?.mob;
        let ty = rules.of(&mob.body.entity_type).ok_or_else(bad)?;
        // Its whole input is built at its own step.
        bodies.push(kernel::Mob {
            side: side(&mob.uuid),
            ..tick::kernel_body(&rules, &families, ty, mob)
        });
        if let Some(b) = families
            .kinds
            .kind(ty.id)
            .and_then(|kind| kind.collider(&mob.body, mob.position))
        {
            colliders.push((i, Some(aabb6(b))));
        }
        order.push(if guest(id) {
            Entrant::Guest(id)
        } else {
            Entrant::Native(id)
        });
    }
    let reach = {
        let boxes: Vec<Aabb> = bodies
            .iter()
            .map(|m| {
                let [x, y, z] = m.position;
                let (w, h) = (m.size.width / 2.0, m.size.height);
                Aabb::new([x - w, y, z - w], [x + w, y + h, z + w])
            })
            .collect();
        physics_nif::union(&boxes).map(|b| b.inflate(66.0))
    };
    // The players its mobs may touch, and those that stand in it with whom
    // they touch: their places among all, and their boxes.
    let [x, z] = [key.0, key.1].map(|k| (k * 128) as f64);
    let (touching, pushers): (Vec<usize>, Vec<Pusher>) = pushers
        .iter()
        .enumerate()
        .filter(|(_, p)| {
            let b = &p.bbox;
            reach.is_some_and(|reach| b.intersects(&reach))
                || b.min[0] < x + 136.0
                    && b.max[0] > x - 8.0
                    && b.min[2] < z + 136.0
                    && b.max[2] > z - 8.0
        })
        .unzip();
    // The group's native solids within reach that take no turn here.
    if let Some(reach) = reach {
        let mut add = |section: &MobSection| {
            for (id, slot) in section.slots() {
                if present.binary_search(&id).is_ok() {
                    continue;
                }
                let mob = &slot.mob;
                let Some(ty) = rules.of(&mob.body.entity_type) else {
                    continue;
                };
                let Some(b) = families
                    .kinds
                    .kind(ty.id)
                    .and_then(|kind| kind.collider(&mob.body, mob.position))
                    .map(aabb6)
                else {
                    continue;
                };
                if !b.intersects(&reach) {
                    continue;
                }
                let attributes = tick::travel_attributes(&rules, ty, mob);
                let mut m = tick::kernel_input(
                    &rules,
                    &families,
                    ty,
                    mob,
                    attributes,
                    valimc_core::mobs::living::mob::alive(&mob.body.mob),
                );
                fix(&mut m);
                colliders.push((bodies.len(), Some(b)));
                bodies.push(m);
                order.push(Entrant::Fixed);
            }
        };
        if inner.section.solids() > 0 {
            add(&inner.section);
        }
        // (Its reach ends inside the sections beside it.)
        for s in sections.iter() {
            if s.key == key || !near(s.key, key) {
                continue;
            }
            if let Some(native) = &s.native
                && let Some(other) = ms::beside(owner, native).filter(|o| o.section.solids() > 0)
            {
                add(&other.section);
            }
        }
    }

    // The blocks: the section's resident view, or the scene's.
    let scene_owned;
    let view: &View<SnapshotArc> = match scene {
        None => sync(&mut inner.resident, key, &sections)?,
        Some(blocks) => {
            let region_box = physics_nif::union(
                &bodies
                    .iter()
                    .map(|m| {
                        let p = m.position;
                        let half = m.size.width / 2.0 + 2.0;
                        Aabb::new(
                            [p[0] - half, p[1] - 2.0, p[2] - half],
                            [p[0] + half, p[1] + m.size.height + 2.0, p[2] + half],
                        )
                        .expand_towards(m.velocity)
                    })
                    .collect::<Vec<_>>(),
            )
            .ok_or_else(bad)?;
            scene_owned = blocks(&region_box)?;
            &scene_owned
        }
    };

    // The level: the group's scalars and this section's extras.
    let mut env_level = env_level;
    if let Some(knots) = extras.knots {
        env_level.knots = knots;
    }
    env_level.hives = std::mem::take(&mut extras.hives);
    if let Some(goals) = extras.goals {
        env_level.goals = goals;
    }
    let mut parts = LevelParts {
        env: env_level,
        moving: Moving {
            events: extras.events,
            pois,
            located: {
                let mut kept = std::mem::take(&mut inner.located);
                kept.extend(extras.located);
                kept
            },
            vibrations: extras.vibrations,
            loot_seeds: extras.loot_seeds.into_iter().collect(),
            crossbow_sounds: inner.crossbow_sounds,
            chests: Chests {
                views: extras.chests,
                ..Chests::default()
            },
        },
        loot,
    };

    let ctx = ms::ctx(&rules)?;
    let holders = lead_holders(&ctx, &inner.section, &natives, &players, key, &sections);

    // Each native mob's fallback where its turn may need one.
    let kept: std::collections::HashSet<i32> = natives
        .iter()
        .copied()
        .filter(|id| {
            inner
                .section
                .get(*id)
                .is_some_and(|s| keeps(&inner.section, view, &s.mob))
        })
        .collect();
    let mut state = Tick::begin(&mut inner.section, order, tick, |id| kept.contains(&id));
    let border = parts.env.border.map(|b| (b[0], b[1], b[2], b[3]));
    let mut ticker = Ticker::new(bodies);
    for (i, b) in colliders {
        ticker.collider(i, ticker.current[i].position, b);
    }

    let fast_lava = *parts.env.attributes.fast_lava.at(|| None);
    let world = World {
        source: view,
        facts: physics,
        border: crate::player::border(border),
        entities: &extras.solids,
        fast_lava,
    };
    let tw = TurnWorld {
        rules: &rules,
        motion: &families,
        kinds: families.kinds,
        world: &world,
        players: &pushers[..],
        mob_griefing: parts.env.rules.mob_griefing,
        crowd: kernel::Crowd {
            boats: &extras.solids,
            carts: &extras.carts,
        },
        travel: std::cell::RefCell::new(travel),
        dragon: dragon.as_ref(),
    };
    let mut section_env = ms::section_env(&rules, region.as_deref(), view, &parts.env);
    section_env.around = &sections;
    let air = AirWhereUnreadable(view);
    let blocks = parts.env.blocks(view, &air);
    let random = LegacyRandom::from_state(random as u64).ok_or_else(bad)?;
    let locator = parts.env.locate.map(mob_section_level::FixedLocator);
    let mut level = parts.env.level(blocks, &section_env, rules.facts, random)?;
    parts.moving.give(&mut level);
    level.boats = std::mem::take(&mut extras.boats);
    level.packs = packs;
    level.raids = raids;
    level.teams = teams;
    level.loot = parts.loot.as_deref();
    level.locator = locator
        .as_ref()
        .map(|l| l as &dyn valimc_core::mobs::level::Locator);
    // `AI.prepare/2` over the level random: the mobs' minds, the sensing of
    // every mob, the brain mobs' reactions.
    let uuids: Vec<[u8; 16]> = players.iter().map(|p| p.uuid).collect();
    let mut ai = {
        let turning = &state.turns;
        let mobs = inner.section.mobs_mut(|id| turning.contains_key(&id));
        SectionAi::begin(ctx, &mut level, players, extras.items, mobs, &guest)
    };
    ai.sensing.holders = holders;
    // (Guests and those that move away are within this too.)
    ai.sensing
        .around([x - 64.0, z - 64.0, x + 192.0, z + 192.0]);
    for id in held {
        if let Some(slot) = inner.section.get_mut(id) {
            let held = Effect::Own {
                mob: slot.mob.uuid,
                change: Box::new(leash::Held),
            };
            ai.change_other(&held, &mut slot.mob, id);
        }
    }
    state.run(&mut inner.section, &tw, &mut ai, &mut ticker);
    drop(ai);
    let max = parts.env.rules.max_cramming;
    let crammed = state.crammed_players(&tw, max, &inner.section, &ticker, |p| {
        let cell = |v: f64| (v.floor() as i32) >> 7;
        (cell(p[0]), cell(p[2])) == key
    });
    let random = level.random.seed as i64;
    // Its own packs: those of sections ticking beside it are theirs.
    let packs = std::mem::take(&mut level.packs);
    if let Some(world) = group.filter(|_| packs.changed()) {
        world.inner.lock().map_err(|_| bad())?.packs.learn(packs);
    }
    inner.section.raid_notes.append(&mut level.raid_notes);
    if let Some(tick) = tick {
        // An animal looks for its owner as its goals start, not every tick.
        inner.missed.retain(|_, at| tick - *at < 40);
        let missed = level.missed.take();
        inner.missed.extend(missed.into_iter().map(|u| (u, tick)));
    }
    let held = (tick, std::mem::take(&mut level.held_notes));
    parts.moving.keep(&mut level);
    drop(level);
    keep_located(inner, &mut parts.moving);
    let told = state.part(&mut inner.section, &ticker);
    let velocities = ticker.finish(&pushers[..]);
    let ears = scene.is_none().then_some(&parts.env.ears[..]);
    // Those that got on a guest go where it stands, so it leaves after.
    let void = parts.env.min_y as f64 - 64.0;
    let steps = tick::finish(&mut inner.section, state, &velocities, void);
    let out = finish_out(
        &rules,
        &mut inner.section,
        steps,
        region.as_deref(),
        ears,
        Visit {
            owner,
            guests,
            told,
            sections: &sections,
        },
    )?;
    // The claims its villagers hold, which its siblings' ticks read.
    let claims = valimc_core::mobs::ai::pois::store_claims(
        rules.facts,
        inner.section.slots().map(|(_, s)| &s.mob),
        &parts.env.dimension,
    );
    let noted = !claims.is_empty() || !held.1.is_empty();
    let tickets = |(p, n): (&[i32; 3], &i32)| ((p[0], p[1], p[2]), *n);
    let ours = claims.iter().map(tickets).collect();
    *res.notes.lock().map_err(|_| bad())? = ms::Notes { claims, held };
    res.noted.store(noted, Ordering::Release);
    let crammed = crammed
        .into_iter()
        .map(|(p, n)| (uuids[touching[p]], n))
        .collect();
    Ok(Turned {
        random,
        crammed,
        claims: Some(ours),
        ..out
    })
}

/// The guests of a tick after its turns, in id order: what was seen of each
/// (`Tick::part`), and where they live.
struct Visit<'s> {
    owner: LocalPid,
    guests: Vec<Guest>,
    told: Vec<(i32, Vec<Event>)>,
    sections: &'s [WorldSection],
}

/// Whether section `a` is `b` or beside it.
fn near(a: (i32, i32), b: (i32, i32)) -> bool {
    (a.0 - b.0).abs() <= 1 && (a.1 - b.1).abs() <= 1
}

/// Takes in the mobs of the sections beside `section` that are around its
/// turning mobs `natives`, in id order; those of a section of `still` as
/// copies.
fn take_in(
    owner: LocalPid,
    section: &mut MobSection,
    natives: &[i32],
    sections: &[WorldSection],
    still: &[(i32, i32)],
) -> Vec<Guest> {
    let mut guests = Vec::new();
    if sections.len() < 2 {
        return guests;
    }
    let (x, z) = section.section;
    let reach = Reach::of(section, natives);
    for (number, s) in sections.iter().enumerate() {
        if s.key == (x, z) || !near(s.key, (x, z)) {
            continue;
        }
        let Some(mut home) = s.native.as_ref().and_then(|n| ms::beside(owner, n)) else {
            continue;
        };
        let copy = still.contains(&s.key);
        section.take_in(&mut home.section, number, &reach, copy, &mut guests);
    }
    guests.sort_unstable_by_key(|g| g.id);
    guests
}

/// Sends the guests home: `{id, position, row, events}` of each that changed,
/// for its section's owner.
fn send_home(
    rules: &Rules,
    section: &mut MobSection,
    visit: Visit,
    hear: &mut dyn FnMut(&mut Vec<Event>, bool),
) -> Vec<Visited> {
    let mut out = Vec::new();
    let mut homes: HashMap<usize, Option<std::sync::MutexGuard<ms::Inner>>> = HashMap::new();
    for (guest, (id, mut events)) in visit.guests.iter().zip(visit.told) {
        debug_assert_eq!(guest.id, id);
        if !guest.copy
            && (section.guest_changed(id) || !events.is_empty())
            && let Some(slot) = section.peek_kept(id)
        {
            hear(&mut events, slot.mob.body.silent());
            let row = ms::row(rules, slot, false);
            let [x, y, z] = slot.mob.position;
            out.push(Visited {
                id,
                at: (x, y, z),
                row,
                events: ms::events_value(rules, &events),
            });
        }
        let home = homes.entry(guest.home).or_insert_with(|| {
            let native = visit.sections[guest.home].native.as_ref()?;
            ms::beside(visit.owner, native)
        });
        let home = home.as_mut().map(|h| &mut h.section);
        section.send_home(home, guest, &visit.guests);
    }
    section.close();
    out
}

/// The holders of the turning mobs' leads that are mobs of the group's other
/// sections (VMC-043n4, `Sensing::holders`), as those hold them now. One in
/// none of them is gone, unless a section could not be read or the one it was
/// last seen in is not loaded.
fn lead_holders(
    ctx: &think::Ctx,
    section: &MobSection,
    natives: &[i32],
    players: &[SensedPlayer],
    key: (i32, i32),
    sections: &[WorldSection],
) -> Vec<([u8; 16], Option<SensedMob<Extra>>)> {
    let mut out: Vec<([u8; 16], Option<SensedMob<Extra>>)> = Vec::new();
    if sections.is_empty() {
        return out;
    }
    for &id in natives {
        let Some(mob) = section.get(id).map(|s| &s.mob.body.mob) else {
            continue;
        };
        let Some(lead) = &mob.leash else { continue };
        // A saved lead does not say whether its uuid is a player's.
        let uuid = match lead.holder {
            LeashHolder::Mob(uuid) => uuid,
            LeashHolder::Player(uuid)
                if lead.restored && !players.iter().any(|p| p.uuid == uuid) =>
            {
                uuid
            }
            _ => continue,
        };
        if section.id_of(&uuid).is_some() || out.iter().any(|(u, _)| *u == uuid) {
            continue;
        }
        let mut unread = false;
        let row = sections
            .iter()
            .filter(|s| s.key != key)
            .filter_map(|s| s.native.as_ref())
            .find_map(|native| {
                let Some(other) = ms::sibling(native) else {
                    unread = true;
                    return None;
                };
                let id = other.section.id_of(&uuid)?;
                think::sensed(ctx, id, &other.section.get(id)?.mob)
            });
        let away = mob.home.as_ref().is_some_and(|home| {
            let at = (home.center[0] >> 7, home.center[2] >> 7);
            !sections.iter().any(|s| s.key == at)
        });
        if row.is_some() || unread || away {
            out.push((uuid, row));
        }
    }
    out
}

/// The mobs that tick of `ids` (in order), whole stacks (VMC-044e4): a
/// passenger ticks when its stack's vehicle does, whatever chunk it is in.
fn stacks(section: &MobSection, ids: Vec<i32>, tick: Option<i64>) -> Vec<i32> {
    use valimc_core::mobs::riding;
    let roots: std::collections::BTreeSet<i32> = ids
        .iter()
        .copied()
        .filter(|&id| riding::root(section, id) == id)
        .collect();
    let mut out: std::collections::BTreeSet<i32> = roots.clone();
    for &r in &roots {
        out.extend(
            riding::indirect_passengers(section, r)
                .into_iter()
                .filter(|p| {
                    section
                        .get(*p)
                        .is_some_and(|s| (tick.is_none() || s.ticked != tick) && !s.pending)
                }),
        );
    }
    // The riders of what is not a mob tick when it does (VMC-046a2).
    let mounts = section.mounts().filter(|(_, m)| m.ticks);
    for (id, _) in mounts {
        out.extend(
            riding::indirect_passengers(section, id)
                .into_iter()
                .filter(|p| {
                    section
                        .get(*p)
                        .is_some_and(|s| (tick.is_none() || s.ticked != tick) && !s.pending)
                }),
        );
    }
    out.into_iter().collect()
}

/// The bosses never travel through portals (`canUsePortal`).
const BOSSES: [&str; 2] = ["minecraft:ender_dragon", "minecraft:wither"];

/// The end of a tick of these `steps`: `(moved, changes, cues)` (see the module docs), its
/// `mobs::cue`s packed for the players at `ears`, or without those left
/// among each mob's events. A mob that
/// touched a portal renews its cooldown, or, off cooldown, tells its owner
/// `{:portal, kind, cell}` among its effects.
fn finish_out(
    rules: &Rules,
    section: &mut MobSection,
    steps: Vec<tick::Step>,
    region: Option<&Region>,
    ears: Option<&[[f64; 3]]>,
    visit: Visit,
) -> NifResult<Turned> {
    let physics = physics_nif::facts()?;
    let mut cues: Vec<u8> = Vec::new();
    // Packs the cues among `events` for the players near, a silent mob's
    // sounds left out.
    let mut hear = |events: &mut Vec<Event>, quiet: bool| {
        let Some(ears) = ears else { return };
        events.retain(|e| match e {
            Event::Cue(cue) => {
                let still = quiet && matches!(cue, Cue::Sound(_));
                if !still && cue.heard(ears) {
                    cue.pack(ms::seed(), &mut cues);
                }
                false
            }
            _ => true,
        });
    };
    let visited = send_home(rules, section, visit, &mut hear);
    // Portal sweeps read the section's own blocks: none where it holds no
    // portal (VMC-081j).
    let store = match region {
        Some(r) => Some(r.store.lock().map_err(|_| bad())?)
            .filter(|s| s.cells.may_hold(valimc_core::cell_count::PORTAL)),
        None => None,
    };
    let mut moved: Vec<u8> = Vec::with_capacity(steps.len() * 77);
    let mut changes = Vec::new();
    for mut step in steps {
        let quiet = section
            .peek_kept(step.id)
            .is_some_and(|slot| slot.mob.body.silent());
        hear(&mut step.events, quiet);
        let slot = section.peek_kept(step.id).ok_or_else(bad)?;
        let Some(ty) = rules.of(&slot.mob.body.entity_type) else {
            continue;
        };
        let mut effects: Vec<Value> = step
            .effects
            .iter()
            .filter_map(|e| ms::effect(rules, e))
            .collect();
        // Portals it met on its way (`EntityPortals.contacts/4`). A stack
        // of mobs takes none (VMC-044e4: vanilla carries a vehicle's
        // passengers through; a passenger alone never goes); players go
        // with theirs (VMC-046c2).
        let riding = &slot.mob.body.mob.riding;
        let stacked = riding.is_passenger() || riding.passengers.iter().any(|p| !p.player);
        let mut quiet = step.quiet && ears.is_some();
        if let Some(store) = store.as_ref().filter(|_| !stacked)
            && valimc_core::mobs::living::mob::alive(&slot.mob.body.mob)
            && !BOSSES.contains(&slot.mob.body.entity_type.as_str())
        {
            let touch = tick::portal_touch(
                rules.facts,
                physics,
                (ty.facts.width, ty.facts.height),
                step.from,
                slot.mob.position,
                |cells| {
                    cells
                        .iter()
                        .map(|c| store.get(c[0], c[1], c[2]).ok())
                        .collect()
                },
            );
            if let Some((kind, cell)) = touch {
                quiet = false;
                if slot.mob.body.portal_cooldown > 0 {
                    slot.mob.body.portal_cooldown = valimc_core::mobs::tick::PORTAL_COOLDOWN;
                } else {
                    effects.push(Value::tuple([
                        Value::atom("portal"),
                        Value::atom(kind.name()),
                        Value::ivec3([cell[0].into(), cell[1].into(), cell[2].into()]),
                    ]));
                }
            }
        }
        slot.quiet = quiet;
        if step.moved && !step.outside {
            let b = &slot.mob.body;
            moved.extend_from_slice(&step.id.to_be_bytes());
            for v in slot.mob.position {
                moved.extend_from_slice(&v.to_be_bytes());
            }
            for v in [b.yaw, b.pitch, b.head_yaw] {
                moved.extend_from_slice(&v.to_be_bytes());
            }
            for v in b.velocity {
                moved.extend_from_slice(&v.to_be_bytes());
            }
            moved.push(b.on_ground as u8);
        }
        let row_changed = slot
            .row
            .as_ref()
            .is_none_or(|k| !k.matches(rules, ty, &slot.mob))
            || !slot
                .shown
                .as_ref()
                .is_some_and(|s| publish::shows(rules, ty, &slot.mob, s));
        if row_changed || step.outside || !step.events.is_empty() || !effects.is_empty() {
            changes.push(Change {
                id: step.id,
                row: (row_changed || step.outside).then(|| ms::row(rules, slot, false)),
                events: ms::events_value(rules, &step.events),
                effects: Value::List(effects),
                outside: step.outside.then(|| {
                    let p = step.route;
                    (p[0], p[1], p[2])
                }),
            });
        }
    }
    drop(store);
    Ok(Turned {
        moved,
        changes,
        cues,
        visited,
        ..Turned::default()
    })
}

// ----------------------------------------------------------------- ageing

/// The timers of the section's native mobs for this game tick
/// (`Store.age_chunks/5`'s, `tick::age`): `budget` the ticks owed by chunk
/// `[{{cx, cz}, ticks}]`, or a mask of the chunks that owe one; `min_y` the dimension's bottom. `[{id, row | nil,
/// events, done}]` for each mob with a new row, events, or whose death
/// animation ended or that fell 64 below the world (`done`).
#[rustler::nif]
fn mob_section_age_tick<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    tick: Option<i64>,
    budget: Term<'a>,
    min_y: f64,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let mut inner = ms::owned(env, &res)?;
    let owed = match budget.decode::<u64>() {
        Ok(mask) => Owed::One {
            at: inner.section.section,
            mask,
        },
        Err(_) => Owed::Each(
            budget
                .decode::<Vec<((i32, i32), u32)>>()?
                .into_iter()
                .collect(),
        ),
    };
    let told = aged(&rules, &mut inner, &owed, (tick, min_y)).ok_or_else(bad)?;
    let told: Vec<_> = told
        .iter()
        .map(|t| t.encode(env))
        .collect::<NifResult<_>>()?;
    Ok(told.encode(env))
}

/// The sections whose timers one thread runs as fast as another starts.
const AGED: usize = 40;

/// `mob_section_age_tick` for the sections of a group, each with the mask of
/// its chunks that owe a tick (VMC-100): what it tells, by a section's place in
/// `sections`, of those only where it tells anything.
#[rustler::nif(schedule = "DirtyCpu")]
fn mob_sections_age<'a>(
    env: Env<'a>,
    sections: Vec<(ResourceArc<MobSectionRes>, u64)>,
    tick: Option<i64>,
    min_y: f64,
) -> NifResult<Vec<(usize, Vec<Term<'a>>)>> {
    let rules = ms::rules()?;
    // A section's timers touch nothing but its own mobs.
    let owner = env.pid();
    let helpers = Helpers::ask((sections.len() / AGED).saturating_sub(1));
    let told = share(helpers.0, sections.len(), |next| {
        let mut all = Vec::new();
        while let Some(i) = next() {
            let (res, mask) = (&sections[i].0, sections[i].1);
            let mut inner = ms::owned_by(owner, res).ok()?;
            let at = inner.section.section;
            let told = aged(&rules, &mut inner, &Owed::One { at, mask }, (tick, min_y))?;
            if !told.is_empty() {
                all.push((i, told));
            }
        }
        Some(all)
    });
    let told: Option<Vec<_>> = told.into_iter().collect();
    let mut told = told.ok_or_else(bad)?.concat();
    told.sort_unstable_by_key(|(i, _)| *i);
    let encoded = told.iter().map(|(i, told)| {
        let told = told.iter().map(|t| t.encode(env));
        Ok((*i, told.collect::<NifResult<_>>()?))
    });
    encoded.collect()
}

/// What the timers of mob `id` tell: its row where that changed, their events
/// and whether it ends.
#[derive(Clone)]
struct Told {
    id: i32,
    row: Option<Value>,
    events: Value,
    done: bool,
}

impl Told {
    fn encode<'a>(&self, env: Env<'a>) -> NifResult<Term<'a>> {
        let row = match &self.row {
            Some(row) => mob_term::encode(env, row)?,
            None => rustler::types::atom::nil().encode(env),
        };
        let events = mob_term::encode(env, &self.events)?;
        Ok((self.id, row, events, self.done).encode(env))
    }
}

/// The timers of a section for a game tick over a floor: each mob with
/// something to tell; none where a mob is missing.
fn aged(
    rules: &Rules,
    inner: &mut ms::Inner,
    owed: &Owed,
    (tick, min_y): (Option<i64>, f64),
) -> Option<Vec<Told>> {
    let aged = tick::age(&mut inner.section, owed, tick, min_y - 64.0);
    let mut out = Vec::new();
    for a in aged {
        let slot = inner.section.peek_kept(a.id)?;
        let Some(ty) = rules.of(&slot.mob.body.entity_type) else {
            continue;
        };
        let done = a.done || slot.mob.position[1] < min_y - 64.0;
        let row_changed = a.changed
            && (slot
                .row
                .as_ref()
                .is_none_or(|k| !k.matches(rules, ty, &slot.mob))
                || !slot
                    .shown
                    .as_ref()
                    .is_some_and(|s| publish::shows(rules, ty, &slot.mob, s)));
        if !(row_changed || done || !a.events.is_empty()) {
            continue;
        }
        out.push(Told {
            id: a.id,
            row: row_changed.then(|| ms::row(rules, slot, false)),
            events: ms::events_value(rules, &a.events),
            done,
        });
    }
    Some(out)
}

/// Where redstone's entity contacts see a mob: one whose move out waits is
/// where its store still holds it.
fn contact_at(slot: &valimc_core::mobs::section::Slot) -> [f64; 3] {
    match (&slot.before, slot.start) {
        (Some(before), _) if slot.pending => before.0.position,
        (_, Some(start)) if slot.pending => start,
        _ => slot.mob.position,
    }
}

/// A mob's box as redstone's entity contacts see it (`Redstone.entity_box/1`):
/// its type's where its store holds it; none for a marker.
fn contact_box(rules: &Rules, slot: &valimc_core::mobs::section::Slot) -> Option<[f64; 6]> {
    let ty = rules.of(&slot.mob.body.entity_type)?;
    let [x, y, z] = contact_at(slot);
    // `isIgnoringBlockTriggers` of a marker.
    if valimc_core::mobs::ambient::armor_stand::marker(&slot.mob.body) {
        return None;
    }
    let [width, height, _] = living_body::dimensions(rules, ty, &slot.mob.body);
    let half = width / 2.0;
    Some([x - half, y, z - half, x + half, y + height, z + half])
}

/// Whether a box's cells, less 1e-5 each way, hold a contact block
/// (`cell_count::CONTACT`) of one of `stores`, or are of one that does not
/// count them.
fn touches(stores: &CellMap<(i32, i32), &ColumnStore>, size: i32, b: &[f64; 6]) -> bool {
    let lo = |v: f64| (v + 1.0e-5).floor() as i32;
    let hi = |v: f64| (v - 1.0e-5).floor() as i32;
    let (xs, ys, zs) = (
        lo(b[0])..=hi(b[3]),
        lo(b[1])..=hi(b[4]),
        lo(b[2])..=hi(b[5]),
    );
    let chunks = |r: &std::ops::RangeInclusive<i32>| (r.start() >> 4)..=(r.end() >> 4);
    chunks(&xs).any(|cx| {
        chunks(&zs).any(|cz| {
            let region = (cx.div_euclid(size), cz.div_euclid(size));
            stores.get(&region).is_some_and(|store| {
                store.may_touch(CONTACT, (cx, cz), xs.clone(), ys.clone(), zs.clone())
            })
        })
    })
}

/// The chunks a mob may touch a contact block of `stores` from: those that hold
/// one and those within two of them, for no mob is wider than four chunks. None
/// where a store does not count them.
fn near_contacts(stores: &CellMap<(i32, i32), &ColumnStore>) -> Option<CellSet<(i32, i32)>> {
    let mut near = CellSet::default();
    for store in stores.values() {
        for (x, z) in store.chunks_with(CONTACT)? {
            near.extend((-2..=2).flat_map(|dx| (-2..=2).map(move |dz| (x + dx, z + dz))));
        }
    }
    Some(near)
}

/// The sections whose mobs one thread looks at as fast as another starts.
const LOOKED: usize = 40;

/// The mobs of a group's sections (`{its mobs | nil, its region}`) as
/// redstone's entity contacts see them, those only that touch a contact block
/// (VMC-100): `[{count, packed}]` by section, each mob `<<min x, y, z, max x,
/// y, z :: float-64, 1>>` as the rules' context packs an entity.
#[rustler::nif(schedule = "DirtyCpu")]
fn mobs_contacts<'a>(
    env: Env<'a>,
    sections: Vec<(Option<ResourceArc<MobSectionRes>>, ResourceArc<Region>)>,
) -> NifResult<Vec<(usize, rustler::Binary<'a>)>> {
    let rules = ms::rules()?;
    let guards = sections
        .iter()
        .map(|(_, region)| {
            region
                .store
                .lock()
                .map_err(|_| ms::fail(crate::atoms::poisoned()))
        })
        .collect::<NifResult<Vec<_>>>()?;
    let size = guards.first().map_or(1, |g| g.chunk_size);
    let stores: CellMap<(i32, i32), &ColumnStore> = guards
        .iter()
        .filter(|g| g.cells.may_hold(CONTACT))
        .map(|g| {
            let (x, z) = g.chunk_min;
            ((x.div_euclid(size), z.div_euclid(size)), &**g)
        })
        .collect();
    let near = near_contacts(&stores);
    let held: Vec<(usize, &ResourceArc<MobSectionRes>)> = sections
        .iter()
        .enumerate()
        .filter_map(|(i, (mobs, _))| Some((i, mobs.as_ref()?)))
        .filter(|_| !stores.is_empty())
        .collect();
    // They only read, so they look on as many threads as there is work for.
    let helpers = Helpers::ask((held.len() / LOOKED).saturating_sub(1));
    let met = share(helpers.0, held.len(), |next| {
        let mut met = Vec::new();
        while let Some((i, mobs)) = next().map(|at| held[at]) {
            let inner = ms::read(mobs).ok()?;
            let section = &inner.section;
            let chunks = section.chunks();
            let chunks = chunks.filter(|c| near.as_ref().is_none_or(|near| near.contains(c)));
            let ids = section.in_chunks(chunks).into_iter();
            let boxes = ids.filter_map(|id| contact_box(&rules, section.get(id)?));
            let boxes: Vec<_> = boxes.filter(|b| touches(&stores, size, b)).collect();
            if !boxes.is_empty() {
                met.push((i, boxes));
            }
        }
        Some(met)
    });
    let met: Option<Vec<_>> = met.into_iter().collect();
    let met = met.ok_or_else(|| ms::fail(crate::atoms::poisoned()))?;
    let mut out = vec![(0, crate::bytes(env, Vec::new())); sections.len()];
    for (i, boxes) in met.concat() {
        let mut packed = Vec::with_capacity(boxes.len() * 49);
        for b in &boxes {
            b.iter().for_each(|v| packed.extend(v.to_be_bytes()));
            packed.push(1);
        }
        out[i] = (boxes.len(), crate::bytes(env, packed));
    }
    Ok(out)
}

/// Mob `id`'s row (the store's `NativeBody`) as it is now, on demand.
#[rustler::nif]
fn mob_section_body<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let inner = ms::read(&res)?;
    let slot = inner
        .section
        .get(id)
        .ok_or_else(|| rustler::Error::Term(Box::new(atoms::missing())))?;
    let (idle, lived) = inner.section.counters(slot);
    let mut copy = slot.clone();
    let p = copy.mob.position;
    let row = ms::row(&rules, &mut copy, true);
    Ok((
        (p[0], p[1], p[2]),
        mob_term::encode(env, &row)?,
        idle,
        lived,
    )
        .encode(env))
}

/// An end crystal's destruction: the crystal, `direct` `{uuid, entity_id,
/// position}`, the explosion's direct entity, and the `striker` (`{id,
/// position, height, eligible, attacker}` or nil).
#[derive(rustler::NifTuple)]
struct Shattered<'a> {
    crystal: Term<'a>,
    direct: (Term<'a>, i32, Vec3),
    striker: Option<(i64, Vec3, f64, bool, Term<'a>)>,
}

/// `Actor.crystal_destroyed/6` of the native dragon `id`: an end crystal it
/// may heal from was destroyed over its arena (`arena`, as the
/// tick's `dragon` extra), its level `level` (`RegionData.native_level/2`'s)
/// over the group's sections (`world`): its head hit and a holding dragon's
/// strafe. `{:ok, {nil, events, {position, row}}}`.
#[rustler::nif]
fn mob_section_dragon_crystal<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    world: ResourceArc<MobWorldRes>,
    level: Term<'a>,
    id: i32,
    shattered: Shattered<'a>,
    arena: Term<'a>,
) -> NifResult<Term<'a>> {
    use valimc_core::mobs::boss::dragon::{
        self as dragon, Arena, Player,
        actor::{self, CrystalHit, Striker},
    };
    let rules = ms::rules()?;
    let facts = rules.facts.dragon.as_ref().ok_or_else(bad)?;
    let Shattered {
        crystal,
        direct,
        striker,
    } = shattered;
    let crystal = uuid16(crystal)?;
    let direct = CrystalHit {
        uuid: uuid16(direct.0)?,
        entity_id: direct.1,
        position: [direct.2.0, direct.2.1, direct.2.2],
    };
    let striker = match striker {
        Some((pid, p, height, eligible, attacker)) => Some(Striker {
            player: Player {
                id: pid,
                position: [p.0, p.1, p.2],
                height,
            },
            eligible,
            attacker: ms::attacker(&mob_term::decode(attacker)?)?,
        }),
        None => None,
    };
    let mut dw = dragon_world(arena)?;
    dw.flame_uuid = fresh_uuid();
    let level_env = LevelEnv::decode(level)?;
    let (players, sections) = {
        let w = world.inner.lock().map_err(|_| bad())?;
        (w.players.clone(), w.sections.clone())
    };
    let mut guard = ms::owned(env, &res)?;
    let inner = &mut *guard;
    let key = inner.section.section;
    let region = sections
        .iter()
        .find(|s| s.key == key)
        .map(|s| s.region.clone());
    let view = sync(&mut inner.resident, key, &sections)?;
    let section_env = ms::section_env(&rules, region.as_deref(), view, &level_env);
    let air = AirWhereUnreadable(view);
    let blocks = level_env.blocks(view, &air);
    let level = level_env.level(blocks, &section_env, rules.facts, LegacyRandom { seed: 0 })?;
    let slot = inner
        .section
        .get_mut(id)
        .ok_or_else(|| rustler::Error::Term(Box::new(atoms::missing())))?;
    let height = |x: i64, z: i64| tick::arena_height(&level, x, z);
    let arena = Arena {
        height: &height,
        podium: [0, height(0, 0), 0],
        crystals: dw.crystals,
        crystal_bodies: dw.crystal_bodies,
        mobs: Vec::new(),
        previous_kill: dw.previous_kill,
        flame_uuid: dw.flame_uuid,
    };
    let mut denv = dragon::environment(facts, rules.facts, &level, &slot.mob, &arena, &players);
    let events = actor::crystal_destroyed(
        &rules,
        &mut slot.mob,
        &crystal,
        &direct,
        striker.as_ref(),
        &mut denv,
    );
    let row = ms::row(&rules, slot, false);
    let p = slot.mob.position;
    inner.section.relocate(id);
    Ok((
        atoms::ok(),
        (
            rustler::types::atom::nil(),
            mob_term::encode(env, &ms::events_value(&rules, &events))?,
            ((p[0], p[1], p[2]), mob_term::encode(env, &row)?),
        ),
    )
        .encode(env))
}

/// A POI ticket count: `{{x, y, z}, n}`.
type Claim = ((i32, i32, i32), i32);
