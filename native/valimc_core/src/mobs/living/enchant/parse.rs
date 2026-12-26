//! Compiling the definitions' JSON (as `EnchantmentMetadata` writes it) into
//! the engine's types. An effect in a form it does not know is left out and
//! said, a requirement is a question; anything else about a definition is an error.

use super::*;
use crate::mobs::facts::MobFacts;
use crate::mobs::living::facts::slot_group;
use crate::worldgen::json::Json;

type R<T> = Result<T, String>;

fn kind(json: &Json) -> R<&str> {
    json.field("type")?.as_str()
}

fn f32_of(json: &Json) -> R<f32> {
    Ok(json.as_f64()? as f32)
}

fn level(json: &Json) -> R<Level> {
    if let Json::Number(n) = json {
        return Ok(Level::Constant(*n as f32));
    }
    let sub = |key: &str| -> R<Box<Level>> { Ok(Box::new(level(json.field(key)?)?)) };
    Ok(match kind(json)? {
        "minecraft:constant" => Level::Constant(f32_of(json.field("value")?)?),
        "minecraft:linear" => Level::Linear(
            f32_of(json.field("base")?)?,
            f32_of(json.field("per_level_above_first")?)?,
        ),
        "minecraft:clamped" => Level::Clamped(
            sub("value")?,
            f32_of(json.field("min")?)?,
            f32_of(json.field("max")?)?,
        ),
        "minecraft:fraction" => Level::Fraction(sub("numerator")?, sub("denominator")?),
        "minecraft:levels_squared" => Level::Squared(f32_of(json.field("added")?)?),
        "minecraft:lookup" => Level::Lookup(
            json.field("values")?
                .as_array()?
                .iter()
                .map(f32_of)
                .collect::<R<_>>()?,
            sub("fallback")?,
        ),
        "minecraft:exponent" => Level::Exponent(sub("base")?, sub("power")?),
        other => return Err(format!("unsupported level-based value {other}")),
    })
}

pub fn float_provider(json: &Json) -> R<FloatProvider> {
    let of = |key: &str| f32_of(json.field(key)?);
    if let Json::Number(n) = json {
        return Ok(FloatProvider::Constant(*n as f32));
    }
    Ok(match kind(json)? {
        "minecraft:constant" => FloatProvider::Constant(of("value")?),
        "minecraft:uniform" => FloatProvider::Uniform(of("min_inclusive")?, of("max_exclusive")?),
        "minecraft:clamped_normal" => {
            FloatProvider::ClampedNormal([of("mean")?, of("deviation")?, of("min")?, of("max")?])
        }
        "minecraft:trapezoid" => FloatProvider::Trapezoid([of("min")?, of("max")?, of("plateau")?]),
        other => return Err(format!("unsupported float provider {other}")),
    })
}

fn value_effect(json: &Json) -> R<ValueEffect> {
    Ok(match kind(json)? {
        "minecraft:add" => ValueEffect::Add(level(json.field("value")?)?),
        "minecraft:set" => ValueEffect::Set(level(json.field("value")?)?),
        "minecraft:multiply" => ValueEffect::Multiply(level(json.field("factor")?)?),
        "minecraft:remove_binomial" => ValueEffect::RemoveBinomial(level(json.field("chance")?)?),
        "minecraft:exponential" => {
            ValueEffect::Exponential(level(json.field("base")?)?, level(json.field("exponent")?)?)
        }
        "minecraft:all_of" => ValueEffect::AllOf(
            json.field("effects")?
                .as_array()?
                .iter()
                .map(value_effect)
                .collect::<R<_>>()?,
        ),
        other => return Err(format!("unsupported value effect {other}")),
    })
}

fn names(json: &Json) -> R<Vec<String>> {
    match json {
        Json::String(s) => Ok(vec![s.clone()]),
        Json::Array(a) => a.iter().map(|s| Ok(s.as_str()?.to_owned())).collect(),
        other => Err(format!("expected names, got {other:?}")),
    }
}

/// An identifier with its namespace, which requirements keep as they are written.
fn whole(name: &str) -> String {
    if name.contains(':') {
        name.to_owned()
    } else {
        format!("minecraft:{name}")
    }
}

fn tag_name(s: &str) -> R<String> {
    s.strip_prefix('#')
        .map(whole)
        .ok_or_else(|| format!("expected a tag, got {s}"))
}

fn vec3(json: &Json) -> R<[f64; 3]> {
    let a = json.as_array()?;
    if a.len() != 3 {
        return Err("expected three coordinates".into());
    }
    Ok([a[0].as_f64()?, a[1].as_f64()?, a[2].as_f64()?])
}

fn veci(json: &Json) -> R<[i32; 3]> {
    let a = json.as_array()?;
    if a.len() != 3 {
        return Err("expected three coordinates".into());
    }
    Ok([a[0].as_i32()?, a[1].as_i32()?, a[2].as_i32()?])
}

fn known(json: &Json, allowed: &[&str]) -> R<()> {
    for (key, _) in json.entries()? {
        if key != "asked" && !allowed.contains(&key.as_str()) {
            return Err(format!("unsupported field {key}"));
        }
    }
    Ok(())
}

/// `MinMaxBounds.Ints`: the least and the most.
fn within(json: &Json) -> R<(i32, i32)> {
    if let Json::Number(_) = json {
        return json.as_i32().map(|only| (only, only));
    }
    known(json, &["min", "max"])?;
    let end = |key: &str, open: i32| json.get(key).map_or(Ok(open), Json::as_i32);
    Ok((end("min", i32::MIN)?, end("max", i32::MAX)?))
}

/// An `ItemPredicate` that asks for its `items` alone: their ids, or a tag.
fn items(mob: &MobFacts, json: &Json) -> R<Result<Vec<i32>, String>> {
    known(json, &["items"])?;
    let names = names(json.field("items")?)?;
    if let [tag] = names.as_slice() {
        if tag.starts_with('#') {
            return Ok(Err(tag_name(tag)?));
        }
    }
    let id = |name: &String| {
        let id = mob.items.id(&whole(name));
        id.ok_or_else(|| format!("unknown item {name}"))
    };
    names.iter().map(id).collect::<R<_>>().map(Ok)
}

fn entity_predicate(mob: &MobFacts, json: &Json) -> R<EntityPredicate> {
    let mut p = EntityPredicate::default();
    for (key, value) in json.entries()? {
        match key.as_str() {
            "minecraft:entity_type" => {
                let name = value.as_str()?;
                p.entity_type = Some(if name.starts_with('#') {
                    Err(tag_name(name)?)
                } else {
                    Ok(mob
                        .entities
                        .ids
                        .get(&whole(name))
                        .copied()
                        .ok_or_else(|| format!("unknown entity type {name}"))?)
                });
            }
            "minecraft:flags" => {
                const STATES: [(&str, u8); 4] = [
                    ("is_on_fire", ON_FIRE),
                    ("is_sneaking", SNEAKING),
                    ("is_sprinting", SPRINTING),
                    ("is_swimming", SWIMMING),
                ];
                known(
                    value,
                    &[
                        "is_on_ground",
                        "is_in_water",
                        "is_fall_flying",
                        "is_flying",
                        "is_on_fire",
                        "is_sneaking",
                        "is_sprinting",
                        "is_swimming",
                    ],
                )?;
                for (name, bit) in STATES {
                    if let Some(wanted) = value.get(name) {
                        p.state.0 |= bit;
                        p.state.1 |= if wanted.as_bool()? { bit } else { 0 };
                    }
                }
                let flag = |k: &str| value.get(k).map(Json::as_bool).transpose();
                p.on_ground = flag("is_on_ground")?;
                p.in_water = flag("is_in_water")?;
                p.fall_flying = flag("is_fall_flying")?;
                p.flying = flag("is_flying")?;
            }
            "minecraft:effects" => {
                for (name, instance) in value.entries()? {
                    known(instance, &["amplifier"])?;
                    let id = mob.effects.id(&whole(name));
                    let id = id.ok_or_else(|| format!("unknown effect {name}"))? as i32;
                    let (least, most) = match instance.get("amplifier") {
                        Some(bounds) => within(bounds)?,
                        None => (i32::MIN, i32::MAX),
                    };
                    p.effects.push((id, least, most));
                }
            }
            "minecraft:equipment" => {
                for (slot, item) in value.entries()? {
                    let slot = Slot::from_name(slot).ok_or_else(|| format!("no slot {slot}"))?;
                    p.equipment.push((slot, items(mob, item)?));
                }
            }
            "minecraft:vehicle" => {
                if !value.entries()?.is_empty() {
                    return Err("unsupported vehicle predicate".into());
                }
                p.vehicle = true;
            }
            "minecraft:location" => {
                known(value, &["can_see_sky"])?;
                p.can_see_sky = Some(value.field("can_see_sky")?.as_bool()?);
            }
            "minecraft:movement_affected_by" => {
                known(value, &["block"])?;
                let block = value.field("block")?;
                known(block, &["blocks"])?;
                p.affected_by = Some(tag_name(block.field("blocks")?.as_str()?)?);
            }
            "minecraft:movement" => {
                known(value, &["horizontal_speed", "fall_distance"])?;
                let min = |k: &str| -> R<Option<f64>> {
                    match value.get(k) {
                        None => Ok(None),
                        Some(range) => {
                            known(range, &["min"])?;
                            Ok(Some(range.field("min")?.as_f64()?))
                        }
                    }
                };
                p.min_horizontal_speed = min("horizontal_speed")?;
                p.min_fall_distance = min("fall_distance")?;
            }
            "minecraft:periodic_tick" => p.periodic_tick = Some(value.as_i32()?),
            "minecraft:type_specific/player" => {
                known(value, &["gamemode", "food"])?;
                let modes = match value.get("gamemode") {
                    Some(m) => names(m)?,
                    None => Vec::new(),
                };
                let food = match value.get("food") {
                    Some(food) => {
                        known(food, &["level"])?;
                        let level = food.field("level")?;
                        known(level, &["min"])?;
                        Some(level.field("min")?.as_i32()?)
                    }
                    None => None,
                };
                p.player = Some((modes, food));
            }
            other => return Err(format!("unsupported entity predicate {other}")),
        }
    }
    Ok(p)
}

/// A requirement: one in a form this does not know is a question.
pub(super) fn condition(mob: &MobFacts, json: &Json) -> R<Condition> {
    readable(mob, json).or_else(|reason| match json.get("asked") {
        Some(_) => number(json, "asked").map(Condition::Asked),
        None => Err(reason),
    })
}

fn readable(mob: &MobFacts, json: &Json) -> R<Condition> {
    let terms = |key: &str| -> R<Vec<Condition>> {
        json.field(key)?
            .as_array()?
            .iter()
            .map(|t| condition(mob, t))
            .collect()
    };
    Ok(match kind(json)? {
        "minecraft:all_of" => Condition::AllOf(terms("terms")?),
        "minecraft:any_of" => Condition::AnyOf(terms("terms")?),
        "minecraft:inverted" => Condition::Inverted(Box::new(condition(mob, json.field("term")?)?)),
        "minecraft:entity_properties" => {
            let who = match json.field("entity")?.as_str()? {
                "this" => Who::This,
                "attacker" => Who::Attacker,
                "direct_attacker" => Who::DirectAttacker,
                other => return Err(format!("unsupported entity target {other}")),
            };
            Condition::Entity(who, entity_predicate(mob, json.field("predicate")?)?)
        }
        "minecraft:damage_source_properties" => {
            let predicate = json.field("predicate")?;
            known(predicate, &["tags", "is_direct"])?;
            let tags = match predicate.get("tags") {
                Some(tags) => tags
                    .as_array()?
                    .iter()
                    .map(|t| {
                        Ok((
                            tag_name(t.field("id")?.as_str()?)?,
                            t.field("expected")?.as_bool()?,
                        ))
                    })
                    .collect::<R<_>>()?,
                None => Vec::new(),
            };
            let direct = predicate.get("is_direct").map(Json::as_bool).transpose()?;
            Condition::Damage(tags, direct)
        }
        "minecraft:match_tool" => Condition::MatchTool(items(mob, json.field("predicate")?)?),
        "minecraft:random_chance" => {
            let chance = json.field("chance")?;
            Condition::Chance(match chance {
                Json::Number(n) => Level::Constant(*n as f32),
                _ if kind(chance)? == "minecraft:enchantment_level" => {
                    level(chance.field("amount")?)?
                }
                _ => return Err("unsupported random chance".into()),
            })
        }
        "minecraft:enchantment_active_check" => Condition::Active(json.field("active")?.as_bool()?),
        "minecraft:weather_check" => {
            known(json, &["type", "thundering"])?;
            Condition::Thundering(json.field("thundering")?.as_bool()?)
        }
        "minecraft:location_check" => {
            known(json, &["type", "predicate"])?;
            let predicate = json.field("predicate")?;
            known(predicate, &["block", "can_see_sky"])?;
            let block = match predicate.get("block") {
                Some(b) => {
                    known(b, &["blocks"])?;
                    Some(tag_name(b.field("blocks")?.as_str()?)?)
                }
                None => None,
            };
            let sky = predicate
                .get("can_see_sky")
                .map(Json::as_bool)
                .transpose()?;
            Condition::Location(block, sky)
        }
        other => return Err(format!("unsupported requirement {other}")),
    })
}

/// The number that `Valimc.Data.EnchantmentParts` gave a part of an effect.
fn number(json: &Json, key: &str) -> R<usize> {
    usize::try_from(json.field(key)?.as_i32()?).map_err(|_| format!("a bad {key}"))
}

fn position_source(json: &Json) -> R<(bool, f32, f32)> {
    known(json, &["type", "offset", "scale"])?;
    let in_box = match json.field("type")?.as_str()? {
        "in_bounding_box" => true,
        "entity_position" => false,
        other => return Err(format!("unsupported particle position {other}")),
    };
    let get = |k: &str, d: f32| -> R<f32> { json.get(k).map(f32_of).unwrap_or(Ok(d)) };
    Ok((in_box, get("offset", 0.0)?, get("scale", 1.0)?))
}

fn velocity_source(json: &Json) -> R<(f32, FloatProvider)> {
    known(json, &["movement_scale", "base"])?;
    Ok((
        json.get("movement_scale").map(f32_of).unwrap_or(Ok(0.0))?,
        match json.get("base") {
            Some(b) => float_provider(b)?,
            None => FloatProvider::Constant(0.0),
        },
    ))
}

pub(super) fn effect(json: &Json) -> R<Effect> {
    let lv = |k: &str| level(json.field(k)?);
    Ok(match kind(json)? {
        "minecraft:all_of" => Effect::AllOf(
            json.field("effects")?
                .as_array()?
                .iter()
                .map(effect)
                .collect::<R<_>>()?,
        ),
        "minecraft:apply_mob_effect" => Effect::MobEffect {
            effects: names(json.field("to_apply")?)?,
            min_duration: lv("min_duration")?,
            max_duration: lv("max_duration")?,
            min_amplifier: lv("min_amplifier")?,
            max_amplifier: lv("max_amplifier")?,
        },
        "minecraft:ignite" => Effect::Ignite(lv("duration")?),
        "minecraft:damage_entity" => Effect::DamageEntity(
            lv("min_damage")?,
            lv("max_damage")?,
            json.field("damage_type")?.as_str()?.to_owned(),
        ),
        "minecraft:change_item_damage" => Effect::ChangeItemDamage(lv("amount")?),
        "minecraft:apply_exhaustion" => Effect::Exhaustion(lv("amount")?),
        "minecraft:apply_impulse" => Effect::Impulse(
            vec3(json.field("direction")?)?,
            vec3(json.field("coordinate_scale")?)?,
            lv("magnitude")?,
        ),
        "minecraft:play_sound" => Effect::Sound(
            names(json.field("sound")?)?,
            float_provider(json.field("volume")?)?,
            float_provider(json.field("pitch")?)?,
        ),
        "minecraft:spawn_particles" => Effect::Particles(Box::new(Particles {
            particle: number(json, "particle")?,
            horizontal: position_source(json.field("horizontal_position")?)?,
            vertical: position_source(json.field("vertical_position")?)?,
            horizontal_velocity: velocity_source(json.field("horizontal_velocity")?)?,
            vertical_velocity: velocity_source(json.field("vertical_velocity")?)?,
            speed: match json.get("speed") {
                Some(s) => float_provider(s)?,
                None => FloatProvider::Constant(0.0),
            },
        })),
        "minecraft:summon_entity" => Effect::Summon(
            names(json.field("entity")?)?,
            json.get("join_team")
                .map(Json::as_bool)
                .unwrap_or(Ok(false))?,
        ),
        "minecraft:explode" => Effect::Explode(
            number(json, "explosion")?,
            lv("radius")?,
            json.get("knockback_multiplier").map(level).transpose()?,
        ),
        "minecraft:replace_disk" | "minecraft:replace_block" | "minecraft:set_block_properties" => {
            Effect::Place {
                placer: number(json, "placer")?,
                offset: json.get("offset").map(veci).unwrap_or(Ok([0; 3]))?,
                disk: match json.get("radius") {
                    Some(_) => Some((lv("radius")?, lv("height")?)),
                    None => None,
                },
                event: json
                    .get("trigger_game_event")
                    .map(|e| e.as_str().map(str::to_owned))
                    .transpose()?,
            }
        }
        "minecraft:run_function" => Effect::Function(json.field("function")?.as_str()?.to_owned()),
        "minecraft:attribute" => Effect::Attribute(
            json.field("attribute")?.as_str()?.to_owned(),
            json.field("id")?.as_str()?.to_owned(),
            lv("amount")?,
            operation(json.field("operation")?.as_str()?)?,
        ),
        other => return Err(format!("unsupported effect {other}")),
    })
}

fn operation(name: &str) -> R<u8> {
    Ok(match name {
        "add_value" => 0,
        "add_multiplied_base" => 1,
        "add_multiplied_total" => 2,
        other => return Err(format!("unsupported operation {other}")),
    })
}

fn target(name: &str) -> R<Target> {
    Ok(match name {
        "attacker" => Target::Attacker,
        "damaging_entity" => Target::DamagingEntity,
        "victim" => Target::Victim,
        other => return Err(format!("unsupported enchantment target {other}")),
    })
}

const VALUES: [(&str, ValueHook); 16] = [
    ("minecraft:damage_protection", ValueHook::DamageProtection),
    ("minecraft:item_damage", ValueHook::ItemDamage),
    ("minecraft:ammo_use", ValueHook::AmmoUse),
    (
        "minecraft:projectile_piercing",
        ValueHook::ProjectilePiercing,
    ),
    ("minecraft:block_experience", ValueHook::BlockExperience),
    ("minecraft:mob_experience", ValueHook::MobExperience),
    ("minecraft:repair_with_xp", ValueHook::RepairWithXp),
    (
        "minecraft:trident_return_acceleration",
        ValueHook::TridentReturnAcceleration,
    ),
    (
        "minecraft:fishing_time_reduction",
        ValueHook::FishingTimeReduction,
    ),
    ("minecraft:fishing_luck_bonus", ValueHook::FishingLuckBonus),
    ("minecraft:damage", ValueHook::Damage),
    (
        "minecraft:smash_damage_per_fallen_block",
        ValueHook::SmashDamagePerFallenBlock,
    ),
    ("minecraft:knockback", ValueHook::Knockback),
    (
        "minecraft:armor_effectiveness",
        ValueHook::ArmorEffectiveness,
    ),
    ("minecraft:projectile_count", ValueHook::ProjectileCount),
    ("minecraft:projectile_spread", ValueHook::ProjectileSpread),
];

const ENTITY: [(&str, EntityHook); 4] = [
    ("minecraft:tick", EntityHook::Tick),
    (
        "minecraft:projectile_spawned",
        EntityHook::ProjectileSpawned,
    ),
    ("minecraft:hit_block", EntityHook::HitBlock),
    (
        "minecraft:post_piercing_attack",
        EntityHook::PostPiercingAttack,
    ),
];

fn requirements(mob: &MobFacts, entry: &Json) -> R<Option<Condition>> {
    entry
        .get("requirements")
        .map(|r| condition(mob, r))
        .transpose()
}

/// Each of the list `json` as `read` makes it, but those it does not know.
fn known_of<T>(json: &Json, left_out: &mut Vec<String>, read: impl Fn(&Json) -> R<T>) -> R<Vec<T>> {
    let mut out = Vec::new();
    for entry in json.as_array()? {
        match read(entry) {
            Ok(value) => out.push(value),
            Err(reason) => left_out.push(reason),
        }
    }
    Ok(out)
}

fn definition(mob: &MobFacts, name: &str, json: &Json, out: &mut Vec<String>) -> R<Definition> {
    let mut d = Definition {
        name: name.to_owned(),
        max_level: json.get("max_level").map(Json::as_i32).unwrap_or(Ok(1))?,
        ..Definition::default()
    };
    for group in json.field("slots")?.as_array()? {
        d.slots |= slot_group(group.as_str()?)?;
    }
    for (key, value) in json.field("effects")?.entries()? {
        let before = out.len();
        if let Some((_, hook)) = VALUES.iter().find(|(k, _)| k == key) {
            let effects = known_of(value, out, |e| {
                Ok((value_effect(e.field("effect")?)?, requirements(mob, e)?))
            })?;
            d.values.insert(*hook, effects);
        } else if let Some((_, hook)) = ENTITY.iter().find(|(k, _)| k == key) {
            let effects = known_of(value, out, |e| {
                Ok((effect(e.field("effect")?)?, requirements(mob, e)?))
            })?;
            d.entity.insert(*hook, effects);
        } else {
            match key.as_str() {
                "minecraft:crossbow_charge_time" => {
                    d.unconditioned
                        .insert(Unconditioned::CrossbowChargeTime, value_effect(value)?);
                }
                "minecraft:trident_spin_attack_strength" => {
                    d.unconditioned.insert(
                        Unconditioned::TridentSpinAttackStrength,
                        value_effect(value)?,
                    );
                }
                "minecraft:equipment_drops" => {
                    d.equipment_drops = known_of(value, out, |e| {
                        // `equipmentDropsCodec`: the victim is always the affected.
                        Ok((
                            target(e.field("enchanted")?.as_str()?)?,
                            match e.get("affected") {
                                Some(a) => target(a.as_str()?)?,
                                None => Target::Victim,
                            },
                            value_effect(e.field("effect")?)?,
                            requirements(mob, e)?,
                        ))
                    })?;
                }
                "minecraft:post_attack" => {
                    d.post_attack = known_of(value, out, |e| {
                        Ok(Targeted {
                            enchanted: target(e.field("enchanted")?.as_str()?)?,
                            affected: target(e.field("affected")?.as_str()?)?,
                            effect: effect(e.field("effect")?)?,
                            condition: requirements(mob, e)?,
                        })
                    })?;
                }
                "minecraft:location_changed" => {
                    d.location_changed = known_of(value, out, |e| {
                        Ok((effect(e.field("effect")?)?, requirements(mob, e)?))
                    })?;
                }
                "minecraft:attributes" => {
                    for e in value.as_array()? {
                        d.attributes.push(AttributeEffect {
                            attribute: e.field("attribute")?.as_str()?.to_owned(),
                            id: e.field("id")?.as_str()?.to_owned(),
                            amount: level(e.field("amount")?)?,
                            operation: operation(e.field("operation")?.as_str()?)?,
                        });
                    }
                }
                "minecraft:damage_immunity" => {
                    d.immunity = known_of(value, out, |e| requirements(mob, e))?;
                }
                "minecraft:prevent_armor_change" => d.prevent_armor_change = true,
                "minecraft:prevent_equipment_drop" => d.prevent_equipment_drop = true,
                "minecraft:crossbow_charging_sounds" => {
                    for e in value.as_array()? {
                        let get = |k: &str| -> R<Option<String>> {
                            e.get(k).map(|s| s.as_str().map(str::to_owned)).transpose()
                        };
                        d.charging_sounds
                            .push((get("start")?, get("mid")?, get("end")?));
                    }
                }
                "minecraft:trident_sound" => d.trident_sounds = names(value)?,
                other => return Err(format!("unsupported effect component {other}")),
            }
        }
        for reason in &mut out[before..] {
            *reason = format!("{key}: {reason}");
        }
    }
    d.questions = questions(&d);
    Ok(d)
}

fn questions(d: &Definition) -> Vec<Question> {
    fn within(condition: &Condition, found: &mut Vec<usize>) {
        match condition {
            Condition::AllOf(terms) | Condition::AnyOf(terms) => {
                terms.iter().for_each(|term| within(term, found))
            }
            Condition::Inverted(term) => within(term, found),
            Condition::Asked(number) => found.push(*number),
            _ => {}
        }
    }
    let mut out = Vec::new();
    let mut add = |component: &str, strikes: bool, condition: &Option<Condition>| {
        let mut found = Vec::new();
        if let Some(condition) = condition {
            within(condition, &mut found);
        }
        out.extend(found.into_iter().map(|number| Question {
            component: component.to_owned(),
            strikes,
            number,
        }));
    };
    for (name, hook) in VALUES {
        let strikes = matches!(
            hook,
            ValueHook::Damage
                | ValueHook::SmashDamagePerFallenBlock
                | ValueHook::Knockback
                | ValueHook::ArmorEffectiveness
        );
        for (_, condition) in d.values.get(&hook).into_iter().flatten() {
            add(name, strikes, condition);
        }
    }
    for (name, hook) in ENTITY {
        for (_, condition) in d.entity.get(&hook).into_iter().flatten() {
            add(name, false, condition);
        }
    }
    for t in &d.post_attack {
        let strikes = t.enchanted != Target::Victim;
        add("minecraft:post_attack", strikes, &t.condition);
    }
    for (enchanted, _, _, condition) in &d.equipment_drops {
        let strikes = *enchanted != Target::Victim;
        add("minecraft:equipment_drops", strikes, condition);
    }
    for (_, condition) in &d.location_changed {
        add("minecraft:location_changed", false, condition);
    }
    for condition in &d.immunity {
        add("minecraft:damage_immunity", false, condition);
    }
    out
}

impl Engine {
    /// The engine from the definitions (`enchantments` of
    /// `registry/enchantments.json`), resolving names through `mob`.
    pub fn parse(json: &Json, mob: &MobFacts) -> Result<Engine, String> {
        let mut engine = Engine::default();
        for (name, def) in json.entries()? {
            let mut left_out = Vec::new();
            let read = definition(mob, name, def, &mut left_out);
            engine
                .definitions
                .insert(name.clone(), read.map_err(|e| format!("{name}: {e}"))?);
            engine.asks |= engine.definitions[name].questions.len() > 0;
            let left_out = left_out.into_iter().map(|reason| (name.clone(), reason));
            engine.unsupported.extend(left_out);
        }
        Ok(engine)
    }
}
