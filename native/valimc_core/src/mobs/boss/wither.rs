//! Withers (VMC-045b2a), vanilla's `WitherBoss`. A freshly built one charges
//! for 220 ticks: it does nothing, nothing but `/kill` hurts it, it heals
//! ten health every ten ticks and ends in a blast of radius 7. Then it
//! flies (`FlyingMoveControl` for its wandering) and steers itself at what
//! its main head targets: above it until it is powered (at or below half
//! health, when arrows pass it by), up to three blocks beside it. Its main
//! head shoots with `RangedAttackGoal`; each side head looks for its own
//! target now and then, shoots at it every two to three seconds and, on
//! normal and hard, a blue skull anywhere after idling. Twenty ticks after
//! a hurt it breaks the blocks around it.
//!
//! Its charge is its family data (saved as `Invul`); its heads, timers and
//! the bar's progress are its mind's (`WitherOwn`), as vanilla saves none
//! of them.

use super::super::monsters::blaze::normalize;
use super::super::monsters::{entity, fields, int, value};
use crate::mobs::ai::Extra;
use crate::mobs::ai::control::flying;
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    HurtByTarget, LookAtPlayer, NearestAttackableTarget, RandomLookAround, RandomStroll,
    RangedAttack, TargetKind, TargetTest,
};
use crate::mobs::ai::hooks::{self, Hooks, Tag};
use crate::mobs::ai::navigation::NavKind;
use crate::mobs::ai::random_pos;
use crate::mobs::ai::turn::{Eyes, Kinds, Seen, Targeting, Turn};
use crate::mobs::combat::{Attacker, Family, Hit, Rules};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, KindMotion, NavSpec, Registered, Registration};
use crate::mobs::level::{AIR, Difficulty, FluidKind, Level};
use crate::mobs::living::health;
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::sensing::{Entity, Ref, inflate};
use crate::mobs::term::{Atom, Map, Value};

pub const WITHER: &str = "minecraft:wither";

/// `INVULNERABLE_TICKS`: how long a built one charges.
pub const CHARGE: i64 = 220;

const TAG: Tag = 0;

/// `AbstractArrow`s, the player's `WindCharge` and `IceBall`s: what a
/// powered one's armour turns away.
const TURNED: [&str; 5] = [
    "minecraft:arrow",
    "minecraft:spectral_arrow",
    "minecraft:trident",
    "minecraft:wind_charge",
    "minecraft:ice_ball",
];

/// A head's target: who, and its network id (its entity data).
pub type Head = Option<(Ref, i32)>;

/// A wither's own mind fields.
#[derive(Clone, Debug, PartialEq)]
pub struct WitherOwn {
    /// The main head's target, then the side heads'.
    pub heads: [Head; 3],
    /// The tick each side head next looks (`nextHeadUpdate`).
    pub next: [i64; 2],
    /// How often each looked since it last shot (`idleHeadUpdates`).
    pub idle: [i64; 2],
    /// Ticks until it breaks the blocks around it (`destroyBlocksTick`).
    pub breaks_in: i64,
    /// Its boss bar's progress.
    pub progress: f64,
}

impl Default for WitherOwn {
    fn default() -> WitherOwn {
        WitherOwn {
            heads: [None; 3],
            next: [0; 2],
            idle: [0; 2],
            breaks_in: 0,
            progress: 1.0,
        }
    }
}

fn own<'a>(t: &'a mut Turn) -> &'a mut WitherOwn {
    if t.mind.own.family::<WitherOwn>().is_none() {
        t.mind.own.family = Some(Box::<WitherOwn>::default());
    }
    t.mind
        .own
        .family_mut::<WitherOwn>()
        .expect("a wither's own fields were just set")
}

fn invulnerable(data: &FamilyData) -> i64 {
    int(data, "invul")
}

/// `isPowered`: at or below half its health.
fn powered(health: f64, max: f64) -> bool {
    health <= f(max / 2.0)
}

fn turn_powered(t: &Turn) -> bool {
    let max = f(t.attribute("minecraft:max_health"));
    powered(t.mob.body.mob.living.health.value, max)
}

/// `getHeadX/Y/Z`: a head's middle; the main one is `0`.
fn head_at(t: &Turn, head: i32) -> [f64; 3] {
    if head <= 0 {
        return [t.x(), t.y() + 3.0, t.z()];
    }
    let angle = f(f(t.mind.body_yaw + (180 * (head - 1)) as f64) * f(std::f64::consts::PI / 180.0));
    [
        t.x() + fmath::cos(angle) * 1.3,
        t.y() + f(2.2),
        t.z() + fmath::sin(angle) * 1.3,
    ]
}

/// `performRangedAttack(head, x, y, z, dangerous)`: a skull from the head
/// toward `at`, a blue one when `dangerous`.
fn shoot(t: &mut Turn, head: i32, at: [f64; 3], dangerous: bool) {
    let cell = t.block();
    t.effect(Effect::LevelEvent {
        cell,
        kind: 1024,
        data: 0,
    });
    let from = head_at(t, head);
    let [x, y, z] = normalize(normalize([
        at[0] - from[0],
        at[1] - from[1],
        at[2] - from[2],
    ]));
    let skull = Value::tuple([
        Value::Binary(b"minecraft:wither_skull".to_vec()),
        Value::vec3(from),
        Value::vec3([x * 0.1, y * 0.1, z * 0.1]),
        Value::tuple([Value::Float(f(t.yaw())), Value::Float(f(t.pitch()))]),
        Value::Map(Map::from_atoms([("dangerous", Value::bool(dangerous))])),
    ]);
    t.effect(Effect::Projectile(skull));
}

/// `performRangedAttack(head, target)`: at its middle; one in a thousand of
/// the main head's is blue.
fn shoot_at(t: &mut Turn, head: i32, target: &Seen) {
    let at = [target.x(), target.y() + f(target.eye) * 0.5, target.z()];
    let dangerous = head == 0 && t.float() < f(0.001);
    shoot(t, head, at, dangerous);
}

/// The wither family.
pub struct Wither {
    types: [&'static str; 1],
    type_id: u16,
    /// By entity type: `#wither_friends`.
    friends: Vec<bool>,
    /// By block: `#wither_immune`.
    immune: Vec<bool>,
    /// Damage types `#wither_immune_to` and `#bypasses_invulnerability`.
    ignored: Vec<bool>,
    bypassing: Vec<bool>,
    armor_stand: Option<u16>,
}

impl Wither {
    pub fn new(facts: &MobFacts) -> Result<Wither, String> {
        let damage = |tag: &str| {
            (0..facts.damage_types.types.len())
                .map(|id| facts.damage_tag(id as u16, tag))
                .collect()
        };
        Ok(Wither {
            types: [WITHER],
            type_id: entity(facts, WITHER)?,
            friends: (0..facts.entities.types.len())
                .map(|id| facts.entity_tag(id as u16, "minecraft:wither_friends"))
                .collect(),
            immune: (0..facts.blocks.blocks.len())
                .map(|id| facts.block_tag(id as u16, "minecraft:wither_immune"))
                .collect(),
            ignored: damage("minecraft:wither_immune_to"),
            bypassing: damage("minecraft:bypasses_invulnerability"),
            armor_stand: facts.entities.id("minecraft:armor_stand"),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[("invul", Value::Int(0))])
    }

    /// `LIVING_ENTITY_SELECTOR`: no undead, and attackable.
    fn wants(&self, target: Entity<'_, Extra>) -> bool {
        match target.type_id() {
            Some(ty) => {
                !self.friends.get(ty as usize).copied().unwrap_or(false)
                    && Some(ty) != self.armor_stand
            }
            None => true,
        }
    }

    /// `canDestroy`.
    fn breaks(&self, level: &Level, state: u16) -> bool {
        !level.state_flag(state, AIR)
            && !level
                .facts
                .blocks
                .block_id(state)
                .and_then(|id| self.immune.get(id as usize).copied())
                .unwrap_or(false)
    }

    /// The charge's step: its bar fills, it heals, and at its end it blows
    /// up (`explode` with `ExplosionInteraction.MOB`).
    fn charge(&self, t: &mut Turn, charge: i64) {
        let left = charge - 1;
        own(t).progress = f(1.0 - f(left as f64 / 220.0));
        if left <= 0 {
            let blast = Map::from_atoms([
                ("center", Value::vec3([t.x(), t.eye_y(), t.z()])),
                ("radius", Value::Float(7.0)),
                ("powered", Value::bool(false)),
            ]);
            t.effect(Effect::Explode(Value::Map(blast)));
            let cell = t.block();
            t.effect(Effect::LevelEvent {
                cell,
                kind: 1023,
                data: 0,
            });
        }
        t.mob.body.data.set("invul", Value::Int(left));
        if t.mind.tick % 10 == 0 {
            health::heal(&mut t.mob.body.mob.living.health, 10.0);
        }
    }

    /// Side head `i`'s (1 or 2) look: the blue skull of an idle one, a shot
    /// at its target while it can hit it, else a target at random of those
    /// within 20 blocks.
    fn side_head(&self, t: &mut Turn, i: usize) {
        let tick = t.mind.tick;
        if tick < own(t).next[i - 1] {
            return;
        }
        let wait = t.int(10) as i64;
        own(t).next[i - 1] = tick + 10 + wait;
        if matches!(t.level.difficulty, Difficulty::Normal | Difficulty::Hard) {
            let idle = own(t).idle[i - 1];
            own(t).idle[i - 1] = idle + 1;
            if idle > 15 {
                let [x, y, z] = t.pos();
                let mut near = |at: f64, by: f64| t.double() * ((at + by) - (at - by)) + (at - by);
                let at = [near(x, 10.0), near(y, 5.0), near(z, 10.0)];
                shoot(t, i as i32 + 1, at, true);
                own(t).idle[i - 1] = 0;
            }
        }
        if let Some((target, _)) = own(t).heads[i] {
            let seen = t.entity(Some(&target)).filter(|e| {
                t.can_attack(&target) && t.distance_sq(e.position) <= 900.0 && t.sees(&target)
            });
            match seen {
                Some(e) => {
                    shoot_at(t, i as i32 + 1, &e);
                    let wait = t.int(20) as i64;
                    let o = own(t);
                    o.next[i - 1] = tick + 40 + wait;
                    o.idle[i - 1] = 0;
                }
                None => own(t).heads[i] = None,
            }
            return;
        }
        let near = self.near(t);
        if !near.is_empty() {
            let n = t.int(near.len() as i32) as usize;
            let e = &near[n];
            own(t).heads[i] = Some((e.reference, e.id));
        }
    }

    /// `getNearbyEntities(LivingEntity, TARGETING_CONDITIONS, ...)`.
    fn near(&self, t: &mut Turn) -> Vec<Seen> {
        let b = inflate(&t.bbox(), 20.0, 8.0, 20.0);
        let mut near: Vec<Seen> = t
            .sensing
            .players
            .iter()
            .map(|p| Seen::of(Entity::Player(p)))
            .filter(|p| crate::mobs::sensing::intersects(&p.bbox, &b))
            .collect();
        near.extend(t.mobs_in(Kinds::Any, &b));
        let pick = |_: &Level, _: &Eyes, e: Entity<'_, Extra>| self.wants(e);
        let targeting = Targeting::new(true).range(20.0).select(&pick);
        near.retain(|e| t.test(&e.reference, &targeting));
        near
    }

    /// The blocks around it, 20 ticks after a hurt: each that is not
    /// `#wither_immune` breaks with its drops; plain water and lava only
    /// splash.
    fn break_around(&self, t: &mut Turn) {
        let [x, y, z] = t.block();
        let width = fmath::floor(f(f(t.width / 2.0) + 1.0));
        let height = fmath::floor(t.height);
        let mut broke = false;
        // `BlockPos.betweenClosed`: x fastest, then y, then z.
        for z in z - width..=z + width {
            for y in y..=y + height {
                for x in x - width..=x + width {
                    let cell = [x, y, z];
                    let Some(state) = t.level.block(cell) else {
                        continue;
                    };
                    if !self.breaks(t.level, state) {
                        continue;
                    }
                    if self.plain_fluid(t.level, state) {
                        t.effect(Effect::LevelEvent {
                            cell,
                            kind: 2001,
                            data: state as i32,
                        });
                    } else {
                        t.effect(Effect::DestroyBlock { cell, state });
                        // Gone at once for its own move, which follows.
                        let left = match t.level.fluid_of(state) {
                            FluidKind::Water => {
                                t.level.facts.blocks.default_state("minecraft:water")
                            }
                            _ => None,
                        };
                        t.level.doors.insert(cell, left.unwrap_or(0));
                        broke = true;
                    }
                }
            }
        }
        if broke {
            t.effect(Effect::LevelEvent {
                cell: [x, y, z],
                kind: 1022,
                data: 0,
            });
        }
    }

    /// A block that is nothing but its fluid (`destroyBlock` leaves it as it
    /// was).
    fn plain_fluid(&self, level: &Level, state: u16) -> bool {
        level.fluid_of(state) != FluidKind::Empty
            && level.facts.blocks.block_id(state).is_some_and(|id| {
                ["minecraft:water", "minecraft:lava"]
                    .iter()
                    .any(|name| level.facts.blocks.id(name) == Some(id))
            })
    }

    fn turned(direct: Option<&Attacker>) -> bool {
        direct.is_some_and(|d| TURNED.contains(&d.entity_type.as_str()))
    }
}

impl Hooks for Wither {
    fn target(&self, _level: &Level, _eyes: &Eyes, _tag: Tag, target: Entity<'_, Extra>) -> bool {
        self.wants(target)
    }

    /// `WaterAvoidingRandomFlyingGoal.getPosition`.
    fn position(&self, t: &mut Turn, _tag: Tag) -> Option<[f64; 3]> {
        let view = fmath::view_vector(t.pitch(), t.head());
        let ahead = [view[0], view[2]];
        random_pos::hover(t, 8, 7, ahead, [1, 3])
            .or_else(|| random_pos::air_and_water(t, 8, 4, -2, ahead))
    }

    fn perform(&self, t: &mut Turn, _tag: Tag, target: &Seen, _power: f64) {
        shoot_at(t, 0, target);
    }
}

impl Family for Wither {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Wither::data_of()).unwrap_or_else(FamilyData::empty)
    }

    /// Its heads' targets and its charge, and its boss bar's progress, which
    /// is no entity data (`Valimc.Entity.NativeBody`).
    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let own = body
            .mob
            .ai
            .as_ref()
            .and_then(|m| m.state.as_ref())
            .and_then(|s| s.own.family::<WitherOwn>());
        let charge = invulnerable(&body.data);
        let progress = match own {
            Some(o) => o.progress,
            None if charge > 0 => f(1.0 - f(charge as f64 / 220.0)),
            None => 1.0,
        };
        let head = |i: usize| own.and_then(|o| o.heads[i]).map_or(0, |(_, id)| id as i64);
        vec![
            value("boss_bar", Value::Float(progress), Value::atom("nil")),
            value("wither_target_a", Value::Int(head(0)), Value::Int(0)),
            value("wither_target_b", Value::Int(head(1)), Value::Int(0)),
            value("wither_target_c", Value::Int(head(2)), Value::Int(0)),
            value("wither_invulnerable", Value::Int(charge), Value::Int(0)),
        ]
    }

    /// `hurtServer` before its super: what passes it by.
    fn ignores_with(&self, rules: &Rules, body: &Body, hit: &Hit) -> bool {
        let of = |by: &[bool]| by.get(hit.source as usize).copied().unwrap_or(false);
        let from = |test: &dyn Fn(u16) -> bool| {
            hit.attacker
                .as_ref()
                .and_then(|a| rules.facts.entities.id(&a.entity_type))
                .is_some_and(test)
        };
        let max = || {
            f(hooks::attribute(
                rules.facts,
                self.type_id,
                &body.mob,
                "minecraft:max_health",
            ))
        };
        of(&self.ignored)
            || (invulnerable(&body.data) > 0 && !of(&self.bypassing))
            || (Wither::turned(hit.direct.as_ref())
                && powered(body.mob.living.health.value, max()))
            // Another wither is undead too.
            || from(&|ty| self.friends.get(ty as usize).copied().unwrap_or(false))
    }

    /// What it does not turn away sets its breaking off and makes its side
    /// heads restless, whether or not it hurts.
    fn struck(&self, rules: &Rules, body: &mut Body, hit: &Hit) {
        if self.ignores_with(rules, body, hit) {
            return;
        }
        let Some(state) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) else {
            return;
        };
        if state.own.family::<WitherOwn>().is_none() {
            state.own.family = Some(Box::<WitherOwn>::default());
        }
        if let Some(own) = state.own.family_mut::<WitherOwn>() {
            if own.breaks_in <= 0 {
                own.breaks_in = 20;
            }
            for idle in &mut own.idle {
                *idle += 3;
            }
        }
    }
}

impl Kind for Wither {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Wither"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered {
            goals: vec![
                Registration::new(0, "WitherDoNothingGoal", MOVE | JUMP | LOOK, Charging),
                Registration::new(
                    2,
                    "RangedAttackGoal",
                    MOVE | LOOK,
                    RangedAttack::new(1.0, 40, 40, 20.0, TAG),
                ),
                Registration::new(
                    5,
                    "WaterAvoidingRandomFlyingGoal",
                    MOVE,
                    RandomStroll::new(
                        1.0,
                        StrollOptions {
                            position: Some(TAG),
                            ..StrollOptions::default()
                        },
                    ),
                ),
                Registration::new(
                    6,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(8.0, 0.02, false, None),
                ),
                Registration::new(
                    7,
                    "RandomLookAroundGoal",
                    MOVE | LOOK,
                    RandomLookAround::new(),
                ),
            ],
            targets: vec![
                Registration::new(
                    1,
                    "HurtByTargetGoal",
                    TARGET,
                    HurtByTarget::new(false, Vec::new(), Vec::new()),
                ),
                Registration::new(
                    2,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Living,
                        None,
                        false,
                        TargetOptions {
                            selector: Some(TargetTest::Family(TAG)),
                            interval: 0,
                            ..TargetOptions::default()
                        },
                    ),
                ),
            ],
        }
    }

    fn navigation(&self, _type_id: u16) -> NavSpec {
        NavSpec {
            kind: NavKind::Fly,
            can_float: true,
            ..NavSpec::default()
        }
    }

    /// Nothing it is in slows it (`makeStuckInBlock`).
    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            unstuck: true,
            ..KindMotion::default()
        }
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Wither::data_of()
    }

    /// `addEffect`: none.
    fn affected(&self, _effect: i32) -> bool {
        false
    }

    /// Dying, it still flies at its target.
    fn dying(&self) -> bool {
        true
    }

    /// `checkDespawn`: never idle.
    fn tick_start(&self, t: &mut Turn) {
        t.mind.no_action = 0;
    }

    /// `aiStep` before its super: its fall and rise damped, it climbs to
    /// what its main head targets (five blocks above until it is powered)
    /// and drives at it from three blocks off, facing the way it goes.
    fn before_ai(&self, t: &mut Turn) {
        let [mut vx, mut vy, mut vz] = t.velocity();
        vy *= 0.6;
        let target = own(t).heads[0].and_then(|(r, _)| t.entity(Some(&r)));
        if let Some(e) = target {
            if t.y() < e.y() || (!turn_powered(t) && t.y() < e.y() + 5.0) {
                vy = vy.max(0.0);
                vy += 0.3 - vy * f(0.6);
            }
            let (dx, dz) = (e.x() - t.x(), e.z() - t.z());
            if dx * dx + dz * dz > 9.0 {
                let [sx, _, sz] = normalize([dx, 0.0, dz]);
                vx += sx * 0.3 - vx * 0.6;
                vz += sz * 0.3 - vz * 0.6;
            }
        }
        t.mob.body.velocity = [vx, vy, vz];
        if vx * vx + vz * vz > 0.05 {
            let degrees = f(180.0 / f(std::f64::consts::PI));
            t.mob.body.yaw = f(f(f(fmath::atan2(vz, vx)) * degrees) - 90.0);
        }
    }

    fn custom_step(&self, t: &mut Turn) {
        let charge = invulnerable(t.data());
        if charge > 0 {
            self.charge(t, charge);
            return;
        }
        self.side_head(t, 1);
        self.side_head(t, 2);
        let target = t.target().map(|e| (e.reference, e.id));
        own(t).heads[0] = target;
        if own(t).breaks_in > 0 {
            own(t).breaks_in -= 1;
            if own(t).breaks_in == 0 && t.level.rules.mob_griefing {
                self.break_around(t);
            }
        }
        if t.mind.tick % 20 == 0 {
            health::heal(&mut t.mob.body.mob.living.health, 1.0);
        }
        let max = f(t.attribute("minecraft:max_health"));
        own(t).progress = f(t.mob.body.mob.living.health.value / max);
    }

    fn move_control(&self, t: &mut Turn) {
        flying::tick(t, 10.0);
    }

    /// Its particles are drawn from its random though no client is sent
    /// them (`addParticle` on a server level).
    fn after_ai(&self, t: &mut Turn) {
        let powered = turn_powered(t);
        for _ in 0..3 {
            for _ in 0..3 {
                t.gaussian();
            }
            if powered && t.level.random().int(4) == 0 {
                for _ in 0..3 {
                    t.gaussian();
                }
            }
        }
        if invulnerable(t.data()) > 0 {
            for _ in 0..3 {
                t.gaussian();
                t.float();
                t.gaussian();
            }
        }
    }
}

/// `WitherDoNothingGoal`: it holds still while it charges.
#[derive(Clone, Debug, PartialEq)]
pub struct Charging;

impl Goal for Charging {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        invulnerable(t.data()) > 0
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Wither.Charging"
    }
}
