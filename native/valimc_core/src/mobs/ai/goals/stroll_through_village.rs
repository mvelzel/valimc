//! `StrollThroughVillageGoal` (a fox by night): now and then, within six
//! sections of a village, it picks a spot nearer to it and walks toward it,
//! ten blocks at a time, or somewhere close by when it finds no way there.

use crate::mobs::ai::fmath;
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::turn::Turn;
use crate::mobs::ai::{navigation, pois, random_pos};
use crate::mobs::level::NO_LEAVES;

/// `isCloseToVillage`'s sections.
const SECTIONS: i32 = 6;

#[derive(Clone, Debug, PartialEq)]
pub struct StrollThroughVillage {
    interval: i32,
    wanted: Option<[i32; 3]>,
}

impl StrollThroughVillage {
    pub fn new(interval: i64) -> StrollThroughVillage {
        StrollThroughVillage {
            interval: fmath::reduced(interval) as i32,
            wanted: None,
        }
    }
}

fn walk(t: &mut Turn, x: i32, z: i32) -> bool {
    let y = t.level.top(x, z, NO_LEAVES);
    navigation::move_to(t, [x, y, z].map(f64::from), 1.0)
}

impl Goal for StrollThroughVillage {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if t.mob.body.mob.riding.controller.is_some()
            || t.level.bright
            || t.int(self.interval) != 0
            || pois::sections_to_village(t.level, pois::section(t.block())) > SECTIONS
        {
            return false;
        }
        self.wanted = random_pos::land_weighted(t, 15, 7, |t, p| {
            -f64::from(pois::sections_to_village(t.level, pois::section(p)))
        })
        .map(fmath::block);
        self.wanted.is_some()
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.wanted.is_some() && !navigation::done(t) && t.nav().target == self.wanted
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some([x, y, z]) = self.wanted else { return };
        let center = [x, y, z].map(|c| f64::from(c) + 0.5);
        if !navigation::done(t) || t.distance_sq(center) < 100.0 {
            return;
        }
        // Four tenths of the way back from it, ten blocks from here.
        let at = t.pos();
        let bottom = [center[0], f64::from(y), center[2]];
        let ahead = [0, 1, 2].map(|i| (at[i] - bottom[i]) * 0.4 + bottom[i] - at[i]);
        let [dx, _, dz] = fmath::normalize(ahead).map(|c| c * 10.0);
        let to = [at[0] + dx, at[2] + dz].map(fmath::floor);
        if !walk(t, to[0], to[1]) {
            let [x, _, z] = t.block();
            let dx = t.int(16);
            let dz = t.int(16);
            walk(t, x - 8 + dx, z - 8 + dz);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.StrollThroughVillage"
    }
}
