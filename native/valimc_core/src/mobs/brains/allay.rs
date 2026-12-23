//! Allays (vanilla's `Allay` and `AllayAi`, VMC-043l2).
//!
//! - **It flies**, hovering where nothing moves it, and heals half a heart
//!   every half second.
//! - **It collects**: given an item, it picks up more of the same (the same
//!   potion for a potion) within 32 blocks, one stack of it.
//! - **It delivers**: to above the note block it last heard, for half a
//!   minute after, or else to the player whose item it holds; three blocks
//!   away it throws them one by one, then collects no more for three
//!   seconds. Farther than 16 blocks from there it comes back.
//! - **It dances** by a jukebox that plays, and an amethyst shard then makes
//!   two of it, each again after five minutes.
//! - **It listens** (`Section.Hearing`): a note block played near it becomes
//!   the one it likes, which it hears alone while it does.
//!
//! The player and note block it likes are its data, not its brain's
//! memories, since an interaction and its hearing read them too. Dancing is
//! not saved: a jukebox that still plays starts it again within a second.

use super::animal::{count_down, panic};
use crate::mobs::ai::brain::behavior::{self as b, Timer, Trigger};
use crate::mobs::ai::brain::behaviors::{self as bs, Pick, Speed, Test};
use crate::mobs::ai::brain::{
    sensors, Activity, Brain, BrainFamily, Cond, Conds, Mem, MemValue, Package, Sensor, Tracker,
};
use crate::mobs::ai::control::flying;
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::navigation::NavKind;
use crate::mobs::ai::random_pos;
use crate::mobs::ai::turn::Turn;
use crate::mobs::combat::{Family, Hit};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::interact::{At, Done, Hand, InteractEvent, Interaction, Other, Source};
use crate::mobs::kinds::{Kind, KindMotion, NavSpec, Outcome, Registered};
use crate::mobs::living::mob::{self as living_mob, Type};
use crate::mobs::living::{body as living_body, health, items};
use crate::mobs::model::{Body, FamilyData, Slot, TravelKind};
use crate::mobs::monsters::{fields, flag, int, states, value};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{self, Entity, GameMode, Kind as RefKind, Ref, SensedItem, Uuid};
use crate::mobs::term::{Atom, Value, NIL};
use crate::mobs::village::food;
use std::any::Any;

pub const ALLAY: &str = "minecraft:allay";

/// `DUPLICATION_COOLDOWN_TICKS`.
const DUPLICATION: i64 = 6000;
/// `TIME_TO_FORGET_NOTEBLOCK`.
const NOTE_BLOCK_TICKS: i64 = 600;
/// `ITEM_PICKUP_COOLDOWN_DURATION`.
const PICKUP_COOLDOWN: i64 = 60;
/// `MAX_NOTEBLOCK_DISTANCE`.
const NOTE_BLOCK_DISTANCE: i32 = 1024;
/// `THROW_SOUND_PITCHES`.
const PITCHES: [f64; 16] = [
    0.5625, 0.625, 0.75, 0.9375, 1.0, 1.0, 1.125, 1.25, 1.5, 1.875, 2.0, 2.25, 2.5, 3.0, 3.75, 4.0,
];

/// Its test of the item it goes for.
const MAY_TAKE: u32 = 1;

pub struct Allay {
    types: [&'static str; 1],
    note_blocks: Vec<u16>,
    jukeboxes: Vec<u16>,
    /// `duplicates_allays`.
    duplicators: Vec<i32>,
    chime: i32,
    given: i32,
    taken: i32,
    with_item: i32,
    without_item: i32,
}

impl Allay {
    pub fn new(facts: &MobFacts) -> Result<Allay, String> {
        let sound = |name| super::sound(facts, name);
        Ok(Allay {
            types: [ALLAY],
            note_blocks: states(facts, "minecraft:note_block")?,
            jukeboxes: states(facts, "minecraft:jukebox")?,
            duplicators: facts
                .tags
                .get("minecraft:item", "minecraft:duplicates_allays")
                .unwrap_or_default()
                .to_vec(),
            chime: sound("minecraft:block.amethyst_block.chime")?,
            given: sound("minecraft:entity.allay.item_given")?,
            taken: sound("minecraft:entity.allay.item_taken")?,
            with_item: sound("minecraft:entity.allay.ambient_with_item")?,
            without_item: sound("minecraft:entity.allay.ambient_without_item")?,
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        fields(&[
            ("liked", NIL),
            ("note_block", NIL),
            ("inventory", Value::List(vec![NIL])),
            ("duplication", Value::Int(0)),
            ("dancing", Value::bool(false)),
            ("jukebox", NIL),
            ("listener", NIL),
        ])
    }

    /// `getItemDepositPosition`: above the note block it likes, which it
    /// forgets once that is gone, far or long silent; else the player.
    fn deposit(&self, t: &mut Turn) -> Option<Tracker> {
        if let Some((dimension, pos)) = note_block(t.data()) {
            let at = t.block();
            let near = dimension == t.level.dimension
                && (0..3).all(|i| (at[i] - pos[i]).abs() <= NOTE_BLOCK_DISTANCE);
            // One out of what it can read counts as still there.
            let there = |s: u16| self.note_blocks.contains(&s);
            if near
                && t.level.block(pos).is_none_or(there)
                && t.has(Mem::LikedNoteblockCooldownTicks)
            {
                return Some(Tracker::block([pos[0], pos[1] + 1, pos[2]]));
            }
            t.mob.body.data.set("note_block", NIL);
        }
        self.liked_player(t).map(|r| Tracker::entity(r, true))
    }

    /// `getLikedPlayer`: in play and within 64 blocks.
    fn liked_player(&self, t: &Turn) -> Option<Ref> {
        let r = Ref {
            kind: RefKind::Player,
            uuid: liked(t.data())?,
        };
        match t.sensing.entity(&r) {
            Some(Entity::Player(p))
                if p.mode != GameMode::Spectator && t.distance_sq(p.position) < 4096.0 =>
            {
                Some(r)
            }
            _ => None,
        }
    }

    /// `AllayAi.throwItem`: one of what it carries, toward a block above
    /// `at`.
    fn throw(&self, t: &mut Turn, at: [f64; 3]) {
        let mut slots = slots(t.data());
        let Some(stack) = slots[0].take() else {
            return;
        };
        let count = items::count(&stack);
        if count > 1 {
            slots[0] = Some(items::with_count(&stack, count - 1));
        }
        put_slots(&mut t.mob.body.data, slots);
        let one = items::with_count(&stack, 1);
        let to = [at[0], at[1] + 1.0, at[2]];
        let thrown = thrown(
            one.clone(),
            t.pos(),
            t.eye_y(),
            to,
            [f(0.2), f(0.3), f(0.2)],
            0.2,
        );
        t.effect(Effect::Throw(thrown));
        if let Some(player) = self.liked_player(t) {
            let [x, y, z] = fmath::block(at);
            t.effect(Effect::Delivered {
                player: player.uuid,
                cell: [x, y - 1, z],
                stack: one,
            });
        }
        if t.level.time % 7 == 0 && t.level.random.double() < 0.9 {
            let pitch = PITCHES[t.level_int(16) as usize];
            t.sound("minecraft:entity.allay.item_thrown", 1.0, pitch);
        }
    }

    /// `Mob.aiStep`'s looting, of what it wants within a block of it
    /// (`InventoryCarrier.pickUpItem`).
    fn collect(&self, t: &mut Turn) {
        if held(t).is_none() || t.has(Mem::ItemPickupCooldownTicks) {
            return;
        }
        let around = sensing::inflate(&t.bbox(), 1.0, 1.0, 1.0);
        for i in 0..t.sensing.items.len() {
            let item = &t.sensing.items[i];
            if item.count <= 0
                || item.pickup_delay != 0
                || !sensing::intersects(&sensors::item_box(item), &around)
                || !BrainFamily::wants(self, t, item)
            {
                continue;
            }
            let (uuid, count) = (item.uuid, item.count);
            let stack = items::new_stack(item.item, count, item.components.clone());
            let mut slots = slots(t.data());
            let left = food::add(t.level.facts, &mut slots, &stack);
            put_slots(&mut t.mob.body.data, slots);
            t.effect(Effect::Pickup {
                item: uuid,
                count: count - left,
            });
            t.sensing.items[i].count = left;
        }
    }

    /// `shouldStopDancing`.
    fn music_gone(&self, t: &Turn) -> bool {
        let Some(at) = cell(t.data().get("jukebox")) else {
            return true;
        };
        !bs::near_center(at, t.pos(), 10.0)
            || t.level
                .block(at)
                .is_some_and(|s| !self.jukeboxes.contains(&s))
    }

    /// `duplicateAllay`: a new one where it is, and neither again for five
    /// minutes.
    fn duplicate(&self, i: &mut Interaction) -> Outcome {
        let Some(ty) = Type::of(i.rules.facts, ALLAY) else {
            return Outcome::Pass;
        };
        let mut child = living_body::fresh(i.rules, ty);
        child.mob.persistent = true;
        for data in [&mut child.data, &mut i.mob.body.data] {
            data.set("duplication", Value::Int(DUPLICATION));
        }
        Outcome::Done(Done {
            hand: Some(Hand::Use(1)),
            events: vec![InteractEvent::Entity(18)],
            others: Some(other(self.chime)),
            spawn: Some(Box::new(child)),
            ..Done::default()
        })
    }
}

/// A sound at volume 2 the player that uses it hears by itself.
fn other(sound: i32) -> Other {
    Other {
        sound,
        source: Source::Named("neutral"),
        volume: 2.0,
        pitch: 1.0,
        at: At::Animal,
    }
}

/// `BehaviorUtils.throwItem(thrower, stack, to, speed, below)`: `{stack,
/// from, velocity}`.
fn thrown(
    stack: Value,
    [x, y, z]: [f64; 3],
    eye_y: f64,
    to: [f64; 3],
    speed: [f64; 3],
    below: f64,
) -> Value {
    let d = [to[0] - x, to[1] - y, to[2] - z];
    let length = (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).sqrt();
    let unit = if length < f(1.0e-5) {
        [0.0; 3]
    } else {
        d.map(|v| v / length)
    };
    let velocity = std::array::from_fn(|i| unit[i] * speed[i]);
    Value::Tuple(vec![
        stack,
        Value::vec3([x, eye_y - f(below), z]),
        Value::vec3(velocity),
    ])
}

fn liked(data: &FamilyData) -> Option<Uuid> {
    data.get("liked")?.as_binary()?.try_into().ok()
}

fn cell(v: Option<&Value>) -> Option<[i32; 3]> {
    v?.as_ivec3().map(|c| c.map(|n| n as i32))
}

/// `LIKED_NOTEBLOCK_POSITION`: `{dimension, cell}`.
fn note_block(data: &FamilyData) -> Option<(Atom, [i32; 3])> {
    let [dimension, pos] = data.get("note_block")?.as_tuple_n::<2>()?;
    Some((dimension.as_atom()?.clone(), cell(Some(pos))?))
}

/// The one slot of what it collected.
fn slots(data: &FamilyData) -> Vec<Option<Value>> {
    let first = data
        .get("inventory")
        .and_then(Value::as_list)
        .and_then(|l| l.first())
        .filter(|s| !s.is_nil());
    vec![first.cloned()]
}

fn put_slots(data: &mut FamilyData, slots: Vec<Option<Value>>) {
    let list = slots.into_iter().map(|s| s.unwrap_or(NIL)).collect();
    data.set("inventory", Value::List(list));
}

fn hand_of(body: &Body) -> Option<&Value> {
    body.mob.equipment.get(Slot::Mainhand)
}

fn held<'a>(t: &'a Turn) -> Option<&'a Value> {
    hand_of(&t.mob.body)
}

/// `setDancing`.
fn dance(t: &mut Turn, on: bool) {
    if !t.mob.body.mob.no_ai && flag(t.data(), "dancing") != on {
        t.mob.body.data.set("dancing", Value::bool(on));
    }
}

fn allay<'w>(t: &Turn<'_, 'w>) -> Option<&'w Allay> {
    t.family()?.as_any().downcast_ref::<Allay>()
}

// ## Its behaviours

/// `GoAndGiveItemsToTarget`: with something to give and somewhere to, it
/// flies there and throws it from within three blocks.
#[derive(Clone, Debug, PartialEq)]
struct Give;

impl Give {
    fn target(t: &mut Turn) -> Option<Tracker> {
        slots(t.data())[0].as_ref()?;
        allay(t)?.deposit(t)
    }
}

impl Timer for Give {
    fn extra(&mut self, t: &mut Turn) -> bool {
        Give::target(t).is_some()
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        Give::target(t).is_some()
    }

    fn start(&mut self, t: &mut Turn) {
        if let Some(target) = allay(t).and_then(|a| a.deposit(t)) {
            t.remember(Mem::LookTarget, MemValue::Tracker(target));
            t.remember(Mem::WalkTarget, bs::walk(target, f(2.25), 3));
        }
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(a) = allay(t) else {
            return;
        };
        let Some(at) = a.deposit(t).and_then(|target| bs::position(t, &target)) else {
            return;
        };
        let (dx, dy, dz) = (at[0] - t.x(), at[1] - t.eye_y(), at[2] - t.z());
        if (dx * dx + dy * dy + dz * dz).sqrt() < 3.0 {
            a.throw(t, at);
            t.remember(Mem::ItemPickupCooldownTicks, MemValue::Int(PICKUP_COOLDOWN));
        }
    }
}

/// `StayCloseToTarget`: back to within four blocks of where it delivers
/// once 16 away, unless it sees an item it wants.
#[derive(Clone, Debug, PartialEq)]
struct StayClose;

impl Trigger for StayClose {
    fn conditions(&self) -> Conds {
        Conds::NONE
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let Some(target) = allay(t).and_then(|a| a.deposit(t)) else {
            return false;
        };
        if t.has(Mem::NearestVisibleWantedItem) {
            return false;
        }
        match bs::position(t, &target) {
            Some(at) if t.distance_sq(at) >= 256.0 => {
                t.remember(Mem::LookTarget, MemValue::Tracker(target));
                t.remember(Mem::WalkTarget, bs::walk(target, f(2.25), 4));
                true
            }
            _ => false,
        }
    }
}

/// `RandomStroll.fly`: somewhere ahead of it, in the air or in water.
#[derive(Clone, Debug, PartialEq)]
struct FlyStroll;

impl Trigger for FlyStroll {
    fn conditions(&self) -> Conds {
        Conds::new(&[(Mem::WalkTarget, Cond::Absent)])
    }

    fn trigger(&mut self, t: &mut Turn) -> bool {
        let [x, _, z] = fmath::view_vector(t.pitch(), t.head());
        let to = random_pos::air_and_water(t, 10, 7, -2, [x, z]);
        t.remember_opt(
            Mem::WalkTarget,
            to.map(|p| bs::walk(Tracker::point(p), 1.0, 0)),
        );
        true
    }
}

impl BrainFamily for Allay {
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
        let [wander] = super::gates(uuid, [0x4C1F]);
        let core = vec![
            bs::swim(0.8),
            panic(2.5, "minecraft:panic_causes"),
            bs::look_sink(45, 90),
            bs::move_sink(150, 250),
            count_down(Mem::LikedNoteblockCooldownTicks),
            count_down(Mem::ItemPickupCooldownTicks),
        ];
        let idle = vec![
            bs::go_to_wanted_item(Test::Family(MAY_TAKE), 1.75, true, 32),
            b::timed(Conds::NONE, 20, 20, Give),
            b::one_shot(StayClose),
            bs::look_sometimes(Pick::Any, 6.0, (30, 60)),
            b::run_one(
                vec![
                    (b::one_shot(FlyStroll), 2),
                    (bs::walk_to_look_target(Test::Always, Speed::of(1.0), 3), 2),
                    (b::do_nothing(30, 60), 1),
                ],
                wander,
                Conds::NONE,
            ),
        ];
        Brain::new(
            &[
                (Sensor::NearestLiving, 20),
                (Sensor::Players, 20),
                (Sensor::HurtBy, 20),
                (Sensor::Items, 20),
            ],
            vec![
                Package::from(Activity::Core, 0, core, Conds::NONE, &[]),
                Package::from(Activity::Idle, 0, idle, Conds::NONE, &[]),
            ],
            random,
            Some(&[
                Mem::LikedNoteblockCooldownTicks,
                Mem::ItemPickupCooldownTicks,
            ]),
            &[],
        )
    }

    /// One loaded does not dance.
    fn started(&self, t: &mut Turn) {
        dance(t, false);
        if cell(t.data().get("jukebox")).is_some() {
            t.mob.body.data.set("jukebox", NIL);
        }
    }

    fn update_activity(&self, t: &mut Turn) {
        t.first_valid(&[Activity::Idle]);
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        Some(if held(t).is_some() {
            self.with_item
        } else {
            self.without_item
        })
    }

    /// `wantsToPickUp`: the same item as it holds, a potion's contents
    /// too, with room for it.
    fn wants(&self, t: &Turn, item: &SensedItem) -> bool {
        let Some(own) = held(t) else {
            return false;
        };
        if !t.level.rules.mob_griefing || items::item_id(own) != Some(item.item) {
            return false;
        }
        let stack = items::new_stack(item.item, item.count, item.components.clone());
        let potion = |s| items::component(s, "minecraft:potion_contents");
        potion(own) == potion(&stack) && food::can_add(t.level.facts, &slots(t.data()), &stack)
    }

    /// What `GoToWantedItem` asks beside its cooldown: it may take items,
    /// and this one lies inside the border.
    fn test(&self, t: &mut Turn, tag: u32) -> bool {
        tag == MAY_TAKE
            && held(t).is_some()
            && t.remembered(Mem::NearestVisibleWantedItem)
                .is_some_and(|item| {
                    let [x, _, z] = fmath::block(item.position).map(f64::from);
                    t.level.border.is_none_or(|[x0, z0, x1, z1]| {
                        x + 1.0 > x0 && x < x1 && z + 1.0 > z0 && z < z1
                    })
                })
    }
}

// ## The mob

impl Hooks for Allay {
    fn brain(&self) -> Option<&dyn BrainFamily> {
        Some(self)
    }
}

impl Family for Allay {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(Allay::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        vec![
            value(
                "allay_dancing",
                Value::bool(flag(&body.data, "dancing")),
                Value::bool(false),
            ),
            value(
                "allay_can_duplicate",
                Value::bool(int(&body.data, "duplication") == 0),
                Value::bool(true),
            ),
        ]
    }

    /// The player it likes cannot hurt it.
    fn ignores(&self, body: &Body, hit: &Hit) -> bool {
        hit.attacker
            .as_ref()
            .is_some_and(|a| a.player && liked(&body.data) == Some(a.uuid))
    }

    /// `dropEquipment`: what it collected and what it holds, but for one
    /// with the Curse of Vanishing.
    fn carried(&self, body: &mut Body) -> Vec<Value> {
        let kept = |s: &&Value| items::enchantment(s, "minecraft:vanishing_curse").is_none();
        let mut all: Vec<Value> = slots(&body.data).into_iter().flatten().collect();
        all.extend(hand_of(body).filter(kept).cloned());
        all
    }
}

impl Kind for Allay {
    fn module(&self) -> &'static str {
        "Valimc.Entity.Allay"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    /// A brain mob registers no goals.
    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    fn navigation(&self, _type_id: u16) -> NavSpec {
        NavSpec {
            kind: NavKind::Fly,
            can_float: true,
            required_length: Some(48),
            ..NavSpec::default()
        }
    }

    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            travel: (TravelKind::Hovering, false),
            ..KindMotion::default()
        }
    }

    fn move_control(&self, t: &mut Turn) {
        flying::hover(t, 20.0);
    }

    fn egg_baby(&self, _t: &mut Turn) -> Option<Body> {
        None
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        BrainFamily::ambient_sound(self, t)
    }

    /// Its hands take only what a player gives it.
    fn wants(&self, _t: &Turn, _item: i32) -> bool {
        false
    }

    fn leashable(&self) -> bool {
        true
    }

    fn follows_lead(&self) -> bool {
        false
    }

    fn still(&self) -> bool {
        true
    }

    /// `aiStep`: its looting; then, after its super, it heals, stops
    /// dancing where the music is gone and waits to duplicate.
    fn after_ai(&self, t: &mut Turn) {
        self.collect(t);
        if living_mob::alive(&t.mob.body.mob) && t.mind.tick % 10 == 0 {
            health::heal(&mut t.mob.body.mob.living.health, 1.0);
        }
        if flag(t.data(), "dancing") && t.mind.tick % 20 == 0 && self.music_gone(t) {
            dance(t, false);
            t.mob.body.data.set("jukebox", NIL);
        }
        let left = int(t.data(), "duplication");
        if left > 0 {
            t.mob.body.data.set("duplication", Value::Int(left - 1));
        }
    }

    /// `tick` after its super: the note block it heard
    /// (`AllayAi.hearNoteblock`), and panic ends a dance.
    fn after_tick(&self, t: &mut Turn) {
        let uuid = t.uuid;
        if let Some(heard) = t.level.vibrations.remove(&uuid) {
            let this = (t.level.dimension.clone(), heard.at);
            let kept = note_block(t.data());
            if kept.is_none() {
                let at = Value::ivec3(this.1.map(i64::from));
                let named = Value::tuple([Value::Atom(this.0.clone()), at]);
                t.mob.body.data.set("note_block", named);
            }
            if kept.is_none_or(|k| k == this) {
                t.remember(
                    Mem::LikedNoteblockCooldownTicks,
                    MemValue::Int(NOTE_BLOCK_TICKS),
                );
            }
        }
        if t.has(Mem::IsPanicking) {
            dance(t, false);
        }
    }

    /// `mobInteract`: a shard doubles a dancing one, an item goes in its
    /// empty hand and makes the player its own, an empty hand takes it all
    /// back.
    fn interact(&self, i: &mut Interaction) -> Outcome {
        let data = &i.mob.body.data;
        let item = i.request.item_id();
        if item.is_some_and(|id| self.duplicators.contains(&id))
            && flag(data, "dancing")
            && int(data, "duplication") == 0
        {
            return self.duplicate(i);
        }
        match (hand_of(&i.mob.body).cloned(), &i.request.item) {
            (None, Some(stack)) => {
                let one = items::with_count(stack, 1);
                let body = &mut i.mob.body;
                body.mob.equipment.set(Slot::Mainhand, Some(one));
                let player = i.request.player.map_or(NIL, |p| Value::Binary(p.to_vec()));
                body.data.set("liked", player);
                Outcome::Done(Done {
                    hand: Some(Hand::Use(1)),
                    others: Some(other(self.given)),
                    ..Done::default()
                })
            }
            (Some(own), None) if i.request.main => {
                let position = i.mob.position;
                let eye = Type::of(i.rules.facts, ALLAY).map_or(0.0, |ty| {
                    living_body::dimensions(i.rules, ty, &i.mob.body)[2]
                });
                let body = &mut i.mob.body;
                body.mob.equipment.set(Slot::Mainhand, None);
                let kept = slots(&body.data).into_iter().flatten();
                let throws = kept
                    .map(|s| thrown(s, position, position[1] + eye, position, [f(0.3); 3], 0.3))
                    .collect();
                put_slots(&mut body.data, vec![None]);
                body.data.set("liked", NIL);
                Outcome::Done(Done {
                    hand: Some(Hand::Give(own)),
                    events: vec![InteractEvent::Swing],
                    others: Some(other(self.taken)),
                    throws,
                    ..Done::default()
                })
            }
            _ => Outcome::Pass,
        }
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Allay::data_of()
    }
}
