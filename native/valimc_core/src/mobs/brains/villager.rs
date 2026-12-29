//! Villagers (`Valimc.AI.Mobs.Villager`, `Valimc.Entity.Villager` and
//! `Valimc.AI.Brains.Villager`, vanilla's `Villager` and
//! `VillagerGoalPackages`): no goals, a brain with the core, idle, work,
//! meet, rest, panic and (a baby's) play activities at vanilla's priorities,
//! the daily schedule choosing among them; a navigation that opens doors,
//! floats and paths 48 blocks.
//!
//! - **Core**: swimming, doors, the look and walk sinks, panic at a hostile
//!   or when hurt (asking for a golem every 100 ticks), waking at day,
//!   keeping its job site and potential job site valid, the job site
//!   competition, claiming a job site (a potential one first), walking to
//!   it, yielding it to a villager whose trade holds it, claiming a bed and
//!   the meeting point, taking the profession of its job site and losing it
//!   with it (its brain made again).
//! - **Work**: working at its job site (its work sound), strolling around it
//!   and back to it; **meet**: strolling around the bell, socializing,
//!   trading with another villager (gossip, which may summon a golem);
//!   **rest**: to its bed and asleep in it (the bed occupied), or toward a
//!   bed, a roofed walk or a village; **idle**, **play** and **panic** as
//!   vanilla's, with looks and walks shuffled by their own randoms.
//!
//! - **Trading** (VMC-044b2): it follows and looks at its trading player
//!   and holds up the results of the offers whose costs a player near it
//!   holds; its owner applies the trades (`village::merchant`).
//!
//! - **Hiding** (VMC-044e5): a bell heard with no raid at the villager
//!   makes it hide (`ReactToBell`): to a home within 3 blocks, else a random
//!   one within 32, else its own, where it stays 15 seconds (or 300 ticks
//!   from the ring), then back to its schedule.
//!
//! - **Raids** (VMC-044e6): `SetRaidStatus` and `ResetRaidStatus` move it
//!   between its schedule, `pre_raid` (ringing the bell, to the meeting
//!   point) and `raid` (to open sky, hiding, and after a victory
//!   `CelebrateVillagersSurvivedRaid`: its sound and firework rockets); in
//!   an active raid it shows event 42 now and then. `GiveGiftToHero` throws
//!   its gift table's items to a player with Hero of the Village.
//!
//! - **Farming** (VMC-043n2): a farmer harvests, sows, spreads bone meal and
//!   works its composter (`village::farming`).
//!
//! - **Tag** (VMC-043n2): babies chase one another
//!   (`PlayTagWithOtherKids`), and one that is chased runs off within the
//!   village.
//!
//! A villager's POI memories and when it last slept, woke and worked are
//! saved with it; other villagers and golems read its job site, gossip,
//! golem sighting and last sleep, and children whom it chases.

use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer, Trigger};
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::poi::{self, Types};
use crate::mobs::ai::brain::{
    self as brain, Activity, Brain, BrainFamily, Cond, Conds, Global, Mem, MemValue, Package,
    Remember, Sensor, Tracker, mob_ref,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::pois::{self, Occupancy};
use crate::mobs::ai::turn::{Kinds, Seen, Turn};
use crate::mobs::ai::{Extra, navigation, random_pos, think};
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, NavSpec, Registered};
use crate::mobs::level::FluidKind;
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::monsters::{entity, fields, int, value};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{self, Entity, Ref, Uuid};
use crate::mobs::term::{Atom, Map, NIL, Value};
use crate::mobs::village::gossip::{GossipType, Gossips};
use crate::mobs::village::{farming, food, merchant};
use crate::physics::Aabb;
use std::any::Any;

pub const VILLAGER: &str = "minecraft:villager";
const SPEED: f64 = 0.5;
const NONE: &str = "minecraft:none";
const NITWIT: &str = "minecraft:nitwit";
const BED_HEIGHT: f64 = 0.5625;

// Its tests, picks and sensors (tags).
/// `AgeableMob::canBreed` of itself or a villager it sees (VMC-044c2).
const CAN_BREED: u32 = 20;
const CREATURE: u32 = 10;
const WATER_CREATURE: u32 = 11;
const AXOLOTLS: u32 = 12;
const UNDERGROUND_WATER_CREATURE: u32 = 13;
const WATER_AMBIENT: u32 = 14;
const MONSTER: u32 = 15;
const NEAREST_BED: u32 = 1;
const HOSTILES: u32 = 2;
const BABIES: u32 = 3;
const SECONDARY_POIS: u32 = 4;
const GOLEMS: u32 = 5;

/// The memories a villager's record saves (`MemoryModuleType.canSerialize`).
const SAVED: &[Mem] = &[
    Mem::Home,
    Mem::JobSite,
    Mem::PotentialJobSite,
    Mem::MeetingPoint,
    Mem::LastSlept,
    Mem::LastWoken,
    Mem::LastWorkedAtPoi,
    Mem::GolemDetectedRecently,
];

/// The memories other villagers and golems read of it.
const SHARED: &[Mem] = &[
    Mem::InteractionTarget,
    Mem::JobSite,
    Mem::PotentialJobSite,
    Mem::LastGossip,
    Mem::GolemDetectedRecently,
    Mem::LastSlept,
];

/// The hostiles a villager panics at and how near (`VillagerHostilesSensor`).
const HOSTILE_DISTANCES: &[(&str, f64)] = &[
    ("minecraft:drowned", 8.0),
    ("minecraft:evoker", 12.0),
    ("minecraft:frostbite", 8.0),
    ("minecraft:husk", 8.0),
    ("minecraft:illusioner", 12.0),
    ("minecraft:pillager", 15.0),
    ("minecraft:ravager", 12.0),
    ("minecraft:vex", 8.0),
    ("minecraft:vindicator", 10.0),
    ("minecraft:zoglin", 10.0),
    ("minecraft:zombie", 8.0),
    ("minecraft:zombie_villager", 8.0),
];

/// Where a golem stands, as `SpawnUtil.Strategy.LEGACY_IRON_GOLEM` and
/// `NaturalSpawner.isValidEmptySpawnBlock` judge it.
struct GolemBlocks {
    refuse: Vec<u16>,
    stained: Vec<u16>,
    powder_snow: Option<u16>,
    no_spawn: Vec<i32>,
    dangerous: Vec<u16>,
    campfires: Vec<u16>,
    lava_cauldron: Option<u16>,
}

/// The villager family.
pub struct Villager {
    types: [&'static str; 1],
    /// Villager type and profession protocol ids (`villager_data`).
    type_ids: crate::physics::cells::CellMap<String, i32>,
    profession_ids: Vec<(String, i32)>,
    villager: u16,
    cat: u16,
    iron_golem: u16,
    hostiles: Vec<(u16, f64)>,
    golem: GolemBlocks,
}

impl Villager {
    pub fn new(facts: &MobFacts) -> Result<Villager, String> {
        let block = |name: &str| facts.blocks.id(name);
        let blocks = |names: &[&str]| names.iter().filter_map(|n| block(n)).collect::<Vec<u16>>();
        let classes = |names: &[&str]| {
            (0..facts.blocks.blocks.len() as u16)
                .filter(|&id| {
                    facts
                        .blocks
                        .block(id)
                        .is_some_and(|b| names.contains(&b.class.as_str()))
                })
                .collect::<Vec<u16>>()
        };
        let tag = |t: &str| {
            facts
                .tags
                .get("minecraft:block", t)
                .map(<[i32]>::to_vec)
                .unwrap_or_default()
        };
        // `EntityType.isBlockDangerous` of an iron golem.
        let immune = tag("minecraft:default_immune_to");
        let harms = |block: &u16| !immune.contains(&(*block as i32));
        let fire = tag("minecraft:fire").into_iter().map(|b| b as u16);
        let hurting = blocks(&[
            "wither_rose",
            "sweet_berry_bush",
            "cactus",
            "powder_snow",
            "lava",
            "magma_block",
        ]);
        let mut campfires = blocks(&["campfire", "soul_campfire"]);
        campfires.retain(harms);
        Ok(Villager {
            types: [VILLAGER],
            type_ids: facts.village.types.clone(),
            profession_ids: facts
                .village
                .professions
                .iter()
                .map(|p| (p.name.clone(), p.id))
                .collect(),
            villager: entity(facts, VILLAGER)?,
            cat: entity(facts, "minecraft:cat")?,
            iron_golem: entity(facts, "minecraft:iron_golem")?,
            hostiles: HOSTILE_DISTANCES
                .iter()
                .filter_map(|&(name, d)| facts.entities.id(name).map(|id| (id, d)))
                .collect(),
            golem: GolemBlocks {
                refuse: blocks(&[
                    "cobweb",
                    "cactus",
                    "glass_pane",
                    "conduit",
                    "ice",
                    "tnt",
                    "glowstone",
                    "beacon",
                    "sea_lantern",
                    "frosted_ice",
                    "brittle_ice",
                    "tinted_glass",
                    "glass",
                ]),
                stained: classes(&["StainedGlassPaneBlock", "StainedGlassBlock"]),
                powder_snow: block("powder_snow"),
                no_spawn: tag("minecraft:prevent_mob_spawning_inside"),
                dangerous: hurting.into_iter().chain(fire).filter(harms).collect(),
                campfires,
                lava_cauldron: block("lava_cauldron").filter(harms),
            },
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[
            ("villager_type", Value::Binary(b"minecraft:plains".to_vec())),
            ("profession", Value::Binary(NONE.as_bytes().to_vec())),
            ("level", Value::Int(1)),
            ("finalized", Value::bool(false)),
            ("unhappy", Value::Int(0)),
            ("age", Value::Int(0)),
            ("xp", Value::Int(0)),
            ("sleeping", NIL),
            // `MerchantOffers`, made when first asked (VMC-044b1), and its
            // trading player and last one (VMC-044b2, never restored).
            ("offers", NIL),
            ("trading", NIL),
            ("last_traded", NIL),
            // Its restocks (VMC-044b3): when it last restocked, how often
            // today, the day it last checked and its trading player's Hero
            // of the Village (the last two never restored).
            ("last_restock", Value::Int(0)),
            ("restocks_today", Value::Int(0)),
            ("restock_day", Value::Int(0)),
            ("trading_hero", NIL),
            // Its gossip and when it last decayed (VMC-044c1).
            ("gossips", NIL),
            ("last_gossip_decay", Value::Int(0)),
            // Its inventory and food level (VMC-044c2).
            ("inventory", food::empty()),
            ("food_level", Value::Int(0)),
            // The bed its parents' breeding gave a baby, its home once it
            // first thinks.
            ("home_bed", NIL),
        ])
    }
}

// ## Its data

fn string(data: &FamilyData, key: &str) -> String {
    data.get(key)
        .and_then(Value::as_binary)
        .and_then(|b| std::str::from_utf8(b).ok())
        .unwrap_or("")
        .to_owned()
}

fn profession(data: &FamilyData) -> String {
    string(data, "profession")
}

/// The villager type of the biome it stands in (`VillagerType.byBiome`).
fn biome_type(t: &mut Turn) -> String {
    let biome = t.level.biome_name(t.block()).to_string();
    t.level.facts.village.type_of_biome(&biome).to_string()
}

fn baby(data: &FamilyData) -> bool {
    int(data, "age") < 0
}

/// The bed it lies in.
fn sleeping(data: &FamilyData) -> Option<[i32; 3]> {
    data.get("sleeping")
        .and_then(Value::as_ivec3)
        .map(|p| p.map(|v| v as i32))
}

/// `setVillagerData` with another profession: its offers go.
fn set_profession(t: &mut Turn, profession: String) {
    let data = &mut t.mob.body.data;
    data.set("profession", Value::Binary(profession.into_bytes()));
    data.set("offers", NIL);
}

fn villager<'w>(t: &Turn<'_, 'w>) -> Option<&'w Villager> {
    t.family()?.as_any().downcast_ref::<Villager>()
}

/// A change of another villager's memories.
fn remote(t: &mut Turn, uuid: Uuid, change: Remember) {
    t.effect(Effect::Remote {
        mob: uuid,
        change: Box::new(change),
    });
}

/// `updateActivityFromSchedule`: what the attribute of its age says.
fn schedule(t: &mut Turn) {
    let scheduled = if baby(t.data()) {
        t.level.here(|a| &a.baby_villager, t.pos())
    } else {
        t.level.here(|a| &a.villager, t.pos())
    };
    if let Some(a) = Activity::of(&scheduled) {
        t.update_from_schedule(a);
    }
}

/// A sensed villager's view: its uuid, place, data and shared memories,
/// read in place (a village's villagers each look at every neighbour, every
/// tick).
struct Other<'t> {
    uuid: Uuid,
    position: [f64; 3],
    data: Option<&'t FamilyData>,
    memories: Option<&'t Value>,
}

impl Other<'_> {
    fn profession(&self) -> String {
        self.data.map(profession).unwrap_or_default()
    }

    fn xp(&self) -> i64 {
        self.data.map_or(0, |d| int(d, "xp"))
    }
}

fn other<'t>(t: &'t Turn, r: &Ref, villager: u16) -> Option<Other<'t>> {
    match t.sensing.entity(r)? {
        Entity::Mob(m) if m.type_id == villager && m.alive => Some(Other {
            uuid: m.uuid,
            position: m.position,
            data: m.extra.data.as_ref(),
            memories: m.extra.memories.as_ref(),
        }),
        _ => None,
    }
}

fn holds(t: &Turn, profession: &str, poi: &str) -> bool {
    t.level
        .facts
        .village
        .profession(profession)
        .is_some_and(|p| p.held.iter().any(|h| h == poi))
}

fn global_value(g: &Global) -> Value {
    brain::value(&MemValue::Global(g.clone()), None)
}

// ## Its brain

impl Villager {
    /// `gates/2`: a fresh villager's gate randoms, by key, from its uuid.
    fn gates(uuid: &Uuid, baby: bool) -> Vec<(&'static str, LegacyRandom)> {
        let first: [&'static str; 2] = if baby {
            ["5:play:0:0", "5:play:1:0"]
        } else {
            ["5:work:0:0", "5:work:1:0"]
        };
        let keys = first.into_iter().chain([
            "2:meet:0:0",
            "3:meet:2:0",
            "5:meet:0:0",
            "5:rest:0:0",
            "5:rest:1:0",
            "2:idle:0:0",
            "3:idle:3:0",
            "3:idle:4:0",
            "5:idle:0:0",
            "5:panic:0:0",
            "inside_brownian_walk",
            "5:hide:0:0",
            "0:pre_raid:1:0",
            "5:pre_raid:0:0",
            "0:raid:0:0",
            "5:raid:0:0",
        ]);
        let (a, b) = super::halves(uuid);
        keys.enumerate()
            .map(|(i, key)| {
                let seed = a.wrapping_add((i as u64).wrapping_mul(0x9E37_79B9)) ^ b;
                (key, LegacyRandom::new(seed as i64))
            })
            .collect()
    }

    fn full_look(&self, random: LegacyRandom) -> (i32, Box<dyn Behavior>) {
        let look = |p| bs::look_target(p, 8.0);
        (
            5,
            b::run_one(
                vec![
                    (look(Pick::Type(self.cat)), 8),
                    (look(Pick::Type(self.villager)), 2),
                    (look(Pick::Player), 2),
                    (look(Pick::Family(CREATURE)), 1),
                    (look(Pick::Family(WATER_CREATURE)), 1),
                    (look(Pick::Family(AXOLOTLS)), 1),
                    (look(Pick::Family(UNDERGROUND_WATER_CREATURE)), 1),
                    (look(Pick::Family(WATER_AMBIENT)), 1),
                    (look(Pick::Family(MONSTER)), 1),
                    (b::do_nothing(30, 60), 2),
                ],
                random,
                Conds::NONE,
            ),
        )
    }

    fn minimal_look(&self, random: LegacyRandom) -> (i32, Box<dyn Behavior>) {
        (
            5,
            b::run_one(
                vec![
                    (bs::look_target(Pick::Type(self.villager), 8.0), 2),
                    (bs::look_target(Pick::Player, 8.0), 2),
                    (b::do_nothing(30, 60), 8),
                ],
                random,
                Conds::NONE,
            ),
        )
    }

    fn core(&self) -> Vec<(i32, Box<dyn Behavior>)> {
        use Cond::Present;
        vec![
            (0, bs::swim(0.8)),
            (0, bs::interact_with_door()),
            (0, bs::look_sink(45, 90)),
            (0, b::timed(Conds::NONE, 60, 60, PanicTrigger)),
            (0, b::one_shot(WakeUp)),
            (0, b::one_shot(ReactToBell)),
            (0, b::one_shot(SetRaidStatus)),
            (0, poi::validate(Types::Held, Mem::JobSite)),
            (0, poi::validate(Types::Acquirable, Mem::PotentialJobSite)),
            (1, bs::move_sink(150, 250)),
            (2, b::one_shot(CompetitorScan)),
            (
                3,
                b::timed(
                    Conds::new(&[
                        (Mem::WalkTarget, Cond::Registered),
                        (Mem::LookTarget, Cond::Registered),
                    ]),
                    i32::MAX,
                    i32::MAX,
                    FollowTradingPlayer,
                ),
            ),
            (5, bs::go_to_wanted_item(Test::Always, SPEED, false, 4)),
            (
                6,
                poi::acquire(
                    Types::Acquirable,
                    Mem::JobSite,
                    Mem::PotentialJobSite,
                    true,
                    None,
                    false,
                ),
            ),
            (
                7,
                b::timed(
                    Conds::new(&[(Mem::PotentialJobSite, Present)]),
                    1200,
                    1200,
                    GoToJobSite { speed: f(SPEED) },
                ),
            ),
            (8, b::one_shot(YieldJobSite { speed: SPEED })),
            (
                10,
                poi::acquire(
                    Types::Fixed(&["minecraft:home"]),
                    Mem::Home,
                    Mem::Home,
                    false,
                    Some(14),
                    true,
                ),
            ),
            (
                10,
                poi::acquire(
                    Types::Fixed(&["minecraft:meeting"]),
                    Mem::MeetingPoint,
                    Mem::MeetingPoint,
                    true,
                    Some(14),
                    false,
                ),
            ),
            (10, b::one_shot(AssignProfession)),
            (10, b::one_shot(ResetProfession)),
        ]
    }

    fn work(
        &self,
        farmer: bool,
        g: &dyn Fn(&str) -> LegacyRandom,
    ) -> Vec<(i32, Box<dyn Behavior>)> {
        vec![
            self.minimal_look(g("5:work:0:0")),
            (
                5,
                b::run_one(
                    vec![
                        (
                            b::timed(
                                Conds::new(&[
                                    (Mem::JobSite, Cond::Present),
                                    (Mem::LookTarget, Cond::Registered),
                                ]),
                                60,
                                60,
                                WorkAtPoi {
                                    last_check: 0,
                                    farmer,
                                },
                            ),
                            7,
                        ),
                        (b::one_shot(poi::stroll_around(Mem::JobSite, 0.4, 4)), 2),
                        (poi::stroll_to(Mem::JobSite, 0.4, 1, 10), 5),
                        (
                            poi::stroll_to_list(Mem::SecondaryJobSite, SPEED, 1, 6, Mem::JobSite),
                            5,
                        ),
                        (farming::harvest(), if farmer { 2 } else { 5 }),
                        (farming::bonemeal(), if farmer { 4 } else { 7 }),
                    ],
                    g("5:work:1:0"),
                    Conds::NONE,
                ),
            ),
            (10, show_trades()),
            (10, bs::look_and_interact(Pick::Player, 4)),
            (2, poi::walk_to_memory(Mem::JobSite, SPEED, 9, 100, 1200)),
            (3, give_gift_to_hero()),
            (99, b::one_shot(UpdateSchedule)),
        ]
    }

    fn play(&self, g: &dyn Fn(&str) -> LegacyRandom) -> Vec<(i32, Box<dyn Behavior>)> {
        vec![
            (0, bs::move_sink(80, 120)),
            self.full_look(g("5:play:0:0")),
            (5, b::one_shot(PlayTag)),
            (
                5,
                b::run_one(
                    vec![
                        (
                            b::one_shot(bs::interact_with(Pick::Type(self.villager), 8, SPEED, 2)),
                            2,
                        ),
                        (
                            b::one_shot(bs::interact_with(Pick::Type(self.cat), 8, SPEED, 2)),
                            1,
                        ),
                        (b::one_shot(poi::village_stroll(SPEED, 10, 7)), 1),
                        (
                            bs::walk_to_look_target(Test::Always, Speed::of(SPEED), 2),
                            1,
                        ),
                        (jump_on_bed(SPEED), 2),
                        (b::do_nothing(20, 40), 2),
                    ],
                    g("5:play:2:0"),
                    Conds::new(&[(Mem::VisibleVillagerBabies, Cond::Absent)]),
                ),
            ),
            (99, b::one_shot(UpdateSchedule)),
        ]
    }

    fn rest(&self, g: &dyn Fn(&str) -> LegacyRandom) -> Vec<(i32, Box<dyn Behavior>)> {
        use Cond::Registered;
        vec![
            (2, poi::walk_to_memory(Mem::Home, SPEED, 1, 150, 1200)),
            (
                3,
                poi::validate(Types::Fixed(&["minecraft:home"]), Mem::Home),
            ),
            (
                3,
                b::forever(
                    Conds::new(&[
                        (Mem::Home, Cond::Present),
                        (Mem::LastWoken, Registered),
                        (Mem::LastSlept, Registered),
                        (Mem::WalkTarget, Registered),
                        (Mem::CantReachWalkTargetSince, Registered),
                    ]),
                    Sleep { next: 0 },
                ),
            ),
            (
                5,
                b::run_one(
                    vec![
                        (b::one_shot(poi::walk_to_closest_home(SPEED)), 1),
                        (
                            b::one_shot(BrownianWalk {
                                speed: SPEED,
                                random: g("inside_brownian_walk"),
                            }),
                            4,
                        ),
                        (b::one_shot(poi::go_to_village(SPEED, 4)), 2),
                        (b::do_nothing(20, 40), 2),
                    ],
                    g("5:rest:0:0"),
                    Conds::new(&[(Mem::Home, Cond::Absent)]),
                ),
            ),
            self.minimal_look(g("5:rest:1:0")),
            (99, b::one_shot(UpdateSchedule)),
        ]
    }

    fn meet(&self, g: &dyn Fn(&str) -> LegacyRandom) -> Vec<(i32, Box<dyn Behavior>)> {
        vec![
            (
                2,
                b::trigger_gate(
                    vec![
                        (
                            b::one_shot(poi::stroll_around(Mem::MeetingPoint, 0.4, 40)),
                            2,
                        ),
                        (b::one_shot(SocializeAtBell), 2),
                    ],
                    g("2:meet:0:0"),
                ),
            ),
            (10, show_trades()),
            (10, bs::look_and_interact(Pick::Player, 4)),
            (
                2,
                poi::walk_to_memory(Mem::MeetingPoint, SPEED, 6, 100, 200),
            ),
            (3, give_gift_to_hero()),
            (
                3,
                poi::validate(Types::Fixed(&["minecraft:meeting"]), Mem::MeetingPoint),
            ),
            (
                3,
                b::gate(
                    vec![(trade_with_villager(), 1)],
                    g("3:meet:2:0"),
                    Conds::NONE,
                    &[Mem::InteractionTarget],
                    true,
                ),
            ),
            self.full_look(g("5:meet:0:0")),
            (99, b::one_shot(UpdateSchedule)),
        ]
    }

    fn idle(&self, g: &dyn Fn(&str) -> LegacyRandom) -> Vec<(i32, Box<dyn Behavior>)> {
        let mut breed = bs::interact_with(Pick::Type(self.villager), 8, SPEED, 2);
        breed.memory = Mem::BreedTarget;
        breed.own = Test::Family(CAN_BREED);
        breed.target = Pick::Family(CAN_BREED);
        vec![
            (
                2,
                b::run_one(
                    vec![
                        (
                            b::one_shot(bs::interact_with(Pick::Type(self.villager), 8, SPEED, 2)),
                            2,
                        ),
                        (b::one_shot(breed), 1),
                        (
                            b::one_shot(bs::interact_with(Pick::Type(self.cat), 8, SPEED, 2)),
                            1,
                        ),
                        (b::one_shot(poi::village_stroll(SPEED, 10, 7)), 1),
                        (
                            bs::walk_to_look_target(Test::Always, Speed::of(SPEED), 2),
                            1,
                        ),
                        (jump_on_bed(SPEED), 1),
                        (b::do_nothing(30, 60), 1),
                    ],
                    g("2:idle:0:0"),
                    Conds::NONE,
                ),
            ),
            (3, give_gift_to_hero()),
            (3, bs::look_and_interact(Pick::Player, 4)),
            (3, show_trades()),
            (
                3,
                b::gate(
                    vec![(trade_with_villager(), 1)],
                    g("3:idle:3:0"),
                    Conds::NONE,
                    &[Mem::InteractionTarget],
                    true,
                ),
            ),
            (
                3,
                b::gate(
                    vec![(
                        b::timed(
                            Conds::new(&[
                                (Mem::BreedTarget, Cond::Present),
                                (Mem::NearestVisibleLivingEntities, Cond::Present),
                            ]),
                            350,
                            350,
                            MakeLove { birth: 0 },
                        ),
                        1,
                    )],
                    g("3:idle:4:0"),
                    Conds::NONE,
                    &[Mem::BreedTarget],
                    true,
                ),
            ),
            self.full_look(g("5:idle:0:0")),
            (99, b::one_shot(UpdateSchedule)),
        ]
    }

    fn panic(&self, g: &dyn Fn(&str) -> LegacyRandom) -> Vec<(i32, Box<dyn Behavior>)> {
        let runaway = f(f(SPEED) * 1.5);
        vec![
            (0, b::one_shot(CalmDown)),
            (
                1,
                bs::walk_away_from(Mem::NearestHostile, runaway, 6, false),
            ),
            (1, bs::walk_away_from(Mem::HurtByEntity, runaway, 6, false)),
            (3, b::one_shot(poi::village_stroll(runaway, 2, 2))),
            self.minimal_look(g("5:panic:0:0")),
        ]
    }

    /// `getPreRaidPackage(0.5)`.
    fn pre_raid(&self, g: &dyn Fn(&str) -> LegacyRandom) -> Vec<(i32, Box<dyn Behavior>)> {
        let speed = f(f(SPEED) * 1.5);
        vec![
            (0, b::one_shot(RingBell)),
            (
                0,
                b::trigger_gate(
                    vec![
                        (
                            poi::walk_to_memory(Mem::MeetingPoint, speed, 2, 150, 200),
                            6,
                        ),
                        (b::one_shot(poi::village_stroll(speed, 10, 7)), 2),
                    ],
                    g("0:pre_raid:1:0"),
                ),
            ),
            self.minimal_look(g("5:pre_raid:0:0")),
            (99, b::one_shot(ResetRaidStatus)),
        ]
    }

    /// `getRaidPackage(0.5)`.
    fn raid(&self, g: &dyn Fn(&str) -> LegacyRandom) -> Vec<(i32, Box<dyn Behavior>)> {
        let stroll = f(f(SPEED) * f(1.1));
        vec![
            (
                0,
                b::boxed(RaidGate {
                    running: false,
                    test: RaidTest::Victory,
                    then: b::trigger_gate(
                        vec![
                            (b::one_shot(MoveToSkySeeingSpot { speed: f(SPEED) }), 5),
                            (b::one_shot(poi::village_stroll(stroll, 10, 7)), 2),
                        ],
                        g("0:raid:0:0"),
                    ),
                }),
            ),
            (0, b::timed(Conds::NONE, 600, 600, Celebrate { raid: None })),
            (
                2,
                b::boxed(RaidGate {
                    running: false,
                    test: RaidTest::Active,
                    then: b::one_shot(LocateHidingPlace {
                        radius: 24,
                        speed: f(f(SPEED) * f(1.4)),
                        close: 1,
                    }),
                }),
            ),
            self.minimal_look(g("5:raid:0:0")),
            (99, b::one_shot(ResetRaidStatus)),
        ]
    }

    /// `getHidePackage(0.5)`.
    fn hide(&self, g: &dyn Fn(&str) -> LegacyRandom) -> Vec<(i32, Box<dyn Behavior>)> {
        vec![
            (0, b::one_shot(SetHiddenState { hidden: 0 })),
            (
                1,
                b::one_shot(LocateHidingPlace {
                    radius: 32,
                    speed: f(f(SPEED) * 1.25),
                    close: 2,
                }),
            ),
            self.minimal_look(g("5:hide:0:0")),
        ]
    }

    /// `Villager.refreshBrain`: every behaviour stops, the brain is made
    /// again with the memories it had, and the schedule picks the activity.
    fn refresh(&self, t: &mut Turn) {
        brain::stop_all(t);
        let facts = t.level.facts;
        let uuid = t.uuid;
        let data = t.data().clone();
        // An oracle's brain takes the gates it was given for its next
        // remaking, and keeps its activity order.
        let (gates, order, rest) = match t.brain() {
            Some(b) if !b.refresh.is_empty() => (
                Some(b.refresh[0].clone()),
                b.order.clone(),
                b.refresh[1..].to_vec(),
            ),
            Some(b) => (None, b.order.clone(), Vec::new()),
            None => (None, Vec::new(), Vec::new()),
        };
        let mut fresh = match gates {
            Some(gates) => self.build(&data, &mut t.random, &gates, &order),
            None if !order.is_empty() => {
                let gates: Vec<(String, LegacyRandom)> = Villager::gates(&uuid, baby(&data))
                    .into_iter()
                    .map(|(k, r)| (k.to_owned(), r))
                    .collect();
                self.build(&data, &mut t.random, &gates, &order)
            }
            None => BrainFamily::brain(self, facts, &uuid, &data, &mut t.random),
        };
        fresh.refresh = rest;
        if let Some(old) = t.brain() {
            fresh.memories = old.memories.clone();
        }
        t.mind.brain = Some(Box::new(fresh));
        schedule(t);
    }

    // ## Golems

    /// `Villager.spawnGolemIfNeeded(level, now, agree)`.
    fn spawn_golem_if_needed(&self, t: &mut Turn, agree: usize) {
        let now = t.level.time;
        if !own_wants_golem(t, now) {
            return;
        }
        let around = sensing::inflate(&t.bbox(), 10.0, 10.0, 10.0);
        let near = t.mobs_in(Kinds::Types(&[self.villager]), &around);
        let wanting = near
            .iter()
            .filter(|v| {
                if v.uuid() == t.uuid {
                    own_wants_golem(t, now)
                } else {
                    wants_golem(t, &v.reference, now)
                }
            })
            .take(5)
            .count();
        if wanting < agree {
            return;
        }
        let Some(golem) = self.golem_spot(t) else {
            return;
        };
        t.effect(Effect::Spawn {
            type_id: self.iron_golem,
            options: golem,
        });
        for v in near {
            if v.uuid() == t.uuid {
                t.remember_for(Mem::GolemDetectedRecently, MemValue::True, 599);
            } else {
                remote(
                    t,
                    v.uuid(),
                    Remember(vec![(
                        Mem::GolemDetectedRecently,
                        Some((MemValue::True, Some(599))),
                    )]),
                );
            }
        }
    }

    // `SpawnUtil.trySpawnMob(IRON_GOLEM, ...)`: a golem made on a spot it
    // may stand on, kept where nothing obstructs it.
    fn golem_spot(&self, t: &mut Turn) -> Option<Value> {
        let [sx, sy, sz] = t.block();
        for _ in 0..10 {
            let dx = t.level_int(17);
            let dz = t.level_int(17);
            let (x, z) = (sx + dx - 8, sz + dz - 8);
            let Some(pos) = self.down_to_spot(t, [x, sy + 6, z]) else {
                continue;
            };
            let golem = made(t, pos);
            if self.fits_golem(t, pos) {
                return Some(golem);
            }
        }
        None
    }

    // `moveToPossibleSpawnPosition`: down from 6 above to 6 below, the
    // first block the strategy stands it on, one above it.
    fn down_to_spot(&self, t: &Turn, [x, y, z]: [i32; 3]) -> Option<[i32; 3]> {
        let mut above = t.level.block([x, y, z]);
        let mut y = y;
        for _ in 0..13 {
            y -= 1;
            let state = t.level.block([x, y, z])?;
            if self.stands_on(t, state, above) {
                return Some([x, y + 1, z]);
            }
            above = Some(state);
        }
        None
    }

    // `SpawnUtil.Strategy.LEGACY_IRON_GOLEM`.
    fn stands_on(&self, t: &Turn, state: u16, above: Option<u16>) -> bool {
        let blocks = &t.level.facts.blocks;
        let Some(block) = blocks.block_id(state) else {
            return false;
        };
        let g = &self.golem;
        if g.refuse.contains(&block) || g.stained.contains(&block) || blocks.leaves(block) {
            return false;
        }
        let above_ok = above.is_some_and(|a| {
            t.level.state_flag(a, crate::mobs::level::AIR)
                || t.level.state_flag(a, crate::mobs::level::LIQUID)
        });
        above_ok
            && (t.level.state_flag(state, crate::mobs::level::SOLID)
                || Some(block) == g.powder_snow)
    }

    // `checkSpawnRules` and `checkSpawnObstruction`: a floor it stands on,
    // two empty spawn cells above, and no living thing in its way.
    fn fits_golem(&self, t: &Turn, [x, y, z]: [i32; 3]) -> bool {
        let below = t.level.block([x, y - 1, z]);
        below.is_some_and(|b| t.level.state_flag(b, crate::mobs::level::COLLISION_UP))
            && self.empty_spawn(t, [x, y + 1, z], true)
            && self.empty_spawn(t, [x, y + 2, z], true)
            && self.empty_spawn(t, [x, y, z], false)
            && unobstructed(t, [x, y, z])
    }

    // `NaturalSpawner.isValidEmptySpawnBlock` for an iron golem.
    fn empty_spawn(&self, t: &Turn, pos: [i32; 3], fluid: bool) -> bool {
        let Some(state) = t.level.block(pos) else {
            return false;
        };
        let blocks = &t.level.facts.blocks;
        let block = blocks.block_id(state);
        let g = &self.golem;
        let burning = block.is_some_and(|b| {
            (g.campfires.contains(&b) && blocks.property(state, "lit") == Some("true"))
                || Some(b) == g.lava_cauldron
        });
        !t.level
            .state_flag(state, crate::mobs::level::FULL_COLLISION)
            && !t.level.state_flag(state, crate::mobs::level::SIGNAL_SOURCE)
            && (!fluid || t.level.fluid_of(state) == FluidKind::Empty)
            && !block.is_some_and(|b| g.no_spawn.contains(&(b as i32)))
            && !block.is_some_and(|b| g.dangerous.contains(&b))
            && !burning
    }

    // ## Sleeping

    /// `LivingEntity.startSleeping(bed)`: it lies on the bed, the bed's
    /// `occupied` set (`Effect::Bed`, the owner's), and its sleeping place.
    fn start_sleeping(&self, t: &mut Turn, bed: [i32; 3]) -> bool {
        let Some(state) = t.level.block(bed) else {
            return false;
        };
        if !bed_block(t, state) {
            return false;
        }
        let [x, y, z] = bed;
        t.mob.position = [
            x as f64 + 0.5,
            y as f64 + BED_HEIGHT + 0.125,
            z as f64 + 0.5,
        ];
        t.mob.body.velocity = [0.0; 3];
        t.effect(Effect::Bed {
            cell: bed,
            occupied: true,
        });
        t.mob
            .body
            .data
            .set("sleeping", Value::ivec3(bed.map(|v| v as i64)));
        true
    }

    /// `Villager.stopSleeping`: off the bed (its `occupied` cleared,
    /// standing up where the bed lets it, facing the bed), and when it woke.
    fn stop_sleeping(&self, t: &mut Turn) {
        let Some(bed) = sleeping(t.data()) else {
            return;
        };
        if let Some(state) = t.level.block(bed).filter(|&s| bed_block(t, s)) {
            let facing = match t.level.facts.blocks.property(state, "facing") {
                Some("north") => 0,
                Some("south") => 1,
                Some("west") => 2,
                _ => 3,
            };
            let [bx, by, bz] = bed;
            let stand = t
                .level
                .environment
                .stand_up(t.type_id, bed, facing, t.yaw())
                .unwrap_or([bx as f64 + 0.5, (by + 1) as f64 + 0.1, bz as f64 + 0.5]);
            let (lx, lz) = (bx as f64 + 0.5 - stand[0], bz as f64 + 0.5 - stand[2]);
            // `(float)Mth.wrapDegrees(Mth.atan2(z, x) * RAD_TO_DEG - 90)`.
            let angle = fmath::atan2(lz, lx) * 57.2957763671875 - 90.0;
            t.mob.body.yaw = f(wrap(angle));
            t.mob.body.pitch = 0.0;
            t.mob.position = stand;
            t.effect(Effect::Bed {
                cell: bed,
                occupied: false,
            });
        }
        t.mob.body.data.set("sleeping", NIL);
        let now = t.level.time;
        t.remember(Mem::LastWoken, MemValue::Int(now));
    }
}

fn bed_block(t: &Turn, state: u16) -> bool {
    let blocks = &t.level.facts.blocks;
    blocks
        .block_id(state)
        .and_then(|b| blocks.block(b))
        .is_some_and(|b| b.class == "BedBlock")
}

fn wrap(degrees: f64) -> f64 {
    let d = degrees % 360.0;
    if d >= 180.0 {
        d - 360.0
    } else if d < -180.0 {
        d + 360.0
    } else {
        d
    }
}

fn own_wants_golem(t: &Turn, now: i64) -> bool {
    !t.has(Mem::GolemDetectedRecently)
        && t.mem_int(Mem::LastSlept)
            .is_some_and(|at| now - at < 24_000)
}

/// `Villager.wantsToSpawnGolem` of a sensed villager: it slept within a day
/// and has seen no golem lately.
fn wants_golem(t: &Turn, r: &Ref, now: i64) -> bool {
    let Some(Entity::Mob(m)) = t.sensing.entity(r) else {
        return false;
    };
    let memories = m.extra.memories.as_ref();
    if brain::sensed_memory(memories, Mem::GolemDetectedRecently).is_some() {
        return false;
    }
    brain::sensed_memory(memories, Mem::LastSlept)
        .and_then(Value::as_int)
        .is_some_and(|at| now - at < 24_000)
}

// `EntityType.create` and `Mob.finalizeSpawn` of a golem at a spot, drawn
// from the level's random as vanilla draws them (even for one it then
// discards): its yaw, follow range bonus and handedness.
fn made(t: &mut Turn, [x, y, z]: [i32; 3]) -> Value {
    let yaw = t.level_float();
    let a = crate::mobs::ai::spawn::level_double(t);
    let b = crate::mobs::ai::spawn::level_double(t);
    let left = t.level_float();
    Value::Map(Map::from_atoms([
        ("summoned", Value::bool(true)),
        (
            "position",
            Value::vec3([x as f64 + 0.5, y as f64, z as f64 + 0.5]),
        ),
        ("yaw", Value::Float(f(wrap(f(yaw * 360.0))))),
        ("follow_bonus", Value::Float(0.11485000000000001 * (a - b))),
        ("left_handed", Value::bool(left < f(0.05))),
    ]))
}

// `level.isUnobstructed(golem)`: no living mob's box (as the tick began)
// or player's meets the golem's.
fn unobstructed(t: &Turn, [x, y, z]: [i32; 3]) -> bool {
    let (cx, cz) = (x as f64 + 0.5, z as f64 + 0.5);
    let golem = Aabb::new(
        [cx - 0.7, y as f64, cz - 0.7],
        [cx + 0.7, y as f64 + 2.7, cz + 0.7],
    );
    let mobs = t.sensing.mobs().iter().any(|m| {
        let s = crate::mobs::ai::Start::of(m);
        s.alive && sensing::intersects(&s.bbox, &golem)
    });
    let players = t.sensing.players.iter().any(|p| {
        p.alive && sensing::intersects(&Entity::<Extra>::Player(p).bounding_box(), &golem)
    });
    !mobs && !players
}

impl Villager {
    /// `Villager.brain/4`: its brain with `gates` (by key) and the activity
    /// `order` (empty: its activities' order), its sensors' countdowns drawn
    /// from `random`.
    pub fn build(
        &self,
        data: &FamilyData,
        random: &mut LegacyRandom,
        gates: &[(String, LegacyRandom)],
        order: &[(i32, Vec<Activity>)],
    ) -> Brain {
        let baby = baby(data);
        let g = |key: &str| -> LegacyRandom {
            gates
                .iter()
                .find(|(k, _)| *k == key)
                .map(|(_, r)| *r)
                .unwrap_or_else(|| LegacyRandom::new(0))
        };
        let profession = profession(data);
        let farmer = profession == "minecraft:farmer";
        let mut activities = Vec::new();
        if baby {
            activities.push(Package::each(
                Activity::Play,
                self.play(&g),
                Conds::NONE,
                &[],
            ));
        } else {
            activities.push(Package::each(
                Activity::Work,
                self.work(farmer, &g),
                Conds::new(&[(Mem::JobSite, Cond::Present)]),
                &[],
            ));
        }
        activities.push(Package::each(Activity::Core, self.core(), Conds::NONE, &[]));
        activities.push(Package::each(
            Activity::Meet,
            self.meet(&g),
            Conds::new(&[(Mem::MeetingPoint, Cond::Present)]),
            &[],
        ));
        activities.push(Package::each(
            Activity::Rest,
            self.rest(&g),
            Conds::NONE,
            &[],
        ));
        activities.push(Package::each(
            Activity::Idle,
            self.idle(&g),
            Conds::NONE,
            &[],
        ));
        activities.push(Package::each(
            Activity::Panic,
            self.panic(&g),
            Conds::NONE,
            &[],
        ));
        activities.push(Package::each(
            Activity::PreRaid,
            self.pre_raid(&g),
            Conds::NONE,
            &[],
        ));
        activities.push(Package::each(
            Activity::Raid,
            self.raid(&g),
            Conds::NONE,
            &[],
        ));
        activities.push(Package::each(
            Activity::Hide,
            self.hide(&g),
            Conds::NONE,
            &[],
        ));
        Brain::ordered(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::Players, 20),
                (Sensor::Items, 20),
                (Sensor::Family(NEAREST_BED), 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(HOSTILES), 20),
                (Sensor::Family(BABIES), 20),
                (Sensor::Family(SECONDARY_POIS), 40),
                (Sensor::Family(GOLEMS), 200),
            ],
            activities,
            random,
            Some(SAVED),
            SHARED,
            order,
        )
    }

    /// The `scheduled` activity of a villager (`registerBrainGoals`' and the brain
    /// update's), started at game time `time`: what an oracle's seeded brain starts with.
    pub fn start(brain: &mut Brain, scheduled: &str, time: i64) {
        if let Some(a) = Activity::of(scheduled) {
            brain.schedule(time, a);
        }
    }
}

impl BrainFamily for Villager {
    fn as_any(&self) -> &dyn Any {
        self
    }

    fn brain(
        &self,
        facts: &MobFacts,
        uuid: &Uuid,
        data: &FamilyData,
        random: &mut LegacyRandom,
    ) -> Brain {
        let _ = facts;
        let gates: Vec<(String, LegacyRandom)> = Villager::gates(uuid, baby(data))
            .into_iter()
            .map(|(k, r)| (k.to_owned(), r))
            .collect();
        self.build(data, random, &gates, &[])
    }

    /// `registerBrainGoals` when a villager is made: the schedule picks its
    /// activity.
    fn started(&self, t: &mut Turn) {
        schedule(t);
        // `giveBedToChild` (VMC-044c2).
        if let Some(pos) = t.data().get("home_bed").and_then(Value::as_ivec3) {
            let dimension = t.level.dimension.clone();
            t.remember(
                Mem::Home,
                MemValue::Global(Global {
                    dimension,
                    pos: pos.map(|v| v as i32),
                }),
            );
            t.mob.body.data.set("home_bed", NIL);
        }
    }

    /// `Villager.customServerAiStep` after the brain: a trade last tick
    /// shows (event 14); one in a hundred ticks, drawn from its random, an
    /// active raid not over where it stands shows (event 42); without
    /// offers, or once its trading
    /// player is gone from its level (a ValiMC guard: vanilla's player
    /// closes the menu as it leaves), it stops trading.
    fn update_activity(&self, t: &mut Turn) {
        if let Some(player) = merchant::uuid_of(t.data(), "last_traded") {
            t.mob.body.data.set("last_traded", NIL);
            // `onReputationEvent(TRADE)`, then the happy particles.
            merchant::reputation_event(t.mob, &player, GossipType::Trading, 2);
            t.effect(Effect::Event(14));
        }
        if t.int(100) == 0
            && crate::mobs::raids::raid_at(&t.level.raids, t.block())
                .is_some_and(|r| r.active && !r.over())
        {
            t.effect(Effect::Event(42));
        }
        if let Some(player) = merchant::trading(t.mob) {
            let offers = t
                .data()
                .get("offers")
                .and_then(Value::as_list)
                .is_some_and(|o| !o.is_empty());
            let present = t
                .sensing
                .entity(&Ref {
                    kind: sensing::Kind::Player,
                    uuid: player,
                })
                .is_some_and(|e| e.alive());
            if !offers || !present {
                t.mob.body.data.set("trading", NIL);
            }
        }
    }

    /// `Villager.getAmbientSound`: none asleep, the trade sound trading.
    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        if sleeping(t.data()).is_some() {
            None
        } else if merchant::trading(t.mob).is_some() {
            t.level.facts.sounds.id("minecraft:entity.villager.trade")
        } else {
            t.level.facts.sounds.id("minecraft:entity.villager.ambient")
        }
    }

    /// After the move: `AgeableMob.aiStep`'s ageing (a baby growing up makes
    /// its brain again) and `Villager.tick`'s unhappy counter.
    fn pick_up(&self, t: &mut Turn) {
        // `Mob.aiStep`'s looting (VMC-044c2): each wanted item within a
        // block of its box goes to its inventory (`InventoryCarrier`).
        if t.level.rules.mob_griefing && alive(t) {
            let around = sensing::inflate(&t.bbox(), 1.0, 0.0, 1.0);
            for index in 0..t.sensing.items.len() {
                let item = &t.sensing.items[index];
                let meets = item.count > 0
                    && item.pickup_delay == 0
                    && sensing::intersects(
                        &crate::mobs::ai::brain::sensors::item_box(item),
                        &around,
                    );
                if meets && BrainFamily::wants(self, t, &t.sensing.items[index]) {
                    take_item(t, index);
                }
            }
        }
        let data = &mut t.mob.body.data;
        let age = int(data, "age");
        let (age, grown) = if age < 0 {
            (age + 1, age + 1 == 0)
        } else if age > 0 {
            (age - 1, false)
        } else {
            (0, false)
        };
        let unhappy = (int(data, "unhappy") - 1).max(0);
        data.set("age", Value::Int(age));
        data.set("unhappy", Value::Int(unhappy));
        // `maybeDecayGossip` (VMC-044c1): its first tick starts the clock;
        // then a day's decay every 24000 ticks.
        let now = t.level.time;
        let last = int(data, "last_gossip_decay");
        if last == 0 {
            data.set("last_gossip_decay", Value::Int(now));
        } else if now >= last + 24000 {
            let mut gossips = Gossips::of(data.get("gossips"));
            gossips.decay();
            data.set("gossips", gossips.value());
            data.set("last_gossip_decay", Value::Int(now));
        }
        if grown {
            self.refresh(t);
        }
    }

    fn scan(&self, t: &mut Turn, tag: u32) {
        match tag {
            NEAREST_BED => nearest_bed(t),
            HOSTILES => self.hostiles(t),
            BABIES => self.babies(t),
            SECONDARY_POIS => secondary_pois(t),
            GOLEMS => self.golems(t),
            _ => {}
        }
    }

    fn test(&self, t: &mut Turn, tag: u32) -> bool {
        tag == CAN_BREED && food::can_breed(t.level.facts, t.data())
    }

    /// `Villager.wantsToPickUp` (VMC-044c2).
    fn wants(&self, t: &Turn, item: &sensing::SensedItem) -> bool {
        let stack =
            crate::mobs::living::items::new_stack(item.item, item.count, item.components.clone());
        food::wants(t.level.facts, t.data(), &profession(t.data()), &stack)
    }

    fn select(&self, t: &Turn, tag: u32, e: Entity<'_, Extra>) -> bool {
        if tag == CAN_BREED {
            return match e {
                Entity::Mob(m) => {
                    m.type_id == self.villager
                        && m.extra
                            .data
                            .as_ref()
                            .is_some_and(|d| food::can_breed(t.level.facts, d))
                }
                _ => false,
            };
        }
        let category = match tag {
            CREATURE => "creature",
            WATER_CREATURE => "water_creature",
            AXOLOTLS => "axolotls",
            UNDERGROUND_WATER_CREATURE => "underground_water_creature",
            WATER_AMBIENT => "water_ambient",
            MONSTER => "monster",
            _ => return false,
        };
        match e {
            Entity::Mob(m) => t
                .level
                .facts
                .entities
                .get(m.type_id)
                .is_some_and(|ty| ty.category == category),
            _ => false,
        }
    }

    fn young(&self, t: &Turn) -> bool {
        baby(t.data())
    }
}

impl Villager {
    /// `VillagerHostilesSensor`: the nearest visible hostile within its
    /// distance.
    fn hostiles(&self, t: &mut Turn) {
        let table = &self.hostiles;
        let hostile = crate::mobs::ai::brain::sensors::visible_closest(t, |t, e| match e {
            Entity::Mob(m) => table
                .iter()
                .find(|(ty, _)| *ty == m.type_id)
                .is_some_and(|&(_, d)| t.distance_sq(m.position) <= d * d),
            _ => false,
        });
        t.remember_opt(
            Mem::NearestHostile,
            hostile.map(|h| MemValue::Ref(h.reference)),
        );
    }

    /// `VillagerBabiesSensor`.
    fn babies(&self, t: &mut Turn) {
        let seen = crate::mobs::ai::brain::sensors::visible_all(t);
        let babies: Vec<Ref> = seen
            .into_iter()
            .filter(|r| match t.sensing.entity(r) {
                Some(Entity::Mob(m)) => {
                    m.type_id == self.villager
                        && m.extra.data.as_ref().is_some_and(|d| int(d, "age") < 0)
                }
                _ => false,
            })
            .collect();
        t.remember(Mem::VisibleVillagerBabies, MemValue::Refs(babies));
    }

    /// `GolemSensor`: an iron golem among the living near it.
    fn golems(&self, t: &mut Turn) {
        let golem = t.mem_refs(Mem::NearestLivingEntities).iter().any(|r| {
            t.entity(Some(r))
                .is_some_and(|e| e.type_id == Some(self.iron_golem))
        });
        if golem {
            t.remember_for(Mem::GolemDetectedRecently, MemValue::True, 599);
        }
    }
}

/// `NearestBedSensor`: a baby looks for a bed it can reach (five a try).
fn nearest_bed(t: &mut Turn) {
    if !baby(t.data()) {
        return;
    }
    let n = t.level_int(20) as i64;
    let last = t.level.time + n;
    let mut cache = match t.memory(Mem::BedCache) {
        Some(MemValue::Cache(c)) => c.clone(),
        _ => Vec::new(),
    };
    let found = pois::in_range(t.level, &["minecraft:home"], t.block(), 48, Occupancy::Any);
    let (taken, tried) = poi::cached_search(&mut cache, found, last);
    let path = if taken.is_empty() {
        None
    } else {
        navigation::path_to_any(t, taken, 1)
    };
    match path {
        Some(p) if p.reached && pois::type_at(t.level, p.target).is_some() => {
            t.remember(Mem::NearestBed, MemValue::Pos(p.target));
            t.remember(Mem::BedCache, MemValue::Cache(cache));
        }
        _ if tried < 5 => {
            cache.retain(|(_, until)| *until >= last);
            t.remember(Mem::BedCache, MemValue::Cache(cache));
        }
        _ => t.remember(Mem::BedCache, MemValue::Cache(cache)),
    }
}

/// `SecondaryPoiSensor`: its profession's secondary blocks (a farmer's
/// farmland) 4 around and 2 up and down; none found erases the memory.
fn secondary_pois(t: &mut Turn) {
    let registry = &t.level.facts.blocks;
    let blocks: Vec<u16> = t
        .level
        .facts
        .village
        .profession(&profession(t.data()))
        .map(|p| p.secondary.iter().filter_map(|b| registry.id(b)).collect())
        .unwrap_or_default();
    let [cx, cy, cz] = t.block();
    let mut sites = Vec::new();
    if !blocks.is_empty() {
        for x in -4..=4 {
            for y in -2..=2 {
                for z in -4..=4 {
                    let pos = [cx + x, cy + y, cz + z];
                    let block = t
                        .level
                        .block(pos)
                        .and_then(|state| t.level.facts.blocks.block_id(state));
                    if block.is_some_and(|b| blocks.contains(&b)) {
                        sites.push(poi::global(t, pos));
                    }
                }
            }
        }
    }
    if sites.is_empty() {
        t.forget(Mem::SecondaryJobSite);
    } else {
        t.remember(Mem::SecondaryJobSite, MemValue::Globals(sites));
    }
}

// ## Its behaviours

/// `UpdateActivityFromSchedule`.
#[derive(Clone, Debug, PartialEq)]
struct UpdateSchedule;

impl Trigger for UpdateSchedule {
    fn name(&self) -> &'static str {
        "UpdateActivityFromSchedule"
    }

    fn conditions(&self) -> Conds {
        Conds::NONE
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        schedule(t);
        true
    }
}

/// `SetRaidStatus`: one level draw in 20, with a raid where it stands,
/// `raid` (its default too) once a wave is out and not between waves, else
/// `pre_raid`.
#[derive(Clone, Debug, PartialEq)]
struct SetRaidStatus;

impl Trigger for SetRaidStatus {
    fn name(&self) -> &'static str {
        "SetRaidStatus"
    }

    fn conditions(&self) -> Conds {
        Conds::NONE
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if t.level_int(20) != 0 {
            return false;
        }
        if let Some(raid) = crate::mobs::raids::raid_at(&t.level.raids, t.block()) {
            let a = if raid.first_wave_spawned() && !raid.between_waves {
                Activity::Raid
            } else {
                Activity::PreRaid
            };
            t.set_default_activity(a);
            t.set_active_if_possible(a);
        }
        true
    }
}

/// `ResetRaidStatus`: one level draw in 20, with no raid where it stands,
/// a stopped one or a loss, back to `idle` as its default and its schedule.
#[derive(Clone, Debug, PartialEq)]
struct ResetRaidStatus;

impl Trigger for ResetRaidStatus {
    fn name(&self) -> &'static str {
        "ResetRaidStatus"
    }

    fn conditions(&self) -> Conds {
        Conds::NONE
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if t.level_int(20) != 0 {
            return false;
        }
        let raid = crate::mobs::raids::raid_at(&t.level.raids, t.block());
        if raid.is_none_or(|r| r.stopped() || r.loss()) {
            t.set_default_activity(Activity::Idle);
            schedule(t);
        }
        true
    }
}

/// `RingBell`: above a level draw of 0.95, within 3 blocks of its meeting
/// point, a bell there rings (`attemptToRing` with its facing, the owner's).
#[derive(Clone, Debug, PartialEq)]
struct RingBell;

impl Trigger for RingBell {
    fn name(&self) -> &'static str {
        "RingBell"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::MeetingPoint, Cond::Present)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if t.level_float() <= f(0.95) {
            return false;
        }
        if let Some(g) = t.mem_global(Mem::MeetingPoint)
            && pois::dist_sq(g.pos, t.block()) < 9
            && is_bell(t, g.pos)
        {
            t.effect(Effect::RingBell(g.pos));
        }
        true
    }
}

fn is_bell(t: &Turn, pos: [i32; 3]) -> bool {
    let blocks = &t.level.facts.blocks;
    let bell = blocks.id("bell");
    bell.is_some() && t.level.block(pos).and_then(|s| blocks.block_id(s)) == bell
}

/// What a raid package's sequence tests of the raid where it stands.
#[derive(Clone, Copy, Debug, PartialEq)]
enum RaidTest {
    /// `raidExistsAndNotVictory` (which, despite its name, is a victory).
    Victory,
    /// `raidExistsAndActive`: active, neither won nor lost.
    Active,
}

/// `BehaviorBuilder.sequence(triggerIf(test), then)`: a one-shot that
/// triggers `then` when the test holds.
#[derive(Clone, Debug)]
struct RaidGate {
    running: bool,
    test: RaidTest,
    then: Box<dyn Behavior>,
}

impl PartialEq for RaidGate {
    fn eq(&self, other: &RaidGate) -> bool {
        self.running == other.running
            && self.test == other.test
            && self.then.eq_behavior(&*other.then)
    }
}

impl Behavior for RaidGate {
    fn name(&self) -> &'static str {
        self.then.name()
    }

    fn described(&self) -> String {
        self.then.described()
    }

    fn try_start(&mut self, t: &mut Turn) -> bool {
        let raid = crate::mobs::raids::raid_at(&t.level.raids, t.block());
        let holds = raid.is_some_and(|r| match self.test {
            RaidTest::Victory => r.victory(),
            RaidTest::Active => r.active && !r.victory() && !r.loss(),
        });
        let started = holds && self.then.try_start(t);
        self.then.set_running(false);
        self.running = started;
        started
    }

    fn tick_or_stop(&mut self, _t: &mut Turn) {
        self.running = false;
    }

    fn stop(&mut self, _t: &mut Turn) {
        self.running = false;
    }

    fn running(&self) -> bool {
        self.running
    }

    fn set_running(&mut self, running: bool) {
        self.running = running;
    }
}

/// `MoveToSkySeeingSpot.hasNoBlocksAbove`: open sky at `pos` and the
/// column's motion-blocking top no higher than the mob.
fn no_blocks_above(t: &Turn, pos: [i32; 3]) -> bool {
    t.level.sky(pos) && t.level.motion_blocking(pos[0], pos[2]) as f64 <= t.y()
}

/// `MoveToSkySeeingSpot.create(speed)`: under a roof, the first of ten
/// spots (its random's) within 10 across and 3 up or down that has open
/// sky and nothing above the mob, walked to.
#[derive(Clone, Debug, PartialEq)]
struct MoveToSkySeeingSpot {
    speed: f64,
}

impl Trigger for MoveToSkySeeingSpot {
    fn name(&self) -> &'static str {
        "MoveToSkySeeingSpot"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::WalkTarget, Cond::Absent)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let [x, y, z] = t.block();
        if t.level.sky([x, y, z]) {
            return false;
        }
        for _ in 0..10 {
            let dx = t.int(20) - 10;
            let dy = t.int(6) - 3;
            let dz = t.int(20) - 10;
            let pos = [x + dx, y + dy, z + dz];
            if no_blocks_above(t, pos) {
                t.remember(
                    Mem::WalkTarget,
                    bs::walk(Tracker::block(pos), self.speed, 0),
                );
                break;
            }
        }
        true
    }
}

/// `CelebrateVillagersSurvivedRaid(600, 600)`: under open sky after a won
/// raid, for 600 ticks while the raid has not stopped, its random's one in
/// 100 a celebration sound and one in 200, still under open sky, a firework
/// rocket from its eyes (`Projectile.spawnProjectile`, the owner's) of a
/// random dye's colour and a flight of 0 to 2; then its schedule.
#[derive(Clone, Debug, PartialEq)]
struct Celebrate {
    /// The raid it celebrates (`currentRaid`).
    raid: Option<crate::mobs::raids::Uuid>,
}

impl Timer for Celebrate {
    fn name(&self) -> &'static str {
        "CelebrateVillagersSurvivedRaid"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let block = t.block();
        let raid = crate::mobs::raids::raid_at(&t.level.raids, block);
        self.raid = raid.map(|r| r.id);
        raid.is_some_and(|r| r.victory()) && no_blocks_above(t, block)
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        let id = self.raid;
        id.is_some_and(|id| t.level.raids.iter().any(|r| r.id == id && !r.stopped()))
    }

    fn stop(&mut self, t: &mut Turn) {
        self.raid = None;
        schedule(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        if t.int(100) == 0
            && let Some(id) = t
                .level
                .facts
                .sounds
                .id("minecraft:entity.villager.celebrate")
        {
            crate::mobs::ai::think::make_sound(t, id);
        }
        if t.int(200) == 0 && no_blocks_above(t, t.block()) {
            let dye = t.int(16);
            let flight = t.int(3);
            let [x, _, z] = t.pos();
            let at = [x, t.eye_y(), z];
            t.effect(Effect::Firework { at, dye, flight });
        }
    }
}

/// `GiveGiftToHero(100)`: once a player with Hero of the Village is the
/// nearest it sees and its countdown (600 ticks of seeing one at first) is
/// over, it looks at the hero and walks within 5 blocks, and 20 ticks after
/// it started throws its gift table's items at the hero; then the
/// countdown is `600 + nextInt(6001)` of the level's random.
#[derive(Clone, Debug, PartialEq)]
struct GiveGiftToHero {
    next: i32,
    given: bool,
    since: i64,
}

fn give_gift_to_hero() -> Box<dyn Behavior> {
    use Cond::{Present, Registered};
    b::timed(
        Conds::new(&[
            (Mem::WalkTarget, Registered),
            (Mem::LookTarget, Registered),
            (Mem::InteractionTarget, Registered),
            (Mem::NearestVisiblePlayer, Present),
        ]),
        100,
        100,
        GiveGiftToHero {
            next: 600,
            given: false,
            since: 0,
        },
    )
}

/// `getNearestTargetableHero`: the nearest player it sees, with Hero of the
/// Village.
fn hero(t: &Turn) -> Option<Seen> {
    let hero = t.level.facts.effects.id("minecraft:hero_of_the_village")? as u16;
    let seen = t.remembered(Mem::NearestVisiblePlayer)?;
    match t.sensing.entity(&seen.reference)? {
        Entity::Player(p) if p.effects.contains(&hero) => Some(seen),
        _ => None,
    }
}

/// `getLootTableToThrow`: a baby's, its profession's, else an
/// unemployed one's.
fn gift_table(data: &FamilyData) -> String {
    const GIFTS: &[&str] = &[
        "armorer",
        "butcher",
        "cartographer",
        "cleric",
        "farmer",
        "fisherman",
        "fletcher",
        "leatherworker",
        "librarian",
        "mason",
        "shepherd",
        "toolsmith",
        "weaponsmith",
    ];
    let name = if baby(data) {
        "baby"
    } else {
        let p = profession(data);
        let short = p.strip_prefix("minecraft:").unwrap_or(&p).to_owned();
        GIFTS
            .iter()
            .find(|&&g| g == short)
            .copied()
            .unwrap_or("unemployed")
    };
    format!("minecraft:gameplay/hero_of_the_village/{name}_gift")
}

impl Timer for GiveGiftToHero {
    fn name(&self) -> &'static str {
        "GiveGiftToHero"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        if hero(t).is_none() {
            false
        } else if self.next > 0 {
            self.next -= 1;
            false
        } else {
            true
        }
    }

    fn start(&mut self, t: &mut Turn) {
        self.given = false;
        self.since = t.level.time;
        if let Some(h) = hero(t) {
            t.remember(Mem::InteractionTarget, MemValue::Ref(h.reference));
            bs::look_at_entity(t, h.reference);
        }
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        hero(t).is_some() && !self.given
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(h) = hero(t) else { return };
        bs::look_at_entity(t, h.reference);
        let player = crate::mobs::raids::block_of(h.position);
        if pois::dist_sq(t.block(), player) < 25 {
            if t.level.time - self.since > 20 {
                let table = gift_table(t.data());
                let (from, velocity) = throw_vector(t, h.position);
                t.effect(Effect::ThrowGift {
                    table,
                    from,
                    velocity,
                });
                self.given = true;
            }
        } else {
            bs::look_at_entity(t, h.reference);
            bs::walk_to_entity(t, h.reference, f(SPEED), 5);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        self.next = 600 + t.level_int(6001);
        t.forget(Mem::InteractionTarget);
        t.forget(Mem::WalkTarget);
        t.forget(Mem::LookTarget);
    }
}

/// `ReactToBell`: while it remembers a bell, it hides unless a raid is
/// where it stands (`getRaidAt`).
#[derive(Clone, Debug, PartialEq)]
struct ReactToBell;

impl Trigger for ReactToBell {
    fn name(&self) -> &'static str {
        "ReactToBell"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::HeardBellTime, Cond::Present)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if crate::mobs::raids::raid_at(&t.level.raids, t.block()).is_none() {
            t.set_active_if_possible(Activity::Hide);
        }
        true
    }
}

/// `SetHiddenState.create(15, 3)`: it counts the ticks it spends within 3
/// blocks of its hiding place; after 300 of them, or 300 ticks from the
/// bell, it forgets the bell and the place and goes back to its schedule.
#[derive(Clone, Debug, PartialEq)]
struct SetHiddenState {
    /// The behaviour's own `ticksHidden`.
    hidden: i32,
}

const STAY_HIDDEN: i32 = 15 * 20;
const HIDE_TIMEOUT: i64 = 300;
const HIDDEN_CLOSE: i64 = 3;

impl Trigger for SetHiddenState {
    fn name(&self) -> &'static str {
        "SetHiddenState"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::HidingPlace, Cond::Present),
            (Mem::HeardBellTime, Cond::Present),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let heard = t.mem_int(Mem::HeardBellTime).unwrap_or(0);
        let timed_out = heard + HIDE_TIMEOUT <= t.level.time;
        if self.hidden <= STAY_HIDDEN && !timed_out {
            if let Some(place) = t.mem_global(Mem::HidingPlace)
                && pois::dist_sq(place.pos, t.block()) < HIDDEN_CLOSE * HIDDEN_CLOSE
            {
                self.hidden += 1;
            }
        } else {
            t.forget(Mem::HeardBellTime);
            t.forget(Mem::HidingPlace);
            schedule(t);
            self.hidden = 0;
        }
        true
    }
}

/// `LocateHidingPlace.create(32, 0.625, 2)`: the first home POI within 3
/// blocks when its centre is within 2, else a random one within 32 (shuffled
/// by the villager's random), else its own home; its walk toward it unless
/// already there.
#[derive(Clone, Debug, PartialEq)]
struct LocateHidingPlace {
    radius: i32,
    speed: f64,
    close: i32,
}

const HOME: &[&str] = &["minecraft:home"];

/// `BlockPos.closerToCenterThan(position, distance)`.
fn near_centre(pos: [i32; 3], p: [f64; 3], distance: f64) -> bool {
    let d = |i: usize| pos[i] as f64 + 0.5 - p[i];
    d(0) * d(0) + d(1) * d(1) + d(2) * d(2) < distance * distance
}

impl Trigger for LocateHidingPlace {
    fn name(&self) -> &'static str {
        "LocateHidingPlace"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::WalkTarget, Cond::Absent)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let block = t.block();
        let here = t.pos();
        let close = self.close as f64;
        let near = pois::in_range(t.level, HOME, block, self.close + 1, Occupancy::Any)
            .first()
            .map(|(_, p)| *p)
            .filter(|&p| near_centre(p, here, close));
        let place = near
            .or_else(|| {
                // `Util.toShuffledList`, then the first.
                let mut found = pois::in_range(t.level, HOME, block, self.radius, Occupancy::Any);
                for i in (2..=found.len()).rev() {
                    let j = t.int(i as i32) as usize;
                    found.swap(i - 1, j);
                }
                found.first().map(|(_, p)| *p)
            })
            .or_else(|| t.mem_global(Mem::Home).map(|g| g.pos));
        if let Some(pos) = place {
            for m in [
                Mem::Path,
                Mem::LookTarget,
                Mem::BreedTarget,
                Mem::InteractionTarget,
            ] {
                t.forget(m);
            }
            t.remember(Mem::HidingPlace, MemValue::Global(poi::global(t, pos)));
            if !near_centre(pos, t.pos(), close) {
                t.remember(
                    Mem::WalkTarget,
                    bs::walk(Tracker::block(pos), self.speed, self.close),
                );
            }
        }
        true
    }
}

/// `VillagerPanicTrigger`.
#[derive(Clone, Debug, PartialEq)]
struct PanicTrigger;

fn scared(t: &Turn) -> bool {
    t.has(Mem::HurtBy) || t.has(Mem::NearestHostile)
}

impl Timer for PanicTrigger {
    fn name(&self) -> &'static str {
        "VillagerPanicTrigger"
    }

    fn start(&mut self, t: &mut Turn) {
        if !scared(t) {
            return;
        }
        if !t.active(Activity::Panic) {
            for m in [
                Mem::Path,
                Mem::WalkTarget,
                Mem::LookTarget,
                Mem::BreedTarget,
                Mem::InteractionTarget,
            ] {
                t.forget(m);
            }
        }
        t.set_active_if_possible(Activity::Panic);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        scared(t)
    }

    // Every 100 ticks a panicking villager asks for a golem (three must
    // agree).
    fn tick(&mut self, t: &mut Turn) {
        if t.level.time.rem_euclid(100) == 0
            && let Some(v) = villager(t)
        {
            v.spawn_golem_if_needed(t, 3);
        }
    }
}

/// `VillagerCalmDown`.
#[derive(Clone, Debug, PartialEq)]
struct CalmDown;

impl Trigger for CalmDown {
    fn name(&self) -> &'static str {
        "VillagerCalmDown"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::HurtBy, Cond::Registered),
            (Mem::HurtByEntity, Cond::Registered),
            (Mem::NearestHostile, Cond::Registered),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let attacker = t.remembered(Mem::HurtByEntity);
        let near = attacker.is_some_and(|a| bs::distance_sq(t, &a) <= 36.0);
        if !(scared(t) || near) {
            t.forget(Mem::HurtBy);
            t.forget(Mem::HurtByEntity);
            schedule(t);
        }
        true
    }
}

/// `WakeUp`.
#[derive(Clone, Debug, PartialEq)]
struct WakeUp;

impl Trigger for WakeUp {
    fn name(&self) -> &'static str {
        "WakeUp"
    }

    fn conditions(&self) -> Conds {
        Conds::NONE
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if !t.active(Activity::Rest) && sleeping(t.data()).is_some() {
            if let Some(v) = villager(t) {
                v.stop_sleeping(t);
            }
            true
        } else {
            false
        }
    }
}

/// `PoiCompetitorScan`: of the villagers that hold its job site with a
/// profession for it, the one with less experience loses it (ties lose to
/// the later one).
#[derive(Clone, Debug, PartialEq)]
struct CompetitorScan;

impl Trigger for CompetitorScan {
    fn name(&self) -> &'static str {
        "PoiCompetitorScan"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::JobSite, Cond::Present),
            (Mem::NearestLivingEntities, Cond::Present),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let Some(job) = t.mem_global(Mem::JobSite) else {
            return true;
        };
        let Some(ty) = pois::type_at(t.level, job.pos).map(str::to_owned) else {
            return true;
        };
        let Some(v) = villager(t) else { return true };
        let job_value = global_value(&job);
        let rivals: Vec<(Uuid, i64)> = t
            .mem_refs(Mem::NearestLivingEntities)
            .iter()
            .filter_map(|r| other(t, r, v.villager))
            .filter(|o| o.uuid != t.uuid)
            .filter(|o| brain::sensed_memory(o.memories, Mem::JobSite) == Some(&job_value))
            .filter(|o| holds(t, &o.profession(), &ty))
            .map(|o| (o.uuid, o.xp()))
            .collect();
        // `reduce(body, selectWinner)`: the loser of each pair forgets it.
        let mut winner: Option<(Uuid, i64)> = None;
        for (rival, rival_xp) in rivals {
            let winner_xp = winner.map_or_else(|| int(t.data(), "xp"), |(_, xp)| xp);
            if winner_xp > rival_xp {
                remote(t, rival, Remember::erase(Mem::JobSite));
            } else {
                match winner {
                    None => t.forget(Mem::JobSite),
                    Some((uuid, _)) => remote(t, uuid, Remember::erase(Mem::JobSite)),
                }
                winner = Some((rival, rival_xp));
            }
        }
        true
    }
}

/// `GoToPotentialJobSite(speed)`: 1200 ticks.
#[derive(Clone, Debug, PartialEq)]
struct GoToJobSite {
    speed: f64,
}

impl Timer for GoToJobSite {
    fn name(&self) -> &'static str {
        "GoToPotentialJobSite"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        matches!(
            t.activity(),
            Some(Activity::Idle) | Some(Activity::Work) | Some(Activity::Play) | None
        )
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.has(Mem::PotentialJobSite)
    }

    fn tick(&mut self, t: &mut Turn) {
        if let Some(g) = t.mem_global(Mem::PotentialJobSite) {
            bs::walk_and_look(t, g.pos, self.speed, 1);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        poi::release(t, Mem::PotentialJobSite);
    }
}

/// `YieldJobSite`: an unemployed adult gives its potential job site to a
/// villager near whose trade holds it and who has none, or walks there.
#[derive(Clone, Debug, PartialEq)]
struct YieldJobSite {
    speed: f64,
}

impl Trigger for YieldJobSite {
    fn name(&self) -> &'static str {
        "YieldJobSite"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::PotentialJobSite, Cond::Present),
            (Mem::JobSite, Cond::Absent),
            (Mem::NearestLivingEntities, Cond::Present),
            (Mem::WalkTarget, Cond::Registered),
            (Mem::LookTarget, Cond::Registered),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if baby(t.data()) || profession(t.data()) != NONE {
            return false;
        }
        let Some(g) = t.mem_global(Mem::PotentialJobSite) else {
            return false;
        };
        let pos = g.pos;
        let Some(ty) = pois::type_at(t.level, pos).map(str::to_owned) else {
            return true;
        };
        let Some(v) = villager(t) else { return true };
        let candidate = t
            .mem_refs(Mem::NearestLivingEntities)
            .iter()
            .filter_map(|r| other(t, r, v.villager))
            .find(|o| o.uuid != t.uuid && wants_job(t, o, &ty, pos))
            .map(|o| {
                (
                    o.uuid,
                    brain::sensed_memory(o.memories, Mem::JobSite).is_none(),
                )
            });
        let Some((other, jobless)) = candidate else {
            return true;
        };
        t.forget(Mem::WalkTarget);
        t.forget(Mem::LookTarget);
        poi::release(t, Mem::PotentialJobSite);
        pois::take(t.level, pos);
        let global = poi::global(t, pos);
        if jobless {
            let tracker = Tracker::block(pos);
            remote(
                t,
                other,
                Remember(vec![
                    (Mem::LookTarget, Some((MemValue::Tracker(tracker), None))),
                    (
                        Mem::WalkTarget,
                        Some((bs::walk(tracker, f(self.speed), 1), None)),
                    ),
                    (
                        Mem::PotentialJobSite,
                        Some((MemValue::Global(global), None)),
                    ),
                ]),
            );
        }
        true
    }
}

// `nearbyWantsJobsite`: one without a job site wants it when it stands
// within its search's range.
fn wants_job(t: &Turn, o: &Other, ty: &str, pos: [i32; 3]) -> bool {
    let memories = o.memories;
    if brain::sensed_memory(memories, Mem::PotentialJobSite).is_some() {
        return false;
    }
    if !holds(t, &o.profession(), ty) {
        return false;
    }
    match brain::sensed_memory(memories, Mem::JobSite) {
        Some(job) => job
            .as_tuple_n::<2>()
            .and_then(|[_, p]| p.as_ivec3())
            .is_some_and(|p| p.map(|v| v as i32) == pos),
        None => pois::dist_sq(pos, fmath::block(o.position)) <= 48 * 48,
    }
}

/// `AssignProfessionFromJobSite`: within 2 blocks of the potential job site
/// it becomes its job site (entity event 14); an unemployed villager takes
/// the first profession holding it, and its brain is made again.
#[derive(Clone, Debug, PartialEq)]
struct AssignProfession;

impl Trigger for AssignProfession {
    fn name(&self) -> &'static str {
        "AssignProfessionFromJobSite"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::PotentialJobSite, Cond::Present),
            (Mem::JobSite, Cond::Registered),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let Some(global) = t.mem_global(Mem::PotentialJobSite) else {
            return false;
        };
        let pos = global.pos;
        if !bs::near_center(pos, t.pos(), 2.0) {
            return false;
        }
        t.forget(Mem::PotentialJobSite);
        t.remember(Mem::JobSite, MemValue::Global(global));
        t.effect(Effect::Event(14));
        if profession(t.data()) != NONE {
            return true;
        }
        let found = pois::type_at(t.level, pos)
            .and_then(|ty| t.level.facts.village.profession_for(ty))
            .map(|p| p.name.clone());
        if let Some(p) = found {
            set_profession(t, p);
            if let Some(v) = villager(t) {
                v.refresh(t);
            }
        }
        true
    }
}

/// `ResetProfession`: without a job site, an inexperienced villager of a
/// trade (not a nitwit) loses it.
#[derive(Clone, Debug, PartialEq)]
struct ResetProfession;

impl Trigger for ResetProfession {
    fn name(&self) -> &'static str {
        "ResetProfession"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::JobSite, Cond::Absent)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let data = t.data();
        let p = profession(data);
        if p != NONE && p != NITWIT && int(data, "xp") == 0 && int(data, "level") <= 1 {
            set_profession(t, NONE.to_string());
            if let Some(v) = villager(t) {
                v.refresh(t);
            }
            true
        } else {
            false
        }
    }
}

/// `LookAndFollowTradingPlayerSink(0.5)`: alive, dry, not just hurt and
/// within 4 blocks of its trading player, it walks (within 2) and looks to
/// it; stopping forgets both.
#[derive(Clone, Debug, PartialEq)]
struct FollowTradingPlayer;

fn trading_player(t: &Turn) -> Option<Seen> {
    let uuid = merchant::trading(t.mob)?;
    let r = Ref {
        kind: sensing::Kind::Player,
        uuid,
    };
    t.entity(Some(&r))
}

fn alive(t: &Turn) -> bool {
    crate::mobs::living::mob::alive(&t.mob.body.mob)
}

fn following(t: &mut Turn) -> bool {
    match trading_player(t) {
        Some(p) => {
            alive(t)
                && !t.in_water()
                && t.mob.body.mob.living.health.hurt_ticks <= 0
                && t.distance_sq(p.position) <= 16.0
        }
        None => false,
    }
}

fn follow(t: &mut Turn) {
    if let Some(p) = trading_player(t) {
        t.remember(
            Mem::WalkTarget,
            bs::walk(Tracker::entity(p.reference, false), f(SPEED), 2),
        );
        t.remember(
            Mem::LookTarget,
            MemValue::Tracker(Tracker::entity(p.reference, true)),
        );
    }
}

impl Timer for FollowTradingPlayer {
    fn name(&self) -> &'static str {
        "LookAndFollowTradingPlayerSink"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        following(t)
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        following(t)
    }

    fn start(&mut self, t: &mut Turn) {
        follow(t);
    }

    fn tick(&mut self, t: &mut Turn) {
        follow(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(Mem::WalkTarget);
        t.forget(Mem::LookTarget);
    }
}

/// `ShowTradesToPlayer(400, 1600)`: to a player it means to interact with
/// within √17 blocks, it holds up the results of the offers whose costs are
/// the item in the player's main hand, one after another every 40 ticks,
/// looking for up to 900 ticks while it has some (40 otherwise).
#[derive(Clone, Debug, PartialEq)]
struct ShowTrades {
    /// The player's main-hand item it last read (`Some(None)`: empty hand).
    shown_for: Option<Option<i32>>,
    display: Vec<Value>,
    cycle: i32,
    index: usize,
    look: i32,
}

fn show_trades() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[(Mem::InteractionTarget, Cond::Present)]),
        400,
        1600,
        ShowTrades {
            shown_for: None,
            display: Vec::new(),
            cycle: 0,
            index: 0,
            look: 0,
        },
    )
}

fn show_target(t: &Turn) -> Option<Seen> {
    t.remembered(Mem::InteractionTarget)
        .filter(|e| e.reference.kind == sensing::Kind::Player)
}

fn hold(t: &mut Turn, stack: Option<Value>) {
    let chance = if stack.is_some() { Some(0.0) } else { None };
    let mob = &mut t.mob.body.mob;
    mob.equipment.set(crate::mobs::model::Slot::Mainhand, stack);
    mob.drop_chances.0[crate::mobs::model::Slot::Mainhand as usize] = chance;
}

impl ShowTrades {
    fn look_at(t: &mut Turn) -> Option<Seen> {
        let target = show_target(t)?;
        t.remember(
            Mem::LookTarget,
            MemValue::Tracker(Tracker::entity(target.reference, true)),
        );
        Some(target)
    }

    /// `findItemsToDisplay`.
    fn find(&mut self, t: &mut Turn, target: &Seen) {
        let held = match t.sensing.entity(&target.reference) {
            Some(Entity::Player(p)) => p.equipment[0],
            _ => None,
        };
        if self.shown_for == Some(held) {
            return;
        }
        self.shown_for = Some(held);
        self.display.clear();
        let Some(item) = held else { return };
        let offers = t
            .data()
            .get("offers")
            .and_then(Value::as_list)
            .unwrap_or(&[]);
        let cost = |o: &Value, key: &str| {
            o.as_map()
                .and_then(|m| m.get_atom(key))
                .and_then(crate::mobs::ai::hooks::item_id)
        };
        let display: Vec<Value> = offers
            .iter()
            .filter(|o| {
                let m = o.as_map();
                let int = |k: &str| {
                    m.and_then(|m| m.get_atom(k))
                        .and_then(Value::as_int)
                        .unwrap_or(0)
                };
                int("uses") < int("max_uses")
                    && (cost(o, "buy") == Some(item) || cost(o, "buy_b") == Some(item))
            })
            .filter_map(|o| o.as_map().and_then(|m| m.get_atom("sell")).cloned())
            .collect();
        self.display = display;
        if let Some(first) = self.display.first().cloned() {
            self.look = 900;
            hold(t, Some(first));
        }
    }
}

impl Timer for ShowTrades {
    fn name(&self) -> &'static str {
        "ShowTradesToPlayer"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        match show_target(t) {
            Some(target) => {
                alive(t)
                    && target.alive
                    && !baby(t.data())
                    && t.distance_sq(target.position) <= 17.0
            }
            None => false,
        }
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        self.extra(t) && self.look > 0 && t.has(Mem::InteractionTarget)
    }

    fn start(&mut self, t: &mut Turn) {
        ShowTrades::look_at(t);
        self.cycle = 0;
        self.index = 0;
        self.look = 40;
    }

    fn tick(&mut self, t: &mut Turn) {
        if let Some(target) = ShowTrades::look_at(t) {
            self.find(t, &target);
        }
        if self.display.is_empty() {
            hold(t, None);
            self.look = self.look.min(40);
        } else if self.display.len() >= 2 {
            self.cycle += 1;
            if self.cycle >= 40 {
                self.index += 1;
                self.cycle = 0;
                if self.index > self.display.len() - 1 {
                    self.index = 0;
                }
                let stack = self.display[self.index].clone();
                hold(t, Some(stack));
            }
        }
        self.look -= 1;
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(Mem::InteractionTarget);
        hold(t, None);
        self.shown_for = None;
    }
}

/// `TradeWithVillager`: with a villager it sees as its interaction target,
/// both look at and walk to each other; close, they gossip.
#[derive(Clone, Debug, PartialEq)]
struct TradeWithVillager;

fn trade_with_villager() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::InteractionTarget, Cond::Present),
            (Mem::NearestVisibleLivingEntities, Cond::Present),
        ]),
        60,
        60,
        TradeWithVillager,
    )
}

fn trade_target(t: &Turn) -> Option<Seen> {
    t.remembered(Mem::InteractionTarget)
}

// `BehaviorUtils.targetIsValid`: a living villager it sees.
fn trade_valid(t: &mut Turn) -> bool {
    let Some(v) = villager(t) else { return false };
    match trade_target(t) {
        Some(e) if e.type_id == Some(v.villager) && e.alive => {
            crate::mobs::ai::brain::sensors::visible_contains(t, &e.reference)
        }
        _ => false,
    }
}

/// `BehaviorUtils.lockGazeAndWalkToEachOther(body, other, 0.5, 2)`.
fn lock_gaze(t: &mut Turn, other: Ref) {
    let speed = f(0.5);
    let me = mob_ref(t.uuid);
    bs::look_at_entity(t, other);
    bs::walk_to_entity(t, other, speed, 2);
    remote(
        t,
        other.uuid,
        Remember(vec![
            (
                Mem::LookTarget,
                Some((MemValue::Tracker(Tracker::entity(me, true)), None)),
            ),
            (
                Mem::WalkTarget,
                Some((bs::walk(Tracker::entity(me, false), speed, 2), None)),
            ),
        ]),
    );
}

impl Timer for TradeWithVillager {
    fn name(&self) -> &'static str {
        "TradeWithVillager"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        trade_valid(t)
    }

    fn start(&mut self, t: &mut Turn) {
        if let Some(o) = trade_target(t) {
            lock_gaze(t, o.reference);
        }
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        trade_valid(t)
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(o) = trade_target(t) else { return };
        if bs::distance_sq(t, &o) > 5.0 {
            return;
        }
        lock_gaze(t, o.reference);
        gossip(t, &o);
        share_food(t, &o);
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(Mem::InteractionTarget);
    }
}

/// `Villager.gossip(level, other, now)`: once in 1200 ticks for both, they
/// share gossip (reputations wait) and it asks for a golem (five must
/// agree).
fn gossip(t: &mut Turn, o: &Seen) {
    let now = t.level.time;
    let mine = t.mem_int(Mem::LastGossip).unwrap_or(0);
    let theirs = match t.sensing.entity(&o.reference) {
        Some(Entity::Mob(m)) => brain::sensed_memory(m.extra.memories.as_ref(), Mem::LastGossip)
            .and_then(Value::as_int)
            .unwrap_or(0),
        _ => 0,
    };
    if (now < mine || now >= mine + 1200) && (now < theirs || now >= theirs + 1200) {
        // `transferFrom(target.gossips, random, 10)` (VMC-044c1).
        let source = match t.sensing.entity(&o.reference) {
            Some(Entity::Mob(m)) => {
                Gossips::of(m.extra.data.as_ref().and_then(|d| d.get("gossips")))
            }
            _ => Gossips::default(),
        };
        let mut gossips = Gossips::of(t.data().get("gossips"));
        let drawn = gossips.transfer_from(&source, &mut t.random, 10);
        t.mob.body.data.set("gossips", gossips.value());
        if drawn > 0 {
            merchant::reprice(t.mob);
        }
        t.remember(Mem::LastGossip, MemValue::Int(now));
        remote(
            t,
            o.uuid(),
            Remember::set(Mem::LastGossip, MemValue::Int(now)),
        );
        if let Some(v) = villager(t) {
            v.spawn_golem_if_needed(t, 5);
        }
    }
}

/// `TradeWithVillager`'s throws (VMC-044c2): with food to spare (24
/// points) it throws half a stack of food to a farmer's or a hungry
/// villager's feet (a farmer always), a farmer half its wheat past 32, and
/// the items the other's profession asks for and its own does not.
fn share_food(t: &mut Turn, o: &Seen) {
    let facts = t.level.facts;
    let Some(other) = t.sensing.entity(&o.reference).and_then(|e| match e {
        Entity::Mob(m) => m.extra.data.clone(),
        _ => None,
    }) else {
        return;
    };
    let mine = profession(t.data());
    let farmer = mine == "minecraft:farmer";
    let to = o.position;
    if food::points(facts, t.data()) >= 24 && (farmer || food::points(facts, &other) < 12) {
        let food_item = |s: &Value| food::nutrition(facts, s).is_some();
        if let Some(stack) = food::half_stack(facts, &mut t.mob.body.data, food_item) {
            throw_item(t, stack, to);
        }
    }
    let wheat = facts.items.id("minecraft:wheat");
    let wheat_count: i32 = food::inventory(t.data())
        .iter()
        .flatten()
        .filter(|s| crate::mobs::living::items::item_id(s) == wheat)
        .map(crate::mobs::living::items::count)
        .sum();
    if farmer
        && wheat_count > 32
        && let Some(stack) = food::half_stack(facts, &mut t.mob.body.data, |s| {
            crate::mobs::living::items::item_id(s) == wheat
        })
    {
        throw_item(t, stack, to);
    }
    let requested = |p: &str| {
        facts
            .village
            .profession(p)
            .map(|p| p.requested.clone())
            .unwrap_or_default()
    };
    let own = requested(&mine);
    let theirs: Vec<String> = requested(&profession(&other))
        .into_iter()
        .filter(|i| !own.contains(i))
        .collect();
    let wanted = |s: &Value| {
        crate::mobs::living::items::item_id(s)
            .and_then(|id| facts.items.name(id))
            .is_some_and(|n| theirs.iter().any(|t| t == n))
    };
    if !theirs.is_empty()
        && food::inventory(t.data()).iter().flatten().any(&wanted)
        && let Some(stack) = food::half_stack(facts, &mut t.mob.body.data, wanted)
    {
        throw_item(t, stack, to);
    }
}

/// `InventoryCarrier.pickUpItem`: what fits of the item.
fn take_item(t: &mut Turn, index: usize) {
    let item = &t.sensing.items[index];
    let (uuid, id, count, components) = (item.uuid, item.item, item.count, item.components.clone());
    let stack = crate::mobs::living::items::new_stack(id, count, components);
    let facts = t.level.facts;
    let mut slots = food::inventory(t.data());
    if !food::can_add(facts, &slots, &stack) {
        return;
    }
    let left = food::add(facts, &mut slots, &stack);
    food::set_inventory(&mut t.mob.body.data, slots);
    let taken = count - left;
    t.effect(Effect::Pickup {
        item: uuid,
        count: taken,
    });
    // The item has that much less for the mobs after this one.
    t.sensing.items[index].count -= taken;
}

/// A change of its breeding partner its owner applies after the tick:
/// `{:event, n}`, `:eat_and_digest`, `{:age, n}`.
fn partner(t: &mut Turn, uuid: Uuid, change: Value) {
    t.effect(Effect::Merchant(Value::tuple([
        Value::atom("partner"),
        Value::Binary(uuid.to_vec()),
        change,
    ])));
}

/// `BehaviorUtils.throwItem(villager, stack, target)`: from 0.3 below its
/// eyes toward the target at 0.3 a tick, picked up after the default delay.
fn throw_item(t: &mut Turn, stack: Value, to: [f64; 3]) {
    let (at, velocity) = throw_vector(t, to);
    t.effect(Effect::Throw(Value::Tuple(vec![
        stack,
        Value::vec3(at),
        Value::vec3(velocity),
    ])));
}

/// Where `throwItem` throws from and at what motion.
fn throw_vector(t: &Turn, to: [f64; 3]) -> ([f64; 3], [f64; 3]) {
    let [x, y, z] = t.pos();
    let d = [to[0] - x, to[1] - y, to[2] - z];
    let length = (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).sqrt();
    let unit = if length < 1.0e-5 {
        [0.0; 3]
    } else {
        d.map(|v| v / length)
    };
    let speed = f(0.3);
    ([x, t.eye_y() - speed, z], unit.map(|v| v * speed))
}

/// `VillagerMakeLove`: with a breed target that can breed, both lock gazes
/// and walk together (events 18) for 275 to 324 ticks, hearts (event 12)
/// one tick in 35 within √5 blocks; then both eat and digest 12 food, and
/// with a free home bed it reaches within 48 blocks the baby (its type by
/// biome or a parent's, no profession, 6000 ticks before its parents may
/// breed again) is born where it stands with that bed; without one, angry
/// particles (event 13).
#[derive(Clone, Debug, PartialEq)]
struct MakeLove {
    birth: i64,
}

fn breed_target(t: &Turn) -> Option<Seen> {
    t.remembered(Mem::BreedTarget)
}

fn breeding_possible(t: &mut Turn) -> bool {
    let Some(v) = villager(t) else { return false };
    let villager_type = v.villager;
    let Some(target) = breed_target(t).filter(|e| e.type_id == Some(villager_type)) else {
        return false;
    };
    let facts = t.level.facts;
    let theirs = match t.sensing.entity(&target.reference) {
        Some(Entity::Mob(m)) => m
            .extra
            .data
            .as_ref()
            .is_some_and(|d| food::can_breed(facts, d)),
        _ => false,
    };
    target.alive
        && crate::mobs::ai::brain::sensors::visible_contains(t, &target.reference)
        && food::can_breed(facts, t.data())
        && theirs
}

impl Timer for MakeLove {
    fn name(&self) -> &'static str {
        "VillagerMakeLove"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        breeding_possible(t)
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.level.time <= self.birth && breeding_possible(t)
    }

    fn start(&mut self, t: &mut Turn) {
        let Some(target) = breed_target(t) else {
            return;
        };
        lock_gaze(t, target.reference);
        partner(
            t,
            target.uuid(),
            Value::tuple([Value::atom("event"), Value::Int(18)]),
        );
        t.effect(Effect::Event(18));
        let duration = 275 + t.int(50) as i64;
        self.birth = t.level.time + duration;
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = breed_target(t) else {
            return;
        };
        if bs::distance_sq(t, &target) > 5.0 {
            return;
        }
        lock_gaze(t, target.reference);
        if t.level.time >= self.birth {
            food::eat_and_digest(t.level.facts, &mut t.mob.body.data);
            partner(t, target.uuid(), Value::atom("eat_and_digest"));
            self.give_birth(t, &target);
        } else if t.int(35) == 0 {
            partner(
                t,
                target.uuid(),
                Value::tuple([Value::atom("event"), Value::Int(12)]),
            );
            t.effect(Effect::Event(12));
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(Mem::BreedTarget);
    }
}

impl MakeLove {
    fn give_birth(&mut self, t: &mut Turn, target: &Seen) {
        let Some(bed) = self.vacant_bed(t) else {
            partner(
                t,
                target.uuid(),
                Value::tuple([Value::atom("event"), Value::Int(13)]),
            );
            t.effect(Effect::Event(13));
            return;
        };
        // `getBreedOffspring`: its type by the biome where it stands (half
        // the time), else its own or its partner's.
        let roll = t.double();
        let mine = string(t.data(), "villager_type");
        let theirs = match t.sensing.entity(&target.reference) {
            Some(Entity::Mob(m)) => m.extra.data.as_ref().map(|d| string(d, "villager_type")),
            _ => None,
        }
        .unwrap_or_else(|| mine.clone());
        let villager_type = if roll < 0.5 {
            biome_type(t)
        } else if roll < 0.75 {
            mine
        } else {
            theirs
        };
        t.mob.body.data.set("age", Value::Int(6000));
        partner(
            t,
            target.uuid(),
            Value::tuple([Value::atom("age"), Value::Int(6000)]),
        );
        let Some(v) = villager(t) else { return };
        let mut data = FamilyData::new(Villager::data_of()).unwrap_or_else(FamilyData::empty);
        data.set("villager_type", Value::Binary(villager_type.into_bytes()));
        data.set("finalized", Value::bool(true));
        data.set("age", Value::Int(-24000));
        data.set("home_bed", Value::ivec3(bed.map(i64::from)));
        let fields = data
            .fields()
            .iter()
            .map(|(k, v)| (Value::Atom(k.clone()), v.clone()))
            .collect();
        t.effect(Effect::Offspring {
            type_id: v.villager,
            data: Value::Map(Map::from_pairs(fields).unwrap_or_default()),
            at: t.pos(),
        });
    }

    /// `takeVacantBed`: the first home bed with room within 48 blocks whose
    /// path it reaches.
    fn vacant_bed(&mut self, t: &mut Turn) -> Option<[i32; 3]> {
        let home = "minecraft:home";
        let range = t
            .level
            .facts
            .village
            .poi_types
            .get(home)
            .map_or(1, |p| p.valid_range);
        let candidates = pois::in_range(t.level, &[home], t.block(), 48, Occupancy::HasSpace);
        for (_, pos) in candidates {
            if navigation::path_to_any(t, vec![pos], range).is_some_and(|p| p.reached) {
                pois::take(t.level, pos);
                return Some(pos);
            }
        }
        None
    }
}

/// `WorkAtPoi`.
#[derive(Clone, Debug, PartialEq)]
struct WorkAtPoi {
    last_check: i64,
    /// A farmer's is `WorkAtComposter`.
    farmer: bool,
}

fn near_job_site(t: &Turn) -> bool {
    t.mem_global(Mem::JobSite)
        .is_some_and(|g| g.dimension == t.level.dimension && bs::near_center(g.pos, t.pos(), 1.73))
}

impl Timer for WorkAtPoi {
    fn name(&self) -> &'static str {
        if self.farmer {
            "WorkAtComposter"
        } else {
            "WorkAtPoi"
        }
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let now = t.level.time;
        if now - self.last_check < 300 {
            return false;
        }
        if t.level_int(2) != 0 {
            return false;
        }
        self.last_check = now;
        near_job_site(t)
    }

    fn start(&mut self, t: &mut Turn) {
        let Some(g) = t.mem_global(Mem::JobSite) else {
            return;
        };
        let now = t.level.time;
        t.remember(Mem::LastWorkedAtPoi, MemValue::Int(now));
        t.remember(Mem::LookTarget, MemValue::Tracker(Tracker::block(g.pos)));
        // `playWorkSound` (a nitwit's or an unemployed one's is none).
        let sound = t
            .level
            .facts
            .village
            .profession(&profession(t.data()))
            .and_then(|p| p.work_sound.clone())
            .and_then(|s| t.level.facts.sounds.id(&s));
        if let Some(id) = sound {
            think::make_sound(t, id);
        }
        // `useWorkstation` (VMC-043n2).
        if self.farmer {
            farming::use_composter(t, g.pos);
        }
        // `shouldRestock` and `restock` (VMC-044b3); offers it would have
        // made first are drawn by its owner after its turn.
        let (now, day) = (t.level.time, t.level.day / 24000);
        match merchant::should_restock(t.mob, now, day) {
            merchant::Restock::Yes => merchant::restock(t.mob, now),
            merchant::Restock::Wanted { demand_updates } => {
                t.effect(Effect::Merchant(Value::tuple([
                    Value::atom("offers_wanted"),
                    Value::Binary(t.uuid.to_vec()),
                    Value::Int(demand_updates),
                ])))
            }
            merchant::Restock::No => {}
        }
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        t.has(Mem::JobSite) && near_job_site(t)
    }
}

/// `PlayTagWithOtherKids`: now and then a baby chased by another it sees
/// runs to a place in the village; one that is not joins the chase after the
/// kid the fewest (one to five) are after, or chases the first it sees.
#[derive(Clone, Debug, PartialEq)]
struct PlayTag;

/// How many of the `kids` chase each other mob, in the order vanilla's
/// `HashMap` walks them (by entity id through its table).
fn chased(t: &Turn, kids: &[Ref]) -> Vec<(Ref, usize)> {
    let mut chased: Vec<(Ref, usize)> = Vec::new();
    for target in kids.iter().filter_map(|k| chasing(t, k)) {
        match chased.iter_mut().find(|(r, _)| *r == target) {
            Some((_, n)) => *n += 1,
            None => chased.push((target, 1)),
        }
    }
    let mut table = 16;
    while chased.len() * 4 > table * 3 {
        table *= 2;
    }
    let place = |r: &Ref| {
        let id = t.entity(Some(r)).map_or(0, |e| e.id) as u32;
        (id ^ (id >> 16)) as usize & (table - 1)
    };
    chased.sort_by_key(|(r, _)| place(r));
    chased
}

/// Whom a sensed villager interacts with.
fn chasing(t: &Turn, kid: &Ref) -> Option<Ref> {
    let Some(Entity::Mob(m)) = t.sensing.entity(kid) else {
        return None;
    };
    brain::ref_of(brain::sensed_memory(
        m.extra.memories.as_ref(),
        Mem::InteractionTarget,
    )?)
}

impl Trigger for PlayTag {
    fn name(&self) -> &'static str {
        "PlayTagWithOtherKids"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::VisibleVillagerBabies, Cond::Present),
            (Mem::WalkTarget, Cond::Absent),
            (Mem::LookTarget, Cond::Registered),
            (Mem::InteractionTarget, Cond::Registered),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        if t.level_int(10) != 0 {
            return false;
        }
        let kids = t.mem_refs(Mem::VisibleVillagerBabies);
        let me = mob_ref(t.uuid);
        if kids.iter().any(|k| chasing(t, k) == Some(me)) {
            for _ in 0..10 {
                let to = random_pos::land(t, 20, 8);
                if let Some(to) = to.filter(|&p| pois::village(t.level, fmath::block(p))) {
                    t.remember(Mem::WalkTarget, poi::walk_point(to, 0.6, 0));
                    break;
                }
            }
            return true;
        }
        // The first of the least chased (`sorted` is stable).
        let least = chased(t, &kids)
            .into_iter()
            .filter(|&(_, n)| n <= 5)
            .min_by_key(|&(_, n)| n)
            .map(|(r, _)| r);
        if let Some(kid) = least.or_else(|| kids.first().copied()) {
            t.remember(Mem::InteractionTarget, MemValue::Ref(kid));
            bs::look_at_entity(t, kid);
            bs::walk_to_entity(t, kid, f(0.6), 1);
        }
        true
    }
}

/// `SocializeAtBell`: near the bell, now and then, a villager it sees.
#[derive(Clone, Debug, PartialEq)]
struct SocializeAtBell;

impl Trigger for SocializeAtBell {
    fn name(&self) -> &'static str {
        "SocializeAtBell"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[
            (Mem::WalkTarget, Cond::Registered),
            (Mem::LookTarget, Cond::Registered),
            (Mem::MeetingPoint, Cond::Present),
            (Mem::NearestVisibleLivingEntities, Cond::Present),
            (Mem::InteractionTarget, Cond::Absent),
        ])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let n = t.level_int(100);
        let Some(g) = t.mem_global(Mem::MeetingPoint) else {
            return false;
        };
        if n != 0 || g.dimension != t.level.dimension || !bs::near_center(g.pos, t.pos(), 4.0) {
            return false;
        }
        let Some(v) = villager(t) else { return false };
        let ty = v.villager;
        let any =
            crate::mobs::ai::brain::sensors::visible_closest(t, |_, e| e.type_id() == Some(ty));
        if any.is_none() {
            return false;
        }
        let near = crate::mobs::ai::brain::sensors::visible_closest(t, |t, e| {
            e.type_id() == Some(ty) && t.distance_sq(e.position()) <= 32.0
        });
        if let Some(m) = near {
            let r = m.reference;
            t.remember(Mem::InteractionTarget, MemValue::Ref(r));
            bs::look_at_entity(t, r);
            bs::walk_to_entity(t, r, f(0.3), 1);
        }
        true
    }
}

/// `InsideBrownianWalk`: under a roof, a random neighbouring block it can
/// stand on under it too.
#[derive(Clone, Debug, PartialEq)]
struct BrownianWalk {
    speed: f64,
    /// `Collections.shuffle`'s own random.
    random: LegacyRandom,
}

impl Trigger for BrownianWalk {
    fn name(&self) -> &'static str {
        "InsideBrownianWalk"
    }

    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::WalkTarget, Cond::Absent)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let [x, y, z] = t.block();
        if t.level.sky([x, y, z]) {
            return false;
        }
        let mut cells = Vec::with_capacity(27);
        for dz in -1..=1 {
            for dy in -1..=1 {
                for dx in -1..=1 {
                    cells.push([x + dx, y + dy, z + dz]);
                }
            }
        }
        for i in (1..cells.len()).rev() {
            let j = self.random.int(i as i32 + 1) as usize;
            cells.swap(i, j);
        }
        let target = cells.into_iter().find(|&c| {
            !t.level.sky(c)
                && t.level
                    .block(c)
                    .is_some_and(|s| t.level.state_flag(s, crate::mobs::level::STURDY_UP))
        });
        if let Some(c) = target
            && t.level.fits(&t.bbox())
        {
            t.remember(
                Mem::WalkTarget,
                bs::walk(Tracker::block(c), f(self.speed), 0),
            );
        }
        true
    }
}

/// `SleepInBed`.
#[derive(Clone, Debug, PartialEq)]
struct Sleep {
    next: i64,
}

impl Timer for Sleep {
    fn name(&self) -> &'static str {
        "SleepInBed"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let Some(home) = t.mem_global(Mem::Home) else {
            return false;
        };
        let now = t.level.time;
        let woken = t.mem_int(Mem::LastWoken).is_some_and(|at| {
            let d = now - at;
            d > 0 && d < 100
        });
        let bed = t.level.block(home.pos);
        home.dimension == t.level.dimension
            && !woken
            && bs::near_center(home.pos, t.pos(), 2.0)
            && bed.is_some_and(|s| poi::sleeps_on(t, s) && !poi::occupied(t, s))
    }

    fn start(&mut self, t: &mut Turn) {
        if t.level.time <= self.next {
            return;
        }
        let Some(home) = t.mem_global(Mem::Home) else {
            return;
        };
        if let Some(MemValue::Globals(doors)) = t.memory(Mem::DoorsToClose) {
            let doors = doors.clone();
            bs::close_doors(t, None, None, doors);
        }
        let slept = villager(t).is_some_and(|v| v.start_sleeping(t, home.pos));
        if slept {
            let now = t.level.time;
            t.remember(Mem::LastSlept, MemValue::Int(now));
        }
        t.forget(Mem::WalkTarget);
        t.forget(Mem::CantReachWalkTargetSince);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        match t.mem_global(Mem::Home) {
            Some(home) => {
                t.active(Activity::Rest)
                    && t.y() > home.pos[1] as f64 + 0.4
                    && bs::near_center(home.pos, t.pos(), 1.14)
            }
            None => false,
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        if sleeping(t.data()).is_some() {
            self.next = t.level.time + 40;
            if let Some(v) = villager(t) {
                v.stop_sleeping(t);
            }
        }
    }
}

/// `JumpOnBed`.
#[derive(Clone, Debug, PartialEq)]
struct JumpOnBed {
    speed: f64,
    bed: Option<[i32; 3]>,
    reach: i32,
    jumps: i32,
    cooldown: i32,
}

fn jump_on_bed(speed: f64) -> Box<dyn Behavior> {
    b::forever(
        Conds::new(&[
            (Mem::NearestBed, Cond::Present),
            (Mem::WalkTarget, Cond::Absent),
        ]),
        JumpOnBed {
            speed: f(speed),
            bed: None,
            reach: 0,
            jumps: 0,
            cooldown: 0,
        },
    )
}

fn jumpable(t: &Turn, pos: [i32; 3]) -> bool {
    let facts = t.level.facts;
    t.level.block(pos).is_some_and(|s| {
        facts.blocks.block_id(s).is_some_and(|b| {
            facts.tags.has(
                "minecraft:block",
                "minecraft:villager_babies_can_jump_on_bed",
                b as i32,
            )
        })
    })
}

fn over_bed(t: &Turn) -> bool {
    let [x, y, z] = t.block();
    jumpable(t, [x, y, z]) || jumpable(t, [x, y - 1, z])
}

impl Timer for JumpOnBed {
    fn name(&self) -> &'static str {
        "JumpOnBed"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        baby(t.data()) && (over_bed(t) || t.has(Mem::NearestBed))
    }

    fn start(&mut self, t: &mut Turn) {
        let Some(bed) = t.mem_pos(Mem::NearestBed) else {
            return;
        };
        let n = t.level_int(4);
        t.remember(
            Mem::WalkTarget,
            bs::walk(Tracker::block(bed), self.speed, 0),
        );
        self.bed = Some(bed);
        self.reach = 100;
        self.jumps = 3 + n;
        self.cooldown = 0;
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        let over = over_bed(t);
        baby(t.data())
            && self.bed.is_some_and(|b| jumpable(t, b))
            && !(!over && self.reach <= 0)
            && !(over && self.jumps <= 0)
    }

    fn tick(&mut self, t: &mut Turn) {
        if !over_bed(t) {
            self.reach -= 1;
        } else if self.cooldown > 0 {
            self.cooldown -= 1;
        } else if jumpable(t, t.block()) {
            self.jumps -= 1;
            self.cooldown = 5;
            t.jump();
        }
    }

    fn stop(&mut self, _t: &mut Turn) {
        self.bed = None;
        self.reach = 0;
        self.jumps = 0;
        self.cooldown = 0;
    }
}

// ## The mob

impl Hooks for Villager {
    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }

    /// `getVoicePitch`: a baby's is higher.
    fn voice(&self, _type_id: u16, data: &FamilyData) -> f32 {
        if baby(data) { 1.5 } else { 1.0 }
    }
}

impl Family for Villager {
    /// `Villager.setLastHurtByMob` (VMC-044c1): gossip about the living
    /// entity that hurt it (`VILLAGER_HURT`), and angry particles for a
    /// player.
    fn hurt(
        &self,
        body: &mut Body,
        hit: &crate::mobs::combat::Hit,
        events: &mut Vec<crate::mobs::combat::Event>,
    ) {
        if let Some(a) = &hit.attacker {
            merchant::gossip_event(&mut body.data, &a.uuid, GossipType::MinorNegative, 25);
            if a.player && crate::mobs::living::mob::alive(&body.mob) {
                events.push(crate::mobs::combat::Event::Entity(13));
            }
        }
    }

    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Villager::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn voice(&self, body: &Body) -> f32 {
        Hooks::voice(self, 0, &body.data)
    }

    /// `Villager.BABY_DIMENSIONS`: a baby's 0.49 by 0.98, its eyes at 0.63.
    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        baby(&body.data).then_some([0.49, 0.98, 0.63])
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let d = &body.data;
        let type_id = |name: &str| self.type_ids.get(name).copied().unwrap_or(0) as i64;
        let profession_id = |name: &str| {
            self.profession_ids
                .iter()
                .find(|(n, _)| n == name)
                .map_or(0, |&(_, id)| id) as i64
        };
        vec![
            value("ageable_baby", Value::bool(baby(d)), Value::bool(false)),
            value(
                "villager_unhappy",
                Value::Int(int(d, "unhappy")),
                Value::Int(0),
            ),
            value(
                "villager_data",
                Value::tuple([
                    Value::Int(type_id(&string(d, "villager_type"))),
                    Value::Int(profession_id(&profession(d))),
                    Value::Int(int(d, "level")),
                ]),
                Value::tuple([
                    Value::Int(type_id("minecraft:plains")),
                    Value::Int(0),
                    Value::Int(1),
                ]),
            ),
            value(
                "villager_data_finalized",
                Value::bool(d.get("finalized").and_then(Value::as_bool).unwrap_or(false)),
                Value::bool(false),
            ),
        ]
    }
}

impl Kind for Villager {
    /// `AbstractVillager.canShearEquipment`.
    fn shearable(&self, _body: &Body) -> bool {
        false
    }

    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Villager"
    }

    /// `getBreedOffspring` with itself: half the time its biome's type, else
    /// its own.
    fn egg_baby(&self, t: &mut Turn) -> Option<Body> {
        let mut body = crate::mobs::kinds::fresh_like(t)?;
        let villager_type = if t.double() < 0.5 {
            biome_type(t)
        } else {
            string(t.data(), "villager_type")
        };
        body.data
            .set("villager_type", Value::Binary(villager_type.into_bytes()));
        body.data.set("finalized", Value::bool(true));
        body.data.set("age", Value::Int(-24_000));
        Some(body)
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    /// A brain mob registers no goals.
    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    /// Its constructor: `setCanOpenDoors`, `setCanFloat`,
    /// `setRequiredPathLength(48)`.
    fn navigation(&self, _type_id: u16) -> NavSpec {
        NavSpec {
            can_open_doors: true,
            can_float: true,
            required_length: Some(48),
            ..NavSpec::default()
        }
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Villager::data_of()
    }
}
