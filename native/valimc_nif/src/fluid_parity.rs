//! FluidOracle's flow scenes, FireOracle's fires (VMC-031c) and StormOracle's
//! storms (VMC-039d) on the live block-update engine (VMC-031a),
//! built only with the `parity` feature. A scene's cells go into the stores
//! of the 8 × 8-chunk sections it straddles, which one run reads as a group's
//! sections; each game tick applies its actions (a set cell is a change the
//! owner made, a bucket or pickup an engine action), then one run takes the
//! due block ticks and fluid ticks, kept in vanilla's `LevelTicks` order
//! (trigger tick, then scheduling order; a position and type pending once).

use crate::atoms;
use crate::facts::{FLAGS, LIGHT};
use crate::rules::BlockRules;
use rustler::{Atom, Binary, ResourceArc};
use std::collections::{BTreeMap, HashMap, HashSet};
use valimc_core::column::{ColumnStore, HEIGHT, MIN_Y};
use valimc_core::random_tick::RandomTicks;
use valimc_core::rules::components::{EntityBox, EntityKind};
use valimc_core::rules::fluid::{BREAK, Options};
use valimc_core::rules::live::{self, Action, Input, Outcome, RandomPhase};
use valimc_core::worldgen::random::Random;
use valimc_core::worldgen::sculk::{Cursor, add_cursors};

/// A scene action: tick, kind (0 set, 1 a bucket emptied, 2 a pickup, 3 a
/// cell's random tick, 4 rain starting or stopping; after the tick's chunk
/// ticks, 5 a bolt's fire and 6 its strike on a block; 7 whether eyeblossoms
/// are open: 0, 1 or 2 where the day does not say; 8 a projectile's hit; 9 an
/// entity standing on the cell; VMC-043m4's 12 a creaking heart's look at its
/// block (whether it has a creaking) and 13 its resin; VMC-051e's 10 a catalyst and 11 a charge it
/// takes, whose value is its amount and, above its 12 bits, which catalyst's),
/// position and the state set, the bucket's
/// fluid or whether it rains.
type SceneAction = (i64, u8, i32, i32, i32, u16);

/// A tick's outcome: the tick, the cells whose state differs from the tick's
/// start (sorted), the level events (sorted) and the actions' results.
type SceneTick = (
    i64,
    Vec<(i32, i32, i32, u16)>,
    Vec<(i32, i32, i32, i32, i32)>,
    Vec<i32>,
);

/// The events a scene notes for a primed TNT, a snow layer that grew and a
/// column lightning struck.
const PRIMED: i32 = -1;
const RAISED: i32 = -2;
const STRUCK: i32 = -4;
/// A block that fell (its state, and the damage a block fallen above it), a
/// sound (its index) and an eyeblossom's trail (whether it opened), VMC-031d.
const FALLEN: i32 = -5;
const SOUND: i32 = -6;
const TRAIL: i32 = -7;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Kind {
    Block(u16),
    Fluid(u8),
}

struct Scene {
    stores: Vec<ColumnStore>,
    /// Pending ticks: (trigger, sequence) => (position, kind).
    pending: BTreeMap<(i64, u64), ([i32; 3], Kind)>,
    keys: HashSet<([i32; 3], Kind)>,
    sequence: u64,
    time: i64,
    /// This tick's cells as they were at its start.
    before: HashMap<[i32; 3], u16>,
    events: Vec<(i32, i32, i32, i32, i32)>,
}

impl Scene {
    fn get(&self, pos: [i32; 3]) -> u16 {
        self.store_of(pos)
            .and_then(|i| self.stores[i].get(pos[0], pos[1], pos[2]).ok())
            .unwrap_or(0)
    }

    fn store_of(&self, pos: [i32; 3]) -> Option<usize> {
        let chunk = (pos[0] >> 4, pos[2] >> 4);
        self.stores.iter().position(|s| {
            (s.chunk_min.0..s.chunk_min.0 + s.chunk_size).contains(&chunk.0)
                && (s.chunk_min.1..s.chunk_min.1 + s.chunk_size).contains(&chunk.1)
        })
    }

    fn set(&mut self, pos: [i32; 3], state: u16) -> Result<(), Atom> {
        let flags = FLAGS.get().ok_or(atoms::flags_missing())?;
        let old = self.get(pos);
        self.before.entry(pos).or_insert(old);
        let i = self.store_of(pos).ok_or(atoms::out_of_region())?;
        self.stores[i]
            .set_many(&[(pos[0], pos[1], pos[2], state as u32)], flags)
            .map_err(|_| atoms::invalid_state())?;
        Ok(())
    }

    fn schedule(&mut self, pos: [i32; 3], kind: Kind, delay: i32) {
        if self.keys.insert((pos, kind)) {
            self.pending
                .insert((self.time + delay as i64, self.sequence), (pos, kind));
            self.sequence += 1;
        }
    }

    /// Give every store the chunks of the others in its ring, as owners send
    /// them to each other (`Valimc.World.LightHalo`).
    fn share(&mut self) -> Result<(), Atom> {
        let facts = LIGHT.get().ok_or(atoms::light_facts_missing())?;
        for i in 0..self.stores.len() {
            let mut ring = Vec::new();
            for (cx, cz) in (5..=10).flat_map(|cx| (-3..=2).map(move |cz| (cx, cz))) {
                let from = self.store_of([cx * 16, 0, cz * 16]);
                if let Some(from) = from.filter(|_| self.stores[i].in_ring((cx, cz))) {
                    let column = self.stores[from].random_column((cx, cz)).1.clone();
                    ring.push(((cx, cz), Some(column), None));
                }
            }
            self.stores[i]
                .halo_put(facts, ring)
                .map_err(|_| atoms::out_of_region())?;
        }
        Ok(())
    }

    /// Relight the cells this tick changed, as an owner does after a commit
    /// of its own or a neighbour's.
    fn relight(&mut self) -> Result<(), Atom> {
        let facts = LIGHT.get().ok_or(atoms::light_facts_missing())?;
        let changed: Vec<(i32, i32, i32, u16)> = self
            .before
            .keys()
            .map(|&p| (p[0], p[1], p[2], self.get(p)))
            .collect();
        for store in &mut self.stores {
            let (x, z, size) = (store.chunk_min.0, store.chunk_min.1, store.chunk_size);
            let edits: Vec<(i32, i32, i32, u16)> = changed
                .iter()
                .copied()
                .filter(|&(cx, _, cz, _)| store.in_ring((cx >> 4, cz >> 4)))
                .collect();
            let mut cells: Vec<(i32, i32, i32)> = self
                .before
                .keys()
                .filter(|p| {
                    (x..x + size).contains(&(p[0] >> 4)) && (z..z + size).contains(&(p[2] >> 4))
                })
                .map(|p| (p[0], p[1], p[2]))
                .collect();
            cells.extend(store.halo_set(&edits));
            store
                .light_update(facts, &cells, None)
                .map_err(|_| atoms::too_large())?;
        }
        Ok(())
    }

    /// Commit a run: its cells, ticks and events.
    fn apply(&mut self, outcome: &Outcome) -> Result<(), Atom> {
        for &(pos, state) in &outcome.changes {
            self.set(pos, state)?;
        }
        for &(pos, block, delay, _) in &outcome.block_ticks {
            self.schedule(pos, Kind::Block(block), delay);
        }
        for &(pos, fluid, delay) in &outcome.fluid_ticks {
            self.schedule(pos, Kind::Fluid(fluid), delay);
        }
        for p in &outcome.report.primed {
            self.events.push((p[0], p[1], p[2], PRIMED, 0));
        }
        for (p, _) in &outcome.report.raised {
            self.events.push((p[0], p[1], p[2], RAISED, 0));
        }
        for (p, state, damage) in &outcome.report.fallen {
            let data = *state as i32 | damage << 16;
            self.events.push((p[0], p[1], p[2], FALLEN, data));
        }
        for sound in &outcome.report.sounds {
            let p = sound.pos.map(|c| c.floor() as i32);
            self.events
                .push((p[0], p[1], p[2], SOUND, sound.sound as i32));
        }
        for trail in &outcome.report.trails {
            let p = trail.pos;
            self.events
                .push((p[0], p[1], p[2], TRAIL, i32::from(trail.open)));
        }
        for strike in &outcome.strikes {
            self.events.push((strike.x, 0, strike.z, STRUCK, 0));
        }
        for d in &outcome.report.destroyed {
            if d.effects {
                self.events
                    .push((d.pos[0], d.pos[1], d.pos[2], BREAK, d.state as i32));
            }
        }
        for &(p, kind, data) in &outcome.report.events {
            self.events.push((p[0], p[1], p[2], kind, data));
        }
        Ok(())
    }
}

/// What is around a scene: the fluid settings' bits `options` and the `level`
/// (`rules::level`). `biomes`, if given, are the west and the east stores';
/// the stores are then lit, and relit after each tick. `chunk_ticks`, if
/// given, is the position generator's seed and the random tick speed of the
/// chunk ticks (`ServerLevel.tickThunder` and `tickChunk`) of the two chunks
/// of every store nearest the scene, store by store.
#[derive(rustler::NifTuple)]
struct SceneWorld<'a> {
    options: u32,
    level: Binary<'a>,
    biomes: Option<(u16, u16)>,
    chunk_ticks: Option<(i32, u32)>,
}

/// One FluidOracle scene: from `cells`, `ticks` game ticks with `actions`,
/// the level random seeded with `seed`. Per tick with any change, event or
/// action, its outcome.
#[rustler::nif(schedule = "DirtyCpu")]
fn fluid_scene(
    rules: ResourceArc<BlockRules>,
    cells: Vec<(i32, i32, i32, u16)>,
    actions: Vec<SceneAction>,
    ticks: i64,
    seed: i64,
    world: SceneWorld,
) -> Result<Vec<SceneTick>, Atom> {
    let SceneWorld {
        options,
        level,
        biomes,
        chunk_ticks,
    } = world;
    let rules = &rules.rules;
    let table = rules.table.clone();
    let mut scene = Scene {
        stores: [(0, -8), (8, -8), (0, 0), (8, 0)]
            .into_iter()
            .map(|min| ColumnStore::new(min, 8, Box::new([0; HEIGHT]), 1 << 26))
            .collect(),
        pending: BTreeMap::new(),
        keys: HashSet::new(),
        sequence: 0,
        time: 0,
        before: HashMap::new(),
        events: Vec::new(),
    };
    for &(x, y, z, state) in &cells {
        scene.set([x, y, z], state)?;
    }
    let options = Options::from_bits(options);
    let mut level = crate::rules::level(level.as_slice())?;
    if let Some((west, east)) = biomes {
        let facts = LIGHT.get().ok_or(atoms::light_facts_missing())?;
        for store in &mut scene.stores {
            let (min, size) = (store.chunk_min, store.chunk_size);
            let chunks: Vec<(i32, i32)> = (0..size * size)
                .map(|i| (min.0 + i % size, min.1 + i / size))
                .collect();
            // A chunk beyond the scene for the biomes its edge zooms into.
            let near = |c: &(i32, i32)| (5..=10).contains(&c.0) && (-3..=2).contains(&c.1);
            let (scene_chunks, others): (Vec<_>, Vec<_>) = chunks.into_iter().partition(near);
            let biome = if min.0 == 0 { west } else { east };
            let (low, high) = ([i32::MIN; 3], [i32::MAX; 3]);
            store
                .fill_biomes(&scene_chunks, low, high, biome, None, u16::MAX)
                .map_err(|_| atoms::out_of_region())?;
            store
                .light_init(facts, &others)
                .map_err(|_| atoms::out_of_region())?;
        }
        scene.share()?;
    }
    // FluidOracle runs no fire's own ticks.
    let fire = table.block("fire").map_err(|_| atoms::invalid_state())?;
    let mut random = Random::legacy(seed);
    let absent = Default::default();
    let mut positions = chunk_ticks.map(|(seed, _)| RandomTicks::new(64, seed));
    let mut out = Vec::new();
    let mut catalysts: Vec<([i32; 3], Vec<Cursor>)> = Vec::new();
    let run = |scene: &mut Scene, input: &Input, random: &mut Random| -> Result<Outcome, Atom> {
        let stores: Vec<&ColumnStore> = scene.stores.iter().collect();
        let outcome = live::run(rules, &stores, &absent, input, random, None)
            .map_err(|_| atoms::invalid_state())?
            .ok_or(atoms::too_large())?;
        scene.apply(&outcome)?;
        Ok(outcome)
    };
    for t in 0..ticks {
        scene.time = t;
        scene.before.clear();
        scene.events.clear();
        let mut results = Vec::new();
        for &(_, kind, x, y, z, value) in
            actions.iter().filter(|a| a.0 == t && !matches!(a.1, 5 | 6))
        {
            let pos = [x, y, z];
            match kind {
                0 => {
                    let old = scene.get(pos);
                    if old == value {
                        continue;
                    }
                    scene.set(pos, value)?;
                    let changes = [(pos, old)];
                    let input = Input {
                        changes: &changes,
                        options,
                        level: Some(&level),
                        ..Input::default()
                    };
                    run(&mut scene, &input, &mut random)?;
                }
                3 => {
                    let actions = [Action::RandomTick { pos, rain: false }];
                    let input = Input {
                        actions: &actions,
                        options,
                        level: Some(&level),
                        ..Input::default()
                    };
                    run(&mut scene, &input, &mut random)?;
                }
                12..=14 => {
                    let actions = [match kind {
                        12 => Action::Heart {
                            pos,
                            held: value == 1,
                        },
                        13 => Action::Resin { pos },
                        _ => Action::Crack { pos },
                    }];
                    // Brittle ice asks whether it rests.
                    let waiting: Vec<_> = (scene.keys.iter())
                        .filter_map(|&(at, kind)| match kind {
                            Kind::Block(block) if at == pos => Some((at, block)),
                            _ => None,
                        })
                        .collect();
                    let input = Input {
                        actions: &actions,
                        pending: &waiting,
                        options,
                        level: Some(&level),
                        ..Input::default()
                    };
                    run(&mut scene, &input, &mut random)?;
                }
                4 => level.raining = value == 1,
                10 => catalysts.push((pos, Vec::new())),
                11 => {
                    let (_, cursors) = &mut catalysts[value as usize >> 12];
                    add_cursors(cursors, pos, value as i32 & 0xfff);
                }
                7 => {
                    let open = [Some(false), Some(true)].get(value as usize).copied();
                    let open = open.flatten();
                    level.attributes.eyeblossoms = open.into();
                    level.attributes.creakings = (open == Some(true)).into();
                }
                8 | 9 => {
                    let [x, y, z] = pos.map(f64::from);
                    let entities = [EntityBox {
                        min: [x + 0.2, y + 0.9375, z + 0.2],
                        max: [x + 0.8, y + 2.7375, z + 0.8],
                        kind: EntityKind::Living,
                    }];
                    let hit = [Action::Hit {
                        pos,
                        power: 0,
                        arrow: false,
                    }];
                    let input = Input {
                        actions: if kind == 8 { &hit } else { &[Action::Contacts] },
                        entities: &entities,
                        options,
                        level: Some(&level),
                        ..Input::default()
                    };
                    run(&mut scene, &input, &mut random)?;
                }
                _ => {
                    let action = if kind == 1 {
                        Action::Empty {
                            pos,
                            kind: value as u8,
                            retry: None,
                            secondary: false,
                        }
                    } else {
                        Action::Pickup { pos }
                    };
                    let actions = [action];
                    let input = Input {
                        actions: &actions,
                        options,
                        level: Some(&level),
                        ..Input::default()
                    };
                    let outcome = run(&mut scene, &input, &mut random)?;
                    results.push(outcome.results[0]);
                }
            }
        }
        // `ServerLevel.tick`: the due block ticks, then the due fluid ticks.
        let mut due = Vec::new();
        while let Some(entry) = scene.pending.first_entry() {
            if entry.key().0 > t {
                break;
            }
            let (pos, kind) = entry.remove();
            scene.keys.remove(&(pos, kind));
            due.push((pos, kind));
        }
        if !due.is_empty() {
            let block_ticks: Vec<([i32; 3], u16)> = due
                .iter()
                .filter_map(|&(pos, kind)| match kind {
                    Kind::Block(block) => {
                        let state = scene.get(pos);
                        let runs = biomes.is_some() || block != fire;
                        (table.block_of(state) == block && runs).then_some((pos, state))
                    }
                    Kind::Fluid(_) => None,
                })
                .collect();
            let fluid_ticks: Vec<([i32; 3], u8)> = due
                .iter()
                .filter_map(|&(pos, kind)| match kind {
                    Kind::Fluid(fluid) => Some((pos, fluid)),
                    Kind::Block(_) => None,
                })
                .collect();
            let input = Input {
                ticks: &block_ticks,
                fluid_ticks: &fluid_ticks,
                options,
                level: Some(&level),
                ..Input::default()
            };
            run(&mut scene, &input, &mut random)?;
        }
        // The catalysts' block entities.
        for (pos, cursors) in &mut catalysts {
            if cursors.is_empty() {
                continue;
            }
            let mut actions: Vec<Action> = cursors.drain(..).map(Action::Cursor).collect();
            actions.push(Action::Spread { pos: *pos });
            let input = Input {
                actions: &actions,
                build: Some((MIN_Y, MIN_Y + HEIGHT as i32 - 1)),
                options,
                level: Some(&level),
                ..Input::default()
            };
            *cursors = run(&mut scene, &input, &mut random)?.cursors;
        }
        // `ServerChunkCache.tickChunks`, a store at a time as its owner runs it.
        if let (Some((_, per_section)), Some(positions)) = (chunk_ticks, &mut positions) {
            for own in 0..scene.stores.len() {
                let mut stores: Vec<&ColumnStore> = scene.stores.iter().collect();
                stores.swap(0, own);
                let (west, north) = (stores[0].chunk_min.0 == 0, stores[0].chunk_min.1 < 0);
                let row = if north { 56 } else { 0 };
                let phase = RandomPhase {
                    per_section,
                    mask: 3 << (row + if west { 6 } else { 0 }),
                };
                let input = Input {
                    options,
                    level: Some(&level),
                    ..Input::default()
                };
                let phase = Some((&phase, &mut *positions));
                let outcome =
                    live::run_ticking(rules, &stores, &absent, &input, &mut random, None, phase)
                        .map_err(|_| atoms::invalid_state())?
                        .ok_or(atoms::too_large())?;
                scene.apply(&outcome)?;
            }
        }
        // The lightning bolts.
        for &(_, kind, x, y, z, _) in actions.iter().filter(|a| a.0 == t && matches!(a.1, 5 | 6)) {
            let pos = [x, y, z];
            let actions = [match kind {
                5 => Action::Spark { pos },
                _ => Action::Conduct { pos },
            }];
            let input = Input {
                actions: &actions,
                options,
                level: Some(&level),
                ..Input::default()
            };
            run(&mut scene, &input, &mut random)?;
        }
        let mut changed: Vec<(i32, i32, i32, u16)> = scene
            .before
            .iter()
            .filter_map(|(&pos, &old)| {
                let now = scene.get(pos);
                (now != old).then_some((pos[0], pos[1], pos[2], now))
            })
            .collect();
        changed.sort_unstable();
        if biomes.is_some() {
            scene.relight()?;
        }
        let mut events = std::mem::take(&mut scene.events);
        events.sort_unstable();
        if !changed.is_empty() || !events.is_empty() || !results.is_empty() {
            out.push((t, changed, events, results));
        }
    }
    Ok(out)
}
