//! Climate at a block (VMC-077e): `Biome.getTemperature`, a pure function for
//! readers of the biomes region owners publish beside their snapshots.

use crate::atoms;
use rustler::Atom;
use valimc_core::ease::Ease;
use valimc_core::worldgen::surface::{self, BiomeClimate};

/// How far a value is on its way from one keyframe to the next at `alpha` of
/// the time (VMC-053r8), by an ease's name or `cubic_bezier` and its points.
#[rustler::nif]
fn ease(name: String, points: Vec<f64>, alpha: f64) -> Result<f64, Atom> {
    let ease = match points[..] {
        [x1, y1, x2, y2] => Some(Ease::Bezier([x1, y1, x2, y2].map(|p| p as f32))),
        _ => Ease::named(&name),
    };
    let ease = ease.ok_or(atoms::unknown_ease())?;
    Ok(f64::from(ease.apply(alpha as f32)))
}

/// `Biome.getTemperature` at a block, for a biome of base `temperature`
/// (`frozen`: its `temperature_modifier`) under a generator with `sea_level`.
#[rustler::nif]
fn biome_temperature(
    temperature: f64,
    frozen: bool,
    x: i32,
    y: i32,
    z: i32,
    sea_level: i32,
) -> (Atom, f64) {
    let climate = BiomeClimate {
        temperature: temperature as f32,
        frozen,
    };
    let value = surface::temperature(&climate, x, y, z, sea_level);
    (atoms::ok(), value as f64)
}
