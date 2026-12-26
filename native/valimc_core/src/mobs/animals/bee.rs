//! A bee (vanilla's `Bee`, VMC-043j1). It flies between its hive and
//! flowers: over a flower it hovers until it has nectar, carries that home
//! and grows crops on the way. What hurts it (or its hive) makes it and the
//! bees around it angry; it stings once, which poisons, and dies of it
//! within a minute.
//!
//! Its data are what vanilla saves of it, and what the client sees (its
//! flags and the end of its anger). The rest is its mind's (`BeeOwn`): how
//! long until it looks for a flower or a hive again, the hives it gave up
//! on, how long ago it stung, whether it pollinates now. Its anger is the
//! mind's too, mirrored in its data (`anger`).
//!
//! A hive is a block entity of its owner; the level holds how many bees
//! each hive with bees has (`Level::hives`), and a bee enters one as an
//! effect (`Effect::EnterHive`).

use super::tamable::done;
use super::{Animal, Species, anger};
use crate::mobs::ai::control::{flying, look};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::neutral::{self, ResetUniversalAnger};
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    Breed, Float, FollowParent, HurtByTarget, ItemTest, MeleeAttack, NearestAttackableTarget,
    TargetKind, TargetTest, Tempt,
};
use crate::mobs::ai::mind::Anger;
use crate::mobs::ai::navigation::{self, NavKind};
use crate::mobs::ai::pois::{self, Occupancy, dist_sq};
use crate::mobs::ai::spawn::level_double;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::ai::{paths, random_pos};
use crate::mobs::combat::{self, Event, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Interaction, Outcome};
use crate::mobs::kinds::{KindMotion, NavSpec, Registered, Registration};
use crate::mobs::level::{Difficulty, Level, manhattan};
use crate::mobs::model::{Body, FamilyData, NativeMob, Rung, TravelKind};
use crate::mobs::term::{Atom, Map, NIL, Value};

type Cell = [i32; 3];

/// `PERSISTENT_ANGER_TIME`: 20 to 39 seconds.
const ANGER: (i64, i64) = (400, 780);
/// The bits of its flags.
const ROLL: i64 = 2;
const STUNG: i64 = 4;
const NECTAR: i64 = 8;
/// `TOO_FAR_DISTANCE`.
const TOO_FAR: i64 = 48;
/// How long it waits before it looks for another hive or flower.
const WAIT: i64 = 200;
/// `MAX_TRAVELLING_TICKS`.
const TRAVEL: i64 = 2400;
/// `MAX_CROPS_GROWABLE`.
const CROPS: i64 = 10;
/// `BeehiveBlockEntity.MAX_OCCUPANTS`.
pub const OCCUPANTS: u8 = 3;

pub struct Bee {
    type_id: u16,
    sting: u16,
    drown: u16,
    generic: u16,
    poison: i32,
    wither: i32,
    stings: i32,
    source: i32,
    /// The flowers that harm it: the wither rose and the open eyeblossom.
    wither_rose: i32,
    eyeblossom: i32,
}

/// What vanilla keeps of a bee without saving it.
#[derive(Clone, Debug, PartialEq)]
pub struct BeeOwn {
    /// `remainingCooldownBeforeLocatingNewHive` and `...NewFlower`.
    pub new_hive: i64,
    pub new_flower: i64,
    /// How long its two checks wait between them.
    pub validate_hive: i64,
    pub validate_flower: i64,
    since_sting: i64,
    under_water: i64,
    /// `isAngry` as its last tick left it.
    angry: bool,
    pollinating: bool,
    /// It struck this tick: a sting that takes ends its anger before it
    /// looks around.
    struck: bool,
    /// `blacklistedTargets`.
    given_up: Vec<Cell>,
}

impl BeeOwn {
    fn drawn(t: &mut Turn) -> BeeOwn {
        // As it is made; its own random's draws in vanilla, which nothing
        // else reads.
        let mut draw = |min: i64, max: i64| min + t.next_seed().rem_euclid(max - min + 1);
        BeeOwn::with_waits(draw(20, 60), draw(20, 40), draw(20, 40))
    }

    /// Fresh, with what it drew.
    pub fn with_waits(new_flower: i64, validate_hive: i64, validate_flower: i64) -> BeeOwn {
        BeeOwn {
            new_hive: 0,
            new_flower,
            validate_hive,
            validate_flower,
            since_sting: 0,
            under_water: 0,
            angry: false,
            pollinating: false,
            struck: false,
            given_up: Vec::new(),
        }
    }
}

impl BeeOwn {
    /// What the checks compare of it: its waits for a hive and a flower,
    /// how long ago it stung and since when it is under water, and the
    /// hives it gave up on.
    pub fn view(&self) -> ([i64; 4], &[Cell]) {
        let counts = [
            self.new_hive,
            self.new_flower,
            self.since_sting,
            self.under_water,
        ];
        (counts, &self.given_up)
    }
}

fn own<'a>(t: &'a mut Turn) -> &'a mut BeeOwn {
    if t.mind.own.family::<BeeOwn>().is_none() {
        let fresh = BeeOwn::drawn(t);
        t.mind.own.family = Some(Box::new(fresh));
    }
    t.mind.own.family_mut().expect("a bee's own")
}

fn kept<'a>(t: &'a Turn) -> Option<&'a BeeOwn> {
    t.mind.own.family()
}

fn pollinating(t: &Turn) -> bool {
    kept(t).is_some_and(|o| o.pollinating)
}

// ## Its data

fn flag(data: &FamilyData, key: &str) -> bool {
    data.get(key).is_some_and(Value::truthy)
}

fn int(data: &FamilyData, key: &str) -> i64 {
    data.get(key).and_then(Value::as_int).unwrap_or(0)
}

fn cell(data: &FamilyData, key: &str) -> Option<Cell> {
    let [x, y, z] = data.get(key)?.as_tuple_n::<3>()?;
    Some([x.as_int()? as i32, y.as_int()? as i32, z.as_int()? as i32])
}

fn put_cell(data: &mut FamilyData, key: &'static str, cell: Option<Cell>) {
    let value = cell.map_or(NIL, |c| Value::tuple(c.map(|n| Value::Int(i64::from(n)))));
    data.set(key, value);
}

fn put(t: &mut Turn, key: &'static str, n: i64) {
    t.mob.body.data.set(key, Value::Int(n));
}

fn hive(t: &Turn) -> Option<Cell> {
    cell(t.data(), "hive")
}

fn flower(t: &Turn) -> Option<Cell> {
    cell(t.data(), "flower")
}

fn stung(t: &Turn) -> bool {
    flag(t.data(), "stung")
}

/// `dropHive`.
fn drop_hive(t: &mut Turn) {
    put_cell(&mut t.mob.body.data, "hive", None);
    own(t).new_hive = WAIT;
}

/// `dropFlower`.
fn drop_flower(t: &mut Turn) {
    put_cell(&mut t.mob.body.data, "flower", None);
    let wait = 20 + i64::from(t.int(41));
    own(t).new_flower = wait;
}

// ## Hives and flowers

/// `closerThan`: between blocks.
fn closer(t: &Turn, to: Cell, distance: i64) -> bool {
    dist_sq(to, t.block()) < distance * distance
}

/// Whether a hive stands at `cell`; one out of sight still does.
fn beehive(level: &Level, cell: Cell) -> bool {
    level.block(cell).is_none_or(|state| {
        let id = level.facts.blocks.block_id(state);
        id.is_some_and(|id| level.facts.block_tag(id, "minecraft:beehives"))
    })
}

/// `getBeehiveBlockEntity`: its hive while it is near and stands.
fn valid_hive(t: &Turn) -> Option<Cell> {
    hive(t).filter(|&h| closer(t, h, TOO_FAR) && beehive(t.level, h))
}

/// `!isFull`.
fn space(level: &Level, cell: Cell) -> bool {
    level.hives.get(&cell).copied().unwrap_or(0) < OCCUPANTS
}

/// `isFireNearby`.
fn fire_near(level: &Level, [x, y, z]: Cell) -> bool {
    let fire = |cell| {
        level
            .block(cell)
            .is_some_and(|s| level.facts.blocks.is(s, "fire"))
    };
    (-1..=1).any(|dz| (-1..=1).any(|dy| (-1..=1).any(|dx| fire([x + dx, y + dy, z + dz]))))
}

/// `wantsToEnterHive`.
fn wants_in(t: &mut Turn) -> bool {
    if int(t.data(), "stay_out") > 0 || pollinating(t) || stung(t) || t.target().is_some() {
        return false;
    }
    let wants = flag(t.data(), "nectar")
        || int(t.data(), "since_pollination") > 3600
        || t.level.here(|a| &a.bees_stay, t.pos());
    wants && !valid_hive(t).is_some_and(|h| fire_near(t.level, h))
}

/// `attractsBees`.
pub fn attracts(facts: &MobFacts, state: u16) -> bool {
    let blocks = &facts.blocks;
    blocks
        .block_id(state)
        .is_some_and(|id| facts.block_tag(id, "minecraft:bee_attractive"))
        && blocks.property(state, "waterlogged") != Some("true")
        && (!blocks.is(state, "sunflower") || blocks.property(state, "half") == Some("upper"))
}

/// The state a bee over `state` grows it to.
pub fn grown(facts: &MobFacts, state: u16) -> Option<u16> {
    let blocks = &facts.blocks;
    let id = blocks.block_id(state)?;
    if !facts.block_tag(id, "minecraft:bee_growables") {
        return None;
    }
    let is = |name: &str| blocks.is(state, name);
    if is("cave_vines") || is("cave_vines_plant") {
        return (blocks.property(state, "berries") == Some("false"))
            .then(|| blocks.with_property(state, "berries", "true"))?;
    }
    // A pitcher plant's crop is tagged, but no `CropBlock`.
    if is("pitcher_crop") {
        return None;
    }
    let age: i32 = blocks.property(state, "age")?.parse().ok()?;
    if is("torchflower_crop") && age == 1 {
        return blocks.default_state("torchflower");
    }
    // None past its last age.
    blocks.with_property(state, "age", &(age + 1).to_string())
}

/// `pathfindRandomlyTowards`.
fn fly_towards(t: &mut Turn, to: Cell) {
    let own = t.block();
    let climb = match to[1] - own[1] {
        dy if dy > 2 => 4,
        dy if dy < -2 => -4,
        _ => 0,
    };
    let distance: i32 = (0..3).map(|i| (to[i] - own[i]).abs()).sum();
    let (across, up) = if distance < 15 {
        (distance / 2, distance / 2)
    } else {
        (6, 8)
    };
    let radians = f(std::f64::consts::PI / 10.0);
    let at = random_pos::air_towards(t, across, up, climb, paths::bottom_center(to), radians);
    if let Some(at) = at {
        t.mind.navigation.multiplier = 0.5;
        navigation::move_to(t, at, 1.0);
    }
}

// The end of a flight to a hive or flower.
fn arrive(t: &mut Turn) {
    navigation::stop(t);
    t.mind.navigation.multiplier = 1.0;
}

impl Bee {
    pub fn new(facts: &MobFacts) -> Result<Bee, String> {
        let damage = |name: &str| {
            facts
                .damage_types
                .id(name)
                .ok_or_else(|| format!("no damage {name}"))
        };
        let effect = |name: &str| {
            let id = facts.effects.id(name).map(|id| id as i32);
            id.ok_or_else(|| format!("no effect {name}"))
        };
        let item = |name: &str| super::item(facts, name).ok_or_else(|| format!("no {name}"));
        let type_id = facts.entities.id(Self::TYPE).ok_or("no bee")?;
        Ok(Bee {
            type_id,
            sting: damage("minecraft:sting")?,
            drown: damage("minecraft:drown")?,
            generic: damage("minecraft:generic")?,
            poison: effect("minecraft:poison")?,
            wither: effect("minecraft:wither")?,
            stings: facts
                .sounds
                .id("minecraft:entity.bee.sting")
                .ok_or("no sting sound")?,
            source: facts.combat.mob_sounds(type_id).source,
            wither_rose: item("minecraft:wither_rose")?,
            eyeblossom: item("minecraft:open_eyeblossom")?,
        })
    }

    // `hurtServer` of itself, through the one hurt path.
    fn hurt(&self, t: &mut Turn, source: u16, amount: f64) {
        let Some(ctx) = t.ctx else { return };
        let rules = ctx.rules;
        // `aiStep` has dropped the last of its speed by then, which a push would add to.
        t.mob.body.velocity = t.velocity().map(|v| if v.abs() < 0.003 { 0.0 } else { v });
        let (events, _) = t.attached(|mob| combat::hurt_mob(rules, mob, source, amount));
        t.effects.extend(events.into_iter().map(Effect::Living));
    }
}

impl Species for Bee {
    const TYPE: &'static str = "minecraft:bee";
    const MODULE: &'static str = "Valimc.Entity.Animals.Bee";

    fn goals(&self, a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        Registered {
            goals: vec![
                Registration::new(
                    0,
                    "BeeAttackGoal",
                    MOVE | LOOK,
                    Sting(MeleeAttack::new(f(1.4), true, false)),
                ),
                Registration::new(1, "BeeEnterHiveGoal", 0, EnterHive),
                Registration::new(2, "BreedGoal", MOVE | LOOK, Breed::new(1.0, None, None)),
                Registration::new(
                    3,
                    "TemptGoal",
                    MOVE | LOOK,
                    Tempt::new(1.25, ItemTest::Food(a.type_id), false, 2.5),
                ),
                Registration::new(3, "ValidateHiveGoal", 0, Validate::new(Checked::Hive)),
                Registration::new(3, "ValidateFlowerGoal", 0, Validate::new(Checked::Flower)),
                Registration::new(4, "BeePollinateGoal", MOVE, Pollinate::default()),
                Registration::new(5, "FollowParentGoal", 0, FollowParent::new(1.25)),
                Registration::new(5, "BeeLocateHiveGoal", 0, LocateHive),
                Registration::new(5, "BeeGoToHiveGoal", MOVE, GoToHive::default()),
                Registration::new(6, "BeeGoToKnownFlowerGoal", MOVE, GoToFlower::default()),
                Registration::new(7, "BeeGrowCropGoal", 0, GrowCrop),
                Registration::new(8, "BeeWanderGoal", MOVE, Wander),
                Registration::new(9, "FloatGoal", JUMP, Float::new()),
            ],
            targets: vec![
                Registration::new(
                    1,
                    "BeeHurtByOtherGoal",
                    TARGET,
                    HurtByOther(HurtByTarget::new(true, vec![self.type_id], Vec::new())),
                ),
                Registration::new(
                    2,
                    "BeeBecomeAngryTargetGoal",
                    TARGET,
                    BecomeAngry(NearestAttackableTarget::new(
                        TargetKind::Player,
                        None,
                        true,
                        TargetOptions {
                            selector: Some(TargetTest::AngryAt),
                            ..TargetOptions::default()
                        },
                    )),
                ),
                Registration::new(
                    3,
                    "ResetUniversalAngerTargetGoal",
                    0,
                    ResetUniversalAnger::alerting(ANGER),
                ),
            ],
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        [
            ("hive", NIL),
            ("flower", NIL),
            ("nectar", Value::bool(false)),
            ("stung", Value::bool(false)),
            ("rolling", Value::bool(false)),
            ("since_pollination", Value::Int(0)),
            ("stay_out", Value::Int(0)),
            ("crops", Value::Int(0)),
        ]
        .into_iter()
        .map(|(key, value)| (Atom::from_static(key), value))
        .chain(anger::defaults())
        .collect()
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let bit = |key: &str, bit: i64| if flag(data, key) { bit } else { 0 };
        let flags = bit("rolling", ROLL) | bit("stung", STUNG) | bit("nectar", NECTAR);
        vec![
            (
                Atom::from_static("bee_flags"),
                Value::Int(flags),
                Value::Int(0),
            ),
            (
                Atom::from_static("bee_anger_end_time"),
                data.get("anger_end").cloned().unwrap_or(Value::Int(-1)),
                Value::Int(-1),
            ),
        ]
    }

    fn offspring(
        &self,
        _a: &Animal<Self>,
        _t: &mut Turn,
        _partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        Vec::new()
    }

    // Its constructor's `FloatGoal` lets it float again after
    // `createNavigation` forbade it.
    fn navigation(&self) -> NavSpec {
        NavSpec {
            kind: NavKind::Fly,
            can_float: true,
            required_length: Some(48),
            ..NavSpec::default()
        }
    }

    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            travel: (TravelKind::Flyer, false),
            liquid_jump: Some(0.01),
            unpricked: true,
            ..KindMotion::default()
        }
    }

    fn move_control(&self, _a: &Animal<Self>, t: &mut Turn) {
        flying::hover(t, 20.0);
    }

    fn walk_value(&self, _a: &Animal<Self>, t: &mut Turn, pos: Cell) -> Option<f64> {
        Some(if t.level.air(pos) { 10.0 } else { 0.0 })
    }

    fn stable_destination(&self, _a: &Animal<Self>, t: &Turn, [x, y, z]: Cell) -> Option<bool> {
        Some(!t.level.air([x, y - 1, z]))
    }

    fn ambient_sound(&self, _a: &Animal<Self>, _t: &mut Turn) -> Option<Option<i32>> {
        Some(None)
    }

    /// `BeeLookControl`: an angry bee's head stays; its pitch stays where
    /// its pollinating put it.
    fn look_control(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        if !neutral::angry(t) || own(t).struck {
            let level = !pollinating(t);
            look::look(t, level);
        }
        true
    }

    fn navigates(&self, t: &Turn) -> bool {
        !pollinating(t)
    }

    fn blossoms_poison(&self) -> bool {
        true
    }

    fn strikes_with(&self) -> Option<u16> {
        Some(self.sting)
    }

    /// `doHurtTarget`: a whole amount, and poison if it takes. What the
    /// sting does to the bee waits for that too (`hit_taken`).
    fn hit(&self, _a: &Animal<Self>, t: &mut Turn, target: &Seen) {
        own(t).struck = true;
        let seconds = match t.level.difficulty {
            Difficulty::Normal => 10,
            Difficulty::Hard => 18,
            _ => 0,
        };
        let amount = t.attribute("minecraft:attack_damage") as i32;
        let mut extras = vec![
            (Value::atom("amount"), Value::Float(f64::from(amount))),
            (
                Value::atom("taken_actions"),
                Value::List(vec![Value::atom("sting")]),
            ),
        ];
        if seconds > 0 {
            let rung = Value::tuple([
                Value::Int(seconds * 20),
                Value::Int(0),
                Value::bool(false),
                Value::bool(true),
                Value::bool(true),
            ]);
            let poison = Value::Int(i64::from(self.poison));
            extras.push((Value::atom("effect"), Value::tuple([poison, rung])));
        }
        let extras = Map::from_pairs(extras).map_or(NIL, Value::Map);
        t.effect(Effect::AttackExtra(target.reference, extras));
    }

    fn hit_taken(&self, mob: &mut NativeMob, events: &mut Vec<Event>) {
        let body = &mut mob.body;
        body.data.set("stung", Value::bool(true));
        body.data.set("rolling", Value::bool(false));
        let calm = Anger {
            end: -1,
            target: None,
        };
        anger::put(&mut body.data, calm);
        if let Some(state) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
            state.hurt_by = None;
            state.target = None;
            state.own.anger = Some(calm);
            if let Some(own) = state.own.family_mut::<BeeOwn>() {
                own.angry = false;
                // The rest of the tick it stung in counts the first.
                own.since_sting = 1;
            }
        }
        events.push(Event::Sound {
            sound: SoundRef::Id(self.stings),
            source: self.source,
            volume: 1.0,
            pitch: 1.0,
        });
    }

    /// `hurtServer`: whatever hurts it ends its pollinating.
    fn struck(&self, body: &mut Body) {
        let state = body.mob.ai.as_mut().and_then(|m| m.state.as_mut());
        if let Some(own) = state.and_then(|s| s.own.family_mut::<BeeOwn>()) {
            own.pollinating = false;
        }
    }

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        own(t).struck = false;
        anger::restore(t);
    }

    fn server_ai_step(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        let wet = t.in_water();
        let o = own(t);
        o.under_water = if wet { o.under_water + 1 } else { 0 };
        if o.under_water > 20 {
            self.hurt(t, self.drown, 1.0);
        }
        if stung(t) {
            let o = own(t);
            o.since_sting += 1;
            let since = o.since_sting;
            if since % 5 == 0 && t.int((1200 - since).clamp(1, 1200) as i32) == 0 {
                let health = t.mob.body.mob.living.health.value;
                self.hurt(t, self.generic, health);
            }
        }
        if !flag(t.data(), "nectar") {
            let since = int(t.data(), "since_pollination");
            put(t, "since_pollination", since + 1);
        }
        neutral::update(t, false, ANGER);
        true
    }

    /// `Bee.aiStep` after its super.
    fn settle(&self, _a: &Animal<Self>, t: &mut Turn) {
        let stay = int(t.data(), "stay_out");
        if stay > 0 {
            put(t, "stay_out", stay - 1);
        }
        let angry = neutral::angry(t);
        let o = own(t);
        o.new_hive = (o.new_hive - 1).max(0);
        o.new_flower = (o.new_flower - 1).max(0);
        o.angry = angry;
        let target = t.target().map(|e| e.position);
        let rolling = angry && !stung(t) && target.is_some_and(|at| t.distance_sq(at) < 4.0);
        t.mob.body.data.set("rolling", Value::bool(rolling));
        if t.mind.tick % 20 == 0 && valid_hive(t).is_none() {
            put_cell(&mut t.mob.body.data, "hive", None);
        }
        anger::mirror(t);
    }

    /// `Bee.tick` after its super: the draws of the nectar it drips.
    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        let drips = flag(t.data(), "nectar") && int(t.data(), "crops") < CROPS;
        if !drips || t.float() >= f(0.05) {
            return;
        }
        let mut i = 0;
        while i < t.int(2) + 1 {
            level_double(t);
            level_double(t);
            i += 1;
        }
    }

    /// `mobInteract`: a flower that harms it, else what any animal does.
    fn interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let facts = i.rules.facts;
        let Some(item) = i.request.item_id() else {
            return Outcome::Pass;
        };
        if !facts.animal.food(a.type_id, Some(item)) {
            return Outcome::Pass;
        }
        let (effect, ticks) = if item == self.wither_rose {
            (self.wither, 40)
        } else if item == self.eyeblossom {
            (self.poison, 25)
        } else {
            return Outcome::Pass;
        };
        let rung = Rung {
            ticks,
            amplifier: 0,
            ambient: false,
            particles: true,
            icon: true,
        };
        let hand = a.fed(facts, item, i.request.infinite);
        let mob = &mut i.mob.body.mob;
        crate::mobs::living::mob::add_effect(facts, a.type_id, mob, effect, rung);
        done(hand, Vec::new())
    }
}

// ## Goals

/// `BeeAttackGoal`: while angry, until it stung.
#[derive(Clone, Debug, PartialEq)]
struct Sting(MeleeAttack);

fn stings(t: &Turn) -> bool {
    neutral::angry(t) && !stung(t)
}

impl Goal for Sting {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t) && stings(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.0.can_continue(t) && stings(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        self.0.tick(t);
    }

    fn every_tick(&self) -> bool {
        self.0.every_tick()
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.Sting"
    }
}

/// `BeeHurtByOtherGoal`: kept while angry; it turns the bees around it on
/// what hurt it only if it sees it.
#[derive(Clone, Debug, PartialEq)]
struct HurtByOther(HurtByTarget);

impl Goal for HurtByOther {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        neutral::angry(t) && self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        let by = t.mind.hurt_by.map(|(by, _)| by);
        self.0.alert = by.is_some_and(|by| t.sees(&by));
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.HurtByOther"
    }
}

/// `BeeBecomeAngryTargetGoal`: a player it is angry at.
#[derive(Clone, Debug, PartialEq)]
struct BecomeAngry(NearestAttackableTarget);

impl Goal for BecomeAngry {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        stings(t) && self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        if stings(t) && t.target().is_some() {
            return self.0.can_continue(t);
        }
        self.0.fields.target = None;
        false
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.BecomeAngry"
    }
}

/// `BeeEnterHiveGoal`: into its hive once it is there.
#[derive(Clone, Debug, PartialEq)]
struct EnterHive;

impl EnterHive {
    fn usable(t: &mut Turn) -> bool {
        let Some(at) = hive(t) else { return false };
        if !wants_in(t) || t.distance_sq(at.map(|n| f64::from(n) + 0.5)) >= 4.0 {
            return false;
        }
        match valid_hive(t) {
            Some(hive) if space(t.level, hive) => true,
            Some(_) => {
                put_cell(&mut t.mob.body.data, "hive", None);
                false
            }
            None => false,
        }
    }
}

impl Goal for EnterHive {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        EnterHive::usable(t) && !neutral::angry(t)
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        false
    }

    fn start(&mut self, t: &mut Turn) {
        // Another bee of this tick may have taken the last place.
        if let Some(hive) = valid_hive(t).filter(|&h| space(t.level, h)) {
            *t.level.hives.entry(hive).or_insert(0) += 1;
            t.effect(Effect::EnterHive(hive));
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.EnterHive"
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Checked {
    Hive,
    Flower,
}

/// `ValidateHiveGoal` and `ValidateFlowerGoal`: now and then it learns that
/// its hive or flower is gone.
#[derive(Clone, Debug, PartialEq)]
struct Validate {
    what: Checked,
    last: i64,
}

impl Validate {
    fn new(what: Checked) -> Validate {
        Validate { what, last: -1 }
    }
}

impl Goal for Validate {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let wait = match self.what {
            Checked::Hive => own(t).validate_hive,
            Checked::Flower => own(t).validate_flower,
        };
        t.level.time > self.last + wait && !neutral::angry(t)
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        false
    }

    fn start(&mut self, t: &mut Turn) {
        match self.what {
            Checked::Hive => {
                let gone = hive(t).is_some_and(|h| t.level.block(h).is_some());
                if gone && valid_hive(t).is_none() {
                    drop_hive(t);
                }
            }
            Checked::Flower => {
                let state = flower(t).and_then(|at| t.level.block(at));
                if state.is_some_and(|s| !attracts(t.level.facts, s)) {
                    drop_flower(t);
                }
            }
        }
        self.last = t.level.time;
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.Validate"
    }
}

/// `BeeLocateHiveGoal`: the nearest hive with room, of those it did not
/// give up on; when it gave up on all, the nearest.
#[derive(Clone, Debug, PartialEq)]
struct LocateHive;

impl Goal for LocateHive {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        own(t).new_hive == 0 && hive(t).is_none() && wants_in(t) && !neutral::angry(t)
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        false
    }

    fn start(&mut self, t: &mut Turn) {
        own(t).new_hive = WAIT;
        let types = t.level.facts.village.poi_types.iter();
        let homes: Vec<&str> = types
            .filter(|(_, poi)| poi.tags.iter().any(|tag| tag == "minecraft:bee_home"))
            .map(|(name, _)| name.as_str())
            .collect();
        let mut near = pois::closest_first(t.level, &homes, t.block(), 20, Occupancy::Any);
        near.retain(|(_, at)| space(t.level, *at));
        let given_up = &mut own(t).given_up;
        let found = near.iter().find(|(_, at)| !given_up.contains(at));
        let found = found.or_else(|| {
            let nearest = near.first()?;
            given_up.clear();
            Some(nearest)
        });
        if let Some(&(_, at)) = found {
            put_cell(&mut t.mob.body.data, "hive", Some(at));
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.LocateHive"
    }
}

/// `BeeGoToHiveGoal`: home, first roughly, from 16 blocks on straight. It
/// gives up on a hive it finds no way into or does not reach in two
/// minutes.
#[derive(Clone, Debug, Default, PartialEq)]
struct GoToHive {
    travelled: i64,
    stuck: i64,
    last: Option<Vec<Cell>>,
}

impl GoToHive {
    fn usable(t: &mut Turn) -> bool {
        let Some(at) = hive(t) else { return false };
        closer(t, at, TOO_FAR)
            && t.mob.body.mob.home.is_none()
            && wants_in(t)
            && !GoToHive::reached(t, at)
            && beehive(t.level, at)
    }

    fn reached(t: &Turn, at: Cell) -> bool {
        closer(t, at, 2)
            || navigation::path(t).is_some_and(|p| p.target == at && p.reached && p.done())
    }

    fn give_up(t: &mut Turn, at: Cell) {
        let given_up = &mut own(t).given_up;
        given_up.push(at);
        if given_up.len() > 3 {
            given_up.remove(0);
        }
        drop_hive(t);
    }

    // `pathfindDirectlyTowards`.
    fn straight(&mut self, t: &mut Turn, at: Cell) {
        let reach = if closer(t, at, 3) { 1 } else { 2 };
        t.mind.navigation.multiplier = 10.0;
        let path = navigation::path_to(t, at.map(f64::from), reach);
        navigation::follow(t, path, 1.0);
        let path = navigation::path(t).filter(|p| p.reached);
        let Some(nodes) = path.map(|p| p.nodes.clone()) else {
            GoToHive::give_up(t, at);
            return;
        };
        if self.last.as_ref() == Some(&nodes) {
            self.stuck += 1;
            if self.stuck > 60 {
                drop_hive(t);
                self.stuck = 0;
            }
        } else {
            self.last = Some(nodes);
        }
    }
}

impl Goal for GoToHive {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        GoToHive::usable(t) && !neutral::angry(t)
    }

    fn start(&mut self, _t: &mut Turn) {
        self.travelled = 0;
        self.stuck = 0;
    }

    fn stop(&mut self, t: &mut Turn) {
        self.travelled = 0;
        self.stuck = 0;
        arrive(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(at) = hive(t) else { return };
        self.travelled += 1;
        if self.travelled > self.adjusted(TRAVEL) {
            GoToHive::give_up(t, at);
        } else if navigation::done(t) {
            if closer(t, at, 16) {
                self.straight(t, at);
            } else if closer(t, at, TOO_FAR) {
                fly_towards(t, at);
            } else {
                drop_hive(t);
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.GoToHive"
    }
}

/// `BeeGoToKnownFlowerGoal`: half a minute without nectar, back to the
/// flower it knows.
#[derive(Clone, Debug, Default, PartialEq)]
struct GoToFlower {
    travelled: i64,
}

impl Goal for GoToFlower {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        flower(t).is_some_and(|at| {
            t.mob.body.mob.home.is_none()
                && int(t.data(), "since_pollination") > 600
                && !closer(t, at, 2)
        }) && !neutral::angry(t)
    }

    fn start(&mut self, _t: &mut Turn) {
        self.travelled = 0;
    }

    fn stop(&mut self, t: &mut Turn) {
        self.travelled = 0;
        arrive(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(at) = flower(t) else { return };
        self.travelled += 1;
        if self.travelled > self.adjusted(TRAVEL) {
            drop_flower(t);
        } else if navigation::done(t) {
            if closer(t, at, TOO_FAR) {
                fly_towards(t, at);
            } else {
                drop_flower(t);
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.GoToFlower"
    }
}

/// `BeePollinateGoal`: a flower near it, over which it hovers and wobbles
/// for more than 20 seconds; then it has nectar.
#[derive(Clone, Debug, Default, PartialEq)]
struct Pollinate {
    ticks: i64,
    successful: i64,
    sounded: i64,
    hover: Option<[f64; 3]>,
    /// The flowers it found no way to, until when.
    unreachable: Vec<(Cell, i64)>,
}

impl Pollinate {
    fn long_enough(&self) -> bool {
        self.successful > 400
    }

    fn find(&mut self, t: &mut Turn) -> Option<Cell> {
        let time = t.level.time;
        let mut unreachable = Vec::new();
        let mut found = None;
        for at in manhattan(t.block(), 5, 5, 5) {
            if !t
                .level
                .block(at)
                .is_some_and(|s| attracts(t.level.facts, s))
            {
                continue;
            }
            let known = self.unreachable.iter().find(|(c, _)| *c == at);
            if let Some(&(_, until)) = known.filter(|(_, until)| time < *until) {
                unreachable.push((at, until));
                continue;
            }
            let path = navigation::path_to(t, at.map(f64::from), 1);
            if path.is_some_and(|p| p.reached) {
                found = Some(at);
                break;
            }
            unreachable.push((at, time + 600));
        }
        self.unreachable = unreachable;
        found
    }

    fn usable(&mut self, t: &mut Turn) -> bool {
        if own(t).new_flower > 0 || flag(t.data(), "nectar") || t.level.raining {
            return false;
        }
        let Some(at) = self.find(t) else {
            let wait = 20 + i64::from(t.int(41));
            own(t).new_flower = wait;
            return false;
        };
        put_cell(&mut t.mob.body.data, "flower", Some(at));
        navigation::move_to(t, at.map(|n| f64::from(n) + 0.5), f(1.2));
        true
    }

    fn continues(&self, t: &mut Turn) -> bool {
        pollinating(t)
            && flower(t).is_some()
            && !t.level.raining
            && (!self.long_enough() || t.float() < f(0.2))
    }
}

fn wobble(t: &mut Turn) -> f64 {
    f(f(f(t.float() * 2.0) - 1.0) * f(0.33333334))
}

impl Goal for Pollinate {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.usable(t) && !neutral::angry(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.continues(t) && !neutral::angry(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.successful = 0;
        self.ticks = 0;
        self.sounded = 0;
        own(t).pollinating = true;
        put(t, "since_pollination", 0);
    }

    fn stop(&mut self, t: &mut Turn) {
        if self.long_enough() {
            t.mob.body.data.set("nectar", Value::bool(true));
            put(t, "since_pollination", 0);
        }
        navigation::stop(t);
        let o = own(t);
        o.pollinating = false;
        o.new_flower = WAIT;
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(at) = flower(t) else { return };
        self.ticks += 1;
        if self.ticks > 600 {
            drop_flower(t);
            let o = own(t);
            o.pollinating = false;
            o.new_flower = WAIT;
            return;
        }
        let [x, y, z] = paths::bottom_center(at);
        let over = [x, y + f(0.6), z];
        let speed = f(0.35);
        if t.distance_sq(over).sqrt() > 1.0 {
            self.hover = Some(over);
            t.move_to(over, speed);
            return;
        }
        let mut hover = *self.hover.get_or_insert(over);
        let mut moves = true;
        if t.distance_sq(hover).sqrt() <= 0.1 {
            if t.int(25) == 0 {
                let (dx, dz) = (wobble(t), wobble(t));
                hover = [over[0] + dx, over[1], over[2] + dz];
                self.hover = Some(hover);
                navigation::stop(t);
            } else {
                moves = false;
            }
            t.look_at_point(over);
        }
        if moves {
            t.move_to(hover, speed);
        }
        self.successful += 1;
        if t.float() < f(0.05) && self.successful > self.sounded + 60 {
            self.sounded = self.successful;
            t.play("minecraft:entity.bee.pollinate", 1.0, 1.0);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.Pollinate"
    }
}

/// `BeeGrowCropGoal`: the nectar it carries home drips on the crops it
/// flies over, and grows up to ten of them.
#[derive(Clone, Debug, PartialEq)]
struct GrowCrop;

impl Goal for GrowCrop {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        int(t.data(), "crops") < CROPS
            && t.float() >= f(0.3)
            && flag(t.data(), "nectar")
            && valid_hive(t).is_some()
            && !neutral::angry(t)
    }

    fn tick(&mut self, t: &mut Turn) {
        if t.int(self.adjusted(30) as i32) != 0 {
            return;
        }
        let [x, y, z] = t.block();
        for cell in [[x, y - 1, z], [x, y - 2, z]] {
            let Some(from) = t.level.block(cell) else {
                continue;
            };
            let Some(to) = grown(t.level.facts, from) else {
                continue;
            };
            t.effect(Effect::LevelEvent {
                cell,
                kind: 2011,
                data: 15,
            });
            t.effect(Effect::Grow { cell, from, to });
            let crops = int(t.data(), "crops");
            put(t, "crops", crops + 1);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.GrowCrop"
    }
}

/// `BeeWanderGoal`: about, never too far from its hive.
#[derive(Clone, Debug, PartialEq)]
struct Wander;

impl Goal for Wander {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        navigation::done(t) && t.int(10) == 0
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        !navigation::done(t)
    }

    fn start(&mut self, t: &mut Turn) {
        // A bee with a hive turns back 24 blocks from it.
        let ahead = match valid_hive(t).filter(|&h| !closer(t, h, 24)) {
            Some(hive) => {
                let to = hive.map(|n| f64::from(n) + 0.5);
                let d = [to[0] - t.x(), to[1] - t.y(), to[2] - t.z()];
                let length = (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).sqrt();
                [d[0] / length, d[2] / length]
            }
            None => {
                let view = fmath::view_vector(t.pitch(), t.head());
                [view[0], view[2]]
            }
        };
        let place = random_pos::hover(t, 8, 7, ahead, [1, 3])
            .or_else(|| random_pos::air_and_water(t, 8, 4, -2, ahead));
        if let Some(place) = place {
            let path = navigation::path_to(t, place, 1);
            navigation::follow(t, path, 1.0);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Bee.Wander"
    }
}
