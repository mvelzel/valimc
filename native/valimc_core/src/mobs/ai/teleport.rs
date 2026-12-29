//! `LivingEntity.randomTeleport` (an enderman's, a cat's, a fox's with
//! chorus fruit): from a point down its column to the first block entities
//! may teleport onto, where the mob's box is free of collisions, liquid and
//! the blocks it avoids.

use super::fmath::{emax, emin, floor};
use super::turn::Turn;
use crate::mobs::level::{FluidKind, Level};
use crate::physics::Aabb;

/// A test of a block state.
pub type StateTest<'a> = &'a dyn Fn(&Level, u16) -> bool;

/// The way from block `from` to block `to` as a trail's level event carries
/// it (`BlockUtil.clampedPackDifferenceInPosition` at 127).
pub fn trail(from: [i32; 3], to: [i32; 3]) -> i32 {
    let part = |i: usize| ((to[i] - from[i]).clamp(-127, 127) + 127) & 255;
    (part(0) << 16) | (part(1) << 8) | part(2)
}

/// Where `t`'s mob would land from `[x, y, z]`: `onto` are the blocks to
/// stand on, `avoided` those never under or in its box. It does not move.
pub fn landing(
    t: &Turn,
    [x, y, z]: [f64; 3],
    onto: StateTest,
    avoided: StateTest,
) -> Option<[f64; 3]> {
    let level = &*t.level;
    let (x, z) = match level.border {
        None => (x, z),
        Some([min_x, min_z, max_x, max_z]) => (
            emin(emax(x, min_x), max_x - 1.0e-5),
            emin(emax(z, min_z), max_z - 1.0e-5),
        ),
    };
    let (bx, bz) = (floor(x), floor(z));
    let (mut y, mut by) = (y, floor(y));
    level.block([bx, by, bz])?;
    let state = loop {
        by -= 1;
        if by < level.min_y {
            return None;
        }
        let state = level.block([bx, by, bz])?;
        if onto(level, state) {
            break state;
        }
        y -= 1.0;
    };
    let w = t.width / 2.0;
    let b = Aabb {
        min: [x - w, y, z - w],
        max: [x + w, y + t.height, z + w],
    };
    let free = !avoided(level, state)
        && level.fits(&b)
        && level.wall().is_none_or(|w| w.collider(x, z, &b).is_none())
        && !liquid(level, &b)
        && !holds(level, &b, avoided);
    free.then_some([x, y, z])
}

// Liquid in a cell the box covers (`containsAnyLiquid`).
fn liquid(level: &Level, b: &Aabb) -> bool {
    let cells = |a: usize| floor(b.min[a])..=(b.max[a].ceil() as i32 - 1);
    cells(0).any(|x| {
        cells(1).any(|y| {
            cells(2).any(|z| {
                level
                    .block([x, y, z])
                    .is_some_and(|s| level.fluid_of(s) != FluidKind::Empty)
            })
        })
    })
}

// A block of the test in a cell the box touches (`findBlocksIn`).
fn holds(level: &Level, b: &Aabb, test: StateTest) -> bool {
    let cells = |a: usize| floor(b.min[a])..=floor(b.max[a]);
    cells(0).any(|x| {
        cells(1).any(|y| cells(2).any(|z| level.block([x, y, z]).is_some_and(|s| test(level, s))))
    })
}
