//! A bell's block entity over its group's mob world (VMC-044e5): its ring
//! (`mob_world_bell_ring`) and its tick (`mob_world_bell_tick`) run
//! `valimc_core::mobs::village::bell` with the group's native mobs as the
//! living entities around it.
//!
//! The bell's state is its section's (`RegionData.bells`), passed in and
//! back out as `{last_search, ticks, shaking, resonating, resonation_ticks,
//! nearby}` with `nearby` nil or a list of uuids. Only villagers (which may
//! hear it) and raiders (which may glow) are cached: no other entity is
//! changed by a bell. A villager hearing it remembers the ring's game time;
//! a raider glowing takes Glowing in its own section, as an effect any
//! other source gives does.

use crate::mob_section as ms;
use crate::mob_tick::MobWorldRes;
use crate::spawn_world as sw;
use rustler::{Binary, Encoder, Env, NifResult, ResourceArc, Term};
use valimc_core::mobs::ai::brain::{Mem, MemValue, Remember};
use valimc_core::mobs::combat::Rules;
use valimc_core::mobs::living::body as living_body;
use valimc_core::mobs::living::mob as living_mob;
use valimc_core::mobs::model::Rung;
use valimc_core::mobs::sensing::Uuid;
use valimc_core::mobs::village::bell::{Bell, BellWorld, Near, GLOW_TICKS};
use valimc_core::physics::Aabb;

const VILLAGER: &str = "minecraft:villager";
const RAIDERS: &str = "minecraft:raiders";

/// The group's native sections, each locked once.
struct Group<'r> {
    rules: Rules<'static>,
    guards: Vec<std::sync::MutexGuard<'r, ms::Inner>>,
    glowing: i32,
}

impl Group<'_> {
    fn find(&self, uuid: &Uuid) -> Option<(usize, i32)> {
        self.guards
            .iter()
            .enumerate()
            .find_map(|(i, g)| g.section.id_of(uuid).map(|id| (i, id)))
    }

    /// Whether a mob of type `name` can be changed by a bell: a villager
    /// or a raider.
    fn matters(&self, name: &str) -> bool {
        name == VILLAGER || self.raider(name)
    }

    fn raider(&self, name: &str) -> bool {
        self.rules
            .of(name)
            .is_some_and(|ty| self.rules.facts.entity_tag(ty.id, RAIDERS))
    }
}

impl BellWorld for Group<'_> {
    fn living_in(&self, b: &Aabb) -> Vec<Uuid> {
        let mut out = Vec::new();
        for g in &self.guards {
            for (_, slot) in g.section.slots() {
                let m = &slot.mob;
                if !self.matters(&m.body.entity_type) {
                    continue;
                }
                let Some(ty) = self.rules.of(&m.body.entity_type) else {
                    continue;
                };
                let [x, y, z] = m.position;
                let bbox = self
                    .rules
                    .family(ty)
                    .bounding_box(&m.body, m.position)
                    .unwrap_or_else(|| {
                        let [w, h, _] = living_body::dimensions(&self.rules, ty, &m.body);
                        let (w, h) = (w / 2.0, h);
                        [x - w, y, z - w, x + w, y + h, z + w]
                    });
                let mine = Aabb::new([bbox[0], bbox[1], bbox[2]], [bbox[3], bbox[4], bbox[5]]);
                if mine.intersects(b) {
                    out.push(m.uuid);
                }
            }
        }
        out
    }

    fn near(&self, uuid: &Uuid) -> Option<Near> {
        let (i, id) = self.find(uuid)?;
        let m = &self.guards[i].section.get(id)?.mob;
        Some(Near {
            position: m.position,
            alive: living_mob::alive(&m.body.mob),
            raider: self.raider(&m.body.entity_type),
        })
    }

    fn hear(&mut self, uuid: &Uuid, time: i64) {
        let Some((i, id)) = self.find(uuid) else {
            return;
        };
        let Some(slot) = self.guards[i].section.peek_mut(id) else {
            return;
        };
        if slot.mob.body.entity_type != VILLAGER {
            return;
        }
        if let Some(state) = slot.mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
            Remember::set(Mem::HeardBellTime, MemValue::Int(time)).apply(state);
        }
    }

    fn glow(&mut self, uuid: &Uuid) {
        let Some((i, id)) = self.find(uuid) else {
            return;
        };
        let effect = self.glowing;
        let rules = self.rules;
        let Ok(kinds) = crate::mob_facts::kinds() else {
            return;
        };
        let Some(slot) = self.guards[i].section.get_mut(id) else {
            return;
        };
        let mob = &mut slot.mob;
        let Some(ty) = rules.of(&mob.body.entity_type) else {
            return;
        };
        let rung = Rung {
            ticks: GLOW_TICKS,
            amplifier: 0,
            ambient: false,
            particles: true,
            icon: true,
        };
        if kinds.kind(ty.id).is_none_or(|kind| kind.affected(effect)) {
            living_mob::add_effect(rules.facts, ty.id, &mut mob.body.mob, effect, rung);
            living_mob::reconcile_max_health(rules.living, rules.facts, ty, &mut mob.body.mob);
        }
    }
}

type BellTerm<'a> = (i64, i32, bool, bool, i32, Option<Vec<Binary<'a>>>);

fn decode(term: Term) -> NifResult<Bell> {
    if term.is_atom() {
        return Ok(Bell::default());
    }
    let (last_search, ticks, shaking, resonating, resonation_ticks, nearby): BellTerm =
        term.decode()?;
    let nearby = match nearby {
        None => None,
        Some(list) => Some(
            list.iter()
                .map(|b| b.as_slice().try_into().map_err(|_| rustler::Error::BadArg))
                .collect::<NifResult<Vec<Uuid>>>()?,
        ),
    };
    Ok(Bell {
        last_search,
        ticks,
        shaking,
        resonating,
        resonation_ticks,
        nearby,
    })
}

fn encode<'a>(env: Env<'a>, bell: &Bell) -> Term<'a> {
    let nearby: Option<Vec<Term>> = bell.nearby.as_ref().map(|list| {
        list.iter()
            .map(|u| crate::binary(env, u).encode(env))
            .collect()
    });
    (
        bell.last_search,
        bell.ticks,
        bell.shaking,
        bell.resonating,
        bell.resonation_ticks,
        nearby,
    )
        .encode(env)
}

/// Runs `f` over the group of `world`.
fn with_group<R>(env: Env, world: &MobWorldRes, f: impl FnOnce(&mut Group) -> R) -> NifResult<R> {
    let inner = sw::owned_world(env, world)?;
    let natives: Vec<_> = inner
        .sections
        .iter()
        .filter_map(|s| s.native.clone())
        .collect();
    drop(inner);
    with_sections(&natives, f)
}

/// Runs `f` over the native sections `natives`.
fn with_sections<R>(
    natives: &[ResourceArc<ms::MobSectionRes>],
    f: impl FnOnce(&mut Group) -> R,
) -> NifResult<R> {
    let rules = ms::rules()?;
    let mut guards = Vec::with_capacity(natives.len());
    for n in natives {
        guards.push(ms::read(n)?);
    }
    let glowing = rules.living.effects.glowing;
    let mut group = Group {
        rules,
        guards,
        glowing,
    };
    Ok(f(&mut group))
}

/// `BellBlockEntity.triggerEvent(EVENT_BELL_RING)` of the bell at `{x, y,
/// z}` with state `bell` (nil before its first ring) at game time `time`:
/// its new state.
#[rustler::nif]
fn mob_world_bell_ring<'a>(
    env: Env<'a>,
    world: ResourceArc<MobWorldRes>,
    bell: Term<'a>,
    pos: (i32, i32, i32),
    time: i64,
) -> NifResult<Term<'a>> {
    let mut bell = decode(bell)?;
    let pos = [pos.0, pos.1, pos.2];
    with_group(env, &world, |g| bell.ring(pos, time, g))?;
    Ok(encode(env, &bell))
}

/// `BellBlockEntity.serverTick` of the bell at `{x, y, z}`: `{bell,
/// resonates}`, `resonates` whether its resonance began (its sound).
#[rustler::nif]
fn mob_world_bell_tick<'a>(
    env: Env<'a>,
    world: ResourceArc<MobWorldRes>,
    bell: Term<'a>,
    pos: (i32, i32, i32),
) -> NifResult<Term<'a>> {
    let mut bell = decode(bell)?;
    let pos = [pos.0, pos.1, pos.2];
    let began = with_group(env, &world, |g| bell.tick(pos, g))?;
    Ok((encode(env, &bell), began).encode(env))
}

/// `mob_world_bell_ring/4` over one native section's mobs (an oracle's
/// scene, `check_village.exs`).
#[cfg(feature = "parity")]
#[rustler::nif]
fn mob_section_bell_ring<'a>(
    env: Env<'a>,
    section: ResourceArc<ms::MobSectionRes>,
    bell: Term<'a>,
    pos: (i32, i32, i32),
    time: i64,
) -> NifResult<Term<'a>> {
    drop(ms::owned(env, &section)?);
    let mut bell = decode(bell)?;
    let pos = [pos.0, pos.1, pos.2];
    with_sections(&[section], |g| bell.ring(pos, time, g))?;
    Ok(encode(env, &bell))
}

/// `mob_world_bell_tick/3` over one native section's mobs (an oracle's
/// scene, `check_raids.exs`'s bell resonance).
#[cfg(feature = "parity")]
#[rustler::nif]
fn mob_section_bell_tick<'a>(
    env: Env<'a>,
    section: ResourceArc<ms::MobSectionRes>,
    bell: Term<'a>,
    pos: (i32, i32, i32),
) -> NifResult<Term<'a>> {
    drop(ms::owned(env, &section)?);
    let mut bell = decode(bell)?;
    let pos = [pos.0, pos.1, pos.2];
    let began = with_sections(&[section], |g| bell.tick(pos, g))?;
    Ok((encode(env, &bell), began).encode(env))
}
