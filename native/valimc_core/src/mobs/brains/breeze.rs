//! Breezes (vanilla's `Breeze`, `BreezeAi` and its behaviours, VMC-043m5): a
//! monster of trial chambers that fights players and iron golems from afar.
//!
//! - **Jumping** (`LongJump`): with its target more than four blocks off and
//!   four blocks of air overhead, it breathes in for half a second and leaps
//!   to a place behind its target, slowed by nothing until it lands.
//! - **Shooting** (`Shoot`): where it lands, or stops, it charges for
//!   three quarters of a second and shoots a wind charge within 16 blocks.
//! - **Sliding** (`Slide`): between them it slides off from one who is
//!   near, behind its target, or to a middle distance.
//!
//! It never strikes. No fall hurts it, no other breeze does, and it turns
//! every projectile back but wind charges (`Valimc.World.Projectiles`).

use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer};
use crate::mobs::ai::brain::behaviors::{self as bs, MoveSink, Test};
use crate::mobs::ai::brain::fight;
use crate::mobs::ai::brain::sensors;
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Sensor, Tracker,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::turn::{Eyes, Seen, Turn};
use crate::mobs::ai::{Extra, random_pos};
use crate::mobs::brains::long_jump::{self, normalize};
use crate::mobs::combat::{Family, Hit};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Emission, Kind, KindMotion, Registered};
use crate::mobs::level::{Difficulty, FluidKind, Level};
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::monsters::{entity, states};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{Entity, GameMode, Kind as RefKind, Uuid, sight};
use crate::mobs::term::{Map, NIL, Value};
use crate::path::types;
use std::any::Any;

use Cond::{Absent, Present, Registered as Known};

pub const BREEZE: &str = "minecraft:breeze";
/// What it shoots.
const CHARGE: &str = "minecraft:breeze_wind_charge";

const INHALING: &str = "inhaling";
const SHOOTING: &str = "shooting";
const SLIDING: &str = "sliding";

/// `JUMP_CIRCLE_INNER_RADIUS`, `JUMP_CIRCLE_MIDDLE_RADIUS`.
const INNER: f64 = 4.0;
const MIDDLE: f64 = 8.0;
/// `REQUIRED_AIR_BLOCKS_ABOVE`.
const HEADROOM: i32 = 4;
/// `INHALING_DURATION_TICKS`, `JUMP_COOLDOWN_TICKS` and the one when hurt.
const INHALE: i64 = 10;
const JUMP_COOLDOWN: i64 = 10;
const JUMP_COOLDOWN_HURT: i64 = 2;
/// `SHOOT_INITIAL_DELAY_TICKS`, `SHOOT_RECOVER_DELAY_TICKS`,
/// `SHOOT_COOLDOWN_TICKS`.
const SHOOT_DELAY: i64 = 15;
const SHOOT_RECOVER: i64 = 4;
const SHOOT_COOLDOWN: i64 = 10;
/// `TICKS_TO_REMEMBER_SEEN_TARGET`.
const REMEMBERED: i32 = 100;
/// `SPEED_MULTIPLIER_WHEN_SLIDING`.
const SPEED: f32 = 0.6;
/// `FALL_DISTANCE_SOUND_TRIGGER_THRESHOLD`.
const LOUD_FALL: f64 = 3.0;

// Its sensor and its finders (tags).
const ATTACKABLE: u32 = 1;
const NEAREST: u32 = 1;
const HURT_BY: u32 = 2;
const UNSEEN: u32 = 1;

/// The breeze family.
pub struct Breeze {
    types: [&'static str; 1],
    golem: u16,
    honey: Vec<u16>,
    rose: Vec<u16>,
}

/// What it keeps between ticks.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct BreezeOwn {
    /// The ticks to its next whirl (`soundTick`), which its clients play.
    whirl: i32,
    /// How long it still counts its target as seen (`rememberPositives`).
    seen: i32,
}

impl Breeze {
    pub fn new(facts: &MobFacts) -> Result<Breeze, String> {
        entity(facts, BREEZE)?;
        Ok(Breeze {
            types: [BREEZE],
            golem: entity(facts, "minecraft:iron_golem")?,
            honey: states(facts, "minecraft:honey_block")?,
            rose: states(facts, "minecraft:wither_rose")?,
        })
    }

    fn own<'t>(t: &'t mut Turn) -> &'t mut BreezeOwn {
        let own = &mut t.mind.own;
        if own.family::<BreezeOwn>().is_none() {
            own.family = Some(Box::new(BreezeOwn::default()));
        }
        own.family_mut().expect("just set")
    }

    /// `EntityType.isBlockDangerous`.
    fn dangerous(&self, t: &Turn, cell: [i32; 3]) -> bool {
        let Some(state) = t.level.block(cell) else {
            return false;
        };
        let kind = t.paths.types.get(state as usize).copied();
        self.rose.contains(&state)
            || matches!(
                kind,
                Some(types::DAMAGING | types::FIRE | types::LAVA | types::POWDER_SNOW)
            )
    }

    /// `canJumpFromCurrentPosition`: air or water above it, and no honey.
    fn has_room(&self, t: &Turn) -> bool {
        let [x, y, z] = t.block();
        let honey = t.level.block([x, y, z]);
        !honey.is_some_and(|s| self.honey.contains(&s))
            && (1..=HEADROOM).all(|i| open(t.level, [x, y + i, z]))
    }
}

/// Whether a cell is air or holds water.
fn open(level: &Level, cell: [i32; 3]) -> bool {
    level.air(cell) || level.fluid(cell) == FluidKind::Water
}

fn standing(t: &Turn) -> bool {
    t.mind.pose.is_none()
}

/// The target it fights.
fn enemy(t: &Turn) -> Option<Seen> {
    t.remembered(Mem::AttackTarget)
}

/// `BreezeUtil.hasLineOfSight`: from its feet, at most 50 blocks or as far
/// as it follows.
fn sees(t: &Turn, target: [f64; 3]) -> bool {
    let far = t.attribute("minecraft:follow_range").max(50.0);
    fmath::distance_sq(target, t.pos()).sqrt() <= far && sight::clear(t.level, t.pos(), target)
}

/// `BreezeUtil.randomPointBehindTarget`.
fn behind(t: &mut Turn, enemy: &Seen) -> [f64; 3] {
    let spread = t.gaussian() as f32 * 90.0 / 2.0;
    let angle = enemy.head_yaw as f32 + 180.0 + spread;
    let r = 4.0 + t.float() as f32 * (8.0 - 4.0);
    let way = fmath::direction(0.0, angle as f64);
    std::array::from_fn(|a| enemy.position[a] + way[a] * r as f64)
}

/// `randomPointInMiddleCircle`.
fn between(t: &mut Turn, enemy: &Seen) -> [f64; 3] {
    let from = t.pos();
    let way: [f64; 3] = std::array::from_fn(|a| enemy.position[a] - from[a]);
    let length = (way[0] * way[0] + way[1] * way[1] + way[2] * way[2]).sqrt();
    let distance = length - (MIDDLE + t.double() * (INNER - MIDDLE));
    let way = normalize(way);
    std::array::from_fn(|a| from[a] + way[a] * distance)
}

/// `snapToSurface`: the cell over the nearest block below, else above, ten
/// blocks at most.
fn surface(t: &Turn, target: [f64; 3]) -> Option<[i32; 3]> {
    let [x, y, z] = target;
    let hit = sight::stop(t.level, target, [x, y - 10.0, z])
        .or_else(|| sight::stop(t.level, target, [x, y + 10.0, z]))?;
    let [x, y, z] = fmath::block(hit);
    Some([x, y + 1, z])
}

// ## Its behaviours

/// `LongJump`.
#[derive(Clone, Debug, PartialEq)]
struct LongJump;

fn long_jump() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::AttackTarget, Present),
            (Mem::BreezeJumpCooldown, Absent),
            (Mem::BreezeJumpInhaling, Known),
            (Mem::BreezeJumpTarget, Known),
            (Mem::BreezeShoot, Absent),
            (Mem::WalkTarget, Absent),
            (Mem::BreezeLeavingWater, Known),
        ]),
        200,
        200,
        LongJump,
    )
}

impl LongJump {
    /// `calculateOptimalJumpVector`: its angles in a random order.
    fn velocity(t: &mut Turn) -> Option<[f64; 3]> {
        let [x, y, z] = t.mem_pos(Mem::BreezeJumpTarget)?.map(|v| v as f64);
        let mut angles = [40, 55, 60, 75, 80];
        for i in (1..angles.len()).rev() {
            angles.swap(i, t.int(i as i32 + 1) as usize);
        }
        let max = 0.058333334_f32 * t.attribute("minecraft:follow_range") as f32;
        let to = [x + 0.5, y, z + 0.5];
        let jump = angles
            .into_iter()
            .find_map(|angle| long_jump::jump_vector(t, None, to, max as f64, angle))?;
        let boost = normalize(jump)[1] * long_jump::jump_boost(t);
        Some([jump[0], jump[1] + boost, jump[2]])
    }
}

impl Timer for LongJump {
    fn name(&self) -> &'static str {
        "LongJump"
    }

    /// `canRun`.
    fn extra(&mut self, t: &mut Turn) -> bool {
        if !t.on_ground() && !t.in_water() || bs::deep(t) {
            return false;
        }
        if t.has(Mem::BreezeJumpTarget) {
            return true;
        }
        let Some(enemy) = enemy(t) else {
            return false;
        };
        let distance = t.distance_sq(enemy.position);
        let range = t.attribute("minecraft:follow_range");
        if distance >= range * range {
            t.forget(Mem::AttackTarget);
            return false;
        }
        let breeze = family(t);
        if distance.sqrt() as f32 - INNER as f32 <= 0.0 || !breeze.has_room(t) {
            return false;
        }
        let point = behind(t, &enemy);
        let Some([x, y, z]) = surface(t, point) else {
            return false;
        };
        if breeze.dangerous(t, [x, y - 1, z]) {
            return false;
        }
        let middle = |y: i32| [x, y, z].map(|v| v as f64 + 0.5);
        if !sees(t, middle(y)) && !sees(t, middle(y + 4)) {
            return false;
        }
        t.remember(Mem::BreezeJumpTarget, MemValue::Pos([x, y, z]));
        true
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        !standing(t) && !t.has(Mem::BreezeJumpCooldown)
    }

    fn start(&mut self, t: &mut Turn) {
        if !t.has(Mem::BreezeJumpInhaling) {
            t.remember_for(Mem::BreezeJumpInhaling, MemValue::True, INHALE);
        }
        t.mind.pose = Some(INHALING);
        t.sound("minecraft:entity.breeze.charge", 1.0, 1.0);
        if let Some(to) = t.mem_pos(Mem::BreezeJumpTarget) {
            t.face(to.map(|v| v as f64 + 0.5));
        }
    }

    fn tick(&mut self, t: &mut Turn) {
        let wet = t.in_water();
        if !wet {
            t.forget(Mem::BreezeLeavingWater);
        }
        if t.mind.pose == Some(INHALING) && !t.has(Mem::BreezeJumpInhaling) {
            let Some(jump) = LongJump::velocity(t) else {
                t.mind.pose = None;
                return;
            };
            if wet {
                t.remember(Mem::BreezeLeavingWater, MemValue::True);
            }
            t.sound("minecraft:entity.breeze.jump", 1.0, 1.0);
            t.mind.pose = Some(long_jump::POSE);
            t.mob.body.yaw = t.mind.body_yaw;
            t.mind.discard_friction = true;
            t.mob.body.velocity = jump;
            t.mind.launched = true;
        } else if t.mind.pose == Some(long_jump::POSE)
            && (t.on_ground() || wet && !t.has(Mem::BreezeLeavingWater))
        {
            t.sound(LAND, 1.0, 1.0);
            t.mind.pose = None;
            t.mind.discard_friction = false;
            let cooldown = if t.has(Mem::HurtBy) {
                JUMP_COOLDOWN_HURT
            } else {
                JUMP_COOLDOWN
            };
            t.remember_for(Mem::BreezeJumpCooldown, MemValue::True, cooldown);
            t.remember_for(Mem::BreezeShoot, MemValue::True, 100);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        if matches!(t.mind.pose, Some(long_jump::POSE | INHALING)) {
            t.mind.pose = None;
        }
        t.forget(Mem::BreezeJumpTarget);
        t.forget(Mem::BreezeJumpInhaling);
        t.forget(Mem::BreezeLeavingWater);
    }
}

const LAND: &str = "minecraft:entity.breeze.land";

/// `Shoot`.
#[derive(Clone, Debug, PartialEq)]
struct Shoot;

fn shoot() -> Box<dyn Behavior> {
    let ticks = (SHOOT_DELAY + 1 + SHOOT_RECOVER) as i32;
    b::timed(
        Conds::new(&[
            (Mem::AttackTarget, Present),
            (Mem::BreezeShootCooldown, Absent),
            (Mem::BreezeShootCharging, Absent),
            (Mem::BreezeShootRecovering, Absent),
            (Mem::BreezeShoot, Present),
            (Mem::WalkTarget, Absent),
            (Mem::BreezeJumpTarget, Absent),
        ]),
        ticks,
        ticks,
        Shoot,
    )
}

impl Shoot {
    /// A wind charge from its middle at the target's lower third, or at the
    /// upper part of one that rides.
    fn loose(t: &mut Turn, target: &Seen) {
        let from = [
            t.x(),
            t.y() + (t.height as f32 / 2.0) as f64 + 0.3_f32 as f64,
            t.z(),
        ];
        let part = if target.riding { 0.8 } else { 0.3 };
        let at = [target.x(), target.y() + target.height * part, target.z()];
        let harder = match t.level.difficulty {
            Difficulty::Peaceful => 0,
            Difficulty::Easy => 1,
            Difficulty::Normal => 2,
            Difficulty::Hard => 3,
        };
        let info = Map::from_atoms([
            ("stack", NIL),
            ("from", Value::vec3(from)),
            (
                "direction",
                Value::vec3(std::array::from_fn(|a| at[a] - from[a])),
            ),
            ("velocity", Value::Float(f(0.7))),
            ("uncertainty", Value::Float((5 - harder * 4) as f64)),
        ]);
        t.effect(Effect::Launch(CHARGE, Value::Map(info)));
        t.sound("minecraft:entity.breeze.shoot", 1.5, 1.0);
    }
}

impl Timer for Shoot {
    fn name(&self) -> &'static str {
        "Shoot"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        if !standing(t) {
            return false;
        }
        let Some(enemy) = enemy(t) else {
            return false;
        };
        let near = t.distance_sq(enemy.position) < 256.0;
        if !near {
            t.forget(Mem::BreezeShoot);
        }
        near
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.has(Mem::AttackTarget) && t.has(Mem::BreezeShoot)
    }

    fn start(&mut self, t: &mut Turn) {
        t.mind.pose = Some(SHOOTING);
        t.remember_for(Mem::BreezeShootCharging, MemValue::True, SHOOT_DELAY);
        t.sound("minecraft:entity.breeze.inhale", 1.0, 1.0);
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(enemy) = enemy(t) else {
            return;
        };
        t.face(enemy.position);
        if !t.has(Mem::BreezeShootCharging) && !t.has(Mem::BreezeShootRecovering) {
            t.remember_for(Mem::BreezeShootRecovering, MemValue::True, SHOOT_RECOVER);
            Shoot::loose(t, &enemy);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        if t.mind.pose == Some(SHOOTING) {
            t.mind.pose = None;
        }
        t.remember_for(Mem::BreezeShootCooldown, MemValue::True, SHOOT_COOLDOWN);
        t.forget(Mem::BreezeShoot);
    }
}

/// `ShootWhenStuck`: one that rides, floats or is lifted shoots.
#[derive(Clone, Debug, PartialEq)]
struct ShootWhenStuck;

fn shoot_when_stuck() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::AttackTarget, Present),
            (Mem::BreezeJumpInhaling, Absent),
            (Mem::BreezeJumpTarget, Absent),
            (Mem::WalkTarget, Absent),
            (Mem::BreezeShoot, Absent),
        ]),
        60,
        60,
        ShootWhenStuck,
    )
}

impl Timer for ShootWhenStuck {
    fn name(&self) -> &'static str {
        "ShootWhenStuck"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let lifted = t
            .level
            .facts
            .effects
            .id("minecraft:levitation")
            .is_some_and(|id| t.mob.body.mob.living.effects.get(id as i32).is_some());
        t.mob.body.mob.riding.vehicle_id.is_some() || t.in_water() || lifted
    }

    fn start(&mut self, t: &mut Turn) {
        t.remember_for(Mem::BreezeShoot, MemValue::True, 60);
    }
}

/// `Slide`: where to.
#[derive(Clone, Debug, PartialEq)]
struct Slide;

fn slide() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::AttackTarget, Present),
            (Mem::WalkTarget, Absent),
            (Mem::BreezeJumpCooldown, Absent),
            (Mem::BreezeShoot, Absent),
        ]),
        60,
        60,
        Slide,
    )
}

/// `withinInnerCircleRange`.
fn close(t: &Turn, [x, y, z]: [f64; 3]) -> bool {
    let [cx, cy, cz] = t.block().map(|v| v as f64 + 0.5);
    (x - cx) * (x - cx) + (z - cz) * (z - cz) < INNER * INNER && (y - cy).abs() < 10.0
}

impl Timer for Slide {
    fn name(&self) -> &'static str {
        "Slide"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        t.on_ground() && !t.in_water() && standing(t)
    }

    fn start(&mut self, t: &mut Turn) {
        let Some(enemy) = enemy(t) else {
            return;
        };
        let away = if close(t, enemy.position) {
            random_pos::default_away(t, 5, 5, enemy.position).filter(|&p| {
                sees(t, p) && fmath::distance_sq(enemy.position, p) > t.distance_sq(enemy.position)
            })
        } else {
            None
        };
        let to = match away {
            Some(p) => p,
            None if t.boolean() => behind(t, &enemy),
            None => between(t, &enemy),
        };
        t.remember(
            Mem::WalkTarget,
            bs::walk(Tracker::point(to), SPEED as f64, 1),
        );
    }
}

/// `SlideToTargetSink`: it slides as it moves, and shoots where it stops.
#[derive(Clone, Debug, PartialEq)]
struct SlideSink(MoveSink);

fn slide_sink() -> Box<dyn Behavior> {
    b::timed(
        MoveSink::CONDITIONS,
        20,
        40,
        SlideSink(MoveSink::new(Test::Always)),
    )
}

impl Timer for SlideSink {
    fn name(&self) -> &'static str {
        "SlideToTargetSink"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        self.0.extra(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
        t.sound("minecraft:entity.breeze.slide", 1.0, 1.0);
        t.mind.pose = Some(SLIDING);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        self.0.still(t)
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
        t.mind.pose = None;
        if t.has(Mem::AttackTarget) {
            t.remember_for(Mem::BreezeShoot, MemValue::True, 60);
        }
    }
}

/// The breeze family of a breeze's turn.
fn family<'w>(t: &Turn<'_, 'w>) -> &'w Breeze {
    t.family()
        .and_then(|b| b.as_any().downcast_ref())
        .expect("a breeze's turn")
}

// ## Its brain

impl BrainFamily for Breeze {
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
        let [wander] = super::gates(uuid, [0xB4EE]);
        let mut brain = Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Players, 20),
                (Sensor::Family(ATTACKABLE), 20),
            ],
            vec![
                Package::from(
                    Activity::Core,
                    0,
                    vec![bs::swim(0.8), bs::look_sink(45, 90)],
                    Conds::NONE,
                    &[],
                ),
                Package::from(
                    Activity::Idle,
                    0,
                    vec![
                        fight::start_attacking(Test::Always, NEAREST),
                        fight::start_attacking(Test::Always, HURT_BY),
                        slide_sink(),
                        b::run_one(
                            vec![
                                (b::do_nothing(20, 100), 1),
                                (bs::stroll(SPEED as f64, 10, 7, Test::Always), 2),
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
                    0,
                    vec![
                        fight::stop_if_invalid(Some(UNSEEN), true, None),
                        shoot(),
                        long_jump(),
                        shoot_when_stuck(),
                        slide(),
                    ],
                    Conds::new(&[(Mem::AttackTarget, Present), (Mem::WalkTarget, Absent)]),
                    &[],
                ),
            ],
            random,
            Some(&[
                Mem::BreezeJumpCooldown,
                Mem::BreezeJumpInhaling,
                Mem::BreezeJumpTarget,
                Mem::BreezeLeavingWater,
                Mem::BreezeShoot,
                Mem::BreezeShootCharging,
                Mem::BreezeShootRecovering,
                Mem::BreezeShootCooldown,
            ]),
            &[],
        );
        brain.default = Activity::Fight;
        brain.activate(Activity::Fight);
        brain
    }

    /// `BreezeAi.updateActivity`.
    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Fight, Activity::Idle]);
        let target = t.mem_ref(Mem::AttackTarget);
        t.put_target(target);
    }

    /// Its clients play them (`playLocalSound`).
    fn ambient_sound(&self, _t: &mut Turn) -> Option<i32> {
        None
    }

    /// `BreezeAttackEntitySensor`: the nearest it may attack, creative
    /// players aside.
    fn scan(&self, t: &mut Turn, _tag: u32) {
        sensors::nearest_living(t);
        let found = t
            .mem_refs(Mem::NearestLivingEntities)
            .into_iter()
            .find(|r| {
                let playing = t.entity(Some(r)).is_some_and(|e| {
                    !matches!(e.mode, Some(GameMode::Creative | GameMode::Spectator))
                });
                playing && sensors::attackable(t, r)
            });
        t.remember_opt(Mem::NearestAttackable, found.map(MemValue::Ref));
    }

    fn find(&self, t: &mut Turn, tag: u32) -> Option<Seen> {
        if tag == NEAREST {
            return t.remembered(Mem::NearestAttackable);
        }
        let attacker = t.mind.damage.filter(|_| t.has(Mem::HurtBy))?.attacker;
        t.entity(attacker.as_ref())
    }

    /// `!wasEntityAttackableLastNTicks`.
    fn stop_when(&self, t: &mut Turn, _tag: u32, target: &Seen) -> bool {
        let sees = sensors::attackable(t, &target.reference);
        let own = Breeze::own(t);
        own.seen = if sees { REMEMBERED } else { own.seen - 1 };
        own.seen < 0
    }
}

impl Hooks for Breeze {
    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }

    fn can_attack(&self, _eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        target.kind() == RefKind::Player || target.type_id() == Some(self.golem)
    }

    fn jump_threshold(&self, t: &Turn) -> Option<f64> {
        Some(t.eye)
    }
}

impl Family for Breeze {
    /// `isInvulnerableTo`: another breeze's hits.
    fn ignores(&self, _body: &Body, hit: &Hit) -> bool {
        hit.attacker
            .as_ref()
            .is_some_and(|a| a.entity_type == BREEZE)
    }

    fn landing_sound(&self, distance: f64) -> Option<&'static str> {
        (distance > LOUD_FALL).then_some(LAND)
    }
}

impl Kind for Breeze {
    fn module(&self) -> &'static str {
        "Valimc.Entity.Breeze"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    /// A brain mob registers no goals.
    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            wades: true,
            emission: Emission::Events,
            ..KindMotion::default()
        }
    }

    fn egg_baby(&self, _t: &mut Turn) -> Option<Body> {
        None
    }

    /// It winds its whirl while it dies too.
    fn dying(&self) -> bool {
        true
    }

    /// `tick`'s start: what its clients show and hear draws from its random.
    fn tick_start(&self, t: &mut Turn) {
        let alive = t.mob.body.mob.living.health.value > 0.0;
        if alive && matches!(t.mind.pose, None | Some(SHOOTING | INHALING)) {
            t.int(1);
        }
        let ticks = match Breeze::own(t).whirl {
            0 => t.int(80) + 1,
            n => n - 1,
        };
        Breeze::own(t).whirl = ticks;
        if ticks == 0 {
            t.float();
            t.float();
        }
    }
}
