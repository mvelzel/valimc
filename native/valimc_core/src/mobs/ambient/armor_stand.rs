//! The armour stand (VMC-051c2, vanilla's `ArmorStand`): a living entity
//! that is no mob. It has no mind; its section moves it, keeps what it wears
//! and shows it. What is its own: its flags and poses, its boxes, the slots
//! a click means and swaps, and `hurtServer`, which knows wobbling, burning
//! down and breaking but no hurt.
//!
//! Broken, its death holds what drops (`drops`) and it is gone with its
//! section's next ageing, without a death animation; a hit from outside
//! takes it out at once (`Valimc.World.Section.Stands`).

use crate::mobs::ai::hooks::Hooks;
use crate::mobs::ai::turn::Turn;
use crate::mobs::combat::{self, Event, Family, Hit, Outcome, Rules, SoundRef};
use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::gear::slot_of;
use crate::mobs::kinds::interact::{Done, Hand, InteractEvent, Interaction, Outcome as Used};
use crate::mobs::kinds::{Kind, KindMotion, Registered};
use crate::mobs::living::damage::Spared;
use crate::mobs::living::facts::tag;
use crate::mobs::living::{burning, items, mob as living_mob};
use crate::mobs::model::{Body, FamilyData, NativeMob, Slot};
use crate::mobs::monsters::{fields, flag, int, value};
use crate::mobs::term::{Atom, Map, Value};

pub const ARMOR_STAND: &str = "minecraft:armor_stand";

/// Its poses: the data field, its entity data field and vanilla's default.
const POSES: [(&str, &str, [f64; 3]); 6] = [
    ("head", "stand_head", [0.0, 0.0, 0.0]),
    ("body", "stand_body", [0.0, 0.0, 0.0]),
    ("left_arm", "stand_left_arm", [-10.0, 0.0, -10.0]),
    ("right_arm", "stand_right_arm", [-15.0, 0.0, 10.0]),
    ("left_leg", "stand_left_leg", [-1.0, 0.0, -1.0]),
    ("right_leg", "stand_right_leg", [1.0, 0.0, 1.0]),
];

/// `BABY_DIMENSIONS`: half its type's, the eyes at its top.
const SMALL: [f32; 3] = [0.25, 0.9875, 0.9875];

/// Two hits within this many ticks break it.
const WOBBLE: i64 = 5;

/// What a hit from outside says of its attacker and time (`Hit::stand`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StandHit {
    pub tick: i64,
    /// `isCreativePlayer`.
    pub creative: bool,
    /// Its player may build (`mayBuild`; true of anything else).
    pub may_build: bool,
}

pub struct ArmorStand;

fn is_hand(slot: Slot) -> bool {
    matches!(slot, Slot::Mainhand | Slot::Offhand)
}

/// `EquipmentSlot.getFilterBit(0)`: its bit in `DisabledSlots`.
fn bit(slot: Slot) -> i64 {
    match slot {
        Slot::Mainhand => 0,
        Slot::Feet => 1,
        Slot::Legs => 2,
        Slot::Chest => 3,
        Slot::Head => 4,
        Slot::Offhand => 5,
        Slot::Body => 6,
        Slot::Saddle => 7,
    }
}

const TAKING: i64 = 8;
const PUTTING: i64 = 16;

fn locked(body: &Body, slot: Slot, offset: i64) -> bool {
    int(&body.data, "disabled_slots") >> (bit(slot) + offset) & 1 != 0
}

/// `isDisabled`.
fn disabled(body: &Body, slot: Slot) -> bool {
    locked(body, slot, 0) || is_hand(slot) && !flag(&body.data, "show_arms")
}

/// `canUseSlot`.
fn usable(body: &Body, slot: Slot) -> bool {
    !matches!(slot, Slot::Body | Slot::Saddle) && !disabled(body, slot)
}

/// A marker: no box, no hits, and no block feels it.
pub fn marker(body: &Body) -> bool {
    body.entity_type == ARMOR_STAND && flag(&body.data, "marker")
}

fn wears(body: &Body, slot: Slot) -> bool {
    body.mob.equipment.get(slot).is_some()
}

/// `getClickedSlot`: what a click `y` above its feet means.
pub fn clicked(body: &Body, y: f64) -> Slot {
    let small = flag(&body.data, "small");
    let y = if small { y / 0.5 } else { y };
    let within = |from: f64, span: f64| y >= from && y < from + span;
    let (feet, chest_up, chest, legs) = if small {
        (0.8, 0.3, 1.0, 1.0)
    } else {
        (0.45, 0.0, 0.7, 0.8)
    };
    if within(0.1, feet) && wears(body, Slot::Feet) {
        Slot::Feet
    } else if y >= 0.9 + chest_up && y < 0.9 + chest && wears(body, Slot::Chest) {
        Slot::Chest
    } else if within(0.4, legs) && wears(body, Slot::Legs) {
        Slot::Legs
    } else if y >= 1.6 && wears(body, Slot::Head) {
        Slot::Head
    } else if !wears(body, Slot::Mainhand) && wears(body, Slot::Offhand) {
        Slot::Offhand
    } else {
        Slot::Mainhand
    }
}

/// `getEquipmentSlotForItem`, with the item's equip sound where it is worn.
fn slot_for(facts: &MobFacts, body: &Body, item: Option<i32>) -> (Slot, Option<String>) {
    match item.and_then(|item| facts.hostile.equippable.get(&item)) {
        Some(worn) if usable(body, slot_of(worn.slot)) => {
            (slot_of(worn.slot), Some(worn.sound.clone()))
        }
        _ => (Slot::Mainhand, None),
    }
}

/// `swapItem`: how the hand changes, None where nothing does.
fn swap(body: &mut Body, slot: Slot, held: Option<&Value>, infinite: bool) -> Option<Hand> {
    let worn = body.mob.equipment.get(slot).cloned();
    let side = if worn.is_some() { TAKING } else { PUTTING };
    if locked(body, slot, side) {
        return None;
    }
    let one = held.map(|s| items::with_count(s, 1));
    let hand = match (held, &worn) {
        (Some(_), None) if infinite => Hand::Keep,
        (Some(stack), _) if items::count(stack) > 1 => {
            if worn.is_some() {
                return None;
            }
            Hand::Use(1)
        }
        _ => Hand::Set(worn),
    };
    body.mob.equipment.set(slot, one);
    Some(hand)
}

fn health(body: &Body) -> f32 {
    body.mob.living.health.value as f32
}

fn sound(rules: &Rules, name: &str) -> Event {
    Event::Sound {
        sound: SoundRef::Name(name.to_owned()),
        source: rules
            .facts
            .sounds
            .sources
            .get("neutral")
            .copied()
            .unwrap_or(0),
        volume: 1.0,
        pitch: 1.0,
    }
}

/// `brokenByAnything` (with its own item before it where a player's hit
/// broke it) and `kill`: its break sound, and its death.
fn broken(rules: &Rules, mob: &mut NativeMob, item: bool, events: &mut Vec<Event>) {
    let [x, y, z] = mob.position.map(|v| v.floor() as i64);
    let pop =
        |y: i64, stack: Value| Value::tuple([Value::atom("pop"), Value::ivec3([x, y, z]), stack]);
    let mut drops = Vec::new();
    if item {
        if let Some(id) = rules.facts.items.id(ARMOR_STAND) {
            let mut stack = items::new_stack(id, 1, None);
            if let Some(name) = &mob.body.custom_name {
                items::put_component(&mut stack, "minecraft:custom_name", name.clone());
            }
            drops.push(pop(y, stack));
        }
    }
    events.push(sound(rules, "minecraft:entity.armor_stand.break"));
    let m = &mut mob.body.mob;
    for slot in Slot::ALL {
        let Some(stack) = m.equipment.get(slot).cloned() else {
            continue;
        };
        m.equipment.set(slot, None);
        if !items::enchantments(&stack)
            .iter()
            .any(|(name, _)| *name == "minecraft:vanishing_curse")
        {
            drops.push(pop(y + 1, stack));
        }
    }
    m.death = Some(Value::Map(Map::from_atoms([
        ("drops", Value::List(drops)),
        ("uuid", Value::Binary(mob.uuid.to_vec())),
    ])));
    gone(mob);
}

/// `kill`: it goes with its section's next ageing.
fn gone(mob: &mut NativeMob) {
    let h = &mut mob.body.mob.living.health;
    h.value = 0.0;
    h.death_ticks = 19;
}

/// `causeDamage`: it burns down, to half a heart.
fn burn(rules: &Rules, mob: &mut NativeMob, damage: f32, events: &mut Vec<Event>) {
    let left = health(&mob.body) - damage;
    if left <= 0.5 {
        broken(rules, mob, false, events);
    } else {
        mob.body.mob.living.health.value = f64::from(left);
    }
}

/// `hurtServer` of one hit: whether it took it, and that it is gone.
fn struck(rules: &Rules, mob: &mut NativeMob, hit: &Hit, events: &mut Vec<Event>) -> bool {
    let is = |bit| rules.living.is(hit.source, bit);
    let by = hit.stand.unwrap_or(StandHit {
        tick: 0,
        creative: false,
        may_build: true,
    });
    if is(tag::BYPASSES_INVULNERABILITY) {
        gone(mob);
        return false;
    }
    let data = &mob.body.data;
    if flag(data, "invulnerable") && !by.creative || flag(data, "invisible") || flag(data, "marker")
    {
        return false;
    }
    if is(tag::IS_EXPLOSION) {
        broken(rules, mob, false, events);
        return false;
    }
    if is(tag::IGNITES_ARMOR_STANDS) {
        if mob.body.mob.living.fire_ticks > 0 {
            burn(rules, mob, 0.15, events);
        } else if let Some(ty) = rules.of(ARMOR_STAND) {
            let factor = living_mob::value(
                rules.living,
                rules.facts,
                ty,
                &mob.body.mob,
                rules.living.attributes.burning_time,
            );
            let fire = &mut mob.body.mob.living.fire_ticks;
            *fire = burning::ignite_seconds(*fire, 5.0, factor, false);
        }
        return false;
    }
    if is(tag::BURNS_ARMOR_STANDS) && health(&mob.body) > 0.5 {
        burn(rules, mob, 4.0, events);
        return false;
    }
    let kills = is(tag::ALWAYS_KILLS_ARMOR_STANDS);
    if !(kills || is(tag::CAN_BREAK_ARMOR_STAND)) || !by.may_build {
        return false;
    }
    if by.creative {
        events.push(sound(rules, "minecraft:entity.armor_stand.break"));
        gone(mob);
    } else if by.tick - int(&mob.body.data, "last_hit") > WOBBLE && !kills {
        events.push(Event::Entity(32));
        mob.body.data.set("last_hit", Value::Int(by.tick));
    } else {
        broken(rules, mob, true, events);
    }
    true
}

impl Hooks for ArmorStand {}

impl Family for ArmorStand {
    fn invulnerable(&self, body: &Body) -> bool {
        flag(&body.data, "invulnerable")
    }

    fn data(&self, _type_id: u16) -> FamilyData {
        let mut data = fields(&[
            ("small", Value::bool(false)),
            ("show_arms", Value::bool(false)),
            ("no_base_plate", Value::bool(false)),
            ("marker", Value::bool(false)),
            ("invisible", Value::bool(false)),
            ("invulnerable", Value::bool(false)),
            ("disabled_slots", Value::Int(0)),
            ("last_hit", Value::Int(0)),
        ]);
        data.extend(
            POSES
                .iter()
                .map(|(key, _, pose)| (Atom::from_static(key), Value::vec3(*pose))),
        );
        FamilyData::new(data).unwrap_or_else(FamilyData::empty)
    }

    fn mob(&self) -> bool {
        false
    }

    fn values(&self, body: &Body) -> Vec<(Atom, Value, Value)> {
        let bits = [
            ("small", 1),
            ("show_arms", 4),
            ("no_base_plate", 8),
            ("marker", 16),
        ];
        let flags = bits
            .iter()
            .filter(|(key, _)| flag(&body.data, key))
            .map(|(_, bit)| bit)
            .sum();
        let mut out = vec![value("stand_flags", Value::Int(flags), Value::Int(0))];
        out.extend(POSES.iter().map(|(key, field, pose)| {
            let own = body.data.get(key).cloned();
            value(
                field,
                own.unwrap_or_else(|| Value::vec3(*pose)),
                Value::vec3(*pose),
            )
        }));
        out
    }

    fn dimensions(&self, body: &Body) -> Option<[f32; 3]> {
        if flag(&body.data, "marker") {
            Some([0.0; 3])
        } else {
            flag(&body.data, "small").then_some(SMALL)
        }
    }

    /// `hurtServer`: none of a mob's.
    fn own_hurt(
        &self,
        rules: &Rules,
        mob: &mut NativeMob,
        hit: &Hit,
    ) -> Option<Option<(Vec<Event>, Outcome)>> {
        if !living_mob::alive(&mob.body.mob) {
            return Some(None);
        }
        let mut events = Vec::new();
        let hurt = struck(rules, mob, hit, &mut events);
        let died = !living_mob::alive(&mob.body.mob);
        if hurt && !died {
            if let Some((power, direction)) = hit.extra_knockback.filter(|(power, _)| *power > 0.0)
            {
                combat::knockback(rules, mob, power, direction);
            }
        }
        // One that ignored the hit but changed (it caught fire, it is gone)
        // is told apart by its row, not by the outcome.
        Some((hurt || died || !events.is_empty()).then_some((
            events,
            Outcome {
                full: false,
                died,
                saved: false,
                spared: Spared::default(),
                absorbed: None,
                turned: false,
            },
        )))
    }
}

impl Kind for ArmorStand {
    fn makes_room(&self) -> bool {
        false
    }

    fn module(&self) -> &'static str {
        "ArmorStand"
    }

    fn types(&self) -> &[&'static str] {
        &[ARMOR_STAND]
    }

    fn goals(&self, _facts: &MobFacts, _type_id: u16) -> Registered {
        Registered::default()
    }

    /// It is no `Mob`: nothing is settled as it spawns.
    fn finalize(&self, _t: &mut Turn, _reason: &Atom) {}

    fn kernel_motion(&self) -> KindMotion {
        KindMotion {
            pushable: false,
            pushes: false,
            ..KindMotion::default()
        }
    }

    /// `hasPhysics`.
    fn fixed(&self, body: &Body) -> bool {
        body.no_gravity || flag(&body.data, "marker")
    }

    /// `canBeSeenByAnyone`: neither invisible nor a marker.
    fn unseen(&self, body: &Body) -> bool {
        flag(&body.data, "invisible") || flag(&body.data, "marker")
    }

    /// `canEquipWithDispenser`.
    fn dressed(&self, body: &Body, slot: Slot) -> Option<bool> {
        Some(usable(body, slot))
    }

    /// `ArmorStand.interact`: the slot a held item goes in, or the one a
    /// bare hand clicked, is swapped with the hand.
    fn interact(&self, i: &mut Interaction) -> Used {
        let body = &i.mob.body;
        if flag(&body.data, "marker") || !living_mob::alive(&body.mob) {
            return Used::Pass;
        }
        let held = i.request.item.as_ref();
        let (own, worn_sound) = slot_for(i.rules.facts, body, i.request.item_id());
        let slot = if held.is_none() {
            let clicked = clicked(body, i.request.height);
            let slot = if disabled(body, clicked) {
                own
            } else {
                clicked
            };
            if !wears(body, slot) {
                return Used::Pass;
            }
            slot
        } else if disabled(body, own) {
            return Used::Pass;
        } else {
            own
        };
        let before = body.mob.equipment.get(slot).cloned();
        let Some(hand) = swap(&mut i.mob.body, slot, held, i.request.infinite) else {
            return Used::Pass;
        };
        // `onEquipItem`: another item worn where it belongs is heard.
        let changed = before.as_ref() != i.mob.body.mob.equipment.get(slot);
        let events = worn_sound
            .filter(|_| changed)
            .map(|name| InteractEvent::Sound {
                sound: i.sound(&name),
                source: "neutral",
                volume: 1.0,
                pitch: 1.0,
            })
            .into_iter()
            .collect();
        Used::Done(Done {
            hand: Some(hand),
            swing: true,
            events,
            ..Done::default()
        })
    }

    fn fresh_data(&self, type_id: u16) -> Vec<(Atom, Value)> {
        self.data(type_id).fields().to_vec()
    }
}
