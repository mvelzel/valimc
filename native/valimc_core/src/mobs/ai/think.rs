//! A native mob's AI part of its tick (VMC-081d), ported from `Valimc.AI`:
//! the mind a mob of a thinking type gets (`mind_state`, `ensure`), what
//! others sense of it (`sensed`, `resensed`, `resense_state`), its think
//! before the kernel moves it (`think`: `think_one`, with `finalizeSpawn`
//! first), the move's splash (`move_sounds`), its settle after the move
//! (`settle`: swim and step sounds, its family's `aiStep` and `tick` after
//! their supers, looting, the body rotation control, the control flags) and
//! the changes one mob makes to another (`other`, `change_other`).
//!
//! The section runs these per mob in id order around the kernel's move, as
//! `MobTicks` does. A change one mob makes to another (an alert, a
//! breeding's partner, a family's change of another's own state or mind)
//! applies directly to the other mob, which the section's table holds: a
//! mob later in order thinks with it, as the Elixir applies it at that
//! mob's think; one earlier has it from now, where the Elixir applies it
//! after the last mob (`AI.finish`). Nothing reads an earlier mob's body
//! between the two, and what does (a hit landing on it) commutes with these
//! changes (a target, an age and love, a family's own state), so both give
//! the same bodies. Its sensed row changes at once in both.

use super::Extra;
use super::Opaque;
use super::brain::{Reaction, Remember};
use super::control::look;
use super::effect::Effect;
use super::fmath::{self, emax, f};
use super::goals::neutral;
use super::leash;
use super::mind::MindState;
use super::navigation::{self, Navigation};
use super::random_pos;
use super::resize;
use super::selector::{self, Which};
use super::turn::{Nature, Outside, Turn};
use crate::mobs::combat::Rules;
use crate::mobs::facts::ai::AiMob;
use crate::mobs::kinds::{self, Kind, Registry};
use crate::mobs::level::Level;
use crate::mobs::living::body as living_body;
use crate::mobs::living::mob::{self as living_mob, Type};
use crate::mobs::model::{Control, Mind, NativeMob, Slot};
use crate::mobs::patch;
use crate::mobs::random::LegacyRandom;
use crate::mobs::sensing::{
    GameMode, Kind as RefKind, Ref, SensedMob, SensedPlayer, Sensing, Uuid,
};
use crate::mobs::vitals;
use crate::path::{Evaluator, PathFacts};
use std::sync::{Arc, LazyLock};

/// What the AI part of a tick reads beside the level and the sensing: the
/// living rules (their `families` the registry), the families and the
/// path facts.
#[derive(Clone, Copy)]
pub struct Ctx<'a> {
    pub rules: &'a Rules<'a>,
    pub kinds: &'a Registry,
    pub paths: &'a PathFacts,
}

impl<'a> Ctx<'a> {
    fn ty(&self, mob: &NativeMob) -> Option<Type<'a>> {
        Type::of(self.rules.facts, &mob.body.entity_type)
    }
}

/// AI facts for a family's type that has none (a turn still needs some).
static BLANK: LazyLock<AiMob> = LazyLock::new(|| AiMob {
    max_head_y_rot: 75.0,
    max_head_x_rot: 40.0,
    head_rot_speed: 10.0,
    ambient_sound: None,
    ambient_interval: 80,
    volume: 1.0,
    step: Default::default(),
    monster: false,
    malus: Vec::new(),
    goals: Vec::new(),
    targets: Vec::new(),
});

/// A live mind: a mind that thought (`%Mind{}`).
pub fn live(mob: &NativeMob) -> bool {
    mob.body.mob.ai.as_ref().is_some_and(|m| m.state.is_some())
}

// ## Minds

/// `AI.mind/5` without a brain: a fresh mind's selectors and navigation (a
/// `FloatGoal` makes a ground or flying navigation float).
pub fn mind_state(
    kind: &dyn Kind,
    facts: &crate::mobs::facts::MobFacts,
    type_id: u16,
) -> MindState {
    let (goals, targets, floats) = kinds::selectors(kind, facts, type_id);
    MindState::new(goals, targets, navigator(&kind.navigation(type_id), floats))
}

/// A fresh navigation of `spec`; `floats`: a `FloatGoal` makes it float.
pub fn navigator(spec: &kinds::NavSpec, floats: bool) -> Navigation {
    let mut nav = Navigation::new(spec.kind, spec.breaching);
    nav.climber = spec.climber;
    if spec.frog {
        nav.evaluator = Evaluator::Frog;
    }
    nav.can_open_doors = spec.can_open_doors;
    nav.can_float = spec.can_float;
    nav.can_walk_over_fences = spec.can_walk_over_fences;
    nav.flat = spec.flat;
    nav.dry = spec.dry;
    if let Some(length) = spec.required_length {
        nav.required_length = length as f64;
    }
    if floats
        && matches!(
            spec.kind,
            navigation::NavKind::Ground | navigation::NavKind::Fly
        )
    {
        nav.can_float = true;
    }
    nav
}

/// `AI.ensure/2` outside a level: `ensure_in` without the start a brain
/// mob's constructor makes in a world (a villager's schedule).
pub fn ensure(ctx: &Ctx, mob: &mut NativeMob) {
    ensure_in(ctx, mob, None);
}

/// `AI.ensure/2`: a mob of a thinking type thinks with a mind, its random
/// the record's (else one seeded from its uuid). A brain mob's brain is made
/// for its body's data, its sensors' countdowns drawn from that random, and
/// gets its saved memories back; made in a level, it starts as its
/// constructor does (`started/1`).
pub fn ensure_in<'w>(ctx: &Ctx<'w>, mob: &mut NativeMob, level: Option<&mut Level<'w>>) {
    if live(mob) {
        return;
    }
    let Some(ty) = ctx.ty(mob) else { return };
    let Some(kind) = ctx.kinds.kind(ty.id) else {
        return;
    };
    let facts = ctx.rules.facts;
    if facts.ai.mob(ty.id).is_none() {
        return;
    }
    let mut state = mind_state(kind, facts, ty.id);
    let uuid = mob.uuid;
    let data = mob.body.data.clone();
    let mind = mob.body.mob.ai.get_or_insert_with(|| Mind {
        random: LegacyRandom::from_uuid(&uuid),
        memories: None,
        state: None,
    });
    let family = kind.brain();
    if let Some(family) = family {
        let mut brain = family.brain(facts, &uuid, &data, &mut mind.random);
        if let Some(kept) = &mind.memories {
            brain.memories = super::brain::restore_memories(kept);
        }
        state.brain = Some(Box::new(brain));
    }
    mind.state = Some(Box::new(state));
    if let (Some(family), Some(level)) = (family, level) {
        let ai = facts.ai.mob(ty.id).unwrap_or(&BLANK);
        let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
        let mut sensing = Sensing::new(Arc::default(), Vec::new(), Vec::new());
        let mut t = Turn::new(
            mob,
            0,
            Nature {
                type_id: ty.id,
                facts: ai,
                dimensions: dims,
                hooks: kind,
            },
            level,
            &mut sensing,
            ctx.paths,
        );
        t.ctx = Some(*ctx);
        family.started(&mut t);
    }
}

/// Runs `f` on a turn of `mob` over `level` outside a tick (a mob that
/// finishes its spawn as it is made: a natural spawn's pack, a bucket's
/// release), with its family; its mind is made first and kept. None for a
/// type without a family.
pub fn on_turn<'w, R>(
    ctx: &Ctx<'w>,
    mob: &mut NativeMob,
    level: &mut Level<'w>,
    f: impl FnOnce(&mut Turn<'_, 'w>, &'w dyn Kind) -> R,
) -> Option<R> {
    ensure(ctx, mob);
    let ty = ctx.ty(mob)?;
    let kind = ctx.kinds.kind(ty.id)?;
    let ai = ctx.rules.facts.ai.mob(ty.id).unwrap_or(&BLANK);
    let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
    let mut sensing = Sensing::new(Arc::default(), Vec::new(), Vec::new());
    let mut t = Turn::new(
        mob,
        0,
        Nature {
            type_id: ty.id,
            facts: ai,
            dimensions: dims,
            hooks: kind,
        },
        level,
        &mut sensing,
        ctx.paths,
    );
    t.ctx = Some(*ctx);
    Some(f(&mut t, kind))
}

// ## Sensing

fn running_panic(mob: &NativeMob) -> bool {
    mob.body
        .mob
        .ai
        .as_ref()
        .and_then(|m| m.state.as_ref())
        .is_some_and(|s| {
            s.goals.panics()
                || s.brain
                    .as_ref()
                    .is_some_and(|b| b.memories.has(super::brain::Mem::IsPanicking))
        })
}

/// `AI.sensed/1`: what others read of mob `id` of the section.
pub fn sensed(ctx: &Ctx, id: i32, mob: &NativeMob) -> Option<SensedMob<Extra>> {
    let ty = ctx.ty(mob)?;
    let kind = ctx.kinds.kind(ty.id);
    let body = &mob.body;
    let [width, height, eye] = living_body::dimensions(ctx.rules, ty, body);
    let animal = kind.is_some_and(|k| k.animal());
    let state = mob.body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
    let brain = state.and_then(|s| s.brain.as_deref());
    let own_box = ctx
        .rules
        .family(ty)
        .bounding_box(body, mob.position)
        .map(|b| crate::physics::Aabb::new([b[0], b[1], b[2]], [b[3], b[4], b[5]]));
    // `isInvulnerable`.
    let invulnerable = body.mob.living.health.shield > 0 || ctx.rules.family(ty).invulnerable(body);
    Some(SensedMob {
        uuid: mob.uuid,
        id,
        type_id: ty.id,
        position: mob.position,
        yaw: body.yaw as f32,
        head_yaw: body.head_yaw as f32,
        pitch: body.pitch as f32,
        eye,
        width,
        height,
        own_box,
        alive: living_mob::alive(&body.mob),
        recent_mob_hurt: false,
        baby: kind
            .and_then(|k| k.young(body))
            .unwrap_or_else(|| body.data.baby().unwrap_or(false)),
        huntable: body.data.get("cannot_be_hunted").and_then(|v| v.as_bool()) != Some(true),
        target: state.and_then(|s| s.target),
        in_love: if animal {
            body.data.in_love().unwrap_or(0) as i32
        } else {
            0
        },
        age: if animal {
            body.data.age().unwrap_or(0) as i32
        } else {
            0
        },
        in_water: body.mob.motion.water > 0.0,
        riding: body.mob.riding.vehicle_id.is_some(),
        invulnerable: invulnerable || kind.is_some_and(|k| k.hidden(body)),
        unseen: kind.is_some_and(|k| k.unseen(body)),
        killed_by: body.mob.hurt_by_player,
        panicking: running_panic(mob),
        invisible: body
            .mob
            .living
            .effects
            .get(ctx.rules.living.effects.invisibility)
            .is_some(),
        armor_cover: f64::from(
            f32::from(
                [Slot::Head, Slot::Chest, Slot::Legs, Slot::Feet]
                    .iter()
                    .filter(|&&s| body.mob.equipment.get(s).is_some())
                    .count() as u8,
            ) / 4.0,
        ),
        vehicle: body.mob.riding.vehicle,
        rider: body.mob.riding.passengers.first().map(|p| p.uuid),
        movement: movement(body),
        driven: driven(body),
        extra: Extra {
            invulnerable,
            data: (kind.is_some_and(|k| k.sensed_data()) || brain.is_some())
                .then(|| body.data.clone()),
            own: own_sensed(ctx, kind, mob),
            memories: brain.and_then(super::brain::shared_value),
            path_step: brain
                .and(state)
                .and_then(|s| path_step(s.navigation.path.as_ref())),
            start: Some(super::Start {
                bbox: own_box.unwrap_or_else(|| {
                    let half = width / 2.0;
                    let [x, y, z] = mob.position;
                    crate::physics::Aabb::new(
                        [x - half, y, z - half],
                        [x + half, y + height, z + half],
                    )
                }),
                alive: living_mob::alive(&body.mob),
                sleeping: sleeping(body),
            }),
            raider: kind
                .is_some_and(|k| k.raider())
                .then(|| super::RaiderSense::of(mob)),
        },
    })
}

/// `getHolderMovement` of a mob no player drives.
fn movement(body: &crate::mobs::model::Body) -> [f64; 3] {
    if body.mob.no_ai {
        [0.0; 3]
    } else {
        body.velocity
    }
}

/// Whether a player drives it.
fn driven(body: &crate::mobs::model::Body) -> bool {
    body.mob.riding.driven.is_some() && !body.mob.no_ai
}

/// Whether a body lies in a bed (`data.sleeping`).
fn sleeping(body: &crate::mobs::model::Body) -> bool {
    body.data.get("sleeping").is_some_and(|v| !v.is_nil())
}

/// Where a path leads now: the node before its next and its next.
fn path_step(path: Option<&super::paths::NavPath>) -> Option<([i32; 3], [i32; 3])> {
    let p = path?;
    (p.index > 0 && p.index < p.nodes.len()).then(|| (p.nodes[p.index - 1], p.nodes[p.index]))
}

/// `AI.resense_entry/3`: a mob sensed again after it moved (its place,
/// rotations, life and target, and its own state).
pub fn resensed(ctx: &Ctx, mob: &NativeMob, sensing: &mut Sensing<Extra>) {
    let target = mob
        .body
        .mob
        .ai
        .as_ref()
        .and_then(|m| m.state.as_ref())
        .and_then(|s| s.target);
    let position = mob.position;
    let (yaw, pitch) = (mob.body.yaw as f32, mob.body.pitch as f32);
    let alive = living_mob::alive(&mob.body.mob);
    let (movement, driven) = (movement(&mob.body), driven(&mob.body));
    sensing.resense(&mob.uuid, |row| {
        row.position = position;
        row.movement = movement;
        row.driven = driven;
        row.yaw = yaw;
        row.pitch = pitch;
        row.alive = alive;
        row.recent_mob_hurt = false;
        row.target = target;
    });
    resense_state(ctx, mob, sensing);
}

/// What others read of a mob's own fields (`own`), for a family whose
/// others read them (`Kind::sensed_own`).
fn own_sensed(
    ctx: &Ctx,
    kind: Option<&dyn Kind>,
    mob: &NativeMob,
) -> Option<Box<dyn super::Opaque>> {
    kind.filter(|k| k.sensed_own())?
        .own_sensed(ctx.rules.facts, mob)
}

/// `sensed_state/1`: what others sense of its own state (an animal's love,
/// age and data; a family's own fields others read; a brain mob's data and
/// shared memories).
pub fn resense_state(ctx: &Ctx, mob: &NativeMob, sensing: &mut Sensing<Extra>) {
    let Some(ty) = ctx.ty(mob) else { return };
    let Some(kind) = ctx.kinds.kind(ty.id) else {
        return;
    };
    if kind.sensed_own() {
        let own = own_sensed(ctx, Some(kind), mob);
        // It may have sat down (a camel).
        let [width, height, eye] = living_body::dimensions(ctx.rules, ty, &mob.body);
        sensing.resense(&mob.uuid, |row| {
            (row.width, row.height, row.eye) = (width, height, eye);
            if row.extra.own != own {
                row.extra.own = own;
            }
        });
    }
    if kind.raider() {
        let sense = super::RaiderSense::of(mob);
        sensing.resense(&mob.uuid, |row| row.extra.raider = Some(sense));
    }
    let animal = kind.animal();
    let sensed = kind.sensed_data();
    let brain = mob
        .body
        .mob
        .ai
        .as_ref()
        .and_then(|m| m.state.as_ref())
        .and_then(|s| s.brain.as_deref());
    if !sensed && brain.is_none() {
        return;
    }
    let data = &mob.body.data;
    sensing.resense(&mob.uuid, |row| {
        if animal {
            row.in_love = data.in_love().unwrap_or(0) as i32;
            row.age = data.age().unwrap_or(0) as i32;
        }
        if row.extra.data.as_ref() != Some(data) {
            row.extra.data = Some(data.clone());
        }
        if let Some(memories) = brain.and_then(super::brain::shared_value) {
            row.extra.memories = Some(memories);
        }
    });
}

// ## Changes to others

/// The mob an effect changes beside its maker (`other_change/2`).
pub fn other(effect: &Effect) -> Option<Uuid> {
    match effect {
        Effect::Alert { mob, .. } => Some(*mob),
        Effect::Bred(r) if r.kind == RefKind::Mob => Some(r.uuid),
        Effect::Hop(mob) => Some(*mob),
        Effect::Own { mob, .. } | Effect::Remote { mob, .. } => Some(*mob),
        _ => None,
    }
}

/// What another brain mob asks of the brain of mob `id` (`Effect::Brain`),
/// through its family; what it makes is its own, for its next think.
pub fn brain_change<'w>(
    ctx: &Ctx<'w>,
    mob: &mut NativeMob,
    id: i32,
    level: &mut Level<'w>,
    sensing: &mut Sensing<Extra>,
    change: &dyn Opaque,
) {
    let Some(ty) = ctx.ty(mob) else { return };
    let kinds: &'w Registry = ctx.kinds;
    let Some((kind, family)) = kinds.kind(ty.id).and_then(|k| Some((k, k.brain()?))) else {
        return;
    };
    let state = mob.body.mob.ai.as_ref().and_then(|m| m.state.as_ref());
    if !state.is_some_and(|s| s.brain.is_some()) {
        return;
    }
    let made = {
        let ai = level.facts.ai.mob(ty.id).unwrap_or(&BLANK);
        let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
        let mut t = Turn::new(
            mob,
            id,
            Nature {
                type_id: ty.id,
                facts: ai,
                dimensions: dims,
                hooks: kind,
            },
            level,
            sensing,
            ctx.paths,
        );
        t.ctx = Some(*ctx);
        family.brain_change(&mut t, change);
        std::mem::take(&mut t.effects)
    };
    reacted(mob, made);
    resense_state(ctx, mob, sensing);
}

/// What `effect` changes in mob `target` (network id `id`) of the section,
/// and in what others sense of it: an alert sets its target through its
/// type's `setTarget`, a breeding its partner's age and love, a family's
/// change its own state or mind. A mob without a live mind keeps an alert.
pub fn change_other<'w>(
    ctx: &Ctx<'w>,
    effect: &Effect,
    target: &mut NativeMob,
    id: i32,
    level: &mut Level<'w>,
    sensing: &mut Sensing<Extra>,
) {
    let Some(ty) = ctx.ty(target) else { return };
    let kinds: &'w Registry = ctx.kinds;
    let kind = kinds.kind(ty.id);
    match effect {
        Effect::Alert { target: to, .. } => {
            if !live(target) {
                return;
            }
            let Some(kind) = kind else {
                if let Some(s) = target.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
                    s.target = Some(*to);
                }
                return;
            };
            let facts = level.facts;
            let ai = facts.ai.mob(ty.id).unwrap_or(&BLANK);
            let dims = living_body::dimensions(ctx.rules, ty, &target.body);
            let mut t = Turn::new(
                target,
                id,
                Nature {
                    type_id: ty.id,
                    facts: ai,
                    dimensions: dims,
                    hooks: kind,
                },
                level,
                sensing,
                ctx.paths,
            );
            t.ctx = Some(*ctx);
            t.set_target(Some(*to));
        }
        Effect::Hop(_) => {
            let Some(kind) = kind.filter(|_| target.body.on_ground) else {
                return;
            };
            let ai = level.facts.ai.mob(ty.id).unwrap_or(&BLANK);
            let dims = living_body::dimensions(ctx.rules, ty, &target.body);
            let mut t = Turn::new(
                target,
                id,
                Nature {
                    type_id: ty.id,
                    facts: ai,
                    dimensions: dims,
                    hooks: kind,
                },
                level,
                sensing,
                ctx.paths,
            );
            super::control::jump::from_ground(&mut t);
        }
        Effect::Bred(_) => {
            crate::mobs::animals::bred(&mut target.body.data);
            resense_state(ctx, target, sensing);
        }
        Effect::Own { change, .. } => {
            if let Some(kind) = kind {
                kind.data_change(&mut target.body.data, change.as_ref());
            }
            if let (Some(kind), Some(state)) = (
                kind,
                target.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()),
            ) {
                kind.own_change(&mut state.own, change.as_ref());
            }
            resense_state(ctx, target, sensing);
        }
        // `**change`: the box is itself `Opaque`, and never what it holds.
        Effect::Remote { change, .. } if (**change).as_any().is::<neutral::Refresh>() => {
            let (Some(kind), Some(neutral::Refresh(range))) =
                (kind, (**change).as_any().downcast_ref().cloned())
            else {
                return;
            };
            if !live(target) {
                return;
            }
            let ai = level.facts.ai.mob(ty.id).unwrap_or(&BLANK);
            let dims = living_body::dimensions(ctx.rules, ty, &target.body);
            let mut t = Turn::new(
                target,
                id,
                Nature {
                    type_id: ty.id,
                    facts: ai,
                    dimensions: dims,
                    hooks: kind,
                },
                level,
                sensing,
                ctx.paths,
            );
            t.ctx = Some(*ctx);
            neutral::refresh(&mut t, range);
        }
        Effect::Remote { change, .. } => {
            let Some(state) = target.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) else {
                return;
            };
            if let Some(remember) = (**change).as_any().downcast_ref::<Remember>() {
                remember.apply(state);
            } else if let Some(kind) = kind {
                kind.remote_change(state, change.as_ref());
            }
        }
        _ => {}
    }
}

// ## Think

/// `think_one/3` of mob `id`: a pending `finalizeSpawn` first, then (for a
/// type with an AI, alive or of a family that ticks dying) its tick before
/// the move: `checkDespawn`'s idle reset, its family's `tick` start, the
/// base tick, its own air, its item in use, its family's `aiStep` start and
/// `serverAiStep` (not for a `NoAI` mob or while goals are off). A tick
/// start that converted or discarded it ends its tick there. Its jump and
/// lift go to its motion for the kernel. The effects it made, oldest first.
pub fn think<'t, 'w>(
    ctx: &Ctx<'w>,
    mob: &'t mut NativeMob,
    id: i32,
    level: &'t mut Level<'w>,
    sensing: &'t mut Sensing<Extra>,
    outside: Option<&'t mut (dyn Outside + 't)>,
    steer: Option<super::turn::Steer<'t>>,
) -> Vec<Effect> {
    let Some(ty) = ctx.ty(mob) else {
        return Vec::new();
    };
    let kinds: &'w Registry = ctx.kinds;
    let kind = kinds.kind(ty.id);
    // What its reactions made before the section thought comes first.
    let mut made = mob
        .body
        .mob
        .ai
        .as_mut()
        .and_then(|m| m.state.as_mut())
        .map(|s| std::mem::take(&mut s.reacted))
        .unwrap_or_default();
    made.extend(finalize(ctx, ty, kind, mob, id, level, sensing));
    let facts = level.facts;
    let (Some(kind), Some(ai), true) = (kind, facts.ai.mob(ty.id), live(mob)) else {
        // Nothing of its own: only what every living body's base tick does.
        let events = vitals::base_tick(ctx.rules, mob);
        made.extend(events.into_iter().map(Effect::Living));
        return made;
    };
    let alive = living_mob::alive(&mob.body.mob);
    if !(alive || kind.dying()) {
        // One killed since its last step takes none.
        let state = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut());
        if let Some(state) = state {
            state.stepping = false;
        }
        // A dead monster is still checked for despawning, and its `aiStep`
        // still counts its idle time (`Monster.updateNoActionTime`), through
        // its death animation.
        let led = mob.body.mob.leash.as_ref().is_some_and(|l| !l.restored);
        if led || kind.raider() || ai.monster {
            let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
            let mut t = Turn::new(
                mob,
                id,
                Nature {
                    type_id: ty.id,
                    facts: ai,
                    dimensions: dims,
                    hooks: kind,
                },
                level,
                sensing,
                ctx.paths,
            );
            if kind.raider() || ai.monster {
                despawn_check(&mut t, ty);
                idle_step(kind, &mut t);
            }
            if led {
                leash::let_go(&mut t);
                made.append(&mut t.effects);
            }
        }
        return made;
    }
    // A passenger's `checkDespawn` is its own entry in the level's list, after
    // its vehicle's (which ticks it, `rideTick`) in the order a stack is
    // made; a mob on its own checks before its tick.
    let riding = mob.body.mob.riding.vehicle_id.is_some();
    let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
    let mut t = Turn::new(
        mob,
        id,
        Nature {
            type_id: ty.id,
            facts: ai,
            dimensions: dims,
            hooks: kind,
        },
        level,
        sensing,
        ctx.paths,
    );
    t.ctx = Some(*ctx);
    t.outside = outside;
    t.steer = steer;
    t.mind.stepping = false;
    if alive {
        if !riding {
            despawn_check(&mut t, ty);
        }
        kind.tick_start(&mut t);
        let gone = t
            .effects
            .iter()
            .any(|e| matches!(e, Effect::Convert(_) | Effect::Discard));
        if !gone && !living_mob::alive(&t.mob.body.mob) {
            // It died as its tick began (a creaking no heart holds).
            kind.before_ai(&mut t);
            idle_step(kind, &mut t);
        } else if !gone {
            base_tick(ctx, kind, &mut t);
            t.mind.stepping = living_mob::alive(&t.mob.body.mob);
            if living_mob::alive(&t.mob.body.mob) {
                own_air(ctx, kind, &mut t);
                using_item(kind, &mut t);
            }
            if !living_mob::alive(&t.mob.body.mob)
                || t.mob.body.mob.no_ai
                || t.mob.body.mob.riding.driven.is_some()
                || !t.level.goals
            {
                kind.before_ai(&mut t);
                raider_step(kind, &mut t);
                idle_step(kind, &mut t);
            } else {
                kind.before_ai(&mut t);
                raider_step(kind, &mut t);
                idle_step(kind, &mut t);
                if kind.immobile(&t.mob.body) {
                    immobile(&mut t);
                } else {
                    ai_step(ctx, kind, &mut t);
                }
            }
        }
    } else {
        if ai.monster {
            despawn_check(&mut t, ty);
        }
        kind.tick_start(&mut t);
        kind.before_ai(&mut t);
        if ai.monster {
            idle_step(kind, &mut t);
        }
    }
    drive(kind, &mut t);
    if alive {
        resize::grown(kind, &mut t);
    }
    let gone = t
        .effects
        .iter()
        .any(|e| matches!(e, Effect::Convert(_) | Effect::Discard));
    if alive && riding && !gone {
        despawn_check(&mut t, ty);
    }
    let motion = &mut t.mob.body.mob.motion;
    motion.jump = t.mind.jump;
    motion.rise = t.mind.rise;
    t.mind.jump = false;
    t.mind.rise = false;
    made.append(&mut t.effects);
    made
}

/// `travelRidden` of a mob a player drives: it turns as its driver looks.
fn drive(kind: &dyn Kind, t: &mut Turn) {
    let riding = &t.mob.body.mob.riding;
    let Some(driver) = riding.driven.as_ref().and(riding.front_player()) else {
        return;
    };
    let look = t.sensing.players.iter().find(|p| p.uuid == driver);
    if let Some((yaw, pitch)) = look.map(|p| (p.yaw, p.pitch)) {
        kind.ridden(t, yaw, pitch);
    }
}

/// Whether a mob vehicle can be steered: it has AI facts and a mind.
pub fn steerable(ctx: &Ctx, mob: &NativeMob, level: &Level) -> bool {
    ctx.ty(mob)
        .is_some_and(|ty| ctx.kinds.kind(ty.id).is_some() && level.facts.ai.mob(ty.id).is_some())
        && mob.body.mob.ai.as_ref().is_some_and(|m| m.state.is_some())
}

/// The turn of a mob vehicle its rider steers (VMC-044e3): its own
/// navigation, move control and body, for what the rider's goals ask of
/// them. The vehicle must be `steerable`.
pub fn vehicle_turn<'t, 'w>(
    ctx: &Ctx<'w>,
    mob: &'t mut NativeMob,
    id: i32,
    level: &'t mut Level<'w>,
    sensing: &'t mut Sensing<Extra>,
) -> Turn<'t, 'w> {
    let ty = ctx.ty(mob).expect("a steerable vehicle's type");
    let kind = ctx.kinds.kind(ty.id).expect("a steerable vehicle's kind");
    let facts = level.facts;
    let ai = facts.ai.mob(ty.id).expect("a steerable vehicle's AI facts");
    let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
    let mut t = Turn::new(
        mob,
        id,
        Nature {
            type_id: ty.id,
            facts: ai,
            dimensions: dims,
            hooks: kind,
        },
        level,
        sensing,
        ctx.paths,
    );
    t.ctx = Some(*ctx);
    t
}

/// `finalize/4`: the mob's pending `finalizeSpawn` (`Spawn.finalize/1`),
/// its family's or `Mob`'s, with its mind's random where it thought, else
/// one seeded from its uuid that it does not keep; then what its item gives
/// it (`mobs::patch`).
fn finalize<'w>(
    ctx: &Ctx<'w>,
    ty: Type,
    kind: Option<&'w dyn Kind>,
    mob: &mut NativeMob,
    id: i32,
    level: &mut Level<'w>,
    sensing: &mut Sensing<Extra>,
) -> Vec<Effect> {
    let Some(reason) = mob.body.mob.finalize.take() else {
        return Vec::new();
    };
    let patch = mob.body.mob.patch.take();
    let Some(kind) = kind else {
        super::spawn::mob_parts(&mut mob.body.mob, &mut level.random);
        if let Some(patch) = &patch {
            patch::apply(ctx.rules, ty, None, &mut mob.body, patch);
        }
        return Vec::new();
    };
    let fresh = !live(mob);
    let kept = if fresh {
        let uuid = mob.uuid;
        mob.body.mob.ai.replace(Mind {
            random: LegacyRandom::from_uuid(&uuid),
            memories: None,
            state: Some(Box::default()),
        })
    } else {
        None
    };
    let facts = level.facts;
    let ai = facts.ai.mob(ty.id).unwrap_or(&BLANK);
    let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
    let mut effects = {
        let mut t = Turn::new(
            mob,
            id,
            Nature {
                type_id: ty.id,
                facts: ai,
                dimensions: dims,
                hooks: kind,
            },
            level,
            sensing,
            ctx.paths,
        );
        t.ctx = Some(*ctx);
        t.pack = patch.as_ref().and_then(patch::pack);
        kind.finalize(&mut t, &reason);
        std::mem::take(&mut t.effects)
    };
    if let Some(patch) = &patch {
        patch::apply(ctx.rules, ty, Some(kind), &mut mob.body, patch);
    }
    // `EntityType.spawn` ends with `playAmbientSound` (VMC-043f).
    if matches!(reason.as_str(), "spawn_item_use" | "dispenser") {
        let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
        let mut t = Turn::new(
            mob,
            id,
            Nature {
                type_id: ty.id,
                facts: ai,
                dimensions: dims,
                hooks: kind,
            },
            level,
            sensing,
            ctx.paths,
        );
        play_ambient(kind, &mut t);
        effects.append(&mut t.effects);
    }
    if fresh {
        mob.body.mob.ai = kept;
    }
    // Whom one that was called goes for (VMC-097j).
    let target = patch.as_ref().and_then(patch::target);
    if let Some(target) = target {
        ensure(ctx, mob);
        if let Some(state) = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
            state.target = Some(target);
        }
    }
    effects
}

/// `Mob.checkDespawn` without despawning: near a player it is not idle;
/// idle for over 600 ticks it draws its chance to go.
fn despawn_check(t: &mut Turn, ty: Type) {
    let pos = t.pos();
    let distance = t
        .level
        .facts
        .entities
        .categories
        .get(&ty.facts.category)
        .map_or(32, |c| c.no_despawn_distance) as f64;
    let d2 = distance * distance;
    let plays = |p: &&SensedPlayer| p.mode != GameMode::Spectator;
    let nearest = t
        .sensing
        .players_near(pos, distance)
        .filter(plays)
        .map(|p| fmath::distance_sq(pos, p.position))
        .reduce(|a, b| if b < a { b } else { a });
    let nearest = match nearest {
        Some(nearest) => nearest,
        // All of them are farther than that.
        None if t.sensing.players.iter().any(|p| plays(&p)) => f64::INFINITY,
        None => return,
    };
    if t.mind.no_action > 600 {
        let n = t.int(800);
        if !(n == 0 && nearest > d2) && nearest < d2 {
            t.mind.no_action = 0;
        }
    } else if nearest < d2 {
        t.mind.no_action = 0;
    }
}

/// `tickCount++`, `LivingEntity.baseTick` (its burning and effects, its swing, the water splash, the
/// lead, a family's own air, the expiry of who hurt it) and `Mob.baseTick`'s
/// ambient sound.
fn base_tick(ctx: &Ctx, kind: &dyn Kind, t: &mut Turn) {
    t.mind.tick += 1;
    let rules = ctx.rules;
    let living = &t.mob.body.mob.living;
    if living.fire_ticks > 0 || !living.effects.0.is_empty() {
        let events = t.attached(|mob| vitals::base_tick(rules, mob));
        t.effects.extend(events.into_iter().map(Effect::Living));
    } else {
        // Nothing that could hurt it: its mind stays out.
        vitals::base_tick(rules, t.mob);
    }
    t.mind.swing = super::turn::swing_tick(t.mind.swing);
    splash(kind, t);
    leash::tick(kind, t);
    let breath = kind.breath(t);
    put_air(ctx, t, breath);
    if let Some((r, at)) = t.mind.hurt_by {
        let keep = t.mind.tick - at <= 100 && t.entity(Some(&r)).is_some_and(|e| e.alive);
        if !keep {
            t.mind.hurt_by = None;
        }
    }
    if !living_mob::alive(&t.mob.body.mob) {
        return;
    }
    let n = t.int(1000) as i64;
    let ambient = t.mind.ambient;
    t.mind.ambient = ambient + 1;
    if n < ambient {
        let interval = kind.ambient_wait(&t.mob.body, t.facts.ambient_interval);
        t.mind.ambient = -i64::from(interval);
        play_ambient(kind, t);
    }
}

/// `Mob.playAmbientSound`: a brain mob's depends on what it is doing.
fn play_ambient(kind: &dyn Kind, t: &mut Turn) {
    let sound = match t.family().filter(|_| t.mind.brain.is_some()) {
        Some(family) => family.ambient_sound(t),
        None => kind.ambient_sound(t),
    };
    if let Some(sound) = sound {
        make_sound(t, sound);
    }
}

/// `AI.make_sound/2`: a sound at the mob's volume and voice pitch.
pub fn make_sound(t: &mut Turn, sound: i32) {
    let kind = t.ctx.and_then(|c| c.kinds.kind(t.type_id));
    let pitch = if kind.is_some_and(|k| k.even_voice()) {
        1.0
    } else {
        let base = t.hooks.voice(t.type_id, &t.mob.body.data);
        let scale = t.hooks.voice_scale(t.type_id);
        (t.random.voice_pitch(base) * scale) as f64
    };
    let volume = kind.map_or(t.facts.volume, |k| k.volume(&t.mob.body, t.facts.volume));
    t.sound_id(sound, volume, pitch);
}

/// `updateFluidInteraction`'s splash: into water after its first tick.
fn splash(kind: &dyn Kind, t: &mut Turn) {
    let wet = t.in_water();
    let was = t.mind.wet;
    t.mind.wet = wet;
    if wet && !was && t.mind.tick > 1 {
        splash_now(kind, t);
    }
}

/// `doWaterSplashEffect` as it moves now.
pub fn splash_now(kind: &dyn Kind, t: &mut Turn) {
    {
        let volume = t.mob.body.mob.riding.splash_volume(t.velocity());
        let width = t.width;
        let effect = splash_sound(t.level.facts, kind, t.type_id, &mut t.random, volume, width);
        if let Some(e) = effect {
            let seed = t.next_seed();
            t.effect(with_seed(e, seed));
        }
    }
}

fn with_seed(e: Effect, s: i64) -> Effect {
    match e {
        Effect::Sound {
            id,
            source,
            volume,
            pitch,
            ..
        } => Effect::Sound {
            id,
            source,
            volume,
            pitch,
            seed: s,
        },
        other => other,
    }
}

/// `doWaterSplashEffect`: the sound as loud as `volume`, pitched from the
/// mob's random, and its bubbles' and splashes' draws.
fn splash_sound(
    facts: &crate::mobs::facts::MobFacts,
    kind: &dyn Kind,
    type_id: u16,
    random: &mut LegacyRandom,
    volume: f64,
    width: f64,
) -> Option<Effect> {
    let a = random.float() as f64;
    let b = random.float() as f64;
    let pitch = f(1.0 + f(f(a - b) * f(0.4)));
    let bound = f(1.0 + f(width * 20.0));
    let count = if bound == bound.trunc() {
        bound as i64
    } else {
        bound.trunc() as i64 + 1
    };
    for _ in 0..count.max(0) * 3 {
        random.double();
    }
    for _ in 0..count.max(0) * 2 {
        random.double();
    }
    let name = kind
        .splash_sound()
        .unwrap_or(if facts.hostile_sounds(type_id) {
            "minecraft:entity.hostile.splash"
        } else {
            "minecraft:entity.generic.splash"
        });
    let id = facts.sounds.id(name)?;
    Some(Effect::Sound {
        id,
        source: facts.combat.mob_sounds(type_id).source,
        volume,
        pitch,
        seed: 0,
    })
}

/// `put_air/2`: a family's own air and the drowning it takes, through the
/// one hurt path (the mind attached).
fn put_air(ctx: &Ctx, t: &mut Turn, air: Option<(i32, f64)>) {
    let Some((air, damage)) = air else { return };
    let rules = ctx.rules;
    let events = t.attached(|mob| vitals::set_air(rules, mob, air, damage));
    t.effects.extend(events.into_iter().map(Effect::Living));
}

/// A water animal's air after its base tick (`own_air/1`).
fn own_air(ctx: &Ctx, kind: &dyn Kind, t: &mut Turn) {
    let wet = kind.wet(t);
    let air = kind.air(t.mob.body.mob.living.air_supply, wet);
    put_air(ctx, t, air);
}

/// `updatingUsingItem`: an item still in its hand counts another tick of
/// use, one that left it stops; a drink plays its sound now and then and is
/// drunk when its use is up (`super::consume`); a crossbow charges
/// (`super::crossbow`).
fn using_item(kind: &dyn Kind, t: &mut Turn) {
    let Some(using) = t.mob.body.mob.using.clone() else {
        return;
    };
    let slot = match using.hand {
        crate::mobs::model::Hand::OffHand => Slot::Offhand,
        crate::mobs::model::Hand::MainHand => Slot::Mainhand,
    };
    let Some(stack) = t.mob.body.mob.equipment.get(slot).cloned() else {
        t.stop_using();
        return;
    };
    if let Some(u) = &mut t.mob.body.mob.using {
        u.ticks = using.ticks + 1;
    }
    super::consume::tick(kind, t, slot, &stack, using.ticks);
    if super::crossbow::is(t, &stack) {
        super::crossbow::use_tick(t, slot, &stack, using.ticks);
    }
    super::spear::use_tick(t, &stack, using.ticks);
}

/// `Raider.aiStep` (VMC-044e1) after its family's own, while it lives.
fn raider_step(kind: &dyn Kind, t: &mut Turn) {
    if kind.raider() && living_mob::alive(&t.mob.body.mob) {
        crate::mobs::illagers::raider::ai_step(t);
    }
}

/// `Monster.updateNoActionTime` in its `aiStep`, with or without AI: a
/// monster in light idles two ticks more, a raider always.
fn idle_step(kind: &dyn Kind, t: &mut Turn) {
    if kind.raider() || t.facts.monster && light(t) > 0.5 {
        t.mind.no_action += 2;
    }
}

/// `LivingEntity.aiStep` up to the move, `serverAiStep`: its selectors (a full update on alternate ticks by
/// its id), a goal's own move, navigation, its family's
/// `customServerAiStep` and move control, the strafe check and the look
/// control.
fn ai_step(_ctx: &Ctx, kind: &dyn Kind, t: &mut Turn) {
    t.mind.no_action += 1;
    t.mind.sight.clear();
    let tick = t.mind.tick;
    if (tick + t.id as i64) % 2 != 0 && tick > 1 {
        selector::tick_running(t, Which::Targets, false);
        selector::tick_running(t, Which::Goals, false);
    } else {
        selector::tick(t, Which::Targets);
        selector::tick(t, Which::Goals);
    }
    // A goal that moved the mob itself (`BreathAirGoal`): the rest of its
    // AI reads where that move took it; the kernel moves it from where it
    // was.
    let at = predicted(t).map(|p| std::mem::replace(&mut t.mob.position, p));
    let frozen = t.hooks.frozen(t);
    if !frozen && t.hooks.navigates(t) {
        navigation::tick(t);
    }
    // `customServerAiStep`: a brain ticks, then its mob picks its activity.
    if let Some(family) = t.family().filter(|f| t.mind.brain.is_some() && f.thinks(t)) {
        super::brain::tick(t, family);
        family.update_activity(t);
    }
    kind.custom_step(t);
    // One that turned into another is gone: the rest of its tick is nobody's.
    let turned = t.effects.iter().any(|e| matches!(e, Effect::Convert(_)));
    if turned {
        // Nothing.
    } else if frozen {
        immobile(t);
    } else {
        kind.move_control(t);
        strafe(t);
        if t.hooks.looks(t.type_id) {
            look::tick(t);
        }
    }
    if let Some(at) = at {
        t.mob.position = at;
    }
}

/// `LivingEntity.aiStep` of an immobile (or frozen) mob: no AI step, no jump and no
/// move input; its move control keeps its operation untouched
/// (`MotionSet::Hold`, for this tick).
fn immobile(t: &mut Turn) {
    t.mind.jump = false;
    let motion = &mut t.mob.body.mob.motion;
    motion.strafe = 0.0;
    motion.forward = 0.0;
    motion.set = Some(crate::mobs::model::MotionSet::Hold);
}

/// Where a goal's own move (`MobMotion.pre_move`) takes the mob, if one set it.
pub fn predicted(t: &mut Turn) -> Option<[f64; 3]> {
    t.mob.body.mob.motion.pre_move?;
    let outside = t.outside.take()?;
    let at = outside.goal_position(t);
    t.outside = Some(outside);
    at
}

/// `getLightLevelDependentMagicValue` at the eyes (a blaze and a vex are
/// always lit).
fn light(t: &Turn) -> f64 {
    let name = t
        .level
        .facts
        .entities
        .get(t.type_id)
        .map(|e| e.name.as_str());
    if matches!(name, Some("minecraft:blaze" | "minecraft:vex")) {
        return 1.0;
    }
    let [x, _, z] = t.pos();
    t.level
        .light([fmath::floor(x), fmath::floor(t.eye_y()), fmath::floor(z)]) as f64
}

/// `MoveControl.tick`'s strafe check: a step that would not land on a
/// walkable block goes straight ahead instead.
fn strafe(t: &mut Turn) {
    let Control::Strafe {
        forward,
        right,
        speed: modifier,
    } = t.mob.body.mob.motion.control
    else {
        return;
    };
    let speed = f(t.attribute("minecraft:movement_speed"));
    let modified = f(f(modifier) * speed);
    let dist = emax(f(f(forward * forward + right * right).sqrt()), 1.0);
    let dist = f(modified / dist);
    let (xa, za) = (f(forward * dist), f(right * dist));
    let radians = f(t.yaw() * f(std::f64::consts::PI / 180.0));
    let (sin, cos) = (fmath::sin(radians), fmath::cos(radians));
    let dx = f(f(xa * cos) - f(za * sin));
    let dz = f(f(za * cos) + f(xa * sin));
    let cell = [
        fmath::floor(t.x() + dx),
        fmath::floor(t.y()),
        fmath::floor(t.z() + dz),
    ];
    if random_pos::static_type(t.level, t.paths, cell) != crate::path::types::WALKABLE {
        t.strafe(1.0, 0.0);
    }
}

// ## After the move

/// What the kernel's move made that the settle plays: the `{x, z}` it
/// moved from, the swims' volumes
/// (a goal's own move's first), the block it stepped on, and how far it went and
/// whether over air (`flyDist`), and whether it died of its own thinking
/// this tick, which it still finishes.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Moves {
    pub from: [f64; 2],
    pub swims: [Option<f64>; 2],
    pub step: Option<([i32; 3], u16)>,
    pub flown: (f64, bool),
    pub dying: bool,
}

/// `AI.settle/5` of mob `id` after the kernel moved it to where it is now: its swim and step sounds, its
/// family's `aiStep` after its super with looting, the body rotation
/// control, its family's `tick` after its super and the control flags; a
/// mob that does not think (`NoAI`) still ages (`still/4`). The effects it
/// made, oldest first.
pub fn settle<'t, 'w>(
    ctx: &Ctx<'w>,
    mob: &'t mut NativeMob,
    id: i32,
    level: &'t mut Level<'w>,
    sensing: &'t mut Sensing<Extra>,
    moves: Moves,
    outside: Option<&'t mut (dyn Outside + 't)>,
) -> Vec<Effect> {
    if !live(mob) {
        return Vec::new();
    }
    let Some(ty) = ctx.ty(mob) else {
        return Vec::new();
    };
    let kinds: &'w Registry = ctx.kinds;
    let Some(kind) = kinds.kind(ty.id) else {
        return Vec::new();
    };
    let facts = level.facts;
    let alive = moves.dying || living_mob::alive(&mob.body.mob);
    let thinking = facts.ai.mob(ty.id).is_some() && !mob.body.mob.no_ai;
    let dims = living_body::dimensions(ctx.rules, ty, &mob.body);
    let nature = Nature {
        type_id: ty.id,
        facts: facts.ai.mob(ty.id).unwrap_or(&BLANK),
        dimensions: dims,
        hooks: kind,
    };
    if thinking && (alive || kind.dying()) {
        let motion = kind.kernel_motion();
        let mut t = Turn::new(mob, id, nature, level, sensing, ctx.paths);
        t.ctx = Some(*ctx);
        t.outside = outside;
        let snapped = t.mind.snapped;
        for volume in moves.swims.into_iter().flatten() {
            swim(kind, &motion, &mut t, volume);
        }
        if let Some(on) = moves.step {
            kind.step_sound(&mut t, on);
            t.chime(on);
        }
        kind.flown(&mut t, moves.flown);
        if alive {
            kind.after_ai(&mut t);
            super::pickup::tick(ctx.rules, kind, &mut t);
            look::body(&mut t, snapped.unwrap_or(moves.from));
            t.mind.snapped = None;
            kind.after_tick(&mut t);
            leash::control_flags(&mut t);
            if let Some(family) = t.family().filter(|_| t.mind.brain.is_some()) {
                family.pick_up(&mut t);
            }
        } else {
            kind.after_ai(&mut t);
            look::body(&mut t, snapped.unwrap_or(moves.from));
            t.mind.snapped = None;
            kind.after_tick(&mut t);
        }
        std::mem::take(&mut t.effects)
    } else if thinking {
        // One that dies still moves, is heard doing it and turns that way.
        let mut t = Turn::new(mob, id, nature, level, sensing, ctx.paths);
        t.ctx = Some(*ctx);
        if let Some(on) = moves.step {
            kind.step_sound(&mut t, on);
            t.chime(on);
        }
        look::body(&mut t, moves.from);
        std::mem::take(&mut t.effects)
    } else if (alive || kind.dying()) && kind.still() {
        // `still/4` keeps what its hooks did to its mind, data, living state
        // and motion, not to its rotations, nor to its place unless it
        // `hangs`.
        let body = &mob.body;
        let kept = (
            mob.position,
            body.yaw,
            body.pitch,
            body.head_yaw,
            body.on_ground,
        );
        let mut t = Turn::new(mob, id, nature, level, sensing, ctx.paths);
        t.ctx = Some(*ctx);
        t.outside = outside;
        kind.after_ai(&mut t);
        kind.after_tick(&mut t);
        let hung = t.mob.position;
        let m = &mut *t.mob;
        (
            m.position,
            m.body.yaw,
            m.body.pitch,
            m.body.head_yaw,
            m.body.on_ground,
        ) = kept;
        if kind.hangs() {
            m.position = hung;
        }
        std::mem::take(&mut t.effects)
    } else {
        Vec::new()
    }
}

/// `playSwimSound(volume)`: pitched from the mob's random, louder for a
/// family that scales it.
fn swim(kind: &dyn Kind, motion: &kinds::KindMotion, t: &mut Turn, volume: f64) {
    if !motion.sounds() {
        return;
    }
    let a = t.float();
    let b = t.float();
    let pitch = f(1.0 + f(f(a - b) * f(0.4)));
    let monster = t.level.facts.hostile_sounds(t.type_id);
    let name = kind.swim_sound().unwrap_or(if monster {
        "minecraft:entity.hostile.swim"
    } else {
        "minecraft:entity.generic.swim"
    });
    let (name, volume) = match kind.swim(t, volume) {
        Some(own) => own,
        None => (name, f(volume * kind.swim_volume())),
    };
    if let Some(id) = t.level.facts.sounds.id(name) {
        let seed = t.next_seed();
        let source = t.level.facts.combat.mob_sounds(t.type_id).source;
        t.effect(Effect::Sound {
            id,
            source,
            volume,
            pitch,
            seed,
        });
    }
}

/// `AI.move_sounds/2`: the move's splash into water (`checkFallDamage`'s),
/// `splash` its motion then, pitched from its mind's random, before the
/// rest of its tick.
pub fn move_sounds(ctx: &Ctx, mob: &mut NativeMob, splash: Option<[f64; 3]>) -> Vec<Effect> {
    let Some(velocity) = splash else {
        return Vec::new();
    };
    if !live(mob) {
        return Vec::new();
    }
    let Some(ty) = ctx.ty(mob) else {
        return Vec::new();
    };
    let Some(kind) = ctx.kinds.kind(ty.id) else {
        return Vec::new();
    };
    let [width, _, _] = living_body::dimensions(ctx.rules, ty, &mob.body);
    let facts = ctx.rules.facts;
    let volume = mob.body.mob.riding.splash_volume(velocity);
    let Some(mind) = mob.body.mob.ai.as_mut() else {
        return Vec::new();
    };
    if let Some(state) = mind.state.as_mut() {
        state.wet = true;
    }
    let seed = mob_seed(&mob.uuid, mind.random.seed);
    let Some(mind) = mob.body.mob.ai.as_mut() else {
        return Vec::new();
    };
    splash_sound(facts, kind, ty.id, &mut mind.random, volume, width)
        .map(|e| with_seed(e, seed))
        .into_iter()
        .collect()
}

// A sound seed outside a turn (no gameplay reads it).
fn mob_seed(uuid: &Uuid, state: u64) -> i64 {
    let a = u64::from_be_bytes(uuid[0..8].try_into().unwrap_or([0; 8]));
    (a ^ state.rotate_left(17)).wrapping_mul(0x9E37_79B9_7F4A_7C15) as i64
}

/// `AI.hurt/3` on a mob's live mind (`combat::AiMind` runs it on hurts).
pub fn hurt(mob: &mut NativeMob, attacker: Option<Ref>, source: u16) {
    if let Some(s) = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        s.hurt(attacker, source);
    }
}

// ## A section's AI

/// The AI side of a section's tick (`AI.prepare/2`'s world and what
/// `MobTicks` threads through its turns): the level the mobs read, the
/// section's sensing, and the families, held for the whole tick so the
/// section's turn loop calls it at each native mob's turn.
///
/// Per tick: `begin` with every mob of the section in id order (native
/// mobs get their minds, `ensure`, and every mob its sensed row; an Elixir
/// mob's row is the owner's); per native turn `think` before the kernel
/// moves it, `settle` after (with its position before the move and what
/// the move made), `moved` once its turn is over (and after a hit moves or
/// kills it); `changes` lists, for the turn loop to apply with
/// `change_other`, the mobs a think changed. The level random is
/// `level.random`: a section whose other parts draw it (eggs, trample)
/// keeps one stream by handing it over around each call.
pub struct SectionAi<'s, 'w> {
    pub ctx: Ctx<'w>,
    pub level: &'s mut Level<'w>,
    pub sensing: Sensing<Extra>,
}

impl<'s, 'w> SectionAi<'s, 'w> {
    /// `AI.prepare/2`: the minds of `mobs` (in id order with their network
    /// ids) made, the sensing of them, the group's players and items. Those
    /// `guest` says live in a section beside this one react there.
    pub fn begin<'m>(
        ctx: Ctx<'w>,
        level: &'s mut Level<'w>,
        players: Arc<[crate::mobs::sensing::SensedPlayer]>,
        items: Vec<crate::mobs::sensing::SensedItem>,
        mobs: impl IntoIterator<Item = (i32, &'m mut NativeMob)>,
        guest: &dyn Fn(i32) -> bool,
    ) -> SectionAi<'s, 'w> {
        let mut mobs: Vec<(i32, &'m mut NativeMob)> = mobs.into_iter().collect();
        let mut rows = Vec::with_capacity(mobs.len());
        for (id, mob) in mobs.iter_mut() {
            if !guest(*id) {
                ensure_in(&ctx, mob, Some(&mut *level));
            }
            if let Some(row) = sensed(&ctx, *id, mob) {
                rows.push(row);
            }
        }
        let mut ai = SectionAi {
            ctx,
            sensing: Sensing::new(players, items, rows),
            level,
        };
        ai.react(&mut mobs, guest);
        ai
    }

    /// The neutral mobs near a player's death stop being angry at it
    /// (`neutral::forgives`).
    fn forgive(&mut self, mobs: &mut [(i32, &mut NativeMob)], player: &Ref, at: [i32; 3]) {
        for (id, mob) in mobs {
            let Some(ty) = self.ctx.ty(mob) else { continue };
            let Some(kind) = self.ctx.kinds.kind(ty.id) else {
                continue;
            };
            let ai = self.level.facts.ai.mob(ty.id).unwrap_or(&BLANK);
            let dims = living_body::dimensions(self.ctx.rules, ty, &mob.body);
            let made = {
                let mut t = Turn::new(
                    mob,
                    *id,
                    Nature {
                        type_id: ty.id,
                        facts: ai,
                        dimensions: dims,
                        hooks: kind,
                    },
                    self.level,
                    &mut self.sensing,
                    self.ctx.paths,
                );
                t.ctx = Some(self.ctx);
                if !neutral::forgives(&t, player, at) {
                    continue;
                }
                neutral::stop(&mut t);
                std::mem::take(&mut t.effects)
            };
            reacted(mob, made);
        }
    }

    /// `AI.react/3`: each brain mob, in id order, reacts to the entities
    /// that hurt it since it last thought (`wasHurtBy`, which vanilla runs
    /// as the hurt lands) and to what players did; what its reactions ask
    /// of other brain mobs (`Effect::Brain`) runs on them at once, through
    /// its family, and what they make is theirs. Each mob's own effects
    /// wait for its think.
    pub fn react(&mut self, mobs: &mut [(i32, &mut NativeMob)], guest: &dyn Fn(i32) -> bool) {
        let events = std::mem::take(&mut self.level.events);
        if self.level.rules.forgive_dead_players {
            for event in &events {
                if let Reaction::Died { player, at } = event {
                    self.forgive(mobs, player, *at);
                }
            }
        }
        for index in 0..mobs.len() {
            let (id, mob) = &mut mobs[index];
            if guest(*id) {
                continue;
            }
            for (uuid, change) in self.reacting(mob, *id, &events) {
                if let Some((id, other)) = mobs.iter_mut().find(|(_, m)| m.uuid == uuid) {
                    self.brain_change(other, *id, change.as_ref());
                }
            }
        }
    }

    /// `wasHurtBy` of mob `id` hit by another as the section ticks: it
    /// reacts at once. What it asks of other brain mobs is left to the
    /// caller, to give each with `brain_change`.
    pub fn struck(&mut self, mob: &mut NativeMob, id: i32) -> Vec<(Uuid, Box<dyn Opaque>)> {
        self.reacting(mob, id, &[])
    }

    /// Mob `id`'s reactions to who hurt it and to `events`: what they ask of
    /// others; its own effects wait for its think.
    fn reacting(
        &mut self,
        mob: &mut NativeMob,
        id: i32,
        events: &[Reaction],
    ) -> Vec<(Uuid, Box<dyn Opaque>)> {
        let Some(ty) = self.ctx.ty(mob) else {
            return Vec::new();
        };
        let Some(kind) = self.ctx.kinds.kind(ty.id) else {
            return Vec::new();
        };
        let Some(family) = kind.brain() else {
            return Vec::new();
        };
        // The hit that killed it calls the others too.
        let alive = living_mob::alive(&mob.body.mob);
        let Some(state) = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) else {
            return Vec::new();
        };
        if state.brain.is_none() {
            return Vec::new();
        }
        if !family.reacts() {
            // Nothing reads what it would react to.
            state.pending.clear();
            return Vec::new();
        }
        let pending: Vec<Reaction> = state
            .pending
            .drain(..)
            .map(|super::mind::Pending::HurtBy(r)| Reaction::HurtBy(r))
            .chain(events.iter().copied().filter(|_| alive))
            .collect();
        if pending.is_empty() {
            return Vec::new();
        }
        let made = {
            let ai = self.level.facts.ai.mob(ty.id).unwrap_or(&BLANK);
            let dims = living_body::dimensions(self.ctx.rules, ty, &mob.body);
            let mut t = Turn::new(
                mob,
                id,
                Nature {
                    type_id: ty.id,
                    facts: ai,
                    dimensions: dims,
                    hooks: kind,
                },
                self.level,
                &mut self.sensing,
                self.ctx.paths,
            );
            t.ctx = Some(self.ctx);
            for event in pending {
                family.react(&mut t, event);
            }
            std::mem::take(&mut t.effects)
        };
        let (mut others, mut own) = (Vec::new(), Vec::new());
        for effect in made {
            match effect {
                Effect::Brain { mob, change } => others.push((mob, change)),
                e => own.push(e),
            }
        }
        reacted(mob, own);
        resense_state(&self.ctx, mob, &mut self.sensing);
        others
    }

    /// `brain_change` on mob `id`.
    pub fn brain_change(&mut self, mob: &mut NativeMob, id: i32, change: &dyn Opaque) {
        brain_change(&self.ctx, mob, id, self.level, &mut self.sensing, change);
    }

    /// The think of a native mob's turn (`think/6`), its own state sensed
    /// again after it. The mobs it changed are `other` of its effects.
    pub fn think(
        &mut self,
        mob: &mut NativeMob,
        id: i32,
        outside: Option<&mut dyn Outside>,
        steer: Option<(i32, &mut NativeMob)>,
    ) -> Vec<Effect> {
        let effects = think(
            &self.ctx,
            mob,
            id,
            self.level,
            &mut self.sensing,
            outside.map(|o| o as &mut dyn Outside),
            steer.map(|(id, mob)| super::turn::Steer { id, mob }),
        );
        resense_state(&self.ctx, mob, &mut self.sensing);
        effects
    }

    /// `change_other/6` of `effect` on mob `target` (network id `id`).
    pub fn change_other(&mut self, effect: &Effect, target: &mut NativeMob, id: i32) {
        change_other(&self.ctx, effect, target, id, self.level, &mut self.sensing);
    }

    /// The settle of a native mob's turn (`settle/8`).
    pub fn settle(
        &mut self,
        mob: &mut NativeMob,
        id: i32,
        moves: Moves,
        outside: Option<&mut dyn Outside>,
    ) -> Vec<Effect> {
        settle(
            &self.ctx,
            mob,
            id,
            self.level,
            &mut self.sensing,
            moves,
            outside.map(|o| o as &mut dyn Outside),
        )
    }

    /// The move's splash (`move_sounds/3`).
    pub fn move_sounds(&self, mob: &mut NativeMob, splash: Option<[f64; 3]>) -> Vec<Effect> {
        move_sounds(&self.ctx, mob, splash)
    }

    /// `AI.resense_entry/3`: a native mob sensed again where it is now.
    pub fn moved(&mut self, mob: &NativeMob) {
        resensed(&self.ctx, mob, &mut self.sensing);
    }

    /// One that turned into another is gone for those after it.
    pub fn turned(&mut self, mob: &NativeMob) {
        self.sensing.resense(&mob.uuid, |row| row.alive = false);
    }

    /// A rider sensed where its vehicle seats it.
    pub fn seated(&mut self, mob: &NativeMob) {
        let position = mob.position;
        self.sensing
            .resense(&mob.uuid, |row| row.position = position);
    }
}

/// Effects a brain mob's reaction made, for its think to give first.
fn reacted(mob: &mut NativeMob, effects: Vec<Effect>) {
    if effects.is_empty() {
        return;
    }
    if let Some(s) = mob.body.mob.ai.as_mut().and_then(|m| m.state.as_mut()) {
        s.reacted.extend(effects);
    }
}
