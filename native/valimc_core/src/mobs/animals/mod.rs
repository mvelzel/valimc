//! Farm animals (VMC-081d), ported from `Valimc.Entity.Animal` (vanilla's
//! `AgeableMob` and `Animal`) and its modules: what every animal shares is
//! `Animal<S>`, a family (`Kind`) over its species `S` (`Species`, the
//! `Valimc.Entity.Animal` behaviour's callbacks): cows, mooshrooms, pigs,
//! sheep, chickens and rabbits.
//!
//! An animal's age, forced age, age lock, love and the player who caused it
//! are its data (`age`, `forced_age`, `age_locked`, `in_love`,
//! `love_cause`); a baby's age is negative and counts up, a parent's is
//! positive after breeding and counts down. Breeding, feeding and growing
//! draw on the mob's own random where vanilla's do; variants and colours on
//! the level's.
//!
//! Outside actions (`interact`): a player's item used on an animal runs the
//! species' own `mobInteract` (milking, shearing, stew), then
//! `Animal.mobInteract` (food: love for an adult, a tenth of its time for a
//! baby), `AgeableMob`'s golden dandelion, then the item's own use (dye).
//! `feed_love` and `feed_baby` are the scene's acts (`Animal.fall_in_love`,
//! `Animal.feed_baby`).

pub mod anger;
pub mod bee;
pub mod cat;
pub mod chicken;
pub mod cow;
pub mod equine;
pub mod fox;
pub mod happy_ghast;
pub mod mooshroom;
pub mod nautilus;
pub mod ocelot;
pub mod panda;
pub mod parrot;
pub mod pig;
pub mod polar_bear;
pub mod rabbit;
pub mod sheep;
pub mod steering;
pub mod strider;
pub mod tamable;
pub mod turtle;
pub mod variants;
pub mod wolf;

use crate::mobs::ai::Extra;
use crate::mobs::ai::brain::BrainFamily;
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath;
use crate::mobs::ai::goals::move_to_block::MoveToBlock;
use crate::mobs::ai::hooks::{Hooks, Tag};
use crate::mobs::ai::mind::Own;
use crate::mobs::ai::resize;
use crate::mobs::ai::turn::{Eyes, Seen, Turn};
use crate::mobs::combat::{Event, Family, Hit, Place, Rules, SoundKind, SoundRef};
use crate::mobs::cue::Grain;
use crate::mobs::facts::MobFacts;
use crate::mobs::facts::families::AnimalFact;
use crate::mobs::kinds::gear::Mount;
use crate::mobs::kinds::interact::{Done, Hand, InteractEvent, Interaction, Outcome};
use crate::mobs::kinds::{Kind, KindMotion, NavSpec, Registered};
use crate::mobs::level::Level;
use crate::mobs::living::{body, items, mob as living_mob};
use crate::mobs::model::{Body, FamilyData, Mob, MobMotion, NativeMob, Slot};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{Entity, Ref, SensedItem, Uuid, inflate, intersects};
use crate::mobs::term::{Atom, Map, NIL, Value};

/// `@ageable`: the shared data of a fresh animal.
pub fn ageable() -> Vec<(Atom, Value)> {
    vec![
        (Atom::from_static("age"), Value::Int(0)),
        (Atom::from_static("forced_age"), Value::Int(0)),
        (Atom::from_static("age_locked"), Value::bool(false)),
        (Atom::from_static("in_love"), Value::Int(0)),
        (Atom::from_static("love_cause"), NIL),
    ]
}

/// A species: one animal module's own parts (`Valimc.Entity.Animal`'s
/// callbacks and the `Kind` hooks it overrides).
pub trait Species: Send + Sync + Sized + 'static {
    /// Its entity type.
    const TYPE: &'static str;
    /// The Elixir module.
    const MODULE: &'static str;

    /// `goals/0`.
    fn goals(&self, a: &Animal<Self>, facts: &MobFacts) -> Registered;

    /// `defaults/0`: its own data (beyond the ageable part), without draws.
    fn defaults(&self) -> Vec<(Atom, Value)>;

    /// `fields/1`: its own entity data fields `(field, value, default)`.
    fn fields(&self, a: &Animal<Self>, data: &FamilyData) -> Vec<(Atom, Value, Value)>;

    /// `offspring/2`: the child's own data, drawn from the parent's random,
    /// with its sensed partner's data.
    fn offspring(&self, a: &Animal<Self>, t: &mut Turn, partner: &FamilyData)
    -> Vec<(Atom, Value)>;

    /// `settle/1`: its part of `aiStep` after the shared one.
    fn settle(&self, _a: &Animal<Self>, _t: &mut Turn) {}

    /// `Kind::thunder`: lightning's own change to it.
    fn thunder(&self, _facts: &MobFacts, _mob: &mut NativeMob, _events: &mut Vec<Event>) -> bool {
        false
    }

    /// `properties/1`: what its loot tables read of it.
    fn properties(&self, _data: &FamilyData) -> Vec<(String, String)> {
        Vec::new()
    }

    /// `interact/2`: its own `mobInteract`, before the shared one.
    fn interact(&self, _a: &Animal<Self>, _i: &mut Interaction) -> Outcome {
        Outcome::Pass
    }

    /// `use_item/2`: a held item's own use after the rest passed.
    fn use_item(&self, _a: &Animal<Self>, _i: &mut Interaction) -> Outcome {
        Outcome::Pass
    }

    /// `server_ai_step/1`: its own `customServerAiStep` in place of the
    /// shared one (true: it has one).
    fn server_ai_step(&self, _a: &Animal<Self>, _t: &mut Turn) -> bool {
        false
    }

    /// `Kind::turns_riders`.
    fn turns_riders(&self) -> bool {
        false
    }

    /// `spawn_part/2`: its part of `finalizeSpawn` before the shared one.
    fn spawn_part(&self, _a: &Animal<Self>, _t: &mut Turn, _reason: &Atom) {}

    /// `Kind::loaded`.
    fn loaded(&self, _rules: &Rules, _body: &mut Body) {}

    /// `ate/1` (`Mob.ate`).
    fn ate(&self, _a: &Animal<Self>, _t: &mut Turn) {}

    /// `ambient_sound/1`; None: its type's.
    fn ambient_sound(&self, _a: &Animal<Self>, _t: &mut Turn) -> Option<Option<i32>> {
        None
    }

    /// `sound/2`: its own hurt or death sound.
    fn sound(&self, _a: &Animal<Self>, _body: &Body, _which: SoundKind) -> Option<SoundRef> {
        None
    }

    /// `Mob.new/1`'s motion (a rabbit's hop).
    fn motion(&self) -> MobMotion {
        MobMotion::default()
    }

    /// Its eating sounds of one feeding, in place of `eat_sound` (a goat's,
    /// a sniffer's two).
    fn eat_sounds(&self, _i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        None
    }

    /// `playEatingSound` (a pig's, a cat's), else none.
    fn eat_sound(&self, _data: &FamilyData) -> Option<Eating> {
        None
    }

    /// Its part after the shared `mobInteract` took a player's use (a cat
    /// that was fed stays).
    fn handled(&self, _i: &mut Interaction) {}

    /// `tick_start/1`: its `tick()` before `super.tick()` (a strider's
    /// shivering).
    fn tick_start(&self, _a: &Animal<Self>, _t: &mut Turn) {}

    /// Its `aiStep()` before `super.aiStep()`.
    fn before_ai(&self, _a: &Animal<Self>, _t: &mut Turn) {}

    /// `Kind::flown`.
    fn flown(&self, _a: &Animal<Self>, _t: &mut Turn, _moved: (f64, bool)) {}

    /// `Hooks::position`: a stroll target of its own.
    fn position(&self, _a: &Animal<Self>, _t: &mut Turn, _tag: Tag) -> Option<[f64; 3]> {
        None
    }

    /// `canBeABaby`: a parrot has no babies.
    fn young(&self) -> bool {
        true
    }

    /// `motion/0`: how the kernel moves it (a strider walks on lava).
    fn kernel_motion(&self) -> KindMotion {
        KindMotion::default()
    }

    /// `walk_value/2`: its `getWalkTargetValue`; None: an animal's.
    fn walk_value(&self, _a: &Animal<Self>, _t: &mut Turn, _pos: [i32; 3]) -> Option<f64> {
        None
    }

    /// `Hooks::block` of its own move-to-block goals (a rabbit's garden).
    fn block(
        &self,
        _a: &Animal<Self>,
        _t: &mut Turn,
        _tag: Tag,
        _cell: [i32; 3],
        _goal: &mut MoveToBlock,
    ) -> bool {
        false
    }

    // The `Valimc.AI.Kind` hooks an animal module overrides beyond the
    // shared ones (a turtle's, a cat's); each default is the shared
    // animal's.

    /// `navigation/0`.
    fn navigation(&self) -> NavSpec {
        NavSpec::default()
    }

    /// `finalize/2`: its own `finalizeSpawn` in place of the shared one
    /// (`Animal.finalize`: its own part, then `Mob`'s).
    fn finalize(&self, a: &Animal<Self>, t: &mut Turn, reason: &Atom) {
        self.spawn_part(a, t, reason);
        crate::mobs::ai::spawn::mob(t, reason);
    }

    /// `move_control/1`.
    fn move_control(&self, _a: &Animal<Self>, _t: &mut Turn) {}

    /// `Kind::after_conversion`: what another mob that became it is first (a
    /// tadpole's frog).
    fn converted(&self, _body: &mut Body) {}

    /// `after_ai/1`: its `aiStep` after its super, in place of the shared
    /// one (`Animal.settle`) it wraps.
    fn after_ai(&self, a: &Animal<Self>, t: &mut Turn) {
        a.settle(t);
    }

    /// `after_tick/1`.
    fn after_tick(&self, _a: &Animal<Self>, _t: &mut Turn) {}

    /// `step_sound/1`.
    fn step_sound(&self, _a: &Animal<Self>, t: &mut Turn, on: ([i32; 3], u16)) {
        t.step(on);
    }

    /// `swim_sound/0`, `swim_volume/0`.
    fn swim_sound(&self) -> Option<&'static str> {
        None
    }

    fn swim_volume(&self) -> f64 {
        1.0
    }

    /// `stable_destination?/2`.
    fn stable_destination(&self, _a: &Animal<Self>, _t: &Turn, _pos: [i32; 3]) -> Option<bool> {
        None
    }

    /// Its own test of the mob (a goal's guard, `Hooks::test`).
    fn test(&self, _a: &Animal<Self>, _t: &mut Turn, _tag: Tag) -> bool {
        false
    }

    /// `can_fall_in_love?/1`: whether it may fall in love beyond the shared
    /// rule (a turtle carrying an egg may not).
    fn can_fall_in_love(&self, _body: &Body) -> bool {
        true
    }

    /// A breeding of its own (`Goals.Breed`'s `breed:`, a turtle's egg);
    /// by default `Animal.breed`.
    fn breed(&self, a: &Animal<Self>, t: &mut Turn, _breeding: Option<Tag>, partner: &Seen) {
        a.breed(t, partner);
    }

    /// `die` before its super.
    fn dies(&self, _body: &mut Body) {}

    /// `brain/0`: a brain animal's brain (an axolotl's); None: goals.
    fn brain(&self) -> Option<&dyn BrainFamily> {
        None
    }

    /// `look_control/1`: its own look control (true: it ran).
    fn look_control(&self, _a: &Animal<Self>, _t: &mut Turn) -> bool {
        false
    }

    /// `Hooks::navigates`.
    fn navigates(&self, _t: &Turn) -> bool {
        true
    }

    /// `Family::blossoms_poison`.
    fn blossoms_poison(&self) -> bool {
        false
    }

    /// `Family::strikes_with`.
    fn strikes_with(&self) -> Option<u16> {
        None
    }

    /// `Family::hit_taken`.
    fn hit_taken(&self, _mob: &mut NativeMob, _events: &mut Vec<Event>) {}

    /// `hit/2`: what its `doHurtTarget` adds to a melee hit.
    fn hit(&self, _a: &Animal<Self>, _t: &mut Turn, _target: &Seen) {}

    /// `max_air/0` and whether it keeps its own air (`air/2`): None, a
    /// land animal's.
    fn max_air(&self) -> Option<i32> {
        None
    }

    /// `air/2`: its air from its supply and wetness.
    fn air(&self, _supply: i32, _wet: bool) -> Option<(i32, f64)> {
        None
    }

    /// `wet?/1`: None, in water.
    fn wet(&self, _a: &Animal<Self>, _t: &Turn) -> Option<bool> {
        None
    }

    /// `hidden?/1`: hidden from enemies.
    fn hidden(&self, _body: &Body) -> bool {
        false
    }

    /// `getMaxHeadYRot`; None: its type's.
    fn max_yaw(&self, _t: &Turn) -> Option<f64> {
        None
    }

    /// Whether its body keeps from turning now (`Hooks::holds_body`).
    fn holds_body(&self, _t: &Turn) -> bool {
        false
    }

    /// `taken/2`: its own take on a hit (`Family::taken`).
    fn taken(&self, _body: &Body, _hit: &Hit) -> Option<Hit> {
        None
    }

    /// `actuallyHurt` after its super (`Family::landed`).
    fn landed(
        &self,
        _rules: &Rules,
        _body: &mut Body,
        _uuid: &Uuid,
        _hit: &Hit,
        _events: &mut Vec<Event>,
    ) {
    }

    /// `canBeABaby`.
    fn has_young(&self) -> bool {
        true
    }

    /// Whether what it turns into stays a baby if it is one (a hoglin's
    /// zoglin; a tadpole's frog keeps an age).
    fn turns(&self) -> bool {
        false
    }

    /// `getBabyStartAge`.
    fn baby_age(&self) -> i64 {
        -24_000
    }

    /// `getDefaultDimensions` of its state (a sniffer digging); None: its
    /// type's, or its baby's.
    fn dimensions(&self, _body: &Body) -> Option<[f32; 3]> {
        None
    }

    /// `sanitizeScale`: how much of attribute `scale` its body takes.
    fn sized(&self, scale: f32) -> f32 {
        scale
    }

    /// `getBaseExperienceReward`; None: an animal's.
    fn experience(&self, _body: &Body) -> Option<i32> {
        None
    }

    /// `Kind::leaps`.
    fn leaps(&self, _body: &Body) -> bool {
        false
    }

    /// `Kind::rooted`.
    fn rooted(&self, _body: &Body) -> bool {
        false
    }

    /// `Hooks::water_cost`.
    fn water_cost(&self, _t: &Turn) -> Option<f64> {
        None
    }

    /// Whether `getBreedOffspring` makes the baby persistent (an axolotl's).
    fn keeps_babies(&self) -> bool {
        false
    }

    /// `before_hurt/2`: its part before a hurt lands.
    fn before_hurt(&self, _a: &Animal<Self>, _body: &Body, _hit: &Hit) -> Option<Body> {
        None
    }

    /// What a child made with its data still needs (a tame wolf's health, a
    /// kid's cooldowns), `made` being all its species gave it; true if it is
    /// more than its data.
    fn raised(&self, _body: &mut Body, _made: &[(Atom, Value)]) -> bool {
        false
    }

    /// `calculateFallDamage`: its own of the shared amount.
    fn fall_damage(&self, amount: i64) -> i64 {
        amount
    }

    /// Its size in its pose against its standing one's.
    fn scale(&self, _body: &Body) -> f32 {
        1.0
    }

    // What a tame animal overrides (`Hooks`, `Family` and `Kind` say what
    // each is).

    fn can_attack(&self, _eyes: &Eyes, _target: Entity<'_, Extra>) -> bool {
        true
    }

    fn max_pitch(&self, t: &Turn) -> f64 {
        t.facts.max_head_x_rot
    }

    fn ally(&self, _level: &Level, _eyes: &Eyes, _target: &Uuid) -> bool {
        false
    }

    fn alerts(&self, _t: &Turn, _other: &Seen, _attacker: &Ref) -> bool {
        true
    }

    fn can_mate(&self, _t: &Turn, _partner: &Seen) -> bool {
        true
    }

    fn avenges(&self, _t: &Turn, _target: &Seen, _owner: &Uuid) -> bool {
        true
    }

    fn leash_allowed(&self, _body: &Body) -> bool {
        true
    }

    fn struck(&self, _body: &mut Body) {}

    fn absorbs(&self, _rules: &Rules, _body: &Body, _source: u16) -> bool {
        false
    }

    fn absorbed(
        &self,
        _rules: &Rules,
        _body: &mut Body,
        _uuid: &Uuid,
        _at: [f64; 3],
        _damage: f64,
        _events: &mut Vec<Event>,
    ) {
    }

    fn armor_hurt(
        &self,
        _rules: &Rules,
        _mob: &mut Mob,
        _uuid: &Uuid,
        _damage: f64,
        _events: &mut Vec<Event>,
    ) {
    }

    fn armor_sound(&self) -> Option<SoundRef> {
        None
    }

    fn credit(&self, _body: &Body) -> Option<Uuid> {
        None
    }

    /// Whether a use its own `interact` passed goes on to `Animal`'s (a
    /// panda takes its food itself).
    fn shares(&self, _i: &Interaction) -> bool {
        true
    }

    /// Its own `setTarget`; false: the usual.
    fn set_target(&self, _t: &mut Turn, _target: Option<Ref>) -> bool {
        false
    }

    /// `Kind::wants`, `Kind::pick_up`: what it picks up, and how.
    fn wants(&self, _t: &Turn, _item: i32) -> bool {
        true
    }

    fn pick_up(&self, _t: &mut Turn, _item: &SensedItem) -> bool {
        false
    }

    /// `Kind::loots`.
    fn loots(&self) -> bool {
        false
    }

    /// `Family::lets_go`: what it carries leaves it as it dies.
    fn lets_go(&self, _body: &mut Body) -> Vec<Value> {
        Vec::new()
    }

    /// The child its spawn egg makes of it (`partner` its own data).
    fn egg_offspring(&self, a: &Animal<Self>, t: &mut Turn) -> Vec<(Atom, Value)> {
        let own = t.data().clone();
        self.offspring(a, t, &own)
    }

    // What a horse or llama overrides.

    /// Its whole `mobInteract`, in place of the shared one it may end in
    /// (`Animal::shared_interact`).
    fn own_interact(&self, _a: &Animal<Self>, _i: &mut Interaction) -> Option<Outcome> {
        None
    }

    /// `getBreedOffspring` with `partner` (itself for a spawn egg) as a
    /// whole body, maybe of another type; None: its type's with `offspring`.
    fn child(&self, _a: &Animal<Self>, _t: &mut Turn, _partner: Option<&Seen>) -> Option<Body> {
        None
    }

    /// `canAgeUp` but for its age and its lock.
    fn grows(&self) -> bool {
        true
    }

    /// `hurtServer` after its super of a hurt that landed.
    fn hurt(&self, _body: &mut Body, _hit: &Hit) {}

    // `Kind`'s and `Hooks`' of the same names.

    fn uses_slot(&self, _body: &Body, _slot: Slot) -> bool {
        true
    }

    fn takes_dispensed(&self, _body: &Body, _slot: Slot) -> bool {
        false
    }

    fn shearable(&self, body: &Body) -> bool {
        !body.mob.riding.is_vehicle()
    }

    fn mount(&self, _body: &Body) -> Option<Mount> {
        None
    }

    fn set_chest(&self, _body: &mut Body, _on: bool) -> bool {
        false
    }

    fn carried(&self, _body: &mut Body) -> Vec<Value> {
        Vec::new()
    }

    fn immobile(&self, _body: &Body) -> bool {
        false
    }

    fn perform(&self, _t: &mut Turn, _tag: Tag, _target: &Seen) {}

    fn sensed_own(&self) -> bool {
        false
    }

    fn own_sensed(
        &self,
        _facts: &MobFacts,
        _mob: &NativeMob,
    ) -> Option<Box<dyn crate::mobs::ai::Opaque>> {
        None
    }

    fn own_change(&self, _own: &mut Own, _change: &dyn crate::mobs::ai::Opaque) {}

    fn climbs(&self, _body: &Body) -> Option<bool> {
        None
    }

    fn fell(&self, _rules: &Rules, _body: &Body, _distance: f64, _events: &mut Vec<Event>) -> bool {
        true
    }

    fn bears_falls(&self) -> bool {
        false
    }

    fn drivable(&self, _body: &Body) -> bool {
        false
    }

    fn boost(&self, _mob: &mut NativeMob) -> bool {
        false
    }

    /// `Family::seats`.
    fn seats(&self, _body: &Body, _eye: f64) -> usize {
        1
    }

    /// `Family::seat`.
    fn seat(&self, _body: &Body, _height: f64, _place: Place) -> Option<[f64; 3]> {
        None
    }

    fn equip_sound(&self, _body: &Body, _slot: Slot) -> Option<&'static str> {
        None
    }

    fn ridden(&self, _t: &mut Turn, _yaw: f64, _pitch: f64) {}

    /// `tickRidden` with a player driving it who does not go forward.
    fn slowed(&self, _t: &mut Turn) {}

    fn jumps(&self, _i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        None
    }

    fn leash_speed(&self) -> f64 {
        1.0
    }

    fn pulled(&self, _t: &mut Turn) {}

    fn swim(&self, _t: &mut Turn, _volume: f64) -> Option<(&'static str, f64)> {
        None
    }

    fn volume(&self, _body: &Body, volume: f64) -> f64 {
        volume
    }

    fn ambient_wait(&self, _body: &Body, interval: i32) -> i32 {
        interval
    }

    fn even_voice(&self) -> bool {
        false
    }

    fn breathes(&self, _body: &Body) -> bool {
        false
    }

    fn precise(&self, _body: &Body) -> bool {
        false
    }

    fn boarded(&self, _body: &mut Body, _on: bool) {}

    fn collider(&self, _body: &Body, _position: [f64; 3]) -> Option<[f64; 6]> {
        None
    }

    fn leash_reach(&self) -> (f64, f64) {
        crate::mobs::ai::leash::REACH
    }

    fn quad_lead(&self) -> bool {
        false
    }

    fn quad_holder(&self) -> bool {
        false
    }

    fn follows_lead(&self) -> bool {
        true
    }

    /// Another mob's change of its data (an evoker's wololo on a sheep).
    fn data_change(&self, _data: &mut FamilyData, _change: &dyn crate::mobs::ai::Opaque) {}
}

/// The sound an animal eats with, by id.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Eating {
    /// At its voice's volume and pitch.
    Voice(i32),
    /// At volume and pitch 1.
    Plain(i32),
}

/// An animal family over species `S`.
pub struct Animal<S> {
    pub type_id: u16,
    pub types: [&'static str; 1],
    pub fact: AnimalFact,
    pub species: S,
    /// Protocol ids of what the shared rules use.
    pub golden_dandelion: Option<i32>,
    /// `nautilus_bucket_food`, an axolotl's among them.
    pub fish_buckets: Vec<i32>,
    pub water_bucket: Option<i32>,
    pub age_lockable: bool,
}

impl<S: Species> Animal<S> {
    pub fn new(facts: &MobFacts, species: S) -> Result<Animal<S>, String> {
        let type_id = facts
            .entities
            .id(S::TYPE)
            .ok_or_else(|| format!("unknown animal {}", S::TYPE))?;
        let fact = facts
            .animal
            .animals
            .get(&type_id)
            .cloned()
            .ok_or_else(|| format!("no animal facts for {}", S::TYPE))?;
        Ok(Animal {
            type_id,
            types: [S::TYPE],
            fact,
            species,
            golden_dandelion: item(facts, "minecraft:golden_dandelion"),
            fish_buckets: facts
                .tags
                .get("minecraft:item", "minecraft:nautilus_bucket_food")
                .map(<[i32]>::to_vec)
                .unwrap_or_default(),
            water_bucket: item(facts, "minecraft:water_bucket"),
            age_lockable: !facts.entity_tag(type_id, "cannot_be_age_locked"),
        })
    }

    /// `Animal.data/1`: a fresh animal's data.
    pub fn data_fields(&self) -> Vec<(Atom, Value)> {
        let mut fields = ageable();
        fields.extend(self.species.defaults());
        fields
    }
}

/// An item a mob lets go at `at` with `delay` ticks before anyone may take
/// it, moving as a new item does (`ItemEntity`, its own random).
pub fn toss(t: &mut Turn, stack: Value, at: [f64; 3], delay: i64) {
    let velocity = launch(t);
    t.effect(Effect::Throw(Value::Tuple(vec![
        stack,
        Value::vec3(at),
        Value::vec3(velocity),
        Value::Int(delay),
    ])));
}

/// How a new item moves, from its own random.
pub fn launch(t: &mut Turn) -> [f64; 3] {
    let mut spread = || (t.next_seed() as u64 >> 11) as f64 / (1u64 << 53) as f64 * 0.2 - 0.1;
    [spread(), 0.2, spread()]
}

/// `count` of item `item` into an empty mouth (`Slot::Mainhand`), always
/// dropped on death, the item it was gone.
pub fn take(t: &mut Turn, item: &SensedItem, count: i32) {
    let stack = items::new_stack(item.item, count, item.components.clone());
    let mob = &mut t.mob.body.mob;
    mob.equipment.set(Slot::Mainhand, Some(stack));
    mob.drop_chances.0[Slot::Mainhand as usize] = Some(2.0);
    t.effect(Effect::Pickup {
        item: item.uuid,
        count: item.count,
    });
    if let Some(i) = t.sensing.items.iter_mut().find(|i| i.uuid == item.uuid) {
        i.count = 0;
    }
}

/// The first item within `range` of its box that anyone may take and
/// `wants` takes.
pub fn item_near(t: &Turn, range: f64, wants: impl Fn(&SensedItem) -> bool) -> Option<Seen> {
    let b = inflate(&t.bbox(), range, range, range);
    let mut items = t.sensing.items.iter();
    let found = items.find(|i| {
        i.count > 0
            && i.pickup_delay == 0
            && intersects(&Entity::<Extra>::Item(i).bounding_box(), &b)
            && wants(i)
    });
    found.map(|i| Seen::of(Entity::Item(i)))
}

/// A protocol item id by name.
pub fn item(facts: &MobFacts, name: &str) -> Option<i32> {
    facts.items.names.id(name).map(|id| id as i32)
}

/// The every farm animal (each `Valimc.Entity.Animals.*` module).
pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn Kind>>, String> {
    let mut kinds: Vec<Box<dyn Kind>> = vec![
        Box::new(Animal::new(facts, cow::Cow::new(facts)?)?),
        Box::new(Animal::new(facts, mooshroom::Mooshroom::new(facts)?)?),
        Box::new(Animal::new(facts, pig::Pig::new(facts)?)?),
        Box::new(Animal::new(facts, sheep::Sheep::new(facts)?)?),
        Box::new(Animal::new(facts, chicken::Chicken::new(facts)?)?),
        Box::new(Animal::new(facts, rabbit::Rabbit::new(facts)?)?),
        Box::new(Animal::new(facts, strider::Strider::new(facts)?)?),
        Box::new(Animal::new(facts, turtle::Turtle::new(facts)?)?),
        Box::new(Animal::new(facts, cat::Cat::new(facts)?)?),
        Box::new(Animal::new(facts, wolf::Wolf::new(facts)?)?),
        Box::new(Animal::new(facts, ocelot::Ocelot::new(facts)?)?),
        Box::new(Animal::new(facts, parrot::Parrot::new(facts)?)?),
        Box::new(Animal::new(facts, polar_bear::PolarBear::new(facts)?)?),
        Box::new(Animal::new(facts, panda::Panda::new(facts)?)?),
        Box::new(Animal::new(facts, fox::Fox::new(facts)?)?),
        Box::new(Animal::new(facts, bee::Bee::new(facts)?)?),
        Box::new(Animal::new(
            facts,
            nautilus::Nautilus::<false>::new(facts)?,
        )?),
        Box::new(Animal::new(facts, nautilus::Nautilus::<true>::new(facts)?)?),
        Box::new(Animal::new(facts, happy_ghast::HappyGhast::new(facts)?)?),
    ];
    kinds.extend(equine::kinds(facts)?);
    Ok(kinds)
}

// ## Data

/// An animal's age.
pub fn age(data: &FamilyData) -> i64 {
    data.age().unwrap_or(0)
}

/// `canAgeUp`: a baby whose age is not locked.
pub fn can_age_up(data: &FamilyData) -> bool {
    age(data) < 0 && !data.age_locked().unwrap_or(false)
}

/// `ageUp(seconds, forced)`: older by `seconds` (never past adult); a
/// forced ageing counts toward the forced age and starts the particle
/// timer. The timer after it from `timer`.
pub fn age_up(data: &mut FamilyData, seconds: i64, forced: bool, timer: i32) -> i32 {
    let old = age(data);
    let new = (old + seconds * 20).min(0);
    data.set_age(new);
    let mut timer = timer;
    if forced {
        let forced_age = data.forced_age().unwrap_or(0) + (new - old);
        data.set_forced_age(forced_age);
        if timer == 0 {
            timer = 40;
        }
    }
    if age(data) == 0 {
        let forced_age = data.forced_age().unwrap_or(0);
        data.set_age(forced_age);
    }
    timer
}

/// `getSpeedUpSecondsWhenFeeding`: a tenth of the baby's time left, in
/// seconds.
pub fn speed_up_seconds(ticks: i64) -> i64 {
    use crate::mobs::ai::fmath::f;
    f((ticks / 20) as f64 * f(0.1)) as i64
}

/// `setInLove(player)`: 600 ticks, caused by `player` (or its old cause).
pub fn set_in_love(data: &mut FamilyData, player: Option<Uuid>) {
    data.set_in_love(600);
    if let Some(p) = player {
        data.set_love_cause(Value::Binary(p.to_vec()));
    }
}

/// `canFallInLove`.
pub fn can_fall_in_love(data: &FamilyData) -> bool {
    data.in_love().unwrap_or(0) <= 0
}

/// What breeding leaves in the partner's data (`setAge(6000)`,
/// `resetLove`).
pub fn bred(data: &mut FamilyData) {
    data.set_age(6000);
    data.set_in_love(0);
}

pub(crate) fn mind_timer(mob: &NativeMob, forced: bool) -> Option<i32> {
    let s = mob.body.mob.ai.as_ref()?.state.as_ref()?;
    Some(if forced {
        s.forced_age_timer
    } else {
        s.age_lock_timer
    })
}

pub(crate) fn put_mind_timer(mob: &mut NativeMob, forced: bool, timer: i32) {
    if let Some(s) = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        if forced {
            s.forced_age_timer = timer;
        } else {
            s.age_lock_timer = timer;
        }
    }
}

/// `Animal.fall_in_love/2`: love a player (`player`) fed; its hearts event.
pub fn feed_love(mob: &mut NativeMob, player: Option<Uuid>) -> Vec<InteractEvent> {
    set_in_love(&mut mob.body.data, player);
    vec![InteractEvent::Entity(18)]
}

/// `Animal.feed_baby/1`: a baby fed is a tenth of its time older, and its
/// happy particles' timer starts.
pub fn feed_baby(mob: &mut NativeMob) {
    let timer = mind_timer(mob, true).unwrap_or(0);
    let seconds = speed_up_seconds(-age(&mob.body.data));
    let timer = age_up(&mut mob.body.data, seconds, true, timer);
    put_mind_timer(mob, true, timer);
}

/// `Animal.convert/2` of a body into a fresh `into` (`Mob.convertTo`
/// single): facing and moving as it did, keeping its age, effects,
/// absorption, fire, name, persistence, AI flag and its last player hurt.
pub fn convert(from: &Body, mut into: Body) -> Body {
    if let Some(a) = from.data.age() {
        into.data.set_age(a);
    }
    if let Some(a) = from.data.forced_age() {
        into.data.set_forced_age(a);
    }
    let old = &from.mob;
    into.mob.living.effects = old.living.effects.clone();
    into.mob.living.absorption = old.living.absorption;
    into.mob.living.fire_ticks = old.living.fire_ticks;
    into.mob.no_ai = old.no_ai;
    into.mob.persistent = old.persistent;
    into.mob.hurt_by_player = old.hurt_by_player;
    into.mob.player_memory = old.player_memory;
    into.mob.left_handed = old.left_handed;
    into.yaw = from.yaw;
    into.pitch = from.pitch;
    into.head_yaw = from.head_yaw;
    into.velocity = from.velocity;
    into.on_ground = from.on_ground;
    into.custom_name = from.custom_name.clone();
    into.preserved = from.preserved.clone();
    crate::mobs::riding::inherit(from, &mut into);
    into
}

// ## The tick

impl<S: Species> Animal<S> {
    /// `Animal.ai_step/1` (`customServerAiStep`): only an adult stays in
    /// love; a species with its own step runs that instead.
    fn ai_step(&self, t: &mut Turn) {
        if !self.species.server_ai_step(self, t) && age(t.data()) != 0 {
            t.mob.body.data.set_in_love(0);
        }
    }

    /// `Animal.settle/1`: `AgeableMob.aiStep` and `Animal.aiStep` after the
    /// move, then the species' own part.
    pub fn settle(&self, t: &mut Turn) {
        settle_age(t, self.species.grows());
        if age(t.data()) != 0 {
            t.mob.body.data.set_in_love(0);
        }
        let love = t.data().in_love().unwrap_or(0);
        if love > 0 {
            let love = love - 1;
            t.mob.body.data.set_in_love(love);
            if love % 10 == 0 {
                hearts(t);
            }
        }
        self.species.settle(self, t);
    }

    /// `Animal.breed/2`: the child's data from the parent's random (a baby
    /// where the parent stands), both parents' age 6,000 and love gone, the
    /// hearts event, and an orb of 1 to 7 while mobs drop loot.
    pub fn breed(&self, t: &mut Turn, partner: &Seen) {
        let partner_data = t
            .sensing
            .mob(&partner.uuid())
            .and_then(|m| m.extra.data.clone())
            .unwrap_or_else(FamilyData::empty);
        let at = t.pos();
        let child = match self.species.child(self, t, Some(partner)) {
            Some(body) => born(t, body),
            None => {
                let data = self.child_data(t, Some(&partner_data));
                match self.raised(t, &data) {
                    Some(body) => born(t, body),
                    None => Effect::Offspring {
                        type_id: self.type_id,
                        data: Map::from_pairs(
                            data.into_iter().map(|(k, v)| (Value::Atom(k), v)).collect(),
                        )
                        .map(Value::Map)
                        .unwrap_or(NIL),
                        at,
                    },
                }
            }
        };
        self.bred(t, partner, Some(child));
    }

    /// `finalizeSpawnChildFromBreeding` of a pair whose child, if it has one
    /// now, is `child`.
    pub fn bred(&self, t: &mut Turn, partner: &Seen, child: Option<Effect>) {
        let partner_data = t
            .sensing
            .mob(&partner.uuid())
            .and_then(|m| m.extra.data.clone())
            .unwrap_or_else(FamilyData::empty);
        credit(t, &partner_data);
        bred(&mut t.mob.body.data);
        if let Some(child) = child {
            t.effect(child);
        }
        t.effect(Effect::Bred(partner.reference));
        t.effect(Effect::Event(18));
        if t.level.rules.mob_drops {
            let n = t.int(7);
            let at = t.pos();
            t.effect(Effect::Orb { value: n + 1, at });
        }
    }

    // A child's body where its species gives it more than its data.
    fn raised(&self, t: &mut Turn, data: &[(Atom, Value)]) -> Option<Body> {
        let mut body = crate::mobs::kinds::fresh_like(t)?;
        for (key, value) in data {
            body.data.set(key.as_str(), value.clone());
        }
        self.raise(t, &mut body, data).then_some(body)
    }

    fn raise(&self, t: &mut Turn, body: &mut Body, made: &[(Atom, Value)]) -> bool {
        let more = self.species.raised(body, made);
        // A mind it starts with draws from a seed of its own.
        if let Some(mind) = &mut body.mob.ai {
            mind.random = LegacyRandom::new(t.next_seed());
        }
        more
    }

    /// `getBreedOffspring` with a partner of `partner` data (None: from its
    /// spawn egg, itself): a baby's.
    fn child_data(&self, t: &mut Turn, partner: Option<&FamilyData>) -> Vec<(Atom, Value)> {
        let own = match partner {
            Some(partner) => self.species.offspring(self, t, partner),
            None => self.species.egg_offspring(self, t),
        };
        let mut child: Vec<(Atom, Value)> = self.data_fields();
        for (k, v) in own {
            match child.iter_mut().find(|(ck, _)| *ck == k) {
                Some(slot) => slot.1 = v,
                None => child.push((k, v)),
            }
        }
        // A chick's laying time (and an armadillo's next scute) is its own
        // random's (the owner's, as the Elixir's `:rand`): no draw of the
        // parent's.
        if let Some(slot) = child
            .iter_mut()
            .find(|(k, _)| matches!(k.as_str(), "egg_time" | "scute_time"))
        {
            slot.1 = Value::Int(6000 + (t.next_seed().rem_euclid(6000)));
        }
        if let Some(slot) = child.iter_mut().find(|(k, _)| k.as_str() == "age") {
            slot.1 = Value::Int(self.species.baby_age());
        }
        child
    }
}

// A child whose body is made, where the parent stands.
fn born(t: &mut Turn, body: Body) -> Effect {
    let mut uuid = [0u8; 16];
    uuid[..8].copy_from_slice(&t.next_seed().to_be_bytes());
    uuid[8..].copy_from_slice(&t.next_seed().to_be_bytes());
    Effect::Summon(Box::new(NativeMob {
        uuid,
        position: t.pos(),
        hops: 0,
        body,
    }))
}

/// `getLoveCause` of either parent: the player whose animals bred.
pub fn credit(t: &mut Turn, partner: &FamilyData) {
    let cause = |data: &FamilyData| match data.love_cause() {
        Some(Value::Binary(uuid)) => uuid.as_slice().try_into().ok(),
        _ => None,
    };
    if let Some(player) = cause(t.data()).or_else(|| cause(partner)) {
        t.effect(Effect::BredBy(player));
    }
}

/// `settle_ageable/1` (`AgeableMob.aiStep`): the forced-age particles'
/// draws, the age counting toward 0, the age-lock particles' draws.
pub fn settle_ageable(t: &mut Turn) {
    settle_age(t, true);
}

/// `settle_ageable` of a type that grows up (`canAgeUp`) or stays a baby.
fn settle_age(t: &mut Turn, grows: bool) {
    let timer = t.mind.forced_age_timer;
    if timer > 0 {
        if timer % 4 == 0 {
            let [x, y, z] = random_point(t);
            let at = [x, y + 0.5, z];
            t.particles(
                "minecraft:happy_villager",
                Grain::Plain,
                at,
                1,
                [0.0; 3],
                0.0,
            );
        }
        t.mind.forced_age_timer = timer - 1;
    }
    if living_mob::alive(&t.mob.body.mob) {
        let data = &mut t.mob.body.data;
        let a = age(data);
        if grows && can_age_up(data) {
            data.set_age(a + 1);
            if a == -1 {
                grown(t);
            }
        } else if a > 0 {
            data.set_age(a - 1);
        }
    }
    age_lock_particles(t);
}

/// `AgeableMob.makeAgeLockedParticle`: over a baby just locked or let grow.
pub(crate) fn age_lock_particles(t: &mut Turn) {
    let timer = t.mind.age_lock_timer;
    if timer > 0 {
        if timer % 2 == 0 {
            let locked = t.data().age_locked().unwrap_or(false);
            let ([x, y, z], [w, h]) = (t.pos(), [t.width, t.height]);
            let up = if locked { fmath::f(0.2) } else { 0.0 };
            let at = [
                x + w * (2.0 * t.double() - 1.0),
                y + h * ((2.0 * t.double() - 1.0) * 0.2) + h + up,
                z + w * (2.0 * t.double() - 1.0),
            ];
            let name = if locked {
                "minecraft:pause_mob_growth"
            } else {
                "minecraft:reset_mob_growth"
            };
            t.particles(name, Grain::Plain, at, 1, [0.0; 3], 0.0);
        }
        t.mind.age_lock_timer = timer - 1;
    }
}

/// `refreshDimensions` of one that just grew up: it moves to where it has
/// room (`resize`).
pub fn grown(t: &mut Turn) {
    let Some(rules) = t.ctx.map(|c| c.rules) else {
        return;
    };
    let Some(facts) = rules.facts.entities.get(t.type_id) else {
        return;
    };
    let ty = living_mob::Type {
        id: t.type_id,
        facts,
    };
    let new = body::dimensions(rules, ty, &t.mob.body);
    let age = age(t.data());
    t.mob.body.data.set_age(-1);
    let old = body::dimensions(rules, ty, &t.mob.body);
    t.mob.body.data.set_age(age);
    [t.width, t.height, t.eye] = old;
    resize::refresh(t, new);
}

// `addParticle(HEART, ...)`: three gaussian speeds, then a random point.
fn hearts(t: &mut Turn) {
    t.gaussian();
    t.gaussian();
    t.gaussian();
    random_point(t);
}

// `getRandomX(1.0)`, `getRandomY()`, `getRandomZ(1.0)`.
pub(crate) fn random_point(t: &mut Turn) -> [f64; 3] {
    let ([x, y, z], [w, h]) = (t.pos(), [t.width, t.height]);
    let dx = w * (2.0 * t.double() - 1.0);
    let dy = h * t.double();
    let dz = w * (2.0 * t.double() - 1.0);
    [x + dx, y + dy, z + dz]
}

// ## The family

impl<S: Species> Hooks for Animal<S> {
    fn voice(&self, _type_id: u16, data: &FamilyData) -> f32 {
        if age(data) < 0 { 1.5 } else { 1.0 }
    }

    fn breed(&self, t: &mut Turn, breeding: Option<Tag>, partner: &Seen) {
        self.species.breed(self, t, breeding, partner);
    }

    fn test(&self, t: &mut Turn, tag: Tag) -> bool {
        self.species.test(self, t, tag)
    }

    fn set_target(&self, t: &mut Turn, target: Option<Ref>) -> bool {
        self.species.set_target(t, target)
    }

    fn perform(&self, t: &mut Turn, tag: Tag, target: &Seen, _power: f64) {
        self.species.perform(t, tag, target);
    }

    fn stable_destination(&self, t: &Turn, pos: [i32; 3]) -> Option<bool> {
        self.species.stable_destination(self, t, pos)
    }

    fn walk_value(&self, t: &mut Turn, pos: [i32; 3]) -> Option<f64> {
        self.species.walk_value(self, t, pos)
    }

    fn position(&self, t: &mut Turn, tag: Tag) -> Option<[f64; 3]> {
        self.species.position(self, t, tag)
    }

    fn ate(&self, t: &mut Turn) {
        self.species.ate(self, t);
    }

    fn block(&self, t: &mut Turn, tag: Tag, cell: [i32; 3], goal: &mut MoveToBlock) -> bool {
        self.species.block(self, t, tag, cell, goal)
    }

    fn brain(&self) -> Option<&dyn BrainFamily> {
        self.species.brain()
    }

    fn look_control(&self, t: &mut Turn) -> bool {
        self.species.look_control(self, t)
    }

    fn hit(&self, t: &mut Turn, target: &Seen) {
        self.species.hit(self, t, target);
    }

    fn navigates(&self, t: &Turn) -> bool {
        self.species.navigates(t)
    }

    fn can_attack(&self, eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        self.species.can_attack(eyes, target)
    }

    fn max_pitch(&self, t: &Turn) -> f64 {
        self.species.max_pitch(t)
    }

    fn max_yaw(&self, t: &Turn) -> f64 {
        self.species.max_yaw(t).unwrap_or(t.facts.max_head_y_rot)
    }

    fn holds_body(&self, t: &Turn) -> bool {
        self.species.holds_body(t)
    }

    fn ally(&self, level: &Level, eyes: &Eyes, target: Entity<'_, Extra>) -> bool {
        self.species.ally(level, eyes, &target.uuid())
    }

    fn alerts(&self, t: &Turn, other: &Seen, attacker: &Ref) -> bool {
        self.species.alerts(t, other, attacker)
    }

    fn water_cost(&self, t: &Turn) -> Option<f64> {
        self.species.water_cost(t)
    }

    fn can_mate(&self, t: &Turn, partner: &Seen) -> bool {
        self.species.can_mate(t, partner)
    }

    fn avenges(&self, t: &Turn, target: &Seen, owner: &Uuid) -> bool {
        self.species.avenges(t, target, owner)
    }
}

impl<S: Species> Family for Animal<S> {
    fn max_air(&self) -> i32 {
        self.species.max_air().unwrap_or(300)
    }

    fn own_air(&self) -> bool {
        self.species.max_air().is_some()
    }

    fn before_hurt(&self, body: &Body, hit: &Hit) -> Option<Body> {
        self.species.before_hurt(self, body, hit)
    }

    fn taken(&self, body: &Body, hit: &Hit) -> Option<Hit> {
        self.species.taken(body, hit)
    }

    fn landed(
        &self,
        rules: &Rules,
        body: &mut Body,
        uuid: &Uuid,
        hit: &Hit,
        events: &mut Vec<Event>,
    ) {
        self.species.landed(rules, body, uuid, hit, events);
    }

    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(self.data_fields()).unwrap_or_else(FamilyData::empty)
    }

    fn motion(&self) -> MobMotion {
        self.species.motion()
    }

    fn fall_damage(&self, amount: i64) -> i64 {
        self.species.fall_damage(amount)
    }

    fn hurt(&self, body: &mut Body, hit: &Hit, _events: &mut Vec<Event>) {
        body.data.set_in_love(0);
        self.species.hurt(body, hit);
    }

    fn fell(&self, rules: &Rules, body: &Body, distance: f64, events: &mut Vec<Event>) -> bool {
        self.species.fell(rules, body, distance, events)
    }

    fn bears_falls(&self) -> bool {
        self.species.bears_falls()
    }

    fn seats(&self, body: &Body, eye: f64) -> usize {
        self.species.seats(body, eye)
    }

    fn seat(&self, body: &Body, height: f64, place: Place) -> Option<[f64; 3]> {
        self.species.seat(body, height, place)
    }

    fn struck(&self, _rules: &Rules, body: &mut Body, _hit: &Hit) {
        self.species.struck(body);
    }

    fn dies(&self, body: &mut Body) {
        self.species.dies(body);
    }

    fn absorbs(&self, rules: &Rules, body: &Body, source: u16) -> bool {
        self.species.absorbs(rules, body, source)
    }

    fn absorbed(
        &self,
        rules: &Rules,
        body: &mut Body,
        uuid: &Uuid,
        at: [f64; 3],
        damage: f64,
        events: &mut Vec<Event>,
    ) {
        self.species.absorbed(rules, body, uuid, at, damage, events);
    }

    fn armor_hurt(
        &self,
        rules: &Rules,
        mob: &mut Mob,
        uuid: &Uuid,
        damage: f64,
        events: &mut Vec<Event>,
    ) {
        self.species.armor_hurt(rules, mob, uuid, damage, events);
    }

    fn armor_sound(&self) -> Option<SoundRef> {
        self.species.armor_sound()
    }

    fn lets_go(&self, body: &mut Body) -> Vec<Value> {
        self.species.lets_go(body)
    }

    fn credit(&self, body: &Body) -> Option<Uuid> {
        self.species.credit(body)
    }

    fn blossoms_poison(&self) -> bool {
        self.species.blossoms_poison()
    }

    fn strikes_with(&self) -> Option<u16> {
        self.species.strikes_with()
    }

    fn hit_taken(&self, mob: &mut NativeMob, events: &mut Vec<Event>) {
        self.species.hit_taken(mob, events);
    }

    fn actually_hurt(&self, data: &mut FamilyData) {
        data.set_in_love(0);
    }

    fn voice(&self, body: &Body) -> f32 {
        Hooks::voice(self, self.type_id, &body.data)
    }

    fn volume(&self, body: &Body, volume: f64) -> f64 {
        self.species.volume(body, volume)
    }

    fn ambient_wait(&self, body: &Body, interval: i32) -> i32 {
        self.species.ambient_wait(body, interval)
    }

    fn even_voice(&self) -> bool {
        self.species.even_voice()
    }

    fn breathes(&self, body: &Body) -> bool {
        self.species.breathes(body)
    }

    fn precise(&self, body: &Body) -> bool {
        self.species.precise(body)
    }

    fn boarded(&self, body: &mut Body, on: bool) {
        self.species.boarded(body, on);
    }

    fn loot_properties(&self, body: &Body) -> Vec<(String, String)> {
        self.species.properties(&body.data)
    }

    fn carried(&self, body: &mut Body) -> Vec<Value> {
        self.species.carried(body)
    }

    fn sound(&self, body: &Body, which: SoundKind) -> Option<SoundRef> {
        self.species.sound(self, body, which)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let data = &body.data;
        let mut out = vec![
            (
                Atom::from_static("ageable_baby"),
                Value::bool(age(data) < 0),
                Value::bool(false),
            ),
            (
                Atom::from_static("age_locked"),
                Value::bool(data.age_locked().unwrap_or(false)),
                Value::bool(false),
            ),
        ];
        out.extend(self.species.fields(self, data));
        out
    }

    fn experience(&self, body: &Body) -> Option<i32> {
        self.species.experience(body)
    }

    fn scale(&self, _body: &Body, scale: f32) -> f32 {
        self.species.sized(scale)
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        if let Some(own) = self.species.dimensions(body) {
            return Some(own);
        }
        let baby = age(&body.data) < 0;
        let scale = self.species.scale(body);
        if !baby && scale == 1.0 {
            return None;
        }
        let size = if baby {
            self.fact.baby
        } else {
            self.fact.adult
        };
        Some(size.map(|v| v * scale))
    }
}

impl<S: Species> Kind for Animal<S> {
    fn module(&self) -> &'static str {
        S::MODULE
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    fn goals(&self, facts: &MobFacts, _type_id: u16) -> Registered {
        self.species.goals(self, facts)
    }

    fn animal(&self) -> bool {
        true
    }

    fn leaps(&self, body: &Body) -> bool {
        self.species.leaps(body)
    }

    fn rooted(&self, body: &Body) -> bool {
        self.species.rooted(body)
    }

    fn thunder(&self, facts: &MobFacts, mob: &mut NativeMob, events: &mut Vec<Event>) -> bool {
        self.species.thunder(facts, mob, events)
    }

    fn leashable(&self) -> bool {
        true
    }

    /// `AgeableMob.isBaby`.
    fn young(&self, body: &Body) -> Option<bool> {
        Some(age(&body.data) < 0)
    }

    fn baby(&self, body: &Body) -> bool {
        self.species.turns() && age(&body.data) < 0
    }

    fn loots(&self) -> bool {
        self.species.loots()
    }

    fn wants(&self, t: &Turn, item: i32) -> bool {
        self.species.wants(t, item)
    }

    fn pick_up(&self, t: &mut Turn, item: &SensedItem) -> bool {
        self.species.pick_up(t, item)
    }

    fn leash_allowed(&self, body: &Body) -> bool {
        self.species.leash_allowed(body)
    }

    fn collider(&self, body: &Body, position: [f64; 3]) -> Option<[f64; 6]> {
        self.species.collider(body, position)
    }

    fn leash_reach(&self) -> (f64, f64) {
        self.species.leash_reach()
    }

    fn quad_lead(&self) -> bool {
        self.species.quad_lead()
    }

    fn quad_holder(&self) -> bool {
        self.species.quad_holder()
    }

    fn follows_lead(&self) -> bool {
        self.species.follows_lead()
    }

    fn navigation(&self, _type_id: u16) -> NavSpec {
        self.species.navigation()
    }

    fn kernel_motion(&self) -> KindMotion {
        self.species.kernel_motion()
    }

    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        self.species.finalize(self, t, reason);
    }

    fn turns_riders(&self) -> bool {
        self.species.turns_riders()
    }

    fn loaded(&self, rules: &Rules, body: &mut Body) {
        self.species.loaded(rules, body);
    }

    fn tick_start(&self, t: &mut Turn) {
        self.species.tick_start(self, t);
    }

    fn before_ai(&self, t: &mut Turn) {
        self.species.before_ai(self, t);
    }

    fn immobile(&self, body: &Body) -> bool {
        self.species.immobile(body)
    }

    fn uses_slot(&self, body: &Body, slot: Slot) -> bool {
        self.species.uses_slot(body, slot)
    }

    fn takes_dispensed(&self, body: &Body, slot: Slot) -> bool {
        self.species.takes_dispensed(body, slot)
    }

    fn shearable(&self, body: &Body) -> bool {
        self.species.shearable(body)
    }

    fn mount(&self, body: &Body) -> Option<Mount> {
        self.species.mount(body)
    }

    fn set_chest(&self, body: &mut Body, on: bool) -> bool {
        self.species.set_chest(body, on)
    }

    fn drivable(&self, body: &Body) -> bool {
        self.species.drivable(body)
    }

    fn boost(&self, mob: &mut NativeMob) -> bool {
        self.species.boost(mob)
    }

    fn equip_sound(&self, body: &Body, slot: Slot) -> Option<&'static str> {
        self.species.equip_sound(body, slot)
    }

    fn ridden(&self, t: &mut Turn, yaw: f64, pitch: f64) {
        self.species.ridden(t, yaw, pitch);
    }

    fn slowed(&self, t: &mut Turn) {
        self.species.slowed(t);
    }

    fn jumps(&self, i: &mut Interaction) -> Option<Vec<InteractEvent>> {
        self.species.jumps(i)
    }

    fn sensed_own(&self) -> bool {
        self.species.sensed_own()
    }

    fn own_sensed(
        &self,
        facts: &MobFacts,
        mob: &NativeMob,
    ) -> Option<Box<dyn crate::mobs::ai::Opaque>> {
        self.species.own_sensed(facts, mob)
    }

    fn own_change(&self, own: &mut Own, change: &dyn crate::mobs::ai::Opaque) {
        self.species.own_change(own, change);
    }

    fn climbs(&self, body: &Body) -> Option<bool> {
        self.species.climbs(body)
    }

    fn leash_speed(&self) -> f64 {
        self.species.leash_speed()
    }

    fn pulled(&self, t: &mut Turn) {
        self.species.pulled(t);
    }

    fn swim(&self, t: &mut Turn, volume: f64) -> Option<(&'static str, f64)> {
        self.species.swim(t, volume)
    }

    fn custom_step(&self, t: &mut Turn) {
        self.ai_step(t);
    }

    fn move_control(&self, t: &mut Turn) {
        self.species.move_control(self, t);
    }

    fn after_ai(&self, t: &mut Turn) {
        self.species.after_ai(self, t);
    }

    fn after_tick(&self, t: &mut Turn) {
        self.species.after_tick(self, t);
    }

    fn step_sound(&self, t: &mut Turn, on: ([i32; 3], u16)) {
        self.species.step_sound(self, t, on);
    }

    fn flown(&self, t: &mut Turn, moved: (f64, bool)) {
        self.species.flown(self, t, moved);
    }

    fn swim_sound(&self) -> Option<&'static str> {
        self.species.swim_sound()
    }

    fn swim_volume(&self) -> f64 {
        self.species.swim_volume()
    }

    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        match self.species.ambient_sound(self, t) {
            Some(sound) => sound,
            None => {
                let name = t.facts.ambient_sound.as_deref()?;
                t.level.facts.sounds.id(name)
            }
        }
    }

    fn data_change(&self, data: &mut FamilyData, change: &dyn crate::mobs::ai::Opaque) {
        self.species.data_change(data, change);
    }

    fn interact(&self, i: &mut Interaction) -> Outcome {
        if !living_mob::alive(&i.mob.body.mob) {
            return Outcome::Pass;
        }
        if let Some(outcome) = self.species.own_interact(self, i) {
            return outcome;
        }
        match self.species.interact(self, i) {
            Outcome::Pass => {}
            other => return other,
        }
        if !self.species.shares(i) {
            return self.species.use_item(self, i);
        }
        let shared = self.shared_interact(i);
        if shared != Outcome::Pass {
            self.species.handled(i);
            return shared;
        }
        self.species.use_item(self, i)
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        self.data_fields()
    }

    fn air(&self, supply: i32, wet: bool) -> Option<(i32, f64)> {
        self.species.air(supply, wet)
    }

    fn wet(&self, t: &Turn) -> bool {
        self.species.wet(self, t).unwrap_or_else(|| t.in_water())
    }

    fn hidden(&self, body: &Body) -> bool {
        self.species.hidden(body)
    }

    fn after_conversion(&self, _facts: &MobFacts, body: &mut Body, _from: u16, _special: f64) {
        self.species.converted(body);
    }

    fn egg_baby(&self, t: &mut Turn) -> Option<Body> {
        if !self.species.young() {
            return None;
        }
        if let Some(body) = self.species.child(self, t, None) {
            return Some(body);
        }
        let mut body = crate::mobs::kinds::fresh_like(t)?;
        let made = self.child_data(t, None);
        for (key, value) in &made {
            body.data.set(key.as_str(), value.clone());
        }
        self.raise(t, &mut body, &made);
        body.mob.persistent = self.species.keeps_babies();
        Some(body)
    }
}

// ## Interactions

impl<S: Species> Animal<S> {
    /// `Animal.mobInteract`, then `AgeableMob`'s.
    pub fn shared_interact(&self, i: &mut Interaction) -> Outcome {
        match self.feed(i) {
            Outcome::Pass => self.dandelion(i),
            other => other,
        }
    }

    /// `Animal.mobInteract`: food makes an adult fall in love (one past
    /// breeding or in love ignores it) or ages a baby on.
    fn feed(&self, i: &mut Interaction) -> Outcome {
        let Some(id) = i.request.item_id() else {
            return Outcome::Pass;
        };
        if !i.rules.facts.animal.food(self.type_id, Some(id)) {
            return Outcome::Pass;
        }
        let data = &i.mob.body.data;
        if age(data) == 0 && can_fall_in_love(data) && self.species.can_fall_in_love(&i.mob.body) {
            let player = i.request.player;
            let mut events = feed_love(i.mob, player);
            events.extend(self.eating_sound(i));
            Outcome::Done(Done {
                hand: Some(self.fed(i.rules.facts, id, i.request.infinite)),
                swing: true,
                events,
                ..Done::default()
            })
        } else if can_age_up(data) && self.species.grows() {
            feed_baby(i.mob);
            let events = self.eating_sound(i);
            Outcome::Done(Done {
                hand: Some(self.fed(i.rules.facts, id, i.request.infinite)),
                events,
                ..Done::default()
            })
        } else {
            Outcome::Pass
        }
    }

    // `usePlayerItem`: an axolotl's or a nautilus's bucket of fish leaves a water bucket,
    // a wolf's stew its bowl; other food is used up. An endless stack keeps
    // everything.
    fn fed(&self, facts: &MobFacts, id: i32, infinite: bool) -> Hand {
        let left = match self.water_bucket {
            Some(water) if self.fish_buckets.contains(&id) => Some((water, 1)),
            _ => facts.food.get(&id).and_then(|f| f.remainder),
        };
        match left {
            Some((item, n)) if !infinite => {
                Hand::Fill(crate::mobs::living::items::new_stack(item, n, None))
            }
            _ => Hand::Use(1),
        }
    }

    // `playEatingSound`: a pig's, a cat's (its sound variant's).
    pub fn eating_sound(&self, i: &mut Interaction) -> Vec<InteractEvent> {
        if let Some(sounds) = self.species.eat_sounds(i) {
            return sounds;
        }
        let sound = match self.species.eat_sound(&i.mob.body.data) {
            None => return Vec::new(),
            Some(Eating::Plain(sound)) => {
                return vec![InteractEvent::Sound {
                    sound,
                    source: "neutral",
                    volume: 1.0,
                    pitch: 1.0,
                }];
            }
            Some(Eating::Voice(sound)) => sound,
        };
        let base = if age(&i.mob.body.data) < 0 { 1.5 } else { 1.0 };
        let pitch = i.random().voice_pitch(base) as f64;
        let volume = i.rules.facts.ai.mob(self.type_id).map_or(1.0, |a| a.volume);
        vec![InteractEvent::Sound {
            sound,
            source: "neutral",
            volume,
            pitch,
        }]
    }

    fn dandelion(&self, i: &mut Interaction) -> Outcome {
        let newborn = self.species.baby_age();
        dandelion(i, self.golden_dandelion, self.age_lockable, newborn)
    }
}

/// `AgeableMob.mobInteract`: a golden dandelion locks a baby's age (or
/// unlocks it), back to a `newborn`'s, unless its type cannot be locked or
/// it was just used.
pub fn dandelion(
    i: &mut Interaction,
    golden_dandelion: Option<i32>,
    lockable: bool,
    newborn: i64,
) -> Outcome {
    if i.request.item_id().is_none() || i.request.item_id() != golden_dandelion {
        return Outcome::Pass;
    }
    let timer = mind_timer(i.mob, false).unwrap_or(0);
    if !(age(&i.mob.body.data) < 0 && timer == 0 && lockable) {
        return Outcome::Pass;
    }
    lock_age(i, newborn)
}

/// `AgeableMob.setAgeLocked` by a golden dandelion: its age locked (it stays
/// for good) or unlocked, back at `newborn`.
pub(crate) fn lock_age(i: &mut Interaction, newborn: i64) -> Outcome {
    let locked = !i.mob.body.data.age_locked().unwrap_or(false);
    i.mob.body.data.set_age_locked(locked);
    i.mob.body.data.set_age(newborn);
    if locked {
        i.mob.body.mob.persistent = true;
    }
    put_mind_timer(i.mob, false, 40);
    let name = if locked {
        "minecraft:item.golden_dandelion.use"
    } else {
        "minecraft:item.golden_dandelion.unuse"
    };
    let heard = InteractEvent::SoundBlock {
        sound: i.sound(name),
        source: "player",
        volume: 1.0,
        pitch: 1.0,
    };
    Outcome::Done(Done {
        hand: Some(Hand::Use(1)),
        events: Vec::from_iter((!i.mob.body.silent()).then_some(heard)),
        ..Done::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn data(age: i64) -> FamilyData {
        FamilyData::new(vec![
            (Atom::new("age"), Value::Int(age)),
            (Atom::new("forced_age"), Value::Int(0)),
            (Atom::new("age_locked"), Value::bool(false)),
            (Atom::new("in_love"), Value::Int(0)),
            (Atom::new("love_cause"), NIL),
        ])
        .unwrap()
    }

    #[test]
    fn feeding_ages_a_baby_by_a_tenth() {
        let mut d = data(-24_000);
        let timer = age_up(&mut d, speed_up_seconds(24_000), true, 0);
        assert_eq!(age(&d), -21_600);
        assert_eq!(d.forced_age(), Some(2_400));
        assert_eq!(timer, 40);
        let mut d = data(-100);
        assert_eq!(age_up(&mut d, 10, true, 3), 3);
        // A baby forced to adulthood takes its forced age as its age.
        assert_eq!((age(&d), d.forced_age()), (100, Some(100)));
    }

    #[test]
    fn breeding_resets_love() {
        let mut d = data(0);
        set_in_love(&mut d, None);
        assert_eq!(d.in_love(), Some(600));
        assert!(!can_fall_in_love(&d));
        bred(&mut d);
        assert_eq!((d.age(), d.in_love()), (Some(6000), Some(0)));
    }
}
