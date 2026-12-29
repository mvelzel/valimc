//! The one hurt path for native mobs (VMC-081d), ported from
//! `Valimc.Entity.Combat`: `hurt_body` is `LivingEntity.hurtServer` on a mob
//! for every kind of damage (melee, explosions, falling blocks, its own
//! falls, fire and drowning, projectiles); `resolve` the same as a store
//! applies it, `hurt_mob` a hit without attacker from the mob's own vitals,
//! `hit_body` a mob's melee landing mid-tick, `knockback` an attack's extra
//! knockback and `mob_hit` the hit a mob's `doHurtTarget` deals. A hit
//! outside the cooldown sends the damage event, knocks the mob away from the
//! source and plays the hurt sound; a death sends the death sound and event
//! and leaves on the mob what its owner drops (`Mob.death`, `Death`): its
//! loot table's death, its equipment by drop chance and a player kill's
//! experience.
//!
//! A family's part is the `Family` hook trait (`Valimc.AI.Kind`'s optional
//! callbacks the hurt path calls), every hook defaulting to the Elixir's
//! default; the AI's part (`Valimc.AI.hurt`, `voice`, the idle reset) is
//! `MindLink`. Draws the Elixir takes from the mind's random, or from
//! `:rand` for a mob without a mind, come from the mob's own random
//! (`LegacyRandom`, made from its uuid where it has none yet), as vanilla's
//! entity random.

use super::ai::spawn;
use super::cue::Cue;
use super::facts::MobFacts;
use super::living::damage::Spared;
use super::living::enchantments::{self, Parties};
use super::living::facts::{LivingFacts, tag};
use super::living::melee::{self, DEFAULT_KNOCKBACK};
use super::living::mob::{self as living_mob, Type};
use super::living::{enchant, enchanted, f, items};
use super::model::{Body, FamilyData, Mind, Mob, MobMotion, NativeMob, Slot};
use super::random::LegacyRandom;
use super::sensing::{Kind, Ref};
use super::term::{Atom, Map, NIL, Value};

/// The living entity that caused a hit or dealt it (`%{uuid, entity_id,
/// player, type, mainhand}`).
#[derive(Clone, Debug, PartialEq)]
pub struct Attacker {
    pub uuid: [u8; 16],
    pub entity_id: i32,
    pub player: bool,
    /// Its entity type (`"minecraft:player"` for a player).
    pub entity_type: String,
    /// Its main hand's stack (None: empty).
    pub mainhand: Option<Value>,
    /// A player's luck (`getLuck`), which the loot of a mob it kills reads.
    pub luck: f64,
    /// The player its hits count for (`resolvePlayerResponsibleForDamage`:
    /// a tame wolf's owner).
    pub owner: Option<[u8; 16]>,
    /// What loot tables read of it (`Family::loot_properties`: a frog's
    /// variant).
    pub properties: Vec<(String, String)>,
    /// A player in creative mode (`isCreativePlayer`), whom nothing's
    /// invulnerability stops.
    pub creative: bool,
}

impl Attacker {
    /// `mob` as the one behind a hit that is not its weapon's.
    pub fn of(mob: &NativeMob, entity_id: i32) -> Attacker {
        Attacker {
            creative: false,
            uuid: mob.uuid,
            entity_id,
            player: false,
            entity_type: mob.body.entity_type.clone(),
            mainhand: None,
            luck: 0.0,
            owner: None,
            properties: Vec::new(),
        }
    }

    /// It as `Valimc.World.Section.Enchanted.act/5` takes the one behind an action.
    fn value(&self) -> Value {
        Value::Map(Map::from_atoms([
            ("uuid", Value::Binary(self.uuid.to_vec())),
            ("entity_id", Value::Int(self.entity_id.into())),
            ("player", Value::bool(self.player)),
            ("type", Value::Binary(self.entity_type.clone().into_bytes())),
            ("mainhand", self.mainhand.clone().unwrap_or(NIL)),
        ]))
    }

    /// What a mind keeps of it.
    pub fn reference(&self) -> Ref {
        Ref {
            kind: if self.player { Kind::Player } else { Kind::Mob },
            uuid: self.uuid,
        }
    }
}

/// Where the entity behind a hit stands and looks, which a sulfur cube with
/// a block flies away by.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Aim {
    pub eye: [f64; 3],
    /// `getLookAngle`.
    pub look: [f64; 3],
    pub feet: [f64; 3],
}

/// A hit (`%{source, amount, ...}`).
#[derive(Clone, Debug, PartialEq)]
pub struct Hit {
    /// The damage type's registry id.
    pub source: u16,
    pub amount: f64,
    /// The living entity that caused it.
    pub attacker: Option<Attacker>,
    /// The entity that dealt it.
    pub direct: Option<Attacker>,
    /// Where knockback points away from (none: a random direction).
    pub position: Option<[f64; 3]>,
    /// A projectile's knockback direction `{xd, zd}`.
    pub direction: Option<[f64; 2]>,
    /// An attack's extra knockback `{power, {xd, zd}}`.
    pub extra_knockback: Option<(f64, [f64; 2])>,
    /// A throw up after a hurt (an iron golem's).
    pub lift: Option<f64>,
    /// A throw after a hurt (`throw_target`): its power and what it draws.
    pub throw: Option<(f64, Throw)>,
    /// A hit its class makes it vulnerable to passes its immunities.
    pub bypass_immunity: bool,
    /// The death message's killer (a text tag term), carried along.
    pub killer: Option<Value>,
    /// The dragon part it struck (0 the head, 1 the neck, ...), where it
    /// struck one.
    pub dragon_part: Option<u8>,
    /// Its enchantments' post-attack effects run when it hurts (VMC-037q):
    /// a melee hit, `doPostAttackEffects`.
    pub post_attack: bool,
    /// An arrow's Punch: its knockback and horizontal motion `{x, z}`.
    pub punch: Option<(f64, [f64; 2])>,
    /// The effects a hit that lands adds (a tipped arrow's, a wither
    /// skeleton's wither): `(id, rung)`.
    pub effects: Vec<(i32, super::model::Rung)>,
    /// The attacker as requirements read it (Wind Burst's, VMC-037q).
    pub seen: Option<Box<enchant::EntityView>>,
    /// Whether it thunders where it strikes, and whether its victim sees the sky.
    pub weather: (bool, bool),
    /// A spear's stab (`stabAttack`, VMC-037q): whether it deals damage and
    /// whether it knocks back. Its knockback (0.4, then `extra_knockback`)
    /// comes whether or not the hit hurts.
    pub stab: Option<(bool, bool)>,
    /// What an armour stand asks of a hit's attacker and time (VMC-051c2).
    pub stand: Option<super::ambient::armor_stand::StandHit>,
    /// Where the hit's attacker stands and looks.
    pub aim: Option<Aim>,
    /// The arrow that struck burns.
    pub burning: bool,
    /// Its extra knockback is a sweep's, no effect's (`comesFromEffect`).
    pub sweep: bool,
}

/// One knockback a hit gives (`LivingEntity.knockback`'s arguments beside
/// its source and damage).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Knock {
    pub power: f64,
    pub direction: [f64; 2],
    /// `comesFromEffect`: an attack's extra knockback.
    pub effect: bool,
}

impl Hit {
    /// An added effect's term, `{id, {ticks, amplifier, ambient, particles,
    /// icon}}`.
    pub fn effect_of(v: &Value) -> Option<(i32, super::model::Rung)> {
        let [id, rung] = v.as_tuple_n::<2>()?;
        let [ticks, amplifier, ambient, particles, icon] = rung.as_tuple_n::<5>()?;
        let amplifier = u8::try_from(amplifier.as_int()?).ok()?;
        Some((
            i32::try_from(id.as_int()?).ok()?,
            super::model::Rung {
                ticks: i32::try_from(ticks.as_int()?).ok()?,
                amplifier,
                ambient: ambient.as_bool()?,
                particles: particles.as_bool()?,
                icon: icon.as_bool()?,
            },
        ))
    }

    /// A hit of `amount` from damage type `source` with nothing else.
    pub fn new(source: u16, amount: f64) -> Hit {
        Hit {
            source,
            amount,
            attacker: None,
            direct: None,
            position: None,
            direction: None,
            extra_knockback: None,
            lift: None,
            throw: None,
            bypass_immunity: false,
            killer: None,
            dragon_part: None,
            post_attack: false,
            punch: None,
            effects: Vec::new(),
            seen: None,
            weather: (false, false),
            stab: None,
            stand: None,
            aim: None,
            burning: false,
            sweep: false,
        }
    }
}

/// A hurt's outcome: a full hit (the hurt animation, the damage event and
/// knockback) and whether it took its last health.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Outcome {
    pub full: bool,
    pub died: bool,
    /// A totem kept it alive (VMC-044d6).
    pub saved: bool,
    pub spared: Spared,
    /// What its armour took in its place (`Wolf.actuallyHurt`): no health.
    pub absorbed: Option<f64>,
    /// It took no hit: what it did first is all that comes of it (fire
    /// that lights a sulfur cube).
    pub turned: bool,
}

/// A sound by name or by id.
#[derive(Clone, Debug, PartialEq)]
pub enum SoundRef {
    Name(String),
    Id(i32),
}

/// Which of a mob's sounds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SoundKind {
    Hurt,
    Death,
}

/// An entity event a body's change returns (`Body.event_packet/3`'s).
#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    /// `{:event, n}`.
    Entity(i32),
    /// `{:damage, type, cause id, direct id, nil}`.
    Damage {
        source: u16,
        cause: Option<i32>,
        direct: Option<i32>,
    },
    /// `{:damage, :generic_kill}` (`/kill`).
    Killed,
    /// `{:sound, sound, source, volume, pitch, seed}`: the owner stamps the
    /// position and the client's seed.
    Sound {
        sound: SoundRef,
        source: i32,
        volume: f64,
        pitch: f64,
    },
    /// A sound or particles for the players near (`mobs::cue`).
    Cue(Cue),
    /// A family's own event term.
    Other(Value),
}

/// A seat on a mob: which, of how many that are taken, and whether an
/// animal sits there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Place {
    pub index: usize,
    pub count: usize,
    pub animal: bool,
}

/// A family's part of the living rules (`Valimc.AI.Kind`'s optional
/// callbacks the body, vitals and hurt path call, and `Valimc.Entity.Animal`
/// where it acts on them). Every hook defaults to what the Elixir does for a
/// family without it.
pub trait Family: Sync {
    /// `data/1`: a fresh body's own data, of type `type_id` (a family's
    /// types may differ: a zombie villager's villager data).
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::empty()
    }

    /// Whether it is a `Mob`; what only lives (an armour stand, a mannequin)
    /// has no mob flags and keeps what it wears as it dies.
    fn mob(&self) -> bool {
        true
    }

    /// `Mob.new/1`'s motion (a rabbit's hop).
    fn motion(&self) -> MobMotion {
        MobMotion::default()
    }

    /// `max_air/0` (`getMaxAirSupply`).
    fn max_air(&self) -> i32 {
        300
    }

    /// How many it carries as it is, its eyes `eye` above its feet
    /// (`canAddPassenger`).
    fn seats(&self, _body: &Body, _eye: f64) -> usize {
        1
    }

    /// Where its passenger at `place` sits on its body `height` high, before
    /// its yaw turns that (`getPassengerAttachmentPoint`); None: at its
    /// type's attachment.
    fn seat(&self, _body: &Body, _height: f64, _place: Place) -> Option<[f64; 3]> {
        None
    }

    /// `own_air?/1`: it keeps its own air (`air/2` or `breath/1`), which its
    /// AI runs.
    fn own_air(&self) -> bool {
        false
    }

    /// `canBreatheUnderwater` beyond its type's (a sulfur cube with a
    /// block, a ghastling).
    fn breathes(&self, _body: &Body) -> bool {
        false
    }

    /// `hurtServer` of a family that shares none of a mob's (an armour
    /// stand): None for the others, else what `hurt_body` answers.
    fn own_hurt(
        &self,
        _rules: &Rules,
        _mob: &mut NativeMob,
        _hit: &Hit,
    ) -> Option<Option<(Vec<Event>, Outcome)>> {
        None
    }

    /// Whether a hit that does nothing leaves its idle time alone too (a
    /// creaking its heart holds).
    fn unstirred(&self, _body: &Body) -> bool {
        false
    }

    /// `isPermanentlyInvulnerable` (`Invulnerable`).
    fn invulnerable(&self, body: &Body) -> bool {
        body.invulnerable()
    }

    /// Whether it is invulnerable to `hit` for its own state
    /// (`isInvulnerableTo`), so the hit does not even stir it. A creative
    /// player's hits and those nothing escapes reach it all the same.
    fn untouchable(&self, rules: &Rules, body: &Body, hit: &Hit) -> bool {
        self.invulnerable(body)
            && !rules.living.is(hit.source, tag::BYPASSES_INVULNERABILITY)
            && !hit.attacker.as_ref().is_some_and(|a| a.creative)
    }

    /// `taken/2`: its own take on a hit (a ghast's reflected fireball); None
    /// keeps the hit.
    fn taken(&self, _body: &Body, _hit: &Hit) -> Option<Hit> {
        None
    }

    /// `before_hurt/2`: its part before the hurt lands (an axolotl playing
    /// dead): a changed body, kept only if the hurt goes on.
    fn before_hurt(&self, _body: &Body, _hit: &Hit) -> Option<Body> {
        None
    }

    /// `knockback?/1`.
    fn knockback(&self, _body: &Body) -> bool {
        true
    }

    /// Its own `knockback` of a hit, its body at `position` (a sulfur cube
    /// with a block); true when it took it.
    fn knocked(
        &self,
        _rules: &Rules,
        _body: &mut Body,
        _position: [f64; 3],
        _hit: &Hit,
        _knock: Knock,
        _events: &mut Vec<Event>,
    ) -> bool {
        false
    }

    /// `ignores?/2`: it turns the hit away before its health is asked.
    fn ignores(&self, _body: &Body, _hit: &Hit) -> bool {
        false
    }

    /// `ignores?/2` of a family whose part reads the facts (a wither's
    /// maximum health); by default `ignores`. The hurt path calls this one.
    fn ignores_with(&self, _rules: &Rules, body: &Body, hit: &Hit) -> bool {
        self.ignores(body, hit)
    }

    /// Whether it is in the ground now (a warden digging or emerging):
    /// nothing pushes it and explosions pass it.
    fn buried(&self, _body: &Body) -> bool {
        false
    }

    /// Whether nothing pushes it now (a creaking looked at), though what
    /// explodes hurts it.
    fn braced(&self, body: &Body) -> bool {
        self.buried(body)
    }

    /// `fireImmune` beyond its type's.
    fn fire_proof(&self, _body: &Body) -> bool {
        false
    }

    /// Whether an open eyeblossom poisons it (a bee).
    fn blossoms_poison(&self) -> bool {
        false
    }

    /// `canFreeze` beyond its type's and its armor's (a skeleton never, a
    /// sulfur cube with a block in it).
    fn freezes(&self, _body: &Body) -> bool {
        true
    }

    /// What it does as what holds it breaks (`Creaking.creakingDeathEffects`),
    /// on its last breath.
    fn torn(&self, _rules: &Rules, _body: &mut Body, _uuid: &[u8; 16]) -> Vec<Event> {
        Vec::new()
    }

    /// What its spawn packet carries (`getAddEntityPacket`'s data).
    fn spawn_data(&self, _body: &Body) -> i32 {
        0
    }

    /// `admits_ignored?/2`: an ignored hit still counts (not full, not
    /// dying).
    fn admits_ignored(&self, _body: &Body, _hit: &Hit) -> bool {
        false
    }

    /// `calculateFallDamage`: its own of the shared amount.
    fn fall_damage(&self, amount: i64) -> i64 {
        amount
    }

    /// The sound of landing after `distance` blocks (`causeFallDamage`).
    fn landing_sound(&self, _distance: f64) -> Option<&'static str> {
        None
    }

    /// `actuallyHurt` after its super, where the hit left it alive: before
    /// the damage event, its knockback and its sound (an armadillo rolls up).
    fn landed(
        &self,
        _rules: &Rules,
        _body: &mut Body,
        _uuid: &[u8; 16],
        _hit: &Hit,
        _events: &mut Vec<Event>,
    ) {
    }

    /// `damage_result/3`, here over the body with its hurt mob and its
    /// health before the hurt.
    fn damage_result(&self, _body: &mut Body, _health_before: f64, _outcome: &mut Outcome) {}

    /// `hurt/2`: its part after a hurt, with the events it adds (a squid's
    /// ink).
    fn hurt(&self, _body: &mut Body, _hit: &Hit, _events: &mut Vec<Event>) {}

    /// `causeFallDamage` after `distance` before its damage: what is heard
    /// of it, and whether it is hurt (a llama by six blocks or more).
    fn fell(&self, _rules: &Rules, _body: &Body, _distance: f64, _events: &mut Vec<Event>) -> bool {
        true
    }

    /// What a fall of `distance` changes of its own data, hurt or not (a
    /// creeper's fuse).
    fn fallen(&self, _data: &mut FamilyData, _distance: f64) {}

    /// Whether its passengers fall with it only where it is hurt itself
    /// (a horse's `causeFallDamage`).
    fn bears_falls(&self) -> bool {
        false
    }

    /// `hurt_events/2`: what it shows of a hurt from `health_before` (a
    /// golem cracking).
    fn hurt_events(&self, _body: &Body, _health_before: f64) -> Vec<Event> {
        Vec::new()
    }

    /// `hurt/2` of a family whose part reads the living rules (a shulker's
    /// maximum health) or where it is (a squid's ink); by default `hurt`. The hurt path calls this one.
    fn hurt_with(
        &self,
        _rules: &Rules,
        body: &mut Body,
        _at: [f64; 3],
        hit: &Hit,
        events: &mut Vec<Event>,
    ) {
        self.hurt(body, hit, events);
    }

    /// `hurt_events/2` of a family whose part reads the living rules (a
    /// golem's maximum health); by default `hurt_events`. The hurt path
    /// calls this one.
    fn hurt_events_with(&self, _rules: &Rules, body: &Body, health_before: f64) -> Vec<Event> {
        self.hurt_events(body, health_before)
    }

    /// `repelled/2`: its part after turning a hurt away (an enderman
    /// teleporting from a projectile).
    fn repelled(&self, _body: &mut Body, _hit: &Hit) {}

    /// `hurtServer` of a hit it is not invulnerable to, before anything
    /// else (a tame animal stands up).
    fn struck(&self, _rules: &Rules, _body: &mut Body, _hit: &Hit) {}

    /// Whether its armour takes damage of type `source` in its place
    /// (`Wolf.canArmorAbsorb`), and what that wears (`absorbed`).
    fn absorbs(&self, _rules: &Rules, _body: &Body, _source: u16) -> bool {
        false
    }

    fn absorbed(
        &self,
        _rules: &Rules,
        _body: &mut Body,
        _uuid: &[u8; 16],
        _at: [f64; 3],
        _damage: f64,
        _events: &mut Vec<Event>,
    ) {
    }

    /// `hurtArmor`: what `damage` that its armour only softens does to the
    /// armour, before the damage is worked out.
    fn armor_hurt(
        &self,
        _rules: &Rules,
        _mob: &mut Mob,
        _uuid: &[u8; 16],
        _damage: f64,
        _events: &mut Vec<Event>,
    ) {
    }

    /// The sound of a hurt its armour takes, in place of its own.
    fn armor_sound(&self) -> Option<SoundRef> {
        None
    }

    /// The player its hits count for (`Attacker::owner`).
    fn credit(&self, _body: &Body) -> Option<[u8; 16]> {
        None
    }

    /// The damage type of its bare hits in place of `mob_attack` (a bee's
    /// sting).
    fn strikes_with(&self) -> Option<u16> {
        None
    }

    /// Its `doHurtTarget` once its hit took: at once on a mob ticking with
    /// it, else as the target's owner tells it (`{:hit_taken}`, a bee's
    /// sting).
    fn hit_taken(&self, _mob: &mut NativeMob, _events: &mut Vec<Event>) {}

    /// `volume/1`: its sound volume from the type's.
    fn volume(&self, _body: &Body, volume: f64) -> f64 {
        volume
    }

    /// `sound/2`: its own hurt or death sound.
    fn sound(&self, _body: &Body, _which: SoundKind) -> Option<SoundRef> {
        None
    }

    /// Its ambient interval where the AI facts give none (`AI.ambient_interval/1`
    /// of the dragon): a hurt sound restarts its ambient clock.
    fn ambient_interval(&self) -> Option<i32> {
        None
    }

    /// `getAmbientSoundInterval` as it is now, from its usual one (a ridden
    /// happy ghast's).
    fn ambient_wait(&self, _body: &Body, interval: i32) -> i32 {
        interval
    }

    /// `getVoicePitch` is always 1, without draws (a happy ghast's).
    fn even_voice(&self) -> bool {
        false
    }

    /// `getRequiresPrecisePosition`: observers are sent its whole place each
    /// time (a happy ghast that holds still).
    fn precise(&self, _body: &Body) -> bool {
        false
    }

    /// A player got on it, or (`on` false) off (`addPassenger`,
    /// `removePassenger`).
    fn boarded(&self, _body: &mut Body, _on: bool) {}

    /// `voice/2`: its voice pitch's base (a baby's higher).
    fn voice(&self, _body: &Body) -> f32 {
        1.0
    }

    /// The scale of its voice pitch (`voice/2`'s `{base, scale}`: a bat's).
    fn voice_scale(&self, _body: &Body) -> f32 {
        1.0
    }

    /// What it lets go before its death's loot (`dropAllDeathLoot`'s own
    /// part: what a fox carries), taken off it.
    fn lets_go(&self, _body: &mut Body) -> Vec<Value> {
        Vec::new()
    }

    /// `dropEquipment`: what it carried that drops as it dies even without mob
    /// drops (an allay's, a donkey's chest and what is in it), read after its
    /// equipment dropped.
    fn carried(&self, _body: &mut Body) -> Vec<Value> {
        Vec::new()
    }

    /// `death_drops/1`: what it drops of its own (an enderman's block).
    fn death_drops(&self, _body: &Body) -> Vec<Value> {
        Vec::new()
    }

    /// `die` before its super (a sniffer stops digging).
    fn dies(&self, _body: &mut Body) {}

    /// `Animal.properties/1` then `loot_properties/1`: what loot tables
    /// read of it (a sheep's colour, a cube's size).
    fn loot_properties(&self, _body: &Body) -> Vec<(String, String)> {
        Vec::new()
    }

    /// `experience/1`: its own experience reward (a cube's size).
    fn experience(&self, _body: &Body) -> Option<i32> {
        None
    }

    /// `experience` of a family that draws it (a sulfur cube's).
    fn experience_drawn(&self, body: &mut Body, _uuid: &[u8; 16]) -> Option<i32> {
        self.experience(body)
    }

    /// `Animal.hurt/2` after its living rules hurt it (`hurt_if`): an animal
    /// loses its love.
    fn actually_hurt(&self, _data: &mut FamilyData) {}

    /// `values/1`: its own entity data values `(field, value, default)`.
    fn values(&self, _body: &Body) -> Vec<(Atom, Value, Value)> {
        Vec::new()
    }

    /// `dimensions/1`: `[width, height, eye height]` where it changes them.
    fn dimensions(&self, _body: &Body) -> Option<[f32; 3]> {
        None
    }

    /// `getScale` where it has a body of attribute `scale` as it is now: a
    /// sleeper's keeps its size.
    fn scale(&self, body: &Body, scale: f32) -> f32 {
        match body.data.get("sleeping") {
            Some(cell) if cell.truthy() => 1.0,
            _ => scale,
        }
    }

    /// `box/2`: its own bounding box at `position`.
    fn bounding_box(&self, _body: &Body, _position: [f64; 3]) -> Option<[f64; 6]> {
        None
    }
}

/// A family with every default.
pub struct DefaultFamily;

impl Family for DefaultFamily {}

/// The family of each entity type.
pub trait Families: Sync {
    fn family(&self, entity_type: u16) -> &dyn Family;
}

/// Every type with the default family.
pub struct NoFamilies;

impl Families for NoFamilies {
    fn family(&self, _entity_type: u16) -> &dyn Family {
        &DefaultFamily
    }
}

/// The AI's part of the living rules, over a mind (the parts of
/// `Valimc.AI` a hurt and the vitals call); each acts only on a mind that
/// thought (a `%Mind{}`), as the Elixir's do.
pub trait MindLink: Sync {
    /// `mind.tick` (`tickCount`), 0 for a mind that never thought.
    fn tick(&self, _mind: &Mind) -> i64 {
        0
    }

    /// The idle reset (`no_action: 0`).
    fn stir(&self, _mind: &mut Mind) {}

    /// `Valimc.AI.hurt/3`: the attacker that angers it and the damage type.
    fn hurt(&self, _mind: &mut Mind, _attacker: Option<Ref>, _source: u16) {}

    /// `Mob.playHurtSound` resets the ambient timer (`ambient: -interval`).
    fn hurt_sound(&self, _mind: &mut Mind, _interval: i32) {}

    /// `mind.aggressive` (the mob flags' bit 2).
    fn aggressive(&self, _mind: &Mind) -> bool {
        false
    }
}

/// A mind link that does nothing (minds that never thought).
pub struct NoMind;

impl MindLink for NoMind {}

/// The link over the AI's live mind state (`mobs::ai::MindState`): a mind
/// with no state (one only a record gave) is one that never thought.
pub struct AiMind;

impl MindLink for AiMind {
    fn tick(&self, mind: &Mind) -> i64 {
        mind.state.as_ref().map_or(0, |s| s.tick)
    }

    fn stir(&self, mind: &mut Mind) {
        if let Some(s) = mind.state.as_mut() {
            s.no_action = 0;
        }
    }

    fn hurt(&self, mind: &mut Mind, attacker: Option<Ref>, source: u16) {
        if let Some(s) = mind.state.as_mut() {
            s.hurt(attacker, source);
        }
    }

    fn hurt_sound(&self, mind: &mut Mind, interval: i32) {
        if let Some(s) = mind.state.as_mut() {
            s.ambient = -(interval as i64);
        }
    }

    fn aggressive(&self, mind: &Mind) -> bool {
        mind.state.as_ref().is_some_and(|s| s.aggressive)
    }
}

/// What the rules read.
#[derive(Clone, Copy)]
pub struct Rules<'a> {
    pub facts: &'a MobFacts,
    pub living: &'a LivingFacts,
    pub families: &'a dyn Families,
    pub mind: &'a dyn MindLink,
}

impl<'a> Rules<'a> {
    /// The type named `name`; None for an unknown one.
    pub fn of(&self, name: &str) -> Option<Type<'a>> {
        Type::of(self.facts, name)
    }

    pub fn family(&self, ty: Type) -> &'a dyn Family {
        self.families.family(ty.id)
    }
}

/// The mob's own random: its mind's, made from its uuid where it has none
/// yet (vanilla's entity random exists from construction).
pub fn random<'m>(mob: &'m mut super::model::Mob, uuid: &[u8; 16]) -> &'m mut LegacyRandom {
    &mut mob
        .ai
        .get_or_insert_with(|| Mind {
            random: LegacyRandom::from_uuid(uuid),
            memories: None,
            state: None,
        })
        .random
}

/// How `resolve` ended (`Combat.resolve/2`'s outcome).
#[derive(Clone, Debug, PartialEq)]
pub struct Resolution {
    /// Whether it took the hit.
    pub hurt: bool,
    pub full: bool,
    pub died: bool,
    /// Its health before and after.
    pub previous: f64,
    pub health: f64,
    pub spared: Spared,
    /// The post-attack actions on the attacker, for its owner (VMC-037q).
    pub post: Vec<enchant::Action>,
    /// What enchantments do around the mob (`act`).
    pub around: Vec<Value>,
}

/// `Combat.resolve/2` on a mob: its events and the outcome; a turned-away
/// hit only stirs it and runs its family's `repelled`.
pub fn resolve(rules: &Rules, mob: &mut NativeMob, hit: &Hit) -> (Vec<Event>, Resolution) {
    if let Some((damages, knockback)) = hit.stab {
        return stab(rules, mob, hit, damages, knockback);
    }
    let before = mob.body.mob.living.health.value;
    let position = mob.position;
    match hurt_body(rules, mob, Some(position), hit) {
        None => {
            stir(rules, mob, hit);
            repelled(rules, mob, hit);
            (
                Vec::new(),
                Resolution {
                    hurt: false,
                    full: false,
                    died: false,
                    previous: before,
                    health: before,
                    spared: Spared::default(),
                    post: Vec::new(),
                    around: Vec::new(),
                },
            )
        }
        Some((events, outcome)) => {
            let mut events = events;
            let post = if hit.post_attack && !outcome.turned {
                post_attack(rules, mob, hit, &mut events)
            } else {
                Vec::new()
            };
            (
                events,
                Resolution {
                    hurt: !outcome.turned,
                    full: outcome.full,
                    died: outcome.died,
                    previous: before,
                    health: mob.body.mob.living.health.value,
                    spared: outcome.spared,
                    post,
                    around: std::mem::take(&mut mob.body.mob.enchanted),
                },
            )
        }
    }
}

/// A spear's stab on a mob (`Player.stabAttack`, VMC-037q): the hit when it
/// deals damage (`hurtOrSimulate`, its own knockback and post-attack effects
/// with it), then, when it knocks back, `causeExtraKnockback` with 0.4 and
/// with the attack's knockback, hurt or not.
fn stab(
    rules: &Rules,
    mob: &mut NativeMob,
    hit: &Hit,
    damages: bool,
    knockback: bool,
) -> (Vec<Event>, Resolution) {
    let before = mob.body.mob.living.health.value;
    let plain = Hit {
        stab: None,
        extra_knockback: None,
        ..hit.clone()
    };
    let (mut events, resolution) = if damages {
        resolve(rules, mob, &plain)
    } else {
        (
            Vec::new(),
            Resolution {
                hurt: false,
                full: false,
                died: false,
                previous: before,
                health: before,
                spared: Spared::default(),
                post: Vec::new(),
                around: Vec::new(),
            },
        )
    };
    if knockback {
        {
            let (power, direction) = hit.extra_knockback.unwrap_or((0.0, [0.0, 0.0]));
            for (power, effect) in [(DEFAULT_KNOCKBACK, false), (power, true)] {
                let blow = Knock {
                    power,
                    direction,
                    effect,
                };
                let at = mob.position;
                if power > 0.0 {
                    knock_back(rules, &mut mob.body, at, hit, blow, &mut events);
                }
            }
        }
    }
    (events, resolution)
}

/// `EnchantmentHelper.doPostAttackEffectsWithItemSource` on a mob hurt by
/// `hit` (VMC-037q): the effects of its equipment (enchanted victim), then
/// of the attacker's weapon (enchanted attacker). Those on the mob apply
/// here; those on the attacker are returned for its owner, a worn piece's
/// wear as the piece's own.
pub fn post_attack(
    rules: &Rules,
    mob: &mut NativeMob,
    hit: &Hit,
    events: &mut Vec<Event>,
) -> Vec<enchant::Action> {
    let engine = &rules.living.enchant;
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return Vec::new();
    };
    let this = enchant::EntityView {
        can_see_sky: hit.weather.1,
        ..enchanted::plain(ty, &mob.body.mob, mob.body.on_ground)
    };
    let parties = Parties::new(rules.facts, this, hit);
    let ctx = parties.context();
    let uuid = mob.uuid;
    let enchanted =
        |stack: Option<&Value>| stack.is_some_and(|s| !items::enchantments(s).is_empty());
    if !Slot::ALL
        .iter()
        .any(|slot| enchanted(mob.body.mob.equipment.get(*slot)))
        && !enchanted(hit.attacker.as_ref().and_then(|a| a.mainhand.as_ref()))
    {
        // Nothing to run: the mob's random stays untouched.
        return Vec::new();
    }
    // The plan first, from the mob's own random; then its effects.
    let mut worn = Vec::new();
    let mut on_mob = Vec::new();
    let mut out = Vec::new();
    {
        let equipment = mob.body.mob.equipment.clone();
        let random = random(&mut mob.body.mob, &uuid);
        let mut draws = enchant::Legacy { random, held: None };
        for slot in Slot::ALL {
            let Some(stack) = equipment.get(slot) else {
                continue;
            };
            let mut levels = enchantments::levels(stack);
            levels.retain(|(name, _)| engine.in_slot(name, slot));
            for (target, action) in engine.post_attack(
                rules.facts,
                enchant::Target::Victim,
                &levels,
                &ctx,
                &mut draws,
            ) {
                match (target, action) {
                    (_, a @ enchant::Action::ItemDamage(_)) => worn.push((slot, a)),
                    (enchant::Target::Victim, a) => on_mob.push((false, a)),
                    (_, a) => out.push(a),
                }
            }
        }
        if let Some(weapon) = hit.attacker.as_ref().and_then(|a| a.mainhand.as_ref()) {
            let mut levels = enchantments::levels(weapon);
            levels.retain(|(name, _)| engine.in_slot(name, Slot::Mainhand));
            for (target, action) in engine.post_attack(
                rules.facts,
                enchant::Target::Attacker,
                &levels,
                &parties.striking(),
                &mut draws,
            ) {
                // (Whoever it affects, what wears is the weapon.)
                match (target, action) {
                    (enchant::Target::Victim, a)
                        if !matches!(a, enchant::Action::ItemDamage(_)) =>
                    {
                        on_mob.push((true, a))
                    }
                    (_, a) => out.push(a),
                }
            }
        }
    }
    for (slot, action) in worn {
        act(rules, mob, Some(slot), None, action, events);
    }
    for (weapons, action) in on_mob {
        let by = hit.attacker.as_ref().filter(|_| weapons);
        act(rules, mob, None, by, action, events);
    }
    out
}

/// A worn piece's `hurtAndBreak` by `n` (Thorns' cost on the victim).
fn wear_piece(rules: &Rules, mob: &mut NativeMob, slot: Slot, n: i32) {
    let Some(stack) = mob.body.mob.equipment.get(slot).cloned() else {
        return;
    };
    let uuid = mob.uuid;
    let answers = mob.body.mob.asked.answers.clone();
    let wear = {
        let random = random(&mut mob.body.mob, &uuid);
        super::living::durability::hurt_and_break(
            rules.living,
            rules.facts,
            (&stack, &answers),
            n as i64,
            &mut enchant::Legacy { random, held: None },
        )
    };
    match wear {
        super::living::durability::Wear::Worn(next) => mob.body.mob.equipment.set(slot, Some(next)),
        super::living::durability::Wear::Broken(_) => mob.body.mob.equipment.set(slot, None),
        super::living::durability::Wear::Unchanged => {}
    }
}

/// An action of an enchantment in `slot` on the mob, or of what another holds or wears, `by`:
/// what it does to it, or, for what happens in the world where it is, leaves to its section.
pub fn act(
    rules: &Rules,
    mob: &mut NativeMob,
    slot: Option<Slot>,
    by: Option<&Attacker>,
    action: enchant::Action,
    events: &mut Vec<Event>,
) {
    match action {
        enchant::Action::Ignite(seconds) => ignite(
            rules,
            mob,
            (super::living::f(f64::from(seconds) * 20.0)).floor() as i64,
        ),
        enchant::Action::MobEffect {
            effect,
            ticks,
            amplifier,
        } => {
            if let Some(id) = rules.facts.effects.id(&effect) {
                super::living::effects::add(
                    &mut mob.body.mob.living.effects,
                    id as i32,
                    super::model::Rung {
                        ticks,
                        amplifier: amplifier.clamp(0, 255) as u8,
                        ambient: false,
                        particles: true,
                        icon: true,
                    },
                );
            }
        }
        enchant::Action::Damage(amount, damage_type) => {
            if let Some(source) = rules.facts.damage_types.id(&damage_type) {
                let mut hit = Hit::new(source, amount as f64);
                hit.attacker = by.cloned();
                hit.direct = by.cloned();
                events.extend(match by {
                    Some(_) => hit_body(rules, mob, &hit).0,
                    None => hurt_mob(rules, mob, source, amount as f64).0,
                });
            }
        }
        enchant::Action::ItemDamage(n) => {
            if let Some(slot) = slot {
                wear_piece(rules, mob, slot, n);
            }
        }
        // Only players hunger.
        enchant::Action::Exhaustion(_) => {}
        enchant::Action::AddModifier(attribute, id, amount, operation) => spawn::add_modifier(
            &mut mob.body.mob,
            &attribute,
            &id,
            f64::from(amount),
            operation.into(),
        ),
        enchant::Action::RemoveModifier(attribute, id) => {
            let entry = mob.body.mob.attributes.entry(&attribute);
            entry.modifiers.retain(|m| m.id != id);
        }
        action => {
            let by = by.map_or(NIL, Attacker::value);
            let done = Value::tuple([action.value(), Value::vec3(mob.position), by]);
            mob.body.mob.enchanted.push(done);
        }
    }
}

/// `LivingEntity.igniteForTicks`
pub fn ignite(rules: &Rules, mob: &mut NativeMob, ticks: i64) {
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return;
    };
    let factor = living_mob::value(
        rules.living,
        rules.facts,
        ty,
        &mob.body.mob,
        rules.living.attributes.burning_time,
    );
    let fire = &mut mob.body.mob.living.fire_ticks;
    *fire = super::living::burning::ignite_ticks(*fire, ticks, factor, false);
}

/// `Combat.hurt_mob/5`: a hit without attacker from the mob's own vitals
/// (falls, fire, drowning): its events and whether it hurt. None of
/// vanilla's of this kind pushes it (`#no_knockback`).
pub fn hurt_mob(
    rules: &Rules,
    mob: &mut NativeMob,
    source: u16,
    amount: f64,
) -> (Vec<Event>, bool) {
    let hit = Hit::new(source, amount);
    match hurt_body(rules, mob, None, &hit) {
        None => {
            stir(rules, mob, &hit);
            repelled(rules, mob, &hit);
            (Vec::new(), false)
        }
        Some((events, outcome)) => (events, !outcome.turned),
    }
}

/// `Combat.hit_body/3`: a hit that lands mid-tick (a mob's melee on a mob):
/// its events and whether it hurt; an ignored hit only stirs it.
pub fn hit_body(rules: &Rules, mob: &mut NativeMob, hit: &Hit) -> (Vec<Event>, bool) {
    let position = mob.position;
    match hurt_body(rules, mob, Some(position), hit) {
        None => {
            stir(rules, mob, hit);
            repelled(rules, mob, hit);
            (Vec::new(), false)
        }
        Some((events, outcome)) => (events, !outcome.turned),
    }
}

/// `Combat.hurt_body/3`: `hurtServer` on a mob at `at` (none where no
/// one deals the damage from anywhere): its events and outcome, or None (nothing
/// changed) when it is ignored.
pub fn hurt_body(
    rules: &Rules,
    mob: &mut NativeMob,
    at: Option<[f64; 3]>,
    hit: &Hit,
) -> Option<(Vec<Event>, Outcome)> {
    let ty = rules.of(&mob.body.entity_type)?;
    let family = rules.family(ty);
    if let Some(own) = family.own_hurt(rules, mob, hit) {
        return own;
    }
    let taken = family.taken(&mob.body, hit);
    let hit = taken.as_ref().unwrap_or(hit);
    let untouchable = family.untouchable(rules, &mob.body, hit);
    if !untouchable && living_mob::stirs(rules.living, ty, &mob.body.mob, hit.source) {
        family.struck(rules, &mut mob.body, hit);
    }
    let mut replaced = if untouchable {
        None
    } else {
        family.before_hurt(&mob.body, hit)
    };
    let uuid = mob.uuid;
    let position = mob.position;
    let body: &mut Body = match replaced.as_mut() {
        Some(b) => b,
        None => &mut mob.body,
    };
    let knocks = family.knockback(body);
    let health_before = body.mob.living.health.value;

    let mut events = Vec::new();
    let outcome = if untouchable || family.ignores_with(rules, body, hit) {
        None
    } else {
        let absorbs = family.absorbs(rules, body, hit.source);
        let mut wear =
            |mob: &mut Mob, damage| family.armor_hurt(rules, mob, &uuid, damage, &mut events);
        living_mob::hurt(
            rules.living,
            rules.facts,
            ty,
            &mut body.mob,
            body.on_ground,
            hit,
            if absorbs {
                living_mob::Guard::Absorbs
            } else {
                living_mob::Guard::Wears(&mut wear)
            },
        )
    };
    let Some(mut outcome) = outcome else {
        if family.admits_ignored(body, hit) {
            if let Some(b) = replaced {
                mob.body = b;
            }
            return Some((
                Vec::new(),
                Outcome {
                    full: false,
                    died: false,
                    saved: false,
                    spared: Spared::default(),
                    absorbed: None,
                    turned: false,
                },
            ));
        }
        return None;
    };

    if let Some(damage) = outcome.absorbed {
        family.absorbed(rules, body, &uuid, position, damage, &mut events);
    }
    if living_mob::alive(&body.mob) && !outcome.saved && outcome.absorbed.is_none() {
        family.landed(rules, body, &uuid, hit, &mut events);
    }
    family.damage_result(body, health_before, &mut outcome);
    let source = hit.source;
    let mut sounds = sounds(rules, ty, family, body);
    if family.absorbs(rules, body, source)
        && let Some(SoundRef::Name(name)) = family.armor_sound()
    {
        sounds.hurt = rules.facts.sounds.id(&name).map(SoundRef::Id);
    }
    if let Some(mind) = body.mob.ai.as_mut() {
        rules.mind.hurt(mind, anger(rules, ty.id, hit), source);
    }

    if outcome.full {
        events.push(Event::Damage {
            source,
            cause: hit.attacker.as_ref().map(|a| a.entity_id),
            direct: hit.direct.as_ref().map(|a| a.entity_id),
        });
        if knocks && !rules.living.is(source, tag::NO_KNOCKBACK) {
            let direction = hit.direction.unwrap_or_else(|| away(at, hit.position));
            let blow = Knock {
                power: DEFAULT_KNOCKBACK,
                direction,
                effect: false,
            };
            knock_back(rules, body, position, hit, blow, &mut events);
        }
    }
    if outcome.saved {
        // `checkTotemDeathProtection` after the damage event: the hand's
        // protection is spent, its effects drawn on the mob's random, and
        // event 35 plays the totem; neither hurt nor death sound.
        let found = living_mob::death_protection(rules.living, rules.facts, &body.mob, source);
        if let Some((slot, protection)) = found {
            random(&mut body.mob, &uuid);
            let mut mind = body.mob.ai.take();
            let draw = || mind.as_mut().map_or(0.0, |m| m.random.float());
            living_mob::spend_protection(rules.facts, ty, &mut body.mob, slot, &protection, draw);
            body.mob.ai = mind;
        }
        events.push(Event::Entity(35));
    } else if outcome.died && outcome.full {
        if let Some(sound) = sound(rules, ty, family, body, &uuid, &sounds, SoundKind::Death) {
            events.push(sound);
        }
        pricked(rules, source, &mut events);
        events.push(Event::Entity(3));
    } else if outcome.died {
        events.push(Event::Entity(3));
    } else if outcome.full {
        if rules.living.is(source, tag::NO_HURT_SOUND) {
            quiet(rules, ty, family, body);
        } else if let Some(sound) = sound(rules, ty, family, body, &uuid, &sounds, SoundKind::Hurt)
        {
            events.push(sound);
        }
        pricked(rules, source, &mut events);
    }
    follow_up(rules, body, position, hit, &mut events);
    // `InfestedMobEffect.onMobHurt`: silverfish from the middle of its box,
    // which its owner spawns.
    if body
        .mob
        .living
        .effects
        .get(rules.living.effects.infested)
        .is_some()
    {
        let (pitch, yaw) = (body.pitch, body.yaw);
        let velocities = super::living::removal::infested(random(&mut body.mob, &uuid), pitch, yaw);
        if !velocities.is_empty() {
            let [_, height, _] = super::living::body::dimensions(rules, ty, body);
            let at = [
                position[0],
                position[1] + f64::from(height as f32) / 2.0,
                position[2],
            ];
            for v in velocities {
                body.mob.spawns.push(Value::tuple([
                    Value::Binary(b"minecraft:silverfish".to_vec()),
                    Value::vec3(at),
                    Value::Map(Map::from_atoms([
                        ("velocity", Value::vec3(v)),
                        ("hurt_sound", Value::bool(true)),
                    ])),
                ]));
            }
        }
    }
    if outcome.died {
        died(rules, ty, family, body, &uuid, Some(hit));
    }
    if outcome.absorbed.is_none() {
        family.hurt_with(rules, body, position, hit, &mut events);
    }
    events.extend(family.hurt_events_with(rules, body, health_before));
    if let Some(b) = replaced {
        mob.body = b;
    }
    Some((events, outcome))
}

/// `makeSound` of `name` at its volume and voice, as a hurt's its ambient
/// timer anew.
pub fn voice(
    rules: &Rules,
    ty: Type,
    body: &mut Body,
    uuid: &[u8; 16],
    name: &str,
    which: SoundKind,
) -> Option<Event> {
    let family = rules.family(ty);
    let mut sounds = sounds(rules, ty, family, body);
    let own = rules.facts.sounds.id(name).map(SoundRef::Id);
    (sounds.hurt, sounds.death) = (own.clone(), own);
    sound(rules, ty, family, body, uuid, &sounds, which)
}

/// `stir/2`: a hurt past the first checks restarts the idle time.
fn stir(rules: &Rules, mob: &mut NativeMob, hit: &Hit) {
    if rules
        .of(&mob.body.entity_type)
        .is_some_and(|ty| rules.family(ty).unstirred(&mob.body))
    {
        return;
    }
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return;
    };
    if living_mob::stirs(rules.living, ty, &mob.body.mob, hit.source)
        && !rules.family(ty).untouchable(rules, &mob.body, hit)
        && let Some(mind) = mob.body.mob.ai.as_mut()
    {
        rules.mind.stir(mind);
    }
}

fn repelled(rules: &Rules, mob: &mut NativeMob, hit: &Hit) {
    if let Some(ty) = rules.of(&mob.body.entity_type) {
        rules.family(ty).repelled(&mut mob.body, hit);
    }
}

/// `LivingEntity.knockback` of `hit` on a body at `position`: its family's
/// own, or everyone's.
pub fn knock_back(
    rules: &Rules,
    body: &mut Body,
    position: [f64; 3],
    hit: &Hit,
    blow: Knock,
    events: &mut Vec<Event>,
) {
    let Some(ty) = rules.of(&body.entity_type) else {
        return;
    };
    let family = rules.family(ty);
    if !family.knocked(rules, body, position, hit, blow, events) {
        knock(rules, ty, family, body, blow.power, blow.direction);
    }
}

/// What the attacker adds to a hit that landed: its extra knockback, an
/// arrow's Punch, a throw up and the effects the hit gives.
pub fn follow_up(
    rules: &Rules,
    body: &mut Body,
    position: [f64; 3],
    hit: &Hit,
    events: &mut Vec<Event>,
) {
    let Some(ty) = rules.of(&body.entity_type) else {
        return;
    };
    if let Some((power, direction)) = hit.extra_knockback {
        let blow = Knock {
            power,
            direction,
            effect: !hit.sweep,
        };
        if power > 0.0 {
            knock_back(rules, body, position, hit, blow, events);
        }
    }
    // `AbstractArrow.doKnockback`: along the arrow's horizontal motion,
    // its Punch times 0.6 less the knockback resistance, and up 0.1.
    if let Some((power, [ax, az])) = hit.punch.filter(|_| !rules.family(ty).braced(body)) {
        let resistance = living_mob::value(
            rules.living,
            rules.facts,
            ty,
            &body.mob,
            rules.living.attributes.knockback_resistance,
        );
        let length = (ax * ax + az * az).sqrt();
        if length >= 1.0e-4 {
            let scale = power * 0.6 * super::living::emax(0.0, 1.0 - resistance) / length;
            body.velocity[0] += ax * scale;
            body.velocity[1] += 0.1;
            body.velocity[2] += az * scale;
        }
    }
    if let Some(lift) = hit.lift {
        let resistance = living_mob::value(
            rules.living,
            rules.facts,
            ty,
            &body.mob,
            rules.living.attributes.knockback_resistance,
        );
        body.velocity[1] += lift * super::living::emax(0.0, 1.0 - resistance);
    }
    if let (Some((power, drawn)), Some(from)) = (hit.throw, hit.position) {
        let power = power - resistance_of(rules, ty, body);
        if power > 0.0 {
            add(&mut body.velocity, drawn.push(power, from, position));
        }
    }
    // `doPostHurtEffects` and a melee's own (`WitherSkeleton.doHurtTarget`):
    // a hit that lands adds its effect, even a killing one.
    for &(id, rung) in &hit.effects {
        living_mob::add_effect(rules.facts, ty.id, &mut body.mob, id, rung);
    }
}

/// What `HoglinBase.throwTarget` draws from the level's random: `nextInt(21)`
/// and two floats.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Throw(pub i32, pub f32, pub f32);

impl Throw {
    /// The push at `power`: away from the thrower and turned a whole number
    /// of radians, and up.
    pub fn push(self, power: f64, from: [f64; 3], to: [f64; 3]) -> [f64; 3] {
        let Throw(n, r, g) = self;
        let (xd, zd) = (to[0] - from[0], to[2] - from[2]);
        let angle = (n - 10) as f32;
        let horizontal = power * (r * 0.5 + 0.2) as f64;
        let length = (xd * xd + zd * zd).sqrt();
        let (x, z) = if length < 1.0e-5 {
            (0.0, 0.0)
        } else {
            (xd / length * horizontal, zd / length * horizontal)
        };
        let (cos, sin) = (
            super::ai::fmath::cos(angle as f64),
            super::ai::fmath::sin(angle as f64),
        );
        [x * cos + z * sin, power * g as f64 * 0.5, z * cos - x * sin]
    }
}

fn add(velocity: &mut [f64; 3], push: [f64; 3]) {
    for (v, by) in velocity.iter_mut().zip(push) {
        *v += by;
    }
}

fn resistance_of(rules: &Rules, ty: Type, body: &Body) -> f64 {
    living_mob::value(
        rules.living,
        rules.facts,
        ty,
        &body.mob,
        rules.living.attributes.knockback_resistance,
    )
}

/// `HoglinBase.throwTarget` on a mob just hurt: nothing is drawn where its
/// resistance leaves no power.
pub fn throw_target(
    rules: &Rules,
    mob: &mut NativeMob,
    from: [f64; 3],
    power: f64,
    draw: impl FnOnce() -> Throw,
) {
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return;
    };
    let power = power - resistance_of(rules, ty, &mob.body);
    if power > 0.0 {
        add(
            &mut mob.body.velocity,
            draw().push(power, from, mob.position),
        );
    }
}

/// `Combat.knockback/4`: an attack's extra knockback along the attacker's
/// facing.
pub fn knockback(rules: &Rules, mob: &mut NativeMob, power: f64, direction: [f64; 2]) {
    if let Some(ty) = rules.of(&mob.body.entity_type) {
        knock(rules, ty, rules.family(ty), &mut mob.body, power, direction);
    }
}

fn knock(
    rules: &Rules,
    ty: Type,
    family: &dyn Family,
    body: &mut Body,
    power: f64,
    direction: [f64; 2],
) {
    if family.knockback(body) {
        let resistance = living_mob::value(
            rules.living,
            rules.facts,
            ty,
            &body.mob,
            rules.living.attributes.knockback_resistance,
        );
        let mind = &mut body.mob.ai;
        let draw = || {
            mind.as_mut()
                .map_or_else(super::living::math_random, |m| m.random.double())
        };
        let (velocity, on_ground) = (body.velocity, body.on_ground);
        body.velocity = melee::knockback(velocity, on_ground, power, direction, resistance, draw);
    }
}

/// `dealDefaultKnockback`: from the source position toward the mob.
pub fn away(at: Option<[f64; 3]>, position: Option<[f64; 3]>) -> [f64; 2] {
    match (at, position) {
        (Some(e), Some(s)) => [s[0] - e[0], s[2] - e[2]],
        _ => [0.0, 0.0],
    }
}

/// What angers the mob (`resolveMobResponsibleForDamage`).
fn anger(rules: &Rules, ty: u16, hit: &Hit) -> Option<Ref> {
    let attacker = hit.attacker.as_ref()?;
    if !rules.living.angers(hit.source, ty) {
        return None;
    }
    Some(attacker.reference())
}

/// A type's hurt and death sounds at its volume (`sounds/1`).
struct Sounds {
    hurt: Option<SoundRef>,
    death: Option<SoundRef>,
    source: i32,
    volume: f64,
}

/// `playSecondaryHurtSound`: Thorns prick, a hostile sound from any mob.
fn pricked(rules: &Rules, source: u16, events: &mut Vec<Event>) {
    if source == rules.living.damage.thorns {
        events.push(Event::Sound {
            sound: SoundRef::Name("minecraft:enchant.thorns.hit".into()),
            source: 5,
            volume: 1.0,
            pitch: 1.0,
        });
    }
}

fn sounds(rules: &Rules, ty: Type, family: &dyn Family, body: &Body) -> Sounds {
    let facts = rules.facts.combat.mob_sounds(ty.id);
    let volume = rules.facts.ai.mob(ty.id).map_or(1.0, |m| m.volume);
    let volume = family.volume(body, volume);
    let own = |which| {
        family.sound(body, which).map(|s| match s {
            SoundRef::Name(name) => SoundRef::Id(rules.facts.sounds.id(&name).unwrap_or(-1)),
            id => id,
        })
    };
    Sounds {
        hurt: own(SoundKind::Hurt).or_else(|| facts.hurt.clone().map(SoundRef::Name)),
        death: own(SoundKind::Death).or_else(|| facts.death.clone().map(SoundRef::Name)),
        source: facts.source,
        volume,
    }
}

/// `Mob.resetAmbientSoundTime`: a hurt mob is a while without an ambient sound.
fn quiet(rules: &Rules, ty: Type, family: &dyn Family, body: &mut Body) {
    let interval = rules.facts.ai.mob(ty.id).map(|m| m.ambient_interval);
    if let Some(interval) = interval.or_else(|| family.ambient_interval()) {
        let interval = family.ambient_wait(body, interval);
        if let Some(mind) = body.mob.ai.as_mut() {
            rules.mind.hurt_sound(mind, interval);
        }
    }
}

/// `makeSound` of its hurt or death: its voice from its random where it has
/// the sound (a hurt also restarts its ambient timer).
fn sound(
    rules: &Rules,
    ty: Type,
    family: &dyn Family,
    body: &mut Body,
    uuid: &[u8; 16],
    sounds: &Sounds,
    which: SoundKind,
) -> Option<Event> {
    if which == SoundKind::Hurt {
        quiet(rules, ty, family, body);
    }
    let sound = match which {
        SoundKind::Hurt => sounds.hurt.clone(),
        SoundKind::Death => sounds.death.clone(),
    }
    .filter(|sound| *sound != SoundRef::Id(-1))?;
    let base = family.voice(body);
    let scale = family.voice_scale(body);
    let pitch = if family.even_voice() {
        1.0
    } else {
        random(&mut body.mob, uuid).voice_pitch(base) * scale
    };
    Some(Event::Sound {
        sound,
        source: sounds.source,
        volume: sounds.volume,
        pitch: pitch as f64,
    })
}

/// The hurt of a goat's ram (`RamTarget.tick`): its attack damage, from a
/// source that angers no one.
pub fn ram_hit(rules: &Rules, mob: &NativeMob, entity_id: i32, amount: f64) -> Option<Hit> {
    let id = "minecraft:mob_attack_no_aggro";
    let source = rules.facts.damage_types.id(id)?;
    let goat = Attacker::of(mob, entity_id);
    Some(Hit {
        attacker: Some(goat.clone()),
        direct: Some(goat),
        position: Some(mob.position),
        ..Hit::new(source, amount)
    })
}

/// `Mob.doHurtTarget`'s hit of `mob` (network id `entity_id`) on a target
/// of entity type `target`: its attack damage after its weapon's
/// enchantments, its knockback along its facing, the death message's
/// killer, from its position. None for a dead mob.
pub fn mob_hit(rules: &Rules, mob: &NativeMob, entity_id: i32, target: u16) -> Option<Hit> {
    mob_blow(rules, mob, entity_id, target, None)
}

/// `mob_hit` with a blow of `damage` before its weapon's enchantments (a
/// charge's), or as hard as it attacks.
pub fn mob_blow(
    rules: &Rules,
    mob: &NativeMob,
    entity_id: i32,
    target: u16,
    damage: Option<f64>,
) -> Option<Hit> {
    let body = &mob.body;
    if !living_mob::alive(&body.mob) {
        return None;
    }
    let ty = rules.of(&body.entity_type)?;
    let weapon = body.mob.equipment.get(Slot::Mainhand);
    let levels = weapon.map(enchantments::levels).unwrap_or_default();
    let a = &rules.living.attributes;
    let value = |name| {
        f(living_mob::value(
            rules.living,
            rules.facts,
            ty,
            &body.mob,
            name,
        ))
    };
    let damage = damage.unwrap_or_else(|| value(a.attack_damage));
    let base_knockback = f(living_mob::value(
        rules.living,
        rules.facts,
        ty,
        &body.mob,
        a.attack_knockback,
    ));
    let source = weapon
        .and_then(items::item_id)
        .and_then(|id| rules.living.item(id).damage_type)
        .or_else(|| rules.family(ty).strikes_with())
        .unwrap_or(rules.living.damage.mob_attack);
    let attacker = Attacker {
        creative: false,
        uuid: mob.uuid,
        entity_id,
        player: false,
        entity_type: body.entity_type.clone(),
        mainhand: weapon.cloned(),
        luck: 0.0,
        owner: rules.family(ty).credit(body),
        properties: rules.family(ty).loot_properties(body),
    };
    let seen = enchanted::plain(ty, &body.mob, body.on_ground);
    let parties = Parties {
        this: Some(enchant::EntityView {
            type_id: target,
            ..Default::default()
        }),
        attacker: Some(seen.clone()),
        direct: Some(seen.clone()),
        damage: Some((source, true)),
        thundering: false,
    };
    let enchanted = |hook, value| {
        enchantments::weapon(rules.living, rules.facts, hook, &levels, &parties, value)
    };
    let amount = enchanted(enchant::ValueHook::Damage, damage);
    let knockback = f(enchanted(enchant::ValueHook::Knockback, base_knockback) / 2.0);
    let killer = Value::tuple([
        Value::atom("compound"),
        Value::Map(
            Map::from_pairs(vec![(
                Value::Binary(b"translate".to_vec()),
                Value::tuple([
                    Value::atom("string"),
                    Value::Binary(ty.facts.description.as_bytes().to_vec()),
                ]),
            )])
            .expect("one key"),
        ),
    ]);
    Some(Hit {
        source,
        amount,
        attacker: Some(attacker.clone()),
        direct: Some(attacker),
        position: Some(mob.position),
        post_attack: true,
        punch: None,
        seen: Some(Box::new(seen)),
        weather: (false, false),
        direction: None,
        extra_knockback: Some((knockback, melee::facing(body.yaw))),
        lift: None,
        throw: None,
        bypass_immunity: false,
        killer: Some(killer),
        dragon_part: None,
        effects: Vec::new(),
        stab: None,
        stand: None,
        aim: Some(Aim {
            eye: {
                let [_, _, eye] = super::living::body::dimensions(rules, ty, body);
                let [x, y, z] = mob.position;
                [x, y + eye, z]
            },
            look: super::ai::fmath::view_vector(body.pitch, body.yaw),
            feet: mob.position,
        }),
        burning: false,
        sweep: false,
    })
}

/// The killing damage as loot reads it (`damage_source_properties`).
#[derive(Clone, Debug, PartialEq)]
pub struct DeathSource {
    /// Its type's tags, namespaced.
    pub tags: Vec<String>,
    pub direct: Option<String>,
    pub source: Option<String>,
    pub is_direct: bool,
    /// The causing entity's `Attacker::properties`.
    pub properties: Vec<(String, String)>,
}

/// An attacker's main hand as a death keeps it: `:none` without an
/// attacker, else its stack (or nil).
#[derive(Clone, Debug, PartialEq)]
pub enum Mainhand {
    NoAttacker,
    Stack(Option<Value>),
}

/// What the owner drops for a death (`Mob.death`: `dropAllDeathLoot`).
#[derive(Clone, Debug, PartialEq)]
pub struct Death {
    pub entity_type: String,
    pub loot_table: Option<String>,
    pub on_fire: bool,
    pub baby: bool,
    pub killed_by_player: bool,
    pub attacker: Mainhand,
    pub direct_attacker: Mainhand,
    pub attacker_type: Option<String>,
    pub direct_attacker_type: Option<String>,
    pub properties: Vec<(String, String)>,
    /// None for a death without a hit (`/kill`).
    pub source: Option<DeathSource>,
    pub experience: i32,
    /// What a sculk catalyst makes of it, whoever killed it (VMC-051e,
    /// `CatalystListener`).
    pub charge: i32,
    /// Its equipment as it fell, then its family's own drops.
    pub equipment: Vec<Value>,
    /// What it carried (`Family::carried`), whatever the rules say.
    pub carried: Vec<Value>,
    /// The killing player's luck (`withLuck`), 0 without one.
    pub luck: f64,
    /// The mob that died, and the player its kill counts for
    /// (`getKillCredit`), for the scoreboard (VMC-052b).
    pub uuid: [u8; 16],
    pub killer: Option<[u8; 16]>,
    /// Who hurt it last, where no player's memory counts (`getKillCredit`'s
    /// `lastHurtByMob`).
    pub foe: Option<[u8; 16]>,
    /// The player whose damage it died of (`Entity.killedEntity`).
    pub slayer: Option<[u8; 16]>,
    /// Whom its death is told to (a tame animal's owner), and what of it.
    pub mourner: Option<Value>,
}

fn binary(s: &str) -> Value {
    Value::Binary(s.as_bytes().to_vec())
}

fn pairs(list: &[(String, String)]) -> Value {
    Value::List(
        list.iter()
            .map(|(k, v)| Value::tuple([binary(k), binary(v)]))
            .collect(),
    )
}

fn opt_binary(s: &Option<String>) -> Value {
    s.as_deref().map_or(NIL, binary)
}

impl Mainhand {
    fn of(attacker: Option<&Attacker>) -> Mainhand {
        match attacker {
            None => Mainhand::NoAttacker,
            Some(a) => Mainhand::Stack(a.mainhand.clone()),
        }
    }

    fn to_value(&self) -> Value {
        match self {
            Mainhand::NoAttacker => Value::atom("none"),
            Mainhand::Stack(stack) => stack.clone().unwrap_or(NIL),
        }
    }

    /// The loot context's main-hand enchantments (none without attacker).
    fn levels(&self) -> Option<Vec<(String, i32)>> {
        match self {
            Mainhand::NoAttacker => None,
            Mainhand::Stack(None) => Some(Vec::new()),
            Mainhand::Stack(Some(stack)) => Some(
                items::enchantments(stack)
                    .into_iter()
                    .map(|(n, l)| (n.to_owned(), l as i32))
                    .collect(),
            ),
        }
    }
}

impl Death {
    /// The death as the Elixir's `Mob.death` term holds it.
    pub fn to_value(&self) -> Value {
        let source = match &self.source {
            None => NIL,
            Some(s) => Value::Map(Map::from_atoms([
                (
                    "tags",
                    Value::List(s.tags.iter().map(|t| binary(t)).collect()),
                ),
                ("direct", opt_binary(&s.direct)),
                ("source", opt_binary(&s.source)),
                ("is_direct", Value::bool(s.is_direct)),
                ("properties", pairs(&s.properties)),
            ])),
        };
        let loot = Map::from_atoms([
            ("on_fire", Value::bool(self.on_fire)),
            ("baby", Value::bool(self.baby)),
            ("vehicle", NIL),
            ("killed_by_player", Value::bool(self.killed_by_player)),
            ("attacker", self.attacker.to_value()),
            ("direct_attacker", self.direct_attacker.to_value()),
            ("attacker_type", opt_binary(&self.attacker_type)),
            (
                "direct_attacker_type",
                opt_binary(&self.direct_attacker_type),
            ),
            ("properties", pairs(&self.properties)),
            ("source", source),
        ]);
        let mut death = Map::from_atoms([
            ("type", binary(&self.entity_type)),
            ("loot_table", opt_binary(&self.loot_table)),
            ("loot", Value::Map(loot)),
            ("experience", Value::Int(self.experience as i64)),
            ("charge", Value::Int(self.charge as i64)),
            ("equipment", Value::List(self.equipment.clone())),
            ("luck", Value::Float(self.luck)),
            ("uuid", Value::Binary(self.uuid.to_vec())),
            (
                "killer",
                Value::or_nil(self.killer, |uuid| Value::Binary(uuid.to_vec())),
            ),
            (
                "slayer",
                Value::or_nil(self.slayer, |uuid| Value::Binary(uuid.to_vec())),
            ),
        ]);
        if let Some(foe) = &self.foe {
            death.insert_atom("foe", Value::Binary(foe.to_vec()));
        }
        if let Some(mourner) = &self.mourner {
            death.insert_atom("mourner", mourner.clone());
        }
        if !self.carried.is_empty() {
            death.insert_atom("carried", Value::List(self.carried.clone()));
        }
        Value::Map(death)
    }

    /// The loot table's view of it (`Loot.entity_drops/5`'s conversion).
    pub fn loot(&self) -> crate::loot::Death {
        crate::loot::Death {
            entity_type: Some(self.entity_type.clone()),
            on_fire: self.on_fire,
            baby: self.baby,
            vehicle: None,
            killed_by_player: self.killed_by_player,
            attacker: self.attacker.levels(),
            direct_attacker: self.direct_attacker.levels(),
            attacker_type: self.attacker_type.clone(),
            direct_attacker_type: self.direct_attacker_type.clone(),
            properties: self.properties.clone(),
            source: self.source.as_ref().map(|s| crate::loot::DamageInfo {
                tags: s.tags.clone(),
                direct: s.direct.clone(),
                source: s.source.clone(),
                is_direct: s.is_direct,
                source_properties: s.properties.clone(),
            }),
        }
    }
}

fn entity_type(attacker: Option<&Attacker>) -> Option<String> {
    attacker.map(|a| {
        if a.player {
            "minecraft:player".to_owned()
        } else {
            a.entity_type.clone()
        }
    })
}

/// `AgeableMob.isBaby` as a death reads it: data with a negative `age`.
fn baby(body: &Body) -> bool {
    body.data.age().is_some_and(|age| age < 0)
}

/// `Combat.died/2`: a mob that died of `hit` (None: `/kill`) carries what
/// its owner drops (`mob.death`, its `Death` term).
pub fn died(
    rules: &Rules,
    ty: Type,
    family: &dyn Family,
    body: &mut Body,
    uuid: &[u8; 16],
    hit: Option<&Hit>,
) {
    family.dies(body);
    // `Raider.die` (VMC-044e1): a player's kill names a hero of its raid.
    let slayer = hit
        .and_then(|h| h.attacker.as_ref())
        .filter(|a| a.player)
        .map(|a| a.uuid);
    super::illagers::raider::died(&mut body.data, slayer.as_ref());
    // Its loot table reads the mob before its equipment comes off
    // (`dropAllDeathLoot`): a captain is one by the banner on its head.
    let properties = family.loot_properties(body);
    let mut equipment = family.lets_go(body);
    if family.mob() {
        equipment.extend(equipment_drops(rules, body, uuid, hit));
    }
    equipment.extend(family.death_drops(body));
    let carried = family.carried(body);
    let mob = &body.mob;
    let killed_by_player = mob.player_memory > 0;
    let attacker = hit.and_then(|h| h.attacker.as_ref());
    let direct = hit.and_then(|h| h.direct.as_ref());
    let source = hit.map(|h| DeathSource {
        tags: rules.living.tags_of(h.source).to_vec(),
        direct: direct.map(|d| d.entity_type.clone()),
        source: attacker.map(|a| a.entity_type.clone()),
        is_direct: matches!((direct, attacker), (Some(d), Some(a)) if d.uuid == a.uuid),
        properties: attacker.map(|a| a.properties.clone()).unwrap_or_default(),
    });
    let death = Death {
        entity_type: body.entity_type.clone(),
        loot_table: ty.facts.loot_table.clone(),
        on_fire: mob.living.fire_ticks > 0 && !ty.facts.fire_immune,
        baby: baby(body),
        killed_by_player,
        attacker: Mainhand::of(attacker),
        direct_attacker: Mainhand::of(direct),
        attacker_type: entity_type(attacker),
        direct_attacker_type: entity_type(direct),
        properties,
        source,
        experience: 0,
        charge: 0,
        equipment,
        carried,
        luck: attacker.filter(|a| a.player).map_or(0.0, |a| a.luck),
        uuid: *uuid,
        killer: mob.hurt_by_player.filter(|_| killed_by_player),
        foe: super::publish::attacker(mob).filter(|_| !killed_by_player),
        slayer,
        mourner: family
            .credit(body)
            .map(|owner| mourner(rules, body, owner, hit)),
    };
    let (experience, charge) = if baby(body) {
        (0, 0)
    } else if killed_by_player {
        let experience = experience(rules, ty, family, body, uuid);
        (experience, experience)
    } else {
        // Vanilla draws it only for a catalyst: its random stays as it was.
        let mind = body.mob.ai.clone();
        let charge = experience(rules, ty, family, body, uuid);
        body.mob.ai = mind;
        (0, charge)
    };
    body.mob.death = Some(
        Death {
            experience,
            charge,
            ..death
        }
        .to_value(),
    );
}

/// What a tame body's death message names, for its `owner`: `%{owner, name,
/// source, killer: %{player, type, uuid, name} | nil}`.
fn mourner(rules: &Rules, body: &Body, owner: [u8; 16], hit: Option<&Hit>) -> Value {
    let source = hit.map_or(NIL, |h| {
        let name = &rules.facts.damage_types.types[h.source as usize].name;
        Value::Atom(Atom::new(name.strip_prefix("minecraft:").unwrap_or(name)))
    });
    let killer = hit.and_then(|h| Some((h.attacker.as_ref()?, h.killer.as_ref())));
    Value::Map(Map::from_atoms([
        ("owner", Value::Binary(owner.to_vec())),
        ("name", body.custom_name.clone().unwrap_or(NIL)),
        ("source", source),
        (
            "killer",
            Value::or_nil(killer, |(a, name)| {
                Value::Map(Map::from_atoms([
                    ("player", Value::bool(a.player)),
                    ("type", binary(&a.entity_type)),
                    ("uuid", Value::Binary(a.uuid.to_vec())),
                    ("name", name.cloned().unwrap_or(NIL)),
                    ("weapon", a.mainhand.clone().unwrap_or(NIL)),
                ]))
            }),
        ),
    ]))
}

/// `Mob.dropCustomDeathLoot`: each slot's item by its drop chance (Looting
/// on a player's weapon adds a hundredth a level), from the mob's random;
/// only a player's kill drops what is not kept unworn, and such an item
/// drops worn. Curses of vanishing never drop.
pub fn equipment_drops(
    rules: &Rules,
    body: &mut Body,
    uuid: &[u8; 16],
    hit: Option<&Hit>,
) -> Vec<Value> {
    let killed_by_player = body.mob.player_memory > 0;
    let looting = hit
        .and_then(|h| h.attacker.as_ref())
        .filter(|a| a.player)
        .and_then(|a| a.mainhand.as_ref())
        .and_then(|s| items::enchantment(s, "minecraft:looting"))
        .unwrap_or(0);
    let mut drops = Vec::new();
    for slot in Slot::ALL {
        let chance = living_mob::drop_chance(rules.living, &body.mob, slot);
        let Some(stack) = body.mob.equipment.get(slot) else {
            continue;
        };
        if chance == 0.0 {
            continue;
        }
        let preserve = chance > 1.0;
        let chance = if looting > 0 {
            f(chance + 0.01 * looting as f64)
        } else {
            chance
        };
        let vanishing = items::enchantment(stack, "minecraft:vanishing_curse").is_some();
        if vanishing || !(killed_by_player || preserve) {
            continue;
        }
        let stack = stack.clone();
        let draw = random(&mut body.mob, uuid).float();
        if (draw as f64) < chance {
            let stack = if preserve {
                stack
            } else {
                worn(rules, &mut body.mob, uuid, stack)
            };
            body.mob.equipment.set(slot, None);
            // `spawnAtLocation`: nothing comes of a broken one.
            drops.extend((!broken(rules, &stack)).then_some(stack));
        }
    }
    drops
}

/// The damage `stack` can take, if any (`isDamageableItem`).
fn durability(rules: &Rules, stack: &Value) -> Option<i64> {
    let max = items::component(stack, "minecraft:max_damage")
        .and_then(Value::as_int)
        .or_else(|| items::item_id(stack).and_then(|id| rules.living.item(id).max_damage));
    let unbreakable = items::component(stack, "minecraft:unbreakable").is_some();
    max.filter(|&m| m > 0 && !unbreakable)
}

/// `ItemStack.isBroken`.
fn broken(rules: &Rules, stack: &Value) -> bool {
    let damage = items::component(stack, "minecraft:damage").and_then(Value::as_int);
    durability(rules, stack).is_some_and(|max| damage.unwrap_or(0) >= max)
}

/// A damageable item that drops off a dead mob is badly worn.
fn worn(rules: &Rules, mob: &mut super::model::Mob, uuid: &[u8; 16], mut stack: Value) -> Value {
    if let Some(max) = durability(rules, &stack) {
        let r = random(mob, uuid);
        let inner = r.int((max - 3).max(1) as i32);
        let outer = r.int(1 + inner);
        items::put_component(
            &mut stack,
            "minecraft:damage",
            Value::Int(max - outer as i64),
        );
    }
    stack
}

/// `getBaseExperienceReward`: a chicken jockey's 10, a family's own, an
/// animal's one to three from its random, else the type's reward.
fn experience(
    rules: &Rules,
    ty: Type,
    family: &dyn Family,
    body: &mut Body,
    uuid: &[u8; 16],
) -> i32 {
    if body.entity_type == "minecraft:chicken"
        && body.data.get("jockey") == Some(&super::term::TRUE)
    {
        return 10;
    }
    if let Some(xp) = family.experience_drawn(body, uuid) {
        return xp;
    }
    if rules.facts.combat.mob_sounds(ty.id).animal {
        return 1 + random(&mut body.mob, uuid).int(3);
    }
    reward(rules, ty, body, uuid)
}

/// The type's reward (a baby zombie's two and a half times), plus one to
/// three for each worn or held item it would not keep unworn, in vanilla's
/// slot order from its random.
fn reward(rules: &Rules, ty: Type, body: &mut Body, uuid: &[u8; 16]) -> i32 {
    let reward = rules
        .facts
        .combat
        .experience
        .get(&ty.id)
        .copied()
        .unwrap_or(0);
    if reward == 0 {
        return 0;
    }
    let mut reward = if body.data.baby() == Some(true) {
        (reward as f64 * 2.5) as i32
    } else {
        reward
    };
    for slot in [
        Slot::Mainhand,
        Slot::Offhand,
        Slot::Feet,
        Slot::Legs,
        Slot::Chest,
        Slot::Head,
    ] {
        if body.mob.equipment.get(slot).is_some()
            && living_mob::drop_chance(rules.living, &body.mob, slot) <= 1.0
        {
            reward += 1 + random(&mut body.mob, uuid).int(3);
        }
    }
    reward
}
