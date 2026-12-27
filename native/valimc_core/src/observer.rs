//! What a connection does each tick with what sections publish of their
//! entities (VMC-100): in a crowd every player sees every other, so each does
//! it for hundreds of them.
//!
//! [`forward`] picks the packets of the entities it tracks out of a section's
//! frames and frames them for its socket; [`seen`] picks the entities its
//! player sees out of a chunk's sights. Both formats are Elixir's
//! (`Valimc.Entity.Tracking`, `Valimc.Entity.Publication`).

use crate::wire::varint;
use std::borrow::Cow;

/// One packet of a frame: `<<entity::32, packet::16, size::32, payload>>`.
struct Entry<'a> {
    entity: i32,
    packet: u16,
    payload: &'a [u8],
}

fn entry(bytes: &[u8]) -> Option<(Entry<'_>, &[u8])> {
    let (entity, rest) = bytes.split_first_chunk::<4>()?;
    let (packet, rest) = rest.split_first_chunk::<2>()?;
    let (size, rest) = rest.split_first_chunk::<4>()?;
    let (payload, rest) = rest.split_at_checked(u32::from_be_bytes(*size) as usize)?;
    let entry = Entry {
        entity: i32::from_be_bytes(*entity),
        packet: u16::from_be_bytes(*packet),
        payload,
    };
    Some((entry, rest))
}

/// What goes to the socket, in order.
#[derive(Debug, PartialEq, Eq)]
pub enum Piece<'a> {
    /// So many packets as the socket takes them.
    Framed(Vec<u8>, usize),
    /// One large enough to be compressed first: its id and payload.
    Large(u16, Cow<'a, [u8]>),
}

/// Packets on their way to a socket that compresses those from `threshold`
/// bytes on (`None`: none).
pub struct Outbound<'a> {
    threshold: Option<usize>,
    pieces: Vec<Piece<'a>>,
    framed: Vec<u8>,
    count: usize,
}

impl<'a> Outbound<'a> {
    pub fn new(threshold: Option<usize>, room: usize) -> Self {
        Outbound {
            threshold,
            pieces: Vec::new(),
            framed: Vec::with_capacity(room),
            count: 0,
        }
    }

    /// Adds a packet, or answers that it is one for [`Outbound::large`].
    pub fn frame(&mut self, id: u16, payload: &[u8]) -> bool {
        let framed = frame_packet(&mut self.framed, id, payload, self.threshold);
        self.count += usize::from(framed);
        framed
    }

    pub fn large(&mut self, id: u16, payload: Cow<'a, [u8]>) {
        self.flush();
        self.pieces.push(Piece::Large(id, payload));
    }

    fn flush(&mut self) {
        if self.count > 0 {
            let framed = std::mem::take(&mut self.framed);
            self.pieces.push(Piece::Framed(framed, self.count));
            self.count = 0;
        }
    }

    pub fn finish(mut self) -> Vec<Piece<'a>> {
        self.flush();
        self.pieces
    }
}

/// The entities an observer tracks in one section, each with the tick its
/// spawn was as of, sorted by id.
pub struct Tracked(Vec<(i32, i64)>);

/// One record of [`Tracked`]: `<<entity::32, since::64>>`.
const TRACKED: usize = 12;

impl Tracked {
    /// `None` for bytes that are no records in the order of their ids.
    pub fn read(bytes: &[u8]) -> Option<Self> {
        let (records, []) = bytes.as_chunks::<TRACKED>() else {
            return None;
        };
        let records: Vec<(i32, i64)> = records
            .iter()
            .map(|r| {
                let (id, since) = r.split_at(4);
                (
                    i32::from_be_bytes(id.try_into().unwrap_or_default()),
                    i64::from_be_bytes(since.try_into().unwrap_or_default()),
                )
            })
            .collect();
        records
            .is_sorted_by(|a, b| a.0 < b.0)
            .then_some(Self(records))
    }

    fn since(&self, entity: i32) -> Option<i64> {
        let at = self.0.binary_search_by_key(&entity, |r| r.0).ok()?;
        Some(self.0[at].1)
    }
}

/// The records of [`Tracked`] `bytes` after `changes`, the newest first: an id
/// and the tick its spawn was as of, or `None` for one no longer tracked.
/// `None` for bytes that are no records in order.
pub fn retrack(bytes: &[u8], mut changes: Vec<(i32, Option<i64>)>) -> Option<Vec<u8>> {
    let before = Tracked::read(bytes)?.0;
    changes.sort_by_key(|c| c.0);
    changes.dedup_by_key(|c| c.0);
    let mut out = Vec::with_capacity(bytes.len() + TRACKED * changes.len());
    let mut put = |(id, since): (i32, i64)| {
        out.extend_from_slice(&id.to_be_bytes());
        out.extend_from_slice(&since.to_be_bytes());
    };
    let mut before = before.into_iter().peekable();
    for (id, since) in changes {
        while let Some(record) = before.next_if(|r| r.0 < id) {
            put(record);
        }
        before.next_if(|r| r.0 == id);
        if let Some(since) = since {
            put((id, since));
        }
    }
    before.for_each(put);
    Some(out)
}

/// The packets of `frames` (`(tick, frame)`, oldest first) of the entities in
/// `tracked` that are newer than their spawns, framed for a socket whose
/// packets are compressed from `threshold` bytes on (`None`: never). `None`
/// for a frame that is not one.
pub fn forward<'a>(
    frames: &[(i64, &'a [u8])],
    tracked: &Tracked,
    threshold: Option<usize>,
) -> Option<Vec<Piece<'a>>> {
    let room = frames.iter().map(|(_, frame)| frame.len()).sum();
    let mut out = Outbound::new(threshold, room);
    for &(tick, frame) in frames {
        let mut rest = frame;
        // An entity's packets follow each other.
        let mut last = None;
        while !rest.is_empty() {
            let (entry, more) = entry(rest)?;
            rest = more;
            let since = match last {
                Some((entity, since)) if entity == entry.entity => since,
                _ => tracked.since(entry.entity),
            };
            last = Some((entry.entity, since));
            if since.is_none_or(|since| tick <= since) {
                continue;
            }
            if !out.frame(entry.packet, entry.payload) {
                out.large(entry.packet, Cow::Borrowed(entry.payload));
            }
        }
    }
    Some(out.finish())
}

/// Writes one packet as its socket takes it, or answers that it is one to compress.
fn frame_packet(out: &mut Vec<u8>, id: u16, payload: &[u8], threshold: Option<usize>) -> bool {
    let id = u32::from(id);
    let size = varint_size(id) + payload.len();
    if threshold.is_some_and(|threshold| size >= threshold) {
        return false;
    }
    match threshold {
        // Its uncompressed size of 0 says that it is not compressed.
        Some(_) => {
            varint(out, size as u32 + 1);
            out.push(0);
        }
        None => varint(out, size as u32),
    }
    varint(out, id);
    out.extend_from_slice(payload);
    true
}

fn varint_size(value: u32) -> usize {
    (38 - (value | 1).leading_zeros() as usize) / 7
}

/// A player, as what it sees depends on it (`Valimc.Session.EntitySight.me/1`).
pub struct Eyes {
    pub id: i32,
    pub x: f64,
    pub z: f64,
    pub spectator: bool,
    /// Its view: the chunk in its middle and its distance in chunks.
    pub centre: (i32, i32),
    pub distance: i32,
    /// `entity-broadcast-range-percentage`.
    pub scale: i64,
}

/// One sight: `<<id::32, flags, range::16, generation::64, x::float-64,
/// z::float-64, tracker::64, framed::32>>`.
const SIGHT: usize = 43;
const PLAYER: u8 = 1;
const SPECTATOR: u8 = 2;
const AWAY: u8 = 4;

impl Eyes {
    /// Whether it sees an entity at `x`, `z` tracked `range` chunks away:
    /// within the lesser of that and its view, in a tracked chunk.
    fn near(&self, x: f64, z: f64, range: u16) -> bool {
        if range == 0 {
            return false;
        }
        let limit =
            (16 * i64::from(range) * self.scale / 100).min(16 * i64::from(self.distance)) as f64;
        let (dx, dz) = (x - self.x, z - self.z);
        dx * dx + dz * dz <= limit * limit && self.tracks(x, z)
    }

    /// `ChunkView.contains?/2`.
    fn tracks(&self, x: f64, z: f64) -> bool {
        let beyond = |at: f64, centre: i32| {
            i64::from(
                ((at.floor() as i32) >> 4)
                    .abs_diff(centre)
                    .saturating_sub(2),
            )
        };
        let (dx, dz) = (beyond(x, self.centre.0), beyond(z, self.centre.1));
        let distance = i64::from(self.distance);
        dx * dx + dz * dz < distance * distance
    }

    /// Another player as shown, a spectator only to spectators and while it
    /// has its own eyes; every other entity.
    fn shown(&self, id: i32, flags: u8) -> bool {
        flags & PLAYER == 0
            || id != self.id && (flags & SPECTATOR == 0 || self.spectator && flags & AWAY == 0)
    }
}

/// The `sights` of a chunk that `eyes` see, each as `<<id::32, player,
/// generation::64, tracker::64, framed::32>>`: what stays the same while an
/// entity moves within its chunk. `None` for bytes that are no sights.
pub fn seen(sights: &[u8], eyes: &Eyes) -> Option<Vec<u8>> {
    let (records, []) = sights.as_chunks::<SIGHT>() else {
        return None;
    };
    let mut out = Vec::with_capacity(records.len() * 25);
    for r in records {
        let number = |at: usize| u64::from_be_bytes(r[at..at + 8].try_into().unwrap_or_default());
        let id = i32::from_be_bytes([r[0], r[1], r[2], r[3]]);
        let flags = r[4];
        let range = u16::from_be_bytes([r[5], r[6]]);
        let (x, z) = (f64::from_bits(number(15)), f64::from_bits(number(23)));
        if eyes.near(x, z, range) && eyes.shown(id, flags) {
            out.extend_from_slice(&r[0..4]);
            out.push(flags & PLAYER);
            out.extend_from_slice(&r[7..15]);
            out.extend_from_slice(&r[31..43]);
        }
    }
    Some(out)
}

/// The records [`seen`] writes.
const SEEN: usize = 25;

/// The records of `old` that `new` has not, and those of `new` that `old` has
/// not, in their order: who left a chunk of a crowd and who came. `None` for
/// bytes that are no such records.
pub fn changed(old: &[u8], new: &[u8]) -> Option<(Vec<u8>, Vec<u8>)> {
    let (old, []) = old.as_chunks::<SEEN>() else {
        return None;
    };
    let (new, []) = new.as_chunks::<SEEN>() else {
        return None;
    };
    let without = |records: &[[u8; SEEN]], others: &[[u8; SEEN]]| {
        let mut others: Vec<&[u8; SEEN]> = others.iter().collect();
        others.sort_unstable();
        let rest = records.iter().filter(|r| others.binary_search(r).is_err());
        rest.flatten().copied().collect::<Vec<u8>>()
    };
    Some((without(old, new), without(new, old)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn packet(entity: i32, id: u16, payload: &[u8]) -> Vec<u8> {
        let mut out = entity.to_be_bytes().to_vec();
        out.extend_from_slice(&id.to_be_bytes());
        out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn tracked(of: &[(i32, i64)]) -> Tracked {
        let mut bytes = Vec::new();
        for (id, since) in of {
            bytes.extend_from_slice(&id.to_be_bytes());
            bytes.extend_from_slice(&since.to_be_bytes());
        }
        Tracked::read(&bytes).expect("sorted records")
    }

    #[test]
    fn forwards_what_is_tracked_and_newer_than_its_spawn() {
        let first = [packet(1, 5, &[1]), packet(2, 5, &[2]), packet(3, 200, &[3])].concat();
        let second = [packet(2, 6, &[4]), packet(2, 7, &[5])].concat();
        let frames = [(10, first.as_slice()), (11, second.as_slice())];
        let all = forward(&frames, &tracked(&[(2, 10), (3, 9)]), Some(256));
        // 200 is a varint of two bytes; 2's first packet was in its spawn.
        let bytes = vec![4, 0, 200, 1, 3, 3, 0, 6, 4, 3, 0, 7, 5];
        assert_eq!(all, Some(vec![Piece::Framed(bytes, 3)]));
        let plain = forward(&frames[1..], &tracked(&[(2, 10)]), None);
        assert_eq!(plain, Some(vec![Piece::Framed(vec![2, 6, 4, 2, 7, 5], 2)]));
        assert_eq!(forward(&frames, &tracked(&[]), None), Some(vec![]));
        assert_eq!(forward(&[(10, &first[1..])], &tracked(&[]), None), None);
    }

    #[test]
    fn who_left_a_chunk_and_who_came() {
        let record = |id: i32, tracker: u8| {
            let mut record = [tracker; SEEN];
            record[..4].copy_from_slice(&id.to_be_bytes());
            record
        };
        let of = |ids: &[(i32, u8)]| -> Vec<u8> {
            ids.iter().flat_map(|&(id, t)| record(id, t)).collect()
        };
        let old = of(&[(7, 0), (3, 0), (9, 0), (1, 0)]);
        let new = of(&[(3, 0), (9, 1), (8, 0), (7, 0), (2, 0)]);
        let gone = of(&[(9, 0), (1, 0)]);
        let come = of(&[(9, 1), (8, 0), (2, 0)]);
        assert_eq!(changed(&old, &new), Some((gone, come)));
        assert_eq!(changed(&old, &old), Some((vec![], vec![])));
        assert_eq!(changed(&[], &new), Some((vec![], new.clone())));
        assert_eq!(changed(&old[1..], &new), None);
    }

    #[test]
    fn the_newest_change_of_a_tracked_entity_counts() {
        let bytes = |of: &[(i32, i64)]| -> Vec<u8> {
            of.iter()
                .flat_map(|(id, since)| [&id.to_be_bytes()[..], &since.to_be_bytes()[..]].concat())
                .collect()
        };
        let before = bytes(&[(-3, 1), (2, 1), (5, 1)]);
        let changes = vec![
            (9, Some(4)),
            (2, None),
            (3, Some(3)),
            (2, Some(2)),
            (5, Some(2)),
        ];
        let after = bytes(&[(-3, 1), (3, 3), (5, 2), (9, 4)]);
        assert_eq!(retrack(&before, changes), Some(after));
        assert_eq!(retrack(&before, vec![]), Some(before.clone()));
        assert_eq!(retrack(&before[1..], vec![]), None);
    }

    #[test]
    fn a_large_packet_keeps_its_place() {
        let frame = [
            packet(1, 5, &[1]),
            packet(1, 6, &[0; 9]),
            packet(1, 7, &[2]),
        ]
        .concat();
        let pieces = forward(&[(1, &frame)], &tracked(&[(1, 0)]), Some(10));
        let small = |id, byte| Piece::Framed(vec![3, 0, id, byte], 1);
        let large = Piece::Large(6, Cow::Owned(vec![0; 9]));
        assert_eq!(pieces, Some(vec![small(5, 1), large, small(7, 2)]));
    }

    #[test]
    fn records_out_of_order_are_none() {
        let mut bytes = 2i32.to_be_bytes().to_vec();
        bytes.extend_from_slice(&[0; 8]);
        let again = bytes.clone();
        bytes.extend_from_slice(&again);
        assert!(Tracked::read(&bytes).is_none());
        assert!(Tracked::read(&bytes[..13]).is_none());
    }

    #[test]
    fn varint_sizes() {
        for (value, size) in [
            (0, 1),
            (127, 1),
            (128, 2),
            (16_383, 2),
            (16_384, 3),
            (65_535, 3),
        ] {
            assert_eq!(varint_size(value), size, "{value}");
        }
    }
}
