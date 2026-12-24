//! Nautiluses and zombie nautiluses (vanilla's `animal.nautilus` package,
//! VMC-046d3): swimmers with a brain that pufferfish tame and that carry one
//! rider under water, who breathes there (`Valimc.Player.Riding`) and makes
//! them dash.
//!
//! - **The animal**: it swims by the smooth swimming controls and travels in
//!   water at its own speed with 0.9 drag; on land it lies still. A nautilus
//!   dries out there after 300 ticks, a zombie one burns in the sun. A tame
//!   one keeps near where it was last left (32 blocks, 16 with a saddle).
//! - **Idle**: breeding (a nautilus), following a player with fish, looking
//!   for a fight, swimming about.
//! - **Fight**: it charges whom it is angry at, and now and then a
//!   pufferfish, in a straight line at most 12 blocks far, and throws back
//!   what it meets. Only an untamed one in water does.
//!
//! Its data beyond a tamable's: `dash`, and a zombie nautilus's `variant`.
//! Its dash's wait is its mind's (`NautilusOwn`).

use crate::mobs::ai::brain::behavior::{self as b, Timer};
use crate::mobs::ai::brain::behaviors::{self as bs, Speed, Test};
use crate::mobs::ai::brain::{fight, sensors};
use crate::mobs::ai::brain::{
    Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Reaction, Sensor,
};
use crate::mobs::ai::control::smooth_swimming::{self, SmoothSwimming};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::mind::Own;
use crate::mobs::ai::navigation::NavKind;
use crate::mobs::ai::turn::{Kinds, Seen, Targeting, Turn};
use crate::mobs::ai::{shapes, spawn, think};
use crate::mobs::animals::tamable::{self, flag};
use crate::mobs::animals::{age, variants, Animal, Species};
use crate::mobs::brains::animal;
use crate::mobs::combat::{SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::gear::{self, Mount};
use crate::mobs::kinds::interact::{Done, Hand, InteractEvent, Interaction, Outcome};
use crate::mobs::kinds::{KindMotion, NavSpec, Registered};
use crate::mobs::living::{melee, mob as living_mob};
use crate::mobs::model::{Body, FamilyData, Home, Slot, Travel, TravelKind};
use crate::mobs::monsters::blaze::normalize;
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{Entity, Ref, Uuid};
use crate::mobs::term::{Atom, Map, Value};
use std::any::Any;

pub const NAUTILUS: &str = "minecraft:nautilus";
pub const ZOMBIE_NAUTILUS: &str = "minecraft:zombie_nautilus";
const VARIANTS: &str = "minecraft:zombie_nautilus_variant";
const TEMPERATE: &str = "minecraft:temperate";
const MOVEMENT_SPEED: &str = "minecraft:movement_speed";
const ATTACK_DAMAGE: &str = "minecraft:attack_damage";

const CONTROLS: SmoothSwimming = SmoothSwimming {
    max_x: 85.0,
    max_y: 10.0,
    in_water: 0.011,
    out: 0.0,
    gravity: true,
};
/// The ticks between two dashes, and those a dash's look lasts.
const DASH_WAIT: i32 = 40;
const DASH_LASTS: i32 = 35;
/// How far a tame one strays, and one that is saddled or young.
const STRAYS: i32 = 32;
const STAYS: i32 = 16;
/// `ANGER_DURATION`, `TIME_BETWEEN_NON_PLAYER_ATTACKS` and
/// `TIME_BETWEEN_ATTACKS`.
const ANGRY: i64 = 400;
const BETWEEN_FIGHTS: i64 = 2400;
const FIGHTS_SPREAD: i32 = 1201;
const BETWEEN_CHARGES: i64 = 80;
/// How far a charge goes, sees its target, and throws what it meets.
const CHARGES: f64 = 12.0;
const SEES: f64 = 11.0;
const THROWS: f32 = 2.0;

const TEMPTATIONS: u32 = 1;
const FIND_TARGET: u32 = 1;

/// What it keeps beyond its saved state: `dashCooldown`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NautilusOwn {
    pub dash_wait: i32,
}

fn keep(own: &mut Own, dash_wait: i32) {
    own.family = Some(Box::new(NautilusOwn { dash_wait }));
}

fn wait(own: &Own) -> i32 {
    own.family::<NautilusOwn>().map_or(0, |o| o.dash_wait)
}

/// A change of its dash starts the wait for the next
/// (`onSyncedDataUpdated`).
fn waits(wait: i32) -> i32 {
    if wait == 0 {
        DASH_WAIT
    } else {
        wait
    }
}

/// The nautilus species, or the zombie one.
pub struct Nautilus<const ZOMBIE: bool> {
    type_id: u16,
    /// `nautilus_taming_items`, `nautilus_hostiles`.
    tames: Vec<i32>,
    hostile: Vec<i32>,
    armor_stand: Option<u16>,
    speed: i32,
    slowness: i32,
    /// A zombie one's variants, by network id.
    variants: Vec<String>,
}

impl<const ZOMBIE: bool> Nautilus<ZOMBIE> {
    pub fn new(facts: &MobFacts) -> Result<Self, String> {
        let tag = |registry: &str, name: &str| {
            facts
                .tags
                .get(registry, name)
                .map(<[i32]>::to_vec)
                .ok_or_else(|| format!("no tag {name}"))
        };
        let effect = |name| crate::mobs::monsters::effect(facts, name);
        Ok(Nautilus {
            type_id: facts.entities.id(Self::TYPE).ok_or("no nautilus type")?,
            tames: tag("minecraft:item", "minecraft:nautilus_taming_items")?,
            hostile: tag("minecraft:entity_type", "minecraft:nautilus_hostiles")?,
            armor_stand: facts.entities.id("minecraft:armor_stand"),
            speed: effect("minecraft:speed")?,
            slowness: effect("minecraft:slowness")?,
            variants: facts
                .registries
                .get(VARIANTS)
                .ok_or("no zombie nautilus variants")?
                .names
                .clone(),
        })
    }

    /// `isBaby`: a zombie one never is, whatever its age.
    fn young_one(data: &FamilyData) -> bool {
        !ZOMBIE && age(data) < 0
    }

    /// One of its sounds; `wet` for one that differs on land.
    fn named(data: &FamilyData, which: &str, wet: Option<bool>) -> String {
        let who = match (ZOMBIE, Self::young_one(data)) {
            (true, _) => "zombie_nautilus",
            // Only a grown one dashes.
            (false, true) if !which.starts_with("dash") => "baby_nautilus",
            (false, _) => "nautilus",
        };
        let land = if wet == Some(false) { "_land" } else { "" };
        format!("minecraft:entity.{who}.{which}{land}")
    }

    fn eats(data: &FamilyData) -> String {
        Self::named(data, "eat", None)
    }

    /// `makeSound` of a player's use.
    fn voice(&self, i: &mut Interaction, name: &str) -> InteractEvent {
        let base = if age(&i.mob.body.data) < 0 { 1.5 } else { 1.0 };
        let pitch = f64::from(i.random().voice_pitch(base));
        let volume = i.rules.facts.ai.mob(self.type_id).map_or(1.0, |a| a.volume);
        InteractEvent::Sound {
            sound: i.sound(name),
            source: "neutral",
            volume,
            pitch,
        }
    }

    /// `checkRestriction`: a tame one on its own lives where it was left.
    fn settle_home(&self, t: &mut Turn) {
        let mob = &t.mob.body.mob;
        if mob.leash.is_some() || mob.riding.is_vehicle() || !tamable::tame(t.data()) {
            return;
        }
        let saddled = mob.equipment.get(Slot::Saddle).is_some();
        let radius = if saddled || Self::young_one(t.data()) {
            STAYS
        } else {
            STRAYS
        };
        let at = t.block();
        let kept = t.mob.body.mob.home.as_ref().is_some_and(|home| {
            let far: f64 = (0..3)
                .map(|k| f64::from(home.center[k] - at[k]).powi(2))
                .sum();
            home.radius == radius && far < f64::from(radius + 8).powi(2)
        });
        if !kept {
            t.mob.body.mob.home = Some(Home { center: at, radius });
        }
    }

    /// `spawnBubbles`: what its bubbles draw.
    fn bubbles(&self, t: &mut Turn) {
        let [x, y, z] = t.velocity();
        let speed = (x * x + y * y + z * z).sqrt();
        if t.float() < (speed * 2.0).clamp(f(0.15), 1.0) {
            t.double();
            for _ in 0..3 {
                t.float();
            }
        }
    }

    /// `AbstractNautilus.mobInteract`.
    fn touched(&self, a: &Animal<Self>, i: &mut Interaction) -> Outcome {
        let data = &i.mob.body.data;
        if Self::young_one(data) {
            return a.shared_interact(i);
        }
        let tame = tamable::tame(data);
        if tame && i.request.sneaking {
            return Outcome::Done(Done {
                hand: Some(Hand::Keep),
                open: true,
                ..Done::default()
            });
        }
        let facts = i.rules.facts;
        let mut fed = false;
        if let Some(item) = i.request.item_id() {
            if !tame && self.tames.contains(&item) {
                return self.courted(a, i, item);
            }
            fed = tame && facts.animal.food(self.type_id, Some(item));
            let max = tamable::max_health(i.rules, self.type_id, &i.mob.body);
            if fed && i.mob.body.mob.living.health.value < max {
                tamable::feed(i.rules, self.type_id, &mut i.mob.body, item, 2.0, 1.0);
                let events = a.eating_sound(i);
                return tamable::done(a.fed(facts, item, i.request.infinite), events);
            }
            match gear::use_on(i, a) {
                Outcome::Pass => {}
                done => return done,
            }
        }
        if tame && !fed {
            // `doPlayerRide`.
            return Outcome::Done(Done {
                hand: Some(Hand::Keep),
                ride: true,
                ..Done::default()
            });
        }
        // An untamed one eats nothing else.
        if fed {
            a.shared_interact(i)
        } else {
            Outcome::Pass
        }
    }

    /// `tryToTame`: one time in three.
    fn courted(&self, a: &Animal<Self>, i: &mut Interaction, item: i32) -> Outcome {
        let Some(player) = i.request.player else {
            return Outcome::Pass;
        };
        let hand = a.fed(i.rules.facts, item, i.request.infinite);
        let tamed = i.random().int(3) == 0;
        if tamed {
            tamable::tamed(&mut i.mob.body.data, player);
            if let Some(state) = i.mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
                state.navigation.path = None;
            }
        }
        let mut events = vec![InteractEvent::Entity(if tamed { 7 } else { 6 })];
        events.extend(a.eating_sound(i));
        Outcome::Done(Done {
            hand: Some(hand),
            swing: true,
            events,
            ..Done::default()
        })
    }

    /// `entity.isInWater()` of another.
    fn wet(t: &Turn, r: &Ref) -> bool {
        match t.sensing.entity(r) {
            Some(Entity::Mob(m)) => m.in_water,
            Some(Entity::Player(p)) => t.level.in_water(&p.bbox()),
            _ => false,
        }
    }

    /// `NautilusAi.findNearestValidAttackTarget`.
    fn prey(&self, t: &mut Turn) -> Option<Seen> {
        let data = t.data();
        if Self::young_one(data) || tamable::tame(data) || !t.in_water() || t.has(Mem::BreedTarget)
        {
            return None;
        }
        if let Some(angry) = t.remembered(Mem::AngryAt) {
            let r = angry.reference;
            if Self::wet(t, &r) && sensors::attackable_ignoring_sight(t, &r) {
                return Some(angry);
            }
        }
        if t.has(Mem::AttackTargetCooldown) {
            return None;
        }
        rests(t);
        if spawn::level_float(t) < 0.5 {
            return None;
        }
        let near = match t.memory(Mem::NearestVisibleLivingEntities) {
            Some(MemValue::Visible(v)) => v.entities.clone(),
            _ => return None,
        };
        near.into_iter().find_map(|r| {
            let e = t.entity(Some(&r))?;
            let hostile = e
                .type_id
                .is_some_and(|id| self.hostile.contains(&i32::from(id)));
            (hostile && Self::wet(t, &r) && sensors::visible_contains(t, &r)).then_some(e)
        })
    }
}

/// `TIME_BETWEEN_NON_PLAYER_ATTACKS`: no fight of its own for two to three
/// minutes.
fn rests(t: &mut Turn) {
    let n = spawn::level_int(t, FIGHTS_SPREAD);
    if t.brain().is_some() {
        let ticks = MemValue::Int(BETWEEN_FIGHTS + i64::from(n));
        t.remember(Mem::AttackTargetCooldown, ticks);
    }
}

/// `finalizeSpawn` before `AgeableMob`'s: a zombie one's variant by its
/// biome, then its rest before it looks for a fight.
pub fn spawned(t: &mut Turn, zombie: bool) {
    if zombie {
        if let Some(variant) = variants::pick_variant(t, VARIANTS) {
            let data = &mut t.mob.body.data;
            data.set("variant", Value::Binary(variant.into_bytes()));
        }
    }
    rests(t);
}

/// `isUnderWater`.
fn under(body: &Body) -> bool {
    body.mob.motion.eye_water && body.mob.motion.water > 0.0
}

impl<const ZOMBIE: bool> Species for Nautilus<ZOMBIE> {
    const TYPE: &'static str = if ZOMBIE { ZOMBIE_NAUTILUS } else { NAUTILUS };
    const MODULE: &'static str = if ZOMBIE {
        "Valimc.Entity.Animals.ZombieNautilus"
    } else {
        "Valimc.Entity.Animals.Nautilus"
    };

    fn goals(&self, _a: &Animal<Self>, _facts: &MobFacts) -> Registered {
        Registered::default()
    }

    fn defaults(&self) -> Vec<(Atom, Value)> {
        let mut data = tamable::defaults();
        data.push((Atom::from_static("dash"), Value::bool(false)));
        if ZOMBIE {
            let variant = Value::Binary(TEMPERATE.as_bytes().to_vec());
            data.push((Atom::from_static("variant"), variant));
        }
        data
    }

    fn fields(&self, _a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)> {
        let mut fields = tamable::fields(data);
        fields.push((
            Atom::from_static("nautilus_dash"),
            Value::bool(flag(data, "dash")),
            Value::bool(false),
        ));
        if ZOMBIE {
            let id = |name: &str| self.variants.iter().position(|v| v == name).unwrap_or(0);
            let own = variants::text(data, "variant").unwrap_or(TEMPERATE);
            fields.push((
                Atom::from_static("zombie_nautilus_variant"),
                Value::Int(id(own) as i64),
                Value::Int(id(TEMPERATE) as i64),
            ));
        }
        fields
    }

    /// `getBreedOffspring`: a tame parent's child is its owner's.
    fn offspring(
        &self,
        _a: &Animal<Self>,
        t: &mut Turn,
        _partner: &FamilyData,
    ) -> Vec<(Atom, Value)> {
        if tamable::tame(t.data()) {
            tamable::child(t.data())
        } else {
            Vec::new()
        }
    }

    fn young(&self) -> bool {
        !ZOMBIE
    }

    fn properties(&self, data: &FamilyData) -> Vec<(String, String)> {
        if ZOMBIE {
            variants::properties("zombie_nautilus", data)
        } else {
            Vec::new()
        }
    }

    fn spawn_part(&self, _a: &Animal<Self>, t: &mut Turn, _reason: &Atom) {
        spawned(t, ZOMBIE);
    }

    // ## Its tick

    fn server_ai_step(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        self.settle_home(t);
        false
    }

    /// `WaterBoundPathNavigation`.
    fn navigation(&self) -> NavSpec {
        NavSpec {
            kind: NavKind::Water,
            ..NavSpec::default()
        }
    }

    fn water_cost(&self, _t: &Turn) -> Option<f64> {
        Some(0.0)
    }

    fn walk_value(&self, _a: &Animal<Self>, _t: &mut Turn, _pos: [i32; 3]) -> Option<f64> {
        Some(0.0)
    }

    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            fluid_pushed: false,
            travel: (TravelKind::Dolphin, false),
            ..KindMotion::default()
        }
    }

    fn move_control(&self, _a: &Animal<Self>, t: &mut Turn) {
        smooth_swimming::tick(t, &CONTROLS);
        t.mob.body.mob.motion.travel = Some(Travel {
            kind: TravelKind::Dolphin,
            sink: false,
        });
    }

    fn look_control(&self, _a: &Animal<Self>, t: &mut Turn) -> bool {
        smooth_swimming::look(t, 10.0);
        true
    }

    /// `tick` after its super: its dash and its bubbles.
    fn after_tick(&self, _a: &Animal<Self>, t: &mut Turn) {
        let mut left = wait(&t.mind.own);
        if flag(t.data(), "dash") && left < DASH_LASTS {
            t.mob.body.data.set("dash", Value::bool(false));
            left = waits(left);
        }
        if left > 0 {
            left -= 1;
            if left == 0 {
                let name = Self::named(t.data(), "dash_ready", Some(under(&t.mob.body)));
                if let Some(id) = t.level.facts.sounds.id(&name) {
                    think::make_sound(t, id);
                }
            }
        }
        if left != wait(&t.mind.own) {
            keep(&mut t.mind.own, left);
        }
        if t.in_water() {
            self.bubbles(t);
        }
    }

    // ## Its sounds

    fn sound(&self, _a: &Animal<Self>, body: &Body, which: SoundKind) -> Option<SoundRef> {
        let which = match which {
            SoundKind::Hurt => "hurt",
            SoundKind::Death => "death",
        };
        let name = Self::named(&body.data, which, Some(under(body)));
        Some(SoundRef::Name(name))
    }

    fn eat_sounds(&self, i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        let name = Self::eats(&i.mob.body.data);
        Some(vec![self.voice(i, &name)])
    }

    fn swim(&self, t: &mut Turn, volume: f64) -> Option<(&'static str, f64)> {
        let name = match (ZOMBIE, Self::young_one(t.data())) {
            (true, _) => "minecraft:entity.zombie_nautilus.swim",
            (false, true) => "minecraft:entity.baby_nautilus.swim",
            (false, false) => "minecraft:entity.nautilus.swim",
        };
        Some((name, volume))
    }

    // ## Its air

    fn max_air(&self) -> Option<i32> {
        (!ZOMBIE).then_some(300)
    }

    /// `Nautilus.handleAirSupply`.
    fn air(&self, supply: i32, wet: bool) -> Option<(i32, f64)> {
        match (ZOMBIE, wet) {
            (true, _) => None,
            (false, true) => Some((300, 0.0)),
            (false, false) if supply - 1 <= -20 => Some((0, 2.0)),
            (false, false) => Some((supply - 1, 0.0)),
        }
    }

    // ## Its rider and its gear

    fn own_interact(&self, a: &Animal<Self>, i: &mut Interaction) -> Option<Outcome> {
        // `interact`: whoever touches it keeps it.
        i.mob.body.mob.persistent = true;
        Some(self.touched(a, i))
    }

    fn uses_slot(&self, body: &Body, slot: Slot) -> bool {
        !matches!(slot, Slot::Saddle | Slot::Body)
            || (living_mob::alive(&body.mob)
                && !Self::young_one(&body.data)
                && tamable::tame(&body.data))
    }

    fn takes_dispensed(&self, _body: &Body, slot: Slot) -> bool {
        matches!(slot, Slot::Saddle | Slot::Body)
    }

    fn equip_sound(&self, body: &Body, slot: Slot) -> Option<&'static str> {
        match (slot, under(body)) {
            (Slot::Saddle, true) => Some("minecraft:item.nautilus_saddle_underwater_equip"),
            (Slot::Saddle, false) => Some("minecraft:item.nautilus_saddle_equip"),
            _ => None,
        }
    }

    fn mount(&self, body: &Body) -> Option<Mount> {
        Some(Mount {
            tame: tamable::tame(&body.data),
            columns: 0,
        })
    }

    fn drivable(&self, body: &Body) -> bool {
        body.mob.equipment.get(Slot::Saddle).is_some()
    }

    /// `tickRidden`: half the way to where its rider looks, its nose half
    /// as far.
    fn ridden(&self, t: &mut Turn, yaw: f64, pitch: f64) {
        let old = t.mob.body.yaw as f32;
        let turn = fmath::wrap(f64::from(yaw as f32 - old)) as f32;
        let yaw = old + turn * 0.5;
        let body = &mut t.mob.body;
        body.yaw = f64::from(yaw % 360.0);
        // Its head and body turn on past a full circle.
        let yaw = f64::from(yaw);
        body.head_yaw = yaw;
        body.pitch = f64::from(pitch as f32 * 0.5 % 360.0);
        t.mind.body_yaw = yaw;
    }

    /// `handleStartJump`: its rider's client makes it dash.
    fn jumps(&self, i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        let body = &i.mob.body;
        if !self.drivable(body) || body.mob.riding.front_player() != i.request.player {
            return None;
        }
        let name = Self::named(&body.data, "dash", Some(under(body)));
        let sound = self.voice(i, &name);
        let body = &mut i.mob.body;
        if !flag(&body.data, "dash") {
            body.data.set("dash", Value::bool(true));
            if let Some(state) = body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
                let left = waits(wait(&state.own));
                keep(&mut state.own, left);
            }
        }
        Some(vec![sound])
    }

    /// `canBeLeashed`: not while it is out for someone, nor a zombie one
    /// that a mob rides.
    fn leash_allowed(&self, body: &Body) -> bool {
        let state = body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
        let angry = state
            .and_then(|s| s.brain.as_deref())
            .is_some_and(|b| b.memories.has(Mem::AngryAt) || b.memories.has(Mem::AttackTarget));
        let first = body.mob.riding.passengers.first();
        !angry && !(ZOMBIE && first.is_some_and(|p| !p.player))
    }

    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

// ## Its brain

impl<const ZOMBIE: bool> BrainFamily for Nautilus<ZOMBIE> {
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
        use Cond::{Absent, Present};
        let mut core = vec![
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            animal::count_down(Mem::TemptationCooldownTicks),
            animal::count_down(Mem::ChargeCooldownTicks),
            animal::count_down(Mem::AttackTargetCooldown),
        ];
        let mut idle = Vec::new();
        if !ZOMBIE {
            core.insert(0, animal::panic(1.6, "minecraft:panic_causes"));
            idle.push(animal::make_love(0.4, 2));
        }
        let tempted = f(if ZOMBIE { 0.9 } else { 1.3 });
        idle.push(animal::follow_temptation(Speed::of(tempted), (3.5, 2.5)));
        idle.push(fight::start_attacking(Test::Always, FIND_TARGET));
        idle.push(b::try_all_gate(
            Conds::new(&[(Mem::WalkTarget, Absent)]),
            vec![
                bs::swim_stroll(1.0),
                bs::walk_to_look_target(Test::Always, Speed::of(1.0), 3),
            ],
        ));
        let charge = Charge {
            speed: if ZOMBIE { 0.5 } else { 0.6 },
            sound: if ZOMBIE {
                "minecraft:entity.zombie_nautilus.dash"
            } else {
                "minecraft:entity.nautilus.dash"
            },
            armor_stand: self.armor_stand,
            effects: [self.speed, self.slowness],
            from: [0.0; 3],
            velocity: [0.0; 3],
        };
        let fights = b::timed(
            Conds::new(&[
                (Mem::ChargeCooldownTicks, Absent),
                (Mem::AttackTarget, Present),
            ]),
            60,
            60,
            charge,
        );
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::NearestAdult, 20),
                (Sensor::Players, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Family(TEMPTATIONS), 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::from(Activity::Idle, 1, idle, Conds::NONE, &[]),
                Package::from(
                    Activity::Fight,
                    0,
                    vec![fights],
                    Conds::new(&[
                        (Mem::AttackTarget, Present),
                        (Mem::TemptingPlayer, Absent),
                        (Mem::BreedTarget, Absent),
                        (Mem::ChargeCooldownTicks, Absent),
                    ]),
                    &[],
                ),
            ],
            random,
            Some(&[
                Mem::AngryAt,
                Mem::AttackTargetCooldown,
                Mem::ChargeCooldownTicks,
                Mem::IsPanicking,
                Mem::TemptationCooldownTicks,
            ]),
            &[],
        )
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Fight, Activity::Idle]);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        let name = Self::named(t.data(), "ambient", Some(under(&t.mob.body)));
        t.level.facts.sounds.id(&name)
    }

    fn scan(&self, t: &mut Turn, _tag: u32) {
        animal::temptations(t);
    }

    fn find(&self, t: &mut Turn, _tag: u32) -> Option<Seen> {
        self.prey(t)
    }

    fn young(&self, t: &Turn) -> bool {
        Self::young_one(t.data())
    }

    fn reacts(&self) -> bool {
        true
    }

    /// `NautilusAi.setAngerTarget`.
    fn react(&self, t: &mut Turn, event: Reaction) {
        if let Reaction::HurtBy(r) = event {
            if sensors::attackable_ignoring_sight(t, &r) {
                t.forget(Mem::CantReachWalkTargetSince);
                t.remember_for(Mem::AngryAt, MemValue::Ref(r), ANGRY);
            }
        }
    }
}

/// `ChargeAttack`: straight at where its target was, until it meets someone,
/// has gone too far or loses sight of the target.
#[derive(Clone, Debug, PartialEq)]
struct Charge {
    speed: f32,
    sound: &'static str,
    armor_stand: Option<u16>,
    /// Speed and slowness.
    effects: [i32; 2],
    from: [f64; 3],
    velocity: [f64; 3],
}

fn sq(a: [f64; 3], b: [f64; 3]) -> f64 {
    (0..3).map(|k| (a[k] - b[k]) * (a[k] - b[k])).sum()
}

impl Charge {
    /// The first it touches that it may attack.
    fn met(&self, t: &mut Turn) -> Option<Seen> {
        let b = t.bbox();
        let players: Vec<Seen> = t
            .sensing
            .players
            .iter()
            .filter(|p| crate::mobs::sensing::intersects(&p.bbox(), &b))
            .map(|p| Seen::of(Entity::Player(p)))
            .collect();
        let mobs = t.mobs_in(Kinds::Any, &b);
        let grief = t.level.rules.mob_griefing;
        players.into_iter().chain(mobs).find(|e| {
            e.reference.uuid != t.uuid
                && (grief || e.type_id.is_none() || e.type_id != self.armor_stand)
                && shapes::within_border(t.level, &e.bbox)
                && t.test(&e.reference, &Targeting::new(true))
        })
    }

    /// `dealDamageToTarget` and `dealKnockBack`.
    fn hit(&self, t: &mut Turn, r: Ref) {
        let level = |id: i32| {
            let amplifier = t.mob.body.mob.living.effects.amplifier(id);
            amplifier.map_or(0, |a| a as i32 + 1)
        };
        let boost = 0.25 * (level(self.effects[0]) - level(self.effects[1])) as f32;
        let speed = self.speed * t.attribute(MOVEMENT_SPEED) as f32;
        let power = (speed.clamp(0.2, 2.0) + boost) * THROWS;
        let [x, z] = melee::facing(t.yaw());
        let extras = Map::from_atoms([
            ("amount", Value::Float(f(t.attribute(ATTACK_DAMAGE)))),
            (
                "extra_knockback",
                Value::tuple([
                    Value::Float(f64::from(power)),
                    Value::tuple([Value::Float(x), Value::Float(z)]),
                ]),
            ),
        ]);
        t.effect(Effect::AttackExtra(r, Value::Map(extras)));
        t.effect(Effect::Attack(r));
        t.melee(&r);
        if power > 0.0 {
            let v = &mut t.mob.body.velocity;
            v[0] *= 0.6;
            v[2] *= 0.6;
        }
    }
}

impl Timer for Charge {
    fn name(&self) -> &'static str {
        "ChargeAttack"
    }

    fn start(&mut self, t: &mut Turn) {
        self.from = t.pos();
        let Some(target) = t.remembered(Mem::AttackTarget) else {
            return;
        };
        let to = std::array::from_fn(|k| target.position[k] - self.from[k]);
        self.velocity = normalize(to).map(|v| v * f64::from(self.speed));
        if self.still(t) {
            t.play(self.sound, 1.0, 1.0);
        }
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        let Some(target) = t.remembered(Mem::AttackTarget) else {
            return false;
        };
        !tamable::tame(t.data())
            && sq(t.pos(), self.from) < CHARGES * CHARGES
            && sq(target.position, t.pos()) < SEES * SEES
            && sensors::line_of_sight(t, &target.reference)
            && !t.has(Mem::ChargeCooldownTicks)
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(target) = t.remembered(Mem::AttackTarget) else {
            return;
        };
        t.look_at_entity(&target, 360.0, 360.0);
        t.mob.body.velocity = self.velocity;
        let Some(met) = self.met(t) else { return };
        let riding = &t.mob.body.mob.riding;
        if riding.passengers.iter().any(|p| p.uuid == met.uuid()) {
            return;
        }
        self.hit(t, met.reference);
        self.stop(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        t.remember(Mem::ChargeCooldownTicks, MemValue::Int(BETWEEN_CHARGES));
        t.forget(Mem::AttackTarget);
    }
}
