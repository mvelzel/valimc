//! `LivingEntity.jumpFromGround` outside the kernel's own jump (a ravager's
//! at what blocks it, a panda's at a sneeze).

use crate::mobs::ai::turn::Turn;

/// `jumpFromGround`: up at its jump power over the block's jump factor
/// (the one at its feet, else below), plus Jump Boost's.
pub fn from_ground(t: &mut Turn) {
    let [x, y, z] = t.pos();
    let at = |y: f64| [x.floor() as i32, y.floor() as i32, z.floor() as i32];
    let factor = |t: &Turn, p: [i32; 3]| {
        t.level
            .block(p)
            .map_or(1.0, |s| t.level.physics.motion(s).jump_factor)
    };
    let feet = factor(t, at(y));
    let factor = if feet == 1.0 {
        factor(t, at(y - 0.500001_f32 as f64))
    } else {
        feet
    };
    let effects = &t.level.facts.effects;
    let boost = effects
        .id("minecraft:jump_boost")
        .and_then(|id| t.mob.body.mob.living.effects.amplifier(id as i32))
        .map_or(-1, i32::from);
    let power =
        crate::physics::mob::jump_power(t.attribute("minecraft:jump_strength"), factor, boost);
    if power > 1.0e-5 {
        let v = &mut t.mob.body.velocity;
        v[1] = v[1].max(power as f64);
    }
}
