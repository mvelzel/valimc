//! Which places have a mob near them (VMC-100): what rests asks each tick.

use super::*;

/// Of `places`, those a mob of one of `sections` stands less than `reach` from
/// along each axis, in order.
#[rustler::nif]
fn mob_sections_beside(
    sections: Vec<ResourceArc<MobSectionRes>>,
    places: Vec<Vec3>,
    reach: f64,
) -> NifResult<Vec<bool>> {
    let mut beside = vec![false; places.len()];
    for section in &sections {
        let inner = read(section)?;
        for (met, &(x, y, z)) in beside.iter_mut().zip(&places) {
            *met = *met || inner.section.beside([x, y, z], reach);
        }
    }
    Ok(beside)
}
