//! What the locator bar needs of a section's mobs (VMC-097g).

use super::*;

const RANGE: &str = "minecraft:waypoint_transmit_range";

/// The mobs whose own transmit range was changed, which alone may transmit a
/// waypoint (a living type's is 0): `[{id, base | nil, [{modifier id, amount,
/// operation}], [{effect id, amplifier}]}]`.
#[rustler::nif]
#[allow(clippy::type_complexity)]
fn mob_section_waypoints(
    res: ResourceArc<MobSectionRes>,
) -> NifResult<Vec<(i32, Option<f64>, Vec<(String, f64, i32)>, Vec<(i32, u8)>)>> {
    let inner = read(&res)?;
    Ok(inner
        .section
        .slots()
        .filter_map(|(id, slot)| {
            let mob = &slot.mob.body.mob;
            let own = mob.attributes.get(RANGE)?;
            let modifiers = own
                .modifiers
                .iter()
                .map(|m| (m.id.clone(), m.amount.as_f64(), m.operation))
                .collect();
            let effects = mob
                .living
                .effects
                .0
                .iter()
                .filter_map(|(id, rungs)| rungs.first().map(|r| (*id, r.amplifier)))
                .collect();
            Some((id, own.base, modifiers, effects))
        })
        .collect())
}
