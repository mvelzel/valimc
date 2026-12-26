//! The trackers of a section's native mobs (VMC-081i): each mob's
//! `valimc_core::tracker::Tracker` lives on its slot, and one call per
//! section tick writes the packets of every tracked mob into one frame
//! (`valimc_core::tracker`'s entries), which observers forward as it is.
//!
//! The owner (`Valimc.Entity.Tracking`) decides each tracker's life: it
//! starts one (`fresh`) where it publishes a new mob's spawn, and names the
//! mobs whose view changed since its last tick (`run`) with the entity
//! events and data changes it encoded for them. A mob ticks when it stands
//! in a simulated chunk (`mask`) or is named; the others cost nothing.

use crate::mob_section::{self as ms, MobSectionRes};
use rustler::{Atom, Binary, Env, NifResult, ResourceArc, Term};
use std::collections::{BTreeMap, HashMap};
use valimc_core::mobs::model::Body;
use valimc_core::tracker::{self, Followed, PacketIds, Seen, Tracker};

mod atoms {
    rustler::atoms! { all }
}

fn bad() -> rustler::Error {
    rustler::Error::BadArg
}

fn f64_at(b: &[u8], at: usize) -> f64 {
    f64::from_be_bytes(b[at..at + 8].try_into().unwrap())
}

/// A chunk's `{chunk, sheet, sights}` as its owner publishes them.
type Sheet<'a> = ((i32, i32), Binary<'a>, Binary<'a>);

/// One pass over a section's native mobs: `{frame, sheets}`.
///
/// - `mask`: the section's simulated chunks (`NativeMobs.simulated_mask/2`),
///   or `:all`; 0 between ticks, where no tracker ticks.
/// - `fresh`: trackers to start, `<<id::32, base x, y, z, motion x, y, z ::
///   float-64, ground, yaw, pitch, head, incarnation::64>>` each (the
///   angle bytes sent).
/// - `run`: `[{id, events, changes}]`, the mobs whose view changed, with
///   their new entity events and data changes as frame entries.
/// - `ids`: the packet ids (`valimc_core::tracker::PacketIds`, in order).
/// - `incarnation`: the number of a tracker started here, for a slot that had
///   none (its owner did not see it come back); `again`: whether every chunk's
///   sheet is wanted, not the changed ones alone.
///
/// `sheets` holds `{chunk, sheet, sights}` of each chunk where something an
/// observer reads changed (`Followed::sheet`, `Followed::sight`), both empty
/// for one none of its mobs stands in now.
#[rustler::nif]
fn mob_section_track<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    mask: Term<'a>,
    fresh: Binary<'a>,
    run: Vec<(i32, Binary<'a>, Binary<'a>)>,
    ids: (u16, u16, u16, u16, u16, u16, u16),
    (incarnation, again): (i64, bool),
) -> NifResult<(Binary<'a>, Vec<Sheet<'a>>)> {
    let mask: Option<u64> = match mask.decode::<u64>() {
        Ok(m) => Some(m),
        Err(_) if mask.decode::<Atom>().is_ok_and(|a| a == atoms::all()) => None,
        Err(_) => return Err(bad()),
    };
    let ids = PacketIds {
        add_entity: ids.0,
        motion: ids.1,
        position_sync: ids.2,
        move_pos: ids.3,
        move_pos_rot: ids.4,
        move_rot: ids.5,
        rotate_head: ids.6,
    };
    let rules = ms::rules()?;
    let mut inner = ms::owned(env, &res)?;
    let section = &mut inner.section;
    let (sx, sz) = section.section;

    let (entries, rest) = fresh.as_chunks::<64>();
    if !rest.is_empty() {
        return Err(bad());
    }
    for e in entries {
        let id = i32::from_be_bytes(e[0..4].try_into().unwrap());
        let Some(slot) = section.peek_kept(id) else {
            continue;
        };
        let Some(ty) = rules.of(&slot.mob.body.entity_type) else {
            continue;
        };
        let tracker = Tracker::new(
            [f64_at(e, 4), f64_at(e, 12), f64_at(e, 20)],
            [f64_at(e, 28), f64_at(e, 36), f64_at(e, 44)],
            e[52] == 1,
            (e[53], e[54]),
            e[55],
            ty.facts.update_interval,
            ty.facts.track_deltas,
        );
        let b = &slot.mob.body;
        slot.tracker = Some(Box::new(Followed {
            tracker,
            seen: seen(slot.mob.position, b, rules.family(ty).precise(b)),
            data: rules.family(ty).spawn_data(b),
            incarnation: i64::from_be_bytes(e[56..64].try_into().unwrap()),
            generation: slot.mob.hops,
        }));
    }

    let named: HashMap<i32, (&[u8], &[u8])> = run
        .iter()
        .map(|(id, events, changes)| (*id, (events.as_slice(), changes.as_slice())))
        .collect();
    let simulated = |chunk: (i32, i32)| match mask {
        None => true,
        Some(mask) => {
            let (lx, lz) = (chunk.0 - sx * 8, chunk.1 - sz * 8);
            (0..8).contains(&lx) && (0..8).contains(&lz) && mask >> (lz * 8 + lx) & 1 == 1
        }
    };

    let mut frame = Vec::new();
    let mut chunks: BTreeMap<(i32, i32), (Vec<u8>, Vec<u8>)> = BTreeMap::new();
    let all: Vec<i32> = section.ids().collect();
    for id in all {
        let slot = section.peek_kept(id).ok_or_else(bad)?;
        let b = &slot.mob.body;
        let Some(ty) = rules.of(&b.entity_type) else {
            continue;
        };
        if !slot.pending {
            let now = seen(slot.mob.position, b, rules.family(ty).precise(b));
            // A slot that came back whole (a parcel the owner did not see
            // leave) starts a tracker where it is.
            let f = slot.tracker.get_or_insert_with(|| {
                let tracker = Tracker::new(
                    now.position,
                    now.velocity,
                    now.on_ground,
                    (tracker::angle(now.yaw), tracker::angle(now.pitch)),
                    tracker::angle(now.head_yaw),
                    ty.facts.update_interval,
                    ty.facts.track_deltas,
                );
                Box::new(Followed {
                    tracker,
                    seen: now,
                    data: 0,
                    incarnation,
                    generation: slot.mob.hops,
                })
            });
            f.seen = now;
            f.generation = slot.mob.hops;
            f.data = rules.family(ty).spawn_data(b);
            let named = named.get(&id);
            if let Some((events, _)) = named {
                frame.extend_from_slice(events);
            }
            if named.is_some() || simulated(slot.chunk) {
                let changes = named.map_or(&[][..], |n| n.1);
                f.tracker.tick(id, &now, changes, &ids, &mut frame);
            }
        }
        if let Some(f) = &slot.tracker {
            let [x, _, z] = f.seen.position;
            let chunk = ((x / 16.0).floor() as i32, (z / 16.0).floor() as i32);
            let (sheet, sights) = chunks.entry(chunk).or_default();
            f.sheet(id, &slot.mob.uuid, ty.facts.id, sheet);
            f.sight(id, ty.facts.tracking_range as u16, sights);
        }
    }

    let mut sheets: Vec<Sheet> = Vec::new();
    for chunk in section.sheets.keys() {
        if !chunks.contains_key(chunk) {
            let none = || crate::bytes(env, Vec::new());
            sheets.push((*chunk, none(), none()));
        }
    }
    for (chunk, now) in &chunks {
        if again || section.sheets.get(chunk) != Some(now) {
            let (sheet, sights) = now.clone();
            sheets.push((*chunk, crate::bytes(env, sheet), crate::bytes(env, sights)));
        }
    }
    section.sheets = chunks;
    Ok((crate::bytes(env, frame), sheets))
}

fn seen(position: [f64; 3], body: &Body, precise: bool) -> Seen {
    Seen {
        position,
        yaw: body.yaw,
        pitch: body.pitch,
        head_yaw: body.head_yaw,
        velocity: body.velocity,
        on_ground: body.on_ground,
        passenger: body.mob.riding.vehicle_id.is_some(),
        precise,
    }
}

/// Whom a tracker follows, and how its type is tracked.
#[cfg(feature = "parity")]
#[derive(rustler::NifTuple)]
struct Tracked<'a> {
    id: i32,
    uuid: Binary<'a>,
    ty: u16,
    interval: i32,
    track_deltas: bool,
}

/// The spawn payload and the tick's packets of one tracker over `states`
/// (`Valimc.Entity.Tracker`'s parity): `{spawn, [frame]}`, one frame per
/// state, each `<<x, y, z, yaw, pitch, head, vx, vy, vz :: float-64,
/// ground>>` with its data changes (frame entries) in `changes`. The
/// tracker starts at the first state.
#[cfg(feature = "parity")]
#[rustler::nif]
fn tracker_parity<'a>(
    env: Env<'a>,
    tracked: Tracked<'a>,
    ids: (u16, u16, u16, u16, u16, u16, u16),
    states: Binary<'a>,
    changes: Vec<Binary<'a>>,
) -> NifResult<(Binary<'a>, Vec<Binary<'a>>)> {
    let Tracked {
        id,
        uuid,
        ty,
        interval,
        track_deltas,
    } = tracked;
    let ids = PacketIds {
        add_entity: ids.0,
        motion: ids.1,
        position_sync: ids.2,
        move_pos: ids.3,
        move_pos_rot: ids.4,
        move_rot: ids.5,
        rotate_head: ids.6,
    };
    let uuid: [u8; 16] = uuid.as_slice().try_into().map_err(|_| bad())?;
    let (packed, rest) = states.as_chunks::<73>();
    if !rest.is_empty() || packed.len() != changes.len() || changes.is_empty() {
        return Err(bad());
    }
    let seen: Vec<Seen> = packed
        .iter()
        .map(|s| Seen {
            position: [f64_at(s, 0), f64_at(s, 8), f64_at(s, 16)],
            yaw: f64_at(s, 24),
            pitch: f64_at(s, 32),
            head_yaw: f64_at(s, 40),
            velocity: [f64_at(s, 48), f64_at(s, 56), f64_at(s, 64)],
            on_ground: s[72] == 1,
            passenger: false,
            precise: false,
        })
        .collect();
    let first = seen[0];
    let mut t = Tracker::new(
        first.position,
        first.velocity,
        first.on_ground,
        (tracker::angle(first.yaw), tracker::angle(first.pitch)),
        tracker::angle(first.head_yaw),
        interval,
        track_deltas,
    );
    let mut spawn = Vec::new();
    t.spawn(id, &uuid, ty, 0, &mut spawn);
    let mut frames = Vec::new();
    for (s, c) in seen.iter().zip(&changes) {
        let mut out = Vec::new();
        t.tick(id, s, c.as_slice(), &ids, &mut out);
        frames.push(crate::bytes(env, out));
    }
    Ok((crate::bytes(env, spawn), frames))
}
