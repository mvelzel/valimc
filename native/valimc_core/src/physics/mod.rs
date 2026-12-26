//! The entity physics kernel (VMC-077l): vanilla's collision geometry, block
//! scans, movement with step-up, swept inside-block visits, fluid sampling and
//! the supporting block, over published chunk rows or a region's own store.
//! Players use it per move packet, region owners per tick for all bodies.

pub mod aabb;
pub mod block_body;
pub mod boat;
pub mod border;
pub mod cart;
pub mod cells;
pub mod collide;
pub mod explosion;
pub mod facts;
pub mod fluid;
pub mod hook;
pub mod item;
pub mod join;
pub mod lead;
pub mod loose;
pub mod mob;
pub mod orb;
pub mod passage;
pub mod piston;
pub mod player;
pub mod projectile;
pub mod ray;
pub mod response;
pub mod shape;
pub mod source;
pub mod stride;
pub mod support;
pub mod sweep;
pub mod table;
pub mod vehicle;

pub use aabb::Aabb;
pub use shape::{EPSILON, Place, VoxelShape};
pub use source::{BlockSource, Unreadable};
pub use table::{Context, Scaffolding, ShapeTable};
