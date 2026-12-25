//! `Entity.refreshDimensions` of a mob whose size changes as it thinks (a
//! pufferfish puffing up, a goat landing from a long jump).

use super::fmath::{emax, f};
use super::shapes;
use super::turn::Turn;
use crate::mobs::kinds::Kind;
use crate::mobs::living::body;
use crate::physics::table::Context;
use crate::physics::Aabb;

/// The mob's size by its data, without a pose of its AI's.
pub fn standing(t: &Turn) -> [f64; 3] {
    t.ctx
        .and_then(|ctx| Some((ctx.rules, ctx.rules.of(&t.mob.body.entity_type)?)))
        .map_or([t.width, t.height, t.eye], |(rules, ty)| {
            body::dimensions(rules, ty, &t.mob.body)
        })
}

/// The end of a tick: a mob that is larger than its last tick left it, by its
/// `scale` or by its data (a baby made an adult), is moved out of what it
/// grew into, unless it is wider or taller than four blocks. One that comes
/// with a `scale` has its own size until its first tick.
pub fn grown(kind: &dyn Kind, t: &mut Turn) {
    let now = [t.width, t.height];
    let before = match t.mind.size.replace(now) {
        Some(before) => before,
        None => unscaled(t, now),
    };
    let grew = now[0] > before[0] || now[1] > before[1];
    if grew
        && now[0] <= 4.0
        && now[1] <= 4.0
        && kind.makes_room()
        && !kind.kernel_motion().no_physics
    {
        let from = t.pos();
        fit(t, before);
        kind.moved(t, from);
    }
}

fn unscaled(t: &Turn, size: [f64; 2]) -> [f64; 2] {
    let body = &t.mob.body;
    if body.mob.attributes.get("minecraft:scale").is_none()
        || body.data.age().is_some_and(|age| age < 0)
        || body.data.baby() == Some(true)
    {
        return size;
    }
    let family = t
        .ctx
        .and_then(|ctx| Some(ctx.rules.family(ctx.rules.of(&body.entity_type)?)));
    let scale = t.attribute("minecraft:scale") as f32;
    let scale = family.map_or(scale, |family| family.scale(body, scale));
    size.map(|side| f(side / scale as f64))
}

/// The mob's size (`[width, height, eye height]`) becomes `new`; where it
/// grew, it moves to where it fits (`fudgePositionAfterSizeChange`).
pub fn refresh(t: &mut Turn, new: [f64; 3]) {
    let old = [t.width, t.height];
    [t.width, t.height, t.eye] = new;
    t.mind.size = Some([new[0], new[1]]);
    if t.width > old[0] || t.height > old[1] {
        fit(t, old);
    }
}

/// `fudgePositionAfterSizeChange` from `[width, height]`: it searches around
/// the old center for room, then with the old height when growing in both
/// dimensions could not find a full-size fit.
pub fn fit(t: &mut Turn, [old_width, old_height]: [f64; 2]) {
    let (width, height) = (t.width, t.height);
    let dx = emax(0.0, f(width - old_width)) + 1.0e-6;
    let dy = emax(0.0, f(height - old_height)) + 1.0e-6;
    let center = [t.x(), t.y() + old_height / 2.0, t.z()];
    let context = Context {
        entity: true,
        bottom: t.y(),
        descending: false,
        placement: false,
        entity_present: true,
        fall_distance: t.mob.body.mob.motion.fall_distance,
        falling_block: false,
        powder_snow_walkable: false,
        lava_walker: false,
        noclip: None,
    };
    let find = |t: &Turn, dy: f64, height: f64| {
        let [x, y, z] = center;
        let space = Aabb {
            min: [x - dx / 2.0, y - dy / 2.0, z - dx / 2.0],
            max: [x + dx / 2.0, y + dy / 2.0, z + dx / 2.0],
        };
        shapes::free_position(t.level, space, center, [width, height, width], &context)
    };
    if let Some([x, y, z]) = find(t, dy, height) {
        t.mob.position = [x, y - height / 2.0, z];
    } else if width > old_width && height > old_height {
        if let Some([x, y, z]) = find(t, 1.0e-6, old_height) {
            t.mob.position = [x, y - old_height / 2.0 + 1.0e-6, z];
        }
    }
}
