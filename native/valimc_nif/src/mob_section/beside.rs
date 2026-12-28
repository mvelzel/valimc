//! Which places have a mob near them (VMC-100): what rests asks each tick.

use super::*;
use valimc_core::mobs::section::{chunk_of, section_of};

/// Of `places`, those a mob of one of `sections` stands less than `reach` from
/// along each axis (at most a section's width), in order.
#[rustler::nif]
fn mob_sections_beside(
    sections: Vec<ResourceArc<MobSectionRes>>,
    places: Vec<Vec3>,
    reach: f64,
) -> NifResult<Vec<bool>> {
    let guards = sections
        .iter()
        .map(|s| read(s))
        .collect::<NifResult<Vec<_>>>()?;
    let by_key: std::collections::HashMap<_, _> = guards
        .iter()
        .map(|inner| (inner.section.section, &inner.section))
        .collect();
    let near = |&(x, y, z): &Vec3| {
        let at = [x, y, z];
        let (sx, sz) = section_of(chunk_of(at));
        let around = (sx - 1..=sx + 1).flat_map(|x| (sz - 1..=sz + 1).map(move |z| (x, z)));
        around
            .filter_map(|key| by_key.get(&key))
            .any(|section| section.beside(at, reach))
    };
    Ok(places.iter().map(near).collect())
}
