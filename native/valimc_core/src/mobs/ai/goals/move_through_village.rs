//! `MoveThroughVillageGoal` (zombies by night): near a village it walks to a
//! claimed point of interest it has not been to, the one nearest to it seen
//! from ten spots around, part of the way at a time where no path leads
//! there. A path stops at the first wooden door on it.

use super::door::wooden_door;
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::paths::NavPath;
use crate::mobs::ai::turn::Turn;
use crate::mobs::ai::{fmath, navigation, pois, random_pos};
use crate::mobs::level::Level;
use crate::mobs::monsters::flag;

/// `isCloseToVillage`'s sections.
const SECTIONS: i32 = 6;
/// How far from a spot a point of interest is looked for.
const AROUND: i32 = 10;
const HALF_PI: f64 = std::f64::consts::FRAC_PI_2 as f32 as f64;

#[derive(Clone, Debug, PartialEq)]
pub struct MoveThroughVillage {
    pub speed: f64,
    /// How near the point of interest it wants to be.
    pub distance: i32,
    pub path: Option<NavPath>,
    pub poi: [i32; 3],
    pub visited: Vec<[i32; 3]>,
}

impl MoveThroughVillage {
    pub fn new(speed: f64, distance: i32) -> MoveThroughVillage {
        MoveThroughVillage {
            speed,
            distance,
            path: None,
            poi: [0; 3],
            visited: Vec::new(),
        }
    }

    /// The first claimed point of interest around `at` it has not been to.
    fn unvisited(&self, level: &Level, at: [i32; 3]) -> Option<[i32; 3]> {
        pois::occupied_in_range(level, at, AROUND)
            .into_iter()
            .find(|p| !self.visited.contains(p))
    }

    /// A path past doors only where it breaks them (`canDealWithDoors`).
    fn path(
        &self,
        t: &mut Turn,
        find: impl FnOnce(&mut Turn) -> Option<NavPath>,
    ) -> Option<NavPath> {
        let open = flag(t.data(), "can_break_doors");
        navigation::set_can_open_doors(t, open);
        let path = find(t);
        navigation::set_can_open_doors(t, true);
        path
    }

    // `poiPos.closerToCenterThan(position, distance)`.
    fn near(&self, t: &Turn, distance: f64) -> bool {
        t.distance_sq(self.poi.map(|c| f64::from(c) + 0.5)) < distance * distance
    }
}

impl Goal for MoveThroughVillage {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if self.visited.len() > 15 {
            self.visited.remove(0);
        }
        let here = t.block();
        if t.level.bright || pois::sections_to_village(t.level, pois::section(here)) > SECTIONS {
            return false;
        }
        let spot = random_pos::land_weighted(t, 15, 7, |t, p| {
            let near = pois::village(t.level, p)
                .then(|| self.unvisited(t.level, p))
                .flatten();
            near.map_or(f64::NEG_INFINITY, |poi| -(pois::dist_sq(poi, here) as f64))
        });
        let poi = spot.and_then(|p| self.unvisited(t.level, fmath::block(p)));
        let Some(poi) = poi else { return false };
        self.poi = poi;
        let mut path = self.path(t, |t| navigation::path_to(t, poi.map(f64::from), 0));
        if path.is_none() {
            let bottom = [
                f64::from(poi[0]) + 0.5,
                f64::from(poi[1]),
                f64::from(poi[2]) + 0.5,
            ];
            let Some(step) = random_pos::default_towards(t, 10, 7, bottom, HALF_PI) else {
                return false;
            };
            path = self.path(t, |t| navigation::path_to(t, step, 0));
        }
        let door = path.as_ref().and_then(|path| {
            path.nodes
                .iter()
                .copied()
                .find(|&[x, y, z]| wooden_door(t, [x, y + 1, z]))
        });
        if let Some(node) = door {
            path = navigation::path_to(t, node.map(f64::from), 0);
        }
        self.path = path;
        self.path.is_some()
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        !navigation::done(t) && !self.near(t, t.width + f64::from(self.distance))
    }

    fn start(&mut self, t: &mut Turn) {
        navigation::follow(t, self.path.clone(), self.speed);
    }

    fn stop(&mut self, t: &mut Turn) {
        if navigation::done(t) || self.near(t, f64::from(self.distance)) {
            self.visited.push(self.poi);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.MoveThroughVillage"
    }
}
