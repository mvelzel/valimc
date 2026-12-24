//! A pig (`Valimc.Entity.Animals.Pig`): its goals (a carrot on a stick
//! tempts it too), its temperature and sound variants (`variants`, a baby's
//! own sounds) and its eating sound. A saddled one is steered with a carrot
//! on a stick (`steering`, VMC-046d1).

use super::{steering, variants, Animal, Eating, Species};
use crate::mobs::ai::goal::{JUMP, LOOK, MOVE};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::{
    Breed, Float, FollowParent, ItemTest, LookAtPlayer, Panic, RandomLookAround, RandomStroll,
    Tempt,
};
use crate::mobs::ai::turn::Turn;
use crate::mobs::combat::{SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{Interaction, Outcome};
use crate::mobs::kinds::{Registered, Registration};
use crate::mobs::model::{Body, FamilyData, NativeMob, Slot};
use crate::mobs::term::{Atom, Value};

pub struct Pig {
    variants: variants::Variants,
    carrot_on_a_stick: i32,
}

impl Pig {
    pub fn new(facts: &MobFacts) -> Result<Pig, String> {
        Ok(Pig {
            variants: variants::Variants::new(facts, "pig")?,
            carrot_on_a_stick: super::item(facts, "minecraft:carrot_on_a_stick")
                .ok_or("no carrot on a stick")?,
        })
    }
}

impl Species for Pig {
    const TYPE: &'static str = "minecraft:pig";
    const MODULE: &'static str = "Valimc.Entity.Animals.Pig";

    fn goals(&self, a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        Registered {
            goals: vec![
                Registration::new(0, "FloatGoal", JUMP, Float::new()),
                Registration::new(1, "PanicGoal", MOVE, Panic::new(1.25, None)),
                Registration::new(3, "BreedGoal", MOVE | LOOK, Breed::new(1.0, None, None)),
                Registration::new(
                    4,
                    "TemptGoal",
                    MOVE | LOOK,
                    Tempt::new(1.2, ItemTest::One(self.carrot_on_a_stick), false, 2.5),
                ),
                Registration::new(
                    4,
                    "TemptGoal",
                    MOVE | LOOK,
                    Tempt::new(1.2, ItemTest::Food(a.type_id), false, 2.5),
                ),
                Registration::new(5, "FollowParentGoal", 0, FollowParent::new(1.1)),
                Registration::new(
                    6,
                    "WaterAvoidingRandomStrollGoal",
                    MOVE,
                    RandomStroll::new(
                        1.0,
                        StrollOptions {
                            water_avoiding: true,
                            ..StrollOptions::default()
                        },
                    ),
                ),
                Registration::new(
                    7,
                    "LookAtPlayerGoal",
                    LOOK,
                    LookAtPlayer::new(6.0, 0.02, false, None),
                ),
                Registration::new(
                    8,
                    "RandomLookAroundGoal",
                    MOVE | LOOK,
                    RandomLookAround::new(),
                ),
            ],
            targets: Vec::new(),
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let mut data = variants::data();
        data.push(steering::default());
        data
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let mut fields = self.variants.values(data);
        fields.push(steering::field("pig_boost_time", data));
        fields
    }

    fn offspring(
        &self,
        _a: &Animal<Self>,
        t: &mut Turn,
        partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        variants::offspring(t, partner)
    }

    fn spawn_part(&self, _a: &Animal<Self>, t: &mut Turn, _reason: &Atom) {
        variants::finalize(t, "pig");
    }

    fn properties(&self, data: &FamilyData) -> Vec<(String, String)> {
        variants::properties("pig", data)
    }

    /// `playStepSound`: its variant's.
    fn step_sound(&self, _a: &Animal<Self>, t: &mut Turn, _on: ([i32; 3], u16)) {
        if let Some(step) = self.variants.sound(t.data(), "step") {
            t.cue_sound(step, 0.15, 1.0);
        }
    }

    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        Some(self.variants.sound(t.data(), "ambient"))
    }

    fn sound(&self, _a: &Animal<Self>, body: &Body, which: SoundKind) -> Option<SoundRef> {
        self.variants.combat_sound(body, which)
    }

    fn eat_sound(&self, data: &FamilyData) -> Option<Eating> {
        self.variants.sound(data, "eat").map(Eating::Voice)
    }

    // ## Its rider

    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        steering::tick_start(t);
    }

    fn uses_slot(&self, body: &Body, slot: Slot) -> bool {
        steering::uses_slot(body, slot)
    }

    fn takes_dispensed(&self, _body: &Body, slot: Slot) -> bool {
        slot == Slot::Saddle
    }

    fn equip_sound(&self, _body: &Body, slot: Slot) -> Option<&'static str> {
        (slot == Slot::Saddle).then_some("minecraft:entity.pig.saddle")
    }

    fn interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        steering::mounts(i, a.type_id)
    }

    fn use_item(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        steering::saddled(a, i)
    }

    fn drivable(&self, body: &Body) -> bool {
        steering::steered(body, self.carrot_on_a_stick)
    }

    fn boost(&self, mob: &mut NativeMob) -> bool {
        steering::boost(mob)
    }

    fn ridden(&self, t: &mut Turn, yaw: f64, pitch: f64) {
        steering::ridden(t, yaw, pitch);
    }
}
