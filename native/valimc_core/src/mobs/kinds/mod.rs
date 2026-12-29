//! Mob families (VMC-081d), ported from `Valimc.AI.Kind` and
//! `Valimc.AI.Mobs`: one `Kind` per family module, giving its types' goals
//! and targets (`registerGoals`, checked against vanilla's in the AI facts
//! as `Mobs.__after_compile__` checks them), navigation, motion, its own
//! data, the parts of vanilla's tick its classes override, its sounds and
//! hurts (`combat::Family`), what its goals ask of it (`ai::Hooks`) and the
//! outside actions on it (`interact`). Every hook defaults to what the
//! Elixir does for a family without it (vanilla's `PathfinderMob`).
//!
//! A `Registry` maps entity type ids to the ported families; a type without
//! one is a plain mob (no AI of its own). The registry is also
//! the living rules' `combat::Families`.
//!
//! Hooks run on the mob as its AI sees it (`Turn`): what the Elixir hook
//! returns in a changed `Self` is a change of the turn here, and its draws
//! are the turn's.

use crate::mobs::ai::Opaque;
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::mind::Own;
use crate::mobs::ai::navigation::NavKind;
use crate::mobs::ai::turn::Turn;
use crate::mobs::combat::{DefaultFamily, Families, Family, Rules};
use crate::mobs::facts::MobFacts;
use crate::mobs::facts::ai::GoalFact;
use crate::mobs::model::{Body, FamilyData, Mind, MindState, Mob, NativeMob, TravelKind};
use crate::mobs::sensing::SensedItem;
use crate::mobs::term::{Atom, Value};
use crate::physics::mob::Ticked;

pub mod gear;
pub mod interact;
pub mod leads;

pub use interact::{Hand as HandUse, Interaction, Outcome, Request};

/// One goal a family registers (`{priority, "VanillaGoal", module, flags,
/// state}`).
pub struct Registration {
    pub priority: i32,
    /// Vanilla's goal class, as the AI facts name it.
    pub name: &'static str,
    /// `goal::MOVE | LOOK | JUMP | TARGET`.
    pub flags: u8,
    pub goal: Box<dyn Goal>,
}

impl Registration {
    pub fn new(priority: i32, name: &'static str, flags: u8, goal: impl Goal) -> Registration {
        Registration {
            priority,
            name,
            flags,
            goal: Box::new(goal),
        }
    }
}

/// A type's goals and targets in registration order.
#[derive(Default)]
pub struct Registered {
    pub goals: Vec<Registration>,
    pub targets: Vec<Registration>,
}

/// `createNavigation`: its kind and abilities (`Navigation.new/2`'s).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NavSpec {
    pub kind: NavKind,
    /// A swimmer's `allowBreaching`.
    pub breaching: bool,
    /// `WallClimberNavigation`.
    pub climber: bool,
    /// `FrogPathNavigation` (of an amphibious one).
    pub frog: bool,
    pub can_open_doors: bool,
    /// `setCanFloat` from the start (a villager's).
    pub can_float: bool,
    /// `setCanWalkOverFences` (a camel's).
    pub can_walk_over_fences: bool,
    /// `setRequiredPathLength` (a villager's 48 blocks); None: 16.
    pub required_length: Option<i32>,
    /// Its paths cost their way sideways alone (a warden's).
    pub flat: bool,
    /// Whether fluids are in the way of a flier's straight line (not a
    /// ghastling's).
    pub dry: bool,
}

impl Default for NavSpec {
    /// `{:ground, []}`.
    fn default() -> NavSpec {
        NavSpec {
            kind: NavKind::Ground,
            breaching: false,
            climber: false,
            frog: false,
            can_open_doors: false,
            can_float: false,
            can_walk_over_fences: false,
            required_length: None,
            flat: false,
            dry: true,
        }
    }
}

/// What its movement makes (`MovementEmission`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Emission {
    All,
    Events,
    Sounds,
    None,
}

/// How the kernel moves it (`motion/0`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct KindMotion {
    pub fixed: bool,
    pub pushable: bool,
    pub pushes: bool,
    /// It pushes players too (`Parrot.doPush` spares them).
    pub pushes_players: bool,
    pub fluid_pushed: bool,
    /// `{kind, sink}`.
    pub travel: (TravelKind, bool),
    pub emission: Emission,
    pub step_gap: Option<f64>,
    pub lava_walker: bool,
    /// It moves through blocks during its tick (`noPhysics`, a vex's).
    pub no_physics: bool,
    /// `getWaterSlowDown` (a polar bear's 0.98).
    pub slow_down: f64,
    /// Berry bushes neither slow nor hurt it (a fox, a bee).
    pub unpricked: bool,
    /// Powder snow does not hold it back (a frostbite).
    pub snowproof: bool,
    /// A fluid is shallow to it up to its eyes (a breeze).
    pub wades: bool,
    /// It is pushed while it carries someone (`isPushable`; not a horse).
    pub pushable_ridden: bool,
    /// Nothing it is in slows it (`makeStuckInBlock`: a wither).
    pub unstuck: bool,
    /// What a jump in a liquid adds upward, where that is its own
    /// (`jumpInLiquid`: a bee's little).
    pub liquid_jump: Option<f64>,
    /// An adult that carries someone is solid to its own kind (a happy
    /// ghast).
    pub herd: bool,
}

impl Default for KindMotion {
    /// `MobMotion`'s `@default_kind`.
    fn default() -> KindMotion {
        KindMotion {
            fixed: false,
            pushable: true,
            pushes: true,
            pushes_players: true,
            fluid_pushed: true,
            travel: (TravelKind::Ground, false),
            emission: Emission::All,
            step_gap: None,
            lava_walker: false,
            no_physics: false,
            slow_down: 0.8,
            unpricked: false,
            snowproof: false,
            wades: false,
            pushable_ridden: true,
            unstuck: false,
            liquid_jump: None,
            herd: false,
        }
    }
}

impl KindMotion {
    /// `MobMotion.sounds?/1`: its movement makes sounds.
    pub fn sounds(&self) -> bool {
        matches!(self.emission, Emission::All | Emission::Sounds)
    }
}

/// A family: its types' AI, tick, data, hurts and interactions.
pub trait Kind: Hooks + Family {
    /// The Elixir module it ports.
    fn module(&self) -> &'static str;

    /// `types/0`: its entity types.
    fn types(&self) -> &[&'static str];

    /// Its body turns with a mob it steers (`AbstractSkeleton.rideTick`,
    /// `Drowned.rideTick`).
    fn turns_with_mount(&self) -> bool {
        false
    }

    /// The bodies of those that ride it turn with its own
    /// (`Chicken.positionRider`).
    fn turns_riders(&self) -> bool {
        false
    }

    /// `goals/1` of a type (`registerGoals`).
    fn goals(&self, facts: &MobFacts, type_id: u16) -> Registered;

    /// `navigation/0`.
    fn navigation(&self, _type_id: u16) -> NavSpec {
        NavSpec::default()
    }

    /// Whether it is moved out of what it grows into
    /// (`Entity.refreshDimensions`): cubes and armour stands put themselves
    /// back.
    fn makes_room(&self) -> bool {
        true
    }

    /// It was moved so from a position.
    fn moved(&self, _t: &mut Turn, _from: [f64; 3]) {}

    /// `motion/0`.
    fn kernel_motion(&self) -> KindMotion {
        KindMotion::default()
    }

    /// `Animal.animal?/1`: an ageable animal (its love and age sensed, its
    /// data read by its partner).
    fn animal(&self) -> bool {
        false
    }

    /// Whether others sense its own fields (`AI.sensed/1`'s `own`: a fish's
    /// school).
    fn sensed_own(&self) -> bool {
        false
    }

    /// The own fields others sense of `mob`: by default what its mind keeps.
    fn own_sensed(&self, _facts: &MobFacts, mob: &NativeMob) -> Option<Box<dyn Opaque>> {
        let state = mob.body.mob.ai.as_ref()?.state.as_ref()?;
        state.own.family.clone()
    }

    /// Whether others sense its family data (an animal's; a vex's owner,
    /// which its evoker's allies read).
    fn sensed_data(&self) -> bool {
        self.animal() || self.raider()
    }

    /// `finalize/2`: its `finalizeSpawn` for `reason`; by default `Mob`'s
    /// own (`Spawn.mob/2`).
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        crate::mobs::ai::spawn::mob(t, reason);
    }

    // ## The tick

    /// `tick_start/1`: its `tick()` before `super.tick()`.
    fn tick_start(&self, _t: &mut Turn) {}

    /// `before_ai/1`: its `aiStep()` before `super.aiStep()`.
    fn before_ai(&self, _t: &mut Turn) {}

    /// `custom_step/1`: `customServerAiStep`, after navigation.
    fn custom_step(&self, _t: &mut Turn) {}

    /// `move_control/1`: its own move control, before the look control.
    fn move_control(&self, _t: &mut Turn) {}

    /// `after_ai/1`: its `aiStep()` after `super.aiStep()`, after the move.
    fn after_ai(&self, _t: &mut Turn) {}

    /// `after_tick/1`: its `tick()` after `super.tick()`.
    fn after_tick(&self, _t: &mut Turn) {}

    /// `ambient_sound/1`: the sound its timer plays (an id), which may draw;
    /// by default its type's.
    fn ambient_sound(&self, t: &mut Turn) -> Option<i32> {
        let name = t.facts.ambient_sound.as_deref()?;
        t.level.facts.sounds.id(name)
    }

    /// `step_sound/1`: its own step sound (a turtle's).
    fn step_sound(&self, t: &mut Turn, on: ([i32; 3], u16)) {
        t.step(on);
    }

    /// How far its move went and whether it ended over air
    /// (`processFlappingMovement`: a parrot's wings).
    fn flown(&self, _t: &mut Turn, _moved: (f64, bool)) {}

    /// `breath/1`: its own air in its base tick (`{air, drowning damage}`).
    fn breath(&self, _t: &mut Turn) -> Option<(i32, f64)> {
        None
    }

    /// `air/2`: a water animal's air from its supply and wetness.
    fn air(&self, _supply: i32, _wet: bool) -> Option<(i32, f64)> {
        None
    }

    /// `wet?/1`: wet for `air/2` (an axolotl in rain); by default in water.
    fn wet(&self, t: &Turn) -> bool {
        t.in_water()
    }

    /// Whether its hooks place one without AI too (`still`): a resting bat
    /// hangs from the top of its block.
    fn hangs(&self) -> bool {
        false
    }

    /// `dying?/0`: a dying mob still runs its own tick hooks.
    fn dying(&self) -> bool {
        false
    }

    /// `splash_sound/0`, `swim_sound/0` (None: the generic or hostile one)
    /// and `swim_volume/0`.
    fn splash_sound(&self) -> Option<&'static str> {
        None
    }

    fn swim_sound(&self) -> Option<&'static str> {
        None
    }

    fn swim_volume(&self) -> f64 {
        1.0
    }

    /// `playSwimSound(volume)`: its own sound and volume.
    fn swim(&self, _t: &mut Turn, _volume: f64) -> Option<(&'static str, f64)> {
        None
    }

    /// `followLeashSpeed` and its part of `onElasticLeashPull`.
    fn leash_speed(&self) -> f64 {
        1.0
    }

    fn pulled(&self, _t: &mut Turn) {}

    /// `falls?/0`: false never lands (a bat).
    fn falls(&self) -> bool {
        true
    }

    /// Whether a jump from (nearly) a stand pushes it on now (a sniffer that
    /// walks).
    fn leaps(&self, _body: &Body) -> bool {
        false
    }

    /// Whether it goes nowhere of its own while it stands (a camel that
    /// sits down or stands up).
    fn rooted(&self, _body: &Body) -> bool {
        false
    }

    /// `climbs?/1`: it climbs what it bumped into (None: no wall climb).
    fn climbs(&self, _body: &Body) -> Option<bool> {
        None
    }

    /// `jump/1`: a cube's `{bonus, lava}`: what its jump from the ground
    /// adds, and its jump power in lava (a magma cube's).
    fn jump(&self, _body: &Body) -> Option<(f64, Option<f64>)> {
        None
    }

    /// What a sulfur cube of `height` overrides of a mob's motion.
    fn ball(&self, _mob: &NativeMob, _height: f64) -> Option<crate::physics::mob::Ball> {
        None
    }

    /// What touching it deals each tick (a sulfur cube's hot block).
    fn contacts(&self, _mob: &NativeMob) -> &[crate::mobs::facts::ai::CubeContact] {
        &[]
    }

    /// `collider/2`: a solid entity box (a shulker's).
    fn collider(&self, _body: &Body, _position: [f64; 3]) -> Option<[f64; 6]> {
        None
    }

    /// `after_move/3`: its part after the kernel moved it, with the effects
    /// it makes (a zombie drowning).
    fn after_move(&self, _mob: &mut NativeMob, _ticked: &Ticked) -> Vec<Effect> {
        Vec::new()
    }

    /// `leashable?/0`.
    fn leashable(&self) -> bool {
        false
    }

    /// Whether it walks after its holder on a slack lead
    /// (`closeRangeLeashBehaviour`).
    fn follows_lead(&self) -> bool {
        true
    }

    /// How far its lead goes before it pulls and before it breaks.
    fn leash_reach(&self) -> (f64, f64) {
        crate::mobs::ai::leash::REACH
    }

    /// `supportQuadLeash`: what hangs on four leads under a ghast.
    fn quad_lead(&self) -> bool {
        false
    }

    /// `supportQuadLeashAsHolder`: what holds such a one by four.
    fn quad_holder(&self) -> bool {
        false
    }

    /// `canBeLeashed` of a leashable mob (an angry wolf cannot be).
    fn leash_allowed(&self, _body: &Body) -> bool {
        true
    }

    /// Whether a mob that does not think (`NoAI`) still runs its family's
    /// `aiStep` and `tick` after the move (`still/4`: an animal ageing, a
    /// pufferfish's contact, a shulker's lid, an endermite's lifetime).
    fn still(&self) -> bool {
        self.animal()
    }

    /// `consume_sound/2` (`OverrideConsumeSound`): its own sound drinking
    /// item `item` (`ai::consume`); None: the item's.
    fn consume_sound(&self, _item: i32) -> Option<i32> {
        None
    }

    /// Whether `addEffect` may give it status effect `effect` at all (the
    /// dragon's refuses every one); type immunities are the generated
    /// `canBeAffected` (`living::mob::affected`).
    fn affected(&self, _effect: i32) -> bool {
        true
    }

    /// `young?/1`: a baby by its own data (sensed `baby`); None: its `baby`
    /// flag.
    fn young(&self, _body: &Body) -> Option<bool> {
        None
    }

    /// `hidden?/1`: hidden from enemies.
    fn hidden(&self, _body: &Body) -> bool {
        false
    }

    /// Seen by no one (not `canBeSeenByAnyone`).
    fn unseen(&self, _body: &Body) -> bool {
        false
    }

    // ## Conversions

    /// `baby?/1`: a baby by its family's own flag, which a conversion keeps.
    fn baby(&self, _body: &Body) -> bool {
        false
    }

    /// `set_baby/2` (`setBaby`): its flag and what comes with it.
    fn set_baby(&self, _mob: &mut Mob, _data: &mut FamilyData, _baby: bool) {}

    /// What its own `readAdditionalSaveData` settles once all of it is read.
    fn loaded(&self, _rules: &Rules, _body: &mut Body) {}

    /// The baby its type's spawn egg makes of it (VMC-043f,
    /// `Mob.spawnOffspringFromSpawnEgg`): `getBreedOffspring` with itself or
    /// a fresh one of its type, made a baby. None: its type has no babies.
    fn egg_baby(&self, t: &mut Turn) -> Option<Body> {
        let mut body = fresh_like(t)?;
        if body.data.baby().is_some() {
            self.set_baby(&mut body.mob, &mut body.data, true);
        } else if body.data.forced_age().is_some() {
            body.data.set_age(-24_000);
        } else {
            return None;
        }
        Some(body)
    }

    /// `thunderHit`'s own change (VMC-039d); true for a kind that is not
    /// hurt by it.
    fn thunder(
        &self,
        _facts: &MobFacts,
        _mob: &mut NativeMob,
        _events: &mut Vec<crate::mobs::combat::Event>,
    ) -> bool {
        false
    }

    /// `after_conversion/3`: its step after a mob of type `from` converted
    /// into it, at the local difficulty's `special` multiplier (a zombie's
    /// attributes, from the new mob's own random).
    fn after_conversion(&self, _facts: &MobFacts, _body: &mut Body, _from: u16, _special: f64) {}

    /// `split/2`: the mobs a dead one becomes as it is removed, `(body,
    /// position)` (a cube's halves), from its own random.
    fn split(&self, _rules: &Rules, _body: &Body, _position: [f64; 3]) -> Vec<(Body, [f64; 3])> {
        Vec::new()
    }

    /// `setSize(size, true)` on a fresh body of it (a cube's: Oozing's
    /// slimes); a family without sizes keeps its own.
    fn resize(&self, _rules: &Rules, _body: &mut Body, _size: i64) {}

    // ## Gear

    /// Its constructor lets it pick things up (`setCanPickUpLoot`),
    /// whatever its flag.
    fn loots(&self) -> bool {
        false
    }

    /// `wants?/2`: whether it picks item `item` up (`wantsToPickUp`).
    fn wants(&self, t: &Turn, item: i32) -> bool {
        self.can_hold(t, item)
    }

    /// `can_hold?/2` (`canHoldItem`).
    fn can_hold(&self, _t: &Turn, _item: i32) -> bool {
        true
    }

    /// `preferred_weapons/1`: item ids.
    fn preferred_weapons(&self, _body: &Body) -> Option<&[i32]> {
        None
    }

    /// Its own say of `canReplaceCurrentItem` before the usual: whether
    /// `new` takes `current`'s place.
    fn replaces(&self, _body: &Body, _new: &Value, _current: &Value) -> Option<bool> {
        None
    }

    /// `pick_up/2`: its own `pickUpItem`; false: the usual. A raider's
    /// takes the ominous banner as its wave's captain (VMC-044e3).
    fn pick_up(&self, t: &mut Turn, item: &SensedItem) -> bool {
        self.raider() && crate::mobs::illagers::raider::pick_up(t, item)
    }

    // ## Others' changes

    /// A family's change of another's own state (`{:own, uuid, change}`).
    fn own_change(&self, _own: &mut Own, _change: &dyn Opaque) {}

    /// The same change to another's family data (a raider's patrol target
    /// from its leader), whether or not it has a live mind.
    fn data_change(&self, _data: &mut FamilyData, _change: &dyn Opaque) {}

    /// A raider (`Raider.updateNoActionTime`): idle time grows by two each
    /// tick whatever the light.
    fn raider(&self) -> bool {
        false
    }

    /// A family's change of another's mind (`{:remote, uuid, change}`).
    fn remote_change(&self, _mind: &mut MindState, _change: &dyn Opaque) {}

    /// Whether this one stays where it is now (`noPhysics`: an armour stand
    /// without gravity or a marker); types that never move say so in
    /// `kernel_motion`.
    fn fixed(&self, _body: &Body) -> bool {
        false
    }

    /// `canEquipWithDispenser` of an entity that is no mob (an armour
    /// stand's slots); None: a mob's, which must pick up loot.
    fn dressed(&self, _body: &Body, _slot: crate::mobs::model::Slot) -> Option<bool> {
        None
    }

    /// `canUseSlot`: whether it has a use for `slot` as it is.
    fn uses_slot(&self, _body: &Body, _slot: crate::mobs::model::Slot) -> bool {
        true
    }

    /// `canDispenserEquipIntoSlot` of one that picks nothing up (a tame
    /// horse's saddle).
    fn takes_dispensed(&self, _body: &Body, _slot: crate::mobs::model::Slot) -> bool {
        false
    }

    /// `canShearEquipment`.
    fn shearable(&self, body: &Body) -> bool {
        !body.mob.riding.is_vehicle()
    }

    /// Its menu of gear and chest, where it has one (`AbstractHorse`).
    fn mount(&self, _body: &Body) -> Option<gear::Mount> {
        None
    }

    /// It gets its chest or loses it with what is in it
    /// (`AbstractChestedHorse.setChest`). False: it takes none.
    fn set_chest(&self, _body: &mut Body, _on: bool) -> bool {
        false
    }

    /// `isImmobile` beyond dying (a ravager attacking, stunned or roaring):
    /// it takes no AI step and no move input (VMC-044d5).
    fn immobile(&self, _body: &Body) -> bool {
        false
    }

    /// Whether a player on it as its first passenger drives it
    /// (`getControllingPassenger`; VMC-046c2: a saddled horse; VMC-046d1: a
    /// saddled pig whose rider holds a carrot on a stick).
    fn drivable(&self, _body: &Body) -> bool {
        false
    }

    /// `ItemSteerable.boost`: its driver spurs it on. False: it is going
    /// already.
    fn boost(&self, _mob: &mut NativeMob) -> bool {
        false
    }

    /// `getEquipSound` of its own for what goes in `slot`; None: the item's.
    fn equip_sound(&self, _body: &Body, _slot: crate::mobs::model::Slot) -> Option<&'static str> {
        None
    }

    /// `tickRidden` with its driver looking along `yaw` and `pitch`.
    fn ridden(&self, _t: &mut Turn, _yaw: f64, _pitch: f64) {}

    /// `tickRidden` with a player driving it who does not go forward.
    fn slowed(&self, _t: &mut Turn) {}

    /// `PlayerRideableJumping.handleStartJump`: its driver's client made it
    /// jump. False: it does not.
    fn jumps(&self, _i: &mut interact::Interaction) -> Option<Vec<interact::InteractEvent>> {
        None
    }

    /// `blockedByItem` beyond `LivingEntity`'s (whose knockback the player's
    /// owner applies itself): a shield blocked its hit struck from `from`,
    /// on a defender at `defender`; the push the defender takes, with the
    /// events it made (VMC-044d5: a ravager's stun). None: nothing.
    fn blocked_by_item(
        &self,
        _facts: &MobFacts,
        _mob: &mut NativeMob,
        _from: [f64; 3],
        _defender: [f64; 3],
        _events: &mut Vec<crate::mobs::combat::Event>,
    ) -> Option<[f64; 3]> {
        None
    }

    // ## Outside actions

    /// A player's use of an item on it (`mobInteract`): see
    /// `interact::Interaction`.
    fn interact(&self, _i: &mut Interaction) -> Outcome {
        Outcome::Pass
    }

    /// Its own data a record of a fresh body of type `type_id` holds, as
    /// `(key, value)` (the family's `data/1`, without draws).
    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        Vec::new()
    }
}

/// A fresh body of the turn's own type (`EntityType.create`); None outside
/// a level's turn.
pub fn fresh_like(t: &Turn) -> Option<Body> {
    let rules = t.ctx?.rules;
    let ty = rules.of(&t.mob.body.entity_type)?;
    Some(crate::mobs::living::body::fresh(rules, ty))
}

/// The ported families by entity type id.
pub struct Registry {
    kinds: Vec<Box<dyn Kind>>,
    /// By type id.
    by_type: Vec<Option<u8>>,
}

impl std::fmt::Debug for Registry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Registry")
            .field("types", &self.types().count())
            .finish()
    }
}

/// A goal vanilla gives a mob only while it is in a state (a skeleton
/// horse's as a trap), which the facts of a fresh one lack; ours is always
/// there and idle.
const PASSING: &str = "SkeletonTrapGoal";

/// `{priority, name, flags}` of registered goals (`Mobs.differing/0`).
fn shape(list: &[Registration]) -> Vec<(i32, &str, u8)> {
    list.iter()
        .filter(|r| r.name != PASSING)
        .map(|r| (r.priority, r.name, r.flags))
        .collect()
}

fn facts_shape(list: &[GoalFact]) -> Vec<(i32, &str, u8)> {
    list.iter()
        .map(|g| (g.priority, g.name.as_str(), g.flags))
        .collect()
}

impl Registry {
    /// Every ported family (`Valimc.AI.Mobs`' `@families` that moved).
    pub fn new(facts: &MobFacts) -> Result<Registry, String> {
        let mut kinds = crate::mobs::animals::kinds(facts)?;
        kinds.extend(crate::mobs::monsters::kinds(facts)?);
        kinds.extend(crate::mobs::illagers::kinds(facts)?);
        kinds.extend(crate::mobs::water::kinds(facts)?);
        kinds.extend(crate::mobs::village::kinds(facts)?);
        kinds.extend(crate::mobs::golems::kinds(facts)?);
        kinds.extend(crate::mobs::brains::kinds(facts)?);
        kinds.extend(crate::mobs::ambient::kinds(facts)?);
        kinds.extend(crate::mobs::boss::kinds(facts)?);
        Registry::of(facts, kinds)
    }

    /// A registry of `kinds`, each type's goals checked against vanilla's
    /// (the AI facts' `goals` and `targets` of each type that has them).
    pub fn of(facts: &MobFacts, kinds: Vec<Box<dyn Kind>>) -> Result<Registry, String> {
        let mut by_type = vec![None; facts.entities.types().count()];
        for (i, kind) in kinds.iter().enumerate() {
            for name in kind.types() {
                let id = facts
                    .entities
                    .id(name)
                    .ok_or_else(|| format!("{}: unknown type {name}", kind.module()))?;
                let i = u8::try_from(i).map_err(|_| "too many families")?;
                if by_type[usize::from(id)].replace(i).is_some() {
                    return Err(format!("{name} has two families"));
                }
                if let Some(ai) = facts.ai.mob(id) {
                    let registered = kind.goals(facts, id);
                    if shape(&registered.goals) != facts_shape(&ai.goals)
                        || shape(&registered.targets) != facts_shape(&ai.targets)
                    {
                        return Err(format!(
                            "goals differ from vanilla's (MobAiOracle facts) for {name}"
                        ));
                    }
                }
            }
        }
        Ok(Registry { kinds, by_type })
    }

    /// The family of type `type_id`; None: a plain mob's type.
    pub fn kind(&self, type_id: u16) -> Option<&dyn Kind> {
        let i = (*self.by_type.get(usize::from(type_id))?)?;
        Some(&*self.kinds[usize::from(i)])
    }

    /// Whether type `type_id` is native.
    pub fn native(&self, type_id: u16) -> bool {
        self.kind(type_id).is_some()
    }

    /// The native types.
    pub fn types(&self) -> impl Iterator<Item = u16> + '_ {
        (0..)
            .zip(&self.by_type)
            .filter_map(|(id, kind)| kind.map(|_| id))
    }
}

impl Families for Registry {
    fn family(&self, entity_type: u16) -> &dyn Family {
        match self.kind(entity_type) {
            Some(kind) => kind,
            None => &DefaultFamily,
        }
    }
}

/// A player's use of an item on a native mob (`RegionData`'s
/// `{:interact_entity}` chain): its lead part (`leads::interact`, when the
/// player is known as a holder), then its family's (`Kind::interact`).
pub fn interact(i: &mut Interaction, kind: &dyn Kind, player: Option<&leads::Player>) -> Outcome {
    if let Some(player) = player {
        match leads::interact(i, kind, player) {
            Outcome::Pass => {}
            other => return other,
        }
    }
    kind.interact(i)
}

/// `Conversion.convert/4` (`Mob.convertTo` with `ConversionParams.single`):
/// the body `body` becomes as type `to` with `uuid`, at the local
/// difficulty's `special` multiplier: a fresh one of its new type with a
/// fresh mind of `uuid` that keeps its rotations, motion, equipment and drop
/// chances, effects, absorption, hurt time, the player that hurt it, loot
/// pickup, handedness, persistence, AI flag and name; a baby stays one
/// (`convertCommon`); then its new family's step after a conversion. None
/// for a type that is not a mob.
pub fn convert(
    rules: &Rules,
    kinds: &Registry,
    body: &Body,
    uuid: &crate::mobs::sensing::Uuid,
    to: u16,
    special: f64,
) -> Option<Body> {
    let facts = rules.facts;
    let ty = crate::mobs::living::mob::Type::of(facts, facts.entities.name(to)?)?;
    let mut new = crate::mobs::living::body::fresh(rules, ty);
    let old = &body.mob;
    let fresh = &mut new.mob;
    fresh.equipment = old.equipment.clone();
    fresh.drop_chances = old.drop_chances.clone();
    fresh.motion.fall_distance = old.motion.fall_distance;
    fresh.player_memory = old.player_memory;
    fresh.hurt_by_player = old.hurt_by_player;
    fresh.living.effects = old.living.effects.clone();
    fresh.living.absorption = old.living.absorption;
    fresh.living.health.hurt_ticks = old.living.health.hurt_ticks;
    fresh.living.health.shield = old.living.health.shield;
    fresh.can_pick_up_loot = old.can_pick_up_loot;
    fresh.left_handed = old.left_handed;
    fresh.no_ai = old.no_ai;
    fresh.persistent = old.persistent;
    fresh.ai = Some(Mind {
        random: crate::mobs::random::LegacyRandom::from_uuid(uuid),
        memories: None,
        state: None,
    });
    new.yaw = body.yaw;
    new.pitch = body.pitch;
    new.head_yaw = body.head_yaw;
    new.velocity = body.velocity;
    new.on_ground = body.on_ground;
    new.no_gravity = body.no_gravity;
    new.custom_name = body.custom_name.clone();
    new.preserved = body.preserved.clone();
    new.portal_cooldown = body.portal_cooldown;
    crate::mobs::riding::inherit(body, &mut new);
    let from = facts.entities.id(&body.entity_type)?;
    let into = kinds.kind(to);
    if kinds.kind(from).is_some_and(|k| k.baby(body))
        && let Some(into) = into
    {
        into.set_baby(&mut new.mob, &mut new.data, true);
    }
    if let Some(into) = into {
        into.after_conversion(facts, &mut new, from, special);
    }
    Some(new)
}

/// `Entity.thunderHit` besides its damage (VMC-039d): a counter one short of
/// burning catches fire for eight seconds, any other burns a tick longer, and
/// then the kind's own change (`Kind::thunder`), once a bolt (`first`).
pub fn thunder(
    rules: &Rules,
    kinds: &Registry,
    mob: &mut NativeMob,
    first: bool,
    events: &mut Vec<crate::mobs::combat::Event>,
) {
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return;
    };
    let kind = kinds.kind(ty.id).filter(|_| first);
    if kind.is_some_and(|k| k.thunder(rules.facts, mob, events)) {
        return;
    }
    let factor = crate::mobs::living::mob::value(
        rules.living,
        rules.facts,
        ty,
        &mob.body.mob,
        rules.living.attributes.burning_time,
    );
    let fire = &mut mob.body.mob.living.fire_ticks;
    *fire += 1;
    if *fire == 0 {
        *fire = crate::mobs::living::burning::ignite_seconds(0, 8.0, factor, false);
    }
}

/// `Mobs.selectors/1`: a fresh mind's goal and target selectors, and
/// whether a `FloatGoal` makes its navigation float.
pub fn selectors(
    kind: &dyn Kind,
    facts: &MobFacts,
    type_id: u16,
) -> (crate::mobs::ai::Selector, crate::mobs::ai::Selector, bool) {
    use crate::mobs::ai::Selector;
    let registered = kind.goals(facts, type_id);
    let floats = registered.goals.iter().any(|r| r.goal.floats());
    let entries = |list: Vec<Registration>| {
        Selector::new(
            list.into_iter()
                .map(|r| (r.priority, r.flags, r.goal))
                .collect(),
        )
    };
    (
        entries(registered.goals),
        entries(registered.targets),
        floats,
    )
}
