//! Zoglins (vanilla's `Zoglin`, VMC-043n1), what hoglins turn into outside
//! the Nether:
//!
//! - **The mob**: a monster, a baby one time in five (smaller and weaker,
//!   and it never grows up). It hits and throws as a hoglin does
//!   (`hoglin::Tusks`).
//! - **Idle**: attacks the nearest it sees but creepers and its own kind;
//!   looks about; strolls, walks to what it looks at, or nothing.
//! - **Fight**: walks to its target; an adult's melee every 40 ticks, a
//!   baby's every 15; drops an invalid target.
//!
//! Hurt, it turns on its attacker for ten seconds unless that is much
//! farther than whom it attacks.

use super::hoglin::{Tusks, ATTACK, HOGLIN, ZOGLIN};
use super::piglins;
use crate::mobs::ai::brain::behavior as b;
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::fight;
use crate::mobs::ai::brain::sensors;
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Reaction, Sensor,
};
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::ai::{spawn, think};
use crate::mobs::combat::Family;
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, Registered};
use crate::mobs::model::{Body, FamilyData, Mob};
use crate::mobs::monsters::{entity, fields, flag, value};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{Entity, Uuid};
use crate::mobs::term::{Atom, Value};
use std::any::Any;

// Its test and finder (tags).
const BABY: u32 = 1;
const FIND_TARGET: u32 = 1;

pub struct Zoglin {
    zoglin: u16,
    hoglin: u16,
    creeper: u16,
    tusks: Tusks,
    angry: i32,
    ambient: i32,
    baby_size: Option<[f32; 3]>,
}

impl Zoglin {
    pub fn new(facts: &MobFacts) -> Result<Zoglin, String> {
        let zoglin = entity(facts, ZOGLIN)?;
        Ok(Zoglin {
            zoglin,
            hoglin: entity(facts, HOGLIN)?,
            creeper: entity(facts, "minecraft:creeper")?,
            tusks: Tusks::new(facts, "minecraft:entity.zoglin.attack")?,
            angry: super::sound(facts, "minecraft:entity.zoglin.angry")?,
            ambient: super::sound(facts, "minecraft:entity.zoglin.ambient")?,
            baby_size: facts.hostile.babies.get(&zoglin).copied(),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[("baby", Value::bool(false))])
    }
}

fn baby(t: &Turn) -> bool {
    flag(t.data(), "baby")
}

/// `setBaby`: the flag and a baby's attack damage.
fn set_baby(mob: &mut Mob, data: &mut FamilyData, baby: bool) {
    data.set("baby", Value::bool(baby));
    if baby {
        spawn::set_base(mob, ATTACK, 0.5);
    }
}

impl BrainFamily for Zoglin {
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
        let [gate] = super::gates(uuid, [0x3A95]);
        let core = vec![bs::look_sink(45, 90), bs::move_sink(150, 250)];
        let idle = vec![
            fight::start_attacking(Test::Always, FIND_TARGET),
            bs::look_sometimes(Pick::Any, 8.0, (30, 60)),
            b::run_one(
                vec![
                    (bs::stroll(0.4, 10, 7, Test::Always), 2),
                    (bs::walk_to_look_target(Test::Always, Speed::of(0.4), 3), 2),
                    (b::do_nothing(30, 60), 1),
                ],
                gate,
                Conds::NONE,
            ),
        ];
        let fight_list = vec![
            fight::walk_to_target(Speed::of(1.0)),
            fight::melee(Test::Not(BABY), 40),
            fight::melee(Test::Family(BABY), 15),
            fight::stop_if_invalid(None, true, None),
        ];
        Brain::new(
            &[(Sensor::NearestLiving, 20), (Sensor::Players, 20)],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::from(Activity::Idle, 10, idle, Conds::NONE, &[]),
                Package::from(
                    Activity::Fight,
                    10,
                    fight_list,
                    Conds::new(&[(Mem::AttackTarget, Cond::Present)]),
                    &[Mem::AttackTarget],
                ),
            ],
            random,
            None,
            &[],
        )
    }

    /// `Zoglin.updateActivity`: its angry sound as a fight begins.
    fn update_activity(&self, t: &mut Turn) {
        let old = t.activity();
        t.first_valid(&[Activity::Fight, Activity::Idle]);
        if t.active(Activity::Fight) && old != Some(Activity::Fight) {
            think::make_sound(t, self.angry);
        }
        let target = t.mem_ref(Mem::AttackTarget);
        t.set_aggressive(target.is_some());
        t.put_target(target);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        Some(if t.has(Mem::AttackTarget) {
            self.angry
        } else {
            self.ambient
        })
    }

    fn reacts(&self) -> bool {
        true
    }

    /// `Zoglin.hurtServer` after its super.
    fn react(&self, t: &mut Turn, event: Reaction) {
        let Reaction::HurtBy(r) = event else {
            return;
        };
        if let Some(attacker) = t.entity(Some(&r)) {
            if t.can_attack(&r) && !fight::much_farther(t, &attacker, 4.0) {
                t.forget(Mem::CantReachWalkTargetSince);
                t.remember_for(Mem::AttackTarget, MemValue::Ref(r), 200);
            }
            fight::follow_brain(t);
        }
    }

    fn test(&self, t: &mut Turn, tag: u32) -> bool {
        tag == BABY && baby(t)
    }

    /// `findNearestValidAttackTarget`.
    fn find(&self, t: &mut Turn, _tag: u32) -> Option<Seen> {
        for r in sensors::visible_all(t) {
            let kin = match t.sensing.entity(&r) {
                Some(Entity::Mob(m)) => m.type_id == self.zoglin || m.type_id == self.creeper,
                _ => false,
            };
            if !kin && sensors::attackable(t, &r) {
                return t.entity(Some(&r));
            }
        }
        None
    }

    fn young(&self, t: &Turn) -> bool {
        baby(t)
    }
}

impl Hooks for Zoglin {
    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }

    fn voice(&self, _type_id: u16, data: &FamilyData) -> f32 {
        if flag(data, "baby") {
            1.5
        } else {
            1.0
        }
    }

    /// `Zoglin.doHurtTarget`.
    fn hit(&self, t: &mut Turn, target: &Seen) {
        self.tusks.strike(t);
        let adult = !baby(t);
        self.tusks.hit(t, target, adult);
    }
}

impl Family for Zoglin {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Zoglin::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![value(
            "zoglin_baby",
            Value::bool(flag(&body.data, "baby")),
            Value::bool(false),
        )]
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        if flag(&body.data, "baby") {
            self.baby_size
        } else {
            None
        }
    }

    fn voice(&self, body: &Body) -> f32 {
        Hooks::voice(self, self.zoglin, &body.data)
    }
}

impl Kind for Zoglin {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Zoglin"
    }

    fn types(&self) -> &[&'static str] {
        &[ZOGLIN]
    }

    /// A brain mob registers no goals.
    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    fn leashable(&self) -> bool {
        true
    }

    fn baby(&self, body: &Body) -> bool {
        flag(&body.data, "baby")
    }

    fn set_baby(&self, mob: &mut Mob, data: &mut FamilyData, baby: bool) {
        set_baby(mob, data, baby);
    }

    /// `Zoglin.finalizeSpawn`: a baby one time in five (the level's random).
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        if spawn::level_float(t) < f(0.2) {
            let body = &mut t.mob.body;
            set_baby(&mut body.mob, &mut body.data, true);
        }
        spawn::mob(t, reason);
    }

    /// `Hoglin.finishConversion`: dazed, and it does not keep a hoglin's
    /// looting.
    fn after_conversion(&self, facts: &MobFacts, body: &mut Body, from: u16, _special: f64) {
        if from == self.hoglin {
            body.mob.can_pick_up_loot = false;
            piglins::daze(facts, self.zoglin, &mut body.mob);
        }
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Zoglin::data_of()
    }
}
