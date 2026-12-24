//! Whether a trial spawner's next mob may stand where it is to appear
//! (VMC-034u): the part of `TrialSpawner.spawnMob` that reads the level. The
//! spot, drawn before, and the spawner's sight of it, which draws nothing, are
//! the caller's (`Valimc.World.TrialSpawner`).

use super::rules::World;
use crate::physics::Aabb;
use crate::worldgen::random::Random;

/// A mob about to spawn.
#[derive(Clone, Copy, Debug)]
pub struct Attempt {
    pub kind: u16,
    pub at: [f64; 3],
    /// Its width and height, where its spawn data sets them (a slime's size,
    /// a baby).
    pub size: Option<(f64, f64)>,
    /// `custom_spawn_rules`: the least and most block and sky light.
    pub light: Option<[(i32, i32); 2]>,
}

/// The mob's yaw in degrees if it fits, drawing from the level's `random` as
/// vanilla does up to the check that fails.
pub fn attempt(world: &World, mob: &Attempt, random: &mut Random) -> Option<f32> {
    let kind = world.facts.kind(mob.kind)?;
    let [x, y, z] = mob.at;
    let block = [x.floor() as i32, y.floor() as i32, z.floor() as i32];
    if !world.no_collision(kind, x, y, z) || !world.trial_rules(kind, block, random) {
        return None;
    }
    if let Some([blocks, sky]) = mob.light {
        let (b, s) = world.brightness(block);
        if !(blocks.0..=blocks.1).contains(&b) || !(sky.0..=sky.1).contains(&s) {
            return None;
        }
    }
    let yaw = random.next_float() * 360.0;
    let body = match mob.size {
        Some((width, height)) => {
            let half = width / 2.0;
            Aabb::new([x - half, y, z - half], [x + half, y + height, z + half])
        }
        None => World::body(kind, x, y, z),
    };
    world.unhindered(kind, body, mob.at).then_some(yaw)
}
