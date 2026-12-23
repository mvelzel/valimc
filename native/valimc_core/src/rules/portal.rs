//! Nether portals: the frames a fire lights and the portals that go out when
//! their shape breaks (VMC-031c, `PortalShape`). A frame is an opening 2
//! to 21 wide and 3 to 21 high along the X or the Z axis, framed by
//! `#nether_portal_frame` blocks (corners are not needed) and holding nothing
//! but air, fire or portal blocks.

use super::at;
use super::updater::{Engine, World, CLIENTS, KNOWN_SHAPE, UPDATE_LIMIT};
use crate::column::MIN_Y;
use crate::worldgen::blocks::{BlockSet, BlockTable};

const MAX: i32 = 21;

#[derive(Debug)]
pub struct Portals {
    frame: BlockSet,
    fire: BlockSet,
    portal: u16,
    /// The portal block along the X and the Z axis.
    states: [u16; 2],
}

/// An opening: its lowest cell farthest from `right`, `right` as a `STEP`
/// index, its size and the portal blocks already in it.
struct Shape {
    bottom_left: [i32; 3],
    right: usize,
    width: i32,
    height: i32,
    portal_blocks: i32,
}

impl Portals {
    pub fn new(table: &BlockTable) -> Result<Portals, String> {
        let state = table.default_state("nether_portal")?;
        let along = |axis| table.with(state, "axis", axis).ok_or("nether_portal axis");
        Ok(Portals {
            frame: table.tag("minecraft:nether_portal_frame")?.clone(),
            fire: table.tag("minecraft:fire")?.clone(),
            portal: table.block("nether_portal")?,
            states: [along("x")?, along("z")?],
        })
    }
}

impl Portals {
    pub(super) fn block(&self) -> u16 {
        self.portal
    }
}

fn step(pos: [i32; 3], d: usize, n: i32) -> [i32; 3] {
    let s = super::STEP[d];
    [pos[0] + s[0] * n, pos[1] + s[1] * n, pos[2] + s[2] * n]
}

impl<W: World> Engine<'_, W> {
    fn portal_frame(&mut self, pos: [i32; 3]) -> bool {
        let state = self.world.get(pos);
        self.rules.table.in_tag(state, &self.rules.portals.frame)
    }

    fn portal_empty(&mut self, state: u16) -> bool {
        let (table, portals) = (&self.rules.table, &self.rules.portals);
        table.is_air(state)
            || table.in_tag(state, &portals.fire)
            || table.block_of(state) == portals.portal
    }

    /// `PortalShape.findEmptyPortalShape` at `pos`, the X axis first, and
    /// its `createPortalBlocks`; whether it opened one. A frame the owner
    /// does not hold whole is none.
    pub(super) fn open_portal(&mut self, pos: [i32; 3]) -> bool {
        if !self.level.portals {
            return false;
        }
        for (axis, right) in [(0, 4), (1, 3)] {
            let mark = self.world.begin();
            let shape = self.portal_shape(pos, right);
            if self.world.crossed(mark) {
                self.report.stopped += 1;
                continue;
            }
            if let Some(shape) = shape.filter(|s| s.portal_blocks == 0) {
                self.create_portal(&shape, self.rules.portals.states[axis]);
                return true;
            }
        }
        false
    }

    /// `NetherPortalBlock.updateShape`: whether the portal block `state` at
    /// `pos` goes out as its neighbour in `direction` becomes `neighbor`. A
    /// shape the owner does not hold whole stands.
    pub(super) fn portal_breaks(
        &mut self,
        pos: [i32; 3],
        state: u16,
        direction: usize,
        neighbor: u16,
    ) -> bool {
        let (table, portals) = (&self.rules.table, &self.rules.portals);
        let along_z = state == portals.states[1];
        let across = if along_z { [4, 5] } else { [2, 3] };
        if across.contains(&direction) || table.block_of(neighbor) == portals.portal {
            return false;
        }
        let mark = self.world.begin();
        let shape = self.portal_shape(pos, if along_z { 3 } else { 4 });
        if self.world.crossed(mark) {
            self.report.stopped += 1;
            return false;
        }
        !shape.is_some_and(|s| s.portal_blocks == s.width * s.height)
    }

    /// `BaseFireBlock.isPortal`: a frame block beside `pos` and an empty
    /// portal shape around it.
    pub(super) fn portal_at(&mut self, pos: [i32; 3]) -> bool {
        self.level.portals
            && (0..6).any(|d| self.portal_frame(at(pos, d)))
            && [4, 3].iter().any(|&right| {
                self.portal_shape(pos, right)
                    .is_some_and(|s| s.portal_blocks == 0)
            })
    }

    /// `createPortalBlocks`: x fastest, then y, then z.
    fn create_portal(&mut self, shape: &Shape, state: u16) {
        let end = step(shape.bottom_left, shape.right, shape.width - 1);
        let (x, z) = (shape.bottom_left[0], shape.bottom_left[2]);
        for z in z.min(end[2])..=z.max(end[2]) {
            for y in 0..shape.height {
                for x in x.min(end[0])..=x.max(end[0]) {
                    let pos = [x, shape.bottom_left[1] + y, z];
                    self.set_block(pos, state, CLIENTS | KNOWN_SHAPE, UPDATE_LIMIT);
                }
            }
        }
    }

    /// `PortalShape.findAnyShape`, only a valid one.
    fn portal_shape(&mut self, mut pos: [i32; 3], right: usize) -> Option<Shape> {
        let floor = MIN_Y.max(pos[1] - MAX);
        while pos[1] > floor {
            let below = self.world.get(at(pos, 0));
            if !self.portal_empty(below) {
                break;
            }
            pos = at(pos, 0);
        }
        let edge = self.portal_edge(pos, right ^ 1) - 1;
        if edge < 0 {
            return None;
        }
        let bottom_left = step(pos, right ^ 1, edge);
        let width = self.portal_edge(bottom_left, right);
        if width < 2 {
            return None;
        }
        let mut portal_blocks = 0;
        let height = self.portal_top(bottom_left, right, width, &mut portal_blocks);
        if height < 3
            || !(0..width).all(|i| self.portal_frame(step(step(bottom_left, 1, height), right, i)))
        {
            return None;
        }
        Some(Shape {
            bottom_left,
            right,
            width,
            height,
            portal_blocks,
        })
    }

    /// `getDistanceUntilEdgeAboveFrame`: empty cells over frame blocks, up to
    /// a frame block; 0 when something else ends them.
    fn portal_edge(&mut self, pos: [i32; 3], direction: usize) -> i32 {
        for width in 0..=MAX {
            let cell = step(pos, direction, width);
            let state = self.world.get(cell);
            if !self.portal_empty(state) {
                return if self.portal_frame(cell) { width } else { 0 };
            }
            if !self.portal_frame(at(cell, 0)) {
                return 0;
            }
        }
        0
    }

    /// `getDistanceUntilTop`.
    fn portal_top(
        &mut self,
        bottom_left: [i32; 3],
        right: usize,
        width: i32,
        portal_blocks: &mut i32,
    ) -> i32 {
        for height in 0..MAX {
            let row = step(bottom_left, 1, height);
            if !self.portal_frame(step(row, right, -1))
                || !self.portal_frame(step(row, right, width))
            {
                return height;
            }
            for i in 0..width {
                let state = self.world.get(step(row, right, i));
                if !self.portal_empty(state) {
                    return height;
                }
                if self.rules.table.block_of(state) == self.rules.portals.portal {
                    *portal_blocks += 1;
                }
            }
        }
        MAX
    }
}
