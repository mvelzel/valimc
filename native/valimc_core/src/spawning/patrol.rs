//! Where a pillager patrol stands (VMC-044d6): the part of vanilla's
//! `PatrolSpawner.tick` after it chose a spot near a player, over a group's
//! sections or an oracle's scene. The Elixir spawner (`Valimc.World.
//! PatrolSpawner`) draws the timer, the player and the spot, and asks the
//! village and the early-game timeline; this reads the blocks.

use super::facts::TypeFacts;
use super::level::MOTION_BLOCKING_NO_LEAVES;
use super::rules::World;
use crate::worldgen::random::Random;

/// `environmentAttributes().getValue(CAN_PILLAGER_PATROL_SPAWN, pos)`'s
/// biome layer: the noise biome at the spot allows patrols (mushroom fields
/// do not).
pub fn biome_allows(world: &World, p: [i32; 3]) -> bool {
    !world.facts.biome(world.level.noise_biome(p)).no_patrols
}

/// The members of a patrol of `size` from spot `p` (the player's height),
/// with the level random's draws: each stands on the column's
/// `MOTION_BLOCKING_NO_LEAVES` surface; a leader that cannot stand there
/// ends the patrol, a member that cannot is skipped; after each the spot
/// moves by `nextInt(5) - nextInt(5)` on x, then on z. The first member
/// leads.
pub fn members(
    world: &World,
    kind: &TypeFacts,
    p: [i32; 3],
    size: i32,
    random: &mut Random,
) -> Vec<[i32; 3]> {
    let mut out = Vec::new();
    let mut p = p;
    for i in 0..size {
        p[1] = world.level.height(MOTION_BLOCKING_NO_LEAVES, p[0], p[2]);
        if world.patrol_member_ok(kind, p) {
            out.push(p);
        } else if i == 0 {
            break;
        }
        let a = random.next_int_bounded(5);
        let b = random.next_int_bounded(5);
        p[0] += a - b;
        let a = random.next_int_bounded(5);
        let b = random.next_int_bounded(5);
        p[2] += a - b;
    }
    out
}
