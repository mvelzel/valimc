//! Leaf distances of a finished chunk (VMC-096). `TreeFeature.updateLeaves` puts a
//! leaf that two others reach into two of its sets and writes the farther
//! distance last, so most trees are generated with some leaves one too far
//! from their log. In vanilla each such leaf corrects itself in the first
//! ticks of its chunk, and wakes its neighbours: in a forest hundreds of block
//! changes a chunk, for a number no client shows. A chunk's own leaves are
//! corrected here instead, where it is finished; what crosses a chunk's border
//! still corrects itself as it ticks. The generated chunk itself stays as
//! vanilla's.

use super::blocks::BlockTable;
use super::region::ProtoChunk;

const NONE: u8 = u8::MAX;
/// The distance of a leaf that no log holds.
const FAR: u8 = 7;

/// `LeavesBlock.getOptionalDistanceAt` per state.
#[derive(Debug, Default)]
pub struct LeafFacts {
    /// 0 beside which a leaf holds (logs), a leaf's distance, else `NONE`.
    distances: Vec<u8>,
    /// How far apart two states are whose distance differs by one.
    step: u16,
}

impl LeafFacts {
    pub fn parse(table: &BlockTable) -> Result<LeafFacts, String> {
        let anchors = table.tag("minecraft:prevents_nearby_leaf_decay")?;
        let mut facts = LeafFacts {
            distances: vec![NONE; table.block_of.len()],
            step: 0,
        };
        for (block, properties) in table.properties.iter().enumerate() {
            let states = table.states_of(block as u16);
            if anchors.contains(block as u16) {
                facts.distances[states.start as usize..states.end as usize].fill(0);
                continue;
            }
            let Some(own) = properties
                .iter()
                .position(|p| p.name == "distance" && p.values.len() == 7 && p.values[0] == "1")
            else {
                continue;
            };
            let step: usize = properties[own + 1..]
                .iter()
                .map(|p| p.values.len())
                .product();
            if facts.step != 0 && facts.step != step as u16 {
                return Err("leaves differ in how their states run".into());
            }
            facts.step = step as u16;
            for state in states.clone() {
                let index = (state - states.start) as usize / step % 7;
                facts.distances[state as usize] = index as u8 + 1;
            }
        }
        Ok(facts)
    }

    /// A state's distance to a log: 0 for one, or a leaf's.
    pub fn distance(&self, state: u16) -> Option<i32> {
        match self.distances[state as usize] {
            NONE => None,
            distance => Some(distance as i32),
        }
    }
}

/// The chunk's blocks with every leaf no farther from a log than one more than
/// its nearest neighbour within the chunk; `None` when no leaf changes.
pub fn settled(chunk: &ProtoChunk, table: &BlockTable) -> Option<Vec<u16>> {
    let facts = &table.leaves;
    let rows = chunk.height as usize;
    let at = |state: u16| facts.distances[state as usize];
    // The leaves by their distance (Y fastest, then X, then Z).
    let mut by_distance: [Vec<u32>; FAR as usize + 1] = Default::default();
    for (i, &state) in chunk.blocks.iter().enumerate() {
        let distance = at(state);
        if (1..=FAR).contains(&distance) {
            by_distance[distance as usize].push(i as u32);
        }
    }
    if by_distance.iter().all(Vec::is_empty) {
        return None;
    }
    let around = |i: usize| {
        let (y, x, z) = (i % rows, i / rows % 16, i / rows / 16);
        [
            (y > 0).then(|| i - 1),
            (y + 1 < rows).then(|| i + 1),
            (x > 0).then(|| i - rows),
            (x < 15).then(|| i + rows),
            (z > 0).then(|| i - 16 * rows),
            (z < 15).then(|| i + 16 * rows),
        ]
    };
    let mut blocks = chunk.blocks.clone();
    let mut changed = false;
    let mut set = |blocks: &mut Vec<u16>, i: usize, distance: u8| {
        blocks[i] -= (at(blocks[i]) - distance) as u16 * facts.step;
        changed = true;
    };
    // Beside a log first, then outward, each from the leaves one nearer.
    for from in 2..=FAR as usize {
        for &i in &by_distance[from].clone() {
            let held = around(i as usize)
                .into_iter()
                .flatten()
                .any(|n| at(blocks[n]) == 0);
            if held {
                set(&mut blocks, i as usize, 1);
                by_distance[1].push(i);
            }
        }
    }
    for distance in 1..FAR - 1 {
        let mut k = 0;
        while k < by_distance[distance as usize].len() {
            let i = by_distance[distance as usize][k] as usize;
            k += 1;
            if at(blocks[i]) != distance {
                continue;
            }
            for n in around(i).into_iter().flatten() {
                let far = at(blocks[n]);
                if far != NONE && far > distance + 1 {
                    set(&mut blocks, n, distance + 1);
                    by_distance[distance as usize + 1].push(n as u32);
                }
            }
        }
    }
    changed.then_some(blocks)
}

#[cfg(test)]
mod tests {
    use super::super::blocks::{BlockSet, Property};
    use super::*;
    use std::sync::Arc;

    /// Air (0), a log (1) and a leaf's fourteen states (2..16): a distance and
    /// whether it persists.
    fn table() -> BlockTable {
        let property = |name: &str, values: &[&str]| Property {
            name: name.into(),
            values: values.iter().map(|v| v.to_string()).collect(),
        };
        let mut block_of = vec![0, 1];
        block_of.extend([2; 14]);
        let mut table = BlockTable::default();
        table.first = vec![0, 1, 2];
        table.properties = vec![
            vec![],
            vec![],
            vec![
                property("distance", &["1", "2", "3", "4", "5", "6", "7"]),
                property("persistent", &["true", "false"]),
            ],
        ];
        table.flags = vec![0; 16];
        table.heightmaps = vec![0; 16];
        table.block_of = block_of;
        table.set_tag(
            "minecraft:prevents_nearby_leaf_decay",
            BlockSet::from_blocks([1]),
        );
        table.leaves = LeafFacts::parse(&table).unwrap();
        table
    }

    fn leaf(distance: u16) -> u16 {
        2 + (distance - 1) * 2 + 1
    }

    #[test]
    fn a_chunk_s_leaves_count_from_their_log() {
        let table = table();
        assert_eq!(table.leaves.distance(1), Some(0));
        assert_eq!(table.leaves.distance(leaf(4)), Some(4));
        assert_eq!(table.leaves.distance(0), None);

        let index = |x: usize, y: usize, z: usize| y + (x + z * 16) * 16;
        let mut blocks = vec![0; 16 * 256];
        blocks[index(4, 5, 4)] = 1;
        // A row from the log, each one too far; one that comes back above it
        // and is nearer than it says; one at the border held from beyond.
        for x in 5..11 {
            blocks[index(x, 5, 4)] = leaf((x - 3) as u16);
        }
        blocks[index(6, 6, 4)] = leaf(7);
        blocks[index(0, 5, 9)] = leaf(1);
        blocks[index(1, 5, 9)] = leaf(4);
        blocks[index(15, 5, 9)] = leaf(7);
        let chunk =
            |blocks: Vec<u16>| ProtoChunk::new(0, 0, (0, 16), blocks, Arc::new(Vec::new()), &table);
        let done = settled(&chunk(blocks), &table).expect("leaves change");
        for x in 5..11 {
            assert_eq!(done[index(x, 5, 4)], leaf((x - 4) as u16), "x {x}");
        }
        assert_eq!(done[index(6, 6, 4)], leaf(3));
        assert_eq!(done[index(0, 5, 9)], leaf(1));
        assert_eq!(done[index(1, 5, 9)], leaf(2));
        assert_eq!(done[index(15, 5, 9)], leaf(7));
        assert_eq!(settled(&chunk(done), &table), None);
        assert_eq!(settled(&chunk(vec![0; 16 * 256]), &table), None);
    }
}
