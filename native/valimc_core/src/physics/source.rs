//! Where the kernel reads block states: published chunk snapshots (a region's
//! durable blocks, VMC-077p), which players and region owners alike read,
//! borrowed for the query, or supplied states (oracles). A cell that cannot be
//! read fails the query (`Unreadable`): movement into chunks that are not
//! loaded or not generated fails closed, except a spectator's
//! (`AirWhereUnreadable`).

use super::cells::CellMap;
use super::facts::{EMPTY, Facts};
use super::table::{LARGE, MOVING_PISTON};
use crate::column::{MIN_Y, SECTIONS};
use crate::piston::Moving;
use crate::section::Storage;
use crate::snapshot::ChunkSnapshot;
use std::cell::Cell;
use std::collections::HashMap;
use std::ops::{Deref, RangeInclusive};

/// The position a query could not read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Unreadable(pub [i32; 3]);

pub trait BlockSource {
    /// The state at a position, or `None` where it cannot be read.
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16>;

    /// Whether the section holding a position may hold a large collision
    /// shape or a moving piston (true when unknown), so a scan may skip halo
    /// cells elsewhere (Moonrise's per-section special collider counts).
    /// The answer is the same for every position of a 16-block section
    /// (scans ask once per section).
    fn special_near(&self, _x: i32, _y: i32, _z: i32) -> bool {
        true
    }

    /// The same for a fluid (true when unknown).
    fn fluid_near(&self, _x: i32, _y: i32, _z: i32) -> bool {
        true
    }

    /// The moving block at a position holding a moving piston (VMC-048b),
    /// `None` where it has no block entity.
    fn moving(&self, _x: i32, _y: i32, _z: i32) -> Option<Moving> {
        None
    }
}

/// What a section may hold.
#[derive(Clone, Copy)]
struct Holds {
    /// A large collision shape or a moving piston.
    special: bool,
    fluid: bool,
}

impl Holds {
    const ALL: Holds = Holds {
        special: true,
        fluid: true,
    };

    fn of(storage: &Storage, facts: &Facts) -> Holds {
        let states = match storage {
            Storage::Single(s) => std::slice::from_ref(s),
            Storage::Indexed { palette, .. } => palette,
            Storage::Dense(_) => return Holds::ALL,
        };
        let special = |&s: &u16| facts.shapes.special(s) & (LARGE | MOVING_PISTON) != 0;
        Holds {
            special: states.iter().any(special),
            fluid: states.iter().any(|&s| facts.fluid(s).kind != EMPTY),
        }
    }
}

/// Published snapshots of the chunks a query may read.
/// `S` holds a snapshot: borrowed for one query, or shared by a kernel
/// resource for a whole tick (VMC-043e).
pub struct Rows<S> {
    /// Per chunk its snapshot and what its sections may hold.
    chunks: Vec<(S, [Holds; SECTIONS])>,
    /// Each chunk's place in `chunks`.
    index: CellMap<(i32, i32), u32>,
    /// The chunk read last and its place: most reads are of the chunk the
    /// read before was.
    last: Cell<((i32, i32), u32)>,
    /// The state outside the stored height.
    outside: u16,
}

const NONE: u32 = u32::MAX;

impl<S: Deref<Target = ChunkSnapshot>> Rows<S> {
    pub fn new(outside: u16) -> Rows<S> {
        Rows {
            chunks: Vec::new(),
            index: CellMap::default(),
            last: Cell::new(((0, 0), NONE)),
            outside,
        }
    }

    /// Add a chunk's snapshot (replacing one of the same chunk); of
    /// the sections `near` (those the query reaches) it is known what they
    /// hold, the others count as if they held anything.
    pub fn insert(&mut self, snapshot: S, near: RangeInclusive<usize>, facts: &Facts) {
        let holds = std::array::from_fn(|s| match near.contains(&s) {
            true => Holds::of(&snapshot.sections[s], facts),
            false => Holds::ALL,
        });
        let chunk = snapshot.chunk;
        match self.index.get(&chunk) {
            Some(&i) => self.chunks[i as usize] = (snapshot, holds),
            None => {
                self.index.insert(chunk, self.chunks.len() as u32);
                self.chunks.push((snapshot, holds));
            }
        }
    }

    /// A chunk's snapshot and what its sections hold.
    #[inline]
    fn chunk(&self, chunk: (i32, i32)) -> Option<&(S, [Holds; SECTIONS])> {
        let (last, i) = self.last.get();
        let i = if last == chunk && i != NONE {
            i
        } else {
            let i = *self.index.get(&chunk)?;
            self.last.set((chunk, i));
            i
        };
        self.chunks.get(i as usize)
    }

    pub fn contains(&self, chunk: (i32, i32)) -> bool {
        self.index.contains_key(&chunk)
    }

    /// The snapshot of a chunk (its column and biomes, VMC-081d's rain).
    pub fn snapshot(&self, chunk: (i32, i32)) -> Option<&S> {
        self.chunk(chunk).map(|(s, _)| s)
    }

    /// Drops a chunk's snapshot.
    pub fn remove(&mut self, chunk: (i32, i32)) {
        let Some(i) = self.index.remove(&chunk) else {
            return;
        };
        self.chunks.swap_remove(i as usize);
        if let Some((moved, _)) = self.chunks.get(i as usize) {
            self.index.insert(moved.chunk, i);
        }
        self.last.set(((0, 0), NONE));
    }

    /// The chunks it holds.
    pub fn chunks(&self) -> impl Iterator<Item = (i32, i32)> + '_ {
        self.index.keys().copied()
    }
}

impl<S: Clone> Clone for Rows<S> {
    fn clone(&self) -> Rows<S> {
        Rows {
            chunks: self.chunks.clone(),
            index: self.index.clone(),
            last: Cell::new(self.last.get()),
            outside: self.outside,
        }
    }
}

fn local(y: i32) -> Option<usize> {
    let local = y - MIN_Y;
    (0..(SECTIONS * 16) as i32)
        .contains(&local)
        .then_some(local as usize)
}

impl<S: Deref<Target = ChunkSnapshot>> BlockSource for Rows<S> {
    #[inline]
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16> {
        let (snapshot, _) = self.chunk((x >> 4, z >> 4))?;
        Some(snapshot.get(x, y, z).unwrap_or(self.outside))
    }

    fn special_near(&self, x: i32, y: i32, z: i32) -> bool {
        match (self.chunk((x >> 4, z >> 4)), local(y)) {
            (Some((_, holds)), Some(local)) => holds[local >> 4].special,
            (Some(_), None) => false,
            // Unreadable: the scan reads it and fails.
            (None, _) => true,
        }
    }

    fn fluid_near(&self, x: i32, y: i32, z: i32) -> bool {
        match (self.chunk((x >> 4, z >> 4)), local(y)) {
            (Some((_, holds)), Some(local)) => holds[local >> 4].fluid,
            _ => true,
        }
    }

    fn moving(&self, x: i32, y: i32, z: i32) -> Option<Moving> {
        self.chunk((x >> 4, z >> 4))?.0.moving(x, y, z)
    }
}

/// Air's block state (vanilla's first).
pub const AIR: u16 = 0;

/// A source whose unreadable cells read as air: a spectator's (VMC-077v).
/// Vanilla's spectator has no physics, its collisions skip chunks that are
/// not loaded and its fluid contact skips them too, so a spectator flies
/// into chunks generation has not reached.
pub struct AirWhereUnreadable<'a>(pub &'a dyn BlockSource);

impl BlockSource for AirWhereUnreadable<'_> {
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16> {
        Some(self.0.state(x, y, z).unwrap_or(AIR))
    }

    fn special_near(&self, x: i32, y: i32, z: i32) -> bool {
        self.0.special_near(x, y, z)
    }

    fn fluid_near(&self, x: i32, y: i32, z: i32) -> bool {
        self.0.fluid_near(x, y, z)
    }

    fn moving(&self, x: i32, y: i32, z: i32) -> Option<Moving> {
        self.0.moving(x, y, z)
    }
}

/// Some cells changed over a source (the doors mobs set during a tick,
/// VMC-044e3), the rest as the source reads them.
pub struct Overlay<'a> {
    pub base: &'a dyn BlockSource,
    pub cells: &'a HashMap<[i32; 3], u16>,
}

impl BlockSource for Overlay<'_> {
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16> {
        match self.cells.get(&[x, y, z]) {
            Some(&s) => Some(s),
            None => self.base.state(x, y, z),
        }
    }

    fn special_near(&self, x: i32, y: i32, z: i32) -> bool {
        self.base.special_near(x, y, z)
    }

    fn moving(&self, x: i32, y: i32, z: i32) -> Option<Moving> {
        self.base.moving(x, y, z)
    }
}

/// Supplied states only (oracles and tests): other positions cannot be read.
#[derive(Clone)]
pub struct States(pub HashMap<[i32; 3], u16>);

impl BlockSource for States {
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16> {
        self.0.get(&[x, y, z]).copied()
    }
}

/// Supplied states in one box, kept by the oracle checks between a scene's
/// ticks: cells outside the box, or not supplied, cannot be read.
pub struct Scene {
    min: [i32; 3],
    size: [i32; 3],
    /// By x, then y, then z; `UNREAD` where no state was supplied.
    states: Vec<u16>,
}

const UNREAD: u16 = u16::MAX;

impl Scene {
    /// The scene of `cells`, or `None` where they are none, hold no block
    /// state or span more than `limit` cells.
    pub fn new(cells: &[([i32; 3], u16)], limit: usize) -> Option<Scene> {
        let first = cells.first()?.0;
        let (mut min, mut max) = (first, first);
        for (p, _) in cells {
            for i in 0..3 {
                min[i] = min[i].min(p[i]);
                max[i] = max[i].max(p[i]);
            }
        }
        let mut size = [0; 3];
        let mut count = 1usize;
        for i in 0..3 {
            size[i] = max[i].checked_sub(min[i])?.checked_add(1)?;
            count = count
                .checked_mul(size[i] as usize)
                .filter(|&n| n <= limit)?;
        }
        let mut scene = Scene {
            min,
            size,
            states: vec![UNREAD; count],
        };
        for &(p, state) in cells {
            let i = scene.index(p).filter(|_| state != UNREAD)?;
            scene.states[i] = state;
        }
        Some(scene)
    }

    fn index(&self, p: [i32; 3]) -> Option<usize> {
        let at: [i32; 3] = std::array::from_fn(|i| p[i].wrapping_sub(self.min[i]));
        (0..3).all(|i| (0..self.size[i]).contains(&at[i])).then(|| {
            let [x, y, z] = at.map(|v| v as usize);
            (x * self.size[1] as usize + y) * self.size[2] as usize + z
        })
    }

    /// A chunk's cells whose state is in the set `wanted`
    /// (`column::state_set`), by x, y and z.
    pub fn find(&self, chunk: (i32, i32), wanted: &[bool]) -> Vec<(i32, i32, i32, u16)> {
        let within = |axis: usize, chunk: i32| {
            let end = self.min[axis] + self.size[axis];
            self.min[axis].max(chunk << 4)..end.min((chunk << 4) + 16)
        };
        let mut found = Vec::new();
        for x in within(0, chunk.0) {
            for y in self.min[1]..self.min[1] + self.size[1] {
                for z in within(2, chunk.1) {
                    if let Some(s) = self
                        .state(x, y, z)
                        .filter(|&s| wanted.get(s as usize) == Some(&true))
                    {
                        found.push((x, y, z, s));
                    }
                }
            }
        }
        found
    }
}

impl BlockSource for Scene {
    #[inline]
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16> {
        let state = self.states[self.index([x, y, z])?];
        (state != UNREAD).then_some(state)
    }
}

/// Supplied states with moving blocks (oracles and tests).
pub struct MovingStates<'a> {
    pub states: &'a dyn BlockSource,
    pub moving: HashMap<[i32; 3], Moving>,
}

impl BlockSource for MovingStates<'_> {
    fn state(&self, x: i32, y: i32, z: i32) -> Option<u16> {
        self.states.state(x, y, z)
    }

    fn special_near(&self, x: i32, y: i32, z: i32) -> bool {
        self.states.special_near(x, y, z)
    }

    fn moving(&self, x: i32, y: i32, z: i32) -> Option<Moving> {
        self.moving.get(&[x, y, z]).copied()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_scene_reads_and_finds_as_its_cells_do() {
        let cells = [([-17, 60, 3], 5), ([-15, 61, 3], 7), ([2, 60, 18], 7)];
        let supplied = States(HashMap::from(cells));
        let scene = Scene::new(&cells, 10_000).unwrap();
        for x in -19..5 {
            for y in 58..64 {
                for z in 1..21 {
                    assert_eq!(scene.state(x, y, z), supplied.state(x, y, z));
                }
            }
        }
        assert_eq!(scene.state(i32::MIN, 60, i32::MAX), None);
        let (both, seven) = ([5, 7].as_slice(), [7].as_slice());
        let find = |chunk, states| scene.find(chunk, &crate::column::state_set(states));
        assert_eq!(find((-1, 0), both), vec![(-15, 61, 3, 7)]);
        assert_eq!(find((-2, 0), both), vec![(-17, 60, 3, 5)]);
        assert_eq!(find((0, 1), seven), vec![(2, 60, 18, 7)]);
        assert_eq!(find((9, 9), seven), vec![]);
        assert!(Scene::new(&cells, 100).is_none() && Scene::new(&[], 100).is_none());
    }

    #[test]
    fn an_overlay_reads_its_cells_over_the_source() {
        let base = States(HashMap::from([([0, 64, 0], 7), ([1, 64, 0], 9)]));
        let cells = HashMap::from([([0, 64, 0], 8), ([2, 64, 0], 3)]);
        let overlay = Overlay {
            base: &base,
            cells: &cells,
        };
        assert_eq!(overlay.state(0, 64, 0), Some(8));
        assert_eq!(overlay.state(1, 64, 0), Some(9));
        assert_eq!(overlay.state(2, 64, 0), Some(3));
        assert_eq!(overlay.state(3, 64, 0), None);
        assert!(overlay.special_near(0, 64, 0));
        assert_eq!(overlay.moving(0, 64, 0), None);
    }
}
