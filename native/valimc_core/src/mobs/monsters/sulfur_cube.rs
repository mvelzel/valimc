//! Sulfur cubes (VMC-043m6, vanilla's `SulfurCube` over `AbstractCubeMob`):
//! ageable cubes of two sizes that hurt no one. A small one is a baby and
//! grows up into a big one, which swallows a block and becomes a ball of it.
//!
//! An empty cube hops as a slime does (`cube::steer`), after players holding
//! what it eats and after items it could swallow. With a block it has no
//! goals and never moves by itself: the block's archetypes
//! (`facts::ai::CubeArchetypes`) say how it bounces, slides, floats and
//! flies off when hit (`knocked`), whether its touch hurts and whether it
//! explodes. Players walking into it push it (`push`); most hits only throw
//! it (`own_hurt`).
//!
//! What the block changes is applied as its tick finds another block in it
//! (`change`, `collectEquipmentChanges`); its mind holds which one acts on
//! it (`CubeOwn::applied`), so a cube read back from a save takes it on again
//! at its first tick.

use super::cube::{self, CubeFloat, CubeOwn, KeepOnJumping, RandomDirection};
use super::{entity, flag, int, item, item_tag, value};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{self, f};
use crate::mobs::ai::goal::{Goal, JUMP, LOOK, MOVE};
use crate::mobs::ai::goals::{ItemTest, Tempt};
use crate::mobs::ai::hooks::{Hooks, Tag};
use crate::mobs::ai::leash;
use crate::mobs::ai::selector::{self, Which};
use crate::mobs::ai::spawn;
use crate::mobs::ai::turn::{Seen, Turn};
use crate::mobs::ai::{Extra, Selector};
use crate::mobs::animals::{self, age, can_age_up};
use crate::mobs::combat::{self, Event, Family, Hit, Knock, Outcome, Rules, SoundKind, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::facts::ai::{CubeArchetypes, CubeContact, CubeTraits};
use crate::mobs::kinds::interact::{Done, Drop, Hand, InteractEvent, Launch};
use crate::mobs::kinds::{
    self, Interaction, Kind, Outcome as Interacted, Registered, Registration,
};
use crate::mobs::level::Level;
use crate::mobs::living::enchant::{Draws, Own};
use crate::mobs::living::facts::tag;
use crate::mobs::living::{body as living_body, health, items, mob as living_mob};
use crate::mobs::model::{Body, FamilyData, Mob, MotionSet, NativeMob, Number, Slot};
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{Entity, GameMode, Ref, SensedItem, inflate, intersects};
use crate::mobs::term::{Atom, Map, Value};
use crate::physics::Aabb;
use crate::physics::mob::Ball;

pub const SULFUR_CUBE: &str = "minecraft:sulfur_cube";

const SPEED: &str = "minecraft:movement_speed";
const MAX_HEALTH: &str = "minecraft:max_health";
const KNOCKBACK_RESISTANCE: &str = "minecraft:knockback_resistance";
/// `AgeableMob.BABY_START_AGE`.
const NEWBORN: i64 = -24_000;
/// How long a sheared cube swallows nothing it finds.
const FULL_TICKS: i64 = 100;

/// What tempts a baby and an adult (`Hooks::item`).
const FOOD: Tag = 0;
const SWALLOWED: Tag = 1;

pub struct SulfurCube {
    types: [&'static str; 1],
    type_id: u16,
    /// Its type's width, height and eye height.
    size: [f64; 3],
    levitation: i32,
    archetypes: CubeArchetypes,
    food: Vec<i32>,
    swallowable: Vec<i32>,
    shears: i32,
    flint_and_steel: i32,
    fire_charge: i32,
    golden_dandelion: i32,
    lockable: bool,
}

/// The item of the block it holds.
pub fn block(mob: &Mob) -> Option<i32> {
    mob.equipment.get(Slot::Body).and_then(items::item_id)
}

fn primed(data: &FamilyData) -> bool {
    int(data, "fuse") >= 0
}

fn tiny(data: &FamilyData) -> bool {
    int(data, "size") <= 1
}

fn baby(data: &FamilyData) -> bool {
    age(data) < 0
}

/// The item whose block acts on it now.
fn applied(mob: &Mob) -> Option<i32> {
    let state = mob.ai.as_ref()?.state.as_ref()?;
    state.own.family::<CubeOwn>()?.applied
}

// A change to the cube's own state outside its turn, once it has a mind.
fn change_own(mob: &mut Mob, change: impl FnOnce(&mut CubeOwn)) {
    if let Some(state) = mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        let mut own = state.own.family::<CubeOwn>().cloned().unwrap_or_default();
        change(&mut own);
        state.own.family = Some(Box::new(own));
    }
}

/// `setSize(size, true)`: its size (1 to 127), maximum health four a size,
/// movement speed `0.2F + 0.1F * size` and full health; the smallest is a
/// baby.
pub fn set_size(facts: &MobFacts, type_id: u16, mob: &mut Mob, data: &mut FamilyData, size: i64) {
    let size = size.clamp(1, 127);
    mob.attributes.entry(MAX_HEALTH).base = Some((4 * size) as f64);
    mob.attributes.entry(SPEED).base = Some(f(f(0.2) + f(f(0.1) * size as f64)));
    let max = crate::mobs::ai::hooks::attribute(facts, type_id, mob, MAX_HEALTH);
    let h = &mut mob.living.health;
    h.maximum = max;
    h.value = fmath::emin(h.value, max);
    health::set(h, max);
    data.set("size", Value::Int(size));
    if size == 1 && !baby(data) {
        data.set_age(NEWBORN);
    }
}

/// `setSpawnSize`: a baby is small, an adult big.
pub fn spawn_size(t: &mut Turn) {
    let size = if baby(t.data()) { 1 } else { 2 };
    resized(t, size);
}

// `set_size` in its turn, which goes on with its new dimensions.
fn resized(t: &mut Turn, size: i64) {
    let facts = t.level.facts;
    let type_id = t.type_id;
    let body = &mut t.mob.body;
    set_size(facts, type_id, &mut body.mob, &mut body.data, size);
    if let Some(ty) = facts.entities.get(type_id) {
        let [w, h, e] = scaled([ty.width, ty.height, ty.eye_height], size);
        (t.width, t.height, t.eye) = (w as f64, h as f64, e as f64);
    }
}

fn scaled([w, h, e]: [f64; 3], size: i64) -> [f32; 3] {
    let s = size as f32;
    [w as f32 * s, h as f32 * s, e as f32 * s]
}

// `Mth.clampedMap(value, from, to, -1, 1)`.
fn clamped_map(value: f64, from: f64, to: f64) -> f64 {
    let factor = (value - from) / (to - from);
    if factor < 0.0 {
        -1.0
    } else if factor > 1.0 {
        1.0
    } else {
        -1.0 + factor * 2.0
    }
}

// `Vec2.rotate`.
fn rotate([x, y]: [f32; 2], angle: f32) -> [f32; 2] {
    let cos = crate::mobs::mth::cos(angle as f64);
    let sin = crate::mobs::mth::sin(angle as f64);
    [x * cos - y * sin, y * cos + x * sin]
}

fn sub(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
}

/// The push of a hit on a cube with a block (`SulfurCube.knockback`): its
/// direction turns by how far off the cube's middle the attacker looks, the
/// block's power goes from across to up the lower it looks at it and turns
/// by how far above or below it stands, all by the root of the damage and
/// what the block lets through.
pub fn strike(
    position: [f64; 3],
    [width, height]: [f32; 2],
    aim: &combat::Aim,
    knock: Knock,
    damage: f64,
    power: [f32; 2],
    resistance: f64,
) -> [f64; 3] {
    let [x, y, z] = position;
    let (w, h) = (width as f64 / 2.0, height as f64);
    let middle = |a: f64, b: f64| a + 0.5 * (b - a);
    let center = [middle(x - w, x + w), middle(y, y + h), middle(z - w, z + w)];
    let look = fmath::normalize(aim.look);
    // `applyHorizontalHitAngleScale`.
    let to = fmath::normalize(sub(center, aim.eye));
    let off = (look[0] * to[2] - look[2] * to[0]).atan2(look[0] * to[0] + look[2] * to[2]) as f32;
    let [xd, zd] = rotate(knock.direction.map(|v| v as f32), off * 1.6);
    // `applyVerticalHitAnglePowerTransfer`.
    let half = (0.5 * height) as f64;
    let end = |dy: f64| fmath::normalize(sub([center[0], center[1] + dy, center[2]], aim.eye))[1];
    let factor = clamped_map(look[1], end(half), end(-half)) as f32;
    let mut moved = (factor * 0.5).abs();
    if factor < 0.0 {
        moved = -moved;
    }
    let turned = [power[0] * (1.0 - moved), power[1] * (1.0 + moved)];
    // `applyVerticalPositionAnglePowerRotation`.
    let feet = sub(position, aim.feet);
    let slope = (-feet[1]).atan2((feet[0] * feet[0] + feet[2] * feet[2]).sqrt()) as f32;
    let mut out = rotate(turned, -slope * 0.8);
    let ratio = |a: f32, b: f32| if b > 0.0 { a.abs() / b } else { 0.0 };
    let most = ratio(out[0], power[0]).max(ratio(out[1], power[1]));
    if most > 1.0 {
        out = out.map(|v| v * (1.0 / most));
    }
    let extra = if knock.effect {
        knock.power as f32 * 0.25
    } else {
        1.0
    };
    let scale = (damage as f32 as f64).sqrt() as f32 * extra;
    let left = (1.0 - resistance) as f32;
    let across = (out[0] * scale * left * 0.4).clamp(-128.0, 128.0) as f64;
    let up = (out[1] * scale * left).clamp(-128.0, 128.0) as f64;
    let along = fmath::normalize([xd as f64, 0.0, zd as f64]);
    [-along[0] * across, up * 1.2, -along[2] * across]
}

impl SulfurCube {
    pub fn new(facts: &MobFacts) -> Result<SulfurCube, String> {
        let type_id = entity(facts, SULFUR_CUBE)?;
        let t = facts.entities.get(type_id).ok_or("no sulfur cube type")?;
        Ok(SulfurCube {
            types: [SULFUR_CUBE],
            type_id,
            size: [t.width, t.height, t.eye_height],
            levitation: super::effect(facts, "minecraft:levitation")?,
            archetypes: facts
                .ai
                .cubes
                .clone()
                .ok_or("no sulfur cube archetypes in the AI facts")?,
            food: item_tag(facts, "minecraft:sulfur_cube_food"),
            swallowable: item_tag(facts, "minecraft:sulfur_cube_swallowable"),
            shears: item(facts, "minecraft:shears")?,
            flint_and_steel: item(facts, "minecraft:flint_and_steel")?,
            fire_charge: item(facts, "minecraft:fire_charge")?,
            golden_dandelion: item(facts, "minecraft:golden_dandelion")?,
            lockable: !facts.entity_tag(type_id, "cannot_be_age_locked"),
        })
    }

    fn data_of() -> Vec<(Atom, Value)> {
        let mut data = animals::ageable();
        data.extend(super::fields(&[
            ("size", Value::Int(1)),
            ("was_on_ground", Value::bool(false)),
            ("from_bucket", Value::bool(false)),
            ("pickup_timer", Value::Int(0)),
            ("push_wait", Value::Int(0)),
            ("fuse", Value::Int(-1)),
            ("max_fuse", Value::Int(-1)),
            ("invulnerable", Value::bool(false)),
        ]));
        data
    }

    fn swallows(&self, item: i32) -> bool {
        self.swallowable.contains(&item)
    }

    /// What the block that acts on it makes of it, in its turn.
    fn turning(&self, t: &Turn) -> &CubeTraits {
        self.archetypes.of(cube::own(t).applied)
    }

    /// The same outside its turn.
    fn traits(&self, mob: &Mob) -> &CubeTraits {
        self.archetypes.of(applied(mob))
    }

    /// `canExplode`.
    fn explosive(&self, body: &Body) -> bool {
        self.traits(&body.mob).blast.is_some()
            && living_mob::alive(&body.mob)
            && !primed(&body.data)
    }

    fn sound_name(&self, body: &Body, which: &str) -> String {
        if tiny(&body.data) {
            format!("minecraft:entity.small_sulfur_cube.{which}")
        } else {
            format!("minecraft:entity.sulfur_cube.{which}")
        }
    }

    /// `primeTime(imminent)` of one that can explode, while TNT explodes:
    /// its fuse is lit, a short one of its own random's in an explosion, and
    /// nothing hurts it from then on. The pitch of its sound.
    fn prime(
        &self,
        fuse: i32,
        data: &mut FamilyData,
        random: &mut LegacyRandom,
        imminent: bool,
    ) -> f64 {
        let ticks = if imminent {
            random.int((fuse / 4).max(1)) + fuse / 8
        } else {
            fuse
        };
        data.set("invulnerable", Value::bool(true));
        data.set("fuse", Value::Int(ticks as i64));
        data.set("max_fuse", Value::Int(ticks as i64));
        random.voice_pitch(if baby(data) { 1.5 } else { 1.0 }) as f64
    }

    // `primeTime` from outside its turn; its tick tells others
    // (`CubeOwn::lit`).
    fn light(&self, rules: &Rules, mob: &mut NativeMob, imminent: bool) -> Option<Event> {
        let uuid = mob.uuid;
        let fuse = self.traits(&mob.body.mob).blast?.fuse;
        let Body { mob: m, data, .. } = &mut mob.body;
        let pitch = self.prime(fuse, data, combat::random(m, &uuid), imminent);
        change_own(m, |o| o.lit = true);
        Some(Event::Sound {
            sound: SoundRef::Name("minecraft:entity.tnt.primed".to_owned()),
            source: super::source(rules.facts, self.type_id),
            volume: self.volume(&mob.body, 1.0),
            pitch,
        })
    }

    /// `collectEquipmentChanges`: the modifiers of the block that acted on
    /// it go and those of `to` come, which acts on it from now on.
    fn change(&self, mob: &mut Mob, to: Option<i32>) {
        for m in &self.archetypes.of(applied(mob)).modifiers {
            mob.attributes.toggle(&m.attribute, &m.id, None);
        }
        for m in &self.archetypes.of(to).modifiers {
            mob.attributes.toggle(
                &m.attribute,
                &m.id,
                Some((Number::Float(m.amount), m.operation as i32)),
            );
        }
        change_own(mob, |o| o.applied = to);
    }

    /// Has the block it holds act on it, as its next tick does.
    pub fn hold(&self, mob: &mut Mob) {
        let held = block(mob);
        self.change(mob, held);
    }

    /// `equipItem`: the block of `stack` into it, where it is an adult that
    /// does not hold the same; what it held drops.
    fn equip(
        &self,
        body: &mut Body,
        facts: &crate::mobs::living::LivingFacts,
        stack: &Value,
    ) -> Option<Vec<Drop>> {
        let held = block(&body.mob);
        if baby(&body.data) || held.is_some() && held == items::item_id(stack) {
            return None;
        }
        let old = body.mob.equipment.get(Slot::Body).cloned();
        let one = items::with_count(stack, 1);
        body.mob.equipment.set(Slot::Body, Some(one));
        living_mob::put_drop_chance(facts, &mut body.mob, Slot::Body, 2.0);
        if held.is_some() {
            self.change(&mut body.mob, items::item_id(stack));
        }
        let height = scaled(self.size, int(&body.data, "size"))[1] as f64;
        Some(
            old.into_iter()
                .map(|stack| Drop {
                    stack,
                    offset: [0.0, height, 0.0],
                    launch: Launch::Own,
                })
                .collect(),
        )
    }

    /// `playerPush` for each player whose box, a block wider and half a
    /// block taller, meets it: away from the player (or what it rides) by
    /// how fast that goes, as far as the block lets it, up a little from the
    /// ground, with the block's push sound; its contact hurts the player.
    fn push(&self, t: &mut Turn) {
        let traits = self.turning(t);
        let own = t.bbox();
        // The players it pushes itself (`doPush`), before those push it.
        if !traits.contacts.is_empty() {
            let pushed: Vec<_> = t
                .sensing
                .players
                .iter()
                .filter(|p| p.alive && p.mode != GameMode::Spectator)
                .filter(|p| intersects(&Entity::<Extra>::Player(p).bounding_box(), &own))
                .map(|p| p.uuid)
                .collect();
            for uuid in pushed {
                SulfurCube::burn(t, traits, uuid);
            }
        }
        for i in 0..t.sensing.players.len() {
            let p = &t.sensing.players[i];
            if !p.alive || p.mode == GameMode::Spectator {
                continue;
            }
            let mut reach = Entity::<Extra>::Player(p).bounding_box();
            let (mut at, mut height) = (p.position, p.height);
            let area = match p.mount {
                None => inflate(&reach, 1.0, 0.5, 1.0),
                Some(m) => {
                    (at, height) = (m.position, m.height);
                    let half = m.width / 2.0;
                    let ridden = Aabb::new(
                        [at[0] - half, at[1], at[2] - half],
                        [at[0] + half, at[1] + height, at[2] + half],
                    );
                    for a in 0..3 {
                        reach.min[a] = reach.min[a].min(ridden.min[a]);
                        reach.max[a] = reach.max[a].max(ridden.max[a]);
                    }
                    inflate(&reach, 1.0, 0.0, 1.0)
                }
            };
            if !intersects(&area, &own) {
                continue;
            }
            let (dx, dz) = (t.x() - at[0], t.z() - at[2]);
            let near = (dx * dx + dz * dz).sqrt() < f(1.3);
            if !(near && at[1] <= t.y() + t.height && at[1] + height > t.y()) {
                continue;
            }
            let (uuid, movement, riding) = (p.uuid, p.movement, p.mount.is_some());
            let left = fmath::emax(0.0, 1.0 - t.attribute(KNOCKBACK_RESISTANCE));
            let away = fmath::normalize([dx, 0.0, dz]);
            let [mx, my, mz] = movement;
            let speed =
                (mx * mx + my * my + mz * mz).sqrt() * 2.0 * f(if riding { 0.16 } else { 0.3 });
            let speed = fmath::clamp(speed, 0.0, 0.5);
            let up = if t.on_ground() { left * f(0.3) } else { 0.0 };
            let v = [away[0] * left * speed, up * speed, away[2] * left * speed];
            let loud = (traits.push_threshold * traits.push_threshold) as f64;
            let hard = v[0] * v[0] + v[1] * v[1] + v[2] * v[2] > loud;
            if hard && traits.push_sound >= 0 && int(t.data(), "push_wait") <= 0 {
                let wait = (traits.push_cooldown * 20.0) as i64;
                t.mob.body.data.set("push_wait", Value::Int(wait));
                t.sound_id(traits.push_sound, 1.0, 1.0);
            }
            for (a, v) in v.into_iter().enumerate() {
                t.mob.body.velocity[a] += v;
            }
            SulfurCube::burn(t, traits, uuid);
        }
    }

    // `applyContactDamage` of a player.
    fn burn(t: &mut Turn, traits: &CubeTraits, uuid: [u8; 16]) {
        for contact in &traits.contacts {
            let name = &t.level.facts.damage_types.types[contact.kind as usize].name;
            let name = name.strip_prefix("minecraft:").unwrap_or(name).to_owned();
            let amount = contact.amount.sample(t) as f64;
            t.effect(Effect::Hurt {
                target: Ref {
                    kind: crate::mobs::sensing::Kind::Player,
                    uuid,
                },
                kind: Value::Atom(Atom::new(&name)),
                amount,
                actions: Value::List(Vec::new()),
            });
        }
    }

    // `Bucketable` aside, `mobInteract` of an adult.
    fn adult(&self, i: &mut Interaction, id: i32) -> Interacted {
        let facts = i.rules.living;
        if self.explosive(&i.mob.body) && (id == self.flint_and_steel || id == self.fire_charge) {
            let mind = i.mob.body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
            if mind.is_some_and(|m| m.own.family::<CubeOwn>().is_some_and(|o| o.defused)) {
                return Interacted::Done(Done {
                    refused: true,
                    ..Done::default()
                });
            }
            let sound = self.light(i.rules, i.mob, false);
            // `FlintAndSteelItem.playSound`, `FireChargeItem.playSound`.
            let mut draws = Own::default();
            let tool = if id == self.flint_and_steel {
                InteractEvent::SoundBlock {
                    sound: i.sound("minecraft:item.flintandsteel.use"),
                    source: "player",
                    volume: 1.0,
                    pitch: f64::from(draws.float() * 0.4 + 0.8),
                }
            } else {
                InteractEvent::SoundBlock {
                    sound: i.sound("minecraft:item.firecharge.use"),
                    source: "block",
                    volume: 1.0,
                    pitch: f64::from((draws.float() - draws.float()) * 0.2 + 1.0),
                }
            };
            return Interacted::Done(Done {
                hand: Some(if id == self.flint_and_steel {
                    Hand::Wear(1)
                } else {
                    Hand::Use(1)
                }),
                swing: true,
                events: sound
                    .into_iter()
                    .filter_map(|e| match e {
                        Event::Sound { volume, pitch, .. } => Some(InteractEvent::Sound {
                            sound: i.sound("minecraft:entity.tnt.primed"),
                            source: "neutral",
                            volume,
                            pitch,
                        }),
                        _ => None,
                    })
                    .chain([tool])
                    .collect(),
                ..Done::default()
            });
        }
        let own = |i: &Interaction, name: &str| InteractEvent::Sound {
            sound: i.sound(name),
            source: "neutral",
            volume: 1.0,
            pitch: 1.0,
        };
        if id == self.shears {
            let Some(stack) = i.mob.body.mob.equipment.get(Slot::Body).cloned() else {
                return Interacted::Pass;
            };
            i.mob.body.mob.equipment.set(Slot::Body, None);
            i.mob.body.data.set("pickup_timer", Value::Int(FULL_TICKS));
            let height = scaled(self.size, int(&i.mob.body.data, "size"))[1] as f64;
            return Interacted::Done(Done {
                hand: Some(Hand::Wear(1)),
                events: vec![own(i, "minecraft:entity.sulfur_cube.eject")],
                drops: vec![Drop {
                    stack,
                    offset: [0.0, height, 0.0],
                    launch: Launch::Own,
                }],
                ..Done::default()
            });
        }
        if self.swallows(id) {
            let Some(stack) = i.request.item.clone() else {
                return Interacted::Pass;
            };
            let Some(drops) = self.equip(&mut i.mob.body, facts, &stack) else {
                return Interacted::Pass;
            };
            return Interacted::Done(Done {
                hand: Some(Hand::Use(1)),
                swing: true,
                events: vec![own(i, "minecraft:entity.sulfur_cube.absorb")],
                drops,
                ..Done::default()
            });
        }
        Interacted::Pass
    }
}

impl Hooks for SulfurCube {
    fn voice(&self, _type_id: u16, data: &FamilyData) -> f32 {
        if baby(data) { 1.5 } else { 1.0 }
    }

    fn item(&self, _level: &Level, tag: Tag, item: Option<i32>) -> bool {
        let list = if tag == FOOD {
            &self.food
        } else {
            &self.swallowable
        };
        item.is_some_and(|i| list.contains(&i))
    }

    /// `SulfurCubeLookControl`: with a block it squares up to the world, head
    /// and all.
    fn look_control(&self, t: &mut Turn) -> bool {
        if block(&t.mob.body.mob).is_none() {
            return false;
        }
        let yaw = t.yaw();
        // `Mth.wrapDegrees90`.
        let off = f(yaw % 90.0);
        let off = if off >= 45.0 {
            f(off - 90.0)
        } else if off < -45.0 {
            f(off + 90.0)
        } else {
            off
        };
        let yaw = f(yaw - off);
        t.mob.body.yaw = yaw;
        t.mob.body.head_yaw = yaw;
        true
    }
}

impl Family for SulfurCube {
    fn data(&self, _type_id: u16) -> FamilyData {
        FamilyData::new(SulfurCube::data_of()).unwrap_or_else(FamilyData::empty)
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let data = &body.data;
        vec![
            value("ageable_baby", Value::bool(baby(data)), Value::bool(false)),
            value(
                "age_locked",
                Value::bool(data.age_locked().unwrap_or(false)),
                Value::bool(false),
            ),
            value("cube_size", Value::Int(int(data, "size")), Value::Int(1)),
            value(
                "sulfur_cube_from_bucket",
                Value::bool(flag(data, "from_bucket")),
                Value::bool(false),
            ),
            value(
                "sulfur_cube_max_fuse",
                Value::Int(int(data, "max_fuse")),
                Value::Int(-1),
            ),
        ]
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        Some(scaled(self.size, int(&body.data, "size")))
    }

    fn volume(&self, body: &Body, _volume: f64) -> f64 {
        f(f(0.4) * int(&body.data, "size") as f64)
    }

    fn voice(&self, body: &Body) -> f32 {
        Hooks::voice(self, self.type_id, &body.data)
    }

    fn sound(&self, body: &Body, which: SoundKind) -> Option<SoundRef> {
        let which = match which {
            SoundKind::Hurt => "hurt",
            SoundKind::Death => "death",
        };
        Some(SoundRef::Name(self.sound_name(body, which)))
    }

    fn loot_properties(&self, body: &Body) -> Vec<(String, String)> {
        vec![(
            "cube_mob/size".to_owned(),
            int(&body.data, "size").to_string(),
        )]
    }

    /// `getBaseExperienceReward`: none for a baby, one or two for an adult.
    fn experience_drawn(&self, body: &mut Body, uuid: &[u8; 16]) -> Option<i32> {
        Some(if baby(&body.data) {
            0
        } else {
            1 + combat::random(&mut body.mob, uuid).int(2)
        })
    }

    /// `canFreeze`: not with a block.
    fn freezes(&self, body: &Body) -> bool {
        block(&body.mob).is_none()
    }

    /// `canBreatheUnderwater` with a block.
    fn breathes(&self, body: &Body) -> bool {
        block(&body.mob).is_some()
    }

    /// `hurtServer` with a block: fire and explosions light an explosive
    /// one, which nothing hurts from then on, and most hits only throw it.
    fn own_hurt(
        &self,
        rules: &Rules,
        mob: &mut NativeMob,
        hit: &Hit,
    ) -> Option<Option<(Vec<Event>, Outcome)>> {
        let is = |tag| rules.living.is(hit.source, tag);
        let thrown = Outcome {
            full: false,
            died: false,
            saved: false,
            spared: Default::default(),
            absorbed: None,
            turned: false,
        };
        let mut events = Vec::new();
        if block(&mob.body.mob).is_some() {
            if self.explosive(&mob.body) {
                let state = mob.body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
                let defused =
                    state.is_some_and(|s| s.own.family::<CubeOwn>().is_some_and(|o| o.defused));
                let fire = is(tag::IS_FIRE) || hit.burning;
                if !defused && (fire || is(tag::IS_EXPLOSION)) {
                    events.extend(self.light(rules, mob, !fire));
                }
            }
            if is(tag::SPARES_CUBES) {
                let position = mob.position;
                if !is(tag::NO_KNOCKBACK) {
                    let direction = hit
                        .direction
                        .unwrap_or_else(|| combat::away(Some(position), hit.position));
                    combat::knock_back(
                        rules,
                        &mut mob.body,
                        position,
                        hit,
                        Knock {
                            power: crate::mobs::living::melee::DEFAULT_KNOCKBACK,
                            direction,
                            effect: false,
                        },
                        &mut events,
                    );
                }
                combat::follow_up(rules, &mut mob.body, position, hit, &mut events);
                return Some(Some((events, thrown)));
            }
        }
        if !hit.bypass_immunity && self.untouchable(rules, &mob.body, hit) {
            let lit = Outcome {
                turned: true,
                ..thrown
            };
            return Some((!events.is_empty()).then_some((events, lit)));
        }
        None
    }

    /// One an explosion lit is invulnerable from then on
    /// (`setPermanentlyInvulnerable`), as is one lit any other way (`primeTime`).
    fn invulnerable(&self, body: &Body) -> bool {
        flag(&body.data, "invulnerable")
    }

    fn knocked(
        &self,
        rules: &Rules,
        body: &mut Body,
        position: [f64; 3],
        hit: &Hit,
        knock: Knock,
        events: &mut Vec<Event>,
    ) -> bool {
        let (Some(_), Some(aim), Some(_)) = (block(&body.mob), hit.aim, &hit.attacker) else {
            return false;
        };
        let Some(ty) = rules.of(&body.entity_type) else {
            return false;
        };
        let resistance = living_mob::value(
            rules.living,
            rules.facts,
            ty,
            &body.mob,
            rules.living.attributes.knockback_resistance,
        );
        let [w, h, _] = scaled(self.size, int(&body.data, "size"));
        let traits = self.traits(&body.mob);
        let push = strike(
            position,
            [w, h],
            &aim,
            knock,
            hit.amount,
            traits.power,
            resistance,
        );
        living_body::push(body, push);
        if traits.hit_sound >= 0 {
            events.push(Event::Sound {
                sound: SoundRef::Id(traits.hit_sound),
                source: super::source(rules.facts, self.type_id),
                volume: 1.0,
                pitch: 1.0,
            });
        }
        true
    }
}

impl Kind for SulfurCube {
    fn makes_room(&self) -> bool {
        false
    }

    fn module(&self) -> &'static str {
        "Valimc.AI.Mobs.SulfurCube"
    }

    fn types(&self) -> &[&'static str] {
        &self.types
    }

    /// `playStepSound`: none with a block in it.
    fn step_sound(&self, t: &mut Turn, on: ([i32; 3], u16)) {
        if block(&t.mob.body.mob).is_none() {
            t.step(on);
        }
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered {
            goals: vec![
                Registration::new(1, "CubeMobFloatGoal", MOVE | JUMP, CubeFloat),
                Registration::new(
                    4,
                    "CubeMobRandomDirectionGoal",
                    LOOK,
                    RandomDirection::new(self.levitation),
                ),
                Registration::new(5, "CubeMobKeepOnJumpingGoal", MOVE | JUMP, KeepOnJumping),
                Registration::new(2, "SulfurCubeTemptGoal", LOOK, Tempted::new()),
                Registration::new(3, "SulfurCubeSearchForItemsGoal", LOOK, Search::default()),
            ],
            targets: Vec::new(),
        }
    }

    /// `finalizeSpawn`: an `AgeableMob`'s of a lone one (never a baby), then
    /// its size.
    fn finalize(&self, t: &mut Turn, reason: &Atom) {
        spawn::mob(t, reason);
        spawn_size(t);
    }

    /// `tick()` before its super: `tickFuse`, which ends it at its end with
    /// its explosion, and `primeWhenOnPoweredPosition`.
    fn tick_start(&self, t: &mut Turn) {
        let own = cube::own(t);
        let defused = !t.level.rules.tnt_explodes;
        if own.defused != defused || own.lit {
            cube::put(t, |o| {
                o.defused = defused;
                o.lit = false;
            });
        }
        if own.lit {
            let cell = t.block();
            t.effect(Effect::GameEvent {
                event: "prime_fuse",
                cell,
            });
        }
        let fuse = int(t.data(), "fuse");
        if fuse > 0 {
            t.mob.body.data.set("fuse", Value::Int(fuse - 1));
        }
        let Some(blast) = self.turning(t).blast else {
            return;
        };
        if fuse == 0 || fuse == 1 {
            if !defused {
                let [x, y, z] = t.pos();
                t.effect(Effect::Explode(Value::Map(Map::from_atoms([
                    ("center", Value::vec3([x, y + t.height * 0.0625, z])),
                    ("radius", Value::Float(blast.power)),
                    ("fire", Value::bool(blast.fire)),
                    ("tnt", Value::bool(true)),
                ]))));
            }
            if t.mob.body.mob.leash.is_some() {
                leash::drop(t);
            }
            t.effect(Effect::Discard);
            return;
        }
        if !defused && fuse < 0 && living_mob::alive(&t.mob.body.mob) && t.level.powered(t.block())
        {
            let data = &mut t.mob.body.data;
            let pitch = self.prime(blast.fuse, data, &mut t.random, false);
            let volume = self.volume(&t.mob.body, 1.0);
            t.sound("minecraft:entity.tnt.primed", volume, pitch);
            let cell = t.block();
            t.effect(Effect::GameEvent {
                event: "prime_fuse",
                cell,
            });
        }
    }

    /// `collectEquipmentChanges`: another block in it acts on it from now
    /// on. With one it has no goals and stands still, without it takes them
    /// up again.
    fn before_ai(&self, t: &mut Turn) {
        let held = block(&t.mob.body.mob);
        let before = cube::own(t).applied;
        if held != before {
            // Its mind is out of the mob for the turn.
            for m in &self.archetypes.of(before).modifiers {
                let attributes = &mut t.mob.body.mob.attributes;
                attributes.toggle(&m.attribute, &m.id, None);
            }
            for m in &self.archetypes.of(held).modifiers {
                t.mob.body.mob.attributes.toggle(
                    &m.attribute,
                    &m.id,
                    Some((Number::Float(m.amount), m.operation as i32)),
                );
            }
            cube::put(t, |o| o.applied = held);
            if held.is_some() {
                for index in 0..t.mind.goals.entries.len() {
                    selector::stop(t, Which::Goals, index);
                }
                t.mind.goals = Selector::default();
                cube::set(t, 0.0);
                return;
            }
            let (goals, _, _) = kinds::selectors(self, t.level.facts, t.type_id);
            t.mind.goals = goals;
        }
        if held.is_some() {
            t.mob.body.mob.motion.set = Some(MotionSet::Hold);
        }
    }

    /// `customServerAiStep`: its timers.
    fn custom_step(&self, t: &mut Turn) {
        for timer in ["pickup_timer", "push_wait"] {
            let left = int(t.data(), timer);
            if left > 0 {
                t.mob.body.data.set(timer, Value::Int(left - 1));
            }
        }
    }

    /// `SulfurCubeMobMoveControl.tick`: none with a block.
    fn move_control(&self, t: &mut Turn) {
        if block(&t.mob.body.mob).is_some() {
            return;
        }
        if let Some(pitch) = cube::steer(t, |t| t.int(20) as i64 + 10) {
            let name = self.sound_name(&t.mob.body, "jump");
            cube::sound(t, &name, pitch);
        }
    }

    /// `AgeableMob.aiStep` after the move (one that grows up grows), then
    /// `tick()` after its super: landing, it squishes, or its block bounces.
    /// Then the players push it.
    fn after_tick(&self, t: &mut Turn) {
        let was = baby(t.data());
        animals::settle_ageable(t);
        if was && !baby(t.data()) {
            self.grow(t);
        }
        if let Some(pitch) = cube::land(t) {
            let name = if !tiny(t.data()) && block(&t.mob.body.mob).is_some() {
                "minecraft:entity.sulfur_cube.bounce".to_owned()
            } else {
                self.sound_name(&t.mob.body, "squish")
            };
            cube::sound(t, &name, pitch);
        }
        if block(&t.mob.body.mob).is_some() {
            self.push(t);
        }
    }

    fn dying(&self) -> bool {
        true
    }

    fn still(&self) -> bool {
        true
    }

    fn splash_sound(&self) -> Option<&'static str> {
        Some("minecraft:entity.generic.splash")
    }

    fn swim_sound(&self) -> Option<&'static str> {
        Some("minecraft:entity.generic.swim")
    }

    fn jump(&self, _body: &Body) -> Option<(f64, Option<f64>)> {
        Some((0.0, None))
    }

    fn ball(&self, mob: &NativeMob, height: f64) -> Option<Ball> {
        let m = &mob.body.mob;
        let holds = block(m).is_some();
        // `tickCount`: its mind's, which no longer counts once it is dead.
        let tick =
            m.ai.as_ref()
                .and_then(|a| a.state.as_ref())
                .map_or(0, |s| s.tick)
                + m.living.health.death_ticks as i64;
        Some(Ball {
            threshold: height * 0.2,
            holds,
            floats: (holds && self.traits(m).buoyant)
                .then(|| 0.2 * crate::mobs::mth::sin((tick as f32 * 0.4) as f64)),
        })
    }

    fn contacts(&self, mob: &NativeMob) -> &[CubeContact] {
        &self.traits(&mob.body.mob).contacts
    }

    /// It is led only with a block in it.
    fn leashable(&self) -> bool {
        true
    }

    fn leash_allowed(&self, body: &Body) -> bool {
        block(&body.mob).is_some()
    }

    fn young(&self, body: &Body) -> Option<bool> {
        Some(baby(&body.data))
    }

    fn baby(&self, body: &Body) -> bool {
        baby(&body.data)
    }

    fn set_baby(&self, _mob: &mut Mob, data: &mut FamilyData, baby: bool) {
        data.set_age(if baby { NEWBORN } else { 0 });
    }

    /// `readAdditionalSaveData`: a lit one's fuse is as long as it was
    /// saved.
    fn loaded(&self, _rules: &Rules, body: &mut Body) {
        let fuse = int(&body.data, "fuse");
        body.data.set("max_fuse", Value::Int(fuse));
    }

    /// `getBreedOffspring`: a small one.
    fn egg_baby(&self, t: &mut Turn) -> Option<Body> {
        let mut body = kinds::fresh_like(t)?;
        let facts = t.level.facts;
        set_size(facts, self.type_id, &mut body.mob, &mut body.data, 1);
        Some(body)
    }

    /// `remove` of a dead big one: two small ones, none of one that was lit.
    fn split(&self, rules: &Rules, body: &Body, position: [f64; 3]) -> Vec<(Body, [f64; 3])> {
        let size = int(&body.data, "size");
        let Some(random) = body.mob.ai.as_ref().map(|m| m.random) else {
            return Vec::new();
        };
        if size <= 1 || primed(&body.data) {
            return Vec::new();
        }
        let width = scaled(self.size, size)[0] as f64;
        cube::halves(rules, body, width, position, 2, random, |new| {
            set_size(
                rules.facts,
                self.type_id,
                &mut new.mob,
                &mut new.data,
                size / 2,
            );
            new.data.set_age(NEWBORN);
            // Those of a bucketed one are too (`Bucketable`).
            let bucketed = Value::bool(flag(&body.data, "from_bucket"));
            new.data.set("from_bucket", bucketed);
        })
    }

    fn resize(&self, rules: &Rules, body: &mut Body, size: i64) {
        set_size(
            rules.facts,
            self.type_id,
            &mut body.mob,
            &mut body.data,
            size,
        );
    }

    fn loots(&self) -> bool {
        true
    }

    fn can_hold(&self, t: &Turn, item: i32) -> bool {
        block(&t.mob.body.mob).is_none() && !baby(t.data()) && self.swallows(item)
    }

    /// `pickUpItem`: it swallows one of the item, unless it was sheared just
    /// now.
    fn pick_up(&self, t: &mut Turn, item: &SensedItem) -> bool {
        if int(t.data(), "pickup_timer") > 0 {
            return true;
        }
        let one = items::new_stack(item.item, 1, item.components.clone());
        let facts = t.level.facts;
        let mob = &mut t.mob.body.mob;
        mob.equipment.set(Slot::Body, Some(one));
        super::put_drop_chance(facts, mob, Slot::Body, 2.0);
        t.sound("minecraft:entity.sulfur_cube.absorb", 1.0, 1.0);
        t.effect(Effect::Pickup {
            item: item.uuid,
            count: 1,
        });
        if let Some(i) = t.sensing.items.iter_mut().find(|i| i.uuid == item.uuid) {
            i.count -= 1;
        }
        true
    }

    /// `mobInteract`: a baby eats and grows faster, or has its age locked;
    /// an adult that is not lit is lit, sheared or fed a block.
    /// (Buckets are its owner's.)
    fn interact(&self, i: &mut Interaction) -> Interacted {
        if primed(&i.mob.body.data) {
            return Interacted::Pass;
        }
        let Some(id) = i.request.item_id() else {
            return Interacted::Pass;
        };
        if !baby(&i.mob.body.data) {
            return self.adult(i, id);
        }
        if self.food.contains(&id) && can_age_up(&i.mob.body.data) {
            animals::feed_baby(i.mob);
            let pitch = i.random().voice_pitch(1.5) as f64;
            let volume = self.volume(&i.mob.body, 1.0);
            if !baby(&i.mob.body.data) {
                let body = &mut i.mob.body;
                set_size(
                    i.rules.facts,
                    self.type_id,
                    &mut body.mob,
                    &mut body.data,
                    2,
                );
            }
            return Interacted::Done(Done {
                hand: Some(Hand::Use(1)),
                events: vec![InteractEvent::Sound {
                    sound: i.sound("minecraft:entity.small_sulfur_cube.eat"),
                    source: "neutral",
                    volume,
                    pitch,
                }],
                ..Done::default()
            });
        }
        animals::dandelion(i, Some(self.golden_dandelion), self.lockable, NEWBORN)
    }

    fn fresh_data(&self, _type_id: u16) -> Vec<(Atom, Value)> {
        SulfurCube::data_of()
    }
}

impl SulfurCube {
    // `ageBoundaryReached`: it is big from now on, and faces as its head did
    // (`onSyncedDataUpdated`), with a splash one time in twenty in water.
    fn grow(&self, t: &mut Turn) {
        resized(t, 2);
        t.mob.body.yaw = t.head();
        t.mind.body_yaw = t.head();
        if t.in_water() && t.int(20) == 0 {
            crate::mobs::ai::think::splash_now(self, t);
        }
    }
}

// ## Goals

/// `SulfurCubeTemptGoal`: it turns to the nearest player that holds what it
/// eats, or as an adult what it could swallow, and stops beside it.
#[derive(Clone, Debug, PartialEq)]
pub struct Tempted {
    tempt: Tempt,
}

impl Tempted {
    fn new() -> Tempted {
        Tempted {
            tempt: Tempt::new(1.0, ItemTest::Family(FOOD), false, 1.0),
        }
    }
}

impl Goal for Tempted {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let tag = if baby(t.data()) { FOOD } else { SWALLOWED };
        self.tempt.items = ItemTest::Family(tag);
        self.tempt.usable(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.can_use(t)
    }

    fn stop(&mut self, t: &mut Turn) {
        self.tempt.player = None;
        self.tempt.calm = fmath::reduced(100);
        cube::want(t, 0.0);
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(player) = t.entity(self.tempt.player.as_ref()) else {
            return;
        };
        let (y_max, x_max) = (t.facts.max_head_y_rot + 20.0, t.max_pitch());
        t.look_at([player.x(), player.eye_y(), player.z()], y_max, x_max);
        if t.distance_sq(player.position) < self.tempt.stop * self.tempt.stop {
            cube::want(t, 0.0);
        } else {
            turn_to(t, &player);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.SulfurCube.Tempted"
    }
}

// `lookAt(entity, 10, 10)`, then hopping that way.
fn turn_to(t: &mut Turn, target: &Seen) {
    t.look_at_entity(target, 10.0, 10.0);
    let yaw = t.yaw();
    cube::direction(t, yaw, true);
}

/// `SulfurCubeSearchForItemsGoal`: an adult turns to the nearest item within
/// eight blocks it could swallow.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Search {
    item: Option<Ref>,
}

impl Goal for Search {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if baby(t.data()) || int(t.data(), "pickup_timer") > 0 {
            return false;
        }
        let area = inflate(&t.bbox(), 8.0, 8.0, 8.0);
        let (level, hooks, at) = (&*t.level, t.hooks, t.pos());
        let mut best: Option<(f64, Ref)> = None;
        for item in &t.sensing.items {
            if item.count <= 0
                || item.pickup_delay != 0
                || !intersects(&Entity::<Extra>::Item(item).bounding_box(), &area)
                || !hooks.item(level, SWALLOWED, Some(item.item))
            {
                continue;
            }
            let d = fmath::distance_sq(at, item.position);
            if best.is_none_or(|(b, _)| d < b) {
                best = Some((d, Entity::<Extra>::Item(item).reference()));
            }
        }
        self.item = best.map(|b| b.1);
        self.item.is_some()
    }

    fn tick(&mut self, t: &mut Turn) {
        if let Some(item) = t.entity(self.item.as_ref()) {
            turn_to(t, &item);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.SulfurCube.Search"
    }
}
