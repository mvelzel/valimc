//! The raider base (VMC-044d1): vanilla's `PatrollingMonster`, `Raider` and
//! `AbstractIllager` as the raider families share them.
//!
//! - **Data** (saved): its patrol target, whether it leads or walks a
//!   patrol, its raid (the raid's id, VMC-044e1) and wave, whether it may
//!   join a raid, whether it celebrates (synced), its ticks outside a raid
//!   and, once dead in a raid, the player who killed it (`raid_hero`).
//! - **Raids** (VMC-044e1, `mobs::raids`): one that may join raids and has
//!   none joins the raid where it stands every 20 game ticks; in a raid it
//!   never despawns and a player or golem it hunts keeps it busy. Its raid
//!   goals stay idle until VMC-044e3.
//! - **Spawning** (`finalizeSpawn`): it may join raids unless it is a
//!   naturally spawned witch; outside patrols, events and structures the
//!   level draws whether it leads a patrol; a leader wears the ominous
//!   banner, which it always drops; a patrol's member patrols.
//! - **Goals**: `LongDistancePatrolGoal` (a leader walks ten blocks at a time
//!   toward its patrol target, sidestepping, and hands each step to the
//!   raiders around it) and `HoldGroundAttackGoal` (a patrolling raider that
//!   sees a target first stands and shouts it to the raiders near).
//! - **Allies** (`AbstractIllager`): an illager never targets an illager
//!   friend or a baby villager.

use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::mind::MindState;
use crate::mobs::ai::navigation;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Kinds, Turn};
use crate::mobs::facts::MobFacts;
use crate::mobs::model::{Body, FamilyData, Slot};
use crate::mobs::monsters::{fields, flag, put_drop_chance, value};
use crate::mobs::raids;
use crate::mobs::sensing::{inflate, Entity, Kind as RefKind, Ref, Uuid};
use crate::mobs::term::{Atom, Value, NIL};

/// What the raider families know of the others.
#[derive(Clone, Debug)]
pub struct Raiders {
    /// `#raiders` (`PatrollingMonster`s and `Raider`s).
    pub raiders: Vec<u16>,
    /// `#illager_friends`, an illager's allies.
    pub friends: Vec<u16>,
    /// `AbstractVillager`s: villagers and wandering traders.
    pub villagers: Vec<u16>,
    /// `Raid.getOminousBannerInstance`, as the mob facts hold it.
    pub banner: Value,
}

impl Raiders {
    pub fn new(facts: &MobFacts) -> Result<Raiders, String> {
        let tag = |name: &str| -> Vec<u16> {
            facts
                .tags
                .get("minecraft:entity_type", name)
                .unwrap_or_default()
                .iter()
                .map(|&id| id as u16)
                .collect()
        };
        let villagers = ["minecraft:villager", "minecraft:wandering_trader"]
            .iter()
            .map(|name| crate::mobs::monsters::entity(facts, name))
            .collect::<Result<_, _>>()?;
        Ok(Raiders {
            raiders: tag("minecraft:raiders"),
            friends: tag("minecraft:illager_friends"),
            villagers,
            banner: facts.ominous_banner.clone(),
        })
    }

    /// `Raider.isCaptain`: it leads a patrol and wears the ominous banner.
    pub fn captain(&self, body: &Body) -> bool {
        let head = body.mob.equipment.get(Slot::Head);
        flag(&body.data, "patrol_leader") && !self.banner.is_nil() && head == Some(&self.banner)
    }

    /// What the `type_specific/raider` loot predicate reads: whether it is a
    /// captain and whether it is in a raid (`hasRaid`: its own; a raid
    /// near it that it is not in is not seen here).
    pub fn loot_properties(&self, body: &Body) -> Vec<(String, String)> {
        vec![
            ("raider/is_captain".into(), self.captain(body).to_string()),
            (
                "raider/has_raid".into(),
                raid_of(&body.data).is_some().to_string(),
            ),
        ]
    }

    /// `AbstractIllager.canAttack` and `considersEntityAsAlly`: not a baby
    /// villager, not an illager friend (teams are not modelled).
    pub fn illager_can_attack<X>(&self, target: Entity<'_, X>) -> bool {
        let Entity::Mob(m) = target else { return true };
        !(self.friends.contains(&m.type_id) || m.baby && self.villagers.contains(&m.type_id))
    }
}

/// A raider's fresh data.
pub fn data() -> Vec<(Atom, Value)> {
    fields(&[
        ("patrol_target", NIL),
        ("patrol_leader", Value::bool(false)),
        ("patrolling", Value::bool(false)),
        ("wave", Value::Int(0)),
        ("can_join_raid", Value::bool(false)),
        ("celebrating", Value::bool(false)),
        ("ticks_outside_raid", Value::Int(0)),
        ("raid", NIL),
        ("raid_hero", NIL),
    ])
}

/// The raid a raider's data names (VMC-044e1).
pub fn raid_of(data: &FamilyData) -> Option<Uuid> {
    data.get("raid")?.as_binary()?.try_into().ok()
}

/// `getCurrentRaid()`: the raid its data names, as the group holds it (one
/// the group does not hold reads as none, and its id is kept).
pub fn current_raid<'l>(t: &'l Turn) -> Option<&'l raids::Spot> {
    let id = raid_of(t.data())?;
    t.level.raids.iter().find(|s| s.id == id)
}

/// `Raider.aiStep` before `super.aiStep()` (VMC-044e1): one that may join
/// raids and has none joins the raid where it stands every 20 game ticks
/// (`getRaidAt`, `Raids.canJoinRaid`: alive and idle at most 2400 ticks)
/// at the raid's current wave; one in a raid hunting a player or an iron
/// golem is not idle.
pub fn ai_step(t: &mut Turn) {
    if !flag(t.data(), "can_join_raid") {
        return;
    }
    if current_raid(t).is_none() {
        if t.level.time % 20 != 0 || t.mind.no_action > raids::MAX_NO_ACTION {
            return;
        }
        let Some(spot) = raids::raid_at(&t.level.raids, t.block()).cloned() else {
            return;
        };
        let data = &mut t.mob.body.data;
        data.set("raid", Value::Binary(spot.id.to_vec()));
        data.set("wave", Value::Int(spot.groups_spawned as i64));
        data.set("can_join_raid", Value::bool(true));
        data.set("ticks_outside_raid", Value::Int(0));
        let uuid = t.uuid;
        t.level.raid_notes.push(raids::Note::Joined {
            raid: spot.id,
            uuid,
            wave: spot.groups_spawned,
        });
    } else if let Some(target) = t.target() {
        let golem = crate::mobs::monsters::entity(t.level.facts, "minecraft:iron_golem").ok();
        if target.reference.kind == RefKind::Player
            || target.type_id.is_some() && target.type_id == golem
        {
            t.mind.no_action = 0;
        }
    }
}

/// A raider killed in a raid by a player names that player
/// (`Raider.die`'s `addHeroOfTheVillage`); its raid reads it at its next
/// tick.
pub fn died(data: &mut FamilyData, killer: Option<&[u8; 16]>) {
    if raid_of(data).is_some() {
        if let Some(k) = killer {
            data.set("raid_hero", Value::Binary(k.to_vec()));
        }
    }
}

/// `applyRaidBuffs` as a wave's raider finishes its spawn: the enchanting
/// odds of its raid's omen level, drawn on its own random.
pub fn raid_odds(t: &mut Turn, reason: &Atom) -> Option<(f32, i64)> {
    if reason.as_str() != "event" {
        return None;
    }
    let spot = current_raid(t)?;
    let odds = raids::enchant_odds(spot.omen_level);
    let wave = t.data().get("wave").and_then(Value::as_int).unwrap_or(0);
    Some((odds, wave))
}

/// Its synced entity data: whether it celebrates.
pub fn values(body: &Body) -> (Atom, Value, Value) {
    value(
        "raider_celebrating",
        Value::bool(flag(&body.data, "celebrating")),
        Value::bool(false),
    )
}

/// Its patrol target.
pub fn patrol_target(data: &FamilyData) -> Option<[i32; 3]> {
    data.get("patrol_target")
        .and_then(Value::as_ivec3)
        .map(|p| p.map(|v| v as i32))
}

/// `setPatrolTarget`: a target, which makes it patrol.
pub fn set_patrol_target(data: &mut FamilyData, target: [i32; 3]) {
    data.set("patrol_target", Value::ivec3(target.map(i64::from)));
    data.set("patrolling", Value::bool(true));
}

/// `Raider.finalizeSpawn` then `PatrollingMonster.finalizeSpawn`, before
/// `Mob`'s draws: whether it may join raids, the leader draw (outside
/// patrols, events and structures; a type that cannot lead draws it too),
/// a leader's banner (head, always dropped) and a patrol member's patrol.
pub fn finalize(t: &mut Turn, reason: &Atom, can_lead: bool, witch: bool) {
    let reason = reason.as_str();
    t.mob
        .body
        .data
        .set("can_join_raid", Value::bool(!witch || reason != "natural"));
    if !matches!(reason, "patrol" | "event" | "structure") {
        let roll = spawn::level_float(t);
        if roll < f(0.06) && can_lead {
            t.mob.body.data.set("patrol_leader", Value::bool(true));
        }
    }
    if flag(&t.mob.body.data, "patrol_leader") {
        let banner = t.level.facts.ominous_banner.clone();
        spawn::equip(t, Slot::Head, (!banner.is_nil()).then_some(banner));
        let facts = t.level.facts;
        put_drop_chance(facts, &mut t.mob.body.mob, Slot::Head, 2.0);
    }
    if reason == "patrol" {
        t.mob.body.data.set("patrolling", Value::bool(true));
        // `PatrolSpawner` (VMC-044d6) has its leader find a target before it
        // places it: within 500 blocks of the origin, at height 0, on the
        // mob's own random.
        if flag(&t.mob.body.data, "patrol_leader") && patrol_target(&t.mob.body.data).is_none() {
            let dx = -500 + t.int(1000);
            let dz = -500 + t.int(1000);
            set_patrol_target(&mut t.mob.body.data, [dx, 0, dz]);
        }
    }
}

/// `Raider.updateNoActionTime`: idle twice as fast whatever the light.
pub const IDLE_STEP: i64 = 2;

/// A change one raider makes to another's data (`Kind::data_change`).
#[derive(Clone, Debug, PartialEq)]
pub enum RaiderChange {
    /// `setPatrolTarget`, from its patrol's leader.
    PatrolTarget([i32; 3]),
}

impl RaiderChange {
    pub fn apply(&self, data: &mut FamilyData) {
        match self {
            RaiderChange::PatrolTarget(p) => set_patrol_target(data, *p),
        }
    }
}

/// A raider's shout: `setAggressive(true)` on another (`Kind::remote_change`).
#[derive(Clone, Debug, PartialEq)]
pub struct Aggressive;

/// Applies a shout to another raider's mind.
pub fn remote_change(mind: &mut MindState, change: &dyn crate::mobs::ai::Opaque) {
    if change.as_any().is::<Aggressive>() {
        mind.aggressive = true;
    }
}

/// `level.getHeightmapPos(MOTION_BLOCKING_NO_LEAVES, p)`.
fn surface(t: &Turn, [x, _, z]: [i32; 3]) -> [i32; 3] {
    let y = crate::mobs::tick::arena_height(t.level, x as i64, z as i64) as i32;
    [x, y, z]
}

/// `LongDistancePatrolGoal(speed, leaderSpeed)`.
#[derive(Clone, Debug, PartialEq)]
pub struct LongDistancePatrol {
    pub speed: f64,
    pub leader_speed: f64,
    pub raiders: Vec<u16>,
    pub cooldown_until: i64,
}

impl LongDistancePatrol {
    pub fn new(speed: f64, leader_speed: f64, raiders: Vec<u16>) -> LongDistancePatrol {
        LongDistancePatrol {
            speed,
            leader_speed,
            raiders,
            cooldown_until: -1,
        }
    }

    // `findPatrolCompanions`: raiders within 16 that may join a patrol
    // (all, without raids), not itself.
    fn companions(&self, t: &mut Turn) -> Vec<Uuid> {
        let b = inflate(&t.bbox(), 16.0, 16.0, 16.0);
        let me = t.uuid;
        t.mobs_in(Kinds::Types(&self.raiders), &b)
            .into_iter()
            .map(|m| m.reference.uuid)
            .filter(|u| *u != me)
            .collect()
    }

    // `PatrollingMonster.findPatrolTarget`: within 500 blocks of it.
    fn find_target(t: &mut Turn) {
        let [x, y, z] = t.block();
        let dx = -500 + t.int(1000);
        let dz = -500 + t.int(1000);
        set_patrol_target(&mut t.mob.body.data, [x + dx, y, z + dz]);
    }

    // `moveRandomly`: a surface spot within 8 blocks.
    fn move_randomly(&self, t: &mut Turn) -> bool {
        let [x, y, z] = t.block();
        let dx = -8 + t.int(16);
        let dz = -8 + t.int(16);
        let p = surface(t, [x + dx, y, z + dz]);
        navigation::move_to(t, p.map(f64::from), self.speed)
    }
}

impl Goal for LongDistancePatrol {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let cooling = t.level.time < self.cooldown_until;
        flag(t.data(), "patrolling")
            && t.target().is_none()
            && patrol_target(t.data()).is_some()
            && !cooling
    }

    fn tick(&mut self, t: &mut Turn) {
        let leader = flag(t.data(), "patrol_leader");
        if !t.mind.navigation.done() {
            return;
        }
        let companions = self.companions(t);
        let Some(target) = patrol_target(t.data()) else {
            return;
        };
        let pos = t.pos();
        let center = target.map(|v| v as f64 + 0.5);
        let near = (0..3).map(|i| (center[i] - pos[i]).powi(2)).sum::<f64>() < 100.0;
        if flag(t.data(), "patrolling") && companions.is_empty() {
            t.mob.body.data.set("patrolling", Value::bool(false));
        } else if leader && near {
            Self::find_target(t);
        } else {
            // Ten blocks toward its target turned 90 radians off its line,
            // on the surface.
            let goal = [
                target[0] as f64 + 0.5,
                target[1] as f64,
                target[2] as f64 + 0.5,
            ];
            let d = [pos[0] - goal[0], pos[1] - goal[1], pos[2] - goal[2]];
            let cos = crate::mobs::mth::cos(90.0) as f64;
            let sin = crate::mobs::mth::sin(90.0) as f64;
            let turned = [d[0] * cos + d[2] * sin, d[1], d[2] * cos - d[0] * sin];
            let aim = [0, 1, 2].map(|i| turned[i] * 0.4 + goal[i]);
            let to = [aim[0] - pos[0], aim[1] - pos[1], aim[2] - pos[2]];
            let length = (to[0] * to[0] + to[1] * to[1] + to[2] * to[2]).sqrt();
            let unit = if length < f(1.0e-5) {
                [0.0; 3]
            } else {
                to.map(|v| v / length)
            };
            let step = [0, 1, 2].map(|i| (unit[i] * 10.0 + pos[i]).floor() as i32);
            let step = surface(t, step);
            let speed = if leader {
                self.leader_speed
            } else {
                self.speed
            };
            if !navigation::move_to(t, step.map(f64::from), speed) {
                self.move_randomly(t);
                self.cooldown_until = t.level.time + 200;
            } else if leader {
                for mob in companions {
                    t.effect(Effect::Own {
                        mob,
                        change: Box::new(RaiderChange::PatrolTarget(step)),
                    });
                }
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Raider.LongDistancePatrol"
    }
}

/// `Raider.HoldGroundAttackGoal(mob, hostileRadius)`.
#[derive(Clone, Debug, PartialEq)]
pub struct HoldGround {
    /// `hostileRadius²`, in floats.
    pub radius_sq: f64,
    pub raiders: Vec<u16>,
}

impl HoldGround {
    pub fn new(radius: f32, raiders: Vec<u16>) -> HoldGround {
        HoldGround {
            radius_sq: (radius * radius) as f64,
            raiders,
        }
    }

    // `getNearbyEntities(Raider, forNonCombat().range(8) ignoring sight and
    // invisibility, box inflated by 8)`: living raiders within 8, not
    // itself.
    fn near(&self, t: &mut Turn) -> Vec<Uuid> {
        let b = inflate(&t.bbox(), 8.0, 8.0, 8.0);
        let me = t.uuid;
        let pos = t.pos();
        t.mobs_in(Kinds::Types(&self.raiders), &b)
            .into_iter()
            .filter(|m| {
                m.reference.uuid != me
                    && m.alive
                    && (0..3)
                        .map(|i| (m.position[i] - pos[i]).powi(2))
                        .sum::<f64>()
                        <= 64.0
            })
            .map(|m| m.reference.uuid)
            .collect()
    }

    fn shout(&self, t: &mut Turn, target: Ref, aggressive: bool) {
        for mob in self.near(t) {
            t.effect(Effect::Alert { mob, target });
            if aggressive {
                t.effect(Effect::Remote {
                    mob,
                    change: Box::new(Aggressive),
                });
            }
        }
    }
}

impl Goal for HoldGround {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let hurt_by_player = t
            .mind
            .hurt_by
            .is_some_and(|(r, _)| r.kind == RefKind::Player);
        current_raid(t).is_none()
            && flag(t.data(), "patrolling")
            && t.target().is_some()
            && !t.mind.aggressive
            && !hurt_by_player
    }

    fn start(&mut self, t: &mut Turn) {
        navigation::stop(t);
        if let Some(target) = t.target() {
            self.shout(t, target.reference, false);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        if let Some(target) = t.target() {
            self.shout(t, target.reference, true);
            t.set_aggressive(true);
        }
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.target() else { return };
        if t.distance_sq(target.position) > self.radius_sq {
            // `getLookControl().setLookAt(target, 30, 30)`: at its eyes.
            let eyes = [target.x(), target.y() + target.eye, target.z()];
            t.look_at(eyes, 30.0, 30.0);
            // `playAmbientSound` (a raider's is its type's).
            if t.int(50) == 0 {
                let sound = t.facts.ambient_sound.as_deref();
                if let Some(sound) = sound.and_then(|n| t.level.facts.sounds.id(n)) {
                    crate::mobs::ai::think::make_sound(t, sound);
                }
            }
        } else {
            t.set_aggressive(true);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Raider.HoldGround"
    }
}
