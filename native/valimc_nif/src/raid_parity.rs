//! The `raids` stage's replay (VMC-044e1, parity builds): a `RaidOracle`
//! case's raid run through `valimc_core::mobs::raids` over the case's scene
//! (its blocks, its claimed POIs, its players), with its raiders as the
//! oracle leaves them: where they spawned, never ticked, killed by the
//! scene's first player at the steps the trace names.

use crate::mob_section as ms;
use crate::mob_term;
use crate::raid_world::{healths, op_term, spawnable};
use crate::spawn::{parity::scene_of, world, SPAWN};
use rustler::{Encoder, Env, NifResult, Term};
use std::collections::HashMap;
use valimc_core::mobs::ai::pois;
use valimc_core::mobs::level::Difficulty;
use valimc_core::mobs::raids::{Output, Raid, RaidPlayer, RaidWorld, RaiderKind, Seen, Spot, Uuid};
use valimc_core::spawning::level::{Level, WORLD_SURFACE};
use valimc_core::spawning::rules::World;

/// A scene as a raid reads it: every chunk loaded and ticking.
struct SceneWorld<'w, 'g> {
    world: &'w World<'g>,
    villages: Vec<[i32; 3]>,
    players: Vec<RaidPlayer>,
    difficulty: Difficulty,
    raiders: HashMap<Uuid, Seen>,
    health: HashMap<RaiderKind, f32>,
    ravager: Option<&'w valimc_core::spawning::facts::TypeFacts>,
    snow: Option<u16>,
    flags: &'w valimc_core::flags::BlockFlags,
    made: u128,
}

impl RaidWorld for SceneWorld<'_, '_> {
    fn difficulty(&self) -> Difficulty {
        self.difficulty
    }
    fn loaded(&self, _b: [i32; 3]) -> bool {
        true
    }
    fn village(&self, b: [i32; 3]) -> bool {
        pois::distance_to_village(&self.villages, pois::section(b)) <= 1
    }
    fn entity_ticking(&self, _b: [i32; 3]) -> bool {
        true
    }
    fn area_loaded(&self, _x0: i32, _z0: i32, _x1: i32, _z1: i32) -> bool {
        true
    }
    fn surface(&self, x: i32, z: i32) -> i32 {
        self.world.level.height(WORLD_SURFACE, x, z)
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
    /// The raiders in spawn order: 0, 1, 2...
    fn fresh_uuid(&mut self) -> Uuid {
        let uuid = self.made.to_be_bytes();
        self.made += 1;
        uuid
    }
}

/// A player's uuid by its index in the scene.
fn player_uuid(i: usize) -> Uuid {
    (0x7000_0000_0000_0000_0000_0000_0000_0000u128 + i as u128 + 1).to_be_bytes()
}

fn index_of(uuid: &Uuid) -> u128 {
    u128::from_be_bytes(*uuid)
}

fn difficulty(d: i32) -> Difficulty {
    match d {
        0 => Difficulty::Peaceful,
        1 => Difficulty::Easy,
        2 => Difficulty::Normal,
        _ => Difficulty::Hard,
    }
}

/// One step's input: the raiders killed (by spawn index), the difficulty,
/// the `raids` rule and whether the village's POIs are released after it.
type Step = (Vec<u32>, i32, bool, bool);

/// Replay `RaidOracle` case `case` (its scene, `pois`, players) from raid
/// `record` over `steps`, with `biome` the scene's biome id. Per step
/// `{record | nil, alive, spawns, bar, horns, heroes}`: spawns `{type,
/// index, {x, y, z}, wave, leader, vehicle}` (a rider's ravager's index,
/// else -1), bar operations `{player, op}`, horns
/// `{player, {x, y, z}, seed}`, heroes `{player, amplifier}` (players by
/// index).
#[rustler::nif(schedule = "DirtyCpu")]
fn raid_scene_run<'a>(
    env: Env<'a>,
    case: Term<'a>,
    biome: u16,
    record: Term<'a>,
    steps: Vec<Step>,
) -> NifResult<Term<'a>> {
    let case = crate::worldgen::json_of(case).map_err(crate::raise)?;
    let flags = crate::facts::FLAGS
        .get()
        .ok_or_else(|| crate::raise("block facts not installed".into()))?;
    let (scene, players, environment) = scene_of(&case, biome, flags).map_err(crate::raise)?;
    let facts = SPAWN
        .get()
        .ok_or_else(|| crate::raise("spawn facts not installed".into()))?;
    let rules = ms::rules()?;
    let world = world(&scene, &environment, Vec::new(), Vec::new(), None).map_err(crate::raise)?;
    let pois = (|| -> Result<Vec<[i32; 3]>, String> {
        case.field("pois")?
            .as_array()?
            .iter()
            .map(|p| {
                let p = p.as_array()?;
                Ok([p[0].as_i32()?, p[1].as_i32()?, p[2].as_i32()?])
            })
            .collect()
    })()
    .map_err(crate::raise)?;
    let mut claims: HashMap<[i32; 3], i32> = pois.into_iter().map(|p| (p, 1)).collect();
    let villages = |claims: &HashMap<[i32; 3], i32>| {
        pois::village_sections_of(rules.facts, claims, |p| scene.state(p))
    };
    let mut raid = Raid::from_value(&mob_term::decode(record)?).ok_or(rustler::Error::BadArg)?;
    let mut group = SceneWorld {
        world: &world,
        villages: villages(&claims),
        players: players
            .iter()
            .enumerate()
            .map(|(i, p)| RaidPlayer {
                uuid: player_uuid(i),
                position: p.pos,
                alive: true,
                spectator: p.spectator,
            })
            .collect(),
        difficulty: difficulty(environment.difficulty),
        raiders: HashMap::new(),
        health: healths(&rules),
        ravager: rules
            .of("minecraft:ravager")
            .and_then(|ty| facts.kind(ty.id)),
        snow: rules.facts.blocks.id("snow"),
        flags,
        made: 0,
    };
    let killer = player_uuid(0);
    let player_index = |u: &Uuid| (index_of(u) - index_of(&player_uuid(0))) as i64;
    let mut out_steps = Vec::with_capacity(steps.len());
    // Vanilla's `Raids` drops a stopped raid at its next tick, or at once
    // when the rule stops it: the step after it stopped reads none.
    let mut stopped = false;
    let mut gone = false;
    for (kills, d, rule, release) in steps {
        if gone {
            break;
        }
        if stopped {
            gone = true;
        }
        for k in kills {
            let uuid = (k as u128).to_be_bytes();
            if let Some(s) = group.raiders.get_mut(&uuid) {
                s.alive = false;
                s.health = 0.0;
                s.hero = Some(killer);
            }
        }
        group.difficulty = difficulty(d);
        let mut out = Output::default();
        if !rule && !stopped {
            raid.stop(&mut out);
            gone = true;
        }
        if !raid.is_stopped() {
            let mut spots: Vec<Spot> = vec![raid.spot()];
            raid.settle(&group, &[], &mut out);
            raid.tick(&mut group, &mut spots, &mut out);
        }
        for s in &out.spawns {
            group.raiders.insert(
                s.uuid,
                Seen {
                    position: s.position,
                    alive: true,
                    health: group.max_health(s.kind),
                    tick_count: 0,
                    no_action: 0,
                    ticks_outside: 0,
                    patrol_leader: s.leader,
                    raid: Some(raid.id),
                    wave: s.wave,
                    hero: None,
                },
            );
        }
        for uuid in &out.leave {
            if let Some(s) = group.raiders.get_mut(uuid) {
                s.raid = None;
            }
        }
        for (uuid, t) in &out.outside {
            if let Some(s) = group.raiders.get_mut(uuid) {
                s.ticks_outside = *t;
            }
        }
        if release {
            claims.clear();
            group.villages = villages(&claims);
        }
        stopped = raid.is_stopped();
        let record = if gone {
            rustler::types::atom::nil().encode(env)
        } else {
            mob_term::encode(env, &raid.to_value())?
        };
        let spawns: Vec<Term> = out
            .spawns
            .iter()
            .map(|s| {
                let [x, y, z] = s.position;
                (
                    s.kind.name(),
                    index_of(&s.uuid) as u64,
                    (x, y, z),
                    s.wave,
                    s.leader,
                    s.vehicle.as_ref().map(|v| index_of(v) as i64).unwrap_or(-1),
                )
                    .encode(env)
            })
            .collect();
        let bar: Vec<Term> = out
            .bar
            .iter()
            .map(|(p, op)| (player_index(p), op_term(env, op)).encode(env))
            .collect();
        let horns: Vec<Term> = out
            .horns
            .iter()
            .map(|h| {
                let [x, y, z] = h.position;
                (player_index(&h.player), (x, y, z), h.seed).encode(env)
            })
            .collect();
        let heroes: Vec<Term> = out
            .heroes
            .iter()
            .map(|(p, a)| (player_index(p), *a).encode(env))
            .collect();
        out_steps.push((record, raid.alive() as i64, spawns, bar, horns, heroes).encode(env));
    }
    Ok(out_steps.encode(env))
}
