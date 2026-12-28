//! Tools' block transformers (VMC-039a, `BlockTransformer.transformBlock`):
//! a hoe tills, a shovel flattens a path, an axe strips, scrapes and
//! unwaxes. Each transformer is a list of entries tried in order; an entry
//! applies unless the clicked face is one it refuses, and where its block
//! state provider gives a state for the clicked cell. The new state takes its
//! neighbours' shapes (`Block.updateFromNeighbourShapes`) unless the entry
//! says not, and is set with `UPDATE_ALL_IMMEDIATE`. The item's wear, sound
//! and particles are the caller's.

use std::sync::Arc;

use super::updater::{ALL, Engine, UPDATE_LIMIT, UPDATE_SHAPE_ORDER, World};
use super::{BlockAccess, at};
use crate::worldgen::blocks::{BlockTable, Heightmap};
use crate::worldgen::json::Json;
use crate::worldgen::predicate::{BlockPredicate, Place, direction};
use crate::worldgen::providers::GenContext;
use crate::worldgen::random::Random;
use crate::worldgen::state_provider::{Providers, StateProvider};

/// `Block.UPDATE_IMMEDIATE`.
const IMMEDIATE: i32 = 8;

struct Entry {
    /// Refused faces, a bit per `STEP` index.
    refused: u8,
    update_from_neighbors: bool,
    provider: Arc<StateProvider>,
}

/// The transformers there are, in the order of their registry.
pub struct Transformers(Vec<Vec<Entry>>);

impl Transformers {
    /// `json` has the transformers in order, each as its file has it, and the
    /// providers they name.
    pub fn parse(json: &Json, table: &BlockTable) -> Result<Transformers, String> {
        let providers = Providers::new(json.field("providers")?, table);
        let entry = |e: &Json| {
            let mut refused = 0;
            if let Some(faces) = e.get("disallowed_faces") {
                for face in faces.as_array()? {
                    refused |= 1 << direction(face.as_str()?)?.0;
                }
            }
            Ok(Entry {
                refused,
                update_from_neighbors: match e.get("update_from_neighbors") {
                    Some(update) => update.as_bool()?,
                    None => true,
                },
                provider: providers.parse(e.field("block_state_provider")?)?,
            })
        };
        let transformers = json.field("transformers")?.as_array()?.iter();
        transformers
            .map(|entries| entries.as_array()?.iter().map(entry).collect())
            .collect::<Result<_, String>>()
            .map(Transformers)
    }
}

/// What enchantments do with a block (`ReplaceBlock`, `ReplaceDisk`, `SetBlockProperties`), by
/// the numbers that their effects have.
#[derive(Default)]
pub struct Placers(Vec<Placer>);

struct Placer {
    /// What a block that is replaced must be.
    predicate: Option<BlockPredicate>,
    to: Change,
}

enum Change {
    Replaced(Arc<StateProvider>),
    /// These properties, those it has, set to these values.
    Set(Vec<(String, String)>),
}

impl Placers {
    /// `json` has the effects in order (`placers`), each as its file has it, and the providers
    /// that they name.
    pub fn parse(json: &Json, table: &BlockTable) -> Result<Placers, String> {
        let providers = Providers::new(json.field("providers")?, table);
        let placer = |e: &Json| {
            Ok(Placer {
                predicate: e
                    .get("predicate")
                    .map(|p| BlockPredicate::parse(p, table))
                    .transpose()?,
                to: match e.get("properties") {
                    Some(properties) => Change::Set(
                        properties
                            .entries()?
                            .iter()
                            .map(|(name, value)| Ok((name.clone(), value.as_str()?.to_owned())))
                            .collect::<Result<_, String>>()?,
                    ),
                    None => Change::Replaced(providers.parse(e.field("block_state")?)?),
                },
            })
        };
        let placers = json.field("placers")?.as_array()?.iter();
        placers
            .map(placer)
            .collect::<Result<_, String>>()
            .map(Placers)
    }
}

/// The running world, for providers and predicates.
struct Live<'e, 'a, W: World>(&'e mut Engine<'a, W>);

impl<W: World> Place for Live<'_, '_, W> {
    fn block(&mut self, pos: [i32; 3]) -> u16 {
        self.0.world.get(pos)
    }
    fn survives(&mut self, state: u16, pos: [i32; 3]) -> bool {
        self.0.rules.live_survives(&mut self.0.world, state, pos)
    }
    fn biome(&mut self, pos: [i32; 3]) -> u16 {
        self.0.biome(pos)
    }
    fn unobstructed(&mut self, pos: [i32; 3]) -> bool {
        !self.0.obstructed(pos)
    }
    fn inside(&self, y: i32) -> bool {
        (self.0.pistons.min_y..=self.0.pistons.max_y).contains(&y)
    }
    fn height(&mut self, kind: Heightmap, x: i32, z: i32) -> i32 {
        let table = &self.0.rules.table;
        if matches!(kind, Heightmap::MotionBlocking) {
            return self.0.world.motion_blocking(x, z, table);
        }
        let (min_y, max_y) = (self.0.pistons.min_y, self.0.pistons.max_y);
        let mut heights = (min_y..=max_y).rev();
        let top = heights.find(|&y| table.heightmap(self.0.world.get([x, y, z]), kind));
        top.map_or(min_y, |y| y + 1)
    }
    fn heights(&self) -> GenContext {
        GenContext {
            min_y: self.0.pistons.min_y,
            height: self.0.pistons.max_y - self.0.pistons.min_y + 1,
            sea_level: self.0.level.sea_level,
        }
    }
}

impl<W: World> Engine<'_, W> {
    /// A tool's transformer `tool` used on the block at `pos` from face
    /// `face` (a `STEP` index): 0 when no entry applies (the use passes on),
    /// else the applied entry's index + 1.
    pub fn transform(&mut self, pos: [i32; 3], tool: usize, face: usize) -> i32 {
        let rules = self.rules;
        let Some(entries) = rules.transformers.as_ref().and_then(|t| t.0.get(tool)) else {
            return 0;
        };
        if !self.world.owns(pos) || face >= 6 {
            return 0;
        }
        // Lent to the providers.
        let mut random = std::mem::replace(self.world.random(), Random::legacy(0));
        let mut place = Live(self);
        let found = entries.iter().enumerate().find_map(|(i, e)| {
            if e.refused & (1 << face) != 0 {
                return None;
            }
            let new = e
                .provider
                .offered(&rules.table, &mut place, &mut random, pos)?;
            Some((i, new, e.update_from_neighbors))
        });
        *self.world.random() = random;
        let Some((index, new, update)) = found else {
            return 0;
        };
        let new = if update {
            self.shaped_by_neighbours(new, pos)
        } else {
            new
        };
        self.set_block(pos, new, ALL | IMMEDIATE, UPDATE_LIMIT);
        index as i32 + 1
    }

    /// What placer `placer` of an enchantment does with the block at `pos`: whether it is
    /// another now.
    pub fn enchant(&mut self, pos: [i32; 3], placer: usize) -> bool {
        let rules = self.rules;
        let Some(placer) = rules.placers.0.get(placer) else {
            return false;
        };
        if !self.world.owns(pos) {
            return false;
        }
        let table = &rules.table;
        let new = match &placer.to {
            Change::Replaced(provider) => {
                // Lent to the provider.
                let mut random = std::mem::replace(self.world.random(), Random::legacy(0));
                let mut place = Live(self);
                let holds = placer
                    .predicate
                    .as_ref()
                    .is_none_or(|p| p.holds(table, &mut place, pos));
                let new = holds.then(|| provider.given(table, &mut place, &mut random, pos));
                *self.world.random() = random;
                new
            }
            Change::Set(properties) => {
                let state = self.world.get(pos);
                Some(properties.iter().fold(state, |state, (name, value)| {
                    table.with(state, name, value).unwrap_or(state)
                }))
            }
        };
        let old = self.world.get(pos);
        new.is_some_and(|new| new != old && self.set_block(pos, new, ALL, UPDATE_LIMIT))
    }

    /// `Block.updateFromNeighbourShapes`: the state as its neighbours'
    /// shapes leave it, in `UPDATE_SHAPE_ORDER`.
    fn shaped_by_neighbours(&mut self, state: u16, pos: [i32; 3]) -> u16 {
        let mut state = state;
        for d in UPDATE_SHAPE_ORDER {
            let neighbour = at(pos, d);
            let neighbour_state = self.world.get(neighbour);
            let access: &mut dyn BlockAccess = &mut self.world;
            if let Ok(new) = self.rules.live_update_shape(
                access,
                state,
                pos,
                d,
                Some((neighbour, neighbour_state)),
            ) {
                state = new;
            }
        }
        state
    }
}
