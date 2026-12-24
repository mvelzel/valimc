//! How a lead pulls what hangs on it (`Leashable.tickLeash`): a damped spring
//! from its holder that starts past the slack, and the turn that gives. Mobs
//! (`mobs::ai::leash`) and boats (`super::boat`) share it.

use crate::mobs::ai::fmath::{cos, f, sin};

/// How far a lead reaches before it pulls and before it breaks
/// (`leashElasticDistance`, `leashSnapDistance`).
pub const REACH: (f64, f64) = (6.0, 12.0);

/// One end of a lead: a body with its yaw and known movement.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct End {
    pub position: [f64; 3],
    pub width: f64,
    pub height: f64,
    pub yaw: f64,
    pub movement: [f64; 3],
}

/// Where leads hang on a body, in its widths and heights: one from its front
/// to its holder's middle, or four from corner to corner.
const FRONT: [[f64; 3]; 1] = [[0.0, 0.5, 0.5]];
const MIDDLE: [[f64; 3]; 1] = [[0.0, 0.5, 0.0]];
const CORNERS: [[f64; 3]; 4] = [
    [-0.5, 0.5, 0.5],
    [-0.5, 0.5, -0.5],
    [0.5, 0.5, -0.5],
    [0.5, 0.5, 0.5],
];

/// `leashDistanceTo`: the distance between the boxes' centres of two bodies.
pub fn between(a: &End, b: &End) -> f64 {
    let [ax, ay, az] = center(a);
    let [bx, by, bz] = center(b);
    ((bx - ax) * (bx - ax) + (by - ay) * (by - ay) + (bz - az) * (bz - az)).sqrt()
}

// `AABB.getCenter` of `EntityDimensions.makeBoundingBox` (a float half
// width).
fn center(end: &End) -> [f64; 3] {
    let [x, y, z] = end.position;
    let half = f(end.width / 2.0);
    let lerp = |a: f64, b: f64| a + 0.5 * (b - a);
    [
        lerp(x - half, x + half),
        lerp(y, y + end.height),
        lerp(z - half, z + half),
    ]
}

/// `checkElasticInteractions`: what the pull adds to the speed of `led` and
/// to its lead's angular momentum, or None within the slack of every lead.
/// `own` is the movement of `led` the spring counts (none without AI).
pub fn pull(
    led: &End,
    own: [f64; 3],
    holder: &End,
    slack: f64,
    quad: bool,
) -> Option<([f64; 3], f64)> {
    let radians = f(std::f64::consts::PI / 180.0);
    let yaw = f(led.yaw * radians);
    let holder_yaw = f(holder.yaw * radians);
    let (points, pivots): (&[_], &[_]) = if quad {
        (&CORNERS, &CORNERS)
    } else {
        (&FRONT, &MIDDLE)
    };
    let hang = |[x, y, z]: [f64; 3], end: &End, yaw: f64| {
        rotate([x * end.width, y * end.height, z * end.width], -yaw)
    };
    let add = |a: [f64; 3], b: [f64; 3]| [a[0] + b[0], a[1] + b[1], a[2] + b[2]];
    let (mut force, mut torque, mut taut) = ([0.0; 3], 0.0, false);
    for (&point, &pivot) in points.iter().zip(pivots) {
        let lever = hang(point, led, yaw);
        let pivot = add(holder.position, hang(pivot, holder, holder_yaw));
        if let Some((pull, turn)) = damped(pivot, add(led.position, lever), own, lever, slack) {
            taut = true;
            force = add(force, pull);
            torque += turn;
        }
    }
    if !taut {
        return None;
    }
    let share = if quad { 0.25 } else { 1.0 };
    let [fx, fy, fz] = force.map(|v| v * share);
    let [rx, ry, rz] = [0, 1, 2].map(|k| holder.movement[k] - led.movement[k]);
    Some((
        [
            fx * 0.8 + rx * 0.11,
            fy * 0.2 + ry * 0.11,
            fz * 0.8 + rz * 0.11,
        ],
        10.0 * (torque * share),
    ))
}

// `computeDampenedSpringInteraction`.
fn damped(
    [px, py, pz]: [f64; 3],
    [ox, oy, oz]: [f64; 3],
    [mx, my, mz]: [f64; 3],
    [lx, _, lz]: [f64; 3],
    slack: f64,
) -> Option<([f64; 3], f64)> {
    let [dx, dy, dz] = [px - ox, py - oy, pz - oz];
    let distance = (dx * dx + dy * dy + dz * dz).sqrt();
    if distance < slack {
        return None;
    }
    let [nx, ny, nz] = normalize([dx, dy, dz]);
    let stretch = distance - slack;
    let [fx, fy, fz] = [nx * stretch, ny * stretch, nz * stretch];
    let torque = lz * fx - lx * fz;
    let force = if mx * fx + my * fy + mz * fz >= 0.0 {
        [fx * f(0.3), fy * f(0.3), fz * f(0.3)]
    } else {
        [fx, fy, fz]
    };
    Some((force, torque))
}

pub fn normalize([x, y, z]: [f64; 3]) -> [f64; 3] {
    let length = (x * x + y * y + z * z).sqrt();
    if length < 1.0e-5 {
        [0.0; 3]
    } else {
        [x / length, y / length, z / length]
    }
}

// `Vec3.yRot` (`Mth.cos`, `Mth.sin`).
fn rotate([x, y, z]: [f64; 3], angle: f64) -> [f64; 3] {
    let (sin, cos) = (sin(angle), cos(angle));
    [x * cos + z * sin, y, z * cos - x * sin]
}

/// `angularFriction`: what keeps of the turn a tick, `ground` the friction of
/// the block it stands on, if it does.
pub fn angular_friction(ground: Option<f64>, in_liquid: bool) -> f64 {
    match ground {
        Some(friction) => f(f(friction) * f(0.91)),
        None if in_liquid => f(0.8),
        None => f(0.91),
    }
}
