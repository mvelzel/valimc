//! Goats (vanilla's `Goat` and `GoatAi`, VMC-043k): an animal with a brain
//! that leaps over ledges and rams what stands still.
//!
//! - **Long jumps** (`long_jump`): every 30 to 60 seconds, to a place up to
//!   five blocks away it cannot walk to.
//! - **Rams**: every 30 to 300 seconds (a screaming goat's 5 to 15) it backs
//!   off four to seven blocks from a player or mob in a straight line,
//!   lowers its head for a second and charges: a hit that angers no one and
//!   a knockback of its own. A charge into a block that snaps goat horns
//!   costs an adult one of its horns, an item whose instrument its uuid
//!   gives.
//! - **Idle**: looking at players, breeding, following food or its parent,
//!   strolling. It gives milk like a cow and falls ten hearts' halves
//!   softer.
//!
//! One goat in fifty screams; one adult in ten spawns with a single horn.

use super::animal;
use super::long_jump::{self, sample, Jumper};
use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer};
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::{
    self, Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Sensor, Tracker,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goals::panic::CAUSES;
use crate::mobs::ai::paths::bottom_center;
use crate::mobs::ai::turn::{Eyes, Kinds, Seen, Targeting, Turn};
use crate::mobs::ai::{navigation, random_pos, spawn, Extra};
use crate::mobs::ambient::armor_stand::ARMOR_STAND;
use crate::mobs::animals::{age, cow, item, Animal, Species};
use crate::mobs::combat::{SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{InteractEvent, Interaction, Outcome};
use crate::mobs::kinds::{NavSpec, Registered};
use crate::mobs::level::Level;
use crate::mobs::living::items;
use crate::mobs::model::{Body, FamilyData, Mind};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{intersects, Entity, Ref, Uuid};
use crate::mobs::term::{Atom, Map, Value};
use std::any::Any;

use Cond::{Absent, Present, Registered as Known};

pub const GOAT: &str = "minecraft:goat";

const BETWEEN_JUMPS: (i32, i32) = (600, 1200);
const BETWEEN_RAMS: (i32, i32) = (600, 6000);
const BETWEEN_RAMS_SCREAMER: (i32, i32) = (100, 300);
const ATTACK: &str = "minecraft:attack_damage";

/// The least and most blocks it backs off before a ram.
const RAM_DISTANCE: (i32, i32) = (4, 7);
/// The ticks it stands with its head lowered.
const PREPARE: i64 = 20;

/// What it keeps beyond its saved state (`Mind.own`): whether it was a baby
/// when its age last crossed zero.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct GoatOwn {
    pub young: bool,
}

pub struct Goat {
    milk: cow::Milk,
    screaming_milk: i32,
    eat: [i32; 2],
}

impl Goat {
    pub fn new(facts: &MobFacts) -> Result<Goat, String> {
        let sound = |name| super::sound(facts, name);
        Ok(Goat {
            milk: cow::Milk {
                sound: sound("minecraft:entity.goat.milk")?,
                ..cow::Milk::new(facts)
            },
            screaming_milk: sound("minecraft:entity.goat.screaming.milk")?,
            eat: [
                sound("minecraft:entity.goat.eat")?,
                sound("minecraft:entity.goat.screaming.eat")?,
            ],
        })
    }
}

fn flag(data: &FamilyData, key: &str) -> bool {
    data.get(key).and_then(Value::as_bool).unwrap_or(false)
}

pub fn screaming(data: &FamilyData) -> bool {
    flag(data, "screaming")
}

fn baby(t: &Turn) -> bool {
    age(t.data()) < 0
}

/// The sound of a goat that screams or does not.
fn voiced(data: &FamilyData, plain: &'static str, screams: &'static str) -> &'static str {
    if screaming(data) {
        screams
    } else {
        plain
    }
}

/// `ageBoundaryReached`: a baby's ram hurts half as much.
fn grown(t: &mut Turn) {
    let young = baby(t);
    t.mind.own.family = Some(Box::new(GoatOwn { young }));
    let damage = if young { 1.0 } else { 2.0 };
    spawn::set_base(&mut t.mob.body.mob, ATTACK, damage);
}

/// `GoatAi.initMemories`: its first jump's and ram's cooldowns.
fn cooldowns(t: &mut Turn) -> [(Mem, i64); 2] {
    let jump = sample(t, BETWEEN_JUMPS);
    let ram = sample(t, BETWEEN_RAMS);
    [
        (Mem::LongJumpCooldownTicks, jump),
        (Mem::RamCooldownTicks, ram),
    ]
}

fn between_rams(t: &Turn) -> (i32, i32) {
    if screaming(t.data()) {
        BETWEEN_RAMS_SCREAMER
    } else {
        BETWEEN_RAMS
    }
}

/// `UUID.hashCode`.
fn hash(uuid: &Uuid) -> i32 {
    let (a, b) = super::halves(uuid);
    let both = a ^ b;
    ((both >> 32) as i32) ^ (both as i32)
}

impl Species for Goat {
    const TYPE: &'static str = GOAT;
    const MODULE: &'static str = "Valimc.Entity.Animals.Goat";

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        Registered::default()
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        vec![
            (Atom::from_static("screaming"), Value::bool(false)),
            (Atom::from_static("left_horn"), Value::bool(true)),
            (Atom::from_static("right_horn"), Value::bool(true)),
        ]
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let field = |field, key, default| {
            (
                Atom::from_static(field),
                Value::bool(flag(data, key)),
                Value::bool(default),
            )
        };
        vec![
            field("goat_screaming", "screaming", false),
            field("goat_left_horn", "left_horn", true),
            field("goat_right_horn", "right_horn", true),
        ]
    }

    /// `getBreedOffspring`: the child's cooldowns (its brain's, `raised`),
    /// then whether it screams: as one of its parents does, or by chance.
    fn offspring(
        &self,
        _a: &Animal<Self>,
        t: &mut Turn,
        partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        let mut own: Vec<(Atom, Value)> = cooldowns(t)
            .into_iter()
            .map(|(m, n)| (Atom::from_static(m.name()), Value::Int(n)))
            .collect();
        let parent = if spawn::level_boolean(t) {
            screaming(t.data())
        } else {
            screaming(partner)
        };
        let screams = parent || spawn::level_double(t) < 0.02;
        own.push((Atom::from_static("screaming"), Value::bool(screams)));
        own
    }

    fn raised(&self, body: &mut Body, made: &[(Atom, Value)]) -> bool {
        let kept = made
            .iter()
            .filter_map(|(k, v)| {
                let m = Mem::of(k.as_str())?;
                let slot = (MemValue::Int(v.as_int()?), None);
                Some((Value::atom(m.name()), brain::slot_value(&slot, None)))
            })
            .collect();
        spawn::set_base(&mut body.mob, ATTACK, 1.0);
        body.mob.ai = Some(Mind {
            random: LegacyRandom::new(0),
            memories: Map::from_pairs(kept).map(Value::Map),
            state: None,
        });
        true
    }

    fn navigation(&self) -> NavSpec {
        NavSpec {
            can_float: true,
            ..NavSpec::default()
        }
    }

    fn spawn_part(&self, _a: &Animal<Self>, t: &mut Turn, _reason: &Atom) {
        for (m, n) in cooldowns(t) {
            t.remember(m, MemValue::Int(n));
        }
        let screams = spawn::level_double(t) < 0.02;
        t.mob.body.data.set("screaming", Value::bool(screams));
        grown(t);
        if !baby(t) && spawn::level_float(t) < f(0.1) {
            let horn = if spawn::level_boolean(t) {
                "left_horn"
            } else {
                "right_horn"
            };
            t.mob.body.data.set(horn, Value::bool(false));
        }
    }

    fn settle(&self, _a: &Animal<Self>, t: &mut Turn) {
        let was = t.mind.own.family::<GoatOwn>().is_some_and(|o| o.young);
        if was != baby(t) {
            grown(t);
        }
    }

    fn sound(&self, _a: &Animal<Self>, body: &Body, which: SoundKind) -> Option<SoundRef> {
        let name = match which {
            SoundKind::Hurt => "minecraft:entity.goat.screaming.hurt",
            SoundKind::Death => "minecraft:entity.goat.screaming.death",
        };
        screaming(&body.data).then(|| SoundRef::Name(name.to_owned()))
    }

    fn fall_damage(&self, amount: i64) -> i64 {
        amount - 10
    }

    /// A long jump's crouch.
    fn scale(&self, body: &Body) -> f32 {
        let state = body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
        if state.is_some_and(|s| s.pose == Some(long_jump::POSE)) {
            GoatJump::SCALE
        } else {
            1.0
        }
    }

    fn interact(&self, _a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let sound = if screaming(&i.mob.body.data) {
            self.screaming_milk
        } else {
            self.milk.sound
        };
        cow::Milk { sound, ..self.milk }.milk(i)
    }

    /// `playEatingSound`, twice: once fed as an animal, once by its own
    /// `mobInteract`. The pitch is the level's random's in vanilla.
    fn eat_sounds(&self, i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        let sound = self.eat[screaming(&i.mob.body.data) as usize];
        let mut random = *i.random();
        let bite = || InteractEvent::Sound {
            sound,
            source: "neutral",
            volume: 1.0,
            pitch: (random.float() * (1.2_f32 - 0.8) + 0.8) as f64,
        };
        Some(std::iter::repeat_with(bite).take(2).collect())
    }

    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

const STEP: &str = "minecraft:entity.goat.step";

// ## Its brain

impl BrainFamily for Goat {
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
        let [wander] = super::gates(uuid, [0x60A7]);
        let core = vec![
            bs::swim(0.8),
            animal::panic(2.0, CAUSES),
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            animal::count_down(Mem::TemptationCooldownTicks),
            animal::count_down(Mem::LongJumpCooldownTicks),
            animal::count_down(Mem::RamCooldownTicks),
        ];
        let idle = vec![
            (0, bs::look_sometimes(Pick::Player, 6.0, (30, 60))),
            (0, animal::make_love(1.0, 2)),
            (1, animal::follow_temptation(Speed::of(1.25), (2.5, 2.5))),
            (2, bs::baby_follow_adult(5, 16, Speed::of(1.25))),
            (
                3,
                b::run_one(
                    vec![
                        (bs::stroll(1.0, 10, 7, Test::Always), 2),
                        (bs::walk_to_look_target(Test::Always, Speed::of(1.0), 3), 2),
                        (b::do_nothing(30, 60), 1),
                    ],
                    wander,
                    Conds::NONE,
                ),
            ),
        ];
        let jump = vec![
            (0, long_jump::mid_jump(BETWEEN_JUMPS, STEP, GoatJump::SCALE)),
            (
                1,
                long_jump::to_random_pos(BETWEEN_JUMPS, 5, 5, 3.5714288, GoatJump),
            ),
        ];
        let ram = vec![(0, ram_target()), (1, prepare_ram())];
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::Players, 20),
                (Sensor::Items, 20),
                (Sensor::NearestAdult, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(TEMPTATIONS), 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::each(
                    Activity::Idle,
                    idle,
                    Conds::new(&[
                        (Mem::RamCooldownTicks, Present),
                        (Mem::LongJumpCooldownTicks, Present),
                    ]),
                    &[],
                ),
                Package::each(
                    Activity::LongJump,
                    jump,
                    Conds::new(&[
                        (Mem::TemptingPlayer, Absent),
                        (Mem::BreedTarget, Absent),
                        (Mem::WalkTarget, Absent),
                        (Mem::LongJumpCooldownTicks, Absent),
                    ]),
                    &[],
                ),
                Package::each(
                    Activity::Ram,
                    ram,
                    Conds::new(&[
                        (Mem::TemptingPlayer, Absent),
                        (Mem::BreedTarget, Absent),
                        (Mem::RamCooldownTicks, Absent),
                    ]),
                    &[],
                ),
            ],
            random,
            Some(&[
                Mem::IsPanicking,
                Mem::LongJumpCooldownTicks,
                Mem::RamCooldownTicks,
                Mem::TemptationCooldownTicks,
            ]),
            &[],
        )
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Ram, Activity::LongJump, Activity::Idle]);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        t.level.facts.sounds.id(voiced(
            t.data(),
            "minecraft:entity.goat.ambient",
            "minecraft:entity.goat.screaming.ambient",
        ))
    }

    fn scan(&self, t: &mut Turn, _tag: u32) {
        animal::temptations(t);
    }

    fn young(&self, t: &Turn) -> bool {
        baby(t)
    }
}

const TEMPTATIONS: u32 = 1;

#[derive(Clone, Debug, PartialEq)]
struct GoatJump;

impl Jumper for GoatJump {
    const SCALE: f32 = 0.7;

    fn sound(&self, t: &Turn) -> &'static str {
        voiced(
            t.data(),
            "minecraft:entity.goat.long_jump",
            "minecraft:entity.goat.screaming.long_jump",
        )
    }
}

// ## Ramming

/// `RAM_TARGET_CONDITIONS`: no goat, no armour stand while mobs may not
/// grief, within the world border.
fn rammable(level: &Level, eyes: &Eyes, e: Entity<'_, Extra>) -> bool {
    let stand = || level.facts.entities.id(ARMOR_STAND);
    let other = match e {
        Entity::Mob(m) => {
            m.type_id != eyes.type_id && (level.rules.mob_griefing || Some(m.type_id) != stand())
        }
        _ => true,
    };
    let b = e.bounding_box();
    other
        && level.border.is_none_or(|[min_x, min_z, max_x, max_z]| {
            b.min[0] >= min_x
                && b.min[2] >= min_z
                && b.max[0] - 1.0e-5 < max_x
                && b.max[2] - 1.0e-5 < max_z
        })
}

fn may_ram(t: &mut Turn, r: &Ref) -> bool {
    t.test(r, &Targeting::new(true).select(&rammable))
}

/// The charge (`RamTarget`).
#[derive(Clone, Debug, Default, PartialEq)]
struct RamTarget {
    /// Where it pushes what it rams.
    direction: [f64; 3],
}

fn ram_target() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[(Mem::RamCooldownTicks, Absent), (Mem::RamTarget, Present)]),
        200,
        200,
        RamTarget::default(),
    )
}

fn ram_place(t: &Turn) -> Option<[f64; 3]> {
    match t.memory(Mem::RamTarget) {
        Some(MemValue::Vec(p)) => Some(*p),
        _ => None,
    }
}

/// `finishRam`.
fn finish_ram(t: &mut Turn) {
    t.effect(Effect::Event(59));
    let between = between_rams(t);
    let n = sample(t, between);
    t.remember(Mem::RamCooldownTicks, MemValue::Int(n));
    t.forget(Mem::RamTarget);
}

fn impact(t: &mut Turn) {
    let name = voiced(
        t.data(),
        "minecraft:entity.goat.ram_impact",
        "minecraft:entity.goat.screaming.ram_impact",
    );
    t.sound(name, 1.0, 1.0);
}

/// The first player or mob its box meets that it may ram.
fn met(t: &mut Turn) -> Option<Ref> {
    let own = t.bbox();
    let players: Vec<Ref> = t
        .sensing
        .players
        .iter()
        .map(Entity::<Extra>::Player)
        .filter(|p| intersects(&p.bounding_box(), &own))
        .map(|p| p.reference())
        .collect();
    let mobs = t.mobs_in(Kinds::Any, &own);
    players
        .into_iter()
        .chain(mobs.into_iter().map(|m| m.reference))
        .find(|r| may_ram(t, r))
}

/// The knockback of its ram: its speed's (and its speed effects') by 2.5,
/// a baby's by 1.
fn force(t: &Turn) -> f64 {
    let level = |name| {
        let id = t.level.facts.effects.id(name)?;
        let effects = &t.mob.body.mob.living.effects;
        effects.amplifier(id as i32).map(|a| a as i32 + 1)
    };
    let boost = 0.25 * (level("speed").unwrap_or(0) - level("slowness").unwrap_or(0)) as f32;
    let speed = (t.speed() as f32 * 1.65).clamp(0.2, 3.0) + boost;
    speed as f64 * if baby(t) { 1.0 } else { 2.5 }
}

/// `hasRammedHornBreakingBlock`: such a block ahead of its motion, at its
/// feet or over it.
fn hits_horn_breaker(t: &Turn) -> bool {
    // Its motion as its `aiStep` leaves it.
    let still = |v: f64| if v.abs() < 0.003 { 0.0 } else { v };
    let [vx, _, vz] = t.velocity();
    let ahead = long_jump::normalize([still(vx), 0.0, still(vz)]);
    let [x, y, z] = fmath::block([t.x() + ahead[0], t.y(), t.z() + ahead[2]]);
    let facts = t.level.facts;
    [y, y + 1].into_iter().any(|y| {
        t.level
            .block([x, y, z])
            .and_then(|s| facts.blocks.block_id(s))
            .is_some_and(|id| facts.block_tag(id, "minecraft:snaps_goat_horn"))
    })
}

/// `dropHorn`: an adult loses one of its horns.
fn drop_horn(t: &mut Turn) -> bool {
    let (left, right) = (flag(t.data(), "left_horn"), flag(t.data(), "right_horn"));
    if baby(t) || !(left || right) {
        return false;
    }
    let horn = if !left || (right && !t.boolean()) {
        "right_horn"
    } else {
        "left_horn"
    };
    t.mob.body.data.set(horn, Value::bool(false));
    let mut between = |min: f32, max: f32| (t.random.float() * (max - min) + min) as f64;
    let velocity = [between(-0.2, 0.2), between(0.3, 0.7), between(-0.2, 0.2)];
    if let Some(stack) = horn_item(t) {
        let at = t.pos();
        t.effect(Effect::Throw(Value::Tuple(vec![
            stack,
            Value::vec3(at),
            Value::vec3(velocity),
            Value::Int(0),
        ])));
    }
    true
}

/// `createHorn`: the horn its uuid gives it.
fn horn_item(t: &Turn) -> Option<Value> {
    let facts = t.level.facts;
    let id = item(facts, "minecraft:goat_horn")?;
    let instruments = &facts.animal.goat_horns[screaming(t.data()) as usize];
    let pick = LegacyRandom::new(hash(&t.uuid) as i64).int(instruments.len() as i32);
    let mut stack = items::new_stack(id, 1, None);
    let name = instruments.get(pick as usize)?;
    // The item's own component is no change to it.
    if *name != facts.animal.goat_horn {
        let name = Value::Binary(name.as_bytes().to_vec());
        items::put_component(&mut stack, "minecraft:instrument", name);
    }
    Some(stack)
}

impl Timer for RamTarget {
    fn name(&self) -> &'static str {
        "RamTarget"
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.has(Mem::RamTarget)
    }

    fn start(&mut self, t: &mut Turn) {
        let Some(to) = ram_place(t) else { return };
        let [x, _, z] = t.block();
        self.direction = long_jump::normalize([x as f64 - to[0], 0.0, z as f64 - to[2]]);
        // The middle of the block it charges to, which is never the edge
        // itself: only a hit, a log or the time ends the charge.
        let target = Tracker::block(fmath::block(to));
        t.remember(Mem::WalkTarget, bs::walk(target, 3.0, 0));
    }

    fn tick(&mut self, t: &mut Turn) {
        if let Some(target) = met(t) {
            t.effect(Effect::Ram {
                target,
                amount: f(t.attribute(ATTACK)),
                power: force(t),
                direction: [self.direction[0], self.direction[2]],
                from: t.pos(),
            });
            finish_ram(t);
            impact(t);
        } else if hits_horn_breaker(t) {
            impact(t);
            if drop_horn(t) {
                t.sound("minecraft:entity.goat.horn_break", 1.0, 1.0);
            }
            finish_ram(t);
        } else {
            let walk = t.mem_walk().and_then(|w| bs::position(t, &w.target));
            let gone = match (walk, ram_place(t)) {
                (Some(a), Some(b)) => fmath::distance_sq(a, b) < 0.0625,
                _ => true,
            };
            if gone {
                finish_ram(t);
            }
        }
    }
}

/// A ram's target and where it is charged from (`RamCandidate`).
#[derive(Clone, Copy, Debug, PartialEq)]
struct Candidate {
    from: [i32; 3],
    to: [i32; 3],
    target: Ref,
}

/// Backing off for a charge (`PrepareRamNearestTarget`).
#[derive(Clone, Debug, Default, PartialEq)]
struct PrepareRam {
    ready: Option<i64>,
    candidate: Option<Candidate>,
}

fn prepare_ram() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::LookTarget, Known),
            (Mem::RamCooldownTicks, Absent),
            (Mem::NearestVisibleLivingEntities, Present),
            (Mem::RamTarget, Absent),
        ]),
        160,
        160,
        PrepareRam::default(),
    )
}

fn walkable(t: &Turn, pos: [i32; 3]) -> bool {
    random_pos::stable_destination(t, pos) && !random_pos::malus(t, pos)
}

/// `calculateRammingStartPosition`: along each of the four directions the
/// farthest block it can walk back from, the nearest it has a path to.
fn start_position(t: &mut Turn, to: [i32; 3]) -> Option<[i32; 3]> {
    if !walkable(t, to) {
        return None;
    }
    let (least, most) = RAM_DISTANCE;
    let mut places = Vec::new();
    for [dx, dz] in [[0, -1], [1, 0], [0, 1], [-1, 0]] {
        let at = |n: i32| [to[0] + dx * n, to[1], to[2] + dz * n];
        let far = (1..=most).take_while(|&n| walkable(t, at(n))).count() as i32;
        if far >= least {
            places.push(at(far));
        }
    }
    let own = t.block();
    places.sort_by_key(|p| {
        let d: [i64; 3] = std::array::from_fn(|a| (own[a] - p[a]) as i64);
        d[0] * d[0] + d[1] * d[1] + d[2] * d[2]
    });
    places
        .into_iter()
        .find(|&p| navigation::path_to(t, bottom_center(p), 0).is_some_and(|path| path.reached))
}

impl PrepareRam {
    fn choose(&mut self, t: &mut Turn, target: &Seen) {
        self.ready = None;
        let to = fmath::block(target.position);
        self.candidate = start_position(t, to).map(|from| Candidate {
            from,
            to,
            target: target.reference,
        });
    }
}

impl Timer for PrepareRam {
    fn name(&self) -> &'static str {
        "PrepareRamNearestTarget"
    }

    fn start(&mut self, t: &mut Turn) {
        let refs = match t.memory(Mem::NearestVisibleLivingEntities) {
            Some(MemValue::Visible(v)) => v.entities.clone(),
            _ => return,
        };
        let nearest = refs
            .iter()
            .find(|r| may_ram(t, r) && brain::sensors::visible_contains(t, r));
        if let Some(target) = nearest.and_then(|r| t.entity(Some(r))) {
            self.choose(t, &target);
        }
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        self.candidate
            .and_then(|c| t.entity(Some(&c.target)))
            .is_some_and(|e| e.alive)
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(c) = self.candidate else { return };
        let Some(target) = t.entity(Some(&c.target)) else {
            return;
        };
        t.remember(Mem::WalkTarget, bs::walk(Tracker::block(c.from), 1.25, 0));
        bs::look_at_entity(t, c.target);
        if fmath::block(target.position) != c.to {
            t.effect(Effect::Event(59));
            navigation::stop(t);
            self.choose(t, &target);
        } else if t.block() == c.from {
            t.effect(Effect::Event(58));
            let now = t.level.time;
            if now - *self.ready.get_or_insert(now) < PREPARE {
                return;
            }
            // `getEdgeOfBlock`: the target block's far edge.
            let edge =
                |a: usize| c.to[a] as f64 + 0.5 + 0.5 * (c.to[a] - c.from[a]).signum() as f64;
            let place = [edge(0), c.to[1] as f64, edge(2)];
            t.remember(Mem::RamTarget, MemValue::Vec(place));
            let name = voiced(
                t.data(),
                "minecraft:entity.goat.prepare_ram",
                "minecraft:entity.goat.screaming.prepare_ram",
            );
            let voice = if baby(t) { 1.5 } else { 1.0 };
            t.make_sound(name, voice);
            self.candidate = None;
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        if !t.has(Mem::RamTarget) {
            t.effect(Effect::Event(59));
            let (least, _) = between_rams(t);
            t.remember(Mem::RamCooldownTicks, MemValue::Int(least as i64));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_uuid_hashes_as_java_does() {
        // `UUID.fromString("00000000-0000-0001-0000-000000000002").hashCode()`.
        let mut uuid = [0; 16];
        uuid[7] = 1;
        uuid[15] = 2;
        assert_eq!(hash(&uuid), 3);
        uuid[3] = 0x80;
        assert_eq!(hash(&uuid), 0x83);
    }
}
