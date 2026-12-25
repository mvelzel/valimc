//! The mannequin (VMC-053r6, vanilla's `Mannequin`): a living entity in a
//! player's shape that is no mob. It has no mind and drops nothing it wears;
//! anything else living is hurt, pushed and dies as it does. What is its own:
//! whom it shows, the parts of the skin it hides, its main hand, its line of
//! text, and a pose that only its data sets, with a player's box.
//!
//! An immovable one is a body without AI (`Mob::no_ai`): both only keep it
//! from travelling.

use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::turn::Turn;
use crate::mobs::combat::{Family, Hit, Rules, SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, Registered};
use crate::mobs::living::facts::tag;
use crate::mobs::living::mob as living_mob;
use crate::mobs::model::{Body, FamilyData, Slot};
use crate::mobs::monsters::{fields, flag, int, value};
use crate::mobs::term::{Atom, Map, Value, NIL};

pub const MANNEQUIN: &str = "minecraft:mannequin";

/// `ALL_LAYERS`: every part of the skin shown.
const LAYERS: i64 = 127;

pub struct Mannequin;

fn text(s: &str) -> Value {
    Value::Binary(s.as_bytes().to_vec())
}

fn record<const N: usize>(pairs: [(&str, Value); N]) -> Value {
    let pairs = pairs.into_iter().map(|(k, v)| (text(k), v)).collect();
    Value::Map(Map::from_pairs(pairs).unwrap_or_default())
}

/// `ResolvableProfile.Static.EMPTY`, as an item's component holds it.
fn nobody() -> Value {
    let partial = record([
        ("name", NIL),
        ("id", NIL),
        ("properties", Value::List(Vec::new())),
    ]);
    record([
        ("profile", Value::tuple([Value::atom("right"), partial])),
        ("texture", NIL),
        ("cape", NIL),
        ("elytra", NIL),
        ("model", NIL),
    ])
}

/// `DEFAULT_DESCRIPTION`.
fn label() -> Value {
    let key = Value::tuple([
        Value::atom("string"),
        text("entity.minecraft.mannequin.label"),
    ]);
    Value::tuple([Value::atom("compound"), record([("translate", key)])])
}

fn pose(body: &Body) -> &str {
    if !living_mob::alive(&body.mob) {
        return "dying";
    }
    match body.data.get("pose") {
        Some(Value::Atom(pose)) => pose.as_str(),
        _ => "standing",
    }
}

impl Hooks for Mannequin {}

impl Family for Mannequin {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(fields(&[
            ("profile", nobody()),
            ("layers", Value::Int(LAYERS)),
            ("main_hand", Value::atom("right")),
            ("pose", Value::atom("standing")),
            ("description", NIL),
            ("hide_description", Value::bool(false)),
            ("invulnerable", Value::bool(false)),
        ]))
        .unwrap_or_else(FamilyData::empty)
    }

    fn mob(&self) -> bool {
        false
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let own = |key: &str| body.data.get(key).cloned().unwrap_or(NIL);
        let description = if flag(&body.data, "hide_description") {
            NIL
        } else {
            Some(own("description"))
                .filter(|text| !text.is_nil())
                .unwrap_or_else(label)
        };
        let immovable = Value::bool(body.mob.no_ai);
        vec![
            value("main_hand", own("main_hand"), Value::atom("right")),
            value(
                "skin_parts",
                Value::Int(int(&body.data, "layers")),
                Value::Int(0),
            ),
            value("mannequin_profile", own("profile"), nobody()),
            value("mannequin_immovable", immovable, Value::bool(false)),
            value("mannequin_description", description, label()),
        ]
    }

    /// `Avatar.POSES`.
    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        match pose(body) {
            "crouching" => Some([0.6, 1.5, 1.27]),
            "swimming" | "fall_flying" => Some([0.6, 0.6, 0.4]),
            "sleeping" => Some([0.2, 0.2, 0.2]),
            "dying" => Some([0.2, 0.2, 1.62]),
            _ => None,
        }
    }

    fn scale(&self, body: &Body, scale: f32) -> f32 {
        match pose(body) {
            "sleeping" | "dying" => 1.0,
            _ => scale,
        }
    }

    /// `isInvulnerableToBase` of one its data made invulnerable.
    fn ignores_with(&self, rules: &Rules, body: &Body, hit: &Hit) -> bool {
        flag(&body.data, "invulnerable")
            && !rules.living.is(hit.source, tag::BYPASSES_INVULNERABILITY)
            && !hit.attacker.as_ref().is_some_and(|a| a.creative)
    }

    /// `LivingEntity`'s.
    fn sound(&self, _body: &Body, which: SoundKind) -> Option<SoundRef> {
        let name = match which {
            SoundKind::Hurt => "minecraft:entity.generic.hurt",
            SoundKind::Death => "minecraft:entity.generic.death",
        };
        Some(SoundRef::Name(name.to_owned()))
    }
}

impl Kind for Mannequin {
    fn module(&self) -> &'static str {
        "Mannequin"
    }

    fn types(&self) -> &[&'static str] {
        &[MANNEQUIN]
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    /// It is no `Mob`: nothing is settled as it spawns.
    fn finalize(&self, _t: &mut Turn, _reason: &Atom) {}

    /// `setDescription`: what is hidden is kept nowhere.
    fn loaded(&self, _rules: &Rules, body: &mut Body) {
        if flag(&body.data, "hide_description") {
            body.data.set("description", NIL);
        }
    }

    /// `canBeSeenAsEnemy`: `isInvulnerable`.
    fn hidden(&self, body: &Body) -> bool {
        flag(&body.data, "invulnerable")
    }

    /// `canEquipWithDispenser`: `LivingEntity` has a use for every slot.
    fn dressed(&self, _body: &Body, _slot: Slot) -> Option<bool> {
        Some(true)
    }

    fn fresh_data(&self, type_id: u16) -> Vec<(Atom, Value)> {
        self.data(type_id).fields().to_vec()
    }
}
