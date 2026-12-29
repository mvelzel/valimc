//! Horses and their kin (vanilla's `AbstractHorse`, VMC-046c): horses,
//! donkeys, mules, skeleton and zombie horses, llamas, trader llamas, camels
//! and camel husks, one family over its `Breed`. What a breed does
//! differently is a match on it; what only camels do is in `camel`.
//!
//! Its data: `tame`, `owner`, `temper`, `bred` (a foal's mark), `eating`,
//! `standing` and `mouth` (its poses), `variant` (a horse's coat with its
//! markings in the second byte, a llama's coat), `strength` and `chest` (a
//! llama's and a chested one's), `items` (what is in the chest, by slot),
//! `trap` and `trap_time` (a skeleton horse's)
//! and `despawn_delay` (a trader llama's). The timers of its poses, a
//! llama's caravan and what others read of it are its mind's
//! (`EquineOwn`); a fresh mind ends a pose whose timer is gone.
//!
//! `feeding` holds what a player's hand feeds it, `gear` what it puts on it
//! and in its chest, `offspring` the foals and the
//! attributes drawn for them, `goals` its own goals.

pub mod camel;
pub mod feeding;
pub mod gear;
pub mod goals;
pub mod offspring;
pub mod trap;

use super::tamable::{self, flag};
use super::{Animal, Species, age};
use crate::mobs::ai::Opaque;
use crate::mobs::ai::brain::BrainFamily;
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{JUMP, LOOK, MOVE, TARGET};
use crate::mobs::ai::goals::random_stroll::StrollOptions;
use crate::mobs::ai::goals::target::TargetOptions;
use crate::mobs::ai::goals::{
    Breed as BreedGoal, Float, FollowParent, ItemTest, LookAtPlayer, MobTypes,
    NearestAttackableTarget, Panic, RandomLookAround, RandomStroll, RangedAttack, TargetKind,
    Tempt,
};
use crate::mobs::ai::hooks::{self, Tag};
use crate::mobs::ai::leash;
use crate::mobs::ai::mind::Own;
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::combat::{Event, Hit, Place, Rules, SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::gear::Mount;
use crate::mobs::kinds::interact::{InteractEvent, Interaction, Outcome};
use crate::mobs::kinds::{KindMotion, NavSpec, Registered, Registration};
use crate::mobs::living::{body as living_body, mob as living_mob};
use crate::mobs::model::{Body, FamilyData, NativeMob, Slot};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::Uuid;
use crate::mobs::term::{Atom, Map, NIL, Value};
use std::marker::PhantomData;

/// Which of them it is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Breed {
    Horse,
    Donkey,
    Mule,
    Skeleton,
    Zombie,
    Llama,
    TraderLlama,
    Camel,
    CamelHusk,
}

impl Breed {
    pub const SKELETON_HORSE: &'static str = "minecraft:skeleton_horse";

    /// The breed of entity type `name`.
    pub fn of(name: &str) -> Option<Breed> {
        Some(match name {
            "minecraft:horse" => Breed::Horse,
            "minecraft:donkey" => Breed::Donkey,
            "minecraft:mule" => Breed::Mule,
            "minecraft:skeleton_horse" => Breed::Skeleton,
            "minecraft:zombie_horse" => Breed::Zombie,
            "minecraft:llama" => Breed::Llama,
            "minecraft:trader_llama" => Breed::TraderLlama,
            "minecraft:camel" => Breed::Camel,
            "minecraft:camel_husk" => Breed::CamelHusk,
            _ => return None,
        })
    }

    pub fn llama(self) -> bool {
        matches!(self, Breed::Llama | Breed::TraderLlama)
    }

    /// `AbstractChestedHorse`.
    pub fn chested(self) -> bool {
        matches!(self, Breed::Donkey | Breed::Mule) || self.llama()
    }

    /// `getMaxTemper`.
    pub fn max_temper(self) -> i32 {
        if self.llama() { 30 } else { 100 }
    }

    /// `canPerformRearing`.
    pub fn rears(self) -> bool {
        !self.llama() && !self.camel()
    }

    /// `isTamed`: a camel always is, whatever its flag says.
    pub fn tamed(self, data: &FamilyData) -> bool {
        self.camel() || tamable::tame(data)
    }

    /// Its sound of kind `which`.
    fn sound(self, which: &str, baby: bool) -> String {
        let name = match self {
            Breed::Horse if baby => "baby_horse",
            Breed::Horse => "horse",
            Breed::Donkey => "donkey",
            Breed::Mule => "mule",
            Breed::Skeleton => "skeleton_horse",
            Breed::Zombie => "zombie_horse",
            Breed::Llama | Breed::TraderLlama => "llama",
            Breed::Camel => "camel",
            Breed::CamelHusk => "camel_husk",
        };
        format!("minecraft:entity.{name}.{which}")
    }
}

/// A type of the family: its names and its breed.
pub trait Of: Send + Sync + 'static {
    const TYPE: &'static str;
    const MODULE: &'static str;
    const BREED: Breed;
}

macro_rules! breeds {
    ($($name:ident, $breed:ident, $type:literal, $module:literal;)*) => {$(
        pub struct $name;

        impl Of for $name {
            const TYPE: &'static str = $type;
            const MODULE: &'static str = $module;
            const BREED: Breed = Breed::$breed;
        }
    )*};
}

breeds! {
    Horse, Horse, "minecraft:horse", "Valimc.Entity.Animals.Horse";
    Donkey, Donkey, "minecraft:donkey", "Valimc.Entity.Animals.Donkey";
    Mule, Mule, "minecraft:mule", "Valimc.Entity.Animals.Mule";
    SkeletonHorse, Skeleton, "minecraft:skeleton_horse", "Valimc.Entity.Animals.SkeletonHorse";
    ZombieHorse, Zombie, "minecraft:zombie_horse", "Valimc.Entity.Animals.ZombieHorse";
    Llama, Llama, "minecraft:llama", "Valimc.Entity.Animals.Llama";
    TraderLlama, TraderLlama, "minecraft:trader_llama", "Valimc.Entity.Animals.TraderLlama";
    Camel, Camel, "minecraft:camel", "Valimc.Entity.Animals.Camel";
    CamelHusk, CamelHusk, "minecraft:camel_husk", "Valimc.Entity.Animals.CamelHusk";
}

/// `RandomStandGoal`'s pose and what a scare makes it hold, in ticks.
const STAND: i32 = 20;
/// `AbstractHorse.tick`'s open mouth and `aiStep`'s grazing.
const MOUTH: i32 = 30;
const GRAZE: i32 = 50;
/// `SkeletonHorse.TRAP_MAX_LIFE` and a trader llama's `despawnDelay`.
const TRAP_LIFE: i64 = 18_000;
const DESPAWN_DELAY: i64 = 47_999;
/// A llama's spit (`RangedAttackGoal`'s attack).
const SPIT: Tag = 1;

pub const HEALTH: &str = "minecraft:max_health";
pub const JUMP_STRENGTH: &str = "minecraft:jump_strength";
pub const SPEED: &str = "minecraft:movement_speed";

/// The base values a foal takes after.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Bases {
    pub health: f64,
    pub jump: f64,
    pub speed: f64,
}

/// What it keeps in its mind.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct EquineOwn {
    /// `eatingCounter`, `mouthCounter`, `standCounter` and
    /// `gallopSoundCounter`.
    pub eating: i32,
    pub mouth: i32,
    pub stand: i32,
    pub gallop: i32,
    /// `standAnim` and `standAnimO`, which move its riders.
    pub rear: f32,
    pub rear_before: f32,
    /// `didSpit`.
    pub spat: bool,
    /// It was a trap that sprang this tick: the skeleton on it is still on
    /// its way into the world.
    pub sprung: bool,
    /// The llamas before and after it in a caravan.
    pub head: Option<Uuid>,
    pub tail: Option<Uuid>,
    // What the others sense of its body.
    pub leashed: bool,
    /// A camel's: `dashCooldown`, the level's time at its last tick, and
    /// whether a hurt since had it stand up.
    pub dash_wait: i32,
    pub now: i64,
    pub struck: bool,
    pub fit: bool,
    pub bases: Bases,
}

/// Another llama's change of its caravan: the one after it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CaravanTail(pub Option<Uuid>);

pub fn own(t: &Turn) -> EquineOwn {
    t.mind.own.family().copied().unwrap_or_default()
}

pub fn put(t: &mut Turn, own: EquineOwn) {
    keep(&mut t.mind.own, own);
}

fn keep(kept: &mut Own, own: EquineOwn) {
    match kept.family_mut::<EquineOwn>() {
        Some(at) => *at = own,
        None => kept.family = Some(Box::new(own)),
    }
}

/// Another's, as it is sensed.
pub fn other(t: &Turn, uuid: &Uuid) -> Option<EquineOwn> {
    let own = t.sensing.mob(uuid)?.extra.own.as_deref()?;
    own.as_any().downcast_ref().copied()
}

// Changes its mind's part on a body outside its turn.
fn change(body: &mut Body, f: impl FnOnce(&mut EquineOwn)) {
    if let Some(state) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        let mut own = state.own.family().copied().unwrap_or_default();
        f(&mut own);
        keep(&mut state.own, own);
    }
}

pub fn int(data: &FamilyData, key: &str) -> i64 {
    data.get(key).and_then(Value::as_int).unwrap_or(0)
}

/// `getAttributeBaseValue`.
pub fn base(facts: &MobFacts, type_id: u16, body: &Body, name: &str) -> f64 {
    let kept = body.mob.attributes.get(name).and_then(|a| a.base);
    kept.or_else(|| facts.entities.get(type_id)?.attribute(name))
        .or_else(|| facts.attributes.fetch(name).map(|a| a.default))
        .unwrap_or(0.0)
}

/// `setBaseValue(MAX_HEALTH)`: its health is never above it.
pub fn set_health(body: &mut Body, base: f64) {
    spawn::set_base(&mut body.mob, HEALTH, base);
    let health = &mut body.mob.living.health;
    health.maximum = f(base);
    health.value = health.value.min(health.maximum);
}

/// `setStanding(20)` where it can rear (`standIfPossible`).
pub fn rear(breed: Breed, body: &mut Body) {
    if breed.rears() {
        body.data.set("eating", Value::bool(false));
        body.data.set("standing", Value::bool(true));
        change(body, |own| own.stand = STAND);
    }
}

/// `modifyTemper`.
pub fn modify_temper(breed: Breed, data: &mut FamilyData, by: i64) {
    let temper = (int(data, "temper") + by).clamp(0, breed.max_temper().into());
    data.set("temper", Value::Int(temper));
}

/// The family of breed `B`.
pub struct Equine<B> {
    pub type_id: u16,
    horse: u16,
    donkey: u16,
    mule: u16,
    llamas: Vec<u16>,
    /// Every type of the family.
    kin: Vec<u16>,
    wolf: u16,
    zombies: Vec<u16>,
    illagers: Vec<u16>,
    tempt: Vec<i32>,
    foods: Vec<(i32, feeding::Food)>,
    dandelion: i32,
    /// The item its chest is.
    chest: i32,
    breed: PhantomData<B>,
}

impl<B: Of> Equine<B> {
    pub fn new(facts: &MobFacts) -> Result<Equine<B>, String> {
        let entity = |n: &str| facts.entities.id(n).ok_or_else(|| format!("no {n}"));
        let types = |names: &[&str]| -> Result<Vec<u16>, String> {
            names.iter().map(|n| entity(n)).collect()
        };
        let tag = match B::BREED {
            Breed::Zombie => "minecraft:zombie_horse_food",
            Breed::Camel => "minecraft:camel_food",
            Breed::CamelHusk => "minecraft:camel_husk_food",
            b if b.llama() => "minecraft:llama_tempt_items",
            _ => "minecraft:horse_tempt_items",
        };
        let llamas = types(&["minecraft:llama", "minecraft:trader_llama"])?;
        let mut kin = types(&[
            "minecraft:horse",
            "minecraft:donkey",
            "minecraft:mule",
            "minecraft:skeleton_horse",
            "minecraft:zombie_horse",
        ])?;
        kin.extend(&llamas);
        Ok(Equine {
            type_id: entity(B::TYPE)?,
            horse: entity("minecraft:horse")?,
            donkey: entity("minecraft:donkey")?,
            mule: entity("minecraft:mule")?,
            llamas,
            kin,
            wolf: entity("minecraft:wolf")?,
            zombies: types(&[
                "minecraft:zombie",
                "minecraft:zombie_villager",
                "minecraft:husk",
                "minecraft:drowned",
                "minecraft:frostbite",
            ])?,
            illagers: types(&[
                "minecraft:evoker",
                "minecraft:illusioner",
                "minecraft:pillager",
                "minecraft:vindicator",
            ])?,
            tempt: crate::mobs::monsters::item_tag(facts, tag),
            foods: feeding::foods(facts, B::BREED)?,
            dandelion: super::item(facts, "minecraft:golden_dandelion")
                .ok_or("no minecraft:golden_dandelion")?,
            chest: super::item(facts, "minecraft:chest").ok_or("no minecraft:chest")?,
            breed: PhantomData,
        })
    }

    /// The types it breeds with, and follows as a foal: its own class's.
    fn mates(&self) -> Vec<u16> {
        match B::BREED {
            Breed::Llama => self.llamas.clone(),
            Breed::TraderLlama | Breed::Camel | Breed::CamelHusk => vec![self.type_id],
            _ => self.kin.clone(),
        }
    }

    fn parents(&self) -> Vec<u16> {
        match B::BREED {
            Breed::Llama => self.llamas.clone(),
            _ => vec![self.type_id],
        }
    }

    fn horse_goals(&self) -> Registered {
        let mut goals = vec![
            Registration::new(
                1,
                "RunAroundLikeCrazyGoal",
                MOVE,
                goals::RunAround::new(1.2),
            ),
            Registration::new(
                2,
                "BreedGoal",
                MOVE | LOOK,
                BreedGoal::among(1.0, self.mates()),
            ),
            Registration::new(
                4,
                "FollowParentGoal",
                0,
                FollowParent::among(1.0, self.parents()),
            ),
            stroll(6),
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
            Registration::new(9, "RandomStandGoal", 0, goals::RandomStand::new()),
        ];
        if B::BREED != Breed::Skeleton {
            goals.push(Registration::new(0, "FloatGoal", JUMP, Float::new()));
        }
        if !matches!(B::BREED, Breed::Skeleton | Breed::Zombie) {
            goals.push(Registration::new(
                1,
                "MountPanicGoal",
                MOVE,
                Panic::new(1.2, None),
            ));
        }
        if B::BREED != Breed::Skeleton {
            goals.push(self.tempted(3));
        } else {
            goals.push(Registration::new(1, "SkeletonTrapGoal", 0, trap::Trap));
        }
        Registered {
            goals,
            targets: Vec::new(),
        }
    }

    fn tempted(&self, priority: i32) -> Registration {
        let items = ItemTest::Set(self.tempt.clone());
        Registration::new(
            priority,
            "TemptGoal",
            MOVE | LOOK,
            Tempt::new(1.25, items, false, 2.5),
        )
    }

    fn llama_goals(&self) -> Registered {
        let hunt = |types: &[u16]| {
            Registration::new(
                2,
                "NearestAttackableTargetGoal",
                TARGET,
                NearestAttackableTarget::new(
                    TargetKind::Mob,
                    Some(MobTypes::Types(types.to_vec())),
                    true,
                    TargetOptions::default(),
                ),
            )
        };
        let mut goals = vec![
            Registration::new(0, "FloatGoal", JUMP, Float::new()),
            Registration::new(
                1,
                "RunAroundLikeCrazyGoal",
                MOVE,
                goals::RunAround::new(1.2),
            ),
            Registration::new(
                2,
                "LlamaFollowCaravanGoal",
                MOVE,
                goals::FollowCaravan::new(self.llamas.clone()),
            ),
            Registration::new(
                3,
                "RangedAttackGoal",
                MOVE | LOOK,
                RangedAttack::new(1.25, 40, 40, 20.0, SPIT),
            ),
            Registration::new(3, "PanicGoal", MOVE, Panic::new(1.2, None)),
            Registration::new(
                4,
                "BreedGoal",
                MOVE | LOOK,
                BreedGoal::among(1.0, self.mates()),
            ),
            self.tempted(5),
            Registration::new(
                6,
                "FollowParentGoal",
                0,
                FollowParent::among(1.0, self.parents()),
            ),
            stroll(7),
            Registration::new(
                8,
                "LookAtPlayerGoal",
                LOOK,
                LookAtPlayer::new(6.0, 0.02, false, None),
            ),
            Registration::new(
                9,
                "RandomLookAroundGoal",
                MOVE | LOOK,
                RandomLookAround::new(),
            ),
        ];
        let mut targets = vec![
            Registration::new(1, "LlamaHurtByTargetGoal", TARGET, goals::SpitBack::new()),
            Registration::new(
                2,
                "LlamaAttackWolfGoal",
                TARGET,
                goals::wild_wolf(self.wolf),
            ),
        ];
        if B::BREED == Breed::TraderLlama {
            goals.push(Registration::new(
                1,
                "PanicGoal",
                MOVE,
                Panic::new(2.0, None),
            ));
            targets.push(Registration::new(
                1,
                "TraderLlamaDefendWanderingTraderGoal",
                TARGET,
                goals::DefendTrader::new(),
            ));
            targets.push(hunt(&self.zombies));
            targets.push(hunt(&self.illagers));
        }
        Registered { goals, targets }
    }

    // ## Its tick

    /// `aiStep`'s grazing: over grass it lowers its head for 50 ticks.
    fn graze(&self, t: &mut Turn) {
        let eating = flag(t.data(), "eating");
        let mut ridden = t.mob.body.mob.riding.is_vehicle();
        if B::BREED == Breed::Skeleton {
            let o = own(t);
            if o.sprung {
                ridden = true;
                put(t, EquineOwn { sprung: false, ..o });
            }
        }
        if !eating && !ridden && t.int(300) == 0 {
            let [x, y, z] = t.block();
            let below = t.level.block([x, y - 1, z]);
            if below.is_some_and(|s| t.level.facts.blocks.is(s, "grass_block")) {
                t.mob.body.data.set("eating", Value::bool(true));
            }
        }
        if flag(t.data(), "eating") {
            let mut o = own(t);
            o.eating += 1;
            if o.eating > GRAZE {
                o.eating = 0;
                t.mob.body.data.set("eating", Value::bool(false));
            }
            put(t, o);
        }
    }

    /// `TraderLlama.maybeDespawn`: with its trader it goes as that does.
    fn despawn(&self, t: &mut Turn) {
        let trader = leash::leader(t);
        let mob = &t.mob.body.mob;
        let one_rider = mob.riding.passengers.len() == 1;
        if tamable::tame(t.data())
            || (mob.leash.is_some() && trader.is_none())
            || mob.persistent
            || t.data().age_locked().unwrap_or(false)
            || (one_rider && t.sensing.mob(&mob.riding.passengers[0].uuid).is_none())
        {
            return;
        }
        let left = trader.map_or_else(|| int(t.data(), "despawn_delay"), |t| t.despawn_delay) - 1;
        t.mob.body.data.set("despawn_delay", Value::Int(left));
        if left <= 0 {
            t.mob.body.mob.leash = None;
            t.effect(Effect::Discard);
        }
    }

    /// `AbstractHorse.tick` after its super: its poses' timers and how far
    /// it has reared.
    fn poses(&self, t: &mut Turn) {
        let mut o = own(t);
        if o.mouth > 0 {
            o.mouth += 1;
            if o.mouth > MOUTH {
                o.mouth = 0;
                t.mob.body.data.set("mouth", Value::bool(false));
            }
        }
        if o.stand > 0 {
            o.stand -= 1;
            if o.stand == 0 {
                t.mob.body.data.set("standing", Value::bool(false));
            }
        }
        o.rear_before = o.rear;
        o.rear = if flag(t.data(), "standing") {
            (o.rear + ((1.0 - o.rear) * 0.4 + 0.05)).min(1.0)
        } else {
            (o.rear + ((0.8 * o.rear * o.rear * o.rear - o.rear) * 0.6 - 0.05)).max(0.0)
        };
        put(t, o);
        // Its rider sits where the pose was a tick before
        // (`getPassengerAttachmentPoint`).
        t.mob.body.mob.riding.seat_shift = [0.15, -0.7].map(|v| v * f64::from(o.rear_before));
    }

    /// `canParent`, but for its love and age, which every animal shares.
    fn fit(&self, facts: &MobFacts, body: &Body) -> bool {
        let mob = &body.mob;
        B::BREED.tamed(&body.data)
            && !mob.riding.is_vehicle()
            && !mob.riding.is_passenger()
            && mob.living.health.value >= hooks::attribute(facts, self.type_id, mob, HEALTH)
    }

    /// `Llama.spit`: its spit at a third of the target's height, a fifth of
    /// the distance higher, and its sound.
    fn spit(&self, t: &mut Turn, target: &Seen) {
        let turn = f(t.mind.body_yaw * f(std::f64::consts::PI / 180.0));
        let away = f(t.width + 1.0) * 0.5;
        let from = [
            t.x() - away * fmath::sin(turn),
            t.eye_y() - f(0.1),
            t.z() + away * fmath::cos(turn),
        ];
        let xd = target.x() - t.x();
        let yd = target.y() + target.height * 0.3333333333333333 - from[1];
        let zd = target.z() - t.z();
        let up = (xd * xd + zd * zd).sqrt() * f(0.2);
        let mut random = LegacyRandom::new(t.next_seed());
        let velocity = shoot(&mut random, [xd, yd + up, zd], 1.5, 10.0);
        t.effect(crate::mobs::monsters::blaze::projectile(
            t,
            "minecraft:llama_spit",
            from,
            velocity,
        ));
        let (a, b) = (t.random.float(), t.random.float());
        t.play(
            "minecraft:entity.llama.spit",
            1.0,
            f64::from(1.0 + (a - b) * 0.2),
        );
        put(
            t,
            EquineOwn {
                spat: true,
                ..own(t)
            },
        );
    }

    /// `playStepSound`, by the block it stepped on; a ridden one gallops.
    fn step(&self, t: &mut Turn, (at, on): ([i32; 3], u16)) {
        if B::BREED.llama() {
            return t.step((at, on));
        }
        let facts = t.level.facts;
        if B::BREED.camel() {
            return camel::step(t, B::BREED, on);
        }
        let sound = |state| facts.ai.step(facts.blocks.block_id(state)?);
        let Some(under) = sound(on).filter(|s| !s.liquid) else {
            return;
        };
        let above = t.level.block([at[0], at[1] + 1, at[2]]);
        let snow = above.filter(|&s| facts.blocks.is(s, "snow"));
        let step = snow.and_then(sound).unwrap_or(under);
        let volume = f64::from(step.volume * 0.15);
        let pitch = f64::from(step.pitch);
        let baby = age(t.data()) < 0;
        let ridden = t.mob.body.mob.riding.is_vehicle() && !B::BREED.chested();
        if !ridden {
            let name = match (step.wood, baby) {
                (true, _) => "minecraft:entity.horse.step_wood",
                (false, true) => "minecraft:entity.baby_horse.step",
                (false, false) => "minecraft:entity.horse.step",
            };
            t.sound(name, volume, pitch);
            return;
        }
        let mut o = own(t);
        o.gallop += 1;
        put(t, o);
        if o.gallop <= 5 {
            t.sound("minecraft:entity.horse.step_wood", volume, pitch);
        } else if o.gallop % 3 == 0 {
            t.sound("minecraft:entity.horse.gallop", volume, pitch);
            if B::BREED == Breed::Horse && t.int(10) == 0 {
                let breath = Breed::Horse.sound("breathe", baby);
                t.sound(&breath, f64::from(step.volume * 0.6), pitch);
            }
        }
    }
}

fn stroll(priority: i32) -> Registration {
    Registration::new(
        priority,
        "WaterAvoidingRandomStrollGoal",
        MOVE,
        RandomStroll::new(
            0.7,
            StrollOptions {
                water_avoiding: true,
                ..StrollOptions::default()
            },
        ),
    )
}

/// `Projectile.shoot` along `direction` with `power` and `uncertainty`, off
/// by the projectile's own random.
fn shoot(random: &mut LegacyRandom, direction: [f64; 3], power: f64, uncertainty: f64) -> [f64; 3] {
    let spread = 0.0172275 * uncertainty;
    crate::mobs::monsters::blaze::normalize(direction).map(|v| {
        let (a, b) = (random.double(), random.double());
        (v + spread * (a - b)) * power
    })
}

impl<B: Of> Species for Equine<B> {
    const TYPE: &'static str = B::TYPE;
    const MODULE: &'static str = B::MODULE;

    // `AbstractHorse.positionRider`.
    fn turns_riders(&self) -> bool {
        true
    }

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        if B::BREED.camel() {
            // It thinks with a brain.
            Registered::default()
        } else if B::BREED.llama() {
            self.llama_goals()
        } else {
            self.horse_goals()
        }
    }

    fn navigation(&self) -> NavSpec {
        NavSpec {
            required_length: B::BREED.llama().then_some(40),
            can_float: B::BREED.camel(),
            can_walk_over_fences: B::BREED.camel(),
            ..NavSpec::default()
        }
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let no = || Value::bool(false);
        let mut data = vec![
            (Atom::from_static("tame"), no()),
            (Atom::from_static("owner"), NIL),
            (Atom::from_static("temper"), Value::Int(0)),
            (Atom::from_static("bred"), no()),
            (Atom::from_static("eating"), no()),
            (Atom::from_static("standing"), no()),
            (Atom::from_static("mouth"), no()),
        ];
        if B::BREED == Breed::Horse || B::BREED.llama() {
            data.push((Atom::from_static("variant"), Value::Int(0)));
        }
        if B::BREED.chested() {
            data.push((Atom::from_static("chest"), no()));
            data.push((Atom::from_static("items"), Value::Map(Map::new())));
        }
        if B::BREED.llama() {
            data.push((Atom::from_static("strength"), Value::Int(0)));
        }
        if B::BREED == Breed::Skeleton {
            data.push((Atom::from_static("trap"), no()));
            data.push((Atom::from_static("trap_time"), Value::Int(0)));
        }
        if B::BREED.camel() {
            data.push((Atom::from_static("dash"), no()));
            data.push((Atom::from_static("pose_tick"), Value::Int(0)));
            data.push((Atom::from_static("pose"), Value::atom("standing")));
        }
        if B::BREED == Breed::TraderLlama {
            data.push((
                Atom::from_static("despawn_delay"),
                Value::Int(DESPAWN_DELAY),
            ));
        }
        data
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let bits = [
            ("tame", 2),
            ("bred", 8),
            ("eating", 16),
            ("standing", 32),
            ("mouth", 64),
        ];
        let flags = bits.iter().filter(|(key, _)| flag(data, key));
        let mut fields = vec![(
            Atom::from_static("horse_flags"),
            Value::Int(flags.map(|(_, bit)| bit).sum()),
            Value::Int(0),
        )];
        let mut number = |field, key| {
            let value = Value::Int(int(data, key));
            fields.push((Atom::from_static(field), value, Value::Int(0)));
        };
        if B::BREED == Breed::Horse {
            number("horse_variant", "variant");
        }
        if B::BREED.llama() {
            number("llama_strength", "strength");
            number("llama_variant", "variant");
        }
        if B::BREED.camel() {
            number("camel_last_pose_change_tick", "pose_tick");
            fields.push((
                Atom::from_static("camel_dash"),
                Value::bool(flag(data, "dash")),
                Value::bool(false),
            ));
        }
        if B::BREED.chested() {
            fields.push((
                Atom::from_static("horse_chest"),
                Value::bool(flag(data, "chest")),
                Value::bool(false),
            ));
        }
        fields
    }

    // ## Its young

    fn offspring(&self, _a: &Animal<Self>, _t: &mut Turn, _p: &FamilyData) -> Vec<(Atom, Value)> {
        Vec::new()
    }

    fn child(&self, _a: &Animal<Self>, t: &mut Turn, partner: Option<&Seen>) -> Option<Body> {
        self.foal(t, partner)
    }

    /// `canMate`: a horse with a donkey and each with its own, llamas with
    /// llamas, both able to be a parent.
    fn can_mate(&self, t: &Turn, partner: &Seen) -> bool {
        let kind = partner.type_id.is_some_and(|p| match B::BREED {
            Breed::Horse | Breed::Donkey => p == self.horse || p == self.donkey,
            Breed::Llama | Breed::TraderLlama => self.llamas.contains(&p),
            Breed::Camel => p == self.type_id,
            _ => false,
        });
        if !kind || partner.age < 0 || age(t.data()) < 0 {
            return false;
        }
        self.fit(t.level.facts, &t.mob.body) && other(t, &partner.uuid()).is_some_and(|o| o.fit)
    }

    fn can_fall_in_love(&self, _body: &Body) -> bool {
        !matches!(B::BREED, Breed::Zombie | Breed::CamelHusk)
    }

    /// `canBeABaby`.
    fn young(&self) -> bool {
        B::BREED != Breed::CamelHusk
    }

    /// `canAgeUp`: the undead stay foals.
    fn grows(&self) -> bool {
        !matches!(B::BREED, Breed::Skeleton | Breed::Zombie)
    }

    fn finalize(&self, _a: &Animal<Self>, t: &mut Turn, reason: &Atom) {
        offspring::finalize(B::BREED, t, reason, &mut offspring::Herd::default());
    }

    /// `readAdditionalSaveData` keeps a llama's strength and coat within
    /// bounds.
    fn loaded(&self, _rules: &Rules, body: &mut Body) {
        if B::BREED.llama() {
            let data = &mut body.data;
            let strength = int(data, "strength").clamp(1, 5);
            data.set("strength", Value::Int(strength));
            let variant = int(data, "variant").clamp(0, 3);
            data.set("variant", Value::Int(variant));
        }
        if B::BREED.chested() {
            gear::fit_chest(B::BREED, &mut body.data);
        }
        if B::BREED.camel() {
            camel::loaded(&mut body.data);
        }
    }

    // ## Its brain

    fn brain(&self) -> Option<&dyn BrainFamily> {
        B::BREED.camel().then_some(self as &dyn BrainFamily)
    }

    /// `CamelLookControl`: one that is steered looks where it is steered.
    fn look_control(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        B::BREED.camel() && t.mob.body.mob.riding.controller.is_some()
    }

    fn max_yaw(&self, _t: &Turn) -> Option<f64> {
        B::BREED.camel().then_some(30.0)
    }

    /// `CamelBodyRotationControl`.
    fn holds_body(&self, t: &Turn) -> bool {
        B::BREED.camel() && camel::stays(t)
    }

    fn move_control(&self, _a: &Animal<Self>, t: &mut Turn) {
        if B::BREED.camel() {
            camel::move_control(t, B::BREED);
        }
    }

    // ## Its tick

    /// A fresh mind has no timers: the poses they end are over.
    fn tick_start(&self, _a: &Animal<Self>, t: &mut Turn) {
        if t.mind.own.family.is_none() {
            t.mob.body.data.set("standing", Value::bool(false));
            t.mob.body.data.set("mouth", Value::bool(false));
            put(t, EquineOwn::default());
        }
        if B::BREED.camel() {
            camel::tick_start(t);
        }
    }

    /// `aiStep` before its super: one tick in 200 it swishes its tail, which
    /// only its client shows.
    fn before_ai(&self, _a: &Animal<Self>, t: &mut Turn) {
        t.int(200);
    }

    fn immobile(&self, body: &Body) -> bool {
        flag(&body.data, "eating") || (B::BREED.rears() && flag(&body.data, "standing"))
    }

    /// `aiStep` after its super. A bred foal's `followMommy` only looks for
    /// a path and is left out.
    fn settle(&self, _a: &Animal<Self>, t: &mut Turn) {
        if t.int(900) == 0 {
            feeding::heal(t.attribute(HEALTH), &mut t.mob.body, 1.0);
        }
        if !B::BREED.llama() {
            self.graze(t);
        }
        if B::BREED == Breed::TraderLlama {
            self.despawn(t);
        }
        if B::BREED == Breed::Skeleton && flag(t.data(), "trap") && !t.mob.body.mob.persistent {
            let time = int(t.data(), "trap_time");
            t.mob.body.data.set("trap_time", Value::Int(time + 1));
            if time >= TRAP_LIFE {
                t.effect(Effect::Discard);
            }
        }
    }

    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        self.poses(t);
        if B::BREED.camel() {
            camel::after_tick(t, B::BREED);
        }
    }

    fn sensed_own(&self) -> bool {
        true
    }

    /// Its caravan, and what a mate and a follower ask of its body.
    fn own_sensed(&self, facts: &MobFacts, mob: &NativeMob) -> Option<Box<dyn Opaque>> {
        let state = mob.body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
        let kept = state.and_then(|s| s.own.family::<EquineOwn>()).copied();
        Some(Box::new(EquineOwn {
            leashed: mob.body.mob.leash.is_some(),
            fit: self.fit(facts, &mob.body),
            bases: self.bases(facts, &mob.body),
            ..kept.unwrap_or_default()
        }))
    }

    fn own_change(&self, own: &mut Own, change: &dyn Opaque) {
        if let Some(CaravanTail(tail)) = change.as_any().downcast_ref() {
            let kept = own.family::<EquineOwn>().copied().unwrap_or_default();
            keep(
                own,
                EquineOwn {
                    tail: *tail,
                    ..kept
                },
            );
        }
    }

    // ## Its movement

    fn rooted(&self, body: &Body) -> bool {
        B::BREED.camel() && camel::rooted(body)
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        B::BREED.camel().then(|| camel::dimensions(body)).flatten()
    }

    /// `Camel.canAddPassenger`; a hand only sets two on it.
    fn seats(&self, _body: &Body, _eye: f64) -> usize {
        if B::BREED.camel() { 3 } else { 1 }
    }

    fn seat(&self, body: &Body, height: f64, place: Place) -> Option<[f64; 3]> {
        B::BREED.camel().then(|| camel::seat(body, height, place))
    }

    /// `onClimbable` is false.
    fn climbs(&self, _body: &Body) -> Option<bool> {
        Some(false)
    }

    /// Nothing pushes a ridden one (`isPushable`); water hardly
    /// slows a skeleton horse (`getWaterSlowDown`).
    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            pushable_ridden: false,
            slow_down: if B::BREED == Breed::Skeleton {
                0.96
            } else {
                0.8
            },
            ..KindMotion::default()
        }
    }

    /// `causeFallDamage`: past a block a horse is heard landing; a llama is
    /// not hurt by less than six.
    fn fell(&self, rules: &Rules, body: &Body, distance: f64, events: &mut Vec<Event>) -> bool {
        if B::BREED.llama() {
            return distance >= 6.0;
        }
        if distance > 1.0 {
            let name = if age(&body.data) < 0 {
                "minecraft:entity.baby_horse.land"
            } else {
                "minecraft:entity.horse.land"
            };
            events.push(Event::Sound {
                sound: SoundRef::Name(name.to_owned()),
                source: rules.facts.combat.mob_sounds(self.type_id).source,
                volume: f(0.4),
                pitch: 1.0,
            });
        }
        true
    }

    fn bears_falls(&self) -> bool {
        true
    }

    // ## Its gear

    /// `canUseSlot`: a donkey and a mule are saddled tame and grown.
    fn uses_slot(&self, body: &Body, slot: Slot) -> bool {
        !(matches!(B::BREED, Breed::Donkey | Breed::Mule) || B::BREED.camel())
            || slot != Slot::Saddle
            || (B::BREED.tamed(&body.data) && age(&body.data) >= 0 && living_mob::alive(&body.mob))
    }

    fn equip_sound(&self, _body: &Body, slot: Slot) -> Option<&'static str> {
        match B::BREED {
            Breed::Camel if slot == Slot::Saddle => Some("minecraft:entity.camel.saddle"),
            Breed::CamelHusk if slot == Slot::Saddle => Some("minecraft:entity.camel_husk.saddle"),
            _ => None,
        }
    }

    fn takes_dispensed(&self, body: &Body, slot: Slot) -> bool {
        matches!(slot, Slot::Body | Slot::Saddle) && B::BREED.tamed(&body.data)
    }

    fn mount(&self, body: &Body) -> Option<Mount> {
        Some(Mount {
            tame: B::BREED.tamed(&body.data),
            columns: gear::columns(B::BREED, &body.data),
        })
    }

    fn set_chest(&self, body: &mut Body, on: bool) -> bool {
        if B::BREED.chested() && flag(&body.data, "chest") != on {
            body.data.set("chest", Value::bool(on));
            body.data.set("items", Value::Map(Map::new()));
        }
        B::BREED.chested()
    }

    fn carried(&self, body: &mut Body) -> Vec<Value> {
        gear::spill(&mut body.data, self.chest)
    }

    // ## Its rider

    /// `getControllingPassenger`: a player rides a saddled one as it likes.
    fn drivable(&self, body: &Body) -> bool {
        body.mob.equipment.get(Slot::Saddle).is_some()
    }

    /// `tickRidden`: it turns as its rider looks, its nose half as far; a
    /// camel that keeps its place keeps its own. Not ridden forward, its
    /// gallop starts over.
    fn ridden(&self, t: &mut Turn, yaw: f64, pitch: f64) {
        let driven = t.mob.body.mob.riding.driven.as_ref();
        if driven.is_some_and(|d| !d.forward) {
            put(
                t,
                EquineOwn {
                    gallop: 0,
                    ..own(t)
                },
            );
        }
        let (yaw, pitch) = if B::BREED.camel() && camel::stays(t) {
            (t.mob.body.yaw, t.mob.body.pitch as f32)
        } else {
            (yaw, pitch as f32 * 0.5)
        };
        let yaw = f64::from(yaw as f32 % 360.0);
        let body = &mut t.mob.body;
        body.yaw = yaw;
        body.head_yaw = yaw;
        body.pitch = f64::from(pitch % 360.0);
        t.mind.body_yaw = yaw;
    }

    fn slowed(&self, t: &mut Turn) {
        let o = own(t);
        if o.gallop != 0 {
            put(t, EquineOwn { gallop: 0, ..o });
        }
    }

    /// `handleStartJump`: it rears as its rider's client makes it jump.
    fn jumps(&self, i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        let body = &mut i.mob.body;
        if !self.drivable(body) || body.mob.riding.front_player() != i.request.player {
            return None;
        }
        if B::BREED.camel() {
            let volume = i.rules.facts.ai.mob(self.type_id).map_or(1.0, |a| a.volume);
            return camel::dash(i, B::BREED, volume);
        }
        rear(B::BREED, body);
        let name = match B::BREED {
            Breed::Donkey | Breed::Mule => B::BREED.sound("jump", false),
            Breed::Skeleton if body.mob.motion.water > 0.0 => B::BREED.sound("jump_water", false),
            _ => Breed::Horse.sound("jump", false),
        };
        Some(vec![InteractEvent::Sound {
            sound: i.sound(&name),
            source: "neutral",
            volume: f(0.4),
            pitch: 1.0,
        }])
    }

    /// `followLeashSpeed` and `onElasticLeashPull`.
    fn quad_lead(&self) -> bool {
        !B::BREED.llama()
    }

    fn leash_speed(&self) -> f64 {
        if B::BREED.llama() { 2.0 } else { 1.0 }
    }

    fn pulled(&self, t: &mut Turn) {
        t.mob.body.data.set("eating", Value::bool(false));
        if B::BREED.camel() {
            camel::pulled(t, B::BREED);
        }
    }

    /// `canBeLeashed` of a zombie horse and a camel husk.
    fn leash_allowed(&self, body: &Body) -> bool {
        if B::BREED == Breed::CamelHusk {
            return !camel::carries_mob(body);
        }
        B::BREED != Breed::Zombie
            || tamable::tame(&body.data)
            || body.mob.riding.controller.is_none()
    }

    fn step_sound(&self, _a: &Animal<Self>, t: &mut Turn, on: ([i32; 3], u16)) {
        self.step(t, on);
    }

    /// `SkeletonHorse.playSwimSound` and `getSwimSound`.
    fn swim(&self, t: &mut Turn, volume: f64) -> Option<(&'static str, f64)> {
        if B::BREED != Breed::Skeleton {
            return None;
        }
        const SWIM: &str = "minecraft:entity.skeleton_horse.swim";
        const STEP: &str = "minecraft:entity.skeleton_horse.step_water";
        if !t.on_ground() {
            return Some((SWIM, f64::from((volume as f32 * 25.0).min(0.1))));
        }
        let name = if t.mob.body.mob.riding.is_vehicle() {
            let mut o = own(t);
            o.gallop += 1;
            put(t, o);
            match o.gallop {
                ..=5 => STEP,
                n if n % 3 == 0 => "minecraft:entity.skeleton_horse.gallop_water",
                _ => SWIM,
            }
        } else {
            STEP
        };
        Some((name, f(0.3)))
    }

    // ## Its voice

    fn ambient_sound(&self, _a: &Animal<Self>, t: &mut Turn) -> Option<Option<i32>> {
        let which = if B::BREED == Breed::Skeleton && t.submerged() {
            "ambient_water"
        } else {
            "ambient"
        };
        let name = B::BREED.sound(which, age(t.data()) < 0);
        Some(t.level.facts.sounds.id(&name))
    }

    fn sound(&self, _a: &Animal<Self>, body: &Body, which: SoundKind) -> Option<SoundRef> {
        let which = match which {
            SoundKind::Hurt => "hurt",
            SoundKind::Death => "death",
        };
        let name = B::BREED.sound(which, age(&body.data) < 0);
        Some(SoundRef::Name(name))
    }

    // ## Its fights

    /// `hurtServer`: one hurt in three makes it rear.
    fn hurt(&self, body: &mut Body, _hit: &Hit) {
        let Some(mind) = body.mob.ai.as_mut() else {
            return;
        };
        if mind.random.int(3) == 0 {
            rear(B::BREED, body);
        }
    }

    /// `Camel.actuallyHurt`: it is on its feet at once.
    fn landed(
        &self,
        _rules: &Rules,
        body: &mut Body,
        _uuid: &Uuid,
        _hit: &Hit,
        _events: &mut Vec<Event>,
    ) {
        if B::BREED.camel() {
            camel::hurt(body);
        }
    }

    fn dies(&self, body: &mut Body) {
        if B::BREED.camel() {
            camel::hurt(body);
        }
    }

    fn perform(&self, t: &mut Turn, tag: Tag, target: &Seen) {
        if tag == SPIT {
            self.spit(t, target);
        }
    }

    // ## A player's hand

    fn own_interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Option<Outcome> {
        // `interact` of a zombie horse and a camel husk.
        i.mob.body.mob.persistent |= matches!(B::BREED, Breed::Zombie | Breed::CamelHusk);
        Some(self.handled(a, i))
    }
}

/// Every type of the family.
pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn crate::mobs::kinds::Kind>>, String> {
    fn kind<B: Of>(facts: &MobFacts) -> Result<Box<dyn crate::mobs::kinds::Kind>, String> {
        Ok(Box::new(Animal::new(facts, Equine::<B>::new(facts)?)?))
    }
    Ok(vec![
        kind::<Horse>(facts)?,
        kind::<Donkey>(facts)?,
        kind::<Mule>(facts)?,
        kind::<SkeletonHorse>(facts)?,
        kind::<ZombieHorse>(facts)?,
        kind::<Llama>(facts)?,
        kind::<TraderLlama>(facts)?,
        kind::<Camel>(facts)?,
        kind::<CamelHusk>(facts)?,
    ])
}

/// A fresh body of type `name` (`EntityType.create`).
fn fresh(t: &Turn, type_id: u16) -> Option<Body> {
    let rules = t.ctx?.rules;
    let name = rules.facts.entities.name(type_id)?;
    let ty = crate::mobs::living::mob::Type::of(rules.facts, name)?;
    Some(living_body::fresh(rules, ty))
}
