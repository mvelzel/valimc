//! The anger of a neutral animal (vanilla's `NeutralMob` saved state) as its
//! data keeps it: `anger_end` (the game time it ends, -1 for none) and
//! `angry_at` (whom, by uuid). The mind's `own.anger` is what its goals read
//! (`goals::neutral`); the data mirrors it for the record and the client.

use crate::mobs::ai::mind::Anger;
use crate::mobs::ai::turn::Turn;
use crate::mobs::model::FamilyData;
use crate::mobs::sensing::{Kind, Ref, Uuid};
use crate::mobs::term::{Atom, Value, NIL};

/// The data of an animal that is not angry.
pub fn defaults() -> [(Atom, Value); 2] {
    [
        (Atom::from_static("anger_end"), Value::Int(-1)),
        (Atom::from_static("angry_at"), NIL),
    ]
}

/// `addPersistentAngerSaveData`: the mind's anger into its data.
pub fn mirror(t: &mut Turn) {
    let anger = t.mind.own.anger.unwrap_or_default();
    put(&mut t.mob.body.data, anger);
}

/// `anger` as an animal's data keeps it.
pub fn put(data: &mut FamilyData, anger: Anger) {
    data.set("anger_end", Value::Int(anger.end));
    let at = anger.target.map_or(NIL, |r| Value::Binary(r.uuid.to_vec()));
    data.set("angry_at", at);
}

/// `readPersistentAngerSaveData`: a mind made for a stored body takes its
/// anger back, and its target where that is near.
pub fn restore(t: &mut Turn) {
    if t.mind.own.anger.is_some() {
        return;
    }
    let end = t.data().get("anger_end").and_then(Value::as_int);
    let at: Option<Uuid> = t
        .data()
        .get("angry_at")
        .and_then(Value::as_binary)
        .and_then(|b| b.try_into().ok());
    let target = at.map(|uuid| Ref {
        kind: if t.sensing.mob(&uuid).is_some() {
            Kind::Mob
        } else {
            Kind::Player
        },
        uuid,
    });
    t.mind.own.anger = Some(Anger {
        end: end.unwrap_or(-1),
        target,
    });
    if t.entity(target.as_ref()).is_some() {
        t.set_target(target);
    }
}
