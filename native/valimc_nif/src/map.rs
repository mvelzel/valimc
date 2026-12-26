//! What maps draw (VMC-051d1, `valimc_core::map`), over published chunk
//! snapshots: called by the shard that owns the map, on a dirty scheduler.

use crate::atoms;
use crate::facts::{FLAGS, MAP};
use crate::snapshot::Snapshot;
use rustler::{Atom, Binary, Env, NewBinary, NifTuple};
use std::collections::HashMap;
use valimc_core::map::{self, Drawing, PIXELS};

/// `{centre_x, centre_z, scale, offset_x, offset_z, step, ceiling, min_y}`.
#[derive(NifTuple)]
struct Holder {
    x: i32,
    z: i32,
    scale: i32,
    dx: i32,
    dz: i32,
    step: i32,
    ceiling: bool,
    min_y: i32,
}

type Rectangle = (u8, u8, u8, u8);

/// A map's colours and the rectangle of them that changed.
type Redrawn<'a> = (Binary<'a>, Rectangle);

/// One tick of `holder` on the map `colours`: `{changed, passed}`, `changed`
/// the new colours and their changed rectangle (`{min_x, min_y, max_x,
/// max_y}`) or nil, `passed` which of `markers` (block columns) it drew over.
#[rustler::nif(schedule = "DirtyCpu")]
fn map_draw<'a>(
    env: Env<'a>,
    colours: Binary<'a>,
    snapshots: Vec<&'a Snapshot>,
    holder: Holder,
    markers: Vec<(i32, i32)>,
) -> Result<(Option<Redrawn<'a>>, Vec<usize>), Atom> {
    let flags = FLAGS.get().ok_or(atoms::flags_missing())?;
    let facts = MAP.get().ok_or(atoms::flags_missing())?;
    if !matches!(holder.scale, 1 | 2 | 4 | 8 | 16) {
        return Err(atoms::invalid_state());
    }
    let mut out = NewBinary::new(env, PIXELS);
    if colours.len() != PIXELS {
        return Err(atoms::invalid_state());
    }
    out.as_mut_slice().copy_from_slice(&colours);
    let cells: &mut [u8; PIXELS] = out
        .as_mut_slice()
        .try_into()
        .map_err(|_| atoms::invalid_state())?;
    let chunks: HashMap<(i32, i32), &Snapshot> =
        snapshots.iter().map(|s| (s.0.chunk, *s)).collect();
    let mut passed = vec![false; markers.len()];
    let changed = map::draw(
        cells,
        &Drawing {
            centre: (holder.x, holder.z),
            scale: holder.scale,
            offset: (holder.dx, holder.dz),
            step: holder.step,
            ceiling: holder.ceiling,
            min_y: holder.min_y,
        },
        flags,
        facts,
        |chunk| {
            chunks.get(&chunk).map(|s| map::Chunk {
                sections: &s.0.sections,
                seen: &s.0.seen,
            })
        },
        |x, z| {
            for (marker, passed) in markers.iter().zip(&mut passed) {
                *passed |= *marker == (x, z);
            }
        },
    );
    let passed = (0..markers.len()).filter(|&i| passed[i]).collect();
    let changed = changed.map(|c| (out.into(), (c.min.0, c.min.1, c.max.0, c.max.1)));
    Ok((changed, passed))
}
