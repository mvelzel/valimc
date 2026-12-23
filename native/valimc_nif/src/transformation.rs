//! A display's transformation for Elixir (VMC-051c3,
//! `valimc_core::transformation`). Each answers nil for one that is none.

use rustler::NifResult;
use valimc_core::transformation::{self, Quaternion};

type Q = (f64, f64, f64, f64);
type V = (f64, f64, f64);

fn four([x, y, z, w]: Quaternion) -> Q {
    (x as f64, y as f64, z as f64, w as f64)
}

fn three([x, y, z]: [f32; 3]) -> V {
    (x as f64, y as f64, z as f64)
}

fn finite(q: Quaternion) -> Option<Q> {
    q.iter().all(|v| v.is_finite()).then(|| four(q))
}

#[rustler::nif]
fn transformation_rotation((x, y, z, w): Q) -> Option<Q> {
    finite(transformation::normalized([
        x as f32, y as f32, z as f32, w as f32,
    ]))
}

#[rustler::nif]
fn transformation_about(angle: f64, (x, y, z): V) -> Option<Q> {
    finite(transformation::about(
        angle as f32,
        [x as f32, y as f32, z as f32],
    ))
}

#[rustler::nif]
fn transformation_parts(rows: Vec<f64>) -> NifResult<Option<(V, Q, V, Q)>> {
    let rows: Vec<f32> = rows.into_iter().map(|v| v as f32).collect();
    let rows: [f32; 16] = rows.try_into().map_err(|_| rustler::Error::BadArg)?;
    let parts = transformation::parts(&rows);
    Ok(parts.finite().then(|| {
        (
            three(parts.translation),
            four(parts.left),
            three(parts.scale),
            four(parts.right),
        )
    }))
}
