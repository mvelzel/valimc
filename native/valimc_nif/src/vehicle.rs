//! What every vehicle a player rides shares, for Elixir (VMC-046a2): the
//! check of a driver's move, the places riders get off to
//! (`valimc_core::physics::vehicle`), and a section's vehicles that are not
//! mobs with their seats (`valimc_core::mobs::riding`).

use crate::mob_section::{self as ms, MobSectionRes};
use crate::physics::{ExtraT, Vec3, extra, facts, ok, t3, unreadable, v3, view};
use crate::player::path_t;
use rustler::{Atom, Encoder, Env, NifMap, NifResult, ResourceArc, Term};
use valimc_core::mobs::kinds::interact::{Interaction, Request};
use valimc_core::mobs::living::{body as living_body, mob as living_mob};
use valimc_core::mobs::model::{Driven as DrivenMob, NativeMob, Seated};
use valimc_core::mobs::riding::{self, Mount, Trail};
use valimc_core::physics::item::ItemFault;
use valimc_core::physics::mob::Drive;
use valimc_core::physics::vehicle::{self, Driven, Rider, Verdict, World};

mod atoms {
    rustler::atoms! { ok, error, limit, too_fast, wrong, moved, missing, gone, top, strider }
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
        ItemFault::Limit => (atoms::error(), atoms::limit()).encode(env),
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
        Ok(Verdict::Moved { path, rests, .. }) => {
            let path: Vec<_> = path.iter().map(path_t).collect();
            ok(env, (atoms::moved(), path, rests))
        }
        Err(f) => fault(env, f),
    })
}

/// Where `rider` gets off a vehicle of `size` at `position`: `way` is `:boat`,
/// `:gone` for one that is not there any more, `:top` for a mob, `{x, z}`,
/// the way a minecart faces, `{:beside, yaw, right}`, how a horse faces and
/// whether its rider is right-handed, `{:around, yaw}`, how another animal
/// faces, or `:strider`. `{:ok, {place, pose}}`, `pose` the index of the
/// height it stands with, nil when it keeps its own.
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
    let place = if vehicle::in_portal(&world, at) {
        vehicle::stranded(&world, at[1], &rider).map(|p| (p, None))
    } else if let Ok((x, z)) = way.decode::<(i32, i32)>() {
        vehicle::cart_exit(&world, size.1, at, [x, z], &rider)
    } else if let Ok((_, yaw)) = way.decode::<(Atom, f64)>() {
        vehicle::animal_exit(&world, size, at, yaw as f32, &rider)
    } else if let Ok((_, yaw, right)) = way.decode::<(Atom, f64, bool)>() {
        vehicle::beside_exit(&world, size.0, size.1, at, (yaw as f32, right), &rider)
    } else {
        match way.decode::<Atom>()? {
            w if w == atoms::gone() => vehicle::stranded(&world, at[1], &rider).map(|p| (p, None)),
            w if w == atoms::top() => {
                let top = vehicle::body(size.0, size.1, at).max[1];
                Ok(([at[0], top, at[2]], None))
            }
            w if w == atoms::strider() => vehicle::strider_exit(&world, size, at, &rider),
            _ => vehicle::boat_exit(&world, size.0, size.1, at, &rider),
        }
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
    velocity: Vec3,
    tick: i64,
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
                    holds: [0; 2],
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
                trail: Trail::new(m.tick, v3(m.position), v3(m.velocity)),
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
            .map(|(i, Seated { uuid: u, id: p, .. })| {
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

/// Mob `id` gets off the mount or the mob it rides, put down at `to`: as
/// `mob_section_board`.
#[rustler::nif]
fn mob_section_alight<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    to: Vec3,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let mut inner = ms::owned(env, &res)?;
    let done = riding::alight(&mut inner.section, id, v3(to));
    changed(env, done, || {
        ms::placed(env, &rules, &mut inner.section, id, false)
    })
}

/// Mob `id` turns into the mob `uuid`, which its owner puts in its place: its
/// first passenger waits for that one (`riding::hand_over`). As
/// `mob_section_board`, of the passenger.
#[rustler::nif]
fn mob_section_hand_over<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    uuid: rustler::Binary<'a>,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let uuid = self::uuid(&uuid)?;
    let mut inner = ms::owned(env, &res)?;
    let rider = riding::hand_over(&mut inner.section, id, uuid);
    changed(env, rider.is_some(), || {
        ms::placed(env, &rules, &mut inner.section, rider.unwrap_or(id), false)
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

// ## Players on mobs (VMC-046c2)

/// The moves a driven mob keeps until its tick.
const MOVES: usize = 64;

/// Player `uuid` of network id `player` gets on mob `id`
/// (`riding::seat_player`): as `mob_section_board`.
#[rustler::nif]
fn mob_section_seat<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    (player, entity_id): (rustler::Binary<'a>, i32),
    force: bool,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let player = Seated {
        uuid: uuid(&player)?,
        id: entity_id,
        player: true,
        holds: [0; 2],
    };
    let mut inner = ms::owned(env, &res)?;
    let done = riding::seat_player(&rules, &mut inner.section, id, player, force);
    changed(env, done, || {
        ms::placed(env, &rules, &mut inner.section, id, false)
    })
}

/// Player `player` on mob `id` holds items `main` and `off` now (0: none),
/// which some mobs go by (`Riding::driver_holds`): as `mob_section_board`.
#[rustler::nif]
fn mob_section_hold<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    player: rustler::Binary<'a>,
    (main, off): (i32, i32),
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let player = uuid(&player)?;
    let mut inner = ms::owned(env, &res)?;
    let done = riding::hold(&mut inner.section, id, &player, [main, off]);
    changed(env, done, || {
        ms::placed(env, &rules, &mut inner.section, id, false)
    })
}

/// Player `player`, who drives mob `id`, spurs it on with a stick
/// (`ItemSteerable.boost`): as `mob_section_board`.
#[rustler::nif]
fn mob_section_boost<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    player: rustler::Binary<'a>,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let kinds = crate::mob_facts::kinds()?;
    let player = uuid(&player)?;
    let mut inner = ms::owned(env, &res)?;
    let done = inner.section.get_mut(id).is_some_and(|slot| {
        let mob = &mut slot.mob;
        let kind = rules
            .of(&mob.body.entity_type)
            .and_then(|ty| kinds.kind(ty.id));
        mob.body.mob.riding.front_player() == Some(player)
            && kind.is_some_and(|k| k.drivable(&mob.body) && k.boost(mob))
    });
    changed(env, done, || {
        ms::placed(env, &rules, &mut inner.section, id, false)
    })
}

/// Player `player` gets off mob `id`: as `mob_section_board`.
#[rustler::nif]
fn mob_section_unseat<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    player: rustler::Binary<'a>,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let player = uuid(&player)?;
    let mut inner = ms::owned(env, &res)?;
    let done = riding::unseat_player(&rules, &mut inner.section, id, &player);
    changed(env, done, || {
        ms::placed(env, &rules, &mut inner.section, id, false)
    })
}

/// The mobs `ids` as their riders are told of them: `{:ok, [{id, position,
/// yaw, lava, effects, [{uuid, seat}]}]}`, `lava` whether it is in some,
/// `effects` its active ones (`{effect,
/// {ticks, amplifier, ambient, particles, icon}}`) and `seat` where each
/// player on it sits.
#[rustler::nif]
fn mob_section_seats<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    ids: Vec<i32>,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let inner = ms::owned(env, &res)?;
    let mut out = Vec::with_capacity(ids.len());
    for id in ids {
        let Some(slot) = inner.section.get(id) else {
            continue;
        };
        let Some(ty) = rules.of(&slot.mob.body.entity_type) else {
            continue;
        };
        let passengers = slot.mob.body.mob.riding.passengers.iter().enumerate();
        let seats: Vec<_> = passengers
            .filter(|(_, p)| p.player)
            .map(|(i, p)| {
                let seat = riding::player_seat(&rules, ty, &slot.mob, i);
                (crate::binary(env, &p.uuid), t3(seat))
            })
            .collect();
        let effects = slot.mob.body.mob.living.effects.0.iter();
        let effects: Vec<_> = effects
            .filter_map(|(effect, rungs)| {
                let r = rungs.first()?;
                let rung = (r.ticks, r.amplifier, r.ambient, r.particles, r.icon);
                Some((*effect, rung))
            })
            .collect();
        let at = t3(slot.mob.position);
        let lava = slot.mob.body.mob.motion.lava > 0.0;
        out.push((id, at, slot.mob.body.yaw, lava, effects, seats));
    }
    Ok(ok(env, out))
}

#[derive(NifMap)]
struct MoveT {
    position: Vec3,
    yaw: f64,
    pitch: f64,
    on_ground: bool,
    forward: bool,
}

/// `handleMoveVehicle` of mob `id` by `player`, who drives it: `{:ok,
/// verdict, {id, position, row}}`, `verdict` `:moved`, `:wrong` (it only
/// turned) or `:too_fast`; `{:error, :missing}` where that player does not
/// drive it. A move outside its section leaves its owner to move it on.
#[rustler::nif]
fn mob_section_drive<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    player: rustler::Binary<'a>,
    view_term: Term<'a>,
    to: MoveT,
    extra_t: ExtraT,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let kinds = crate::mob_facts::kinds()?;
    let player = uuid(&player)?;
    let mut inner = ms::owned(env, &res)?;
    let missing = || {
        let missing: (Atom, Atom) = (atoms::error(), atoms::missing());
        Ok(missing.encode(env))
    };
    let Some(slot) = inner.section.get_mut(id) else {
        return missing();
    };
    let mob = &mut slot.mob;
    let Some(ty) = rules.of(&mob.body.entity_type) else {
        return missing();
    };
    let riding = &mob.body.mob.riding;
    let drives = riding.front_player() == Some(player)
        && !riding.is_passenger()
        && kinds.kind(ty.id).is_some_and(|k| k.drivable(&mob.body));
    if !drives {
        return missing();
    }
    let step = rules
        .facts
        .attributes
        .id("minecraft:step_height")
        .map_or(0.0, |a| {
            living_mob::value(rules.living, rules.facts, ty, &mob.body.mob, a)
        });
    let [width, height, _] = living_body::dimensions(&rules, ty, &mob.body);
    let from = mob.position;
    let stuck = mob.body.mob.motion.stuck_multiplier;
    let driven = mob.body.mob.riding.driven.get_or_insert_with(|| {
        Box::new(DrivenMob {
            forward: false,
            first: from,
            moves: Vec::new(),
        })
    });
    driven.forward = to.forward;
    let v = Driven {
        position: from,
        width,
        height,
        velocity: [0.0; 3],
        on_ground: mob.body.on_ground,
        step: step as f32,
        stuck,
        first: driven.first,
    };
    let target = v3(to.position);
    let facts = facts()?;
    let view = view(view_term, facts, &vehicle::reach(&v, target))?;
    let e = extra(extra_t, [from[0], from[2]]);
    let world = World {
        source: &view,
        facts,
        border: e.border,
        solids: e.entities,
    };
    let turn = |mob: &mut NativeMob| {
        mob.body.yaw = to.yaw;
        mob.body.head_yaw = to.yaw;
        mob.body.pitch = to.pitch;
    };
    let verdict = match vehicle::drive(&world, &v, target) {
        Ok(Verdict::TooFast) => atoms::too_fast(),
        Ok(Verdict::Wrong) => {
            turn(mob);
            atoms::wrong()
        }
        Ok(Verdict::Moved {
            path,
            actual,
            rests,
        }) => {
            let driven = mob.body.mob.riding.driven.as_mut();
            if let Some(d) = driven.filter(|d| d.moves.len() < MOVES) {
                d.moves.push(Drive {
                    grounded: mob.body.on_ground,
                    from,
                    to: target,
                    path,
                    actual,
                    rests,
                    on_ground: to.on_ground,
                });
            }
            turn(mob);
            mob.position = target;
            mob.body.on_ground = to.on_ground;
            mob.body.velocity = [0.0; 3];
            mob.body.mob.motion.stuck_multiplier = [0.0; 3];
            atoms::moved()
        }
        Err(f) => return Ok(fault(env, f)),
    };
    drop(view);
    inner.section.relocate(id);
    let row = ms::placed(env, &rules, &mut inner.section, id, false)?;
    Ok((atoms::ok(), verdict, row).encode(env))
}

/// Mob `id` jumps as `player`, who drives it, charged it (`handleStartJump`):
/// `{:ok, {events, position, row}}`, or `{:error, :missing}`.
#[rustler::nif]
fn mob_section_jump<'a>(
    env: Env<'a>,
    res: ResourceArc<MobSectionRes>,
    id: i32,
    player: rustler::Binary<'a>,
) -> NifResult<Term<'a>> {
    let rules = ms::rules()?;
    let kinds = crate::mob_facts::kinds()?;
    let request = Request {
        item: None,
        infinite: false,
        player: Some(uuid(&player)?),
        feet: None,
        sneaking: false,
        height: 0.0,
        main: true,
    };
    let mut inner = ms::owned(env, &res)?;
    let events = inner.section.get_mut(id).and_then(|slot| {
        let ty = rules.of(&slot.mob.body.entity_type)?;
        kinds.kind(ty.id)?.jumps(&mut Interaction {
            rules: &rules,
            mob: &mut slot.mob,
            request: &request,
            loot: &mut |_, _| Vec::new(),
        })
    });
    let done = events.is_some();
    let events: Vec<_> = events.iter().flatten().map(|e| e.event(&rules)).collect();
    changed(env, done, || {
        let events = crate::mob_term::encode(env, &ms::events_value(&rules, &events))?;
        let row = ms::placed(env, &rules, &mut inner.section, id, false)?;
        Ok((events, row).encode(env))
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
        passengers: vec![Seated::mob([0; 16], 0); count.min(16)],
        trail: Trail::default(),
    };
    mount
        .type_seat(facts, index, id(&rider)?, 0.0)
        .map(t3)
        .ok_or(rustler::Error::BadArg)
}
