//! What a spawn egg makes (VMC-043f): a baby of a section's mob, bred with
//! itself on a turn over the group's level (its biome, its local
//! difficulty), and a record with an item's gifts put on it at once
//! (`valimc_core::mobs::patch`).

use crate::mob_section::{self as ms, MobSectionRes};
use crate::mob_term;
use crate::mob_tick::{self, MobWorldRes};
use rustler::{Encoder, Env, NifResult, ResourceArc, Term};
use valimc_core::mobs::ai::think;
use valimc_core::mobs::living::body;
use valimc_core::mobs::model::NativeMob;
use valimc_core::mobs::patch;
use valimc_core::mobs::random::LegacyRandom;
use valimc_core::mobs::record;
use valimc_core::physics::source::AirWhereUnreadable;

mod atoms {
    rustler::atoms! { ok, error, missing }
}

fn bad() -> rustler::Error {
    rustler::Error::BadArg
}

/// The baby mob `id` has from its type's spawn egg: `{:ok, record | nil,
/// random}`, its record where its parent stands and facing south, with a
/// blank uuid the owner replaces; nil where its type has none or it is
/// dead. `world` is the section's group's, `random` its level random.
#[rustler::nif]
fn mob_section_egg<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    world: ResourceArc<MobWorldRes>,
    random: i64,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let (level, sections) = {
        let w = world.inner.lock().map_err(|_| bad())?;
        // A group that never ticked has no level yet.
        let Some(level) = w.level.clone() else {
            return Ok((atoms::error(), atoms::missing()).encode(env));
        };
        (level, w.sections.clone())
    };
    let mut guard = ms::owned(env, &res)?;
    let inner = &mut *guard;
    let key = inner.section.section;
    let region = sections
        .iter()
        .find(|s| s.key == key)
        .map(|s| s.region.clone());
    let view = mob_tick::sync(&mut inner.resident, key, &sections)?;
    let section_env = ms::section_env(&rules, region.as_deref(), view, &level);
    let air = AirWhereUnreadable(view);
    let random = LegacyRandom::from_state(random as u64).ok_or_else(bad)?;
    let mut over = level.level(level.blocks(view, &air), &section_env, rules.facts, random)?;
    let Some(slot) = inner.section.get_mut(id) else {
        return Ok((atoms::error(), atoms::missing()).encode(env));
    };
    let mob = &mut slot.mob;
    let baby = if valimc_core::mobs::living::mob::alive(&mob.body.mob) {
        let ctx = ms::ctx(&rules)?;
        think::on_turn(&ctx, mob, &mut over, |t, kind| kind.egg_baby(t)).flatten()
    } else {
        None
    };
    let made = match baby {
        None => rustler::types::atom::nil().encode(env),
        Some(body) => {
            let baby = NativeMob {
                uuid: [0; 16],
                position: mob.position,
                hops: 0,
                body,
            };
            mob_term::encode(env, &record::record(&baby))?
        }
    };
    Ok((atoms::ok(), made, over.random.seed as i64).encode(env))
}

/// `patch` (`mobs::patch`) put on a mob's `record` at once: `{:ok, record}`.
#[rustler::nif]
fn mob_record_patch<'a>(env: Env<'a>, record: Term<'a>, given: Term<'a>) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let mut mob = match ms::restore(&mob_term::decode(record)?)? {
        Ok(mob) => mob,
        Err(reason) => return Ok((atoms::error(), reason).encode(env)),
    };
    let ty = rules.of(&mob.body.entity_type).ok_or_else(bad)?;
    let kind = crate::mob_facts::kinds()?.kind(ty.id);
    patch::apply(&rules, ty, kind, &mut mob.body, &mob_term::decode(given)?);
    Ok((atoms::ok(), mob_term::encode(env, &record::record(&mob))?).encode(env))
}

/// The width and height of the mob a `record` says, by its size and age
/// (`getDimensions`): `{:ok, {width, height}}`.
#[rustler::nif]
fn mob_record_size<'a>(env: Env<'a>, record: Term<'a>) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let mob = match ms::restore(&mob_term::decode(record)?)? {
        Ok(mob) => mob,
        Err(reason) => return Ok((atoms::error(), reason).encode(env)),
    };
    let ty = rules.of(&mob.body.entity_type).ok_or_else(bad)?;
    let [width, height, _] = body::dimensions(&rules, ty, &mob.body);
    Ok((atoms::ok(), (width, height)).encode(env))
}
