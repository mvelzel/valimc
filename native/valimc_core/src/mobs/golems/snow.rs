//! Snow golems (vanilla's `SnowGolem`, VMC-043m1).
//!
//! - **Fights**: any monster it sees within its follow range is its target;
//!   within ten blocks it throws a snowball a second (`RangedAttackGoal`),
//!   which pushes and angers but harms only blazes.
//! - **Snow**: while mobs may grief, it leaves a layer of snow in each of
//!   the four cells about its feet that is air and can hold one.
//! - **Melts** where its biome or dimension says so (`vitals::melt`) and in
//!   water and rain (the hostile facts' `water_sensitive`).
//! - **Pumpkin**: shears take it off, which drops it.

use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goal::{LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    LookAtPlayer, MobTypes, NearestAttackableTarget, RandomLookAround, RandomStroll, RangedAttack,
    TargetKind,
};
use crate::mobs::ai::hooks::{Hooks, Tag};
use crate::mobs::ai::shapes;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Interaction, Outcome};
use crate::mobs::kinds::{Kind, Registered, Registration};
use crate::mobs::level::Level;
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::monsters::{fields, item, sound, stack, states, value};
use crate::mobs::term::{Atom, Map, Value};

pub const SNOW_GOLEM: &str = "minecraft:snow_golem";

const ENEMY: Tag = 1;
const THROW: Tag = 2;

/// `Direction.UP`.
const UP: usize = 1;

/// The snow golem family.
pub struct SnowGolem {
    types: [&'static str; 1],
    snowball: i32,
    shears: i32,
    shoot: i32,
    shear: i32,
    /// A snow layer's states, one layer first and a whole block last.
    snow: (u16, u16),
}

impl SnowGolem {
    pub fn new(facts: &MobFacts) -> Result<SnowGolem, String> {
        let snow = states(facts, "minecraft:snow")?;
        Ok(SnowGolem {
            types: [SNOW_GOLEM],
            snowball: item(facts, "minecraft:snowball")?,
            shears: item(facts, "minecraft:shears")?,
            shoot: sound(facts, "minecraft:entity.snow_golem.shoot")?,
            shear: sound(facts, "minecraft:entity.snow_golem.shear")?,
            snow: (snow[0], snow[snow.len() - 1]),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[("pumpkin", Value::bool(true))])
    }

    /// `performRangedAttack`: a snowball from its eyes at the target's, a
    /// little higher the farther it is.
    fn throw(&self, t: &mut Turn, target: &Seen) {
        let from = [t.x(), t.eye_y() - 0.10000000149011612, t.z()];
        let xd = target.x() - from[0];
        let yd = target.eye_y() - f(1.1);
        let zd = target.z() - from[2];
        let lift = (xd * xd + zd * zd).sqrt() * f(0.2);
        let info = Map::from_atoms([
            ("stack", stack(self.snowball)),
            ("from", Value::vec3(from)),
            ("direction", Value::vec3([xd, yd + lift - from[1], zd])),
            ("velocity", Value::Float(1.6)),
            ("uncertainty", Value::Float(12.0)),
        ]);
        t.effect(Effect::Launch("minecraft:snowball", Value::Map(info)));
        let roll = t.float();
        let pitch = f(f(0.4) / f(f(roll * f(0.4)) + f(0.8)));
        t.sound_id(self.shoot, 1.0, pitch);
    }

    /// `SnowLayerBlock.canSurvive`.
    fn holds_snow(&self, level: &Level, cell: [i32; 3]) -> bool {
        let below = [cell[0], cell[1] - 1, cell[2]];
        let Some(state) = level.block(below) else {
            return false;
        };
        let block = level.facts.blocks.block_id(state).unwrap_or(0);
        let tagged = |tag| level.facts.block_tag(block, tag);
        !tagged("minecraft:cannot_support_snow_layer")
            && (tagged("minecraft:support_override_snow_layer")
                || state == self.snow.1
                || shapes::face_full(level, below, UP))
    }

    fn pumpkin(data: &FamilyData) -> bool {
        data.get("pumpkin").and_then(Value::as_bool).unwrap_or(true)
    }
}

impl Hooks for SnowGolem {
    fn perform(&self, t: &mut Turn, tag: Tag, target: &Seen, _power: f64) {
        if tag == THROW {
            self.throw(t, target);
        }
    }

    fn mob_type(&self, level: &Level, tag: Tag, type_id: u16) -> bool {
        tag == ENEMY && level.facts.entities.get(type_id).is_some_and(|e| e.enemy)
    }
}

impl Family for SnowGolem {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(SnowGolem::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let flags = if SnowGolem::pumpkin(&body.data) {
            16
        } else {
            0
        };
        vec![value("snow_golem_flags", Value::Int(flags), Value::Int(16))]
    }
}

impl Kind for SnowGolem {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.SnowGolem"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered {
            goals: vec![
                Registration::new(
                    1,
                    "RangedAttackGoal",
                    MOVE | LOOK,
                    RangedAttack::new(1.25, 20, 20, 10.0, THROW),
                ),
                Registration::new(
                    2,
                    "WaterAvoidingRandomStrollGoal",
                    MOVE,
                    RandomStroll::new(
                        1.0,
                        StrollOptions {
                            water_avoiding: true,
                            probability: 1.0000001e-5,
                            ..StrollOptions::default()
                        },
                    ),
                ),
                Registration::new(
                    3,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(6.0, 0.02, false, None),
                ),
                Registration::new(
                    4,
                    "RandomLookAroundGoal",
                    MOVE | LOOK,
                    RandomLookAround::new(),
                ),
            ],
            targets: vec![Registration::new(
                1,
                "NearestAttackableTargetGoal",
                TARGET,
                NearestAttackableTarget::new(
                    TargetKind::Mob,
                    Some(MobTypes::Family(ENEMY)),
                    true,
                    TargetOptions::default(),
                ),
            )],
        }
    }

    fn leashable(&self) -> bool {
        true
    }

    /// Dying, it still leaves its snow.
    fn dying(&self) -> bool {
        true
    }

    fn still(&self) -> bool {
        true
    }

    /// `aiStep` after the move: the snow about its feet.
    fn after_ai(&self, t: &mut Turn) {
        if !t.level.rules.mob_griefing {
            return;
        }
        let y = t.y().floor() as i32;
        let mut laid: Vec<[i32; 3]> = Vec::new();
        for i in 0..4 {
            let x = (t.x() + (i % 2 * 2 - 1) as f64 * 0.25).floor() as i32;
            let z = (t.z() + (i / 2 % 2 * 2 - 1) as f64 * 0.25).floor() as i32;
            let cell = [x, y, z];
            if !laid.contains(&cell) && t.level.air(cell) && self.holds_snow(t.level, cell) {
                laid.push(cell);
            }
        }
        for cell in laid {
            t.effect(Effect::PlaceBlock {
                cell,
                state: self.snow.0,
            });
        }
    }

    /// `mobInteract`: shears take its pumpkin.
    fn interact(&self, i: &mut Interaction) -> Outcome {
        if i.request.item_id() != Some(self.shears) || !SnowGolem::pumpkin(&i.mob.body.data) {
            return Outcome::Pass;
        }
        let height = i.dimensions()[2];
        let outcome = i.shear(self.shear, "minecraft:shearing/snow_golem", height);
        i.mob.body.data.set("pumpkin", Value::bool(false));
        outcome
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        SnowGolem::data_of()
    }
}
