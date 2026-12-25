//! Tools' block transformers (VMC-039a, `BlockTransformer.transformBlock`):
//! a hoe tills, a shovel flattens a path, an axe strips, scrapes and
//! unwaxes. Each transformer is a list of entries tried in order; an entry
//! applies unless the clicked face is one it refuses, and where its block
//! state provider gives a state for the clicked cell. The new state takes its
//! neighbours' shapes (`Block.updateFromNeighbourShapes`) unless the entry
//! says not, and is set with `UPDATE_ALL_IMMEDIATE`. The item's wear, sound
//! and particles are the caller's.

use std::sync::Arc;

use super::updater::{Engine, World, ALL, UPDATE_LIMIT, UPDATE_SHAPE_ORDER};
use super::{at, BlockAccess};
use crate::worldgen::blocks::BlockTable;
use crate::worldgen::json::Json;
use crate::worldgen::predicate::{direction, Place};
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
