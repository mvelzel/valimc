//! What piglins and piglin brutes share (vanilla's `AbstractPiglin` and
//! `PiglinAi`'s part for both):
//!
//! - **Anger**: hurt by what it may fight, one is angry at it for 30 seconds
//!   and tells the adults around it, each of which turns on it if that is
//!   nearer than whom it is angry at. Under universal anger all turn on the
//!   nearest player they see.
//! - **Turning**, with hoglins: more than fifteen seconds (`outside`) in a
//!   dimension that is not theirs, unless immune, and one becomes another
//!   mob, dazed.

use crate::mobs::ai::brain::behaviors as bs;
use crate::mobs::ai::brain::fight;
use crate::mobs::ai::brain::sensors;
use crate::mobs::ai::brain::{Activity, Mem, MemValue};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::think;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::facts::MobFacts;
use crate::mobs::level::Difficulty;
use crate::mobs::living::mob::add_effect;
use crate::mobs::model::{Mob, Rung};
use crate::mobs::monsters::{entity, flag, int};
use crate::mobs::sensing::{Entity, Kind as RefKind, Ref};
use crate::mobs::term::Value;

/// How long one stays itself outside the Nether (`CONVERSION_TIME`).
const TURNS: i64 = 300;

/// What a piglin's or brute's reaction asks of another (`{:brain, uuid, fun}`).
#[derive(Clone, Debug, PartialEq)]
pub enum Change {
    /// `anger_if_closer/2`.
    AngerIfCloser(Ref),
    /// `retreat_from_nearest/2`, a piglin's only.
    RetreatFromNearest(Ref),
    /// `broadcastUniversalAnger`: at the nearest player it sees.
    AngerAtNearestPlayer,
    /// `dontKillAnyMoreHoglinsForAWhile`.
    DontHunt,
}

/// The types piglins' anger tells apart.
#[derive(Clone, Copy, Debug)]
pub struct Band {
    pub piglin: u16,
    pub brute: u16,
    pub hoglin: u16,
    pub zombified: u16,
}

impl Band {
    pub fn new(facts: &MobFacts) -> Result<Band, String> {
        Ok(Band {
            piglin: entity(facts, super::piglin::PIGLIN)?,
            brute: entity(facts, super::piglin_brute::BRUTE)?,
            hoglin: entity(facts, super::hoglin::HOGLIN)?,
            zombified: entity(facts, "minecraft:zombified_piglin")?,
        })
    }

    /// `findNearbyAdultPiglins`: of the living near it, seen or not.
    pub fn nearby(&self, t: &Turn) -> Vec<Ref> {
        let mut near = t.mem_refs(Mem::NearestLivingEntities);
        near.retain(|r| match t.sensing.entity(r) {
            Some(Entity::Mob(m)) => {
                (m.type_id == self.piglin || m.type_id == self.brute) && !m.baby
            }
            _ => false,
        });
        near
    }

    /// `PiglinAi.maybeRetaliate`.
    pub fn retaliate(&self, t: &mut Turn, attacker: &Seen) {
        if t.active(Activity::Avoid)
            || !sensors::attackable_ignoring_sight(t, &attacker.reference)
            || fight::much_farther(t, attacker, 4.0)
        {
            return;
        }
        if attacker.kind() == RefKind::Player && t.level.rules.universal_anger {
            self.anger_nearest_player(t, attacker);
            broadcast(t, Mem::NearbyAdultPiglins, Change::AngerAtNearestPlayer);
        } else {
            self.set_anger(t, attacker);
            let change = Change::AngerIfCloser(attacker.reference);
            broadcast(t, Mem::NearbyAdultPiglins, change);
        }
    }

    /// `setAngerTargetToNearestTargetablePlayerIfFound`.
    pub fn anger_nearest_player(&self, t: &mut Turn, otherwise: &Seen) {
        let nearest = t.remembered(Mem::NearestVisibleAttackablePlayer);
        self.set_anger(t, nearest.as_ref().unwrap_or(otherwise));
    }

    /// `PiglinAi.setAngerTarget`: angry for 30 seconds at a target it can
    /// attack.
    pub fn set_anger(&self, t: &mut Turn, target: &Seen) {
        if !sensors::attackable_ignoring_sight(t, &target.reference) {
            return;
        }
        t.forget(Mem::CantReachWalkTargetSince);
        t.remember_for(Mem::AngryAt, MemValue::Ref(target.reference), 600);
        if target.type_id == Some(self.hoglin) && hunts(t) {
            dont_hunt(t);
        }
        if target.kind() == RefKind::Player && t.level.rules.universal_anger {
            t.remember_for(Mem::UniversalAnger, MemValue::True, 600);
        }
    }

    // `setAngerTargetIfCloserThanCurrent`.
    fn anger_if_closer(&self, t: &mut Turn, r: Ref) {
        let Some(new) = t.entity(Some(&r)) else {
            return;
        };
        // A hoglin only to one that hunts, and only one to be hunted.
        if new.type_id == Some(self.hoglin) {
            let fair = t
                .sensing
                .mob(&r.uuid)
                .is_some_and(|m| m.huntable && !m.baby);
            if !fair || !hunts(t) {
                return;
            }
        }
        let current = t.remembered(Mem::AngryAt);
        let nearest = match current {
            Some(c) if bs::distance_sq(t, &c) < bs::distance_sq(t, &new) => c,
            _ => new,
        };
        if current.is_none_or(|c| c.reference != nearest.reference) {
            self.set_anger(t, &nearest);
        }
    }

    /// What another asked of it, but for a piglin's own.
    pub fn change(&self, t: &mut Turn, change: &Change) {
        match change {
            Change::AngerIfCloser(r) => self.anger_if_closer(t, *r),
            Change::AngerAtNearestPlayer => {
                if let Some(p) = t.remembered(Mem::NearestVisibleAttackablePlayer) {
                    self.set_anger(t, &p);
                }
            }
            Change::DontHunt => dont_hunt(t),
            Change::RetreatFromNearest(_) => {}
        }
    }
}

/// `canHunt`: a piglin that may; a brute never does and has no such data.
fn hunts(t: &Turn) -> bool {
    t.data().get("cannot_hunt").and_then(Value::as_bool) == Some(false)
}

/// `dontKillAnyMoreHoglinsForAWhile`: 30 to 120 seconds (the level's
/// random). A brute's brain has no place for it.
pub fn dont_hunt(t: &mut Turn) {
    let n = t.level_int(1801) as i64;
    if t.data().get("cannot_hunt").is_some() {
        t.remember_for(Mem::HuntedRecently, MemValue::True, 600 + n);
    }
}

/// `broadcastAngerTarget` / `broadcastRetreat`: each mob of `list`.
pub fn broadcast(t: &mut Turn, list: Mem, change: Change) {
    for r in t.mem_refs(list) {
        if r.kind == RefKind::Mob {
            t.change_brain(r.uuid, Box::new(change.clone()));
        }
    }
}

// ## Turning

/// `isConverting`: outside the dimensions that are safe for it (by
/// `EnvironmentAttributes.PIGLINS_ZOMBIFY`), unless immune.
pub fn turning(t: &Turn) -> bool {
    let safe = &t.level.facts.hostile.piglins_safe;
    let here = t.level.dimension.as_str();
    !flag(t.data(), "immune")
        && !t.mob.body.mob.no_ai
        && !safe
            .iter()
            .any(|d| d.strip_prefix("minecraft:") == Some(here))
}

/// Counts a tick of a mob that is turning; whether it turns now.
pub fn outside(t: &mut Turn) -> bool {
    let time = if turning(t) {
        int(t.data(), "time_in_overworld") + 1
    } else {
        0
    };
    let data = &mut t.mob.body.data;
    if int(data, "time_in_overworld") != time {
        data.set("time_in_overworld", Value::Int(time));
    }
    time > TURNS
}

/// `AbstractPiglin.customServerAiStep`: a tick outside the Nether, and once
/// it turns its sound (not in peaceful), what it lets go of and the
/// zombified piglin it becomes.
pub fn step(t: &mut Turn, zombified: u16, sound: &str, lets_go: impl FnOnce(&mut Turn)) {
    if !outside(t) {
        return;
    }
    if t.level.difficulty != Difficulty::Peaceful {
        if let Some(sound) = t.level.facts.sounds.id(sound) {
            think::make_sound(t, sound);
        }
    }
    lets_go(t);
    t.effect(Effect::Convert(zombified));
}

/// Whether type `id` is a piglin or a brute.
pub fn is(facts: &MobFacts, id: u16) -> bool {
    matches!(
        facts.entities.name(id),
        Some(super::piglin::PIGLIN | super::piglin_brute::BRUTE)
    )
}

/// What a mob of type `ty` that turned starts with: nausea for ten seconds.
pub fn daze(facts: &MobFacts, ty: u16, mob: &mut Mob) {
    if let Some(id) = facts.effects.id("minecraft:nausea") {
        let rung = Rung {
            ticks: 200,
            amplifier: 0,
            ambient: false,
            particles: true,
            icon: true,
        };
        add_effect(facts, ty, mob, id as i32, rung);
    }
}
