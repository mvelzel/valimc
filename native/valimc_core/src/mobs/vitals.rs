//! A native mob's living rules around its move (VMC-081d), ported from
//! `Valimc.Entity.MobVitals` and `Valimc.AI.Daylight`, in vanilla's tick
//! order: `base_tick` before it thinks (`baseTick`'s burning a second at a
//! time, then `tickEffects`), `apply` after the kernel moved it (air and
//! drowning, the landing's fall damage, the move's fire, lava and water
//! contacts, water's hurt to a type sensitive to it) and `daylight` (rain
//! putting it out, the sun on undead). Each hurt goes through the one hurt
//! path (`combat::hurt_mob`).

use super::ai::spawn;
use super::combat::{self, Event, Rules, SoundRef};
use super::cue::{self, Cue, Grain, Noise, Particles};
use super::level::Level;
use super::living::burning::{self, Operation};
use super::living::durability::{self, Wear};
use super::living::enchant::Legacy;
use super::living::facts::entity_tag;
use super::living::mob::{self as living_mob, Type};
use super::living::{air, attributes, effects, f, fall, health, items};
use super::model::{NativeMob, Rung, Slot};
use super::random::LegacyRandom;
use super::term::Value;
use crate::physics::mob::{Dust, Ticked};
use crate::physics::player::contacts::{Source, Touched};

/// `LivingEntity.baseTick`'s burning and `tickEffects`, before the mob
/// thinks: a second's damage while burning outside lava (the lava its last
/// move left), counting down; its air where that move left its eyes (a type
/// that does not keep its own); then each periodic effect's heal or hurt from
/// its duration before it counts down (instant health heals as it ticks),
/// an ended one removed. An animal hurt loses its love.
pub fn base_tick(rules: &Rules, mob: &mut NativeMob) -> Vec<Event> {
    let mut events = Vec::new();
    if !living_mob::alive(&mob.body.mob) {
        return events;
    }
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return events;
    };
    let before = mob.body.mob.living.health.clone();
    let lava = mob.body.mob.motion.lava > 0.0;
    let immune = ty.facts.fire_immune || rules.family(ty).fire_proof(&mob.body);
    let (ticks, damage) = burning::tick(mob.body.mob.living.fire_ticks, immune, lava);
    mob.body.mob.living.fire_ticks = ticks;
    // Its timers run down after these, and one that dies of them begins to at once.
    before_its_tick(mob, true, |mob| {
        let mut hit =
            damage > 0.0 && hurt(rules, mob, &mut events, rules.living.damage.on_fire, damage);
        if !rules.family(ty).own_air() {
            hit |= breathe(rules, ty, mob, &mut events);
        }
        ((), hit)
    });
    tick_effects(rules, ty, mob, &mut events);
    actually_hurt(rules, ty, mob, &before);
    events
}

/// `hit` on a mob: its timers ran down as the tick began, so where its turn
/// is still to come (`early`) the hit finds them as they were, and they run
/// down after it.
pub(super) fn before_its_tick<T>(
    mob: &mut NativeMob,
    early: bool,
    hit: impl FnOnce(&mut NativeMob) -> (T, bool),
) -> (T, bool) {
    if early {
        health::rewind(&mut mob.body.mob.living.health);
    }
    let (out, hurt) = hit(mob);
    if early {
        let h = &mut mob.body.mob.living.health;
        if hurt {
            health::tick(h);
        } else {
            health::cool(h);
        }
    }
    (out, hurt)
}

fn actually_hurt(rules: &Rules, ty: Type, mob: &mut NativeMob, before: &super::model::Health) {
    if mob.body.mob.living.health != *before {
        rules.family(ty).actually_hurt(&mut mob.body.data);
    }
}

pub(super) fn hurt(
    rules: &Rules,
    mob: &mut NativeMob,
    events: &mut Vec<Event>,
    source: u16,
    amount: f64,
) -> bool {
    let (more, hurt) = combat::hurt_mob(rules, mob, source, amount);
    events.extend(more);
    hurt
}

// A sound of its own (`Entity.playSound`).
fn sound(rules: &Rules, ty: Type, events: &mut Vec<Event>, name: &str, volume: f64, pitch: f64) {
    events.push(Event::Sound {
        sound: SoundRef::Id(rules.facts.sounds.id(name).unwrap_or(-1)),
        source: rules.facts.combat.mob_sounds(ty.id).source,
        volume,
        pitch,
    });
}

/// Of the monster category but no `Monster`: these fall as any other mob
/// (`getFallSounds`).
const NO_MONSTERS: [&str; 7] = [
    "minecraft:camel_husk",
    "minecraft:hoglin",
    "minecraft:magma_cube",
    "minecraft:slime",
    "minecraft:sulfur_cube",
    "minecraft:zombie_horse",
    "minecraft:zombie_nautilus",
];

fn tick_effects(rules: &Rules, ty: Type, mob: &mut NativeMob, events: &mut Vec<Event>) {
    let e = &rules.living.effects;
    if let Some(sound) = mob.body.mob.living.gained.take() {
        events.push(Event::Sound {
            sound: SoundRef::Id(sound),
            source: rules.facts.combat.mob_sounds(ty.id).source,
            volume: 1.0,
            pitch: 1.0,
        });
    }
    if mob.body.mob.living.effects.0.is_empty() {
        living_mob::reconcile_max_health(rules.living, rules.facts, ty, &mut mob.body.mob);
        return;
    }
    // An empty pool ends Absorption (`AbsorptionMobEffect.applyEffectTick`).
    if mob.body.mob.living.absorption <= 0.0 {
        living_mob::remove_effect(rules.facts, &mut mob.body.mob, e.absorption);
    }
    // `FreezingMobEffect.applyEffectTick`.
    let cold = mob
        .body
        .mob
        .living
        .effects
        .get(e.freezing)
        .is_some_and(|rungs| rungs[0].ticks != 0);
    let periodic: Vec<(i32, Vec<Rung>)> = effects::periodic_ids(rules.living)
        .into_iter()
        .filter_map(|id| Some((id, mob.body.mob.living.effects.get(id)?.to_vec())))
        .collect();
    let instant: Vec<(i32, u8)> = [e.instant_health, e.instant_damage]
        .into_iter()
        .filter_map(|id| {
            let head = mob.body.mob.living.effects.get(id)?.first()?;
            (head.ticks >= 1).then_some((id, head.amplifier))
        })
        .collect();
    // A timed Instant Health or Damage acts each tick it has left
    // (`HealOrHarmMobEffect.applyEffectTick`); undead take them the other
    // way round.
    let inverted = rules.facts.entity_tag(ty.id, "inverted_healing_and_harm");
    for (id, amplifier) in instant {
        let shift = (amplifier & 31) as u32;
        if (id == e.instant_damage) == inverted {
            let amount = 4i32.wrapping_shl(shift).max(0);
            health::heal(&mut mob.body.mob.living.health, amount as f64);
        } else if living_mob::alive(&mob.body.mob) {
            let amount = 6i32.wrapping_shl(shift) as f32;
            hurt(
                rules,
                mob,
                events,
                rules.living.damage.magic,
                f64::from(amount),
            );
        }
    }
    let heads: Vec<(i32, u8)> = mob
        .body
        .mob
        .living
        .effects
        .0
        .iter()
        .map(|(id, rungs)| (*id, rungs[0].amplifier))
        .collect();
    effects::tick(&mut mob.body.mob.living.effects);
    // A promoted or ended effect's modifiers follow it (`onEffectUpdated`,
    // `onEffectsRemoved`).
    for (id, amplifier) in heads {
        if mob.body.mob.living.effects.amplifier(id) != Some(amplifier) {
            living_mob::refresh_modifiers(rules.facts, &mut mob.body.mob, id);
        }
    }
    living_mob::reconcile_max_health(rules.living, rules.facts, ty, &mut mob.body.mob);
    let age = mob.body.mob.ai.as_ref().map_or(0, |m| rules.mind.tick(m));
    for (id, instance) in periodic {
        match effects::periodic(
            rules.living,
            id,
            &instance,
            age,
            &mob.body.mob.living.health,
        ) {
            effects::Action::Heal(amount) => health::heal(&mut mob.body.mob.living.health, amount),
            effects::Action::Hurt(source, amount) => {
                if living_mob::alive(&mob.body.mob) {
                    hurt(rules, mob, events, source, amount);
                }
            }
            effects::Action::None => {}
        }
    }
    if cold {
        chill(rules, ty, mob);
    }
}

/// What `apply` reads of the kernel's tick.
#[derive(Clone, Copy, Debug)]
pub struct Moved<'a> {
    /// The landing block and fall distance.
    pub landing: Option<(u16, f64)>,
    /// The block under where it landed (`under`), whose fall sound it makes;
    /// none over air.
    pub under: Option<u16>,
    pub touched: &'a Touched,
    /// In water after the move.
    pub water: bool,
    /// In rain after the move (read only for a water-sensitive type).
    pub rain: bool,
    /// On peaceful wither roses do nothing.
    pub peaceful: bool,
}

impl<'a> From<&'a Ticked> for Moved<'a> {
    fn from(t: &'a Ticked) -> Moved<'a> {
        Moved {
            landing: t.landing,
            under: None,
            touched: &t.touched,
            water: t.water,
            rain: false,
            peaceful: false,
        }
    }
}

/// `MobVitals.apply/3`: the landing's fall damage, the move's contacts in order and water's or rain's
/// hurt to a type sensitive to it (`isInWaterOrRain`). With whether its
/// passengers fell with it (`landing`).
pub fn apply(
    rules: &Rules,
    mob: &mut NativeMob,
    moved: &Moved,
    doused: &mut Vec<[i32; 3]>,
) -> (Vec<Event>, bool) {
    let mut events = Vec::new();
    let mut shared = false;
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return (events, shared);
    };
    let before = mob.body.mob.living.health.clone();
    let quiet = &mut mob.body.mob.living.quiet;
    *quiet = (*quiet - 1).max(0);
    // `applyEffectsFromBlocks`: what it touched first, then its fall.
    let snowed = contacts(rules, ty, mob, &mut events, moved, doused);
    if let Some((state, distance)) = moved.landing {
        shared = landing(rules, ty, mob, &mut events, state, distance, moved.under);
    }
    freeze(rules, ty, mob, &mut events, snowed);
    if (moved.water || moved.rain) && water_sensitive(rules, ty) && living_mob::alive(&mob.body.mob)
    {
        hurt(rules, mob, &mut events, rules.living.damage.drown, 1.0);
    }
    actually_hurt(rules, ty, mob, &before);
    (events, shared)
}

/// `LivingEntity.baseTick`'s first hurt (VMC-097i): a point a tick for one
/// whose head is in a block.
pub fn suffocate(rules: &Rules, ty: Type, mob: &mut NativeMob, level: &Level) -> Vec<Event> {
    let mut events = Vec::new();
    // `isSleeping`: a villager in its bed, a fox asleep.
    let data = &mob.body.data;
    let sleeps = data.get("sleeping").is_some_and(|v| !v.is_nil())
        || data.get("asleep").and_then(Value::as_bool) == Some(true);
    if sleeps || !living_mob::alive(&mob.body.mob) {
        return events;
    }
    let [width, _, eye] = super::living::body::dimensions(rules, ty, &mob.body);
    let [x, y, z] = mob.position;
    if level.in_wall([x, y + eye, z], f(width) * f(0.8)) {
        hurt(rules, mob, &mut events, rules.living.damage.in_wall, 1.0);
    }
    events
}

/// `canFreeze`: not while it burns.
fn can_freeze(rules: &Rules, ty: Type, mob: &NativeMob) -> bool {
    let burns = mob.body.mob.living.fire_ticks > 0 && !ty.facts.fire_immune;
    !burns
        && !rules.living.entity_is(ty.id, entity_tag::FREEZE_IMMUNE)
        && rules.family(ty).freezes(&mob.body)
        && !warmed(rules, mob)
}

/// `isWearingFreezeImmuneWearables`.
fn warmed(rules: &Rules, mob: &NativeMob) -> bool {
    items::worn(&mob.body.mob.equipment).any(|id| rules.living.item(id).warm)
}

/// Ticks in powder snow until it is frozen through
/// (`getTicksRequiredToFreeze`).
const FROZEN: i32 = 140;
const SPEED: &str = "minecraft:movement_speed";
const FROST: &str = "minecraft:powder_snow";

/// `freezeForTicks` of a tick in the cold.
fn chill(rules: &Rules, ty: Type, mob: &mut NativeMob) {
    if can_freeze(rules, ty, mob) {
        let ticks = &mut mob.body.mob.living.freezing.frozen_ticks;
        *ticks = (*ticks + 1).min(FROZEN);
    }
}

/// `LivingEntity.aiStep`'s freezing: it thaws two ticks at a time out of
/// powder snow and without the effect, walks slower the colder it is and is
/// hurt every two seconds while frozen through (more with the effect).
fn freeze(rules: &Rules, ty: Type, mob: &mut NativeMob, events: &mut Vec<Event>, snowed: bool) {
    let frosted = spawn::has_modifier(&mob.body.mob, SPEED, FROST);
    if mob.body.mob.living.freezing.frozen_ticks == 0 && !frosted {
        return;
    }
    let freezes = can_freeze(rules, ty, mob);
    let m = &mut mob.body.mob;
    let effect = m
        .living
        .effects
        .get(rules.living.effects.freezing)
        .is_some();
    if !(freezes && (snowed || effect)) {
        m.living.freezing.frozen_ticks = (m.living.freezing.frozen_ticks - 2).max(0);
    }
    let ticks = m.living.freezing.frozen_ticks;
    if ticks > 0 {
        let frozen = ticks.min(FROZEN) as f32 / FROZEN as f32;
        spawn::add_modifier(m, SPEED, FROST, f64::from(-0.05_f32 * frozen), 0);
    } else if frosted {
        m.attributes
            .entry(SPEED)
            .modifiers
            .retain(|m| m.id != FROST);
    }
    let age = m.ai.as_ref().map_or(0, |mind| rules.mind.tick(mind));
    if ticks >= FROZEN && freezes && age > 0 && age % 40 == 0 {
        let damage = if effect { 1.5 } else { 1.0 };
        hurt(rules, mob, events, rules.living.damage.freeze, damage);
    }
}

/// `SnowGolem.aiStep`: a snow golem melts where it is too warm for it
/// (`EnvironmentAttributes.SNOW_GOLEM_MELTS`).
pub fn melt(rules: &Rules, mob: &mut NativeMob, level: &Level) -> Vec<Event> {
    let mut events = Vec::new();
    let melts = mob.body.entity_type == crate::mobs::golems::snow::SNOW_GOLEM
        && living_mob::alive(&mob.body.mob)
        && level.here(|a| &a.snow_golem_melts, mob.position);
    if melts {
        hurt(rules, mob, &mut events, rules.living.damage.on_fire, 1.0);
    }
    events
}

/// `isSensitiveToWater`.
pub fn water_sensitive(rules: &Rules, ty: Type) -> bool {
    rules.facts.hostile.water_sensitive.contains(&ty.id)
}

/// `MobVitals.set_air/4`: a family's own air and the drowning it takes.
pub fn set_air(rules: &Rules, mob: &mut NativeMob, air: i32, damage: f64) -> Vec<Event> {
    mob.body.mob.living.air_supply = air;
    let mut events = Vec::new();
    if damage > 0.0 {
        hurt(rules, mob, &mut events, rules.living.damage.drown, damage);
    }
    events
}

/// `LivingEntity.baseTick`'s eyes under water (outside a bubble column)
/// where its fluids were last sensed: a rider gets off a vehicle that
/// `#dismounts_underwater` (VMC-044e4), whether or not it can drown.
pub fn eyes_under(rules: &Rules, mob: &NativeMob) -> bool {
    let eye = mob.body.mob.motion.eye;
    air::submerged(
        rules.living,
        &rules.facts.blocks,
        eye.water,
        eye.state as u16,
    )
}

/// Its air a tick on; whether it drowns.
fn breathe(rules: &Rules, ty: Type, mob: &mut NativeMob, events: &mut Vec<Event>) -> bool {
    let l = rules.living;
    let submerged = eyes_under(rules, mob);
    let breathes = rules.family(ty).breathes(&mob.body)
        || l.entity_is(ty.id, entity_tag::CAN_BREATHE_UNDER_WATER)
        || l.entity_is(ty.id, entity_tag::WATER_BREATHER);
    let oxygen = living_mob::base(
        l,
        rules.facts,
        ty,
        &mob.body.mob.attributes,
        l.attributes.oxygen_bonus,
    );
    let policy = if breathes {
        air::Policy::Hold
    } else {
        air::policy(l, &mob.body.mob.living.effects)
    };
    let uuid = mob.uuid;
    let current = mob.body.mob.living.air_supply;
    let (supply, damage) = air::tick(current, submerged, oxygen, policy, || {
        combat::random(&mut mob.body.mob, &uuid).double()
    });
    mob.body.mob.living.air_supply = supply;
    if damage > 0.0 {
        // The bubbles of one that drowns.
        events.push(Event::Entity(67));
        return hurt(rules, mob, events, l.damage.drown, damage);
    }
    false
}

/// `LivingEntity.checkFallDamage`'s dust: past the fall it takes no harm
/// from, the more the further it fell, of the block it landed on and at that
/// block's edge where it hangs over it.
pub fn dust(rules: &Rules, ty: Type, mob: &NativeMob, t: &Ticked) -> Option<Event> {
    let Dust {
        block: (cell, state),
        fall,
        at,
    } = t.dust?;
    let l = rules.living;
    let attrs = &mob.body.mob.attributes;
    let safe = living_mob::base(l, rules.facts, ty, attrs, l.attributes.safe_fall_distance);
    let jump = attributes::jump_safe_distance(l, &mob.body.mob.living.effects) - 3.0;
    let (at, count) = cue::dust(cell, fall, safe + jump, at)?;
    let kind = rules.facts.sounds.particle("minecraft:block")?;
    let speed = f(0.15);
    Some(Event::Cue(Cue::particles(Particles::new(
        kind,
        Grain::Block(state),
        at,
        count,
        [0.0; 3],
        speed,
    ))))
}

/// The cell a landing at `position` sounds of (`playBlockFallSound`).
pub fn under([x, y, z]: [f64; 3]) -> [i32; 3] {
    [x, y - f(0.2), z].map(|v| v.floor() as i32)
}

/// `playBlockFallSound` on block `state`, not air.
fn thud(rules: &Rules, ty: Type, mob: &NativeMob, state: Option<u16>) -> Option<Event> {
    let sound = rules.facts.ai.step(rules.facts.blocks.block_id(state?)?)?;
    if sound.liquid || sound.fall < 0 {
        return None;
    }
    Some(Event::Cue(Cue::Sound(Noise {
        sound: sound.fall,
        source: rules.facts.combat.mob_sounds(ty.id).source,
        at: mob.position,
        volume: sound.volume * 0.5,
        pitch: sound.pitch * 0.75,
    })))
}

/// The fall damage of landing on block `state` after `distance`, also of
/// what a mob rides, with `below` the block `under` it. Whether its
/// passengers take that fall too (`propagateFallToPassengers`).
pub fn landing(
    rules: &Rules,
    ty: Type,
    mob: &mut NativeMob,
    events: &mut Vec<Event>,
    state: u16,
    distance: f64,
    below: Option<u16>,
) -> bool {
    let l = rules.living;
    let Some(call) = fall::call(l, state, distance) else {
        return false;
    };
    if let Some(name) = rules.family(ty).landing_sound(call.distance) {
        events.push(Event::Sound {
            sound: SoundRef::Name(name.to_owned()),
            source: rules.facts.combat.mob_sounds(ty.id).source,
            volume: 1.0,
            pitch: 1.0,
        });
    }
    if l.entity_is(ty.id, entity_tag::FALL_DAMAGE_IMMUNE) {
        // A horse is heard landing even where a fall never hurts it.
        if rules.family(ty).bears_falls() {
            rules
                .family(ty)
                .fell(rules, &mob.body, call.distance, events);
        }
        return false;
    }
    let hurts = rules
        .family(ty)
        .fell(rules, &mob.body, call.distance, events);
    let jump = attributes::jump_safe_distance(l, &mob.body.mob.living.effects);
    let attrs = &mob.body.mob.attributes;
    let safe = living_mob::base(l, rules.facts, ty, attrs, l.attributes.safe_fall_distance);
    let multiplier = living_mob::base(
        l,
        rules.facts,
        ty,
        attrs,
        l.attributes.fall_damage_multiplier,
    );
    let amount = fall::calculate(
        call.distance,
        call.multiplier,
        safe + jump - 3.0,
        multiplier,
    );
    let amount = rules.family(ty).fall_damage(amount);
    if amount > 0 {
        // `getFallDamageSound`, also where the fall then does not hurt it; a
        // horse's or llama's own `causeFallDamage` plays none.
        if !rules.family(ty).bears_falls() {
            let hostile = ty.facts.category == "monster"
                && !NO_MONSTERS.contains(&mob.body.entity_type.as_str());
            let name = match (hostile, amount > 4) {
                (true, true) => "minecraft:entity.hostile.big_fall",
                (true, false) => "minecraft:entity.hostile.small_fall",
                (false, true) => "minecraft:entity.generic.big_fall",
                (false, false) => "minecraft:entity.generic.small_fall",
            };
            sound(rules, ty, events, name, 1.0, 1.0);
        }
        events.extend(thud(rules, ty, mob, below));
    }
    let hurts = amount > 0 && hurts;
    if hurts {
        hurt(rules, mob, events, call.source, amount as f64);
    }
    rules.family(ty).fallen(&mut mob.body.data, call.distance);
    if hurts {
        return true;
    }
    !rules.family(ty).bears_falls()
}

/// The blocks it met in order: whether powder snow was one (`isInPowderSnow`,
/// which only a living one's contacts set).
fn contacts(
    rules: &Rules,
    ty: Type,
    mob: &mut NativeMob,
    events: &mut Vec<Event>,
    moved: &Moved,
    doused: &mut Vec<[i32; 3]>,
) -> bool {
    let l = rules.living;
    let immune = ty.facts.fire_immune || rules.family(ty).fire_proof(&mob.body);
    let before = mob.body.mob.living.fire_ticks;
    let cold = mob.body.mob.living.freezing.frozen_ticks > 0;
    let touched = moved.touched;
    let immediate = touched.immediate.iter().map(|&(source, amount)| {
        let source = match source {
            Source::HotFloor => l.damage.hot_floor,
            Source::Campfire => l.damage.campfire,
            Source::Cactus => l.damage.cactus,
            Source::SweetBerryBush => l.damage.sweet_berry_bush,
            Source::WitherRose => return Step::Effect("wither", amount as i32),
            Source::Eyeblossom => return Step::Effect("poison", amount as i32),
        };
        Step::Damage(source, amount)
    });
    let steps: Vec<Step> = immediate
        .chain(
            burning::plan(&touched.steps)
                .into_iter()
                .map(Step::Operation),
        )
        .collect();
    let mut snowed = false;
    for step in steps {
        if !living_mob::alive(&mob.body.mob) {
            continue;
        }
        let operation = match step {
            Step::Damage(source, amount) => {
                hurt(rules, mob, events, source, amount);
                continue;
            }
            Step::Effect(effect, ticks) => {
                let id = rules.facts.effects.id(effect).filter(|&id| {
                    // Only bees, and none that is poisoned.
                    let has = |id| mob.body.mob.living.effects.0.iter().any(|e| e.0 == id);
                    let poisons = || rules.family(ty).blossoms_poison() && !has(id as i32);
                    let withers = || {
                        let source = rules.facts.damage_types.id("minecraft:wither");
                        !source.is_some_and(|source| {
                            let hit = combat::Hit::new(source, 0.0);
                            rules.family(ty).untouchable(rules, &mob.body, &hit)
                        })
                    };
                    !moved.peaceful
                        && (effect != "wither" || withers())
                        && (effect != "poison" || poisons())
                });
                if let Some(id) = id {
                    let rung = Rung {
                        ticks,
                        amplifier: 0,
                        ambient: false,
                        particles: true,
                        icon: true,
                    };
                    living_mob::add_effect(rules.facts, ty.id, &mut mob.body.mob, id as i32, rung);
                }
                continue;
            }
            Step::Operation(operation) => operation,
        };
        let burning = || {
            living_mob::base(
                l,
                rules.facts,
                ty,
                &mob.body.mob.attributes,
                l.attributes.burning_time,
            )
        };
        match operation {
            Operation::FireIgnite => {
                let factor = burning();
                let fire = &mut mob.body.mob.living.fire_ticks;
                *fire = burning::entity_fire(*fire, immune, factor);
            }
            Operation::LavaIgnite => {
                let factor = burning();
                let fire = &mut mob.body.mob.living.fire_ticks;
                *fire = burning::lava(*fire, immune, factor);
            }
            Operation::LavaHurt => {
                // `lavaHurt`: hurt, it sizzles.
                if !immune && hurt(rules, mob, events, l.damage.lava, 4.0) {
                    let uuid = mob.uuid;
                    let draw = combat::random(&mut mob.body.mob, &uuid).float() as f64;
                    let pitch = f(2.0 + f(draw * f(0.4)));
                    let name = "minecraft:entity.generic.burn";
                    sound(rules, ty, events, name, f(0.4), pitch);
                }
            }
            Operation::InFire(amount) => {
                hurt(rules, mob, events, l.damage.in_fire, amount);
            }
            Operation::Douse(cell) => {
                if !immune && mob.body.mob.living.fire_ticks > 0 {
                    doused.push(cell);
                }
            }
            Operation::Extinguish => {
                let fire = &mut mob.body.mob.living.fire_ticks;
                *fire = burning::clear(*fire);
            }
            Operation::ClearFreeze => mob.body.mob.living.freezing.frozen_ticks = 0,
            Operation::Freeze => {
                snowed = true;
                chill(rules, ty, mob);
            }
        }
    }
    let fire = &mut mob.body.mob.living.fire_ticks;
    *fire = burning::settle(*fire, before, immune);
    // Put out or thawed by a fire (`applyEffectsFromBlocks`): the hiss,
    // pitched from its random.
    let living = &mob.body.mob.living;
    if before > 0 && !immune && living.fire_ticks <= 0 || cold && living.freezing.frozen_ticks == 0
    {
        hiss(rules, ty, mob, events);
    }
    snowed
}

/// `playEntityOnFireExtinguishedSound`: heard once a second at most.
fn hiss(rules: &Rules, ty: Type, mob: &mut NativeMob, events: &mut Vec<Event>) {
    if mob.body.mob.living.quiet > 0 {
        return;
    }
    mob.body.mob.living.quiet = 20;
    let uuid = mob.uuid;
    let r = combat::random(&mut mob.body.mob, &uuid);
    let a = r.float() as f64;
    let b = r.float() as f64;
    let pitch = f(f(1.6) + f(f(a - b) * f(0.4)));
    let id = rules
        .facts
        .sounds
        .id("minecraft:entity.generic.extinguish_fire")
        .unwrap_or(-1);
    events.push(Event::Sound {
        sound: SoundRef::Id(id),
        source: rules.facts.combat.mob_sounds(ty.id).source,
        volume: f(0.7),
        pitch,
    });
}

/// `extinguishFire` by what is not a block (a water bottle, VMC-097i):
/// whether it burned.
pub fn douse(rules: &Rules, mob: &mut NativeMob, events: &mut Vec<Event>) -> bool {
    let burned = mob.body.mob.living.fire_ticks > 0;
    if let (true, Some(ty)) = (burned, rules.of(&mob.body.entity_type)) {
        hiss(rules, ty, mob, events);
        let fire = &mut mob.body.mob.living.fire_ticks;
        *fire = burning::clear(*fire);
    }
    burned
}

/// A contact's step: an immediate hurt or a burning operation.
enum Step {
    Damage(u16, f64),
    /// A wither rose's ticks of Wither, an open eyeblossom's of Poison
    /// (`WitherRoseBlock.entityInside`, `EyeblossomBlock.entityInside`).
    Effect(&'static str, i32),
    Operation(Operation),
}

/// What the sun and rain read of the world (`Valimc.AI.World`'s sky).
pub trait Sky {
    /// Whether monsters burn at `position` (`EnvironmentAttributes.MONSTERS_BURN`).
    fn monsters_burn(&self, position: [f64; 3]) -> bool;
    /// `World.light/2`: the brightness at a block.
    fn light(&self, p: [i32; 3]) -> f64;
    /// `World.sees_sky?/2`.
    fn sees_sky(&self, p: [i32; 3]) -> bool;
    /// Rain at a body's feet `position` or head height `top`.
    fn rain(&self, position: [f64; 3], top: f64) -> bool;
    /// The level's random (`World.random`): Unbreaking's draws.
    fn random(&mut self) -> &mut LegacyRandom;
}

impl Sky for Level<'_> {
    fn monsters_burn(&self, position: [f64; 3]) -> bool {
        self.here(|a| &a.monsters_burn, position)
    }

    fn light(&self, p: [i32; 3]) -> f64 {
        Level::light(self, p) as f64
    }

    fn sees_sky(&self, p: [i32; 3]) -> bool {
        Level::sees_sky(self, p)
    }

    fn rain(&self, position: [f64; 3], top: f64) -> bool {
        Level::rain(self, position, top)
    }

    fn random(&mut self) -> &mut LegacyRandom {
        Level::random(self)
    }
}

/// `Daylight.tick/3`: after its move, at `position`, rain puts a burning
/// mob out; while monsters burn, an undead mob whose eyes are in light above
/// half brightness draws whether the sun takes it this tick (unless in
/// water or rain or under a roof): a helmet wears instead (0 or 1 points), a
/// bare head catches fire for eight seconds.
pub fn daylight(
    rules: &Rules,
    mob: &mut NativeMob,
    position: [f64; 3],
    sky: &mut dyn Sky,
) -> Vec<Event> {
    let mut events = Vec::new();
    if !living_mob::alive(&mob.body.mob) {
        return events;
    }
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return events;
    };
    let [_, height, eye] = super::living::body::dimensions(rules, ty, &mob.body);
    let raining = |sky: &dyn Sky| sky.rain(position, position[1] + height);
    if mob.body.mob.living.fire_ticks > 0 && raining(sky) {
        mob.body.mob.living.fire_ticks = 0;
    }
    if !(rules.living.entity_is(ty.id, entity_tag::BURN_IN_DAYLIGHT) && sky.monsters_burn(position))
    {
        return events;
    }
    let at = [
        position[0].floor() as i32,
        (position[1] + eye).floor() as i32,
        position[2].floor() as i32,
    ];
    let brightness = sky.light(at);
    if brightness <= 0.5 {
        return events;
    }
    let uuid = mob.uuid;
    let draw = combat::random(&mut mob.body.mob, &uuid).float() as f64;
    let burns = f(draw * 30.0) < f(f(brightness - 0.4) * 2.0)
        && mob.body.mob.motion.water <= 0.0
        && !raining(sky)
        && sky.sees_sky(at);
    if !burns {
        return events;
    }
    // `sunProtectionSlot`: a mount wears its shade on its body (VMC-046c1).
    let slot = match &*mob.body.entity_type {
        "minecraft:zombie_horse" | "minecraft:zombie_nautilus" => Slot::Body,
        _ => Slot::Head,
    };
    match mob.body.mob.equipment.get(slot).cloned() {
        None => {
            let factor = living_mob::value(
                rules.living,
                rules.facts,
                ty,
                &mob.body.mob,
                rules.living.attributes.burning_time,
            );
            let ticks = (160.0 * factor).ceil() as i64;
            let fire = &mut mob.body.mob.living.fire_ticks;
            if (*fire as i64) < ticks {
                *fire = ticks.clamp(i32::MIN as i64, i32::MAX as i64) as i32;
            }
        }
        Some(helmet) => {
            let n = combat::random(&mut mob.body.mob, &uuid).int(2);
            let mut draws = Legacy {
                random: sky.random(),
                held: None,
            };
            let wear = durability::hurt_and_break(
                rules.living,
                rules.facts,
                (&helmet, &mob.body.mob.asked.answers),
                n as i64,
                &mut draws,
            );
            match wear {
                Wear::Broken(_) => {
                    mob.body.mob.equipment.set(slot, None);
                    events.push(Event::Entity(if slot == Slot::Body { 65 } else { 49 }));
                }
                Wear::Worn(stack) => mob.body.mob.equipment.set(slot, Some(stack)),
                Wear::Unchanged => {}
            }
        }
    }
    events
}
