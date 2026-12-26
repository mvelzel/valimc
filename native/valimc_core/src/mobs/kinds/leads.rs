//! What players do with leads to native mobs (VMC-081d), ported from
//! `Valimc.Entity.Leashes`, for the owner of the section's mobs:
//!
//! - on a mob, `Entity.interact`'s lead part before the mob's own
//!   (`interact`): shears snip its lead or take its gear off (`gear`), its holder unties it (the lead an
//!   item unless the player has infinite materials), a lead in hand leashes
//!   it to the player (from a knot, that lead an item first);
//! - a fence's use (`LeadItem.bindPlayerMobs`) and a fence knot's
//!   (`LeashFenceKnotEntity.interact`): the owner picks the mobs with
//!   `leashed_to` and `attachable` and moves them with `attach`; shears on a
//!   knot `drop` its mobs' leads.
//!
//! The mob's own tick does the rest (`ai::leash`).

use super::Kind;
use super::gear;
use super::interact::{Done, Drop, Hand, InteractEvent, Interaction, Launch, Outcome};
use crate::mobs::ai::leash::{Holder, between};
use crate::mobs::living::body as living_body;
use crate::mobs::living::items;
use crate::mobs::living::mob::{self as living_mob, Type};
use crate::mobs::model::{Leash, LeashHolder, NativeMob};
use crate::mobs::sensing::Uuid;
use crate::physics::lead::End;

/// `leashableInArea`: a 32-block box around the centre.
pub const AREA: f64 = 16.0;

/// The player using an item on a mob, as a holder.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Player {
    pub uuid: Uuid,
    pub holder: Holder,
}

// `isLeashed`: a holder found (a lead still looking for its holder is not).
fn held(mob: &NativeMob) -> Option<&Leash> {
    mob.body.mob.leash.as_ref().filter(|l| !l.restored)
}

/// `canHaveALeashAttachedTo`: a living mob of a family that takes a lead,
/// within the lead's reach of the holder.
pub fn attachable(i: &Interaction, kind: &dyn Kind, mob: &NativeMob, holder: &Holder) -> bool {
    let Some(ty) = Type::of(i.rules.facts, &mob.body.entity_type) else {
        return false;
    };
    let [width, height, _] = living_body::dimensions(i.rules, ty, &mob.body);
    kind.leashable()
        && kind.leash_allowed(&mob.body)
        && living_mob::alive(&mob.body.mob)
        && between(
            &End {
                position: mob.position,
                width,
                height,
                yaw: 0.0,
                movement: [0.0; 3],
            },
            &holder.end,
        ) <= kind.leash_reach().1
}

/// `setLeashedTo`: leashed to `holder` (network id `id`), keeping its
/// momentum.
pub fn attach(mob: &mut NativeMob, holder: LeashHolder, id: Option<i32>) {
    let momentum = mob.body.mob.leash.as_ref().map_or(0.0, |l| l.momentum);
    mob.body.mob.leash = Some(Leash {
        holder,
        id,
        momentum,
        restored: false,
    });
}

/// `removeLeash` without an item: the knot it let go, if any.
pub fn remove(mob: &mut NativeMob) -> Option<[i32; 3]> {
    let free = match &mob.body.mob.leash {
        Some(Leash {
            holder: LeashHolder::Knot(pos),
            ..
        }) => Some(*pos),
        _ => None,
    };
    mob.body.mob.leash = None;
    mob.body.mob.home = None;
    free
}

/// `dropLeash`: the lead gone, an item where the mob stands (`lead` is the
/// lead item's id); its home gone. The drops and the knot it let go.
pub fn drop(mob: &mut NativeMob, lead: i32) -> (Vec<Drop>, Option<[i32; 3]>) {
    let free = remove(mob);
    (
        vec![Drop {
            stack: items::new_stack(lead, 1, None),
            offset: [0.0; 3],
            launch: Launch::Own,
        }],
        free,
    )
}

fn sound(i: &Interaction, name: &str, block: bool) -> InteractEvent {
    let sound = i.sound(name);
    if block {
        InteractEvent::SoundBlock {
            sound,
            source: "player",
            volume: 1.0,
            pitch: 1.0,
        }
    } else {
        InteractEvent::Sound {
            sound,
            source: "neutral",
            volume: 1.0,
            pitch: 1.0,
        }
    }
}

/// What shears took off it that it wore, if anything.
fn sheared(i: &mut Interaction, kind: &dyn Kind, shears: bool) -> Option<Outcome> {
    if !shears || i.request.sneaking || !kind.shearable(&i.mob.body) {
        return None;
    }
    match gear::shear(i) {
        Outcome::Pass => None,
        done => Some(done),
    }
}

/// `Leashes.interact/3`: a player's use on a mob, its lead part (`player`:
/// who uses it, as a holder), before the mob's own (`Kind::interact`).
pub fn interact(i: &mut Interaction, kind: &dyn Kind, player: &Player) -> Outcome {
    let facts = i.rules.facts;
    let (Some(lead), Some(shears)) = (
        facts.items.id("minecraft:lead"),
        facts.items.id("minecraft:shears"),
    ) else {
        return Outcome::Pass;
    };
    if !living_mob::alive(&i.mob.body.mob) {
        return Outcome::Pass;
    }
    let item = i.request.item_id();
    let leashed = held(i.mob).is_some();
    let by_player = held(i.mob).is_some_and(|l| l.holder == LeashHolder::Player(player.uuid));
    if item == Some(shears) && leashed {
        // `shearOffAllLeashConnections`: its snip where it stands.
        let (drops, free) = drop(i.mob, lead);
        Outcome::Done(Done {
            hand: Some(Hand::Wear(1)),
            events: vec![sound(i, "minecraft:item.shears.snip", true)],
            drops,
            free: free.into_iter().collect(),
            ..Done::default()
        })
    } else if let Some(sheared) = sheared(i, kind, item == Some(shears)) {
        sheared
    } else if by_player {
        let (drops, free) = if i.request.infinite {
            (Vec::new(), remove(i.mob))
        } else {
            drop(i.mob, lead)
        };
        Outcome::Done(Done {
            events: vec![sound(i, "minecraft:item.lead.untied", false)],
            drops,
            free: free.into_iter().collect(),
            ..Done::default()
        })
    } else if item == Some(lead)
        && !held(i.mob).is_some_and(|l| matches!(l.holder, LeashHolder::Player(_)))
        && attachable(i, kind, i.mob, &player.holder)
    {
        let (drops, free) = if leashed {
            drop(i.mob, lead)
        } else {
            (Vec::new(), None)
        };
        attach(i.mob, LeashHolder::Player(player.uuid), player.holder.id);
        Outcome::Done(Done {
            hand: Some(Hand::Use(1)),
            swing: true,
            events: vec![sound(i, "minecraft:item.lead.tied", false)],
            drops,
            free: free.into_iter().collect(),
            ..Done::default()
        })
    } else {
        Outcome::Pass
    }
}
