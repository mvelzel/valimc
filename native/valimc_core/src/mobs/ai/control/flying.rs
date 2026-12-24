//! Vanilla's `FlyingMoveControl` as a family's move control runs it: while
//! it has somewhere to go the mob does not fall; it turns up to 90 degrees
//! toward it at once and pushes ahead, and up or down, at its flying speed
//! in the air and its walking speed on the ground. Else it falls again.

use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::turn::Turn;
use crate::mobs::model::{Control, MotionSet};

const STILL: f64 = 2.5000003e-7_f32 as f64;
const NEAR: f64 = 1.0e-5_f32 as f64;

/// `FlyingMoveControl.tick` with `max_turn` for its pitch, of a mob that
/// does not hover in place.
pub fn tick(t: &mut Turn, max_turn: f64) {
    steer(t, max_turn, false);
}

/// The same of one that hovers in place (an allay): once it has flown,
/// nothing makes it fall again.
pub fn hover(t: &mut Turn, max_turn: f64) {
    steer(t, max_turn, true);
}

fn steer(t: &mut Turn, max_turn: f64, hovers: bool) {
    let Control::MoveTo { target, speed } = t.mob.body.mob.motion.control else {
        if !hovers {
            t.mob.body.no_gravity = false;
        }
        still(t);
        return;
    };
    t.mob.body.mob.motion.control = Control::Wait;
    t.mob.body.no_gravity = true;
    let (xd, yd, zd) = (target[0] - t.x(), target[1] - t.y(), target[2] - t.z());
    if xd * xd + yd * yd + zd * zd < STILL {
        still(t);
        return;
    }
    t.mob.body.yaw = fmath::rotlerp(t.yaw(), fmath::yaw(xd, zd), 90.0);
    let attribute = if t.on_ground() {
        "minecraft:movement_speed"
    } else {
        "minecraft:flying_speed"
    };
    let speed = f(speed * t.attribute(attribute));
    let sd = (xd * xd + zd * zd).sqrt();
    let climb = (yd.abs() > NEAR || sd.abs() > NEAR).then(|| {
        // `setXRot`: an angle up from level, near 360, is held to 90.
        let pitch = fmath::rotlerp(t.pitch(), fmath::pitch(yd, sd), max_turn);
        t.mob.body.pitch = fmath::clamp(pitch % 360.0, -90.0, 90.0);
        if yd > 0.0 {
            speed
        } else {
            -speed
        }
    });
    set(t, speed, [None, climb, Some(speed)]);
}

// Its speed stays, its inputs up and ahead stop.
fn still(t: &mut Turn) {
    let speed = t.speed();
    set(t, speed, [None, Some(0.0), Some(0.0)]);
}

fn set(t: &mut Turn, speed: f64, inputs: [Option<f64>; 3]) {
    t.mob.body.mob.motion.set = Some(MotionSet::Inputs {
        speed,
        lift: false,
        inputs,
    });
}
