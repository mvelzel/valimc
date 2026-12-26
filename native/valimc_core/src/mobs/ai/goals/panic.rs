//! `PanicGoal` (`Goals.Panic`): hurt in the last 40 ticks by damage of the
//! `panic_causes` tag, it runs to a random target five blocks around until
//! it gets there; with `water` (a turtle's 7) it first runs to the nearest
//! water within that many blocks around and one up or down.

use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::navigation;
use crate::mobs::ai::random_pos;
use crate::mobs::ai::turn::Turn;
use crate::mobs::animals::tamable;
use crate::mobs::level::{FluidKind, manhattan};

#[derive(Clone, Debug, PartialEq)]
pub struct Panic {
    pub speed: f64,
    pub pos: Option<[f64; 3]>,
    pub running: bool,
    pub water: Option<i32>,
    /// The damage type tag it panics from.
    pub causes: &'static str,
    /// `TamableAnimalPanicGoal`: it teleports to its far owner meanwhile.
    pub tamable: bool,
}

impl Panic {
    pub fn new(speed: f64, water: Option<i32>) -> Panic {
        Panic {
            speed,
            pos: None,
            running: false,
            water,
            causes: CAUSES,
            tamable: false,
        }
    }

    /// `TamableAnimalPanicGoal(speed, causes)`.
    pub fn tamable(speed: f64, causes: &'static str) -> Panic {
        Panic {
            causes,
            tamable: true,
            ..Panic::new(speed, None)
        }
    }

    // `lookForWater`: none from inside a block that collides, else the
    // first water by manhattan distance.
    fn water(&self, t: &Turn) -> Option<[f64; 3]> {
        // `canUse` of a burning mob looks five blocks around.
        let burning = t.mob.body.mob.living.fire_ticks > 0;
        let radius = self.water.or(burning.then_some(5))?;
        let at = t.block();
        if t.level.collides(at) {
            return None;
        }
        manhattan(at, radius, 1, radius)
            .into_iter()
            .find(|&p| t.level.fluid(p) == FluidKind::Water)
            .map(|[x, y, z]| [x as f64, y as f64, z as f64])
    }
}

/// `PanicGoal`'s own causes.
pub const CAUSES: &str = "minecraft:panic_causes";

/// `getLastDamageSource` (40 ticks) of a panicking type.
pub fn panics(t: &Turn) -> bool {
    panics_from(t, CAUSES)
}

/// `shouldPanic` with the damage type tag `causes`.
pub fn panics_from(t: &Turn, causes: &str) -> bool {
    match t.mind.damage {
        Some(d) => t.mind.tick - d.tick <= 40 && t.level.facts.damage_tag(d.source, causes),
        None => false,
    }
}

impl Goal for Panic {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if !panics_from(t, self.causes) {
            return false;
        }
        let pos = match self.water(t) {
            Some(p) => Some(p),
            None => random_pos::default(t, 5, 4),
        };
        match pos {
            Some(p) => {
                self.pos = Some(p);
                true
            }
            None => false,
        }
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        !crate::mobs::ai::navigation::done(t)
    }

    fn start(&mut self, t: &mut Turn) {
        if let Some(p) = self.pos {
            navigation::move_to(t, p, self.speed);
        }
        self.running = true;
    }

    fn stop(&mut self, _t: &mut Turn) {
        self.running = false;
    }

    fn tick(&mut self, t: &mut Turn) {
        if self.tamable && !tamable::unable_to_move(t) && tamable::far(t) {
            tamable::teleport_to_owner(t);
        }
    }

    fn panics(&self) -> bool {
        true
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Goals.Panic"
    }
}
