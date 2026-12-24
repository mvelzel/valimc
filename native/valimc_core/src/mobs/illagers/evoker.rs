//! Evokers (VMC-044d3, vanilla's `Evoker`):
//!
//! - **Goals**: a raider's (patrolling; the raid's, VMC-044e3), floating,
//!   casting, fleeing players and creakings within eight blocks, its three
//!   spells, wandering and looking at players and mobs; whoever hurt it (not
//!   a raider, alerting other evokers), players and villagers (kept unseen
//!   for 300 ticks) and iron golems as targets.
//! - **Spells**: summoning three vexes while fewer than `nextInt(8) + 1` are
//!   near (VMC-044d4), fangs at its target (a line of sixteen, or rings of
//!   five and eight when it is within three blocks), and wololo: a blue
//!   sheep within sixteen turns red while mobs may grief, when it has no
//!   target.
//! - **Allies**: an illager's, and the vexes an illager friend owns.
//! - **Spawning**: a raider's.

use super::raider::{self, LongDistancePatrol, Raiders};
use super::spellcaster::{self, FANGS, SUMMON_VEX, WOLOLO};
use super::vex::{self, VEX};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    AvoidEntity, EntityTest, Float, HurtByTarget, LookAtPlayer, MobTypes, NearestAttackableTarget,
    RandomStroll, TargetKind,
};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::mind::MindState;
use crate::mobs::ai::navigation;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Eyes, Kinds, Targeting, Turn};
use crate::mobs::ai::{Extra, Opaque};
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, Registered, Registration};
use crate::mobs::level::{Level, STURDY_UP};
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::monsters::entity;
use crate::mobs::sensing::{inflate, Entity, Ref, Uuid};
use crate::mobs::term::{Atom, Value};

pub const EVOKER: &str = "minecraft:evoker";

/// `DyeColor.BLUE` and `RED`.
const BLUE: i64 = 11;
const RED: i64 = 14;

/// The evoker family.
pub struct Evoker {
    types: [&'static str; 1],
    raiders: Raiders,
    evoker: u16,
    vex: u16,
    sheep: u16,
    creaking: u16,
    iron_golem: u16,
}

impl Evoker {
    pub fn new(facts: &MobFacts) -> Result<Evoker, String> {
        Ok(Evoker {
            types: [EVOKER],
            raiders: Raiders::new(facts)?,
            evoker: entity(facts, EVOKER)?,
            vex: entity(facts, VEX)?,
            sheep: entity(facts, "minecraft:sheep")?,
            creaking: entity(facts, "minecraft:creaking")?,
            iron_golem: entity(facts, "minecraft:iron_golem")?,
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        let mut data = raider::data();
        data.extend(spellcaster::data());
        data
    }
}

/// What an evoker keeps beyond its data: the sheep it would wololo.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Wololo(Option<Ref>);

fn wololo_target(t: &Turn) -> Option<Ref> {
    t.mind.own.family::<Wololo>().and_then(|w| w.0)
}

fn set_wololo_target(t: &mut Turn, target: Option<Ref>) {
    t.mind.own.family = Some(Box::new(Wololo(target)));
}

impl Hooks for Evoker {
    fn can_attack(&self, _eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        self.raiders.illager_can_attack(target)
    }

    /// `Evoker.considersEntityAsAlly`: an illager's allies, and a vex that
    /// it or an ally of its owns: an evoker of its team, or one without a
    /// team while it has none.
    fn ally(&self, level: &Level, eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        if self.raiders.illager_ally(level, &eyes.uuid, target) {
            return true;
        }
        let Entity::Mob(m) = target else { return false };
        m.type_id == self.vex
            && vex::owner(m.extra.data.as_ref()).is_some_and(|owner| {
                owner == eyes.uuid || level.team(&eyes.uuid) == level.team(&owner)
            })
    }
}

impl Family for Evoker {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Evoker::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![raider::values(body), spellcaster::values(body)]
    }

    fn loot_properties(&self, body: &Body) -> Vec<(String, String)> {
        self.raiders.loot_properties(body)
    }
}

impl Kind for Evoker {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Evoker"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn raider(&self) -> bool {
        true
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        let raiders = self.raiders.raiders.clone();
        let mut player =
            NearestAttackableTarget::new(TargetKind::Player, None, true, TargetOptions::default());
        player.fields.unseen = 300;
        let mut villager = NearestAttackableTarget::new(
            TargetKind::Mob,
            Some(MobTypes::Types(self.raiders.villagers.clone())),
            false,
            TargetOptions::default(),
        );
        villager.fields.unseen = 300;
        Registered {
            goals: crate::mobs::illagers::raid_goals::with(
                vec![
                    Registration::new(
                        4,
                        "LongDistancePatrolGoal",
                        MOVE,
                        LongDistancePatrol::new(0.7, 0.595, raiders.clone()),
                    ),
                    Registration::new(0, "FloatGoal", JUMP, Float::new()),
                    Registration::new(1, "EvokerCastingSpellGoal", MOVE | LOOK, Casting),
                    Registration::new(
                        2,
                        "AvoidEntityGoal",
                        MOVE,
                        AvoidEntity::new(EntityTest::Players, 8.0, 0.6, 1.0),
                    ),
                    Registration::new(
                        3,
                        "AvoidEntityGoal",
                        MOVE,
                        AvoidEntity::new(EntityTest::Mobs(vec![self.creaking]), 8.0, 0.6, 1.0),
                    ),
                    Registration::new(
                        4,
                        "EvokerSummonSpellGoal",
                        0,
                        UseSpell::new(Spell::Summon { vex: self.vex }),
                    ),
                    Registration::new(5, "EvokerAttackSpellGoal", 0, UseSpell::new(Spell::Fangs)),
                    Registration::new(
                        6,
                        "EvokerWololoSpellGoal",
                        0,
                        UseSpell::new(Spell::Wololo { sheep: self.sheep }),
                    ),
                    Registration::new(
                        8,
                        "RandomStrollGoal",
                        MOVE,
                        RandomStroll::new(0.6, StrollOptions::default()),
                    ),
                    Registration::new(
                        9,
                        "LookAtPlayerGoal",
                        LOOK,
                        LookAtPlayer::new(3.0, 1.0, false, None),
                    ),
                    Registration::new(
                        10,
                        "LookAtPlayerGoal",
                        LOOK,
                        LookAtPlayer::new(8.0, 0.02, false, Some(MobTypes::Any)),
                    ),
                ],
                &self.raiders.raiders.clone(),
                true,
                "minecraft:entity.evoker.celebrate",
            ),
            targets: vec![
                Registration::new(
                    1,
                    "HurtByTargetGoal",
                    TARGET,
                    HurtByTarget::new(true, vec![self.evoker], raiders),
                ),
                Registration::new(2, "NearestAttackableTargetGoal", TARGET, player),
                Registration::new(3, "NearestAttackableTargetGoal", TARGET, villager),
                Registration::new(
                    3,
                    "NearestAttackableTargetGoal",
                    TARGET,
                    NearestAttackableTarget::new(
                        TargetKind::Mob,
                        Some(MobTypes::Types(vec![self.iron_golem])),
                        false,
                        TargetOptions::default(),
                    ),
                ),
            ],
        }
    }

    /// A raider's `finalizeSpawn`, then a mob's.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        raider::finalize(t, reason, true, false);
        spawn::mob(t, reason);
    }

    /// `SpellcasterIllager.customServerAiStep`.
    fn custom_step(&self, t: &mut Turn) {
        spellcaster::count_down(t);
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Evoker::data_of()
    }

    fn data_change(&self, data: &mut FamilyData, change: &dyn Opaque) {
        if let Some(c) = change.as_any().downcast_ref::<raider::RaiderChange>() {
            c.apply(data);
        }
    }

    fn remote_change(&self, mind: &mut MindState, change: &dyn Opaque) {
        raider::remote_change(mind, change);
    }
}

/// `EvokerCastingSpellGoal`: while it casts it stands, looking at its
/// target, else at the sheep it would wololo.
#[derive(Clone, Debug, PartialEq)]
pub struct Casting;

impl Goal for Casting {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        spellcaster::casting(t.data())
    }

    fn start(&mut self, t: &mut Turn) {
        navigation::stop(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        spellcaster::set_spell(t, spellcaster::NONE);
    }

    fn tick(&mut self, t: &mut Turn) {
        let (y_max, x_max) = (t.facts.max_head_y_rot, t.facts.max_head_x_rot);
        // `getTarget()` itself, valid or not; else the wololo target.
        let seen = match t.entity(t.mind.target.as_ref()) {
            Some(target) => Some(target),
            None => {
                let sheep = wololo_target(t);
                t.entity(sheep.as_ref())
            }
        };
        if let Some(e) = seen {
            t.look_at([e.x(), e.y() + e.eye, e.z()], y_max, x_max);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Evoker.Casting"
    }
}

/// One of its spells.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Spell {
    Summon { vex: u16 },
    Fangs,
    Wololo { sheep: u16 },
}

/// `EvokerSummonSpellGoal`, `EvokerAttackSpellGoal` and
/// `EvokerWololoSpellGoal` (`SpellcasterUseSpellGoal`s).
#[derive(Clone, Debug, PartialEq)]
pub struct UseSpell {
    pub spell: Spell,
    /// `attackWarmupDelay`.
    pub warmup: i64,
    /// `nextAttackTickCount`.
    pub next: i64,
}

impl UseSpell {
    fn new(spell: Spell) -> UseSpell {
        UseSpell {
            spell,
            warmup: 0,
            next: 0,
        }
    }

    /// `getCastWarmupTime`, `getCastingTime`, `getCastingInterval`, the
    /// prepare sound and the spell.
    fn timing(&self) -> (i64, i64, i64, &'static str, i64) {
        match self.spell {
            Spell::Summon { .. } => (
                20,
                100,
                340,
                "minecraft:entity.evoker.prepare_summon",
                SUMMON_VEX,
            ),
            Spell::Fangs => (20, 40, 100, "minecraft:entity.evoker.prepare_attack", FANGS),
            Spell::Wololo { .. } => (
                40,
                60,
                140,
                "minecraft:entity.evoker.prepare_wololo",
                WOLOLO,
            ),
        }
    }

    fn perform(&self, t: &mut Turn) {
        match self.spell {
            Spell::Summon { .. } => summon(t),
            Spell::Fangs => fangs(t),
            Spell::Wololo { .. } => wololo(t),
        }
    }
}

impl Goal for UseSpell {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        match self.spell {
            Spell::Summon { vex } => {
                if !spellcaster::may_cast(t, self.next) {
                    return false;
                }
                let vexes = vexes_near(t, vex);
                t.int(8) + 1 > vexes
            }
            Spell::Fangs => spellcaster::may_cast(t, self.next),
            Spell::Wololo { sheep } => {
                if t.mind.target.is_some()
                    || spellcaster::casting(t.data())
                    || t.mind.tick < self.next
                    || !t.level.rules.mob_griefing
                {
                    return false;
                }
                let blue = blue_sheep(t, sheep);
                if blue.is_empty() {
                    return false;
                }
                let i = t.int(blue.len() as i32) as usize;
                set_wololo_target(t, Some(blue[i]));
                true
            }
        }
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        match self.spell {
            Spell::Wololo { .. } => wololo_target(t).is_some() && self.warmup > 0,
            _ => spellcaster::may_continue(t, self.warmup),
        }
    }

    fn start(&mut self, t: &mut Turn) {
        let (warmup, casting, interval, prepare, spell) = self.timing();
        let warmup = self.adjusted(warmup);
        let (warmup, next) = spellcaster::start(t, warmup, casting, interval, prepare, spell);
        self.warmup = warmup;
        self.next = next;
    }

    fn stop(&mut self, t: &mut Turn) {
        if let Spell::Wololo { .. } = self.spell {
            set_wololo_target(t, None);
        }
    }

    fn tick(&mut self, t: &mut Turn) {
        self.warmup -= 1;
        if self.warmup == 0 {
            self.perform(t);
            t.sound("minecraft:entity.evoker.cast_spell", 1.0, 1.0);
        }
    }

    fn name(&self) -> &'static str {
        match self.spell {
            Spell::Summon { .. } => "Valimc.AI.Mobs.Evoker.Summon",
            Spell::Fangs => "Valimc.AI.Mobs.Evoker.Fangs",
            Spell::Wololo { .. } => "Valimc.AI.Mobs.Evoker.Wololo",
        }
    }
}

/// The living vexes within sixteen blocks (`getNearbyEntities(Vex, range
/// 16 ignoring sight and invisibility, box inflated by 16)`).
fn vexes_near(t: &mut Turn, vex: u16) -> i32 {
    let b = inflate(&t.bbox(), 16.0, 16.0, 16.0);
    let targeting = Targeting::new(false)
        .range(16.0)
        .sight(false)
        .invisible(false);
    let found = t.mobs_in(Kinds::Types(&[vex]), &b);
    found
        .iter()
        .filter(|m| t.test(&m.reference, &targeting))
        .count() as i32
}

/// The blue sheep it sees within sixteen (`getNearbyEntities(Sheep, range
/// 16 where blue, box inflated by 16, 4, 16)`), in the level's order.
fn blue_sheep(t: &mut Turn, sheep: u16) -> Vec<Ref> {
    let b = inflate(&t.bbox(), 16.0, 4.0, 16.0);
    let blue = |_: &Level, _: &Eyes, e: Entity<'_, Extra>| match e {
        Entity::Mob(m) => {
            m.extra
                .data
                .as_ref()
                .and_then(|d| d.get("color"))
                .and_then(Value::as_int)
                == Some(BLUE)
        }
        _ => false,
    };
    let targeting = Targeting::new(false).range(16.0).select(&blue);
    let found = t.mobs_in(Kinds::Types(&[sheep]), &b);
    found
        .iter()
        .filter(|m| t.test(&m.reference, &targeting))
        .map(|m| m.reference)
        .collect()
}

/// `EvokerWololoSpellGoal.performSpellCasting`: a living sheep turns red.
fn wololo(t: &mut Turn) {
    let Some(sheep) = wololo_target(t) else {
        return;
    };
    if t.entity(Some(&sheep)).is_some_and(|s| s.alive) {
        t.effect(Effect::Own {
            mob: sheep.uuid,
            change: Box::new(crate::mobs::animals::sheep::Recolor(RED)),
        });
    }
}

/// `EvokerAttackSpellGoal.performSpellCasting`: rings of fangs around it
/// when its target is within three blocks, else a line of sixteen toward
/// it, each on the first sturdy floor between the heights of the two.
fn fangs(t: &mut Turn) {
    let Some(target) = t.entity(t.mind.target.as_ref()) else {
        return;
    };
    let [x, y, z] = t.pos();
    let min_y = target.y().min(y);
    let max_y = target.y().max(y) + 1.0;
    let toward = f(fmath::atan2(target.z() - z, target.x() - x));
    let pi = f(std::f64::consts::PI);
    if t.distance_sq(target.position) < 9.0 {
        for i in 0..5 {
            let angle = f(toward + f(f(i as f64 * pi) * f(0.4)));
            let (cx, cz) = (x + fmath::cos(angle) * 1.5, z + fmath::sin(angle) * 1.5);
            fang(t, cx, cz, min_y, max_y, angle, 0);
        }
        let fifth = f(std::f64::consts::PI * 2.0 / 5.0);
        for i in 0..8 {
            let step = f(f(f(i as f64 * pi) * 2.0) / 8.0);
            let angle = f(f(toward + step) + fifth);
            let (cx, cz) = (x + fmath::cos(angle) * 2.5, z + fmath::sin(angle) * 2.5);
            fang(t, cx, cz, min_y, max_y, angle, 3);
        }
    } else {
        for i in 0..16 {
            let reach = 1.25 * (i + 1) as f64;
            let (cx, cz) = (
                x + fmath::cos(toward) * reach,
                z + fmath::sin(toward) * reach,
            );
            fang(t, cx, cz, min_y, max_y, toward, i);
        }
    }
}

/// `createSpellEntity`: down from `max_y` to a block above a sturdy top,
/// no lower than a block under `min_y`; the fangs stand on what is there.
fn fang(t: &mut Turn, x: f64, z: f64, min_y: f64, max_y: f64, angle: f64, delay: i32) {
    let (bx, bz) = (fmath::floor(x), fmath::floor(z));
    let mut y = fmath::floor(max_y);
    let lowest = fmath::floor(min_y) - 1;
    loop {
        let below = t.level.block([bx, y - 1, bz]);
        if below.is_some_and(|s| t.level.state_flag(s, STURDY_UP)) {
            let top = if t.level.air([bx, y, bz]) {
                0.0
            } else {
                top_of(t.level, [bx, y, bz])
            };
            let at = [x, y as f64 + top, z];
            let yaw = f(angle * f(180.0 / f(std::f64::consts::PI)));
            t.effect(Effect::Fang {
                at,
                yaw,
                warmup: delay,
            });
            // `Vec3(x, y + top, z)`.
            t.effect(Effect::GameEvent {
                event: "entity_place",
                cell: [bx, fmath::floor(y as f64 + top), bz],
            });
            return;
        }
        y -= 1;
        if y < lowest {
            return;
        }
    }
}

/// The top of a block's collision shape (`getCollisionShape(...).max(Y)`),
/// 0 for none.
fn top_of(level: &Level, p: [i32; 3]) -> f64 {
    let Some(state) = level.block(p) else {
        return 0.0;
    };
    let picked = level
        .physics
        .shapes
        .shape(state, p, &crate::physics::table::Context::default());
    picked.shape.bounds().map_or(0.0, |b| b.max[1])
}

/// `EvokerSummonSpellGoal.performSpellCasting`: three vexes, each on a spot
/// around it a block up (its random), finished at once on the level random,
/// owned by it, bound to its spot and given 30 to 119 seconds of life.
fn summon(t: &mut Turn) {
    let me: Uuid = t.uuid;
    for _ in 0..3 {
        let [bx, by, bz] = t.block();
        let dx = -2 + t.int(5);
        let dz = -2 + t.int(5);
        let pos = [bx + dx, by + 1, bz + dz];
        let at = [pos[0] as f64 + 0.5, pos[1] as f64, pos[2] as f64 + 0.5];
        let reason = Atom::from_static("mob_summoned");
        let made = spawn::summon(t, VEX, at, &reason);
        let life = 20 * (30 + t.int(90)) as i64;
        if let Some(mut mob) = made {
            vex::bind(&mut mob.body.data, me, pos, life);
            t.effect(Effect::Summon(Box::new(mob)));
            t.effect(Effect::GameEvent {
                event: "entity_place",
                cell: pos,
            });
        }
    }
}
