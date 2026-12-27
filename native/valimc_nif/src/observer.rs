//! A connection's share of replicating entities (`valimc_core::observer`),
//! over the binaries their sections publish: `Valimc.Entity.Observer` and
//! `Valimc.Session.EntitySight` call these once a tick for each section and
//! chunk near their player. Nothing is kept between calls but a player's
//! locator bar (`valimc_core::waypoints`), which its connection owns.

use crate::bytes;
use rustler::types::tuple::make_tuple;
use rustler::{Binary, Encoder, Env, Error, NifResult, NifTuple, ResourceArc, Term};
use std::sync::Mutex;
use valimc_core::observer::{self, Eyes, Piece, Tracked};
use valimc_core::waypoints::{self, Bar, Client};

/// The packets of `frames` (`{tick, frame}`, oldest first) of the entities in
/// `tracked` (`<<id::32, since::64>>` sorted by id), in order: `{:framed,
/// bytes, count}` as the socket takes them, and those to compress as `{id,
/// payload}`.
#[rustler::nif]
fn observer_forward<'a>(
    env: Env<'a>,
    frames: Vec<(i64, Binary<'a>)>,
    tracked: Binary<'a>,
    threshold: Option<usize>,
) -> NifResult<Vec<Term<'a>>> {
    let tracked = Tracked::read(&tracked).ok_or(Error::BadArg)?;
    let read: Vec<(i64, &[u8])> = frames.iter().map(|(at, f)| (*at, f.as_slice())).collect();
    let pieces = observer::forward(&read, &tracked, threshold).ok_or(Error::BadArg)?;
    Ok(packet_terms(env, pieces))
}

/// `pieces` as `observer_forward/3` returns them.
fn packet_terms<'a>(env: Env<'a>, pieces: Vec<Piece>) -> Vec<Term<'a>> {
    pieces
        .into_iter()
        .map(|piece| match piece {
            Piece::Framed(framed, count) => {
                let parts = [
                    crate::atoms::framed().encode(env),
                    bytes(env, framed).encode(env),
                    count.encode(env),
                ];
                make_tuple(env, &parts)
            }
            Piece::Large(id, payload) => (id, crate::binary(env, &payload)).encode(env),
        })
        .collect()
}

/// `observer_forward/3`'s `tracked` after `changes`, the newest first: `{id,
/// since}`, or `{id, nil}` for one no longer tracked.
#[rustler::nif]
fn observer_retrack<'a>(
    env: Env<'a>,
    tracked: Binary<'a>,
    changes: Vec<(i32, Option<i64>)>,
) -> NifResult<Binary<'a>> {
    observer::retrack(&tracked, changes)
        .map(|records| bytes(env, records))
        .ok_or(Error::BadArg)
}

/// `{id, x, z, spectator, {centre_x, centre_z}, distance, scale}`.
#[derive(NifTuple)]
struct Me {
    id: i32,
    x: f64,
    z: f64,
    spectator: bool,
    centre: (i32, i32),
    distance: i32,
    scale: i64,
}

/// What of a chunk's `sights` (`Publication.sights/2`) `me` sees, as
/// `<<id::32, player, generation::64, tracker::64, framed::32>>` each.
#[rustler::nif]
fn observer_seen<'a>(env: Env<'a>, sights: Binary<'a>, me: Me) -> NifResult<Binary<'a>> {
    let eyes = Eyes {
        id: me.id,
        x: me.x,
        z: me.z,
        spectator: me.spectator,
        centre: me.centre,
        distance: me.distance,
        scale: me.scale,
    };
    observer::seen(&sights, &eyes)
        .map(|seen| bytes(env, seen))
        .ok_or(Error::BadArg)
}

/// Of `observer_seen/2`'s answers `old` and `new` what went and what came:
/// `{gone, come}`.
#[rustler::nif]
fn observer_changed<'a>(
    env: Env<'a>,
    old: Binary<'a>,
    new: Binary<'a>,
) -> NifResult<(Binary<'a>, Binary<'a>)> {
    let (gone, come) = observer::changed(&old, &new).ok_or(Error::BadArg)?;
    Ok((bytes(env, gone), bytes(env, come)))
}

/// A player's locator bar, of its connection alone.
struct BarRes(Mutex<Bar>);

#[rustler::resource_impl]
impl rustler::Resource for BarRes {}

/// `{uuid, {x, y, z}, spectator, receive range, {centre_x, centre_z}, distance}`.
#[derive(NifTuple)]
struct Receiver<'a> {
    uuid: Binary<'a>,
    at: (f64, f64, f64),
    spectator: bool,
    range: f64,
    centre: (i32, i32),
    distance: i32,
}

#[rustler::nif]
fn locator_bar() -> ResourceArc<BarRes> {
    ResourceArc::new(BarRes(Mutex::default()))
}

/// The packets (of the id `packet`, as `observer_forward/3` returns them) that
/// bring `bar` to `rows` (`Valimc.World.Waypoints.packed/2`) for `me`.
#[rustler::nif]
fn locator_bar_tick<'a>(
    env: Env<'a>,
    bar: ResourceArc<BarRes>,
    rows: Binary<'a>,
    me: Receiver<'a>,
    packet: u16,
    threshold: Option<usize>,
) -> NifResult<Vec<Term<'a>>> {
    let me = waypoints::Me {
        uuid: me.uuid.as_slice().try_into().map_err(|_| Error::BadArg)?,
        at: [me.at.0, me.at.1, me.at.2],
        spectator: me.spectator,
        range: me.range,
        view: (me.centre, me.distance),
    };
    let mut client = Client::new(packet, threshold);
    let mut bar = bar.0.lock().map_err(|_| Error::BadArg)?;
    bar.tick(&rows, me, &mut client).ok_or(Error::BadArg)?;
    Ok(packet_terms(env, client.pieces()))
}

/// The packets that take all of `bar` away.
#[rustler::nif]
fn locator_bar_clear<'a>(
    env: Env<'a>,
    bar: ResourceArc<BarRes>,
    packet: u16,
    threshold: Option<usize>,
) -> NifResult<Vec<Term<'a>>> {
    let mut client = Client::new(packet, threshold);
    let mut bar = bar.0.lock().map_err(|_| Error::BadArg)?;
    bar.clear(&mut client);
    Ok(packet_terms(env, client.pieces()))
}
