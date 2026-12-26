//! Rails (VMC-046b1): `BaseRailBlock` and its three kinds on the
//! block-update engine. A rail placed or told to turn looks at the rails
//! beside it, also a block up or down, takes the shape that joins them and
//! bends those that have an end free (`RailState`); one without its floor, or
//! a slope without the block it leans on, drops; powered and activator rails
//! pass power along their own kind (`findPoweredRailSignal`); a detector rail
//! with a minecart on it gives power and tells the rails it joins
//! (`checkPressed`).

use super::at;
use super::components::EntityKind;
use super::piston::MOVED;
use super::power::Kind;
use super::updater::{ALL, Destroyed, Engine, UPDATE_LIMIT, Update, World};
use crate::physics::cart::{Rails, Track};
use crate::worldgen::blocks::{BlockSet, BlockTable, REDSTONE_CONDUCTOR, SIGNAL_SOURCE};

const DOWN: usize = 0;
const UP: usize = 1;
const NORTH: usize = 2;
const SOUTH: usize = 3;
const WEST: usize = 4;
const EAST: usize = 5;
/// How many rails of one kind pass power on.
const REACH: usize = 8;
/// `DetectorRailBlock.PRESSED_CHECK_PERIOD`.
const PRESSED: i32 = 20;

/// `RailShape`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shape {
    NorthSouth,
    EastWest,
    AscendingEast,
    AscendingWest,
    AscendingNorth,
    AscendingSouth,
    SouthEast,
    SouthWest,
    NorthWest,
    NorthEast,
}

impl Shape {
    const ALL: [(Shape, &'static str); 10] = [
        (Shape::NorthSouth, "north_south"),
        (Shape::EastWest, "east_west"),
        (Shape::AscendingEast, "ascending_east"),
        (Shape::AscendingWest, "ascending_west"),
        (Shape::AscendingNorth, "ascending_north"),
        (Shape::AscendingSouth, "ascending_south"),
        (Shape::SouthEast, "south_east"),
        (Shape::SouthWest, "south_west"),
        (Shape::NorthWest, "north_west"),
        (Shape::NorthEast, "north_east"),
    ];

    /// The shape a rail's state holds.
    pub fn of(table: &BlockTable, state: u16) -> Option<Shape> {
        let value = table.value(state, "shape")?;
        Shape::ALL.iter().find(|s| s.1 == value).map(|s| s.0)
    }

    fn name(self) -> &'static str {
        Shape::ALL
            .iter()
            .find(|s| s.0 == self)
            .map_or("north_south", |s| s.1)
    }

    /// The side a slope climbs to.
    pub fn climbs(self) -> Option<usize> {
        match self {
            Shape::AscendingEast => Some(EAST),
            Shape::AscendingWest => Some(WEST),
            Shape::AscendingNorth => Some(NORTH),
            Shape::AscendingSouth => Some(SOUTH),
            _ => None,
        }
    }

    /// The cells it joins (`RailState.updateConnections`).
    fn joins(self, pos: [i32; 3]) -> [[i32; 3]; 2] {
        let to = |d| at(pos, d);
        let up = |d| at(at(pos, d), UP);
        match self {
            Shape::NorthSouth => [to(NORTH), to(SOUTH)],
            Shape::EastWest => [to(WEST), to(EAST)],
            Shape::AscendingEast => [to(WEST), up(EAST)],
            Shape::AscendingWest => [up(WEST), to(EAST)],
            Shape::AscendingNorth => [up(NORTH), to(SOUTH)],
            Shape::AscendingSouth => [to(NORTH), up(SOUTH)],
            Shape::SouthEast => [to(EAST), to(SOUTH)],
            Shape::SouthWest => [to(WEST), to(SOUTH)],
            Shape::NorthWest => [to(WEST), to(NORTH)],
            Shape::NorthEast => [to(EAST), to(NORTH)],
        }
    }

    fn north_south(self) -> bool {
        matches!(
            self,
            Shape::NorthSouth | Shape::AscendingNorth | Shape::AscendingSouth
        )
    }

    fn east_west(self) -> bool {
        matches!(
            self,
            Shape::EastWest | Shape::AscendingEast | Shape::AscendingWest
        )
    }

    /// A straight shape's slope, where a rail stands above one of its ends.
    fn sloped(self, above: [bool; 4]) -> Shape {
        let [north, south, west, east] = above;
        match self {
            Shape::NorthSouth if south => Shape::AscendingSouth,
            Shape::NorthSouth if north => Shape::AscendingNorth,
            Shape::EastWest if west => Shape::AscendingWest,
            Shape::EastWest if east => Shape::AscendingEast,
            shape => shape,
        }
    }
}

/// Every state's rail, for the minecarts that run on them (VMC-046b2): the
/// rail blocks, as far as they are in `#rails`.
pub struct Tracks {
    tagged: BlockSet,
    rails: Vec<Option<(Shape, Track)>>,
    table: std::sync::Arc<BlockTable>,
}

impl Tracks {
    pub fn new(table: &std::sync::Arc<BlockTable>) -> Result<Tracks, String> {
        let mut rails = Vec::new();
        let tagged = table.tag("minecraft:rails")?.clone();
        for (name, kind) in [
            ("minecraft:rail", 0),
            ("minecraft:detector_rail", 0),
            ("minecraft:powered_rail", 1),
            ("minecraft:activator_rail", 2),
        ] {
            for state in table.states_of(table.block(name)?) {
                let powered = table.value(state, "powered") == Some("true");
                let track = match kind {
                    1 => Track::Powered(powered),
                    2 => Track::Activator(powered),
                    _ => Track::Plain,
                };
                if rails.len() <= state as usize {
                    rails.resize(state as usize + 1, None);
                }
                rails[state as usize] = Shape::of(table, state)
                    .filter(|_| table.in_tag(state, &tagged))
                    .map(|shape| (shape, track));
            }
        }
        Ok(Tracks {
            tagged,
            rails,
            table: table.clone(),
        })
    }
}

impl Rails for Tracks {
    fn rail(&self, state: u16) -> Option<(Shape, Track)> {
        self.rails.get(state as usize).copied().flatten()
    }

    fn tagged(&self, state: u16) -> bool {
        self.table.in_tag(state, &self.tagged)
    }

    fn conducts(&self, state: u16) -> bool {
        self.table.flag2(state, REDSTONE_CONDUCTOR)
    }
}

/// `RailState`: a rail and the cells it joins.
struct Rail {
    pos: [i32; 3],
    state: u16,
    straight: bool,
    joins: Vec<[i32; 3]>,
}

impl Rail {
    /// `hasConnection`: whether it joins the column of `pos`.
    fn joins(&self, pos: [i32; 3]) -> bool {
        self.joins.iter().any(|j| j[0] == pos[0] && j[2] == pos[2])
    }

    fn can_join(&self, pos: [i32; 3]) -> bool {
        self.joins(pos) || self.joins.len() != 2
    }
}

fn is_rail(kind: Kind) -> bool {
    matches!(kind, Kind::Rail | Kind::PoweredRail | Kind::DetectorRail)
}

impl<W: World> Engine<'_, W> {
    fn rail_kind(&self, state: u16) -> Option<Kind> {
        let facts = self.power_facts()?;
        let kind = facts.component(&self.rules.table, state)?.kind;
        is_rail(kind).then_some(kind)
    }

    /// Whether the block is one of vanilla's rails.
    pub(super) fn is_rail(&self, state: u16) -> bool {
        self.rail_kind(state).is_some()
    }

    /// `BaseRailBlock.isRail`: one that is in `#rails` as well.
    fn is_tagged_rail(&self, state: u16) -> bool {
        self.is_rail(state)
            && self
                .power_facts()
                .is_some_and(|facts| self.rules.table.in_tag(state, &facts.rails))
    }

    pub(super) fn is_detector(&self, state: u16) -> bool {
        self.rail_kind(state) == Some(Kind::DetectorRail)
    }

    fn rail_at(&mut self, pos: [i32; 3]) -> bool {
        let state = self.world.get(pos);
        self.is_tagged_rail(state)
    }

    fn rail_shape(&self, state: u16) -> Shape {
        Shape::of(&self.rules.table, state).unwrap_or(Shape::NorthSouth)
    }

    fn shaped(&self, state: u16, shape: Shape) -> u16 {
        let table = &self.rules.table;
        table.with(state, "shape", shape.name()).unwrap_or(state)
    }

    fn rail(&self, pos: [i32; 3], state: u16) -> Rail {
        Rail {
            pos,
            state,
            straight: self.rail_kind(state) != Some(Kind::Rail),
            joins: self.rail_shape(state).joins(pos).to_vec(),
        }
    }

    /// `getRail`: the rail at `pos`, above or below it.
    fn rail_near(&mut self, pos: [i32; 3]) -> Option<Rail> {
        for p in [pos, at(pos, UP), at(pos, DOWN)] {
            let state = self.world.get(p);
            if self.is_tagged_rail(state) {
                return Some(self.rail(p, state));
            }
        }
        None
    }

    /// `removeSoftConnections`: only rails that join it back stay joined.
    fn firm(&mut self, rail: &mut Rail) {
        let joins = std::mem::take(&mut rail.joins);
        for join in joins {
            if let Some(other) = self.rail_near(join).filter(|o| o.joins(rail.pos)) {
                rail.joins.push(other.pos);
            }
        }
    }

    /// `hasNeighborRail`: whether a rail near `pos` can join one at `from`.
    fn joinable(&mut self, pos: [i32; 3], from: [i32; 3]) -> bool {
        let Some(mut rail) = self.rail_near(pos) else {
            return false;
        };
        self.firm(&mut rail);
        rail.can_join(from)
    }

    /// Whether a rail stands above the north, south, west and east end.
    fn rails_above(&mut self, pos: [i32; 3]) -> [bool; 4] {
        [NORTH, SOUTH, WEST, EAST].map(|d| self.rail_at(at(at(pos, d), UP)))
    }

    /// `countPotentialConnections`.
    fn rails_beside(&mut self, pos: [i32; 3]) -> usize {
        [NORTH, EAST, SOUTH, WEST]
            .into_iter()
            .filter(|&d| self.rail_near(at(pos, d)).is_some())
            .count()
    }

    /// The shape `RailState.place` gives the rail `state` at `pos`.
    fn placed_shape(&mut self, pos: [i32; 3], state: u16, signal: bool) -> Shape {
        let straight = self.rail_kind(state) != Some(Kind::Rail);
        let current = self.rail_shape(state);
        let [n, s, w, e] = [NORTH, SOUTH, WEST, EAST].map(|d| self.joinable(at(pos, d), pos));
        let (along_z, along_x) = (n || s, w || e);
        // The curves in the order a rail with power prefers them last.
        let curves = [
            (s && e, Shape::SouthEast),
            (s && w, Shape::SouthWest),
            (n && e, Shape::NorthEast),
            (n && w, Shape::NorthWest),
        ];
        let mut shape = match (along_z, along_x) {
            (true, false) => Some(Shape::NorthSouth),
            (false, true) => Some(Shape::EastWest),
            _ => None,
        };
        if !straight && [n, s, w, e].into_iter().filter(|&j| j).count() == 2 {
            shape = curves.iter().find(|c| c.0).map(|c| c.1).or(shape);
        }
        if shape.is_none() {
            if along_z && along_x {
                shape = Some(current);
            }
            if !straight {
                let mut open = curves.iter().filter(|c| c.0).map(|c| c.1);
                shape = if signal {
                    open.next_back()
                } else {
                    open.next()
                }
                .or(shape);
            }
        }
        let above = self.rails_above(pos);
        shape.map_or(current, |s| s.sloped(above))
    }

    /// `RailState.place`: the rail `state` at `pos` takes its shape, `first`
    /// when it is new there, and the rails it joins bend toward it. Its new
    /// state, `None` where the rules read past the border.
    fn place_rail(&mut self, pos: [i32; 3], state: u16, first: bool) -> Option<u16> {
        let (new, here) = self.decide(|e| {
            let signal = e.has_neighbor_signal(pos);
            let shape = e.placed_shape(pos, state, signal);
            (e.shaped(state, shape), e.world.get(pos))
        })?;
        if first || here != new {
            self.set_block(pos, new, ALL, UPDATE_LIMIT);
            for join in self.rail_shape(new).joins(pos) {
                self.bend(join, pos);
            }
        }
        Some(new)
    }

    /// A rail near `join` with an end free turns to the rail at `pos`
    /// (`connectTo`).
    fn bend(&mut self, join: [i32; 3], pos: [i32; 3]) {
        let bent = self.decide(|e| {
            let mut rail = e.rail_near(join)?;
            e.firm(&mut rail);
            if !rail.can_join(pos) {
                return None;
            }
            rail.joins.push(pos);
            let [n, s, w, east] = [NORTH, SOUTH, WEST, EAST].map(|d| rail.joins(at(rail.pos, d)));
            let mut shape = Shape::NorthSouth;
            if w || east {
                shape = Shape::EastWest;
            }
            if !rail.straight {
                shape = match (n, s, w, east) {
                    (false, true, false, true) => Shape::SouthEast,
                    (false, true, true, false) => Shape::SouthWest,
                    (true, false, true, false) => Shape::NorthWest,
                    (true, false, false, true) => Shape::NorthEast,
                    _ => shape,
                };
            }
            // Without any end left it lies north to south, and never climbs.
            if n || s || w || east {
                let above = e.rails_above(rail.pos);
                shape = shape.sloped(above);
            }
            Some((rail.pos, e.shaped(rail.state, shape)))
        });
        if let Some(Some((at, state))) = bent {
            self.set_block(at, state, ALL, UPDATE_LIMIT);
        }
    }

    /// `onPlace` of a rail new at `pos`, `moved` there by a piston or not.
    pub(super) fn rail_placed(&mut self, pos: [i32; 3], state: u16, moved: bool) {
        let Some(new) = self.place_rail(pos, state, true) else {
            return;
        };
        if self.rail_kind(new) != Some(Kind::Rail) {
            let block = self.rules.table.block_of(new);
            self.add(Update::Full {
                pos,
                state: new,
                block,
                moved,
            });
        }
        if self.rail_kind(new) == Some(Kind::DetectorRail) {
            self.detector_check(pos, new);
        }
    }

    /// `canSupportRigidBlock`: whether the block at `floor` carries a rail.
    fn carries(&mut self, floor: [i32; 3], rail: u16) -> bool {
        let rules = self.rules;
        rules.rail_survives(&mut self.world, rail, at(floor, UP))
    }

    /// `neighborChanged` of the rail `state` at `pos`, told by `source`.
    pub(super) fn rail_neighbor_changed(
        &mut self,
        pos: [i32; 3],
        state: u16,
        source: u16,
        moved: bool,
    ) {
        let table = self.rules.table.clone();
        let block = table.block_of(state);
        if table.block_of(self.world.get(pos)) != block {
            return;
        }
        let climbs = self.rail_shape(state).climbs();
        let Some(stays) = self.decide(|e| {
            e.carries(at(pos, DOWN), state) && climbs.is_none_or(|d| e.carries(at(pos, d), state))
        }) else {
            return;
        };
        if !stays {
            self.report.destroyed.push(Destroyed {
                pos,
                state,
                drops: true,
                effects: false,
            });
            let remains = table.remains[state as usize];
            let flags = if moved { ALL | MOVED } else { ALL };
            self.set_block(pos, remains, flags, UPDATE_LIMIT);
            return;
        }
        match self.rail_kind(state) {
            // `RailBlock.updateState`: a junction of three turns with power.
            Some(Kind::Rail) if table.flag2(table.default_state_of(source), SIGNAL_SOURCE) => {
                if self.decide(|e| e.rails_beside(pos)) == Some(3) {
                    self.place_rail(pos, state, false);
                }
            }
            Some(Kind::PoweredRail) => self.power_rail(pos, state),
            _ => {}
        }
    }

    /// `PoweredRailBlock.updateState`.
    fn power_rail(&mut self, pos: [i32; 3], state: u16) {
        let table = self.rules.table.clone();
        let block = table.block_of(state);
        let Some(powered) = self.decide(|e| {
            e.has_neighbor_signal(pos)
                || e.powered_along(pos, state, true, 0)
                || e.powered_along(pos, state, false, 0)
        }) else {
            return;
        };
        if powered == (table.value(state, "powered") == Some("true")) {
            return;
        }
        let value = if powered { "true" } else { "false" };
        let new = table.with(state, "powered", value).unwrap_or(state);
        self.set_block(pos, new, ALL, UPDATE_LIMIT);
        self.update_neighbors_at(at(pos, DOWN), block, None);
        if self.rail_shape(state).climbs().is_some() {
            self.update_neighbors_at(at(pos, UP), block, None);
        }
    }

    /// `findPoweredRailSignal`: whether a rail of its kind `forward` (south or
    /// west) or backward along it has power, at most eight on.
    fn powered_along(&mut self, pos: [i32; 3], state: u16, forward: bool, depth: usize) -> bool {
        if depth >= REACH {
            return false;
        }
        let shape = self.rail_shape(state);
        let along_x = shape.east_west();
        let d = match (along_x, forward) {
            (true, true) => WEST,
            (true, false) => EAST,
            (false, true) => SOUTH,
            (false, false) => NORTH,
        };
        let climbs = shape.climbs() == Some(d);
        let next = if climbs {
            at(at(pos, d), UP)
        } else {
            at(pos, d)
        };
        let block = self.rules.table.block_of(state);
        self.passes_power(next, block, along_x, forward, depth)
            || !climbs && self.passes_power(at(next, DOWN), block, along_x, forward, depth)
    }

    /// `isSameRailWithPower`.
    fn passes_power(
        &mut self,
        pos: [i32; 3],
        block: u16,
        along_x: bool,
        forward: bool,
        depth: usize,
    ) -> bool {
        let state = self.world.get(pos);
        if self.rules.table.block_of(state) != block {
            return false;
        }
        let shape = self.rail_shape(state);
        if along_x && shape.north_south() || !along_x && shape.east_west() {
            return false;
        }
        self.rules.table.value(state, "powered") == Some("true")
            && (self.has_neighbor_signal(pos) || self.powered_along(pos, state, forward, depth + 1))
    }

    /// `affectNeighborsAfterRemoval` of the rail `state` that left `pos`, or
    /// changed there.
    pub(super) fn rail_removed(&mut self, pos: [i32; 3], state: u16) {
        let block = self.rules.table.block_of(state);
        if self.rail_shape(state).climbs().is_some() {
            self.update_neighbors_at(at(pos, UP), block, None);
        }
        if self.rail_kind(state) != Some(Kind::Rail) {
            self.update_neighbors_at(pos, block, None);
            self.update_neighbors_at(at(pos, DOWN), block, None);
        }
    }

    /// The minecarts on the detector rail at `pos` (`getSearchBB`).
    fn carts_on(&self, pos: [i32; 3]) -> impl Iterator<Item = (Option<i32>, bool)> + '_ {
        let p = pos.map(f64::from);
        let area = [
            p[0] + 0.2,
            p[1],
            p[2] + 0.2,
            p[0] + 1.0 - 0.2,
            p[1] + 1.0 - 0.2,
            p[2] + 1.0 - 0.2,
        ];
        self.redstone
            .entities
            .iter()
            .filter(move |e| e.intersects(&area))
            .filter_map(|e| match e.kind {
                EntityKind::Cart { signal, command } => Some((signal, command)),
                _ => None,
            })
    }

    /// `DetectorRailBlock.checkPressed`.
    pub(super) fn detector_check(&mut self, pos: [i32; 3], state: u16) {
        let table = self.rules.table.clone();
        let block = table.block_of(state);
        if self.decide(|e| e.carries(at(pos, DOWN), state)) != Some(true)
            || table.block_of(self.world.get(pos)) != block
        {
            return;
        }
        let was = table.value(state, "powered") == Some("true");
        let pressed = self.carts_on(pos).next().is_some();
        if pressed != was {
            let value = if pressed { "true" } else { "false" };
            let new = table.with(state, "powered", value).unwrap_or(state);
            self.set_block(pos, new, ALL, UPDATE_LIMIT);
            for join in self.rail_shape(new).joins(pos) {
                if !self.world.owns(join) {
                    self.report.stopped += 1;
                    continue;
                }
                let state = self.world.get(join);
                self.add(Update::Full {
                    pos: join,
                    state,
                    block: table.block_of(state),
                    moved: false,
                });
            }
            self.update_neighbors_at(pos, block, None);
            self.update_neighbors_at(at(pos, DOWN), block, None);
        }
        if pressed {
            self.world.schedule_block_tick(pos, block, PRESSED);
        }
        self.update_neighbour_for_output_signal(pos, block);
    }

    /// `DetectorRailBlock.getAnalogOutputSignal`: a command minecart's last
    /// result, else a container's fullness; the owner's where the run was
    /// given no minecarts.
    pub(super) fn detector_output(&mut self, pos: [i32; 3], state: u16) -> i32 {
        if self.rules.table.value(state, "powered") != Some("true") {
            return 0;
        }
        let carts: Vec<_> = self.carts_on(pos).collect();
        if carts.is_empty() {
            return self.world.container_signal(pos);
        }
        let command = carts.iter().find(|c| c.1).and_then(|c| c.0);
        command
            .or_else(|| carts.iter().find_map(|c| c.0))
            .unwrap_or(0)
    }
}
