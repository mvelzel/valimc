//! Pure world data structures for ValiMC. Nothing here depends on the BEAM; the
//! `valimc_nif` crate exposes it to Elixir owners.
#![cfg_attr(valimc_coverage, feature(coverage_attribute))]

pub mod attribute;
pub mod cell_count;
pub mod column;
pub mod ease;
pub mod facts;
pub mod flags;
pub mod hash;
pub mod light;
pub mod light_grid;
pub mod loot;
pub mod lz4;
pub mod map;
pub mod mobs;
pub mod nbt;
pub mod observer;
pub mod path;
pub mod physics;
pub mod piston;
pub mod random_tick;
pub mod rules;
pub mod saved_biomes;
pub mod section;
pub mod shared;
pub mod snapshot;
pub mod spawning;
pub mod tracker;
pub mod transformation;
pub mod waypoints;
pub mod wire;
pub mod worldgen;

/// A block state and where it is.
pub type BlockAt = ([i32; 3], u16);

pub use column::{Column, ColumnStore, StoreError};
pub use facts::StateFacts;
pub use flags::BlockFlags;
pub use section::Storage;
