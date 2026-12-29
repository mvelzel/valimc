//! How a copper golem carries items (vanilla's `TransportItemsBetweenContainers`
//! with `CopperGolemAi`'s parts, VMC-043m3): with an empty hand it looks for a
//! copper chest it has not been to, walks there, opens it and takes up to
//! sixteen of the first stack; with something in hand it does the same at
//! chests and trapped chests that are empty or hold that item. A chest another
//! has open it waits for; after ten chests it rests.
//!
//! What a chest holds is its owner's. Near its target the golem says which
//! chest it is at and whether it holds it open (`Effect::Chest`), every tick;
//! its next turn finds what matters of the chest in `Level::chests`. What it
//! takes or puts goes out as `Effect::Carry`, which the owner does and gives
//! back as what is in its hand.

use crate::mobs::ai::brain::behavior::Timer;
use crate::mobs::ai::brain::behaviors::walk_and_look;
use crate::mobs::ai::brain::{Global, Mem, MemValue, Tracker};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::turn::{Kinds, Turn};
use crate::mobs::ai::{navigation, shapes};
use crate::mobs::facts::MobFacts;
use crate::mobs::level::Level;
use crate::mobs::model::Slot;
use crate::mobs::monsters::{flag, states};
use crate::mobs::sensing::Entity;
use crate::mobs::term::Value;
use crate::physics::Aabb;
use std::collections::HashMap;
use std::sync::Arc;

/// `TARGET_INTERACTION_TIME`, and the tick of it that is heard.
const INTERACTION: i32 = 60;
const HEARD: i32 = 9;
/// The ticks chests are remembered, and how many of each kind.
const REMEMBERED: i64 = 6000;
const VISITED: usize = 10;
const UNREACHABLE: usize = 50;
/// The ticks it rests once no chest is left to visit.
const REST: i64 = 140;
/// The distances it waits, opens (a path done, or not) and stays open at.
const QUEUE: f64 = 3.0;
const REACH: f64 = 0.5;
const REACH_AT_END: f64 = 1.0;
const KEEP: f64 = 2.0;
/// How near it asks after its chest: its next step is within `QUEUE` only
/// from here.
const ASK: f64 = 5.0;
/// The turns it stands at a chest nobody tells it of (locked, or out of its
/// owner's reach) before it gives it up.
const UNKNOWN: i32 = 10;

/// What a golem's owner says of the chest it is at.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChestView {
    pub cell: [i32; 3],
    /// It holds something.
    pub filled: bool,
    /// It takes what the golem holds: empty, or with that item in it.
    pub takes: bool,
    /// All the golem holds fits.
    pub fits: bool,
    /// How many others have it open.
    pub open: i32,
    /// It has a lock (`isLocked`).
    pub locked: bool,
}

/// The chests golems are at, of their owner, and what their turns made of
/// the lids since: a chest one opens is open to those after it.
#[derive(Clone, Debug, Default)]
pub struct Chests {
    pub views: HashMap<[u8; 16], ChestView>,
    pub opened: HashMap<[i32; 3], i32>,
}

/// The states of the chests it takes from and those it brings to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChestStates {
    copper: Vec<u16>,
    plain: Vec<u16>,
    trapped: Vec<u16>,
    /// The chests with another half, and the way there.
    halves: HashMap<u16, [i32; 3]>,
    cat: u16,
}

impl ChestStates {
    pub fn new(facts: &MobFacts) -> Result<ChestStates, String> {
        let copper = facts
            .tags
            .get("minecraft:block", "minecraft:copper_chests")
            .ok_or("no copper chests")?
            .iter()
            .filter_map(|&id| facts.blocks.block(id as u16))
            .flat_map(|block| block.first..=block.last)
            // It only looks among chests (`ChestBlockEntity`).
            .filter(|&state| {
                let shape = facts.blocks.property(state, "type");
                matches!(shape, Some("single" | "left" | "right"))
            })
            .collect::<Vec<u16>>();
        let plain = states(facts, "minecraft:chest")?;
        let trapped = states(facts, "minecraft:trapped_chest")?;
        let mut halves = HashMap::new();
        for &state in copper.iter().chain(&plain).chain(&trapped) {
            let turn = match facts.blocks.property(state, "type") {
                Some("left") => 1,
                Some("right") => 3,
                _ => continue,
            };
            // `getConnectedDirection`: a left half's other is clockwise.
            const WAYS: [(&str, [i32; 3]); 4] = [
                ("south", [0, 0, 1]),
                ("west", [-1, 0, 0]),
                ("north", [0, 0, -1]),
                ("east", [1, 0, 0]),
            ];
            let facing = facts.blocks.property(state, "facing");
            let at = WAYS
                .iter()
                .position(|(name, _)| facing == Some(name))
                .ok_or("a chest facing nowhere")?;
            halves.insert(state, WAYS[(at + turn) % 4].1);
        }
        Ok(ChestStates {
            copper,
            plain,
            trapped,
            halves,
            cat: facts.entities.id("minecraft:cat").ok_or("no cat")?,
        })
    }

    /// `ChestBlock.isChestBlockedAt`: a block above keeps it shut, or a cat
    /// that sits on it.
    fn shut(&self, t: &Turn, cell: [i32; 3]) -> bool {
        let above = [cell[0], cell[1] + 1, cell[2]];
        let from = above.map(|v| v as f64);
        let on = Aabb::new(from, from.map(|v| v + 1.0));
        t.level.conductor(above)
            || t.mobs_in(Kinds::Types(&[self.cat]), &on).iter().any(|c| {
                match t.sensing.entity(&c.reference) {
                    Some(Entity::Mob(m)) => {
                        m.extra.data.as_ref().is_some_and(|d| flag(d, "sitting"))
                    }
                    _ => false,
                }
            })
    }

    /// The chest's cells: itself and its other half, where there is one.
    fn cells(&self, level: &Level, chest: Chest) -> Vec<[i32; 3]> {
        let mut cells = vec![chest.pos];
        if let Some(way) = self.halves.get(&chest.state) {
            let other = std::array::from_fn(|a| chest.pos[a] + way[a]);
            if level.block(other).is_some_and(|s| self.kind(s).is_some()) {
                cells.push(other);
            }
        }
        cells
    }

    /// Which kind of chest `state` is; copper ones age into one another.
    fn kind(&self, state: u16) -> Option<u8> {
        [&self.copper, &self.plain, &self.trapped]
            .iter()
            .position(|kind| kind.contains(&state))
            .map(|kind| kind as u8)
    }

    fn wanted(&self, state: u16, picking: bool) -> bool {
        self.kind(state).is_some_and(|kind| (kind == 0) == picking)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Chest {
    pos: [i32; 3],
    /// As it was when chosen.
    state: u16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
    Travelling,
    Queuing,
    Interacting,
}

/// `ContainerInteractionState`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Doing {
    Taking,
    TakingNothing,
    Putting,
    PuttingNothing,
}

impl Doing {
    /// `CopperGolemState`.
    fn pose(self) -> i64 {
        match self {
            Doing::Taking => 1,
            Doing::TakingNothing => 2,
            Doing::Putting => 3,
            Doing::PuttingNothing => 4,
        }
    }

    fn sound(self) -> &'static str {
        match self {
            Doing::Taking => "minecraft:entity.copper_golem.no_item_get",
            Doing::TakingNothing => "minecraft:entity.copper_golem.no_item_no_get",
            Doing::Putting => "minecraft:entity.copper_golem.item_drop",
            Doing::PuttingNothing => "minecraft:entity.copper_golem.item_no_drop",
        }
    }
}

/// `TransportItemsBetweenContainers`.
#[derive(Clone, Debug, PartialEq)]
pub struct Carry {
    chests: Arc<ChestStates>,
    target: Option<Chest>,
    state: State,
    doing: Option<Doing>,
    ticks: i32,
    /// The cells of the chest it holds open (`openedChestPos`).
    open: Vec<[i32; 3]>,
    unknown: i32,
}

impl Carry {
    pub fn new(chests: Arc<ChestStates>) -> Carry {
        Carry {
            chests,
            target: None,
            state: State::Travelling,
            doing: None,
            ticks: 0,
            open: Vec::new(),
            unknown: 0,
        }
    }

    // ## Its target

    /// `updateInvalidTarget`: whether it had to look for another.
    fn update_target(&mut self, t: &mut Turn) -> bool {
        if self.valid_target(t) {
            return false;
        }
        self.drop_target(t);
        match self.find(t) {
            Some(chest) => {
                self.target = Some(chest);
                self.travel(t);
                self.visit(t, chest.pos);
            }
            None => self.rest(t),
        }
        true
    }

    fn valid_target(&mut self, t: &mut Turn) -> bool {
        let Some(chest) = self.target else {
            return false;
        };
        // Its own block entity still: a copper chest that aged keeps it.
        let there = t.level.block(chest.pos);
        let same = there.and_then(|s| self.chests.kind(s)) == self.chests.kind(chest.state);
        if !self.chests.wanted(chest.state, picking(t)) || !same || self.chests.shut(t, chest.pos) {
            return false;
        }
        // Vanilla does not choose it at all (`isContainerLocked`); its owner
        // is heard only once it is chosen, and marked visited by then.
        if view(t, chest).is_some_and(|v| v.locked) {
            return false;
        }
        if self.state != State::Travelling || self.path_leads(t, chest) {
            return true;
        }
        self.give_up(t, chest.pos);
        false
    }

    /// `hasValidTravellingPath`.
    fn path_leads(&self, t: &mut Turn, chest: Chest) -> bool {
        let path = match navigation::path(t) {
            Some(path) => Some(path.clone()),
            None => navigation::path_to(t, chest.pos.map(|v| v as f64 + 0.5), 0),
        };
        let end = path.as_ref().and_then(|p| p.nodes.last().copied());
        let feet = end.map_or(t.pos(), crate::mobs::ai::paths::bottom_center);
        let from = middle(t, feet);
        let reaches = within(t, self.reach(t), chest, from);
        (path.is_none() && !reaches) || (reaches && sees_a_side(t.level, chest.pos, from))
    }

    /// `getTransportTarget`: the nearest chest it wants, has not been to and
    /// could reach.
    fn find(&self, t: &mut Turn) -> Option<Chest> {
        let (across, up) = if t.mob.body.mob.riding.vehicle.is_some() {
            (1, 1)
        } else {
            (32, 8)
        };
        let wanted: Vec<u16> = if picking(t) {
            self.chests.copper.clone()
        } else {
            [&self.chests.plain[..], &self.chests.trapped[..]].concat()
        };
        let been: Vec<Global> = [
            Mem::VisitedBlockPositions,
            Mem::UnreachableTransportBlockPositions,
        ]
        .into_iter()
        .flat_map(|m| places(t, m))
        .collect();
        let at = t.block();
        let (min, max) = (
            [at[0] - across, at[1] - up, at[2] - across],
            [at[0] + across, at[1] + up, at[2] + across],
        );
        let mut best: Option<(f64, Chest)> = None;
        // Chunk by chunk: one that is not loaded holds none.
        for cz in min[2] >> 4..=max[2] >> 4 {
            for cx in min[0] >> 4..=max[0] >> 4 {
                let from = [min[0].max(cx * 16), min[1], min[2].max(cz * 16)];
                let to = [max[0].min(cx * 16 + 15), max[1], max[2].min(cz * 16 + 15)];
                for (pos, state) in t.level.find_blocks(from, to, &wanted) {
                    let distance = t.distance_sq(pos.map(|v| v as f64 + 0.5));
                    if best.is_some_and(|(d, _)| distance >= d) {
                        continue;
                    }
                    let chest = Chest { pos, state };
                    // One shut on either half has no container.
                    let passed = self.chests.cells(t.level, chest).into_iter().any(|cell| {
                        self.chests.shut(t, cell)
                            || been
                                .iter()
                                .any(|g| g.pos == cell && g.dimension == t.level.dimension)
                    });
                    if !passed {
                        best = Some((distance, chest));
                    }
                }
            }
        }
        best.map(|(_, chest)| chest)
    }

    // ## What it remembers

    /// `setVisitedBlockPos`.
    fn visit(&mut self, t: &mut Turn, pos: [i32; 3]) {
        let mut visited = places(t, Mem::VisitedBlockPositions);
        add(t, &mut visited, pos);
        if visited.len() > VISITED {
            self.rest(t);
        } else {
            remember(t, Mem::VisitedBlockPositions, visited);
        }
    }

    /// `markVisitedBlockPosAsUnreachable`.
    fn give_up(&mut self, t: &mut Turn, pos: [i32; 3]) {
        let mut visited = places(t, Mem::VisitedBlockPositions);
        visited.retain(|g| g.pos != pos || g.dimension != t.level.dimension);
        let mut unreachable = places(t, Mem::UnreachableTransportBlockPositions);
        add(t, &mut unreachable, pos);
        if unreachable.len() > UNREACHABLE {
            self.rest(t);
        } else {
            remember(t, Mem::VisitedBlockPositions, visited);
            remember(t, Mem::UnreachableTransportBlockPositions, unreachable);
        }
    }

    /// `stopTargetingCurrentTarget`.
    fn drop_target(&mut self, t: &mut Turn) {
        self.ticks = 0;
        self.unknown = 0;
        self.target = None;
        navigation::stop(t);
        t.forget(Mem::WalkTarget);
    }

    /// `clearMemoriesAfterMatchingTargetFound`.
    fn found(&mut self, t: &mut Turn) {
        self.drop_target(t);
        t.forget(Mem::VisitedBlockPositions);
        t.forget(Mem::UnreachableTransportBlockPositions);
    }

    /// `enterCooldownAfterNoMatchingTargetFound`.
    fn rest(&mut self, t: &mut Turn) {
        self.found(t);
        t.remember(Mem::TransportItemsCooldownTicks, MemValue::Int(REST));
    }

    // ## Its way there

    /// `onStartTravelling`.
    fn travel(&mut self, t: &mut Turn) {
        self.close(t);
        t.mob.body.data.set("state", Value::Int(0));
        self.state = State::Travelling;
        self.doing = None;
        self.ticks = 0;
    }

    /// `getInteractionRange`.
    fn reach(&self, t: &Turn) -> f64 {
        if navigation::path(t).is_some_and(|p| p.done()) {
            REACH_AT_END
        } else {
            REACH
        }
    }

    /// `isAnotherMobInteractingWithTarget`.
    fn taken(&self, t: &Turn, chest: Chest) -> bool {
        let since = t.level.chests.opened.get(&chest.pos).copied().unwrap_or(0);
        view(t, chest).is_some_and(|v| v.open + since > 0)
    }

    /// `onTravelToTarget`.
    fn go(&mut self, t: &mut Turn, chest: Chest) {
        let from = middle(t, t.pos());
        if within(t, QUEUE, chest, from) && self.taken(t, chest) {
            stop_in_place(t);
            self.state = State::Queuing;
        } else if within(t, self.reach(t), chest, from) {
            match view(t, chest) {
                Some(v) => {
                    self.unknown = 0;
                    self.doing = Some(match (picking(t), v.filled, v.takes) {
                        (true, true, _) => Doing::Taking,
                        (true, false, _) => Doing::TakingNothing,
                        (false, _, true) => Doing::Putting,
                        (false, _, false) => Doing::PuttingNothing,
                    });
                    self.state = State::Interacting;
                }
                None if self.unknown < UNKNOWN => self.unknown += 1,
                None => {
                    self.give_up(t, chest.pos);
                    self.drop_target(t);
                }
            }
        } else {
            walk_and_look(t, chest.pos, 1.0, 0);
        }
    }

    // ## At the chest

    /// `onReachedTarget`.
    fn interact(&mut self, t: &mut Turn, chest: Chest) {
        if !within(t, KEEP, chest, middle(t, t.pos())) {
            self.travel(t);
            return;
        }
        t.remember(
            Mem::LookTarget,
            MemValue::Tracker(Tracker::block(chest.pos)),
        );
        stop_in_place(t);
        let (Some(v), Some(doing)) = (view(t, chest), self.doing) else {
            return;
        };
        self.ticks += 1;
        match self.ticks {
            1 => {
                self.open = self.chests.cells(t.level, chest);
                lid(t, &self.open, 1);
                t.mob.body.data.set("state", Value::Int(doing.pose()));
            }
            HEARD => t.play(doing.sound(), 1.0, 1.0),
            INTERACTION => self.close(t),
            _ => {}
        }
        if self.ticks < INTERACTION {
            return;
        }
        let take = picking(t);
        let moves = if take { v.filled } else { v.takes };
        if moves {
            t.effect(Effect::Carry {
                cell: chest.pos,
                take,
            });
        }
        if moves && (take || v.fits) {
            self.found(t);
        } else {
            self.drop_target(t);
        }
        self.travel(t);
    }

    fn close(&mut self, t: &mut Turn) {
        let cells = std::mem::take(&mut self.open);
        lid(t, &cells, -1);
    }
}

impl Timer for Carry {
    fn name(&self) -> &'static str {
        "TransportItemsBetweenContainers"
    }

    fn extra(&mut self, t: &mut Turn) -> bool {
        t.mob.body.mob.leash.is_none()
    }

    fn start(&mut self, t: &mut Turn) {
        navigation::set_below_surface(t, true);
    }

    fn still(&mut self, t: &mut Turn) -> bool {
        !t.has(Mem::TransportItemsCooldownTicks)
            && !t.has(Mem::IsPanicking)
            && t.mob.body.mob.leash.is_none()
    }

    fn tick(&mut self, t: &mut Turn) {
        let updated = self.update_target(t);
        let Some(chest) = self.target else {
            self.stop(t);
            return;
        };
        if !updated {
            if self.state == State::Queuing && !self.taken(t, chest) {
                self.state = State::Travelling;
                walk_and_look(t, chest.pos, 1.0, 0);
            }
            if self.state == State::Travelling {
                self.go(t, chest);
            }
            if self.state == State::Interacting {
                self.interact(t, chest);
            }
        }
        if let Some(chest) = self.target
            && within(t, ASK, chest, middle(t, t.pos()))
        {
            t.effect(Effect::Chest {
                cell: chest.pos,
                open: !self.open.is_empty(),
            });
        }
    }

    fn stop(&mut self, t: &mut Turn) {
        self.travel(t);
        navigation::set_below_surface(t, false);
    }
}

fn lid(t: &mut Turn, cells: &[[i32; 3]], by: i32) {
    for cell in cells {
        *t.level.chests.opened.entry(*cell).or_default() += by;
    }
}

fn picking(t: &Turn) -> bool {
    t.mob.body.mob.equipment.get(Slot::Mainhand).is_none()
}

fn view(t: &Turn, chest: Chest) -> Option<ChestView> {
    let view = t.level.chests.views.get(&t.mob.uuid)?;
    (view.cell == chest.pos).then_some(*view)
}

fn places(t: &Turn, m: Mem) -> Vec<Global> {
    match t.memory(m) {
        Some(MemValue::Globals(places)) => places.clone(),
        _ => Vec::new(),
    }
}

fn add(t: &Turn, places: &mut Vec<Global>, pos: [i32; 3]) {
    let place = Global {
        dimension: t.level.dimension.clone(),
        pos,
    };
    if !places.contains(&place) {
        places.push(place);
    }
}

fn remember(t: &mut Turn, m: Mem, places: Vec<Global>) {
    t.remember_for(m, MemValue::Globals(places), REMEMBERED);
}

/// `setMiddleYPosition`.
fn middle(t: &Turn, feet: [f64; 3]) -> [f64; 3] {
    let b = t.bbox();
    [feet[0], feet[1] + (b.max[1] - b.min[1]) / 2.0, feet[2]]
}

/// `isWithinTargetDistance`: its box around `from` meets the chest's grown
/// by `distance`.
fn within(t: &Turn, distance: f64, chest: Chest, from: [f64; 3]) -> bool {
    let b = t.bbox();
    let size: [f64; 3] = std::array::from_fn(|a| b.max[a] - b.min[a]);
    let own = Aabb {
        min: std::array::from_fn(|a| from[a] - size[a] / 2.0),
        max: std::array::from_fn(|a| from[a] + size[a] / 2.0),
    };
    let boxes = shapes::state_boxes(t.level.physics, chest.state, chest.pos);
    let grow = [distance, 0.5, distance];
    let near = Aabb {
        min: std::array::from_fn(|a| {
            boxes.iter().map(|b| b.min[a]).fold(f64::MAX, f64::min) - grow[a]
        }),
        max: std::array::from_fn(|a| {
            boxes.iter().map(|b| b.max[a]).fold(f64::MIN, f64::max) + grow[a]
        }),
    };
    crate::mobs::sensing::intersects(&near, &own)
}

/// `canSeeAnyTargetSide`.
fn sees_a_side(level: &Level, chest: [i32; 3], eye: [f64; 3]) -> bool {
    (0..6).any(|face| {
        let step = shapes::step(face);
        let side: [f64; 3] = std::array::from_fn(|a| chest[a] as f64 + 0.5 + 0.5 * step[a] as f64);
        shapes::ray_cell(level, eye, side) == Some(chest)
    })
}

/// `stopInPlace`.
fn stop_in_place(t: &mut Turn) {
    navigation::stop(t);
    let motion = &mut t.mob.body.mob.motion;
    motion.strafe = 0.0;
    motion.up = 0.0;
    motion.forward = 0.0;
    motion.speed = 0.0;
    t.mob.body.velocity[0] = 0.0;
    t.mob.body.velocity[2] = 0.0;
}
