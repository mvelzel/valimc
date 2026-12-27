//! A connection's share of replicating entities (`valimc_core::observer`),
//! over the binaries their sections publish: `Valimc.Entity.Observer` and
//! `Valimc.Session.EntitySight` call these once a tick for each section and
//! chunk near their player. Nothing is kept between calls.

use crate::bytes;
use rustler::types::tuple::make_tuple;
use rustler::{Binary, Encoder, Env, Error, NifResult, NifTuple, Term};
use valimc_core::observer::{self, Eyes, Piece, Tracked};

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
    Ok(pieces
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
            Piece::Large(id, payload) => (id, crate::binary(env, payload)).encode(env),
        })
        .collect())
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
