//! Wardens (vanilla's `Warden`, `WardenAi`, `AngerManagement` and its
//! behaviours, VMC-045c): a blind monster with a brain that hears.
//!
//! - **Anger** is kept per suspect (`Suspects`), up to 150 from one source,
//!   and runs down by one every 20 ticks. From 80 it is angry: at a player
//!   first, then at whom it is angriest at. A suspect it does not sense (out
//!   of its section, or not loaded) waits by its uuid.
//! - **What angers it**: a vibration (`Level::vibrations`, which its owner's
//!   listener gives), what it bumps into, what it sniffs out near, and who
//!   hurts it, whom it fights at once when near.
//! - **Emerging** (summoned by a shrieker) and **digging** away it is buried:
//!   only what bypasses invulnerability hurts it, nothing pushes it.
//! - **Idle** it strolls and sniffs; a disturbance it goes to; at whom it is
//!   angry it roars, then fights: its melee puts a shield away for five
//!   seconds, its sonic boom comes from 15 blocks when it cannot reach.
//!   A minute without a disturbance it digs away.
//!
//! Its pose, the anger others see and its suspects are its family data. The
//! listener's own state (`listener`) is its owner's, kept here so it goes
//! where the warden goes.

use crate::mobs::ai::brain::behavior::{self as b, Timer, Trigger};
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::fight;
use crate::mobs::ai::brain::sensors;
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Sensor, Tracker,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::mind::Own;
use crate::mobs::ai::turn::{Eyes, Seen, Turn};
use crate::mobs::ai::{ride, Extra};
use crate::mobs::combat::{Event, Family, Hit, Rules};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, KindMotion, NavSpec, Registered};
use crate::mobs::level::Vibration;
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::monsters::{entity, fields, int, value};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{self, Entity, GameMode, Kind as RefKind, Ref, Uuid};
use crate::mobs::term::{Atom, Map, Value, NIL};
use std::any::Any;

pub const WARDEN: &str = "minecraft:warden";

/// `AngerLevel`'s least anger to be agitated and to be angry.
const AGITATED: i32 = 40;
const ANGRY: i32 = 80;
const DEFAULT_ANGER: i32 = 35;

/// `SonicBoom`'s reach, sideways and up or down.
const BOOM: (f64, f64) = (15.0, 20.0);

// Its sensor, and its tests of a target (tags).
const ATTACKABLE: u32 = 1;
const TARGET: u32 = 1;
const INVALID: u32 = 1;

/// `AngerManagement`: whom it is angry at, angriest first.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Suspects {
    /// Those it senses.
    near: Vec<(Ref, i32)>,
    /// Those it does not (`angerByUuid`).
    away: Vec<(Uuid, i32)>,
    /// `conversionDelay`, which vanilla draws from a random of its own.
    delay: i32,
    highest: i32,
}

fn angry(anger: i32) -> bool {
    anger >= ANGRY
}

impl Suspects {
    /// `sortAndUpdateHighestAnger`: the angering first, players before
    /// others among them, then by anger.
    fn sort(&mut self) {
        self.near.sort_by_key(|(r, anger)| {
            (
                !angry(*anger),
                r.kind != RefKind::Player,
                std::cmp::Reverse(*anger),
            )
        });
        self.highest = self.near.iter().map(|(_, a)| *a).max().unwrap_or(0);
    }

    fn at(&self, r: &Ref) -> i32 {
        self.near
            .iter()
            .find(|(s, _)| s == r)
            .map_or(0, |(_, a)| *a)
    }

    /// `increaseAnger`: the anger it is at after.
    fn increase(&mut self, r: Ref, by: i32) -> i32 {
        let anger = match self.near.iter_mut().find(|(s, _)| *s == r) {
            Some((_, a)) => {
                *a = (*a + by).min(150);
                *a
            }
            None => {
                let kept = self.away.iter().position(|(u, _)| *u == r.uuid);
                let anger = by.min(150) + kept.map_or(0, |i| self.away.remove(i).1);
                self.near.push((r, anger));
                anger
            }
        };
        self.sort();
        anger
    }

    fn clear(&mut self, r: &Ref) {
        self.near.retain(|(s, _)| s != r);
        self.sort();
    }

    /// `AngerManagement.tick`; `sense` finds a uuid's entity, `valid` says
    /// whether one it senses is still a suspect (None: it senses it no
    /// longer).
    fn tick(&mut self, sense: impl Fn(&Uuid) -> Option<Ref>, valid: impl Fn(&Ref) -> Option<bool>) {
        self.delay -= 1;
        if self.delay <= 0 {
            for (uuid, anger) in std::mem::take(&mut self.away) {
                match sense(&uuid) {
                    Some(r) => self.near.push((r, anger)),
                    None => self.away.push((uuid, anger)),
                }
            }
            self.delay = 2;
        }
        self.away.retain_mut(|(_, anger)| {
            *anger -= 1;
            *anger > 0
        });
        for (r, anger) in std::mem::take(&mut self.near) {
            match valid(&r) {
                _ if anger <= 1 => {}
                Some(true) => self.near.push((r, anger - 1)),
                Some(false) => {}
                None => self.away.push((r.uuid, anger - 1)),
            }
        }
        self.sort();
    }

    /// `{uuid, anger}` of each, as saved.
    fn saved(&self) -> Value {
        let near = self.near.iter().map(|(r, a)| (&r.uuid, *a));
        let away = self.away.iter().map(|(u, a)| (u, *a));
        Value::List(
            near.chain(away)
                .map(|(u, a)| Value::tuple([Value::Binary(u.to_vec()), Value::Int(a.into())]))
                .collect(),
        )
    }

    fn restored(saved: Option<&Value>) -> Suspects {
        let away = saved
            .and_then(Value::as_list)
            .unwrap_or_default()
            .iter()
            .filter_map(|v| {
                let [uuid, anger] = v.as_tuple_n::<2>()?;
                let uuid = uuid.as_binary()?.try_into().ok()?;
                Some((uuid, i32::try_from(anger.as_int()?).ok()?))
            })
            .collect();
        Suspects {
            away,
            ..Suspects::default()
        }
    }
}

/// What it keeps beyond its data (`Mind.own`): its suspects, and who hurt it
/// since its last tick with whether they did so themselves.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct WardenOwn {
    pub suspects: Suspects,
    hurts: Vec<(Ref, bool)>,
}

/// The warden family.
pub struct Warden {
    types: [&'static str; 1],
    warden: u16,
    /// The damage types that reach it buried (`bypasses_invulnerability`).
    bypassing: Vec<u16>,
}

impl Warden {
    pub fn new(facts: &MobFacts) -> Result<Warden, String> {
        Ok(Warden {
            types: [WARDEN],
            warden: entity(facts, WARDEN)?,
            bypassing: (0..facts.damage_types.types.len() as u16)
                .filter(|&id| facts.damage_tag(id, "minecraft:bypasses_invulnerability"))
                .collect(),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[
            ("pose", Value::atom("standing")),
            ("anger", Value::Int(0)),
            ("suspects", Value::List(Vec::new())),
            ("listener", NIL),
        ])
    }

    /// Who hurt it, for its next tick (`hurtServer`'s end).
    fn hurt_by(&self, body: &mut Body, hit: &Hit) {
        let Some(attacker) = &hit.attacker else {
            return;
        };
        if body.mob.no_ai || buried(&body.data) {
            return;
        }
        let by = Ref {
            kind: if attacker.player {
                RefKind::Player
            } else {
                RefKind::Mob
            },
            uuid: attacker.uuid,
        };
        let itself = hit.direct.as_ref().is_none_or(|d| d.uuid == attacker.uuid);
        if let Some(state) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
            own(&mut state.own, &body.data).hurts.push((by, itself));
        }
    }
}

// ## Its pose

fn has_pose(data: &FamilyData, pose: &str) -> bool {
    data.get("pose").is_some_and(|v| v.is_atom(pose))
}

/// `isDiggingOrEmerging`.
pub fn buried(data: &FamilyData) -> bool {
    has_pose(data, "digging") || has_pose(data, "emerging")
}

fn pose(t: &mut Turn, pose: &'static str) {
    t.mob.body.data.set("pose", Value::atom(pose));
}

fn stand_up_from(t: &mut Turn, from: &str) {
    if has_pose(t.data(), from) {
        pose(t, "standing");
    }
}

// ## Its anger

/// What it keeps, from its saved suspects where its mind was made outside a
/// level (without `started`).
fn own<'a>(own: &'a mut Own, data: &FamilyData) -> &'a mut WardenOwn {
    if own.family::<WardenOwn>().is_none() {
        own.family = Some(Box::new(WardenOwn {
            suspects: Suspects::restored(data.get("suspects")),
            hurts: Vec::new(),
        }));
    }
    own.family_mut().expect("just made")
}

fn suspects<'a>(t: &'a Turn) -> Option<&'a Suspects> {
    t.mind.own.family::<WardenOwn>().map(|o| &o.suspects)
}

/// Changes its suspects, and what is saved of them.
fn change<R>(t: &mut Turn, f: impl FnOnce(&mut Suspects) -> R) -> R {
    let own = own(&mut t.mind.own, &t.mob.body.data);
    let result = f(&mut own.suspects);
    let saved = own.suspects.saved();
    if t.mob.body.data.get("suspects") != Some(&saved) {
        t.mob.body.data.set("suspects", saved);
    }
    result
}

/// `getActiveAnger`: at its target, else its highest.
fn anger(t: &Turn) -> i32 {
    suspects(t).map_or(0, |s| match t.mem_ref(Mem::AttackTarget) {
        Some(target) => s.at(&target),
        None => s.highest,
    })
}

/// `canTargetEntity`.
fn can_target(t: &Turn, r: &Ref) -> bool {
    let Some(e) = t.sensing.entity(r) else {
        return false;
    };
    let fair = match e {
        Entity::Player(p) => !matches!(p.mode, GameMode::Creative | GameMode::Spectator),
        Entity::Mob(m) => m.type_id != t.type_id,
        Entity::Item(_) => false,
    };
    fair && !matches!(e, Entity::Mob(m) if m.extra.invulnerable)
        && e.alive()
        && !t.teammate(r)
        && within_box(t, &e)
}

// `WorldBorder.isWithinBounds` of a box.
fn within_box(t: &Turn, e: &Entity<'_, Extra>) -> bool {
    let bounds = e.bounding_box();
    let short = f(1.0e-5);
    within(t, bounds.min[0], bounds.min[2])
        && within(t, bounds.max[0] - short, bounds.max[2] - short)
}

fn within(t: &Turn, x: f64, z: f64) -> bool {
    t.level.border.is_none_or(|[min_x, min_z, max_x, max_z]| {
        x >= min_x && x < max_x && z >= min_z && z < max_z
    })
}

/// `getActiveEntity`: the first suspect it can target.
fn active(t: &Turn) -> Option<Ref> {
    let near = &suspects(t)?.near;
    near.iter().map(|(r, _)| *r).find(|r| can_target(t, r))
}

/// `getEntityAngryAt`.
fn angry_at(t: &Turn) -> Option<Ref> {
    angry(anger(t)).then(|| active(t)).flatten()
}

/// `increaseAngerAt`.
fn increase(t: &mut Turn, r: &Ref, by: i32, sound: bool) {
    if t.mob.body.mob.no_ai || !can_target(t, r) {
        return;
    }
    dig_later(t);
    let player = |r: Ref| r.kind == RefKind::Player;
    let may_switch = !t.mem_ref(Mem::AttackTarget).is_some_and(player);
    let now = change(t, |s| s.increase(*r, by));
    if player(*r) && may_switch && angry(now) {
        t.forget(Mem::AttackTarget);
    }
    if sound && !has_pose(t.data(), "roaring") {
        let name = if anger(t) >= AGITATED {
            "minecraft:entity.warden.listening_angry"
        } else {
            "minecraft:entity.warden.listening"
        };
        voiced(t, name, 10.0);
    }
}

/// A sound at `volume` with its voice pitch.
fn voiced(t: &mut Turn, name: &str, volume: f64) {
    let pitch = t.random.voice_pitch(1.0) as f64;
    t.sound(name, volume, pitch);
}

/// `WardenAi.setDigCooldown`: a minute more, unless it may dig already.
fn dig_later(t: &mut Turn) {
    if t.has(Mem::DigCooldown) {
        t.remember_for(Mem::DigCooldown, MemValue::True, 1200);
    }
}

fn boom_later(t: &mut Turn, ticks: i64) {
    t.remember_for(Mem::SonicBoomCooldown, MemValue::True, ticks);
}

/// `setAttackTarget`.
fn attack(t: &mut Turn, r: Ref) {
    t.forget(Mem::RoarTarget);
    t.remember(Mem::AttackTarget, MemValue::Ref(r));
    t.forget(Mem::CantReachWalkTargetSince);
    boom_later(t, 200);
}

/// `WardenAi.setDisturbanceLocation`.
fn disturb(t: &mut Turn, at: [i32; 3]) {
    if !within(t, at[0].into(), at[2].into()) || angry_at(t).is_some() || t.has(Mem::AttackTarget) {
        return;
    }
    dig_later(t);
    t.remember_for(Mem::SniffCooldown, MemValue::True, 100);
    t.remember_for(Mem::LookTarget, MemValue::Tracker(Tracker::block(at)), 100);
    t.remember_for(Mem::DisturbanceLocation, MemValue::Pos(at), 100);
    t.forget(Mem::WalkTarget);
}

/// `closerThan`, sideways and up or down.
fn closer(t: &Turn, e: &Seen, sideways: f64, up: f64) -> bool {
    let (dx, dy, dz) = (e.x() - t.x(), e.y() - t.y(), e.z() - t.z());
    dx * dx + dz * dz < sideways * sideways && dy * dy < up * up
}

/// What hurt it since its last tick (`hurtServer`'s part after its super).
fn hurts(t: &mut Turn) {
    let hurts = std::mem::take(&mut own(&mut t.mind.own, &t.mob.body.data).hurts);
    for (r, itself) in hurts {
        increase(t, &r, ANGRY + 20, false);
        if t.has(Mem::AttackTarget) {
            continue;
        }
        if let Some(e) = t.entity(Some(&r)) {
            if itself || t.distance_sq(e.position) < 25.0 {
                attack(t, r);
            }
        }
    }
}

/// `VibrationUser.onReceiveVibration`.
fn hear(t: &mut Turn, heard: Vibration) {
    t.remember_for(Mem::VibrationCooldown, MemValue::True, 40);
    t.effect(Effect::Event(61));
    voiced(t, "minecraft:entity.warden.tendril_clicks", 5.0);
    let mut at = heard.at;
    if let Some(owner) = heard.owner {
        if let Some(e) = t.entity(Some(&owner)) {
            if t.distance_sq(e.position) < 900.0 {
                if t.has(Mem::RecentProjectile) {
                    if can_target(t, &owner) {
                        at = fmath::block(e.position);
                    }
                    increase(t, &owner, DEFAULT_ANGER, true);
                } else {
                    increase(t, &owner, 10, true);
                }
            }
        }
        t.remember_for(Mem::RecentProjectile, MemValue::True, 100);
    } else if let Some(source) = heard.source {
        increase(t, &source, DEFAULT_ANGER, true);
    }
    if !angry(anger(t)) {
        let active = active(t);
        if heard.owner.is_some() || active.is_none() || active == heard.source {
            disturb(t, at);
        }
    }
}

// ## Its brain

const SAVED: &[Mem] = &[
    Mem::RecentProjectile,
    Mem::IsSniffing,
    Mem::IsEmerging,
    Mem::RoarSoundDelay,
    Mem::RoarSoundCooldown,
    Mem::SniffCooldown,
    Mem::TouchCooldown,
    Mem::VibrationCooldown,
    Mem::SonicBoomCooldown,
    Mem::SonicBoomSoundCooldown,
    Mem::SonicBoomSoundDelay,
    Mem::DigCooldown,
];

const EMERGE_TICKS: i32 = 134;
const DIG_TICKS: i32 = 100;
const ROAR_TICKS: i32 = 84;
const SNIFF_TICKS: i32 = 84;
const BOOM_TICKS: i32 = 60;
/// The ticks before it roars, and before its boom.
const ROAR_AFTER: i32 = 25;
const BOOM_AFTER: i32 = 34;

impl BrainFamily for Warden {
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
        use Cond::{Absent, Present};
        let timed = |conditions: &[(Mem, Cond)], ticks: i32, state| {
            b::timed(Conds::new(conditions), ticks, ticks, state)
        };
        let present = |m| Conds::new(&[(m, Present)]);
        Brain::new(
            &[(Sensor::Players, 20), (Sensor::Family(ATTACKABLE), 20)],
            vec![
                Package::from(
                    Activity::Core,
                    0,
                    vec![
                        bs::swim(0.8),
                        b::one_shot(LookAtDisturbance),
                        bs::look_sink(45, 90),
                        bs::move_sink(150, 250),
                    ],
                    Conds::NONE,
                    &[],
                ),
                Package::from(
                    Activity::Emerge,
                    5,
                    vec![timed(
                        &[(Mem::IsEmerging, Present), (Mem::WalkTarget, Absent)],
                        EMERGE_TICKS,
                        Act::Emerge,
                    )],
                    present(Mem::IsEmerging),
                    &[Mem::IsEmerging],
                ),
                Package::each(
                    Activity::Dig,
                    vec![
                        (0, timed(&[], 60, Act::GetOff)),
                        (
                            1,
                            timed(
                                &[(Mem::AttackTarget, Absent), (Mem::WalkTarget, Absent)],
                                DIG_TICKS,
                                Act::Dig,
                            ),
                        ),
                    ],
                    Conds::new(&[(Mem::RoarTarget, Absent), (Mem::DigCooldown, Absent)]),
                    &[],
                ),
                Package::from(
                    Activity::Idle,
                    10,
                    vec![
                        b::one_shot(RoarAt),
                        b::one_shot(TrySniff),
                        b::run_one(
                            vec![
                                (bs::stroll(0.5, 10, 7, Test::Always), 2),
                                (b::do_nothing(30, 60), 1),
                            ],
                            wander,
                            Conds::new(&[(Mem::IsSniffing, Absent)]),
                        ),
                    ],
                    Conds::NONE,
                    &[],
                ),
                Package::from(
                    Activity::Roar,
                    10,
                    vec![timed(
                        &[(Mem::RoarTarget, Present), (Mem::AttackTarget, Absent)],
                        ROAR_TICKS,
                        Act::Roar,
                    )],
                    present(Mem::RoarTarget),
                    &[Mem::RoarTarget],
                ),
                Package::from(
                    Activity::Fight,
                    10,
                    vec![
                        b::one_shot(DigLater),
                        fight::stop_if_invalid(Some(INVALID), false, Some(INVALID)),
                        // Its follow range, as its brain is made.
                        bs::look_target(Pick::Family(TARGET), 24.0),
                        fight::walk_to_target(Speed::of(1.2)),
                        timed(
                            &[
                                (Mem::AttackTarget, Present),
                                (Mem::SonicBoomCooldown, Absent),
                            ],
                            BOOM_TICKS,
                            Act::Boom,
                        ),
                        fight::melee(Test::Always, 18),
                    ],
                    present(Mem::AttackTarget),
                    &[Mem::AttackTarget],
                ),
                Package::from(
                    Activity::Investigate,
                    5,
                    vec![
                        b::one_shot(RoarAt),
                        b::one_shot(fight::go_to_location(Mem::DisturbanceLocation, 2, 0.7)),
                    ],
                    present(Mem::DisturbanceLocation),
                    &[Mem::DisturbanceLocation],
                ),
                Package::from(
                    Activity::Sniff,
                    5,
                    vec![
                        b::one_shot(RoarAt),
                        timed(
                            &[
                                (Mem::IsSniffing, Present),
                                (Mem::AttackTarget, Absent),
                                (Mem::WalkTarget, Absent),
                            ],
                            SNIFF_TICKS,
                            Act::Sniff,
                        ),
                    ],
                    present(Mem::IsSniffing),
                    &[Mem::IsSniffing],
                ),
            ],
            random,
            Some(SAVED),
            &[],
        )
    }

    /// Its suspects as saved; its pose is not (`readAdditionalSaveData`).
    fn started(&self, t: &mut Turn) {
        own(&mut t.mind.own, &t.mob.body.data);
        pose(t, "standing");
        t.mob.body.data.set("anger", Value::Int(0));
    }

    /// `customServerAiStep` after its brain: darkness around it every six
    /// seconds, its anger every second, then what it does.
    fn update_activity(&self, t: &mut Turn) {
        if (t.mind.tick + i64::from(t.id)) % 120 == 0 {
            let at = t.pos();
            t.effect(Effect::Darkness(at));
        }
        if t.mind.tick % 20 == 0 {
            calm(t);
        }
        t.first_valid(&[
            Activity::Emerge,
            Activity::Dig,
            Activity::Roar,
            Activity::Fight,
            Activity::Investigate,
            Activity::Sniff,
            Activity::Idle,
        ]);
        let target = t.mem_ref(Mem::AttackTarget);
        t.put_target(target);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        if has_pose(t.data(), "roaring") || buried(t.data()) {
            return None;
        }
        let name = match anger(t) {
            ANGRY.. => "minecraft:entity.warden.angry",
            AGITATED.. => "minecraft:entity.warden.agitated",
            _ => "minecraft:entity.warden.ambient",
        };
        t.level.facts.sounds.id(name)
    }

    /// `WardenEntitySensor`: the living near, and the nearest player of them
    /// it can target, else the nearest other.
    fn scan(&self, t: &mut Turn, _tag: u32) {
        sensors::nearest_living(t);
        let near: Vec<Ref> = t
            .mem_refs(Mem::NearestLivingEntities)
            .into_iter()
            .filter(|r| can_target(t, r))
            .collect();
        let player = near.iter().find(|r| r.kind == RefKind::Player);
        let first = player.or(near.first()).copied();
        t.remember_opt(Mem::NearestAttackable, first.map(MemValue::Ref));
    }

    /// Its target, to look at.
    fn select(&self, t: &Turn, _tag: u32, e: Entity<'_, Extra>) -> bool {
        t.mem_ref(Mem::AttackTarget) == Some(e.reference())
    }

    fn stop_when(&self, t: &mut Turn, _tag: u32, target: &Seen) -> bool {
        !angry(anger(t)) || !can_target(t, &target.reference)
    }

    /// `onTargetInvalid`. One it senses no longer keeps its anger.
    fn on_stop(&self, t: &mut Turn, _tag: u32, target: Option<&Seen>) {
        if let Some(target) = target {
            if !can_target(t, &target.reference) {
                change(t, |s| s.clear(&target.reference));
            }
        }
        dig_later(t);
    }
}

/// `AngerManagement.tick` and what others see of it.
fn calm(t: &mut Turn) {
    let mut kept = match suspects(t) {
        Some(s) => s.clone(),
        None => return,
    };
    let sense = |uuid: &Uuid| {
        [RefKind::Player, RefKind::Mob]
            .map(|kind| Ref { kind, uuid: *uuid })
            .into_iter()
            .find(|r| t.sensing.entity(r).is_some())
    };
    let valid = |r: &Ref| t.sensing.entity(r).map(|_| can_target(t, r));
    kept.tick(sense, valid);
    change(t, |s| *s = kept);
    let anger = anger(t);
    t.mob.body.data.set("anger", Value::Int(anger.into()));
}

// ## Its behaviours

/// `SetWardenLookTarget`: whom it will roar at, else the disturbance.
#[derive(Clone, Debug, PartialEq)]
struct LookAtDisturbance;

impl Trigger for LookAtDisturbance {
    fn name(&self) -> &'static str {
        "SetWardenLookTarget"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::AttackTarget, Cond::Absent)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let roar = t
            .remembered(Mem::RoarTarget)
            .map(|e| fmath::block(e.position));
        let Some(at) = roar.or_else(|| t.mem_pos(Mem::DisturbanceLocation)) else {
            return false;
        };
        t.remember(Mem::LookTarget, MemValue::Tracker(Tracker::block(at)));
        true
    }
}

/// `SetRoarTarget`: whom it is angry at.
#[derive(Clone, Debug, PartialEq)]
struct RoarAt;

impl Trigger for RoarAt {
    fn name(&self) -> &'static str {
        "SetRoarTarget"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::RoarTarget, Cond::Absent),
            (Mem::AttackTarget, Cond::Absent),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let Some(target) = angry_at(t) else {
            return false;
        };
        t.remember(Mem::RoarTarget, MemValue::Ref(target));
        t.forget(Mem::CantReachWalkTargetSince);
        true
    }
}

/// `TryToSniff`: with someone near and nothing heard.
#[derive(Clone, Debug, PartialEq)]
struct TrySniff;

impl Trigger for TrySniff {
    fn name(&self) -> &'static str {
        "TryToSniff"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::SniffCooldown, Cond::Absent),
            (Mem::NearestAttackable, Cond::Present),
            (Mem::DisturbanceLocation, Cond::Absent),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        t.remember(Mem::IsSniffing, MemValue::True);
        let n = t.level_int(101);
        t.remember_for(Mem::SniffCooldown, MemValue::True, i64::from(100 + n));
        t.forget(Mem::WalkTarget);
        pose(t, "sniffing");
        true
    }
}

/// `DIG_COOLDOWN_SETTER`: fighting it does not dig.
#[derive(Clone, Debug, PartialEq)]
struct DigLater;

impl Trigger for DigLater {
    fn name(&self) -> &'static str {
        "WardenAi"
    }

    fn conditions(&self) -> Conds {
        Conds::NONE
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        dig_later(t);
        true
    }
}

/// What it does for a set time.
#[derive(Clone, Debug, PartialEq)]
enum Act {
    /// `ForceUnmount`: off what it rides, before it digs.
    GetOff,
    Emerge,
    Dig,
    Roar,
    Sniff,
    Boom,
}

impl Act {
    /// It is gone (`remove(DISCARDED)`), once.
    fn leave(t: &mut Turn) {
        if !Act::left(t) {
            t.effect(Effect::Discard);
        }
    }

    fn left(t: &Turn) -> bool {
        t.effects.contains(&Effect::Discard)
    }
}

impl Timer for Act {
    fn name(&self) -> &'static str {
        match self {
            Act::GetOff => "ForceUnmount",
            Act::Emerge => "Emerging",
            Act::Dig => "Digging",
            Act::Roar => "Roar",
            Act::Sniff => "Sniffing",
            Act::Boom => "SonicBoom",
        }
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        match self {
            Act::GetOff => ride::vehicle(t).is_some(),
            Act::Dig => t.on_ground() || t.in_liquid(),
            Act::Boom => t
                .remembered(Mem::AttackTarget)
                .is_some_and(|e| closer(t, &e, BOOM.0, BOOM.1)),
            _ => true,
        }
    }

    fn start(&mut self, t: &mut Turn) {
        match self {
            Act::GetOff => ride::stop(t),
            Act::Emerge => {
                pose(t, "emerging");
                t.sound("minecraft:entity.warden.emerge", 5.0, 1.0);
            }
            Act::Dig if t.on_ground() => {
                pose(t, "digging");
                t.sound("minecraft:entity.warden.dig", 5.0, 1.0);
            }
            Act::Dig => {
                t.sound("minecraft:entity.warden.agitated", 5.0, 1.0);
                Act::leave(t);
            }
            Act::Roar => {
                t.remember_for(Mem::RoarSoundDelay, MemValue::True, ROAR_AFTER.into());
                t.forget(Mem::WalkTarget);
                let target = t.mem_ref(Mem::RoarTarget);
                if let Some(target) = target {
                    bs::look_at_entity(t, target);
                }
                pose(t, "roaring");
                if let Some(target) = target {
                    increase(t, &target, 20, false);
                }
            }
            Act::Sniff => t.sound("minecraft:entity.warden.sniff", 5.0, 1.0),
            Act::Boom => {
                t.remember_for(Mem::AttackCoolingDown, MemValue::True, BOOM_TICKS.into());
                t.remember_for(Mem::SonicBoomSoundDelay, MemValue::True, BOOM_AFTER.into());
                t.effect(Effect::Event(62));
                t.sound("minecraft:entity.warden.sonic_charge", 3.0, 1.0);
            }
        }
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        match self {
            Act::GetOff => false,
            Act::Dig => !Act::left(t),
            _ => true,
        }
    }

    fn tick(&mut self, t: &mut Turn) {
        match self {
            Act::Roar => {
                if !t.has(Mem::RoarSoundDelay) && !t.has(Mem::RoarSoundCooldown) {
                    let rest = i64::from(ROAR_TICKS - ROAR_AFTER);
                    t.remember_for(Mem::RoarSoundCooldown, MemValue::True, rest);
                    t.sound("minecraft:entity.warden.roar", 3.0, 1.0);
                }
            }
            Act::Boom => {
                let target = t.remembered(Mem::AttackTarget);
                if let Some(e) = &target {
                    t.look_at_point(e.position);
                }
                if !t.has(Mem::SonicBoomSoundDelay) && !t.has(Mem::SonicBoomSoundCooldown) {
                    let rest = i64::from(BOOM_TICKS - BOOM_AFTER);
                    t.remember_for(Mem::SonicBoomSoundCooldown, MemValue::True, rest);
                    if let Some(e) = target {
                        if can_target(t, &e.reference) && closer(t, &e, BOOM.0, BOOM.1) {
                            boom(t, &e);
                        }
                    }
                }
            }
            _ => {}
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        match self {
            Act::GetOff => {}
            Act::Emerge => stand_up_from(t, "emerging"),
            Act::Dig => Act::leave(t),
            Act::Roar => {
                stand_up_from(t, "roaring");
                if let Some(target) = t.mem_ref(Mem::RoarTarget) {
                    attack(t, target);
                }
                t.forget(Mem::RoarTarget);
            }
            Act::Sniff => {
                stand_up_from(t, "sniffing");
                t.forget(Mem::IsSniffing);
                let near = t.remembered(Mem::NearestAttackable);
                if let Some(e) = near.filter(|e| can_target(t, &e.reference)) {
                    if closer(t, &e, 6.0, 20.0) {
                        increase(t, &e.reference, DEFAULT_ANGER, true);
                    }
                    if !t.has(Mem::DisturbanceLocation) {
                        disturb(t, fmath::block(e.position));
                    }
                }
            }
            Act::Boom => boom_later(t, 40),
        }
    }
}

/// `SonicBoom`'s hit: from its chest to its target's eyes and seven blocks on.
fn boom(t: &mut Turn, target: &Seen) {
    let [x, y, z] = t.pos();
    let from = [x, y + f(1.6), z];
    let to = [target.x(), target.eye_y(), target.z()];
    let way: [f64; 3] = std::array::from_fn(|i| to[i] - from[i]);
    let length = (way[0] * way[0] + way[1] * way[1] + way[2] * way[2]).sqrt();
    let toward = if length < f(1.0e-5) {
        [0.0; 3]
    } else {
        way.map(|d| d / length)
    };
    t.effect(Effect::SonicBoom {
        target: target.reference,
        from,
        toward,
        steps: fmath::floor(length) + 7,
    });
    t.sound("minecraft:entity.warden.sonic_boom", 3.0, 1.0);
}

// ## The mob

impl Hooks for Warden {
    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }

    fn walk_value(&self, _t: &mut Turn, _pos: [i32; 3]) -> Option<f64> {
        Some(0.0)
    }

    /// `canAttack`, beside what `can_target` reads of the level.
    fn can_attack(&self, _eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        target.type_id() != Some(self.warden)
    }

    /// `doHurtTarget`; `getSecondsToDisableBlocking`; and, as its hit's
    /// knockback lands (`causeExtraKnockback`), it slows.
    fn hit(&self, t: &mut Turn, target: &Seen) {
        t.effect(Effect::Event(4));
        voiced(t, "minecraft:entity.warden.attack_impact", 10.0);
        boom_later(t, 40);
        let extras = Map::from_atoms([("disables", Value::Float(5.0))]);
        t.effect(Effect::AttackExtra(target.reference, Value::Map(extras)));
        if f(t.attribute("minecraft:attack_knockback")) > 0.0 {
            let v = &mut t.mob.body.velocity;
            v[0] *= 0.6;
            v[2] *= 0.6;
        }
    }
}

impl Family for Warden {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Warden::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![value(
            "warden_anger",
            Value::Int(int(&body.data, "anger")),
            Value::Int(0),
        )]
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        buried(&body.data).then_some([0.9, 1.0, 0.85])
    }

    fn buried(&self, body: &Body) -> bool {
        buried(&body.data)
    }

    /// Whether it emerges, for who sees it from there on.
    fn spawn_data(&self, body: &Body) -> i32 {
        has_pose(&body.data, "emerging").into()
    }

    fn ignores(&self, body: &Body, hit: &Hit) -> bool {
        buried(&body.data) && !self.bypassing.contains(&hit.source)
    }

    fn hurt_with(
        &self,
        _rules: &Rules,
        body: &mut Body,
        _at: [f64; 3],
        hit: &Hit,
        _events: &mut Vec<Event>,
    ) {
        self.hurt_by(body, hit);
    }

    fn repelled(&self, body: &mut Body, hit: &Hit) {
        self.hurt_by(body, hit);
    }

    fn experience(&self, _body: &Body) -> Option<i32> {
        Some(5)
    }
}

impl Kind for Warden {
    fn module(&self) -> &'static str {
        "Valimc.Entity.Warden"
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
            flat: true,
            ..NavSpec::default()
        }
    }

    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            step_gap: Some(f(0.55)),
            ..KindMotion::default()
        }
    }

    fn egg_baby(&self, _t: &mut Turn) -> Option<Body> {
        None
    }

    /// `finalizeSpawn`: a minute before it may dig away; one a shrieker
    /// summoned digs itself out.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        t.remember_for(Mem::DigCooldown, MemValue::True, 1200);
        if reason.as_str() == "triggered" {
            pose(t, "emerging");
            t.remember_for(Mem::IsEmerging, MemValue::True, EMERGE_TICKS.into());
            t.sound("minecraft:entity.warden.agitated", 5.0, 1.0);
        }
        crate::mobs::ai::spawn::mob(t, reason);
    }

    /// What reached it since its last tick, then `tick`'s start: one that
    /// stays does not dig away.
    fn tick_start(&self, t: &mut Turn) {
        hurts(t);
        let uuid = t.uuid;
        if let Some(heard) = t.level.vibrations.remove(&uuid) {
            hear(t, heard);
        }
        if t.mob.body.mob.persistent || t.mob.body.mob.riding.vehicle.is_some() {
            dig_later(t);
        }
    }

    /// `pushEntities`'s `doPush`: what it bumps into angers it, once a second.
    fn after_ai(&self, t: &mut Turn) {
        if t.has(Mem::TouchCooldown) {
            return;
        }
        let own = t.bbox();
        let pushed = |e: Entity<'_, Extra>| {
            e.uuid() != t.uuid
                && e.alive()
                && e.mode() != Some(GameMode::Spectator)
                && t.level.pushes(&t.uuid, &e.uuid())
                && sensing::intersects(&e.bounding_box(), &own)
        };
        let players = t.sensing.players.iter().map(Entity::Player);
        let mobs = t.sensing.mobs().iter().map(Entity::Mob);
        let first = players
            .chain(mobs)
            .find(|e| pushed(*e))
            .map(|e| (e.reference(), e.position()));
        if let Some((r, at)) = first {
            t.remember_for(Mem::TouchCooldown, MemValue::True, 20);
            increase(t, &r, DEFAULT_ANGER, true);
            disturb(t, fmath::block(at));
        }
    }

    /// `readAdditionalSaveData` of one that thinks already (`/data`): its
    /// suspects anew.
    fn loaded(&self, _rules: &Rules, body: &mut Body) {
        if let Some(state) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
            state.own.family = None;
            own(&mut state.own, &body.data);
            body.data.set("anger", Value::Int(0));
        }
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Warden::data_of()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(kind: RefKind, n: u8) -> Ref {
        Ref {
            kind,
            uuid: [n; 16],
        }
    }

    #[test]
    fn the_angering_come_first_and_players_before_mobs() {
        let mut s = Suspects::default();
        let (player, mob, other) = (
            at(RefKind::Player, 1),
            at(RefKind::Mob, 2),
            at(RefKind::Player, 3),
        );
        s.increase(mob, 79);
        s.increase(player, 20);
        s.increase(other, 30);
        let order = |s: &Suspects| s.near.iter().map(|(r, _)| *r).collect::<Vec<_>>();
        assert_eq!(order(&s), [other, player, mob]);
        s.increase(mob, 1);
        assert_eq!(order(&s), [mob, other, player]);
        assert_eq!(s.highest, 80);
    }

    #[test]
    fn anger_is_capped_and_runs_down() {
        let mut s = Suspects::default();
        let mob = at(RefKind::Mob, 2);
        assert_eq!(s.increase(mob, 100), 100);
        assert_eq!(s.increase(mob, 100), 150);
        s.tick(|_| None, |_| Some(true));
        assert_eq!(s.at(&mob), 149);
        s.tick(|_| None, |_| Some(false));
        assert!(s.near.is_empty() && s.away.is_empty());
    }

    #[test]
    fn one_out_of_sense_waits_and_returns() {
        let mut s = Suspects::default();
        let mob = at(RefKind::Mob, 2);
        s.increase(mob, 50);
        s.tick(|_| None, |_| None);
        assert_eq!(s.away, [(mob.uuid, 49)]);
        let mut kept = Suspects::restored(Some(&s.saved()));
        kept.tick(|_| Some(mob), |_| Some(true));
        assert_eq!(kept.near, [(mob, 48)]);
        // A new suspect adds what was kept of it.
        s.increase(mob, 35);
        assert_eq!(s.near, [(mob, 84)]);
    }
}
