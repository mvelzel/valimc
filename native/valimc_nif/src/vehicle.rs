//! What every vehicle a player rides shares, for Elixir (VMC-046a2): the
//! check of a driver's move, the places riders get off to
//! (`valimc_core::physics::vehicle`), and a section's vehicles that are not
//! mobs with their seats (`valimc_core::mobs::riding`).

use crate::mob_section::{self as ms, MobSectionRes};
use crate::physics::{extra, facts, ok, t3, unreadable, v3, view, ExtraT, Vec3};
use crate::player::path_t;
use rustler::{Atom, Encoder, Env, NifMap, NifResult, ResourceArc, Term};
use valimc_core::mobs::riding::{self, Mount, Seated};
use valimc_core::physics::item::ItemFault;
use valimc_core::physics::vehicle::{self, Driven, Rider, Verdict, World};

mod atoms {
    rustler::atoms! { ok, error, limit, too_fast, wrong, moved, missing, gone }
}

#[derive(NifMap)]
struct DrivenT {
    position: Vec3,
    width: f64,
    height: f64,
    velocity: Vec3,
    on_ground: bool,
    step: f64,
    stuck: Vec3,
    first: Vec3,
}

#[derive(NifMap)]
struct RiderT {
    position: Vec3,
    width: f64,
    heights: Vec<f64>,
    yaw: f64,
}

fn fault<'a>(env: Env<'a>, fault: ItemFault) -> Term<'a> {
    match fault {
        ItemFault::Unreadable(p) => unreadable(env, valimc_core::physics::source::Unreadable(p)),
        ItemFault::Limit | ItemFault::Inside => (atoms::error(), atoms::limit()).encode(env),
    }
}

/// Whether the driver of a vehicle may have moved it to `target`
/// (`handleMoveVehicle`): `{:ok, :too_fast | :wrong | {:moved, paths,
/// rests}}`.
#[rustler::nif]
fn vehicle_drive<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    driven: DrivenT,
    target: Vec3,
    extra_t: ExtraT,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let v = Driven {
        position: v3(driven.position),
        width: driven.width,
        height: driven.height,
        velocity: v3(driven.velocity),
        on_ground: driven.on_ground,
        step: driven.step as f32,
        stuck: v3(driven.stuck),
        first: v3(driven.first),
    };
    let target = v3(target);
    let view = view(view_term, facts, &vehicle::reach(&v, target))?;
    let e = extra(extra_t, [v.position[0], v.position[2]]);
    let world = World {
        source: &view,
        facts,
        border: e.border,
        solids: e.entities,
    };
    Ok(match vehicle::drive(&world, &v, target) {
        Ok(Verdict::TooFast) => ok(env, atoms::too_fast()),
        Ok(Verdict::Wrong) => ok(env, atoms::wrong()),
        Ok(Verdict::Moved { path, rests }) => {
            let path: Vec<_> = path.iter().map(path_t).collect();
            ok(env, (atoms::moved(), path, rests))
        }
        Err(f) => fault(env, f),
    })
}

/// Where `rider` gets off a vehicle of `size` at `position`: `way` is `:boat`,
/// `:gone` for one that is not there any more, or `{x, z}`, the way a
/// minecart faces. `{:ok, {place, pose}}`, `pose` the index of the height it
/// stands with, nil when it keeps its own.
#[rustler::nif]
fn vehicle_exit<'a>(
    env: Env<'a>,
    view_term: Term<'a>,
    position: Vec3,
    size: (f64, f64),
    rider: RiderT,
    way: Term<'a>,
    extra_t: ExtraT,
) -> NifResult<Term<'a>> {
    let facts = facts()?;
    let at = v3(position);
    let rider = Rider {
        position: v3(rider.position),
        width: rider.width,
        heights: rider.heights,
        yaw: rider.yaw as f32,
    };
    let reach = vehicle::dismount_reach(size.0, size.1, at, &rider);
    let view = view(view_term, facts, &reach)?;
    let world = World {
        source: &view,
        facts,
        border: extra(extra_t, [at[0], at[2]]).border,
        solids: Vec::new(),
    };
    let place = if let Ok((x, z)) = way.decode::<(i32, i32)>() {
        vehicle::cart_exit(&world, size.1, at, [x, z], &rider)
    } else if way.decode::<Atom>()? == atoms::gone() {
        vehicle::stranded(&world, at[1], &rider).map(|p| (p, None))
    } else {
        vehicle::boat_exit(&world, size.0, size.1, at, &rider)
    };
    Ok(match place {
        Ok((p, pose)) => ok(env, (t3(p), pose)),
        Err(f) => fault(env, f),
    })
}

type SeatedT<'a> = (rustler::Binary<'a>, i32, bool);

#[derive(NifMap)]
struct MountT<'a> {
    id: i32,
    uuid: rustler::Binary<'a>,
    r#type: String,
    position: Vec3,
    yaw: f64,
    spin: f64,
    sunken: bool,
    ticks: bool,
    passengers: Vec<SeatedT<'a>>,
}

fn uuid(b: &rustler::Binary) -> NifResult<[u8; 16]> {
    b.as_slice().try_into().map_err(|_| rustler::Error::BadArg)
}

/// The section's vehicles that are not mobs, all of them, before its mobs
/// tick: `{:ok, [{id, [{uuid, id, seat}]}]}` for each with passengers, as
/// they are now, `seat` where a player sits (nil for a mob, which its own
/// tick seats).
#[rustler::nif]
fn mob_section_mounts<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    mounts: Vec<MountT<'a>>,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let mut given = Vec::with_capacity(mounts.len());
    for m in &mounts {
        let type_id = *rules
            .facts
            .entities
            .ids
            .get(m.r#type.as_str())
            .ok_or(rustler::Error::BadArg)?;
        let seated = m
            .passengers
            .iter()
            .map(|(u, id, player)| {
                Ok(Seated {
                    uuid: uuid(u)?,
                    id: *id,
                    player: *player,
                })
            })
            .collect::<NifResult<Vec<_>>>()?;
        given.push((
            m.id,
            Mount {
                uuid: uuid(&m.uuid)?,
                type_id,
                position: v3(m.position),
                yaw: m.yaw,
                spin: m.spin as f32,
                sunken: m.sunken,
                ticks: m.ticks,
                passengers: Vec::new(),
            },
            seated,
        ));
    }
    let mut inner = ms::owned(env, &res)?;
    let section = &mut inner.section;
    section.set_mounts(given);
    let mut out = Vec::new();
    for (id, mount) in section.mounts() {
        if mount.passengers.is_empty() {
            continue;
        }
        let seats: Vec<_> = mount
            .passengers
            .iter()
            .enumerate()
            .map(|(i, (u, p))| {
                let seat = (!section.contains(*p))
                    .then(|| mount.player_seat(rules.facts, i).map(t3))
                    .flatten();
                (crate::binary(env, u), *p, seat)
            })
            .collect();
        out.push((id, seats));
    }
    Ok(ok(env, out))
}

/// Mob `id` climbs into mount `vehicle` (`riding::board`), or onto the mob
/// `vehicle` (`riding::start_riding`); `force` as `/ride` does: `{:ok, {id,
/// position, row}}`, or `{:error, :missing}` when it does not.
#[rustler::nif]
fn mob_section_board<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    vehicle: i32,
    force: bool,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let mut inner = ms::owned(env, &res)?;
    let section = &mut inner.section;
    let done = section.contains(id)
        && if section.contains(vehicle) {
            riding::start_riding(&rules, section, id, vehicle, force)
        } else {
            riding::board(section, id, vehicle, force)
        };
    changed(env, done, || {
        ms::placed(env, &rules, &mut inner.section, id, false)
    })
}

/// Mob `id` gets off the mount it rides, put down at `to`, or off the mob it
/// rides where that one lets it off (nil): as `mob_section_board`.
#[rustler::nif]
fn mob_section_alight<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    to: Option<Vec3>,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let mut inner = ms::owned(env, &res)?;
    let done = match to {
        Some(to) => riding::alight(&mut inner.section, id, v3(to)),
        None => riding::stop_riding(&rules, &mut inner.section, id, false).is_some(),
    };
    changed(env, done, || {
        ms::placed(env, &rules, &mut inner.section, id, false)
    })
}

fn changed<'a>(
    env: Env<'a>,
    done: bool,
    row: impl FnOnce() -> NifResult<Term<'a>>,
) -> NifResult<Term<'a>> {
    Ok(if done {
        ok(env, row()?)
    } else {
        let missing: (Atom, Atom) = (atoms::error(), atoms::missing());
        missing.encode(env)
    })
}

/// Where a passenger of type `rider`, the `index`th of `count`, sits on a
/// vehicle of type `name` that is not a mob.
#[rustler::nif]
fn vehicle_seat(
    name: String,
    rider: String,
    position: Vec3,
    yaw: f64,
    (index, count): (usize, usize),
) -> NifResult<Vec3> {
    let facts = ms::rules()?.facts;
    let id = |name: &str| {
        let id = facts.entities.ids.get(name).copied();
        id.ok_or(rustler::Error::BadArg)
    };
    let type_id = id(&name)?;
    let mount = Mount {
        uuid: [0; 16],
        type_id,
        position: v3(position),
        yaw,
        spin: 0.0,
        sunken: false,
        ticks: false,
        passengers: vec![([0; 16], 0); count.min(16)],
    };
    mount
        .type_seat(facts, index, id(&rider)?, 0.0)
        .map(t3)
        .ok_or(rustler::Error::BadArg)
}
