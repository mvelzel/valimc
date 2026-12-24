//! A hurt zombie's call for another (VMC-097j, `Zombie.hurtServer` after the
//! hurt): where the one it calls stands, over a group's sections or an
//! oracle's scene. Its family notes the call with its target
//! (`mobs::monsters::zombie`); the group's spawning answers it.

use super::facts::TypeFacts;
use super::rules::World;
use crate::mobs::random::LegacyRandom;
use crate::worldgen::random::Random;

/// The modifiers a call leaves on its caller and on the one that came.
pub const CALLER: &str = "minecraft:reinforcement_caller_charge";
pub const CALLEE: &str = "minecraft:reinforcement_callee_charge";
/// What each call takes off the caller's chance, and the callee's own.
pub const CALLER_COST: f64 = 0.05;
pub const CALLEE_COST: f32 = 0.05;

const ATTEMPTS: i32 = 50;
const HARD: i32 = 3;

/// The block a zombie of type `kind` hurt at `at` calls another to, by
/// `chance` on hard where monsters spawn (`spawning`): of fifty spots 7 to 40
/// blocks off on each axis (or level with it) the first that takes one and
/// has no player within seven blocks. The spots come from its `own` random,
/// what the spawn rules draw from the level's.
pub fn answer(
    world: &World,
    kind: &TypeFacts,
    at: [f64; 3],
    chance: f64,
    spawning: bool,
    own: &mut LegacyRandom,
    random: &mut Random,
) -> Option<[i32; 3]> {
    if world.difficulty != HARD || f64::from(own.float()) >= chance || !spawning {
        return None;
    }
    let at = at.map(|v| v.floor() as i32);
    for _ in 0..ATTEMPTS {
        let p = at.map(|v| {
            let far = own.int(40 - 7 + 1) + 7;
            v + far * (own.int(3) - 1)
        });
        if !world.position_ok(kind, p) || !world.reinforcement_rules(kind, p, random) {
            continue;
        }
        let corner = p.map(f64::from);
        if world.nearest(corner).is_none_or(|d| d >= 49.0) && world.takes(kind, corner) {
            return Some(p);
        }
    }
    None
}
