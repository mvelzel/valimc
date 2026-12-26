//! A villager's farming (VMC-043n2): a farmer reaps grown crops around it
//! and sows its seeds (`HarvestFarmland`), grows crops with bone meal
//! (`UseBonemeal`) and works its composter (`WorkAtComposter`: bread from
//! its wheat, spare seeds composted, the bone meal taken out).
//!
//! Every draw is the level random's, in vanilla's order. The blocks change
//! once the owner applies the effects after the tick, so what farming set
//! this tick is kept on `Level::farmed` and read back here: vanilla's
//! farmers see it at once.

use crate::mobs::ai::brain::behavior::{self as b, Behavior, Timer};
use crate::mobs::ai::brain::behaviors as bs;
use crate::mobs::ai::brain::{Cond, Conds, Mem};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::turn::Turn;
use crate::mobs::facts::MobFacts;
use crate::mobs::living::items;
use crate::mobs::model::Slot;
use crate::mobs::term::Value;
use crate::mobs::village::food;

type Cell = [i32; 3];

const FARMER: &str = "minecraft:farmer";
const BONE_MEAL: &str = "minecraft:bone_meal";
const WHEAT: &str = "minecraft:wheat";
const BREAD: &str = "minecraft:bread";
const SPEED: f64 = 0.5;
/// Level events: a composter filled (data 1: a layer more), a plant grown.
const COMPOSTER_FILL: i32 = 1500;
const PLANT_GROWTH: i32 = 1505;
/// A composter's levels: full, and ready to be emptied.
const FULL: i32 = 7;
const READY: i32 = 8;
/// Bread a farmer holds before it bakes no more, and loaves at a time.
const BREAD_ENOUGH: i32 = 36;
const LOAVES: i32 = 3;
const WHEAT_A_LOAF: i32 = 3;
/// Seeds composted at a time, and those of each kind it keeps.
const COMPOSTED: i32 = 20;
const SEEDS_KEPT: i32 = 10;

// ## Blocks

/// The block at `cell`, with what farming set there this tick.
fn block(t: &Turn, cell: Cell) -> Option<u16> {
    let set = t.level.farmed.iter().rev().find(|(c, _)| *c == cell);
    set.map(|&(_, state)| state).or_else(|| t.level.block(cell))
}

fn class(facts: &MobFacts, state: u16) -> &str {
    let blocks = &facts.blocks;
    blocks
        .block_id(state)
        .and_then(|id| blocks.block(id))
        .map_or("", |b| b.class.as_str())
}

/// A `CropBlock`'s age and its last (`getMaxAge`).
fn crop(facts: &MobFacts, state: u16) -> Option<(i32, i32)> {
    let last = match class(facts, state) {
        "CropBlock" | "CarrotBlock" | "PotatoBlock" => 7,
        "BeetrootBlock" => 3,
        // Its last age is the torchflower, no crop.
        "TorchflowerCropBlock" => 2,
        _ => return None,
    };
    let age = facts.blocks.property(state, "age")?.parse().ok()?;
    Some((age, last))
}

/// A crop bone meal or time may still grow (`!isMaxAge`).
fn growing(facts: &MobFacts, state: u16) -> bool {
    crop(facts, state).is_some_and(|(age, last)| age < last)
}

fn grown(facts: &MobFacts, state: u16) -> bool {
    crop(facts, state).is_some_and(|(age, last)| age >= last)
}

fn air(facts: &MobFacts, state: u16) -> bool {
    class(facts, state) == "AirBlock"
}

/// `CropBlock.growCrops` of the crop at `cell`; whether one grew.
fn grow(t: &mut Turn, cell: Cell) -> bool {
    let facts = t.level.facts;
    let Some(from) = block(t, cell) else {
        return false;
    };
    let Some((age, last)) = crop(facts, from).filter(|(age, last)| age < last) else {
        return false;
    };
    let more = match class(facts, from) {
        "TorchflowerCropBlock" => 1,
        "BeetrootBlock" => (t.level_int(4) + 2) / 3,
        _ => t.level_int(4) + 2,
    };
    let age = (age + more).min(last);
    let to = if class(facts, from) == "TorchflowerCropBlock" && age == last {
        facts.blocks.default_state("torchflower")
    } else {
        facts.blocks.with_property(from, "age", &age.to_string())
    };
    let Some(to) = to else { return false };
    t.level.farmed.push((cell, to));
    t.effect(Effect::Ripen { cell, from, to });
    true
}

/// The cells around the block it stands in, x then y then z.
fn around(t: &Turn) -> impl Iterator<Item = Cell> + use<> {
    let [x, y, z] = t.block();
    (-1..=1).flat_map(move |dx| {
        (-1..=1).flat_map(move |dy| (-1..=1).map(move |dz| [x + dx, y + dy, z + dz]))
    })
}

fn walk_to(t: &mut Turn, cell: Cell) {
    bs::walk_and_look(t, cell, f(SPEED), 1);
}

// ## Its inventory

fn named(facts: &MobFacts, stack: &Value, name: &str) -> bool {
    items::item_id(stack).is_some_and(|id| facts.items.name(id) == Some(name))
}

fn count(facts: &MobFacts, slots: &[Option<Value>], name: &str) -> i32 {
    slots
        .iter()
        .flatten()
        .filter(|s| named(facts, s, name))
        .map(items::count)
        .sum()
}

/// `ItemStack.shrink` of a slot.
fn shrink(slot: &mut Option<Value>, by: i32) {
    if let Some(stack) = slot.take() {
        let left = items::count(&stack) - by;
        *slot = (left > 0).then(|| items::with_count(&stack, left));
    }
}

fn put_inventory(t: &mut Turn, slots: Vec<Option<Value>>) {
    food::set_inventory(&mut t.mob.body.data, slots);
}

/// The first slot of a seed it sows, and the crop it becomes.
fn seed(facts: &MobFacts, slots: &[Option<Value>]) -> Option<(usize, u16)> {
    slots.iter().enumerate().find_map(|(i, s)| {
        let name = facts.items.name(items::item_id(s.as_ref()?)?)?;
        facts.village.seeds.get(name).map(|&crop| (i, crop))
    })
}

fn play(t: &mut Turn, name: &str, at: [f64; 3]) {
    if let Some(id) = t.level.facts.sounds.id(name) {
        t.effect(Effect::SoundAt {
            id,
            source: "block",
            at,
            volume: 1.0,
            pitch: 1.0,
        });
    }
}

// ## Harvesting and sowing

/// `HarvestFarmland`: while mobs may grief, a farmer beside a grown crop or
/// bare farmland goes to one at random, breaks it or sows its first seeds
/// there, and from a crop that grows goes on to another, for 200 ticks'
/// work at most.
#[derive(Clone, Debug, PartialEq)]
struct HarvestFarmland {
    cell: Option<Cell>,
    next: i64,
    worked: i32,
    cells: Vec<Cell>,
}

pub fn harvest() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::LookTarget, Cond::Absent),
            (Mem::WalkTarget, Cond::Absent),
            (Mem::SecondaryJobSite, Cond::Present),
        ]),
        60,
        60,
        HarvestFarmland {
            cell: None,
            next: 0,
            worked: 0,
            cells: Vec::new(),
        },
    )
}

fn farmland_below(t: &Turn, [x, y, z]: Cell) -> bool {
    block(t, [x, y - 1, z]).is_some_and(|s| class(t.level.facts, s) == "FarmlandBlock")
}

/// Something to do there: a grown crop, or bare farmland under it.
fn workable(t: &Turn, cell: Cell) -> bool {
    let facts = t.level.facts;
    block(t, cell).is_some_and(|s| grown(facts, s) || air(facts, s) && farmland_below(t, cell))
}

impl HarvestFarmland {
    fn choose(&mut self, t: &mut Turn) {
        self.cell = match self.cells.len() {
            0 => None,
            n => Some(self.cells[t.level_int(n as i32) as usize]),
        };
    }

    fn sow(t: &mut Turn, cell: Cell) {
        let facts = t.level.facts;
        let mut slots = food::inventory(t.data());
        let Some((slot, crop)) = seed(facts, &slots) else {
            return;
        };
        t.level.farmed.push((cell, crop));
        t.effect(Effect::PlaceBlock { cell, state: crop });
        play(t, "minecraft:item.crop.plant", cell.map(f64::from));
        shrink(&mut slots[slot], 1);
        put_inventory(t, slots);
    }
}

impl Timer for HarvestFarmland {
    fn name(&self) -> &'static str {
        "HarvestFarmland"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        if !t.level.rules.mob_griefing || !is_farmer(t) {
            return false;
        }
        let around = around(t);
        self.cells.clear();
        self.cells.extend(around.filter(|&c| workable(t, c)));
        self.choose(t);
        self.cell.is_some()
    }

    fn start(&mut self, t: &mut Turn) {
        if let Some(cell) = self.cell.filter(|_| t.level.time > self.next) {
            walk_to(t, cell);
        }
    }

    fn still(&mut self, _t: &mut Turn) -> bool {
        self.worked < 200
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(cell) = self.cell else {
            self.worked += 1;
            return;
        };
        if !bs::near_center(cell, t.pos(), 1.0) {
            return;
        }
        self.worked += 1;
        if t.level.time <= self.next {
            return;
        }
        let facts = t.level.facts;
        let Some(state) = block(t, cell) else { return };
        if grown(facts, state) {
            if let Some(bare) = facts.blocks.default_state("air") {
                t.level.farmed.push((cell, bare));
            }
            t.effect(Effect::DestroyBlock { cell, state });
        } else if growing(facts, state) {
            self.cells.retain(|c| *c != cell);
            self.choose(t);
            if let Some(cell) = self.cell {
                self.next = t.level.time + 20;
                walk_to(t, cell);
            }
        } else if air(facts, state) && farmland_below(t, cell) {
            Self::sow(t, cell);
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        t.forget(Mem::LookTarget);
        t.forget(Mem::WalkTarget);
        self.worked = 0;
        self.next = t.level.time + 40;
    }
}

fn is_farmer(t: &Turn) -> bool {
    t.data().get("profession").and_then(Value::as_binary) == Some(FARMER.as_bytes())
}

// ## Bone meal

/// `UseBonemeal`: with bone meal, every ten ticks and 160 after the last
/// time, to a growing crop beside it, bone meal in hand; one every 40 ticks
/// on crop after crop, for 80 ticks' work at most.
#[derive(Clone, Debug, PartialEq)]
struct UseBonemeal {
    next: i64,
    last: i64,
    worked: i32,
    crop: Option<Cell>,
}

pub fn bonemeal() -> Box<dyn Behavior> {
    b::timed(
        Conds::new(&[
            (Mem::LookTarget, Cond::Absent),
            (Mem::WalkTarget, Cond::Absent),
        ]),
        60,
        60,
        UseBonemeal {
            next: 0,
            last: 0,
            worked: 0,
            crop: None,
        },
    )
}

/// `pickNextTarget`: one of the growing crops around it, each as likely.
fn growing_crop(t: &mut Turn) -> Option<Cell> {
    let (mut picked, mut seen) = (None, 0);
    for cell in around(t) {
        if block(t, cell).is_some_and(|s| growing(t.level.facts, s)) {
            seen += 1;
            if t.level_int(seen) == 0 {
                picked = Some(cell);
            }
        }
    }
    picked
}

impl Timer for UseBonemeal {
    fn name(&self) -> &'static str {
        "UseBonemeal"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        let age = t.mind.tick;
        if age % 10 != 0 || (self.last != 0 && self.last + 160 > age) {
            return false;
        }
        if count(t.level.facts, &food::inventory(t.data()), BONE_MEAL) == 0 {
            return false;
        }
        self.crop = growing_crop(t);
        self.crop.is_some()
    }

    fn start(&mut self, t: &mut Turn) {
        if let Some(cell) = self.crop {
            walk_to(t, cell);
        }
        let held = t.level.facts.items.id(BONE_MEAL);
        let held = held.map(|id| items::new_stack(id, 1, None));
        t.mob.body.mob.equipment.set(Slot::Mainhand, held);
        self.next = t.level.time;
        self.worked = 0;
    }

    fn still(&mut self, _t: &mut Turn) -> bool {
        self.worked < 80 && self.crop.is_some()
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(cell) = self.crop else { return };
        if t.level.time < self.next || !bs::near_center(cell, t.pos(), 1.0) {
            return;
        }
        self.worked += 1;
        let facts = t.level.facts;
        let mut slots = food::inventory(t.data());
        let meal = slots
            .iter()
            .position(|s| s.as_ref().is_some_and(|s| named(facts, s, BONE_MEAL)));
        let Some(slot) = meal else { return };
        if !grow(t, cell) {
            return;
        }
        shrink(&mut slots[slot], 1);
        put_inventory(t, slots);
        t.effect(Effect::LevelEvent {
            cell,
            kind: PLANT_GROWTH,
            data: 15,
        });
        self.crop = growing_crop(t);
        if let Some(cell) = self.crop {
            walk_to(t, cell);
        }
        self.next = t.level.time + 40;
    }

    fn stop(&mut self, t: &mut Turn) {
        t.mob.body.mob.equipment.set(Slot::Mainhand, None);
        self.last = t.mind.tick;
    }
}

// ## The composter

/// `WorkAtComposter.useWorkstation`: where its job site holds a composter,
/// it bakes bread and composts its spare seeds.
pub fn use_composter(t: &mut Turn, cell: Cell) {
    let facts = t.level.facts;
    let Some(state) = block(t, cell).filter(|&s| facts.blocks.is(s, "composter")) else {
        return;
    };
    make_bread(t);
    compost(t, cell, state);
}

/// `makeBread`: up to three loaves of three wheat each, the last wheat
/// first; what it has no room for falls half a block above its feet.
fn make_bread(t: &mut Turn) {
    let facts = t.level.facts;
    let mut slots = food::inventory(t.data());
    if count(facts, &slots, BREAD) > BREAD_ENOUGH {
        return;
    }
    let loaves = LOAVES.min(count(facts, &slots, WHEAT) / WHEAT_A_LOAF);
    let Some(bread) = facts.items.id(BREAD).filter(|_| loaves > 0) else {
        return;
    };
    let mut wheat = loaves * WHEAT_A_LOAF;
    for slot in slots.iter_mut().rev() {
        let Some(held) = slot.as_ref().filter(|s| named(facts, s, WHEAT)) else {
            continue;
        };
        let used = items::count(held).min(wheat);
        shrink(slot, used);
        wheat -= used;
    }
    let bread = items::new_stack(bread, loaves, None);
    let left = food::add(facts, &mut slots, &bread);
    put_inventory(t, slots);
    if left > 0 {
        let [x, y, z] = t.pos();
        t.effect(Effect::Spill {
            stack: items::with_count(&bread, left),
            at: [x, y + 0.5, z],
        });
    }
}

/// `ComposterBlock.addLayer`: whether an item with `chance` in a hundred
/// adds a layer at `level`; the first always does, with no draw.
fn adds_layer(t: &mut Turn, level: i32, chance: i32) -> bool {
    level == 0 || t.level_int(100) < chance
}

/// `compostItems`: a ready composter emptied, then up to twenty seeds of
/// the kinds it composts, past ten of each it keeps, from its last slot on,
/// until the composter is full.
fn compost(t: &mut Turn, cell: Cell, from: u16) {
    let facts = t.level.facts;
    let level = facts.blocks.property(from, "level");
    let mut level: i32 = level.and_then(|l| l.parse().ok()).unwrap_or(0);
    if level == READY {
        extract(t, cell);
        level = 0;
    }
    let emptied = level;
    let mut slots = food::inventory(t.data());
    let mut seen = vec![0; facts.village.composts.len()];
    let mut left = COMPOSTED;
    'slots: for slot in slots.iter_mut().rev() {
        if left <= 0 {
            break;
        }
        let Some(name) = slot
            .as_ref()
            .and_then(|s| facts.items.name(items::item_id(s)?))
        else {
            continue;
        };
        let Some(kind) = facts.village.composts.iter().position(|c| c == name) else {
            continue;
        };
        let chance = facts.compostable.get(name).copied();
        let held = slot.as_ref().map_or(0, items::count);
        seen[kind] += held;
        let used = (seen[kind] - SEEDS_KEPT).min(left).min(held);
        if used <= 0 {
            continue;
        }
        left -= used;
        for _ in 0..used {
            if let Some(chance) = chance.filter(|_| level < FULL) {
                if adds_layer(t, level, chance) {
                    level += 1;
                }
                shrink(slot, 1);
            }
            if level == FULL {
                break 'slots;
            }
        }
    }
    put_inventory(t, slots);
    if let Some(to) = facts
        .blocks
        .with_property(from, "level", &level.to_string())
        .filter(|&to| to != from)
    {
        t.level.farmed.push((cell, to));
        t.effect(Effect::Grow { cell, from, to });
        t.effect(Effect::GameEvent {
            event: "block_change",
            cell,
        });
    }
    t.effect(Effect::LevelEvent {
        cell,
        kind: COMPOSTER_FILL,
        data: i32::from(level != emptied),
    });
}

/// `ComposterBlock.extractProduce`: a bone meal above the composter, and
/// its sound.
fn extract(t: &mut Turn, cell: Cell) {
    let [x, y, z] = cell.map(f64::from);
    let mut aside = || ((t.level.random.float() - 0.5) * 0.7) as f64;
    let (dx, dz) = (aside(), aside());
    if let Some(meal) = t.level.facts.items.id(BONE_MEAL) {
        t.effect(Effect::Spill {
            stack: items::new_stack(meal, 1, None),
            at: [x + 0.5 + dx, y + 1.01, z + 0.5 + dz],
        });
    }
    play(
        t,
        "minecraft:block.composter.empty",
        [x + 0.5, y + 0.5, z + 0.5],
    );
}
