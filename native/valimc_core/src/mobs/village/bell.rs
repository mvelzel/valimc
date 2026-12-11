//! A bell's block entity on the server (VMC-044e5, vanilla's
//! `BellBlockEntity`); `Valimc.Blocks.Bell` judges a hit on it.
//!
//! A ring (block event 1) caches the living entities within 48 blocks
//! (again only 60 ticks after the last cache) and marks those within 32 with
//! `heard_bell_time`. The bell then shakes for 50 ticks; from its fifth, a
//! raider of the cache within 32 starts its resonance, and 40 resonance
//! ticks later every raider of the cache within 48 glows for 60 ticks. The
//! cache holds the entities by uuid and reads them through a `BellWorld`
//! each time, as vanilla reads its cached entities' current places. Nothing
//! of it is saved.

use crate::mobs::sensing::Uuid;
use crate::physics::Aabb;

/// `DURATION`: the ticks a ring shakes the bell.
pub const DURATION: i32 = 50;
/// `GLOW_DURATION`.
pub const GLOW_TICKS: i32 = 60;
/// `MIN_TICKS_BETWEEN_SEARCHES`.
pub const SEARCH_EVERY: i64 = 60;
/// `MAX_RESONATION_TICKS`.
pub const RESONATION: i32 = 40;
/// `TICKS_BEFORE_RESONATION`.
pub const BEFORE_RESONATION: i32 = 5;
/// `SEARCH_RADIUS`, `HEAR_BELL_RADIUS`, `HIGHLIGHT_RAIDERS_RADIUS`.
pub const SEARCH: f64 = 48.0;
pub const HEAR: f64 = 32.0;
pub const HIGHLIGHT: f64 = 48.0;
/// The block event that rings it (`BellBlock.EVENT_BELL_RING`).
pub const EVENT_RING: i32 = 1;

/// A bell's server state.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Bell {
    /// `lastRingTimestamp`.
    pub last_search: i64,
    pub ticks: i32,
    pub shaking: bool,
    pub resonating: bool,
    pub resonation_ticks: i32,
    /// `nearbyEntities`: none before its first ring.
    pub nearby: Option<Vec<Uuid>>,
}

/// A cached entity as the bell reads it now.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Near {
    pub position: [f64; 3],
    /// `isAlive() && !isRemoved()`.
    pub alive: bool,
    /// In `#minecraft:raiders`.
    pub raider: bool,
}

/// What a bell reads and changes of the world around it.
pub trait BellWorld {
    /// `getEntitiesOfClass(LivingEntity.class, box)`: the living entities
    /// whose boxes meet `box`. Only those a bell can affect matter (mobs that
    /// may hear it or glow).
    fn living_in(&self, b: &Aabb) -> Vec<Uuid>;
    /// A cached entity, None once it is gone (removed or out of the world).
    fn near(&self, uuid: &Uuid) -> Option<Near>;
    /// `setMemory(HEARD_BELL_TIME, time)` (a brain without the memory
    /// ignores it).
    fn hear(&mut self, uuid: &Uuid, time: i64);
    /// `addEffect(new MobEffectInstance(GLOWING, 60))`.
    fn glow(&mut self, uuid: &Uuid);
}

/// `BlockPos.closerToCenterThan(position, distance)`.
pub fn near_centre(pos: [i32; 3], p: [f64; 3], distance: f64) -> bool {
    let d = |i: usize| pos[i] as f64 + 0.5 - p[i];
    d(0) * d(0) + d(1) * d(1) + d(2) * d(2) < distance * distance
}

impl Bell {
    /// `triggerEvent(EVENT_BELL_RING, face)` at game time `time`
    /// (`updateEntities`, then the counters).
    pub fn ring(&mut self, pos: [i32; 3], time: i64, world: &mut dyn BellWorld) {
        if time > self.last_search + SEARCH_EVERY || self.nearby.is_none() {
            self.last_search = time;
            let [x, y, z] = pos.map(f64::from);
            let around = Aabb::new(
                [x - SEARCH, y - SEARCH, z - SEARCH],
                [x + 1.0 + SEARCH, y + 1.0 + SEARCH, z + 1.0 + SEARCH],
            );
            self.nearby = Some(world.living_in(&around));
        }
        for uuid in self.nearby.clone().unwrap_or_default() {
            if world
                .near(&uuid)
                .is_some_and(|n| n.alive && near_centre(pos, n.position, HEAR))
            {
                world.hear(&uuid, time);
            }
        }
        self.resonation_ticks = 0;
        self.ticks = 0;
        self.shaking = true;
    }

    /// `serverTick`: whether its resonance began this tick (the owner plays
    /// `block.bell.resonate`).
    pub fn tick(&mut self, pos: [i32; 3], world: &mut dyn BellWorld) -> bool {
        if self.shaking {
            self.ticks += 1;
        }
        if self.ticks >= DURATION {
            self.shaking = false;
            self.ticks = 0;
        }
        let mut began = false;
        if self.ticks >= BEFORE_RESONATION
            && self.resonation_ticks == 0
            && self.raiders(pos, world, HEAR).next().is_some()
        {
            self.resonating = true;
            began = true;
        }
        if self.resonating {
            if self.resonation_ticks < RESONATION {
                self.resonation_ticks += 1;
            } else {
                // `makeRaidersGlow`.
                let glowing: Vec<Uuid> = self.raiders(pos, world, HIGHLIGHT).collect();
                for uuid in &glowing {
                    world.glow(uuid);
                }
                self.resonating = false;
            }
        }
        began
    }

    /// The cached raiders alive within `distance` of its centre.
    fn raiders<'a>(
        &'a self,
        pos: [i32; 3],
        world: &'a dyn BellWorld,
        distance: f64,
    ) -> impl Iterator<Item = Uuid> + 'a {
        self.nearby.iter().flatten().copied().filter(move |uuid| {
            world
                .near(uuid)
                .is_some_and(|n| n.alive && n.raider && near_centre(pos, n.position, distance))
        })
    }

    /// Whether ticking it changes nothing until its next ring, and its cache
    /// would be searched again by then: its owner may drop it.
    pub fn idle(&self, time: i64) -> bool {
        !self.shaking && !self.resonating && time > self.last_search + SEARCH_EVERY
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[derive(Default)]
    struct Scene {
        mobs: HashMap<Uuid, Near>,
        heard: Vec<(Uuid, i64)>,
        glowing: Vec<Uuid>,
    }

    impl BellWorld for Scene {
        fn living_in(&self, b: &Aabb) -> Vec<Uuid> {
            let mut found: Vec<Uuid> = self
                .mobs
                .iter()
                .filter(|(_, n)| {
                    (0..3).all(|i| n.position[i] > b.min[i] && n.position[i] < b.max[i])
                })
                .map(|(u, _)| *u)
                .collect();
            found.sort();
            found
        }
        fn near(&self, uuid: &Uuid) -> Option<Near> {
            self.mobs.get(uuid).copied()
        }
        fn hear(&mut self, uuid: &Uuid, time: i64) {
            self.heard.push((*uuid, time));
        }
        fn glow(&mut self, uuid: &Uuid) {
            self.glowing.push(*uuid);
        }
    }

    fn raider(x: f64) -> Near {
        Near {
            position: [x, 64.0, 0.5],
            alive: true,
            raider: true,
        }
    }

    #[test]
    fn resonance_at_five_and_glow_at_forty_five() {
        let mut scene = Scene::default();
        scene.mobs.insert([20; 16], raider(20.5));
        scene.mobs.insert([40; 16], raider(40.5));
        scene.mobs.insert([60; 16], raider(60.5));
        let pos = [0, 64, 0];
        let mut bell = Bell::default();
        bell.ring(pos, 100, &mut scene);
        // Within 32 hear it; the cache reaches 48 (and the box's corner).
        assert_eq!(scene.heard, vec![([20; 16], 100)]);
        assert_eq!(bell.nearby.as_ref().unwrap().len(), 2);
        let mut began = Vec::new();
        for tick in 1..=60 {
            if bell.tick(pos, &mut scene) {
                began.push(tick);
            }
            if tick == 44 {
                assert!(scene.glowing.is_empty());
            }
            if tick == 45 {
                assert_eq!(scene.glowing, vec![[20; 16], [40; 16]]);
            }
        }
        assert_eq!(began, vec![5]);
        assert!(!bell.shaking && !bell.resonating);
        assert!(!bell.idle(160) && bell.idle(161));
    }

    #[test]
    fn no_raider_within_32_no_resonance() {
        let mut scene = Scene::default();
        scene.mobs.insert([40; 16], raider(40.5));
        let mut bell = Bell::default();
        bell.ring([0, 64, 0], 0, &mut scene);
        assert!((0..60).all(|_| !bell.tick([0, 64, 0], &mut scene)));
        assert!(scene.glowing.is_empty());
    }

    #[test]
    fn a_second_ring_within_60_ticks_keeps_the_cache() {
        let mut scene = Scene::default();
        let mut bell = Bell::default();
        bell.ring([0, 64, 0], 0, &mut scene);
        scene.mobs.insert([1; 16], raider(5.5));
        bell.ring([0, 64, 0], 60, &mut scene);
        assert!(scene.heard.is_empty());
        bell.ring([0, 64, 0], 61, &mut scene);
        assert_eq!(scene.heard, vec![([1; 16], 61)]);
    }
}
