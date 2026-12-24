//! Creakings (vanilla's `Creaking` and `CreakingAi`, VMC-043m4): a monster
//! with a brain that stands still while a player looks at it.
//!
//! - **Seen** (`checkCanMove`): a player within its follow range who looks
//!   toward its eyes, feet or middle with nothing in between that hides it.
//!   One that is not after anyone wakes from a look within twelve blocks and
//!   goes for who looked; one that is awake freezes. Without a player to
//!   fight near it calms down.
//! - **Frozen** it neither walks, looks around, jumps nor hits, and nothing
//!   pushes it.
//! - **Bound to a heart** (`home`) no hit hurts it but one that bypasses
//!   invulnerability: it sways, and its heart feels it when a player did it
//!   (`heart_hurt`, which its heart's ticker takes). It walks no farther than
//!   32 blocks from its heart. A heart that breaks takes it down
//!   (`tearing_down`): it twitches for 45 ticks and crumbles. One no heart
//!   holds any more (`unprotected`) dies at once.

use crate::mobs::ai::brain::behavior as b;
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::fight;
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Sensor,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::navigation;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::combat::{self, Event, Family, Hit, Outcome, Rules, SoundKind};
use crate::mobs::facts::{MobFacts, Slot};
use crate::mobs::kinds::{Kind, NavSpec, Registered};
use crate::mobs::level::Level;
use crate::mobs::living::damage::Spared;
use crate::mobs::living::mob as living_mob;
use crate::mobs::model::{Body, FamilyData, NativeMob};
use crate::mobs::monsters::{entity, fields, flag, int, item_tag, value};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{sight, Ref, SensedPlayer, Uuid};
use crate::mobs::term::{Atom, Value, NIL};
use crate::path::types;
use std::any::Any;

pub const CREAKING: &str = "minecraft:creaking";

/// `INVULNERABILITY_ANIMATION_DURATION`: the ticks after a hit it feels no
/// other.
const SWAY: i64 = 8;
/// `TWITCH_DEATH_DURATION`: it crumbles the tick after.
const TWITCH: i64 = 45;
/// `ACTIVATION_RANGE_SQ`.
const NEAR: f64 = 144.0;
/// `isLookingAtMe`'s cone, whatever the distance.
const CONE: f64 = 0.5;

/// What deals damage and is neither living nor a projectile.
const LIFELESS: [&str; 7] = [
    "minecraft:area_effect_cloud",
    "minecraft:end_crystal",
    "minecraft:evoker_fangs",
    "minecraft:falling_block",
    "minecraft:lightning_bolt",
    "minecraft:tnt",
    "minecraft:tnt_minecart",
];

// Its tests and its finder (tags).
const ACTIVE: u32 = 1;
const CAN_MOVE: u32 = 2;
const PLAYER: u32 = 1;
const UNREACHABLE: u32 = 1;

/// The creaking family.
pub struct Creaking {
    types: [&'static str; 1],
    /// The damage types that reach one bound to a heart.
    bypassing: Vec<u16>,
    /// `#gaze_disguise_equipment`.
    disguises: Vec<i32>,
}

impl Creaking {
    pub fn new(facts: &MobFacts) -> Result<Creaking, String> {
        entity(facts, CREAKING)?;
        Ok(Creaking {
            types: [CREAKING],
            bypassing: (0..facts.damage_types.types.len() as u16)
                .filter(|&id| facts.damage_tag(id, "minecraft:bypasses_invulnerability"))
                .collect(),
            disguises: item_tag(facts, "minecraft:gaze_disguise_equipment"),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[
            ("can_move", Value::bool(true)),
            ("active", Value::bool(false)),
            ("tearing_down", Value::bool(false)),
            ("home", NIL),
            ("unprotected", Value::bool(false)),
            ("heart_hurt", Value::bool(false)),
            ("sway", Value::Int(0)),
            ("twitch", Value::Int(0)),
        ])
    }

    /// `checkCanMove`.
    fn check_can_move(&self, t: &mut Turn) -> bool {
        let players = t.mem_refs(Mem::NearestPlayers);
        let active = is_active(t.data());
        let mut fair = false;
        for r in players {
            if t.entity(Some(&r)).is_none() || !t.can_attack(&r) || t.teammate(&r) {
                continue;
            }
            fair = true;
            if !(self.looked_at(t, &r, active)) {
                continue;
            }
            if active {
                return false;
            }
            if t.entity(Some(&r))
                .is_some_and(|p| t.distance_sq(p.position) < NEAR)
            {
                activate(t, r);
                return false;
            }
        }
        if !fair && active {
            deactivate(t);
        }
        true
    }

    /// Whether player `r` looks at it; awake, not through a disguise.
    fn looked_at(&self, t: &Turn, r: &Ref, active: bool) -> bool {
        let Some(p) = t.sensing.players.iter().find(|p| p.uuid == r.uuid) else {
            return false;
        };
        let disguised = || {
            p.equipped(Slot::Head)
                .is_some_and(|head| self.disguises.contains(&head))
        };
        if active && disguised() {
            return false;
        }
        let [x, y, z] = t.pos();
        let eye = t.eye_y();
        let scale = f(t.attribute("minecraft:scale"));
        [eye, y + 0.5 * scale, (eye + y) / 2.0]
            .into_iter()
            .any(|gaze| gazes(t.level, p, [x, gaze, z]))
    }
}

/// `isLookingAtMe` of one height: within the cone, and seen past what one
/// sees through (`ClipContext.Block.VISUAL`).
fn gazes(level: &Level, p: &SensedPlayer, at: [f64; 3]) -> bool {
    let look = fmath::normalize(fmath::view_vector(p.pitch, p.yaw));
    let eye = [p.position[0], p.position[1] + p.eye, p.position[2]];
    let way = fmath::normalize([at[0] - eye[0], at[1] - eye[1], at[2] - eye[2]]);
    let dot = look[0] * way[0] + look[1] * way[1] + look[2] * way[2];
    dot > 1.0 - CONE && sight::visible(level, eye, at)
}

fn is_active(data: &FamilyData) -> bool {
    flag(data, "active")
}

/// `canMove`.
fn can_move(data: &FamilyData) -> bool {
    data.get("can_move").and_then(Value::as_bool) != Some(false)
}

/// `getHomePos`.
fn home(data: &FamilyData) -> Option<[i32; 3]> {
    let [x, y, z] = data.get("home")?.as_tuple_n::<3>()?;
    Some([x.as_int()? as i32, y.as_int()? as i32, z.as_int()? as i32])
}

/// `tickDeath` of one its heart tears down, a tick on: whether it crumbles
/// now; None for every other death.
pub fn twitch(body: &mut Body) -> Option<bool> {
    let torn = body.entity_type == CREAKING && flag(&body.data, "tearing_down");
    if !torn || home(&body.data).is_none() {
        return None;
    }
    let ticks = int(&body.data, "twitch") + 1;
    body.data.set("twitch", Value::Int(ticks));
    Some(ticks > TWITCH)
}

/// `gameEvent(ENTITY_ACTION)`.
fn act(t: &mut Turn) {
    let cell = t.block();
    t.effect(Effect::GameEvent {
        event: "entity_action",
        cell,
    });
}

fn activate(t: &mut Turn, player: Ref) {
    t.remember(Mem::AttackTarget, MemValue::Ref(player));
    act(t);
    t.make_sound("minecraft:entity.creaking.activate", 1.0);
    t.mob.body.data.set("active", Value::bool(true));
}

fn deactivate(t: &mut Turn) {
    t.forget(Mem::AttackTarget);
    act(t);
    t.make_sound("minecraft:entity.creaking.deactivate", 1.0);
    t.mob.body.data.set("active", Value::bool(false));
}

/// `stopInPlace`.
fn stop(t: &mut Turn) {
    navigation::stop(t);
    let body = &mut t.mob.body;
    body.velocity = [0.0; 3];
    let motion = &mut body.mob.motion;
    motion.strafe = 0.0;
    motion.up = 0.0;
    motion.forward = 0.0;
    motion.speed = 0.0;
}

impl BrainFamily for Creaking {
    fn as_any(&self) -> &dyn Any {
        self
    }

    fn brain(
        &self,
        _facts: &MobFacts,
        uuid: &Uuid,
        _data: &FamilyData,
        random: &mut LegacyRandom,
    ) -> Brain {
        let [wander] = super::gates(uuid, [0x3A2D]);
        let speed = Speed::of(0.3);
        Brain::new(
            &[(Sensor::NearestLiving, 20), (Sensor::Players, 20)],
            vec![
                Package::from(
                    Activity::Core,
                    0,
                    vec![
                        bs::swim_when(Test::Family(CAN_MOVE), 0.8),
                        bs::look_sink(45, 90),
                        bs::move_sink(150, 250),
                    ],
                    Conds::NONE,
                    &[],
                ),
                Package::from(
                    Activity::Idle,
                    10,
                    vec![
                        fight::start_attacking(Test::Family(ACTIVE), PLAYER),
                        bs::look_sometimes(Pick::Any, 8.0, (30, 60)),
                        b::run_one(
                            vec![
                                (bs::stroll(f(0.3), 10, 7, Test::Always), 2),
                                (bs::walk_to_look_target(Test::Always, speed, 3), 2),
                                (b::do_nothing(30, 60), 1),
                            ],
                            wander,
                            Conds::NONE,
                        ),
                    ],
                    Conds::NONE,
                    &[],
                ),
                Package::from(
                    Activity::Fight,
                    10,
                    vec![
                        fight::walk_to_target(Speed::of(1.0)),
                        fight::melee(Test::Family(CAN_MOVE), 40),
                        fight::stop_if_invalid(Some(UNREACHABLE), true, None),
                    ],
                    Conds::new(&[(Mem::AttackTarget, Cond::Present)]),
                    &[],
                ),
            ],
            random,
            None,
            &[],
        )
    }

    /// `CreakingAi.updateActivity`.
    fn update_activity(&self, t: &mut Turn) {
        if can_move(t.data()) {
            t.first_valid(&[Activity::Fight, Activity::Idle]);
        } else {
            t.first_valid(&[Activity::Idle]);
        }
        let target = t.mem_ref(Mem::AttackTarget);
        t.put_target(target);
    }

    /// None while it is after someone.
    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        if is_active(t.data()) {
            None
        } else {
            t.level.facts.sounds.id("minecraft:entity.creaking.ambient")
        }
    }

    fn test(&self, t: &mut Turn, tag: u32) -> bool {
        match tag {
            ACTIVE => is_active(t.data()),
            _ => can_move(t.data()),
        }
    }

    fn find(&self, t: &mut Turn, _tag: u32) -> Option<Seen> {
        t.remembered(Mem::NearestVisibleAttackablePlayer)
    }

    /// `!isAttackTargetStillReachable`.
    fn stop_when(&self, t: &mut Turn, _tag: u32, target: &Seen) -> bool {
        !t.mem_refs(Mem::NearestVisibleAttackablePlayers)
            .contains(&target.reference)
    }
}

impl Hooks for Creaking {
    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }

    fn walk_value(&self, _t: &mut Turn, _pos: [i32; 3]) -> Option<f64> {
        Some(0.0)
    }

    fn frozen(&self, t: &Turn) -> bool {
        !can_move(t.data())
    }

    fn holds_body(&self, t: &Turn) -> bool {
        !can_move(t.data())
    }

    fn home(&self, t: &Turn) -> Option<[i32; 3]> {
        home(t.data())
    }

    /// `setTransient`'s: what a heart keeps alive fears nothing.
    fn malus(&self, t: &Turn, kind: u8) -> Option<f64> {
        home(t.data())?;
        match kind {
            types::DAMAGING | types::POWDER_SNOW | types::LAVA => Some(8.0),
            types::FIRE | types::FIRE_IN_NEIGHBOR => Some(0.0),
            _ => None,
        }
    }

    /// `doHurtTarget` and its `playAttackSound`.
    fn hit(&self, t: &mut Turn, _target: &Seen) {
        t.effect(Effect::Event(4));
        t.make_sound("minecraft:entity.creaking.attack", 1.0);
    }
}

impl Family for Creaking {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Creaking::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let data = &body.data;
        let at = data.get("home").cloned().unwrap_or(NIL);
        vec![
            value(
                "creaking_can_move",
                Value::bool(can_move(data)),
                Value::bool(true),
            ),
            value(
                "creaking_active",
                Value::bool(is_active(data)),
                Value::bool(false),
            ),
            value(
                "creaking_tearing_down",
                Value::bool(flag(data, "tearing_down")),
                Value::bool(false),
            ),
            value("creaking_home", at, NIL),
        ]
    }

    fn knockback(&self, body: &Body) -> bool {
        can_move(&body.data)
    }

    fn braced(&self, body: &Body) -> bool {
        !can_move(&body.data)
    }

    fn fire_proof(&self, body: &Body) -> bool {
        home(&body.data).is_some()
    }

    /// `hurtServer` of one bound to a heart.
    fn own_hurt(
        &self,
        rules: &Rules,
        mob: &mut NativeMob,
        hit: &Hit,
    ) -> Option<Option<(Vec<Event>, Outcome)>> {
        home(&mob.body.data)?;
        if self.bypassing.contains(&hit.source) {
            return None;
        }
        let ty = rules.of(&mob.body.entity_type)?;
        let immune = living_mob::immune(rules.living, ty, hit.source)
            || rules.facts.damage_tag(hit.source, "minecraft:is_fire");
        if immune || int(&mob.body.data, "sway") > 0 || !living_mob::alive(&mob.body.mob) {
            return Some(None);
        }
        let blamed = living_mob::blame(rules.living, ty, &mut mob.body.mob, hit);
        // A living thing or a projectile struck it, else what a player did.
        let struck = hit
            .direct
            .as_ref()
            .is_some_and(|d| !LIFELESS.contains(&d.entity_type.as_str()));
        if !struck && !blamed {
            return Some(None);
        }
        // Its next tick makes the game event.
        mob.body.data.set("sway", Value::Int(SWAY));
        let mut events = vec![Event::Entity(66)];
        // Its heart holds it: what no heart holds dies on its next tick.
        if blamed {
            mob.body.data.set("heart_hurt", Value::bool(true));
        }
        let uuid = mob.uuid;
        events.extend(combat::voice(
            rules,
            ty,
            &mut mob.body,
            &uuid,
            "minecraft:entity.creaking.sway",
            SoundKind::Hurt,
        ));
        let position = mob.position;
        combat::follow_up(rules, &mut mob.body, position, hit, &mut events);
        Some(Some((
            events,
            Outcome {
                full: true,
                died: false,
                saved: false,
                spared: Spared::default(),
                absorbed: None,
                turned: false,
            },
        )))
    }

    fn unstirred(&self, body: &Body) -> bool {
        home(&body.data).is_some()
    }

    /// `creakingDeathEffects`.
    fn torn(&self, rules: &Rules, body: &mut Body, uuid: &Uuid) -> Vec<Event> {
        body.data.set("tearing_down", Value::bool(true));
        let twitch = "minecraft:entity.creaking.twitch";
        let sound = rules
            .of(&body.entity_type)
            .and_then(|ty| combat::voice(rules, ty, body, uuid, twitch, SoundKind::Death));
        std::iter::once(Event::Entity(3)).chain(sound).collect()
    }
}

impl Kind for Creaking {
    fn module(&self) -> &'static str {
        "Valimc.Entity.Creaking"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    /// A brain mob registers no goals.
    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    fn navigation(&self, _type_id: u16) -> NavSpec {
        NavSpec {
            can_float: true,
            ..NavSpec::default()
        }
    }

    fn egg_baby(&self, _t: &mut Turn) -> Option<Body> {
        None
    }

    /// It freezes, sways and thaws while it dies too.
    fn dying(&self) -> bool {
        true
    }

    /// `tick`'s start: no heart, no creaking.
    fn tick_start(&self, t: &mut Turn) {
        let lost = home(t.data()).is_some() && flag(t.data(), "unprotected");
        let health = &mut t.mob.body.mob.living.health;
        if lost && health.value > 0.0 {
            health.value = 0.0;
            // `tickDeath` counts this tick already.
            health.death_ticks = 1;
        }
    }

    /// `aiStep`'s start.
    fn before_ai(&self, t: &mut Turn) {
        let sway = int(t.data(), "sway");
        if sway == SWAY {
            act(t);
        }
        if sway > 0 {
            t.mob.body.data.set("sway", Value::Int(sway - 1));
        }
        let was = can_move(t.data());
        let now = self.check_can_move(t);
        if now == was {
            return;
        }
        act(t);
        if now {
            t.make_sound("minecraft:entity.creaking.unfreeze", 1.0);
        } else {
            stop(t);
            t.make_sound("minecraft:entity.creaking.freeze", 1.0);
        }
        t.mob.body.data.set("can_move", Value::bool(now));
    }

    fn step_sound(&self, t: &mut Turn) {
        t.sound("minecraft:entity.creaking.step", f(0.15), 1.0);
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Creaking::data_of()
    }
}
