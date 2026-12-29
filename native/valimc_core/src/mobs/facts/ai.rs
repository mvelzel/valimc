//! The AI facts (`Valimc.AI.Facts`, `ai_facts.json`): per modelled mob its
//! head limits, ambient sound, path malus and the goals vanilla registers;
//! the path types and their default malus; the items whose
//! `mob_visibility` hides their wearer; a shulker's look axes and the swing
//! packet's fields. `Mth.atan2`'s tables are `physics::mob`'s and each
//! state's path type and flags the path crate's (`path_facts_init`).

use super::{Context, Slot, float_bits, hex_bytes, int, map, optional_string, string};
use crate::mobs::living::enchant::{FloatProvider, float_provider};
use crate::physics::cells::CellMap;
use crate::worldgen::json::Json;

/// `Goal.Flag` bits.
pub const MOVE: u8 = 1;
pub const LOOK: u8 = 2;
pub const JUMP: u8 = 4;
pub const TARGET: u8 = 8;

/// A goal vanilla registers: its priority, class name and flags.
#[derive(Debug, Clone, PartialEq)]
pub struct GoalFact {
    pub priority: i32,
    pub name: String,
    pub flags: u8,
}

/// One modelled mob's AI facts (`Facts.mob/1`).
#[derive(Debug, Clone, PartialEq)]
pub struct AiMob {
    pub max_head_y_rot: f64,
    pub max_head_x_rot: f64,
    pub head_rot_speed: f64,
    pub ambient_sound: Option<String>,
    pub ambient_interval: i32,
    pub volume: f64,
    pub step: StepSound,
    pub monster: bool,
    /// Per path type ordinal: the type's default malus with the mob's
    /// overrides.
    pub malus: Vec<f64>,
    pub goals: Vec<GoalFact>,
    pub targets: Vec<GoalFact>,
}

/// An item's `mob_visibility` (`Facts.visibility/1`).
#[derive(Debug, Clone, PartialEq)]
pub struct Visibility {
    pub visibility: f64,
    pub slot: Slot,
    /// The entity types it hides its wearer from.
    pub types: Vec<u16>,
}

/// What a mob's step sounds like (`playStepSound`, where its movement
/// emission has sounds), as the type's default makes it.
#[derive(Debug, Clone, Default, PartialEq)]
pub enum StepSound {
    /// Nothing is heard.
    #[default]
    Silent,
    /// The block's own.
    Block,
    /// Its own, at a volume and pitch.
    Own(String, f32, f32),
}

/// How a block's steps and landings sound (`SoundType`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Step {
    pub volume: f32,
    pub pitch: f32,
    /// `isWoodSoundType`.
    pub wood: bool,
    /// The step's and the fall's sound events, -1 for none.
    pub step: i32,
    pub fall: i32,
    pub liquid: bool,
    /// `#crystal_sound_blocks`: it chimes.
    pub crystal: bool,
}

/// A modifier a swallowed block gives a sulfur cube.
#[derive(Debug, Clone, PartialEq)]
pub struct CubeModifier {
    pub attribute: String,
    pub id: String,
    pub amount: f64,
    pub operation: u8,
}

/// `SulfurCubeArchetype.ExplosionData`: a cube its block makes explode.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CubeBlast {
    pub power: f64,
    pub fire: bool,
    pub fuse: i32,
}

/// `SulfurCubeArchetype.ContactDamage`: what a cube's touch deals.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CubeContact {
    /// Its damage type.
    pub kind: u16,
    pub amount: FloatProvider,
    /// The cube is its source for other mobs too, not only for players.
    pub attributed: bool,
}

/// What a swallowed item makes of a sulfur cube: the archetypes whose tags
/// hold it, one over the other in registry order.
#[derive(Debug, Clone, PartialEq)]
pub struct CubeTraits {
    pub modifiers: Vec<CubeModifier>,
    /// It floats in liquids.
    pub buoyant: bool,
    pub blast: Option<CubeBlast>,
    pub contacts: Vec<CubeContact>,
    /// How far a hit throws it across and up.
    pub power: [f32; 2],
    pub hit_sound: i32,
    pub push_sound: i32,
    /// The push that sounds, and the seconds until the next one does.
    pub push_threshold: f32,
    pub push_cooldown: f32,
    /// The archetypes that do something to the blocks about it, by the names the enchantment
    /// engine has them by.
    pub effects: Vec<String>,
}

/// The sulfur cube's archetypes (`SULFUR_CUBE_ARCHETYPE`), by swallowed
/// item.
#[derive(Debug, Clone, PartialEq)]
pub struct CubeArchetypes {
    /// An item of no archetype, and none at all.
    pub fallback: CubeTraits,
    pub items: CellMap<i32, CubeTraits>,
}

/// A sound event's id, -1 for none.
fn sound(json: &Json) -> Result<i32, String> {
    match json {
        Json::Null => Ok(-1),
        id => int(id),
    }
}

impl CubeArchetypes {
    pub fn of(&self, item: Option<i32>) -> &CubeTraits {
        item.and_then(|i| self.items.get(&i))
            .unwrap_or(&self.fallback)
    }

    fn parse(ctx: &Context, json: &Json) -> Result<CubeArchetypes, String> {
        // Every archetype and the fallback settle these.
        fn settings(ctx: &Context, row: &Json, traits: &mut CubeTraits) -> Result<(), String> {
            let f = |key: &str| Ok::<f32, String>(row.field(key)?.as_f64()? as f32);
            traits.power = [f("horizontal_power")?, f("vertical_power")?];
            let named = |key: &str| match row.field(key)? {
                Json::String(name) => ctx.sound(name),
                id => sound(id),
            };
            traits.hit_sound = named("hit_sound")?;
            traits.push_sound = named("push_sound")?;
            traits.push_threshold = f("push_threshold")?;
            traits.push_cooldown = f("push_cooldown")?;
            Ok(())
        }
        let mut fallback = CubeTraits {
            modifiers: Vec::new(),
            buoyant: false,
            blast: None,
            contacts: Vec::new(),
            power: [0.0; 2],
            hit_sound: 0,
            push_sound: 0,
            push_threshold: 0.0,
            push_cooldown: 0.0,
            effects: Vec::new(),
        };
        settings(ctx, json.field("fallback")?, &mut fallback)?;
        let mut items: CellMap<i32, CubeTraits> = CellMap::default();
        for row in json.field("archetypes")?.as_array()? {
            let modifiers = row
                .field("modifiers")?
                .as_array()?
                .iter()
                .map(|m| {
                    Ok(CubeModifier {
                        attribute: string(m.field("attribute")?)?,
                        id: string(m.field("id")?)?,
                        amount: m.field("amount")?.as_f64()?,
                        operation: super::families::operation(m.field("operation")?.as_str()?)?,
                    })
                })
                .collect::<Result<Vec<_>, String>>()?;
            let present = |key: &str| row.field(key).ok().filter(|v| !matches!(v, Json::Null));
            let blast = present("explosion")
                .map(|b| {
                    Ok::<_, String>(CubeBlast {
                        power: b.field("power")?.as_f64()?,
                        fire: b.field("fire")?.as_bool()?,
                        fuse: int(b.field("fuse")?)?,
                    })
                })
                .transpose()?;
            let contact = present("contact")
                .map(|c| {
                    let name = c.field("type")?.as_str()?;
                    Ok::<_, String>(CubeContact {
                        kind: ctx
                            .damage_types
                            .id(name)
                            .ok_or_else(|| format!("unknown damage type {name}"))?,
                        amount: float_provider(c.field("amount")?)?,
                        attributed: c.field("attributed")?.as_bool()?,
                    })
                })
                .transpose()?;
            let buoyant = row.field("buoyant")?.as_bool()?;
            let effects = match row.get("location_based_effects") {
                Some(Json::Array(effects)) if !effects.is_empty() => Some(format!(
                    "sulfur_cube_archetype/{}",
                    row.field("name")?.as_str()?
                )),
                _ => None,
            };
            let held = match row.field("items")? {
                Json::Array(names) => names
                    .iter()
                    .map(|name| ctx.item(name.as_str()?))
                    .collect::<Result<Vec<_>, _>>()?,
                tag => ctx
                    .tags
                    .get("minecraft:item", tag.as_str()?)
                    .unwrap_or_default()
                    .to_vec(),
            };
            for item in held {
                let traits = items.entry(item).or_insert_with(|| fallback.clone());
                traits.modifiers.extend(modifiers.iter().cloned());
                traits.buoyant |= buoyant;
                traits.blast = blast.or(traits.blast);
                traits.contacts.extend(contact);
                traits.effects.extend(effects.clone());
                settings(ctx, row, traits)?;
            }
        }
        Ok(CubeArchetypes { fallback, items })
    }
}

#[derive(Debug)]
pub struct AiFacts {
    /// Path type names and default malus by ordinal.
    pub path_types: Vec<(String, f64)>,
    /// By entity type id.
    pub mobs: CellMap<u16, AiMob>,
    /// By item id.
    pub visibility: CellMap<i32, Visibility>,
    /// A shulker's `[fx, fy, fz, rx, ry, rz]` per face.
    pub shulker_look: Vec<[f32; 6]>,
    /// The swing packet's fields after the entity id (main hand).
    pub swing_fields: Vec<u8>,
    /// By block id.
    steps: Vec<Option<Step>>,
    /// None where the facts do not hold them (a test's).
    pub cubes: Option<CubeArchetypes>,
}

fn step_sound(row: Option<&Json>) -> Result<StepSound, String> {
    Ok(match row {
        None | Some(Json::Null) => StepSound::Silent,
        Some(Json::String(_)) => StepSound::Block,
        Some(row) => match row.as_array()? {
            [name, volume, pitch] => {
                StepSound::Own(string(name)?, float_bits(volume)?, float_bits(pitch)?)
            }
            _ => return Err("bad step sound".into()),
        },
    })
}

fn flag(name: &str) -> Result<u8, String> {
    Ok(match name {
        "move" => MOVE,
        "look" => LOOK,
        "jump" => JUMP,
        "target" => TARGET,
        other => return Err(format!("unknown goal flag {other}")),
    })
}

fn goals(json: &Json) -> Result<Vec<GoalFact>, String> {
    json.as_array()?
        .iter()
        .map(|g| match g.as_array()? {
            [priority, name, flags] => Ok(GoalFact {
                priority: int(priority)?,
                name: string(name)?,
                flags: flags
                    .as_array()?
                    .iter()
                    .map(|f| f.as_str().and_then(flag))
                    .try_fold(0, |acc, f| f.map(|f| acc | f))?,
            }),
            _ => Err("bad goal".into()),
        })
        .collect()
}

impl AiFacts {
    pub(crate) fn parse(ctx: &Context, json: &Json) -> Result<AiFacts, String> {
        let path_types = json
            .field("path_types")?
            .as_array()?
            .iter()
            .map(|t| Ok((string(t.field("name")?)?, t.field("malus")?.as_f64()?)))
            .collect::<Result<Vec<_>, String>>()?;
        let mut mobs = CellMap::default();
        for (name, row) in json.field("mobs")?.entries()? {
            let f = |k: &str| row.field(k).map_err(|e| format!("{name}: {e}"));
            let mut malus: Vec<f64> = path_types.iter().map(|t| t.1).collect();
            for (path_type, v) in f("malus")?.entries()? {
                let i = path_types
                    .iter()
                    .position(|t| t.0 == *path_type)
                    .ok_or_else(|| format!("{name}: unknown path type {path_type}"))?;
                malus[i] = v.as_f64()?;
            }
            let mob = AiMob {
                max_head_y_rot: f("max_head_y_rot")?.as_f64()?,
                max_head_x_rot: f("max_head_x_rot")?.as_f64()?,
                head_rot_speed: f("head_rot_speed")?.as_f64()?,
                ambient_sound: optional_string(row.get("ambient_sound"))?,
                ambient_interval: int(f("ambient_sound_interval")?)?,
                volume: f("sound_volume")?.as_f64()?,
                step: step_sound(row.get("step"))?,
                monster: f("monster")?.as_bool()?,
                malus,
                goals: goals(f("goals")?)?,
                targets: goals(f("targets")?)?,
            };
            mobs.insert(ctx.entity(name)?, mob);
        }
        let visibility = map(json.field("mob_visibility")?, |_, row| {
            Ok(Visibility {
                visibility: row.field("visibility")?.as_f64()?,
                slot: Slot::parse(row.field("slot")?.as_str()?)?,
                types: row
                    .field("types")?
                    .as_array()?
                    .iter()
                    .map(|t| ctx.entity(t.as_str()?))
                    .collect::<Result<_, _>>()?,
            })
        })?
        .into_iter()
        .map(|(item, v)| Ok((ctx.item(&item)?, v)))
        .collect::<Result<CellMap<_, _>, String>>()?;
        let shulker_look = json
            .field("shulker_look")?
            .as_array()?
            .iter()
            .map(|row| {
                let v = row.as_array()?;
                if v.len() != 6 {
                    return Err("bad shulker look row".to_string());
                }
                let mut out = [0.0f32; 6];
                for (o, j) in out.iter_mut().zip(v) {
                    *o = float_bits(j)?;
                }
                Ok(out)
            })
            .collect::<Result<Vec<_>, String>>()?;
        let steps = json.field("step_sounds")?;
        let kinds = steps
            .field("types")?
            .as_array()?
            .iter()
            .map(|row| match row.as_array()? {
                [
                    volume,
                    pitch,
                    wood,
                    step,
                    fall,
                    liquid,
                    crystal,
                    _place,
                    _set,
                ] => Ok(Step {
                    volume: float_bits(volume)?,
                    pitch: float_bits(pitch)?,
                    wood: wood.as_bool()?,
                    step: sound(step)?,
                    fall: sound(fall)?,
                    liquid: liquid.as_bool()?,
                    crystal: crystal.as_bool()?,
                }),
                _ => Err("bad step sound".into()),
            })
            .collect::<Result<Vec<_>, String>>()?;
        let steps = steps
            .field("blocks")?
            .as_array()?
            .iter()
            .map(|i| Ok(kinds.get(int(i)? as usize).copied()))
            .collect::<Result<Vec<_>, String>>()?;
        Ok(AiFacts {
            path_types,
            mobs,
            visibility,
            shulker_look,
            swing_fields: hex_bytes(json.field("swing_fields")?)?,
            steps,
            cubes: json
                .get("sulfur_cube_archetypes")
                .map(|c| CubeArchetypes::parse(ctx, c))
                .transpose()?,
        })
    }

    /// `Facts.mob/1` by entity type id.
    pub fn mob(&self, id: u16) -> Option<&AiMob> {
        self.mobs.get(&id)
    }

    /// How steps on block `id` and landings sound.
    pub fn step(&self, id: u16) -> Option<Step> {
        self.steps.get(usize::from(id)).copied().flatten()
    }

    /// The path type's ordinal by name (`PathType`).
    pub fn path_type(&self, name: &str) -> Option<usize> {
        self.path_types.iter().position(|t| t.0 == name)
    }

    /// `Facts.swing_fields/1`: the off hand's swaps the hand's id.
    pub fn swing_fields(&self, off_hand: bool) -> Vec<u8> {
        let mut fields = self.swing_fields.clone();
        if off_hand && !fields.is_empty() {
            fields[0] = 1;
        }
        fields
    }
}
