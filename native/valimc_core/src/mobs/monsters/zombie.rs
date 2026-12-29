//! Zombies, husks and zombie villagers (`Valimc.AI.Mobs.Zombie`, vanilla's
//! `Zombie`, `Husk` and `ZombieVillager`):
//!
//! - **Goals** are the zombie's (`Zombie.registerGoals`); a hurt one alerts
//!   others of its own class (a zombie alerts husks, drowned and zombie
//!   villagers too).
//!   One with a spear charges with it (`SpearUse`).
//! - **Spawning** (`finalizeSpawn`): loot pickup, a baby one time in twenty
//!   (a chicken jockey's draws), door breaking, armour and a sword, spear or
//!   shovel, their enchantments, a Halloween head, then its own random's
//!   reinforcement chance, knockback and follow range bonuses and, now and
//!   then, a leader. A husk draws its loot pickup again and may bring a
//!   camel husk it rides with a parched; a zombie villager takes its villager
//!   type from the biome and its profession from its random.
//! - **Hits**: a burning bare-handed zombie may set its target alight, a
//!   bare-handed husk makes it hungry.
//! - **Drowning** (after the move): a zombie with its eyes in water for 30 s
//!   starts turning into a drowned 15 s later, a husk into a zombie.
//! - **Freezing** (`freezingTracker`): the same of 7 s in powder snow, into a
//!   frostbite, and a husk into a zombie.
//!
//! `Parts` is what drowned and frostbites share (they keep a zombie's data,
//! babies, hits and attributes).

use super::{Track, entity, fields, flag, int, item, item_tag, states, value};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{f, floor};
use crate::mobs::ai::goal::{JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    HurtByTarget, LookAtPlayer, MeleeAttack, MobTypes, MoveThroughVillage, NearestAttackableTarget,
    RandomLookAround, RandomStroll, RemoveBlock, SpearUse, TargetKind, TargetTest,
};
use crate::mobs::ai::hooks::{Hooks, attribute};
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Kinds, Seen, Turn};
use crate::mobs::combat::{Attacker, Event, Family, Hit};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::{Kind, Registered, Registration};
use crate::mobs::level::Difficulty;
use crate::mobs::model::{Body, FamilyData, Mob, NativeMob, Number, Slot};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::inflate;
use crate::mobs::sensing::{Entity, Ref};
use crate::mobs::term::{Atom, Map, NIL, Value};
use crate::physics::Aabb;
use crate::physics::mob::Ticked;

pub const ZOMBIE: &str = "minecraft:zombie";
pub const HUSK: &str = "minecraft:husk";
pub const VILLAGER: &str = "minecraft:zombie_villager";
pub const DROWNED: &str = "minecraft:drowned";
pub const FROSTBITE: &str = "minecraft:frostbite";

pub const SPAWN_REINFORCEMENTS: &str = "minecraft:spawn_reinforcements";
const MOVEMENT_SPEED: &str = "minecraft:movement_speed";

const DROWNING: Track = Track {
    time: "in_water",
    converting: "converting",
    left: "conversion",
    needed: 600,
};
const FREEZING: Track = Track {
    time: "in_snow",
    converting: "frosting",
    left: "frost",
    needed: 140,
};

/// What a zombie and a drowned share: the ids the zombie's rules read.
pub struct Parts {
    pub zombie: u16,
    pub husk: u16,
    pub villager: u16,
    pub drowned: u16,
    pub frostbite: u16,
    pub villagers: Vec<u16>,
    pub iron_golem: u16,
    pub turtle: u16,
    pub chicken: u16,
    pub camel_husk: u16,
    pub parched: u16,
    pub turtle_eggs: Vec<u16>,
    pub glow_ink: i32,
    /// `#freeze_immune_wearables`.
    pub warm: Vec<i32>,
    /// `#speeds_up_zombie_villager_curing`'s blocks.
    pub speeds_cure: Vec<i32>,
    pub golden_apple: i32,
    pub weakness: i32,
    pub strength: i32,
    pub hunger: i32,
    pub freezing: i32,
    pub iron_sword: i32,
    pub iron_spear: i32,
    pub iron_shovel: i32,
    /// The states of a bubble column (`Air.submerged?`).
    pub bubble_column: (u16, u16),
    /// Each type's baby dimensions (`HostileFacts.baby/1`).
    pub babies: Vec<(String, [f32; 3])>,
}

/// Its box as a baby, which it has just become.
fn baby_box(t: &Turn) -> Aabb {
    let ty = t.level.facts.entities.get(t.type_id);
    let Some(baby) = ty.and_then(|ty| ty.baby.as_ref()) else {
        return t.bbox();
    };
    let ([x, y, z], half) = ([t.x(), t.y(), t.z()], f(baby.width) / 2.0);
    Aabb {
        min: [x - half, y, z - half],
        max: [x + half, y + f(baby.height), z + half],
    }
}

impl Parts {
    pub fn new(facts: &MobFacts) -> Result<Parts, String> {
        let bubbles = states(facts, "minecraft:bubble_column")?;
        let babies = [ZOMBIE, HUSK, VILLAGER, DROWNED, FROSTBITE]
            .into_iter()
            .filter_map(|name| {
                let id = facts.entities.id(name)?;
                Some((name.to_owned(), *facts.hostile.babies.get(&id)?))
            })
            .collect();
        Ok(Parts {
            babies,
            zombie: entity(facts, ZOMBIE)?,
            husk: entity(facts, HUSK)?,
            villager: entity(facts, VILLAGER)?,
            drowned: entity(facts, DROWNED)?,
            frostbite: entity(facts, FROSTBITE)?,
            villagers: vec![
                entity(facts, "minecraft:villager")?,
                entity(facts, "minecraft:wandering_trader")?,
            ],
            iron_golem: entity(facts, "minecraft:iron_golem")?,
            turtle: entity(facts, "minecraft:turtle")?,
            chicken: entity(facts, "minecraft:chicken")?,
            camel_husk: entity(facts, "minecraft:camel_husk")?,
            parched: entity(facts, "minecraft:parched")?,
            turtle_eggs: states(facts, "minecraft:turtle_egg")?,
            glow_ink: item(facts, "minecraft:glow_ink_sac")?,
            warm: item_tag(facts, "minecraft:freeze_immune_wearables"),
            speeds_cure: facts
                .tags
                .get(
                    "minecraft:block",
                    "minecraft:speeds_up_zombie_villager_curing",
                )
                .map(<[i32]>::to_vec)
                .unwrap_or_default(),
            golden_apple: item(facts, "minecraft:golden_apple")?,
            weakness: super::effect(facts, "minecraft:weakness")?,
            strength: super::effect(facts, "minecraft:strength")?,
            hunger: super::effect(facts, "minecraft:hunger")?,
            freezing: super::effect(facts, "minecraft:freezing")?,
            iron_sword: item(facts, "minecraft:iron_sword")?,
            iron_spear: item(facts, "minecraft:iron_spear")?,
            iron_shovel: item(facts, "minecraft:iron_shovel")?,
            bubble_column: (
                *bubbles.first().ok_or("no bubble column")?,
                *bubbles.last().ok_or("no bubble column")?,
            ),
        })
    }

    /// The types a hurt one of `type_id` alerts (`setAlertOthers`: its own
    /// class and its subclasses but zombified piglins).
    fn alerted(&self, type_id: u16) -> Vec<u16> {
        if type_id == self.zombie {
            vec![
                self.zombie,
                self.husk,
                self.drowned,
                self.villager,
                self.frostbite,
            ]
        } else {
            vec![type_id]
        }
    }

    /// `ZombieAttackTurtleEggGoal`, `LookAtPlayerGoal` and
    /// `RandomLookAroundGoal`, the start of a zombie's and a drowned's goals.
    pub fn common_goals(&self) -> Vec<Registration> {
        vec![
            Registration::new(
                4,
                "ZombieAttackTurtleEggGoal",
                MOVE | JUMP,
                RemoveBlock::new(self.turtle_eggs.clone()),
            ),
            Registration::new(
                8,
                "LookAtPlayerGoal",
                LOOK,
                LookAtPlayer::new(8.0, 0.02, false, None),
            ),
            Registration::new(
                8,
                "RandomLookAroundGoal",
                MOVE | LOOK,
                RandomLookAround::new(),
            ),
        ]
    }

    /// The target goal for baby turtles on land.
    pub fn turtle_target(&self) -> Registration {
        Registration::new(
            5,
            "NearestAttackableTargetGoal",
            TARGET,
            NearestAttackableTarget::new(
                TargetKind::Mob,
                Some(MobTypes::Types(vec![self.turtle])),
                true,
                TargetOptions {
                    selector: Some(TargetTest::BabyOnLand),
                    ..TargetOptions::default()
                },
            ),
        )
    }

    /// A zombie's and a frostbite's target goals.
    pub fn targets(&self, type_id: u16) -> Vec<Registration> {
        vec![
            Registration::new(
                1,
                "HurtByTargetGoal",
                TARGET,
                HurtByTarget::new(true, self.alerted(type_id), Vec::new()),
            ),
            Registration::new(
                2,
                "NearestAttackableTargetGoal",
                TARGET,
                NearestAttackableTarget::new(
                    TargetKind::Player,
                    None,
                    true,
                    TargetOptions::default(),
                ),
            ),
            Registration::new(
                3,
                "NearestAttackableTargetGoal",
                TARGET,
                NearestAttackableTarget::new(
                    TargetKind::Mob,
                    Some(MobTypes::Types(self.villagers.clone())),
                    false,
                    TargetOptions::default(),
                ),
            ),
            Registration::new(
                3,
                "NearestAttackableTargetGoal",
                TARGET,
                NearestAttackableTarget::new(
                    TargetKind::Mob,
                    Some(MobTypes::Types(vec![self.iron_golem])),
                    true,
                    TargetOptions::default(),
                ),
            ),
            self.turtle_target(),
        ]
    }

    // ## Data

    /// `data/1`: the baby flag, the special type, door breaking, its time
    /// with its eyes in water and its drowned conversion countdown (-1 when
    /// not converting), the same of powder snow; a zombie villager's
    /// villager data.
    pub fn data(&self, type_id: u16) -> Vec<(Atom, Value)> {
        let mut data = fields(&[
            ("baby", Value::bool(false)),
            ("special", Value::Int(0)),
            ("can_break_doors", Value::bool(false)),
            ("in_water", Value::Int(0)),
            ("converting", Value::bool(false)),
            ("conversion", Value::Int(-1)),
            ("in_snow", Value::Int(0)),
            ("frosting", Value::bool(false)),
            ("frost", Value::Int(-1)),
        ]);
        if type_id == self.villager {
            data.extend(fields(&[
                (
                    "villager",
                    Value::tuple([
                        Value::Binary(b"minecraft:plains".to_vec()),
                        Value::Binary(b"minecraft:none".to_vec()),
                        Value::Int(1),
                    ]),
                ),
                ("finalized", Value::bool(false)),
                ("cure", Value::Int(-1)),
                ("cure_by", NIL),
                ("xp", Value::Int(0)),
                // What a villager it was kept (VMC-044c3).
                ("gossips", NIL),
                ("offers", NIL),
            ]));
        }
        data
    }

    /// `values/1`.
    pub fn values(&self, type_id: u16, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let mut out = vec![
            value(
                "zombie_baby",
                Value::bool(flag(data, "baby")),
                Value::bool(false),
            ),
            value(
                "zombie_special_type",
                data.get("special").cloned().unwrap_or(Value::Int(0)),
                Value::Int(0),
            ),
            value(
                "zombie_drowned_conversion",
                Value::bool(flag(data, "converting")),
                Value::bool(false),
            ),
            value(
                "zombie_frostbite_conversion",
                Value::bool(flag(data, "frosting")),
                Value::bool(false),
            ),
        ];
        if type_id == self.villager {
            out.push(value(
                "zombie_villager_converting",
                Value::bool(int(data, "cure") >= 0),
                Value::bool(false),
            ));
            out.push(value(
                "zombie_villager_data",
                data.get("villager").cloned().unwrap_or(NIL),
                NIL,
            ));
            out.push(value(
                "zombie_villager_finalized",
                Value::bool(flag(data, "finalized")),
                Value::bool(false),
            ));
        }
        out
    }

    /// `dimensions/1`: a baby's.
    pub fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        if !flag(&body.data, "baby") {
            return None;
        }
        self.babies
            .iter()
            .find(|(name, _)| *name == body.entity_type)
            .map(|(_, d)| *d)
    }

    /// `voice/2`: a baby's higher voice (a baby zombie villager's higher
    /// still).
    pub fn voice(&self, type_id: u16, data: &FamilyData) -> f32 {
        match (flag(data, "baby"), type_id == self.villager) {
            (true, true) => 2.0,
            (true, false) => 1.5,
            _ => 1.0,
        }
    }

    // ## Villagers (VMC-044c3)

    /// `Zombie.killedEntity`: a villager it killed on normal (half the time,
    /// by its random) or hard difficulty turns into a zombie villager, which
    /// its owner makes of it, with the infection's level event.
    pub fn killed(&self, t: &mut Turn, target: &Ref) {
        use crate::mobs::level::Difficulty;
        let villager = t.level.facts.entities.id("minecraft:villager");
        let is_villager = matches!(
            t.sensing.entity(target),
            Some(Entity::Mob(m)) if Some(m.type_id) == villager
        );
        let difficulty = t.level.difficulty;
        if !is_villager || !matches!(difficulty, Difficulty::Normal | Difficulty::Hard) {
            return;
        }
        if difficulty != Difficulty::Hard && t.boolean() {
            return;
        }
        t.effect(Effect::Merchant(Value::tuple([
            Value::atom("zombify"),
            Value::Binary(target.uuid.to_vec()),
        ])));
        t.effect(Effect::LevelEvent {
            cell: t.block(),
            kind: 1026,
            data: 0,
        });
    }

    /// `ZombieVillager.tick` before its own: converting, it counts down by
    /// `getConversionProgress` (one, and one in a hundred ticks more for
    /// each block nearby that speeds curing, by a 30% chance each, up to
    /// 14 blocks); at 0 its owner makes the villager of it.
    pub fn cure_tick(&self, t: &mut Turn) {
        let cure = int(t.data(), "cure");
        if cure < 0 || !crate::mobs::living::mob::alive(&t.mob.body.mob) {
            return;
        }
        let mut amount = 1;
        if t.float() < f(0.01) {
            let [x, y, z] = t.pos().map(|v| v as i32);
            let mut found = 0;
            'scan: for xx in x - 4..x + 4 {
                for yy in y - 4..y + 4 {
                    for zz in z - 4..z + 4 {
                        if found >= 14 {
                            break 'scan;
                        }
                        let block = t
                            .level
                            .block([xx, yy, zz])
                            .and_then(|s| t.level.facts.blocks.block_id(s));
                        if block.is_some_and(|b| self.speeds_cure.contains(&(b as i32))) {
                            if t.float() < f(0.3) {
                                amount += 1;
                            }
                            found += 1;
                        }
                    }
                }
            }
        }
        let left = cure - amount;
        t.mob.body.data.set("cure", Value::Int(left));
        if left <= 0 {
            let starter = t.data().get("cure_by").cloned().unwrap_or(NIL);
            t.effect(Effect::Merchant(Value::tuple([
                Value::atom("cure"),
                starter,
            ])));
        }
    }

    // ## Hits

    /// `Zombie.doHurtTarget` after the hit: a burning bare-handed zombie
    /// sets the target alight for twice the local difficulty's seconds by a
    /// chance that grows with it; a bare-handed husk then makes it hungry, a
    /// frostbite freezes it.
    pub fn hit(&self, t: &mut Turn, target: &Seen) {
        let difficulty = spawn::local(t).effective;
        let bare = t.mob.body.mob.equipment.get(Slot::Mainhand).is_none();
        let mut extras = Vec::new();
        if bare && t.mob.body.mob.living.fire_ticks > 0 {
            let roll = t.float();
            if roll < f(difficulty * f(0.3)) {
                extras.push((
                    Value::atom("ignite"),
                    Value::Int(2 * (difficulty.trunc() as i64) * 20),
                ));
            }
        }
        let effect = if t.type_id == self.husk && bare {
            Some((self.hunger, 140 * difficulty.trunc() as i64))
        } else if t.type_id == self.frostbite {
            Some((self.freezing, 60))
        } else {
            None
        };
        if let Some((id, ticks)) = effect {
            let rung = Value::tuple([
                Value::Int(ticks),
                Value::Int(0),
                Value::bool(false),
                Value::bool(true),
                Value::bool(true),
            ]);
            extras.push((
                Value::atom("effect"),
                Value::tuple([Value::Int(id as i64), rung]),
            ));
        }
        if let Some(map) = (!extras.is_empty())
            .then(|| Map::from_pairs(extras))
            .flatten()
        {
            t.effect(Effect::AttackExtra(target.reference, Value::Map(map)));
        }
    }

    // ## Drowning and freezing

    /// `Zombie.tick`'s trackers after the move: with its eyes in water for
    /// 600 ticks, or in powder snow without leather for 140, it starts
    /// converting, 300 ticks later it becomes the type with the
    /// conversion's level event; out of it it starts over.
    pub fn converts(
        &self,
        mob: &mut NativeMob,
        ticked: &Ticked,
        drowned: Option<(u16, i32)>,
        frozen: Option<(u16, i32)>,
    ) -> Vec<Effect> {
        let m = &mob.body.mob;
        if !crate::mobs::living::mob::alive(m) || m.no_ai {
            return Vec::new();
        }
        let (first, last) = self.bubble_column;
        let submerged = ticked.eye_water && !(first..=last).contains(&ticked.eye_state);
        let cold = ticked.powder_snow && !super::warmed(m, &self.warm);
        let data = &mut mob.body.data;
        let due = drowned
            .filter(|_| DROWNING.tick(data, submerged))
            .or_else(|| frozen.filter(|_| FREEZING.tick(data, cold)));
        let Some((to, event)) = due else {
            return Vec::new();
        };
        let cell = mob.position.map(floor);
        let heard = (!mob.body.silent()).then_some(Effect::LevelEvent {
            cell,
            kind: event,
            data: 0,
        });
        std::iter::once(Effect::Convert(to)).chain(heard).collect()
    }

    /// `wantsToPickUp`.
    pub fn wants(&self, t: &Turn, item: i32) -> bool {
        item != self.glow_ink && self.can_hold(t, item)
    }

    /// `canHoldItem`: a baby on a chicken leaves it its eggs.
    pub fn can_hold(&self, t: &Turn, item: i32) -> bool {
        let body = &t.mob.body;
        !(body.mob.riding.vehicle_id.is_some()
            && flag(&body.data, "baby")
            && t.level.facts.item_tag(item, "minecraft:eggs"))
    }

    // ## Spawning

    /// `Zombie.finalizeSpawn` (`zombie/3`): `populate` is its
    /// `populateDefaultEquipmentSlots` (on the level's random),
    /// `reinforcements` false its reinforcement chance that draws nothing.
    pub fn finalize(
        &self,
        t: &mut Turn,
        reason: &Atom,
        populate: impl FnOnce(&Parts, &mut Turn),
        reinforcements: bool,
    ) {
        spawn::mob(t, reason);
        let special = spawn::special(t);
        // `zombified`: `convertVillagerToZombieVillager`'s conversion, its
        // group data given (an adult).
        let zombified = reason.as_str() == "zombified";
        let conversion = zombified || reason.as_str() == "conversion";
        if !conversion {
            let roll = spawn::level_float(t);
            super::loot(t, roll, special);
        }
        // `getSpawnAsBabyOdds`, once for a pack, and a baby's chicken jockey.
        let given = t.brood;
        let packed = t.group().and_then(|g| g.babies);
        if given
            .or(packed)
            .unwrap_or_else(|| !zombified && pack_odds(t))
        {
            set_baby(&mut t.mob.body.mob, &mut t.mob.body.data, true);
            if given.is_none() {
                self.jockey(t);
            }
        }
        let roll = spawn::level_float(t);
        t.mob
            .body
            .data
            .set("can_break_doors", Value::bool(roll < f(special * f(0.1))));
        if !conversion {
            populate(self, t);
            spawn::enchant_equipment(t);
        }
        super::halloween(t);
        let type_id = t.type_id;
        let facts = t.level.facts;
        let mob = &mut t.mob.body;
        handle_attributes(
            facts,
            type_id,
            mob,
            &mut t.random,
            special,
            if zombified {
                "conversion"
            } else {
                reason.as_str()
            },
            reinforcements,
        );
    }

    /// A zombie's `populateDefaultEquipmentSlots`: armour, then its weapon.
    pub fn populate(&self, t: &mut Turn) {
        spawn::armour(t);
        self.weapon(t);
    }

    // A baby rides the first chicken near it that nobody rides one time in
    // twenty, else one time in twenty a new one.
    fn jockey(&self, t: &mut Turn) {
        if spawn::level_float(t) < 0.05 {
            let b = inflate(&baby_box(t), 5.0, 3.0, 5.0);
            let chickens = t.mobs_in(Kinds::Types(&[self.chicken]), &b);
            let free = |c: &&Seen| {
                t.sensing
                    .mob(&c.uuid())
                    .is_some_and(|c| c.vehicle.or(c.rider).is_none())
            };
            let found = chickens.iter().find(free).map(|c| c.uuid());
            if let Some(chicken) = found {
                t.mob.body.mob.riding.vehicle = Some(chicken);
                let rider = Some(t.uuid);
                t.sensing.resense(&chicken, |c| c.rider = rider);
                t.effect(Effect::Jockey(chicken));
            }
        } else if spawn::level_float(t) < 0.05 {
            let jockey = Atom::from_static("jockey");
            if let Some(mut chicken) = spawn::beside(t, "minecraft:chicken", &jockey) {
                chicken.body.data.set("jockey", Value::bool(true));
                spawn::mount(t, chicken);
            }
        }
    }

    // `Zombie.populateDefaultEquipmentSlots` after the armour: a sword,
    // spear or shovel a hundredth of the time (a twentieth on hard).
    fn weapon(&self, t: &mut Turn) {
        let chance = if t.level.difficulty == Difficulty::Hard {
            0.05
        } else {
            0.01
        };
        if spawn::level_float(t) < f(chance) {
            let item = match spawn::level_int(t, 6) {
                0 => self.iron_sword,
                1 => self.iron_spear,
                _ => self.iron_shovel,
            };
            spawn::equip(t, Slot::Mainhand, Some(super::stack(item)));
        }
    }

    // A husk's natural spawn where a camel husk fits: one time in ten it
    // takes an iron spear and rides one, a parched behind it.
    fn camel_husk(&self, t: &mut Turn, reason: &Atom) {
        if reason.as_str() != "natural" {
            return;
        }
        let Some(camel) = t.level.facts.entities.get(self.camel_husk) else {
            return;
        };
        let [x, y, z] = t.block();
        let half = f(camel.width) / 2.0;
        let b = Aabb {
            min: [x as f64 + 0.5 - half, y as f64, z as f64 + 0.5 - half],
            max: [
                x as f64 + 0.5 + half,
                y as f64 + f(camel.height),
                z as f64 + 0.5 + half,
            ],
        };
        if t.level.fits(&b) && spawn::level_float(t) < f(0.1) {
            spawn::equip(t, Slot::Mainhand, Some(super::stack(self.iron_spear)));
            if let Some(mut camel) = spawn::beside(t, "minecraft:camel_husk", reason) {
                // As `LivingEntity` is made: facing anywhere.
                let turn = (t.next_seed().cast_unsigned() >> 40) as f64 / f64::from(1 << 24);
                camel.body.yaw = f(turn * 360.0);
                camel.body.head_yaw = camel.body.yaw;
                let uuid = camel.uuid;
                spawn::mount(t, camel);
                if let Some(mut parched) = spawn::beside(t, "minecraft:parched", reason) {
                    parched.body.mob.riding.vehicle = Some(uuid);
                    t.effect(Effect::SpawnBody(Box::new(parched)));
                }
            }
        }
    }
}

/// `baby_odds`, which hold for the rest of its pack.
fn pack_odds(t: &mut Turn) -> bool {
    let baby = baby_odds(t);
    if let Some(group) = t.group() {
        group.babies = Some(baby);
    }
    baby
}

/// `getSpawnAsBabyOdds`.
pub fn baby_odds(t: &mut Turn) -> bool {
    spawn::level_float(t) < f(0.05)
}

/// `setBaby`: the flag and the baby speed modifier.
pub fn set_baby(mob: &mut Mob, data: &mut FamilyData, baby: bool) {
    data.set("baby", Value::bool(baby));
    let add = baby.then_some((Number::Float(0.5), 1));
    mob.attributes.toggle(MOVEMENT_SPEED, "minecraft:baby", add);
}

/// The baby a zombie type's spawn egg makes of one: it picks up loot by the
/// chance `onOffspringSpawnedFromEgg` draws from its parent's random.
pub fn egg_baby(t: &mut Turn) -> Option<Body> {
    let mut body = crate::mobs::kinds::fresh_like(t)?;
    // A zombie villager's profession, drawn as it is made; its type stays
    // the plains'.
    if body.data.get("villager").is_some() {
        let profession = profession(t);
        body.data.set(
            "villager",
            Value::tuple([
                Value::Binary(b"minecraft:plains".to_vec()),
                Value::Binary(profession.into_bytes()),
                Value::Int(1),
            ]),
        );
    }
    set_baby(&mut body.mob, &mut body.data, true);
    let chance = f(f(0.55) * spawn::special(t));
    body.mob.can_pick_up_loot = t.float() < chance;
    Some(body)
}

/// A zombie villager's profession, any with the same chance.
fn profession(t: &mut Turn) -> String {
    let professions = &t.level.facts.hostile.professions;
    let i = t.int(professions.len() as i32);
    professions[i as usize].clone()
}

/// `Zombie.handleAttributes`, from the zombie's own `random`: its
/// reinforcement chance (none drawn without `reinforcements`), a knockback
/// resistance and follow range bonus and, by chance, a leader (more
/// reinforcements and health, full health but after a conversion or load,
/// door breaking).
pub fn handle_attributes(
    facts: &MobFacts,
    type_id: u16,
    body: &mut Body,
    random: &mut LegacyRandom,
    special: f64,
    reason: &str,
    reinforcements: bool,
) {
    let Body { mob, data, .. } = body;
    if reinforcements {
        let d = random.double();
        spawn::set_base(mob, SPAWN_REINFORCEMENTS, d * f(0.1));
    } else {
        spawn::set_base(mob, SPAWN_REINFORCEMENTS, 0.0);
    }
    let d = random.double();
    spawn::add_modifier(
        mob,
        "minecraft:knockback_resistance",
        spawn::BONUS,
        d * f(0.05),
        0,
    );
    let d = random.double();
    let follow = d * 1.5 * special;
    if follow > 1.0 {
        spawn::add_modifier(
            mob,
            spawn::FOLLOW,
            "minecraft:zombie_random_spawn_bonus",
            follow,
            2,
        );
    }
    if (random.float() as f64) < f(special * f(0.05)) {
        let d = random.double();
        spawn::add_modifier(
            mob,
            SPAWN_REINFORCEMENTS,
            "minecraft:leader_zombie_bonus",
            d * 0.25 + 0.5,
            0,
        );
        let d = random.double();
        spawn::add_modifier(
            mob,
            "minecraft:max_health",
            "minecraft:leader_zombie_bonus",
            d * 3.0 + 1.0,
            2,
        );
        if !matches!(reason, "conversion" | "load" | "dimension_travel") {
            // `setHealth(getMaxHealth())`: the maximum follows the bonus.
            let max = f(attribute(facts, type_id, mob, "minecraft:max_health"));
            mob.living.health.maximum = max;
            mob.living.health.value = max;
        }
        data.set("can_break_doors", Value::bool(true));
    }
}

/// `Zombie.convertsTo...`'s step after it (`handleAttributes`), from the new
/// one's own random.
pub fn converted(facts: &MobFacts, type_id: u16, body: &mut Body, special: f64) {
    let Some(mut mind) = body.mob.ai.take() else {
        return;
    };
    handle_attributes(
        facts,
        type_id,
        body,
        &mut mind.random,
        special,
        "conversion",
        true,
    );
    body.mob.ai = Some(mind);
}

/// The zombie family.
pub struct Zombie {
    pub parts: Parts,
    types: [&'static str; 3],
}

impl Zombie {
    pub fn new(facts: &MobFacts) -> Result<Zombie, String> {
        Ok(Zombie {
            parts: Parts::new(facts)?,
            types: [ZOMBIE, HUSK, VILLAGER],
        })
    }
}

impl Hooks for Zombie {
    fn voice(&self, type_id: u16, data: &FamilyData) -> f32 {
        self.parts.voice(type_id, data)
    }

    fn hit(&self, t: &mut Turn, target: &Seen) {
        self.parts.hit(t, target);
    }

    fn killed(&self, t: &mut Turn, target: &Ref) {
        self.parts.killed(t, target);
    }
}

/// `Zombie.hurtServer` after a hurt: it calls another for the one it is after,
/// else for who hurt it. The group's spawning answers (`spawning::reinforce`),
/// drawing the chance; one hurt more often than that calls for the first few.
pub(super) fn call(body: &mut Body, hit: &Hit) {
    let mob = &mut body.mob;
    let after = mob.ai.as_ref().and_then(|m| m.state.as_ref()?.target);
    let target = after.or_else(|| hit.attacker.as_ref().map(Attacker::reference));
    if let Some(target) = target.filter(|_| mob.calls.len() < 8) {
        mob.calls.push(target);
    }
}

impl Family for Zombie {
    fn hurt(&self, body: &mut Body, hit: &Hit, _events: &mut Vec<Event>) {
        call(body, hit);
    }

    fn data(&self, type_id: u16) -> FamilyData {
        FamilyData::new(self.parts.data(type_id)).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let type_id = self.type_of(body);
        self.parts.values(type_id, &body.data)
    }

    fn voice(&self, body: &Body) -> f32 {
        self.parts.voice(self.type_of(body), &body.data)
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        self.parts.dimensions(body)
    }
}

impl Zombie {
    fn type_of(&self, body: &Body) -> u16 {
        match body.entity_type.as_str() {
            HUSK => self.parts.husk,
            VILLAGER => self.parts.villager,
            _ => self.parts.zombie,
        }
    }
}

impl Kind for Zombie {
    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.Zombie"
    }

    fn egg_baby(&self, t: &mut Turn) -> Option<Body> {
        egg_baby(t)
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn goals(&self, _facts: &MobFacts, type_id: u16) -> Registered {
        let p = &self.parts;
        let mut goals = p.common_goals();
        goals.extend([
            Registration::new(
                2,
                "SpearUseGoal",
                MOVE | LOOK,
                SpearUse::new(1.0, 1.0, 10.0, 2.0),
            ),
            Registration::new(
                3,
                "ZombieAttackGoal",
                MOVE | LOOK,
                MeleeAttack::new(1.0, false, true),
            ),
            Registration::new(
                6,
                "MoveThroughVillageGoal",
                MOVE,
                MoveThroughVillage::new(1.0, 4),
            ),
            Registration::new(
                7,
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
        ]);
        let targets = p.targets(type_id);
        Registered { goals, targets }
    }

    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        let p = &self.parts;
        if t.type_id == p.villager {
            // The profession its random drew as it was made, then the
            // biome's type. A villager a zombie killed (`zombified`) keeps
            // its own data, finalized.
            if reason.as_str() == "zombified" {
                t.mob.body.data.set("finalized", Value::bool(true));
            } else if !flag(t.data(), "finalized") {
                let level = t
                    .data()
                    .get("villager")
                    .and_then(Value::as_tuple)
                    .and_then(|v| v.get(2).cloned())
                    .unwrap_or(Value::Int(1));
                let profession = profession(t);
                let biome = t.level.biome_name(t.block()).to_owned();
                let kind = t.level.facts.hostile.villager_type(&biome).to_owned();
                let data = &mut t.mob.body.data;
                data.set(
                    "villager",
                    Value::tuple([
                        Value::Binary(kind.into_bytes()),
                        Value::Binary(profession.into_bytes()),
                        level,
                    ]),
                );
                data.set("finalized", Value::bool(true));
            }
            p.finalize(t, reason, Parts::populate, true);
        } else if t.type_id == p.husk {
            p.finalize(t, reason, Parts::populate, true);
            let special = spawn::special(t);
            if reason.as_str() != "conversion" {
                let roll = spawn::level_float(t);
                super::loot(t, roll, special);
            }
            p.camel_husk(t, reason);
        } else {
            p.finalize(t, reason, Parts::populate, true);
        }
    }

    /// A zombie villager's cure (VMC-044c3) before its own tick.
    fn tick_start(&self, t: &mut Turn) {
        if t.type_id == self.parts.villager {
            self.parts.cure_tick(t);
        }
    }

    /// `ZombieVillager.mobInteract` (VMC-044c3): a golden apple on a zombie
    /// villager under Weakness, used up, starts its cure (3600 to 6000
    /// ticks, by its random), takes its Weakness, gives it Strength for that
    /// long and plays the cure's sound (event 16); without Weakness the use
    /// is only taken.
    fn interact(
        &self,
        i: &mut crate::mobs::kinds::interact::Interaction,
    ) -> crate::mobs::kinds::interact::Outcome {
        use crate::mobs::kinds::interact::{Done, Hand, InteractEvent, Outcome};
        let p = &self.parts;
        if i.mob.body.entity_type != VILLAGER || i.request.item_id() != Some(p.golden_apple) {
            return Outcome::Pass;
        }
        let effects = &mut i.mob.body.mob.living.effects;
        if effects.get(p.weakness).is_none() {
            return Outcome::Consume;
        }
        let time = i.random().int(2401) + 3600;
        let data = &mut i.mob.body.data;
        data.set("cure", Value::Int(time as i64));
        data.set(
            "cure_by",
            Value::or_nil(i.request.player, |u| Value::Binary(u.to_vec())),
        );
        let facts = i.rules.facts;
        let ty = facts.entities.id(&i.mob.body.entity_type).unwrap_or(0);
        let mob = &mut i.mob.body.mob;
        crate::mobs::living::mob::remove_effect(facts, mob, p.weakness);
        crate::mobs::living::mob::add_effect(
            facts,
            ty,
            mob,
            p.strength,
            crate::mobs::model::Rung {
                ticks: time,
                amplifier: 0,
                ambient: false,
                particles: true,
                icon: true,
            },
        );
        Outcome::Done(Done {
            hand: Some(if i.request.infinite {
                Hand::Keep
            } else {
                Hand::Use(1)
            }),
            swing: true,
            events: vec![InteractEvent::Entity(16)],
            ..Done::default()
        })
    }

    fn after_move(&self, mob: &mut NativeMob, ticked: &Ticked) -> Vec<Effect> {
        let p = &self.parts;
        match mob.body.entity_type.as_str() {
            ZOMBIE => p.converts(
                mob,
                ticked,
                Some((p.drowned, 1040)),
                Some((p.frostbite, 1056)),
            ),
            HUSK => p.converts(mob, ticked, Some((p.zombie, 1041)), Some((p.zombie, 1041))),
            _ => Vec::new(),
        }
    }

    fn wants(&self, t: &Turn, item: i32) -> bool {
        self.parts.wants(t, item)
    }

    fn can_hold(&self, t: &Turn, item: i32) -> bool {
        self.parts.can_hold(t, item)
    }

    fn baby(&self, body: &Body) -> bool {
        flag(&body.data, "baby")
    }

    fn set_baby(&self, mob: &mut Mob, data: &mut FamilyData, baby: bool) {
        set_baby(mob, data, baby);
    }

    fn after_conversion(&self, facts: &MobFacts, body: &mut Body, _from: u16, special: f64) {
        let type_id = self.type_of(body);
        // A zombie villager is made from a villager only, finalized after
        // (`zombified`), never by `convertToZombieType`.
        if type_id == self.parts.villager {
            return;
        }
        converted(facts, type_id, body, special);
    }

    fn fresh_data(&self, type_id: u16) -> Vec<(Atom, Value)> {
        self.parts.data(type_id)
    }
}
