//! One player's locator bar (`Valimc.Session.LocatorBar`, VMC-097g): what of
//! its dimension's waypoints its client is told, as vanilla's
//! `ServerWaypointManager` and `WaypointTransmitter` have it. In a crowd each
//! client is told of each player that enters another block (VMC-100).
//!
//! A waypoint is shown where the entity stands while its chunk is in view,
//! else by its chunk, and past 332 blocks only by its direction. One that
//! ignores the player is not shown at all.

use crate::observer::{Outbound, Piece};
use crate::physics::mob::atan2;
use crate::wire::varint;
use std::borrow::Cow;
use std::cmp::Ordering;

/// `WaypointTransmitter.isReallyFar`, and half a degree in radians.
const FAR: f64 = 332.0;
const TURN: f32 = 0.008_726_646;
/// How near a limit (of squares) the float distance could differ on it.
const SLACK: f64 = 1.0e-5;

const TRACK: u8 = 0;
const UNTRACK: u8 = 1;
const UPDATE: u8 = 2;
/// The icon an untracked waypoint is sent with: the default style, no colour.
const NO_ICON: &[u8] = b"\x11minecraft:default\0";

type Uuid = [u8; 16];

/// A chunk view: the chunk in its middle and its distance in chunks.
pub type View = ((i32, i32), i32);

/// The player whose bar it is.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Me {
    pub uuid: Uuid,
    pub at: [f64; 3],
    pub spectator: bool,
    /// Its receive range.
    pub range: f64,
    pub view: View,
}

/// A waypoint as published (`Valimc.World.Waypoints.packed/2`): `<<uuid::16
/// bytes, life::32, made::32, facts::32, x::float-64, y::float-64,
/// z::float-64, range::float-64, spectator, icon size::16, icon, riders::16,
/// uuids>>`, the icon as the packet has it.
struct Row<'a> {
    uuid: Uuid,
    /// Another once vanilla forgets the waypoint and tracks another.
    life: u32,
    /// Another once vanilla makes its connections again.
    made: u32,
    /// Another once any of what follows but its place is another.
    facts: u32,
    at: [f64; 3],
    range: f64,
    spectator: bool,
    icon: &'a [u8],
    riders: &'a [Uuid],
}

fn row(bytes: &[u8]) -> Option<(Row<'_>, &[u8])> {
    let (uuid, rest) = bytes.split_first_chunk::<16>()?;
    let (life, rest) = rest.split_first_chunk::<4>()?;
    let (made, rest) = rest.split_first_chunk::<4>()?;
    let (facts, rest) = rest.split_first_chunk::<4>()?;
    let (numbers, rest) = rest.split_first_chunk::<32>()?;
    let (&spectator, rest) = rest.split_first()?;
    let (size, rest) = rest.split_first_chunk::<2>()?;
    let (icon, rest) = rest.split_at_checked(u16::from_be_bytes(*size).into())?;
    let (size, rest) = rest.split_first_chunk::<2>()?;
    let (riders, rest) = rest.split_at_checked(16 * usize::from(u16::from_be_bytes(*size)))?;
    let (numbers, _) = numbers.as_chunks::<8>();
    let row = Row {
        uuid: *uuid,
        life: u32::from_be_bytes(*life),
        made: u32::from_be_bytes(*made),
        facts: u32::from_be_bytes(*facts),
        at: std::array::from_fn(|i| f64::from_be_bytes(numbers[i])),
        range: f64::from_be_bytes(numbers[3]),
        spectator: spectator != 0,
        icon,
        riders: riders.as_chunks().0,
    };
    Some((row, rest))
}

impl Row<'_> {
    fn block(&self) -> [i32; 3] {
        self.at.map(|v| v.floor() as i32)
    }

    fn chunk(&self) -> [i32; 2] {
        [self.at[0], self.at[2]].map(|v| (v.floor() as i32) >> 4)
    }

    /// `doesSourceIgnoreReceiver`.
    fn ignores(&self, me: &Me) -> bool {
        !me.spectator
            && (self.spectator
                || self.riders.contains(&me.uuid)
                || distance(self.at, me.at, self.range.min(me.range)) != Ordering::Less)
    }

    fn far(&self, me: &Me) -> bool {
        distance(self.at, me.at, FAR) == Ordering::Greater
    }

    /// From the waypoint to the player, a quarter turn on.
    fn angle(&self, me: &Me) -> f32 {
        atan2(me.at[0] - self.at[0], -(me.at[2] - self.at[2])) as f32
    }

    /// `makeWaypointConnectionWith`.
    fn place(&self, me: &Me) -> Option<Place> {
        if self.ignores(me) {
            None
        } else if self.far(me) {
            Some(Place::Azimuth(self.angle(me)))
        } else if visible(me.view, self.chunk()) {
            Some(Place::Block(self.block()))
        } else {
            Some(Place::Chunk(self.chunk()))
        }
    }
}

/// `distanceTo`, a float, against `limit`. Only near it does the float matter.
fn distance(a: [f64; 3], b: [f64; 3], limit: f64) -> Ordering {
    let [dx, dy, dz]: [f64; 3] = std::array::from_fn(|i| a[i] - b[i]);
    let square = dx * dx + dy * dy + dz * dz;
    let bound = limit * limit;
    if square < bound * (1.0 - SLACK) {
        Ordering::Less
    } else if square > bound * (1.0 + SLACK) {
        Ordering::Greater
    } else {
        let [x, y, z] = [dx, dy, dz].map(|d| d as f32 * d as f32);
        f64::from((x + y + z).sqrt()).total_cmp(&limit)
    }
}

/// `ChunkView.visible?/2`.
fn visible(((cx, cz), distance): View, [x, z]: [i32; 2]) -> bool {
    let beyond = |a: i32, b: i32| i64::from(a.abs_diff(b).saturating_sub(1));
    let (dx, dz) = (beyond(x, cx), beyond(z, cz));
    dx * dx + dz * dz < i64::from(distance) * i64::from(distance)
}

/// Where a client is shown a waypoint.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Place {
    Block([i32; 3]),
    Chunk([i32; 2]),
    Azimuth(f32),
}

impl Place {
    /// Where one that holds is now, `None` for one that is broken (`isBroken`).
    fn still(self, row: &Row, me: &Me) -> Option<Place> {
        match self {
            Place::Block(last) => {
                let block = row.block();
                let steps: u64 = (0..3).map(|i| u64::from(block[i].abs_diff(last[i]))).sum();
                (steps <= 1 && !row.ignores(me)).then_some(Place::Block(block))
            }
            Place::Chunk(last) => {
                let chunk = row.chunk();
                let steps = chunk[0].abs_diff(last[0]).max(chunk[1].abs_diff(last[1]));
                let holds = steps <= 1 && !row.ignores(me) && !visible(me.view, last);
                holds.then_some(Place::Chunk(chunk))
            }
            Place::Azimuth(last) => {
                if row.ignores(me) || visible(me.view, row.chunk()) || !row.far(me) {
                    return None;
                }
                let angle = row.angle(me);
                let turned = (angle - last).abs() > TURN;
                Some(Place::Azimuth(if turned { angle } else { last }))
            }
        }
    }

    fn write(self, out: &mut Vec<u8>) {
        match self {
            Place::Block(at) => {
                out.push(1);
                at.iter().for_each(|&v| varint(out, v as u32));
            }
            Place::Chunk(at) => {
                out.push(2);
                at.iter().for_each(|&v| varint(out, v as u32));
            }
            Place::Azimuth(angle) => {
                out.push(3);
                out.extend_from_slice(&angle.to_be_bytes());
            }
        }
    }
}

/// A waypoint as the client knows it.
#[derive(Debug, PartialEq)]
struct Link {
    icon: Box<[u8]>,
    place: Place,
}

/// A waypoint looked at before, as it was; no link while it is not shown.
#[derive(Debug)]
struct Seen {
    uuid: Uuid,
    life: u32,
    made: u32,
    facts: u32,
    at: [f64; 3],
    link: Option<Link>,
}

/// Where a bar's packets go: their id, and what frames them.
pub struct Client<'a> {
    packet: u16,
    out: Outbound<'a>,
    scratch: Vec<u8>,
}

impl<'a> Client<'a> {
    pub fn new(packet: u16, threshold: Option<usize>) -> Self {
        Client {
            packet,
            out: Outbound::new(threshold, 0),
            scratch: Vec::new(),
        }
    }

    pub fn pieces(self) -> Vec<Piece<'a>> {
        self.out.finish()
    }

    fn tell(&mut self, kind: u8, uuid: &Uuid, icon: &[u8], place: Option<Place>) {
        let payload = &mut self.scratch;
        payload.clear();
        // The UUID is the left of vanilla's either of a UUID and a name.
        payload.extend_from_slice(&[kind, 1]);
        payload.extend_from_slice(uuid);
        payload.extend_from_slice(icon);
        match place {
            Some(place) => place.write(payload),
            None => payload.push(0),
        }
        if !self.out.frame(self.packet, payload) {
            self.out.large(self.packet, Cow::Owned(payload.clone()));
        }
    }

    fn untrack(&mut self, seen: &Seen) {
        if seen.link.is_some() {
            self.tell(UNTRACK, &seen.uuid, NO_ICON, None);
        }
    }
}

impl Seen {
    /// Whether nothing of it changed: vanilla looks again only at one that did,
    /// or once the player moves. (To look twice is not to look once: one shown
    /// by its chunk may enter one in view, and is shown by its block at the
    /// next look.)
    fn rests(&self, row: &Row) -> bool {
        self.at == row.at
            && self.facts == row.facts
            && self.made == row.made
            && self.life == row.life
    }

    fn first(row: &Row, me: &Me, client: &mut Client) -> Seen {
        let mut one = Seen {
            uuid: row.uuid,
            life: row.life,
            made: row.made,
            facts: row.facts,
            at: row.at,
            link: None,
        };
        one.connect(row, row.place(me), client);
        one
    }

    /// Its packets as `row` is now; `again` once all are connected anew.
    fn follow(&mut self, row: &Row, me: &Me, again: bool, client: &mut Client) {
        if self.life != row.life {
            client.untrack(self);
            self.link = None;
        }
        let made = again || self.made != row.made;
        (self.life, self.made, self.facts, self.at) = (row.life, row.made, row.facts, row.at);
        match &mut self.link {
            Some(link) if !made => match link.place.still(row, me) {
                Some(place) if place == link.place => {}
                Some(place) => {
                    link.place = place;
                    client.tell(UPDATE, &row.uuid, &link.icon, Some(place));
                }
                None => {
                    let place = row.place(me);
                    // Made again just as it was, it is not sent again.
                    if place != Some(link.place) || *link.icon != *row.icon {
                        self.connect(row, place, client);
                    }
                }
            },
            _ => self.connect(row, row.place(me), client),
        }
    }

    /// `createConnection`.
    fn connect(&mut self, row: &Row, place: Option<Place>, client: &mut Client) {
        match place {
            Some(place) => {
                client.tell(TRACK, &row.uuid, row.icon, Some(place));
                let icon = row.icon.into();
                self.link = Some(Link { icon, place });
            }
            None => {
                client.untrack(self);
                self.link = None;
            }
        }
    }
}

/// The bar: whose it was last tick, and the waypoints seen then, by uuid.
#[derive(Debug, Default)]
pub struct Bar {
    me: Option<Me>,
    seen: Vec<Seen>,
}

impl Bar {
    /// The bar a tick later, for `me` over the `rows` of its dimension (sorted
    /// by uuid). `None` for bytes that are no rows.
    pub fn tick(&mut self, rows: &[u8], me: Me, client: &mut Client) -> Option<()> {
        // A move reaches vanilla's manager before the new view does.
        if let Some(last) = self.me
            && last.view != me.view
            && last.at != me.at
        {
            let view = last.view;
            self.look(rows, Me { view, ..me }, client)?;
        }
        self.look(rows, me, client)
    }

    fn look(&mut self, rows: &[u8], me: Me, client: &mut Client) -> Option<()> {
        // The receive range changed: `addPlayer`.
        let again = self.me.is_some_and(|last| last.range != me.range);
        let still = self.me == Some(me);
        let mut before = std::mem::take(&mut self.seen).into_iter().peekable();
        let mut seen = Vec::with_capacity(before.len() + 1);
        let mut rest = rows;
        while !rest.is_empty() {
            let (row, more) = row(rest)?;
            rest = more;
            if row.uuid == me.uuid {
                continue;
            }
            while let Some(gone) = before.next_if(|s| s.uuid < row.uuid) {
                client.untrack(&gone);
            }
            let one = match before.next_if(|s| s.uuid == row.uuid) {
                Some(one) if still && one.rests(&row) => one,
                Some(mut one) => {
                    one.follow(&row, &me, again, client);
                    one
                }
                None => Seen::first(&row, &me, client),
            };
            seen.push(one);
        }
        before.for_each(|gone| client.untrack(&gone));
        self.seen = seen;
        self.me = Some(me);
        Some(())
    }

    /// `removePlayer`, `breakAllConnections`: all gone.
    pub fn clear(&mut self, client: &mut Client) {
        self.seen.drain(..).for_each(|seen| client.untrack(&seen));
        self.me = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rows(of: &[(u8, u32, [f64; 3])]) -> Vec<u8> {
        let mut out = Vec::new();
        for &(id, life, at) in of {
            out.extend_from_slice(&[id; 16]);
            out.extend_from_slice(&life.to_be_bytes());
            out.extend_from_slice(&[0; 8]);
            for v in [at[0], at[1], at[2], 6.0e7] {
                out.extend_from_slice(&v.to_be_bytes());
            }
            out.extend_from_slice(&[0, 0, 19]);
            out.extend_from_slice(NO_ICON);
            out.extend_from_slice(&[0, 0]);
        }
        out
    }

    /// The kind and uuid of each packet, and the last byte of its place.
    fn told(bar: &mut Bar, rows: &[u8], at: [f64; 3]) -> Vec<(u8, u8, u8)> {
        let me = Me {
            uuid: [2; 16],
            at,
            spectator: false,
            range: 6.0e7,
            view: (((at[0] as i32) >> 4, 0), 4),
        };
        let mut client = Client::new(5, None);
        bar.tick(rows, me, &mut client).expect("rows");
        let [Piece::Framed(bytes, _)] = &client.pieces()[..] else {
            return Vec::new();
        };
        let mut rest = &bytes[..];
        let mut all = Vec::new();
        while let Some((&size, more)) = rest.split_first() {
            let (packet, more) = more.split_at(size.into());
            all.push((packet[1], packet[3], packet[packet.len() - 1]));
            rest = more;
        }
        all
    }

    #[test]
    fn tells_what_changed_and_nothing_else() {
        let mut bar = Bar::default();
        let here = [0.5, 64.0, 0.5];
        let two = rows(&[(1, 0, [1.5, 64.0, 7.5]), (2, 0, here), (3, 0, here)]);
        let both = vec![(TRACK, 1, 7), (TRACK, 3, 0)];
        assert_eq!(told(&mut bar, &two, here), both);
        assert_eq!(told(&mut bar, &two, here), []);
        // A step is an update, a jump another connection, another life two packets.
        let moved = rows(&[(1, 0, [1.5, 64.0, 8.5]), (3, 0, [0.5, 64.0, 9.5])]);
        let both = vec![(UPDATE, 1, 8), (TRACK, 3, 9)];
        assert_eq!(told(&mut bar, &moved, here), both);
        let other = rows(&[(3, 1, [0.5, 64.0, 9.5])]);
        let all = vec![(UNTRACK, 1, 0), (UNTRACK, 3, 0), (TRACK, 3, 9)];
        assert_eq!(told(&mut bar, &other, here), all);
        let mut client = Client::new(5, None);
        bar.clear(&mut client);
        assert!(matches!(client.pieces()[..], [Piece::Framed(_, 1)]));
        assert_eq!(
            bar.tick(&other[1..], bar_me(), &mut Client::new(5, None)),
            None
        );
    }

    fn bar_me() -> Me {
        Me {
            uuid: [2; 16],
            at: [0.0; 3],
            spectator: false,
            range: 1.0,
            view: ((0, 0), 4),
        }
    }

    #[test]
    fn past_the_view_a_chunk_and_far_away_a_direction() {
        let row = |x: f64| rows(&[(1, 0, [x, 64.0, 0.5])]);
        let place = |x: f64| {
            let bytes = row(x);
            super::row(&bytes).expect("a row").0.place(&bar_me_far())
        };
        assert_eq!(place(40.0), Some(Place::Block([40, 64, 0])));
        assert_eq!(place(100.0), Some(Place::Chunk([6, 0])));
        assert!(matches!(place(400.0), Some(Place::Azimuth(_))));
    }

    fn bar_me_far() -> Me {
        Me {
            range: 6.0e7,
            ..bar_me()
        }
    }
}
