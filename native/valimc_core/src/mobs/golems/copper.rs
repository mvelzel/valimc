//! Copper golems (vanilla's `CopperGolem` and `CopperGolemAi`, VMC-043m2).
//!
//! - **Weathers**: every seven hours or so of play it takes a stage of
//!   oxidation; fully oxidized, it stands still for good as a statue in the
//!   air it is in. Honeycomb waxes it, an axe takes the wax or a stage off,
//!   and so does lightning.
//! - **Thinks** with a small brain: panic, doors, looking at players,
//!   short strolls while it rests between two searches for a chest.
//! - **Carries** items from copper chests to others (`carry`).
//! - **Holds**: an empty hand takes what it carries, shears the poppy an
//!   iron golem gave it.

use crate::mobs::ai::brain::behavior as b;
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Test};
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Sensor,
};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goals::panic::CAUSES;
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::turn::Turn;
use crate::mobs::ai::{leash, spawn};
use crate::mobs::brains::animal;
use crate::mobs::combat::{Event, Family, Hit, SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::golems::carry::{Carry, ChestStates};
use crate::mobs::kinds::interact::{Done, Drop, Hand, InteractEvent, Interaction, Launch, Outcome};
use crate::mobs::kinds::{Kind, NavSpec, Registered};
use crate::mobs::living::items;
use crate::mobs::model::{Body, FamilyData, NativeMob, Slot};
use crate::mobs::monsters::{fields, int, item, item_tag, sound, states, value};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::Uuid;
use crate::mobs::term::{Atom, Value};
use std::any::Any;
use std::sync::Arc;

pub const COPPER_GOLEM: &str = "minecraft:copper_golem";

/// The slot of its antenna, where it wears a poppy (`EQUIPMENT_SLOT_ANTENNA`).
pub const ANTENNA: Slot = Slot::Saddle;

/// `IGNORE_WEATHERING_TICK`: waxed.
const WAXED: i64 = -2;
/// `UNSET_WEATHERING_TICK`: its next stage's time is still to be drawn.
const UNSET: i64 = -1;
/// The ticks between two stages.
const STAGE: (i64, i64) = (504_000, 552_000);
const OXIDIZED: i64 = 3;
/// `TURN_TO_STATUE_CHANCE`.
const STATUE: f32 = 0.0058;

/// `levelEvent`s of waxing, taking wax off and scraping.
const WAX_ON: i32 = 3003;
const WAX_OFF: i32 = 3004;
const SCRAPE: i32 = 3005;

/// The copper golem family.
pub struct CopperGolem {
    types: [&'static str; 1],
    honeycomb: i32,
    shears: i32,
    axes: Vec<i32>,
    /// `#shearable_from_copper_golem`.
    shearable: Vec<i32>,
    wax_on: i32,
    scrape: i32,
    shear: i32,
    /// An oxidized statue's states by pose, then facing as `STATUE_TURNS`.
    statues: [[u16; 4]; 4],
    chests: Arc<ChestStates>,
}

const POSES: [&str; 4] = ["standing", "sitting", "running", "star"];
/// `Direction.fromYRot`: by its yaw in quarter turns.
const STATUE_TURNS: [&str; 4] = ["south", "west", "north", "east"];

impl CopperGolem {
    pub fn new(facts: &MobFacts) -> Result<CopperGolem, String> {
        let statue = "minecraft:oxidized_copper_golem_statue";
        let mut statues = [[0; 4]; 4];
        for state in states(facts, statue)? {
            let is =
                |property: &str, value: &str| facts.blocks.property(state, property) == Some(value);
            let pose = POSES.iter().position(|p| is("copper_golem_pose", p));
            let turn = STATUE_TURNS.iter().position(|d| is("facing", d));
            if let (Some(pose), Some(turn), false) = (pose, turn, is("waterlogged", "true")) {
                statues[pose][turn] = state;
            }
        }
        if statues.iter().flatten().any(|&s| s == 0) {
            return Err("no copper golem statue".into());
        }
        Ok(CopperGolem {
            types: [COPPER_GOLEM],
            honeycomb: item(facts, "minecraft:honeycomb")?,
            shears: item(facts, "minecraft:shears")?,
            axes: item_tag(facts, "minecraft:axes"),
            shearable: item_tag(facts, "minecraft:shearable_from_copper_golem"),
            wax_on: sound(facts, "minecraft:item.honeycomb.wax_on")?,
            scrape: sound(facts, "minecraft:item.axe.scrape")?,
            shear: sound(facts, "minecraft:entity.copper_golem.shear")?,
            statues,
            chests: Arc::new(ChestStates::new(facts)?),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[
            ("weather", Value::Int(0)),
            ("next_weather", Value::Int(UNSET)),
            ("state", Value::Int(0)),
        ])
    }

    /// `updateWeathering`, by the level's random and time.
    fn weather(&self, t: &mut Turn) {
        let next = int(t.data(), "next_weather");
        if next == WAXED {
            return;
        }
        let now = t.level.time;
        let draw =
            |t: &mut Turn| STAGE.0 + spawn::level_int(t, (STAGE.1 - STAGE.0 + 1) as i32) as i64;
        if next == UNSET {
            let at = now + draw(t);
            t.mob.body.data.set("next_weather", Value::Int(at));
            return;
        }
        let stage = int(t.data(), "weather");
        if stage < OXIDIZED {
            if now >= next {
                let at = if stage + 1 == OXIDIZED {
                    0
                } else {
                    next + draw(t)
                };
                t.mob.body.data.set("weather", Value::Int(stage + 1));
                t.mob.body.data.set("next_weather", Value::Int(at));
            }
        } else if t.level.air(t.block()) && t.level.random.float() <= STATUE {
            self.stand(t);
        }
    }

    /// `turnToStatue`: the block, what it wears and was given, its lead.
    fn stand(&self, t: &mut Turn) {
        let pose = t.int(POSES.len() as i32) as usize;
        let turn = (t.yaw() / 90.0 + 0.5).floor() as i64 & 3;
        let cell = t.block();
        t.effect(Effect::Statue {
            cell,
            state: self.statues[pose][turn as usize],
        });
        for slot in Slot::ALL {
            let mob = &mut t.mob.body.mob;
            if mob.drop_chances.get(slot).is_some_and(|c| c > 1.0)
                && let Some(stack) = mob.equipment.get(slot).cloned()
            {
                mob.equipment.set(slot, None);
                t.effect(Effect::Drop(stack));
            }
        }
        t.effect(Effect::Discard);
        t.play("minecraft:entity.copper_golem_become_statue", 1.0, 1.0);
        if t.mob.body.mob.leash.is_some() {
            leash::drop(t);
        }
    }

    /// A stage younger with its time to draw anew; false when it has none.
    fn younger(data: &mut FamilyData) -> bool {
        let stage = int(data, "weather");
        if stage > 0 {
            data.set("weather", Value::Int(stage - 1));
            data.set("next_weather", Value::Int(UNSET));
        }
        stage > 0
    }
}

/// `CopperGolemOxidationLevels`: its sound `kind` at the stage in `data`.
fn voiced(data: &FamilyData, kind: &str) -> String {
    let stage = match int(data, "weather") {
        2 => "_weathered",
        3 => "_oxidized",
        _ => "",
    };
    format!("minecraft:entity.copper_golem{stage}.{kind}")
}

fn done(hand: Hand, swing: bool, events: Vec<InteractEvent>) -> Done {
    Done {
        hand: Some(hand),
        swing,
        events,
        ..Done::default()
    }
}

impl Hooks for CopperGolem {
    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

impl Family for CopperGolem {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(CopperGolem::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let stage = Value::Int(int(&body.data, "weather"));
        let state = Value::Int(int(&body.data, "state"));
        vec![
            value("copper_golem_weather", stage, Value::Int(0)),
            value("copper_golem_state", state, Value::Int(0)),
        ]
    }

    /// `actuallyHurt`: it stops what it shows.
    fn hurt(&self, body: &mut Body, _hit: &Hit, _events: &mut Vec<Event>) {
        body.data.set("state", Value::Int(0));
    }

    fn sound(&self, body: &Body, which: SoundKind) -> Option<SoundRef> {
        let kind = match which {
            SoundKind::Hurt => "hurt",
            SoundKind::Death => "death",
        };
        Some(SoundRef::Name(voiced(&body.data, kind)))
    }
}

impl Kind for CopperGolem {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.CopperGolem"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    fn navigation(&self, _type_id: u16) -> NavSpec {
        NavSpec {
            can_open_doors: true,
            required_length: Some(48),
            ..NavSpec::default()
        }
    }

    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        t.play("minecraft:entity.copper_golem.spawn", 1.0, 1.0);
        spawn::mob(t, reason);
    }

    fn after_tick(&self, t: &mut Turn) {
        self.weather(t);
    }

    fn step_sound(&self, t: &mut Turn, _on: ([i32; 3], u16)) {
        let step = voiced(t.data(), "step");
        t.step_of(&step, 1.0, 1.0);
    }

    fn leashable(&self) -> bool {
        true
    }

    /// Dying, it still weathers.
    fn dying(&self) -> bool {
        true
    }

    fn still(&self) -> bool {
        true
    }

    /// `thunderHit` after its super: a stage off, unless wax keeps it.
    fn thunder(&self, _facts: &MobFacts, mob: &mut NativeMob, _events: &mut Vec<Event>) -> bool {
        if int(&mob.body.data, "next_weather") != WAXED {
            CopperGolem::younger(&mut mob.body.data);
        }
        false
    }

    fn interact(&self, i: &mut Interaction) -> Outcome {
        let Some(used) = i.request.item_id() else {
            return self.hand_over(i);
        };
        let equipment = &mut i.mob.body.mob.equipment;
        if used == self.shears {
            let worn = equipment.get(ANTENNA).cloned();
            return match worn {
                Some(stack)
                    if items::item_id(&stack).is_some_and(|n| self.shearable.contains(&n)) =>
                {
                    equipment.set(ANTENNA, None);
                    self.sheared(stack)
                }
                _ => Outcome::Pass,
            };
        }
        let data = &mut i.mob.body.data;
        let waxed = int(data, "next_weather") == WAXED;
        if used == self.honeycomb && !waxed {
            data.set("next_weather", Value::Int(WAXED));
            let events = vec![
                InteractEvent::Level(WAX_ON),
                InteractEvent::SoundBlock {
                    sound: self.wax_on,
                    source: "block",
                    volume: 1.0,
                    pitch: 1.0,
                },
            ];
            return Outcome::Done(done(Hand::Use(1), true, events));
        }
        if !self.axes.contains(&used) {
            return Outcome::Pass;
        }
        let event = if waxed {
            data.set("next_weather", Value::Int(UNSET));
            WAX_OFF
        } else if CopperGolem::younger(data) {
            SCRAPE
        } else {
            return Outcome::Pass;
        };
        let events = vec![
            InteractEvent::Sound {
                sound: self.scrape,
                source: "neutral",
                volume: 1.0,
                pitch: 1.0,
            },
            InteractEvent::Level(event),
        ];
        Outcome::Done(done(Hand::Wear(1), true, events))
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        CopperGolem::data_of()
    }
}

impl CopperGolem {
    /// `BehaviorUtils.throwItem`: what it holds, thrown to the player.
    fn hand_over(&self, i: &mut Interaction) -> Outcome {
        let Some(held) = i.mob.body.mob.equipment.get(Slot::Mainhand).cloned() else {
            return Outcome::Pass;
        };
        i.mob.body.mob.equipment.set(Slot::Mainhand, None);
        let eye = i.dimensions()[2];
        let from = i.mob.position;
        let to = i.request.feet.unwrap_or(from);
        let way: [f64; 3] = std::array::from_fn(|a| to[a] - from[a]);
        let length = way.iter().map(|v| v * v).sum::<f64>().sqrt();
        let scale = if length < 1.0e-5_f32 as f64 {
            0.0
        } else {
            f(0.3) / length
        };
        let drop = Drop {
            stack: held,
            offset: [0.0, eye - f(0.3), 0.0],
            launch: Launch::At(way.map(|v| v * scale)),
        };
        Outcome::Done(Done {
            drops: vec![drop],
            ..done(Hand::Keep, false, Vec::new())
        })
    }

    /// `shear`: the flower off its antenna.
    fn sheared(&self, stack: Value) -> Outcome {
        let events = vec![InteractEvent::Sound {
            sound: self.shear,
            source: "player",
            volume: 1.0,
            pitch: 1.0,
        }];
        Outcome::Done(Done {
            drops: vec![Drop {
                stack,
                offset: [0.0, 1.5, 0.0],
                launch: Launch::Own,
            }],
            ..done(Hand::Wear(1), false, events)
        })
    }
}

// ## Its brain

impl BrainFamily for CopperGolem {
    fn as_any(&self) -> &dyn Any {
        self
    }

    fn brain(
        &self,
        _facts: &MobFacts,
        _uuid: &Uuid,
        _data: &FamilyData,
        random: &mut LegacyRandom,
    ) -> Brain {
        let core = vec![
            animal::panic(1.5, CAUSES),
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            bs::interact_with_door(),
            animal::count_down(Mem::GazeCooldownTicks),
            animal::count_down(Mem::TransportItemsCooldownTicks),
        ];
        let rest = LegacyRandom::new(random.long());
        let idle = vec![
            (
                0,
                b::forever(
                    Conds::new(&[
                        (Mem::TransportItemsCooldownTicks, Cond::Absent),
                        (Mem::IsPanicking, Cond::Absent),
                    ]),
                    Carry::new(self.chests.clone()),
                ),
            ),
            (1, bs::look_sometimes(Pick::Player, 6.0, (40, 80))),
            (
                2,
                b::run_one(
                    vec![
                        (bs::stroll(1.0, 2, 2, Test::Always), 1),
                        (b::do_nothing(30, 60), 1),
                    ],
                    rest,
                    Conds::new(&[
                        (Mem::WalkTarget, Cond::Absent),
                        (Mem::TransportItemsCooldownTicks, Cond::Present),
                    ]),
                ),
            ),
        ];
        Brain::new(
            &[(Sensor::NearestLiving, 20), (Sensor::HurtBy, 20)],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::each(Activity::Idle, idle, Conds::NONE, &[]),
            ],
            random,
            Some(&[
                Mem::GazeCooldownTicks,
                Mem::IsPanicking,
                Mem::VisitedBlockPositions,
                Mem::UnreachableTransportBlockPositions,
            ]),
            &[],
        )
    }

    /// Its constructor's rest before it looks for a chest, of a random that
    /// vanilla never seeds.
    fn started(&self, t: &mut Turn) {
        if t.memories().is_none() {
            let rest = 60 + t.next_seed().rem_euclid(40);
            t.remember(Mem::TransportItemsCooldownTicks, MemValue::Int(rest));
        }
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Idle]);
    }

    fn ambient_sound(&self, _t: &mut Turn) -> Option<i32> {
        None
    }
}
