//! A native mob's state (VMC-081d), field for field what the Elixir holds:
//! the store entry's uuid, position and hops (`NativeMob`), the body
//! (`Valimc.Entity.Body`), its living part (`Valimc.Entity.Mob`), the
//! `LivingEntity` state (`Valimc.Living` and `Valimc.Living.Health` /
//! `Freezing`), the travel state (`Valimc.Entity.MobMotion`) and the mind
//! (`Valimc.AI.Mind`: its saved random and brain memories, plus the live
//! `MindState` the AI keeps between ticks). Names follow the Elixir fields.
//!
//! Numbers keep the Elixir representation: every float is an `f64` holding
//! the exact bits the Elixir term holds (often an `f32` value widened; the
//! rules round as Java does), so a record writes back what it read. Integers
//! that vanilla holds in a Java `int` are `i32`. Items (`%ItemStack{}`), a
//! custom name's text component, a death's pending drops and brain memories
//! are terms the core does not interpret: `Value`s.
//!
//! Family data (`Body.data`, atom-keyed, its key set fixed by type and
//! checked on restore) is a `FamilyData`: the type's fields in key order as
//! `(Atom, Value)` pairs, so any family's data is held exactly whatever its
//! fields, with O(1) typed access to the fields many families share and
//! hot paths read (an `AgeableMob`'s `age`, `forced_age`, `age_locked`,
//! `in_love`, `love_cause`; a zombie or piglin's `baby`) through slot
//! indices resolved once when the data is made. A family that moves native
//! reads its own fields by name (`get`/`set`); the key set never changes
//! after construction, as `Body.restore` requires.
//!
//! The parts a turn rarely changes and whose terms are deep (family data,
//! equipment, attribute overrides) are shared behind an `Arc` (VMC-081j):
//! a copy of a mob (a turn's fallback, a sensed row's data, a row key) is a
//! reference count, and a write copies the part only while another holder
//! shares it (`Arc::make_mut`). A write of a value a field already holds
//! (the same integer, atom or float bits) changes nothing and copies nothing.

use super::random::LegacyRandom;
use super::sensing::Ref;
use super::term::{Atom, Value, same_text};
use std::sync::Arc;

/// A mob in a native section: the store entry (`%{entity: %{uuid, x, y,
/// z}, body, hops}`) of a living body.
#[derive(Clone, Debug, PartialEq)]
pub struct NativeMob {
    pub uuid: [u8; 16],
    /// The entry's `x`, `y`, `z`.
    pub position: [f64; 3],
    /// The handoffs it made (`Store` entry `hops`).
    pub hops: u64,
    pub body: Body,
}

/// `Valimc.Entity.Body` of a mob.
#[derive(Clone, Debug, PartialEq)]
pub struct Body {
    /// The entity type's id, e.g. `"minecraft:cow"` (`type`).
    pub entity_type: String,
    pub yaw: f64,
    pub pitch: f64,
    pub head_yaw: f64,
    pub velocity: [f64; 3],
    pub on_ground: bool,
    pub no_gravity: bool,
    pub data: FamilyData,
    pub mob: Mob,
    /// A name tag's text component; Elixir truthiness decides whether a
    /// record has it.
    pub custom_name: Option<Value>,
    /// What generation gave it, as SNBT.
    pub preserved: Option<Vec<u8>>,
    /// `portalCooldown`, 0..=32767.
    pub portal_cooldown: i32,
}

impl Body {
    /// `Entity.isSilent`, which only its kept text says.
    pub fn silent(&self) -> bool {
        self.keeps(b"Silent:1b")
    }

    /// `isPermanentlyInvulnerable` (`Invulnerable`), which only its kept text
    /// says but for the kinds that hold it themselves.
    pub fn invulnerable(&self) -> bool {
        self.keeps(b"Invulnerable:1b")
    }

    fn keeps(&self, flag: &[u8]) -> bool {
        self.preserved
            .as_ref()
            .is_some_and(|kept| kept.windows(flag.len()).any(|w| w == flag))
    }
}

/// `Valimc.Entity.Mob`: the `LivingEntity` and `Mob` state of a body.
#[derive(Clone, Debug, PartialEq)]
pub struct Mob {
    pub living: Living,
    pub equipment: Equipment,
    /// Attribute overrides over the type's defaults, by attribute id.
    pub attributes: Attributes,
    /// `ai`: nil until the mob first thinks or a record restores its random.
    pub ai: Option<Mind>,
    /// `NoAI`.
    pub no_ai: bool,
    pub motion: MobMotion,
    /// `lastHurtByPlayer` (a player uuid) while `player_memory` lasts.
    pub hurt_by_player: Option<[u8; 16]>,
    /// Ticks left of `hurt_by_player`, 0..=100.
    pub player_memory: i32,
    /// The uuid of the last living entity that hurt it (not saved).
    pub hurt_by: Option<[u8; 16]>,
    /// What a death the owner has not dropped yet leaves (not saved).
    pub death: Option<Value>,
    /// Mobs it releases that its owner has not spawned yet
    /// (`{:spawn_mob, type, position, data}`: Infested's silverfish; not
    /// saved).
    pub spawns: Vec<Value>,
    /// Whom the others it called since the group's last spawning go for
    /// (`Zombie.hurtServer`, VMC-097j; not saved).
    pub calls: Vec<Ref>,
    /// `PersistenceRequired`.
    pub persistent: bool,
    pub left_handed: bool,
    pub can_pick_up_loot: bool,
    /// Equipment drop chances by slot where not the default.
    pub drop_chances: DropChances,
    /// The spawn reason (`:natural`, `:spawner`, ...) whose `finalizeSpawn`
    /// is still to run.
    pub finalize: Option<Atom>,
    /// What its item gives it once that spawn finished (`mobs::patch`).
    pub patch: Option<Value>,
    pub leash: Option<Leash>,
    /// What it rides and what rides it (VMC-044e4, `mobs::riding`).
    pub riding: Riding,
    /// `Mob.setHomeTo`'s `{{x, y, z}, radius}`.
    pub home: Option<Home>,
    /// The item it is using (`useItem`).
    pub using: Option<Using>,
    /// What its enchantments do in the world, `{action, position}`, for its owner (not saved).
    pub enchanted: Vec<Value>,
    /// As its enchantments last looked about it (`living::enchanted`; not saved).
    pub looked: Option<Looked>,
    /// What the questions of its enchantments are (not saved).
    pub asked: Asked,
}

/// The answers to the questions of a mob's enchantments (`living::enchant::Question`), which
/// its owner gives when it is asked.
#[derive(Clone, Debug, PartialEq)]
pub struct Asked {
    pub answers: Vec<super::living::enchant::Answer>,
    /// How many ticks old they are, up to 255.
    pub age: u8,
    /// Whether its place waits for them.
    pub waits: bool,
}

impl Default for Asked {
    fn default() -> Self {
        Asked {
            answers: Vec::new(),
            age: u8::MAX,
            waits: false,
        }
    }
}

/// The block a mob was in (`lastPos`) and what it wore as its enchantments last looked about
/// it, and those of their location effects that hold (`activeLocationDependentEnchantments`).
#[derive(Clone, Debug, PartialEq)]
pub struct Looked {
    pub block: [i32; 3],
    pub worn: Equipment,
    pub active: Vec<(Slot, String, usize)>,
}

/// `EquipmentSlot`, in the equipment packet's numbering (`Mob.slots/0`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Slot {
    Mainhand = 0,
    Offhand = 1,
    Feet = 2,
    Legs = 3,
    Chest = 4,
    Head = 5,
    Body = 6,
    Saddle = 7,
}

impl Slot {
    pub const ALL: [Slot; 8] = [
        Slot::Mainhand,
        Slot::Offhand,
        Slot::Feet,
        Slot::Legs,
        Slot::Chest,
        Slot::Head,
        Slot::Body,
        Slot::Saddle,
    ];

    /// The slot's atom.
    pub fn name(self) -> &'static str {
        match self {
            Slot::Mainhand => "mainhand",
            Slot::Offhand => "offhand",
            Slot::Feet => "feet",
            Slot::Legs => "legs",
            Slot::Chest => "chest",
            Slot::Head => "head",
            Slot::Body => "body",
            Slot::Saddle => "saddle",
        }
    }

    pub fn from_name(name: &str) -> Option<Slot> {
        Slot::ALL.into_iter().find(|slot| slot.name() == name)
    }
}

/// Equipment by slot: each an `%ItemStack{}` term (shared, see the module
/// docs).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Equipment(pub Arc<[Option<Value>; 8]>);

impl Equipment {
    pub fn get(&self, slot: Slot) -> Option<&Value> {
        self.0[slot as usize].as_ref()
    }

    pub fn set(&mut self, slot: Slot, stack: Option<Value>) {
        Arc::make_mut(&mut self.0)[slot as usize] = stack;
    }

    /// The stacks by slot.
    pub fn slots(&self) -> &[Option<Value>; 8] {
        &self.0
    }

    /// Whether this is the very equipment `other` holds (one shared term,
    /// unchanged since it was shared).
    pub fn same(&self, other: &Equipment) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

/// Drop chances by slot (`DropChances`), only where set.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct DropChances(pub [Option<f64>; 8]);

impl DropChances {
    pub fn get(&self, slot: Slot) -> Option<f64> {
        self.0[slot as usize]
    }

    pub fn is_empty(&self) -> bool {
        self.0.iter().all(Option::is_none)
    }
}

/// Attribute overrides: `%{"minecraft:x" => %{base, modifiers}}`, kept
/// sorted by id (the map's order); shared (see the module docs).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Attributes(pub Arc<Vec<(String, AttributeOverride)>>);

impl Attributes {
    pub fn get(&self, id: &str) -> Option<&AttributeOverride> {
        // A mob has a few, and most of their names differ in length.
        self.0.iter().find(|(k, _)| k == id).map(|(_, o)| o)
    }

    /// The override of `id`, made empty (`%{base: nil, modifiers: []}`) if
    /// absent.
    pub fn entry(&mut self, id: &str) -> &mut AttributeOverride {
        let all = Arc::make_mut(&mut self.0);
        let i = match all.binary_search_by(|(k, _)| k.as_bytes().cmp(id.as_bytes())) {
            Ok(i) => i,
            Err(i) => {
                all.insert(i, (id.to_owned(), AttributeOverride::default()));
                i
            }
        };
        &mut all[i].1
    }

    /// `Map.delete(attributes, id)`.
    pub fn remove(&mut self, id: &str) {
        if let Ok(i) = self
            .0
            .binary_search_by(|(k, _)| k.as_bytes().cmp(id.as_bytes()))
        {
            Arc::make_mut(&mut self.0).remove(i);
        }
    }

    /// Whether these are the very overrides `other` holds (one shared
    /// term, unchanged since it was shared).
    pub fn same(&self, other: &Attributes) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }

    /// The modifier `id` of attribute `name` removed and, with `add`
    /// (`{amount, operation}`), added again after the rest; an override
    /// left without a base or modifiers goes (the Elixir's attribute
    /// toggles: a baby's speed, an enderman's attacking or a witch's
    /// drinking speed).
    pub fn toggle(&mut self, name: &str, id: &str, add: Option<(Number, i32)>) {
        // Toggled as it already stands (the same modifier last, or none):
        // nothing changes, and a shared term stays shared.
        let current = self.get(name);
        let modifiers = current.map_or(&[][..], |o| &o.modifiers[..]);
        let held = modifiers.iter().filter(|m| m.id == id).count();
        // (An empty override goes even when nothing is removed.)
        let empty = current.is_some_and(|o| o.base.is_none() && o.modifiers.is_empty());
        let unchanged = match add {
            None => held == 0 && !empty,
            Some((amount, operation)) => {
                held == 1
                    && modifiers.last().is_some_and(|m| {
                        m.id == id && m.amount == amount && m.operation == operation
                    })
            }
        };
        if unchanged {
            return;
        }
        let entry = self.entry(name);
        entry.modifiers.retain(|m| m.id != id);
        if let Some((amount, operation)) = add {
            entry.modifiers.push(Modifier {
                id: id.to_owned(),
                amount,
                operation,
            });
        }
        if entry.base.is_none() && entry.modifiers.is_empty() {
            self.remove(name);
        }
    }
}

/// One attribute's override.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct AttributeOverride {
    /// The base value replacing the type's, if any.
    pub base: Option<f64>,
    /// In order.
    pub modifiers: Vec<Modifier>,
}

/// `{id, amount, operation}`.
#[derive(Clone, Debug, PartialEq)]
pub struct Modifier {
    pub id: String,
    pub amount: Number,
    /// 0 add value, 1 add multiplied base, 2 add multiplied total.
    pub operation: i32,
}

/// A number kept as the term had it (an amount may be an integer).
#[derive(Clone, Copy, Debug)]
pub enum Number {
    Int(i64),
    Float(f64),
}

impl Number {
    pub fn as_f64(self) -> f64 {
        match self {
            Number::Int(i) => i as f64,
            Number::Float(f) => f,
        }
    }
}

impl PartialEq for Number {
    fn eq(&self, other: &Number) -> bool {
        match (self, other) {
            (Number::Int(a), Number::Int(b)) => a == b,
            (Number::Float(a), Number::Float(b)) => a.to_bits() == b.to_bits(),
            _ => false,
        }
    }
}

/// A passenger of a vehicle: a mob of its section, or a player of its group
/// (VMC-046a2), whom only its vehicle keeps.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Seated {
    pub uuid: [u8; 16],
    pub id: i32,
    pub player: bool,
    /// The items a player holds in its main and its off hand, as its session
    /// last said (0: none).
    pub holds: [i32; 2],
}

impl Seated {
    pub fn mob(uuid: [u8; 16], id: i32) -> Seated {
        Seated {
            uuid,
            id,
            player: false,
            holds: [0; 2],
        }
    }
}

/// A mob's riding (VMC-044e4, `Entity.vehicle` and `passengers`): only the
/// vehicle's uuid is saved (as `vehicle` in its record); the links are made
/// again when the stack's section holds both (`MobSection`'s relinking).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Riding {
    /// The vehicle it rides (saved).
    pub vehicle: Option<[u8; 16]>,
    /// The vehicle's network id while linked (not saved).
    pub vehicle_id: Option<i32>,
    /// The vehicle at the bottom of its stack while linked (`getRootVehicle`;
    /// not saved).
    pub root: Option<[u8; 16]>,
    /// Its passengers in order (not saved: the mobs are made again from
    /// their `vehicle`, the players from their session's).
    pub passengers: Vec<Seated>,
    /// `boardingCooldown` (not saved).
    pub boarding_cooldown: i32,
    /// Its vehicle's box when it was last positioned on it (not saved): its
    /// melee box takes it in (`getAttackBoundingBox`).
    pub vehicle_box: Option<[f64; 6]>,
    /// Whether it rides a boat (not saved): it does not jump there
    /// (`Mob.updateControlFlags`).
    pub in_boat: bool,
    /// Where its fluid box starts at the lowest while its boat keeps it dry
    /// (`modifyPassengerFluidInteractionBox`; not saved).
    pub dry_below: Option<f64>,
    /// Its first passenger is a mob that controls it, and of which type
    /// (`getControllingPassenger`; not saved).
    pub controller: Option<u16>,
    /// The motion of the mob that controls it, as it was before this tick (a
    /// ridden mob's swim sound is as loud as that; not saved).
    pub controller_motion: Option<[f64; 3]>,
    /// Where its last tick began and how far it had come since the one
    /// before (`getKnownSpeed`; not saved): what a spear's charge goes by.
    pub known: Option<[f64; 3]>,
    pub speed: [f64; 3],
    /// What the player driving it has done since its last tick (VMC-046c2;
    /// not saved); none where no player drives it.
    pub driven: Option<Box<Driven>>,
    /// How far its pose moves its seats, turned with it (a rearing horse's;
    /// not saved).
    pub seat_shift: [f64; 2],
}

/// A mob its first passenger, a player, drives (`getControllingPassenger`):
/// where its last tick left it and its moves since.
#[derive(Clone, Debug, PartialEq)]
pub struct Driven {
    /// Whether that player last pressed forward and not back.
    pub forward: bool,
    pub first: [f64; 3],
    pub moves: Vec<crate::physics::mob::Drive>,
}

impl Riding {
    /// `isPassenger`: it rides something linked or still to link.
    pub fn is_passenger(&self) -> bool {
        self.vehicle.is_some()
    }

    /// Its first passenger, if a player.
    pub fn front_player(&self) -> Option<[u8; 16]> {
        self.passengers.first().filter(|p| p.player).map(|p| p.uuid)
    }

    /// Whether its first passenger is a player that holds `item`
    /// (`Player.isHolding`).
    pub fn driver_holds(&self, item: i32) -> bool {
        let first = self.passengers.first();
        first.is_some_and(|p| p.player && p.holds.contains(&item))
    }

    /// How loud it splashes into water moving at `own`
    /// (`doWaterSplashEffect`): by the motion of the mob that controls it,
    /// if one does.
    pub fn splash_volume(&self, own: [f64; 3]) -> f64 {
        use super::ai::fmath::f;
        let ([x, y, z], loud) = match self.controller_motion {
            Some(motion) => (motion, f(0.9)),
            None => (own, f(0.2)),
        };
        let speed = (x * x * f(0.2) + y * y + z * z * f(0.2)).sqrt();
        1.0f64.min(f(f(speed) * loud))
    }

    /// `isVehicle`.
    pub fn is_vehicle(&self) -> bool {
        !self.passengers.is_empty()
    }
}

/// A lead (`Leashable.LeashData`).
#[derive(Clone, Debug, PartialEq)]
pub struct Leash {
    pub holder: LeashHolder,
    /// The holder's network id once found (not saved).
    pub id: Option<i32>,
    /// Its angular momentum (not saved).
    pub momentum: f64,
    /// Restored from a record (`delayedLeashInfo`): it looks for its holder
    /// first (not saved).
    pub restored: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum LeashHolder {
    /// `{:player, uuid}`.
    Player([u8; 16]),
    /// `{:mob, uuid}`: another mob, of its section or a neighbouring one.
    Mob([u8; 16]),
    /// `{:knot, {x, y, z}}`: a fence knot's block.
    Knot([i32; 3]),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Home {
    pub center: [i32; 3],
    pub radius: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Hand {
    MainHand,
    OffHand,
}

impl Hand {
    pub fn name(self) -> &'static str {
        match self {
            Hand::MainHand => "main_hand",
            Hand::OffHand => "off_hand",
        }
    }
}

/// `{hand, ticks used}`.
#[derive(Clone, Debug, PartialEq)]
pub struct Using {
    pub hand: Hand,
    pub ticks: i32,
}

/// `Valimc.Living`.
#[derive(Clone, Debug, PartialEq)]
pub struct Living {
    pub health: Health,
    /// `lastHurtByMobTimestamp` (not saved).
    pub last_mob_hurt: Option<i64>,
    /// Golden hearts, a canonical `f32`.
    pub absorption: f64,
    pub effects: Effects,
    pub fire_ticks: i32,
    pub air_supply: i32,
    pub freezing: Freezing,
    /// `extinguishSoundCooldown` (not saved): ticks until its hiss is heard
    /// again.
    pub quiet: i32,
    /// The sound of an effect just given (`MobEffect.onEffectAdded`), heard
    /// as its next tick starts (not saved).
    pub gained: Option<i32>,
}

/// `Valimc.Living.Health`: values are canonical `f32`s.
#[derive(Clone, Debug, PartialEq)]
pub struct Health {
    pub value: f64,
    /// The `max_health` base it was restored or made with (not saved).
    pub maximum: f64,
    pub hurt_ticks: i32,
    pub death_ticks: i32,
    /// `damageCooldownTime` (not saved), 0..=20.
    pub cooldown: i32,
    /// `invulnerableTime`: the ticks nothing hurts it (a skeleton trap's).
    pub shield: i32,
    /// `lastHurt` (not saved).
    pub last_hurt: f64,
}

/// `Valimc.Living.Freezing`: only `frozen_ticks` is saved.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Freezing {
    pub powder_snow: bool,
    pub frozen_ticks: i32,
    pub damage_phase: i32,
    pub damage_due: bool,
}

/// Status effects by registry id (sorted), each a priority stack of rungs:
/// the active one first, then strictly weaker suppressed ones.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Effects(pub Vec<(i32, Vec<Rung>)>);

impl Effects {
    pub fn get(&self, id: i32) -> Option<&[Rung]> {
        self.0
            .binary_search_by_key(&id, |(k, _)| *k)
            .ok()
            .map(|i| self.0[i].1.as_slice())
    }

    /// The active amplifier of `id` (`Attributes.amplifier/2`).
    pub fn amplifier(&self, id: i32) -> Option<u8> {
        self.get(id)
            .and_then(|rungs| rungs.first())
            .map(|r| r.amplifier)
    }
}

/// `{remaining ticks (-1 infinite), amplifier, ambient, particles, icon}`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rung {
    pub ticks: i32,
    pub amplifier: u8,
    pub ambient: bool,
    pub particles: bool,
    pub icon: bool,
}

/// `Valimc.Entity.MobMotion`: travel state between ticks. A record holds
/// it whole, as the `%MobMotion{}` struct, with `jump` and `rise` cleared.
#[derive(Clone, Debug, PartialEq)]
pub struct MobMotion {
    pub fall_distance: f64,
    /// 0..=10.
    pub no_jump_delay: i32,
    pub stuck_multiplier: [f64; 3],
    pub strafe: f64,
    /// `yya`.
    pub up: f64,
    pub forward: f64,
    pub speed: f64,
    pub control: Control,
    pub horizontal_collision: bool,
    /// `JumpControl.jump()` this tick (not saved: recorded false).
    pub jump: bool,
    /// A blaze's lift this tick (not saved: recorded false).
    pub rise: bool,
    pub water: f64,
    pub lava: f64,
    pub powder_snow: bool,
    /// `{eye in water, eye block state}` where the last move left it.
    pub eye: Eye,
    /// A rabbit's hopping controls.
    pub hop: Option<Hop>,
    pub vertical_collision: bool,
    /// A family's own move control's setting for the tick.
    pub set: Option<MotionSet>,
    /// A goal's own move before the travel (`BreathAirGoal`): its yaw and
    /// speed.
    pub pre_move: Option<[f64; 2]>,
    pub impulse: Impulse,
    pub travel: Option<Travel>,
    pub move_dist: f64,
    pub next_step: f64,
    /// A ghast's float control.
    pub float: Option<FloatControl>,
    /// The block state it stands on after its last move.
    pub support: Option<i32>,
}

impl Default for MobMotion {
    /// `%MobMotion{}`.
    fn default() -> MobMotion {
        MobMotion {
            fall_distance: 0.0,
            no_jump_delay: 0,
            stuck_multiplier: [0.0; 3],
            strafe: 0.0,
            up: 0.0,
            forward: 0.0,
            speed: 0.0,
            control: Control::Wait,
            horizontal_collision: false,
            jump: false,
            rise: false,
            water: 0.0,
            lava: 0.0,
            powder_snow: false,
            eye: Eye::default(),
            hop: None,
            vertical_collision: false,
            set: None,
            pre_move: None,
            impulse: Impulse::One([0.0; 3]),
            travel: None,
            move_dist: 0.0,
            next_step: 1.0,
            float: None,
            support: None,
        }
    }
}

/// The move control's operation the AI set.
#[derive(Clone, Debug, PartialEq)]
pub enum Control {
    /// `:wait`.
    Wait,
    /// `{:move_to, {x, y, z}, speed}`.
    MoveTo { target: [f64; 3], speed: f64 },
    /// `{:jumping, speed}`.
    Jumping { speed: f64 },
    /// `{:strafe, forward, right, speed}`.
    Strafe {
        forward: f64,
        right: f64,
        speed: f64,
    },
}

/// `{eye in water, block state}`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Eye {
    pub water: bool,
    pub state: i32,
}

/// A family's own move control setting (`MobMotion.set`).
#[derive(Clone, Debug, PartialEq)]
pub enum MotionSet {
    /// `:hold`: it keeps still.
    Hold,
    /// `:turned`: a command turned it (`disableLookControlThisTick`): neither
    /// its look control nor its move control turns it this tick.
    Turned,
    /// `{speed, lift}`: `setSpeed`, with a lift while its eyes are in water.
    Speed { speed: f64, lift: bool },
    /// `{speed, lift, {xxa, yya, zza}}`: a smooth swimmer's own inputs, nil
    /// keeping `setSpeed`'s.
    Inputs {
        speed: f64,
        lift: bool,
        inputs: [Option<f64>; 3],
    },
}

/// Motion a move control adds after the dead zone: one vector, or a list in
/// order.
#[derive(Clone, Debug, PartialEq)]
pub enum Impulse {
    One([f64; 3]),
    List(Vec<[f64; 3]>),
}

/// `{kind, sink}`: the travel a family's AI chose this tick.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Travel {
    pub kind: TravelKind,
    pub sink: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TravelKind {
    Ground,
    Flying,
    /// A parrot's.
    Flyer,
    Hovering,
    /// A happy ghast's.
    Soaring,
    Fish,
    Guardian,
    Dolphin,
    Squid,
}

impl TravelKind {
    pub fn name(self) -> &'static str {
        match self {
            TravelKind::Ground => "ground",
            TravelKind::Flying => "flying",
            TravelKind::Flyer => "flyer",
            TravelKind::Hovering => "hovering",
            TravelKind::Soaring => "soaring",
            TravelKind::Fish => "fish",
            TravelKind::Guardian => "guardian",
            TravelKind::Dolphin => "dolphin",
            TravelKind::Squid => "squid",
        }
    }

    pub fn from_name(name: &str) -> Option<TravelKind> {
        [
            TravelKind::Ground,
            TravelKind::Flying,
            TravelKind::Flyer,
            TravelKind::Hovering,
            TravelKind::Soaring,
            TravelKind::Fish,
            TravelKind::Guardian,
            TravelKind::Dolphin,
            TravelKind::Squid,
        ]
        .into_iter()
        .find(|kind| kind.name() == name)
    }
}

/// A rabbit's hop (`RabbitMoveControl`): `%{jumping, wanted, speed,
/// next_speed}`, plus `path_up` while its AI set it and what the kernel's
/// hop did this tick (`started`, `jumped`, `nav_speed`) until its AI settles
/// it.
#[derive(Clone, Debug, PartialEq)]
pub struct Hop {
    pub jumping: bool,
    pub wanted: Option<[f64; 3]>,
    pub speed: f64,
    pub next_speed: f64,
    pub path_up: Option<bool>,
    pub outcome: Option<HopOutcome>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct HopOutcome {
    pub started: bool,
    pub jumped: bool,
    pub nav_speed: Option<f64>,
}

/// A ghast's `GhastMoveControl` state: its wanted place (none: it waits)
/// and float timer.
#[derive(Clone, Debug, PartialEq)]
pub struct FloatControl {
    pub wanted: Option<[f64; 3]>,
    pub duration: i32,
}

/// `Valimc.AI.Mind`: the saved part (its random and a brain's saved
/// memories) and, once it thought, its live state.
#[derive(Clone, Debug, PartialEq)]
pub struct Mind {
    pub random: LegacyRandom,
    /// The memories its brain saves (`saved/0` keys), as a term map; `None`
    /// for a mob without a brain or whose brain saves none.
    pub memories: Option<Value>,
    /// What it keeps between ticks once it thought; `None` for a mind only a
    /// record gave (not saved).
    pub state: Option<Box<MindState>>,
}

/// The live, unsaved part of `Valimc.AI.Mind` (tick and idle counters, the
/// ambient timer, goal and target selectors, target and aggression, look,
/// body rotation, navigation, hurt memory, the held gaussian, sight cache,
/// brain, particle timers, disabled flags, `own`, pending reactions): the AI
/// core's (`mobs::ai::mind`). A record never holds it, and a restored mob
/// starts with none.
pub use super::ai::mind::MindState;

/// A family's atom-keyed data (`Body.data`), its key set fixed by type.
#[derive(Clone, Debug, PartialEq)]
pub struct FamilyData {
    fields: Arc<Vec<(Atom, Value)>>,
    slots: Slots,
}

/// Whether writing `new` over `old` would leave the very same value: the
/// same integer, atom or float bits (any other term is written).
fn holds(old: &Value, new: &Value) -> bool {
    match (old, new) {
        (Value::Int(a), Value::Int(b)) => a == b,
        (Value::Float(a), Value::Float(b)) => a.to_bits() == b.to_bits(),
        (Value::Atom(a), Value::Atom(b)) => a == b,
        _ => false,
    }
}

// Indices of shared hot fields in `fields`.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Slots {
    age: Option<u8>,
    forced_age: Option<u8>,
    age_locked: Option<u8>,
    in_love: Option<u8>,
    love_cause: Option<u8>,
    baby: Option<u8>,
}

impl FamilyData {
    /// Data of `fields`; `None` if a key repeats or there are more than 255.
    pub fn new(mut fields: Vec<(Atom, Value)>) -> Option<FamilyData> {
        fields.sort_by(|a, b| a.0.as_str().as_bytes().cmp(b.0.as_str().as_bytes()));
        if fields.len() > 255 || fields.array_windows().any(|[a, b]| a.0 == b.0) {
            return None;
        }
        let slot = |name: &str| {
            fields
                .iter()
                .position(|(k, _)| k.as_str() == name)
                .map(|i| i as u8)
        };
        let slots = Slots {
            age: slot("age"),
            forced_age: slot("forced_age"),
            age_locked: slot("age_locked"),
            in_love: slot("in_love"),
            love_cause: slot("love_cause"),
            baby: slot("baby"),
        };
        Some(FamilyData {
            fields: Arc::new(fields),
            slots,
        })
    }

    /// No data (a family without its own).
    pub fn empty() -> FamilyData {
        FamilyData {
            fields: Arc::new(Vec::new()),
            slots: Slots::default(),
        }
    }

    /// The fields in key order.
    pub fn fields(&self) -> &[(Atom, Value)] {
        &self.fields
    }

    pub fn keys(&self) -> impl Iterator<Item = &str> {
        self.fields.iter().map(|(k, _)| k.as_str())
    }

    pub fn get(&self, key: &str) -> Option<&Value> {
        self.index(key).map(|i| &self.fields[i].1)
    }

    /// Replaces field `key`'s value; false (and nothing changes) if the type
    /// has no such field.
    pub fn set(&mut self, key: &str, value: Value) -> bool {
        match self.index(key) {
            Some(i) => {
                self.write(i, value);
                true
            }
            None => false,
        }
    }

    fn write(&mut self, i: usize, value: Value) {
        if !holds(&self.fields[i].1, &value) {
            Arc::make_mut(&mut self.fields)[i].1 = value;
        }
    }

    /// Whether these are the very fields `other` holds (one shared term,
    /// unchanged since it was shared).
    pub fn same(&self, other: &FamilyData) -> bool {
        Arc::ptr_eq(&self.fields, &other.fields)
    }

    // In turn: a type has few fields, and most differ in length already.
    fn index(&self, key: &str) -> Option<usize> {
        self.fields
            .iter()
            .position(|(k, _)| same_text(k.as_str(), key))
    }

    fn slot(&self, slot: Option<u8>) -> Option<&Value> {
        slot.map(|i| &self.fields[i as usize].1)
    }

    fn put(&mut self, slot: Option<u8>, value: Value) -> bool {
        match slot {
            Some(i) => {
                self.write(i as usize, value);
                true
            }
            None => false,
        }
    }

    /// `AgeableMob.age` (negative: a baby).
    pub fn age(&self) -> Option<i64> {
        self.slot(self.slots.age).and_then(Value::as_int)
    }

    pub fn set_age(&mut self, age: i64) -> bool {
        self.put(self.slots.age, Value::Int(age))
    }

    pub fn forced_age(&self) -> Option<i64> {
        self.slot(self.slots.forced_age).and_then(Value::as_int)
    }

    pub fn set_forced_age(&mut self, age: i64) -> bool {
        self.put(self.slots.forced_age, Value::Int(age))
    }

    pub fn age_locked(&self) -> Option<bool> {
        self.slot(self.slots.age_locked).and_then(Value::as_bool)
    }

    pub fn set_age_locked(&mut self, locked: bool) -> bool {
        self.put(self.slots.age_locked, Value::bool(locked))
    }

    /// `Animal.inLove` ticks.
    pub fn in_love(&self) -> Option<i64> {
        self.slot(self.slots.in_love).and_then(Value::as_int)
    }

    pub fn set_in_love(&mut self, ticks: i64) -> bool {
        self.put(self.slots.in_love, Value::Int(ticks))
    }

    /// `Animal.loveCause` (a player uuid or nil), as its term.
    pub fn love_cause(&self) -> Option<&Value> {
        self.slot(self.slots.love_cause)
    }

    pub fn set_love_cause(&mut self, cause: Value) -> bool {
        self.put(self.slots.love_cause, cause)
    }

    /// A zombie's, piglin's or drowned's baby flag.
    pub fn baby(&self) -> Option<bool> {
        self.slot(self.slots.baby).and_then(Value::as_bool)
    }

    pub fn set_baby(&mut self, baby: bool) -> bool {
        self.put(self.slots.baby, Value::bool(baby))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn family_data_slots() {
        let mut data = FamilyData::new(vec![
            (
                Atom::new("variant"),
                Value::Binary(b"minecraft:temperate".to_vec()),
            ),
            (Atom::new("age"), Value::Int(-24000)),
            (Atom::new("in_love"), Value::Int(0)),
            (Atom::new("love_cause"), super::super::term::NIL),
            (Atom::new("age_locked"), Value::bool(false)),
            (Atom::new("forced_age"), Value::Int(0)),
        ])
        .unwrap();
        assert_eq!(data.keys().next(), Some("age"));
        assert_eq!(data.age(), Some(-24000));
        assert!(data.set_in_love(600));
        assert_eq!(data.get("in_love"), Some(&Value::Int(600)));
        assert_eq!(data.baby(), None);
        assert!(!data.set_baby(true));
        assert!(!data.set("missing", Value::Int(1)));
        assert!(
            FamilyData::new(vec![
                (Atom::new("a"), Value::Int(1)),
                (Atom::new("a"), Value::Int(2))
            ])
            .is_none()
        );
    }

    #[test]
    fn attributes_stay_sorted() {
        let mut attributes = Attributes::default();
        attributes.entry("minecraft:movement_speed").base = Some(0.25);
        attributes
            .entry("minecraft:armor")
            .modifiers
            .push(Modifier {
                id: "minecraft:x".into(),
                amount: Number::Float(1.0),
                operation: 0,
            });
        assert_eq!(attributes.0[0].0, "minecraft:armor");
        assert_eq!(
            attributes.get("minecraft:movement_speed").unwrap().base,
            Some(0.25)
        );
    }
}
