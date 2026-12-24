//! The spellcaster base (VMC-044d3): vanilla's `SpellcasterIllager` as the
//! evoker and the illusioner use it.
//!
//! - **Data**: the ticks it still casts (`SpellTicks`, saved) and the spell
//!   it casts (synced as `spellcaster_spell`, its id).
//! - **Casting** (`SpellcasterCastingSpellGoal`): while it casts it stands
//!   and looks at its target; the spell clears as the goal stops.
//! - **Using a spell** (`SpellcasterUseSpellGoal`): a target that lives, not
//!   casting and past its interval, it starts: a warmup (halved: the goal
//!   updates every other tick), the casting ticks, the next time it may
//!   cast, the prepare sound and the spell. As the warmup ends it performs
//!   the spell and plays its casting sound.
//! - `customServerAiStep` counts the casting ticks down.

use crate::mobs::ai::turn::Turn;
use crate::mobs::model::{Body, FamilyData};
use crate::mobs::monsters::{fields, int, value};
use crate::mobs::term::{Atom, Value};

/// `IllagerSpell` ids.
pub const NONE: i64 = 0;
pub const SUMMON_VEX: i64 = 1;
pub const FANGS: i64 = 2;
pub const WOLOLO: i64 = 3;
pub const DISAPPEAR: i64 = 4;
pub const BLINDNESS: i64 = 5;

/// A spellcaster's fresh data (after a raider's).
pub fn data() -> Vec<(Atom, Value)> {
    fields(&[("spell_ticks", Value::Int(0)), ("spell", Value::Int(NONE))])
}

/// Its synced spell (`DATA_SPELL_CASTING_ID`, a byte).
pub fn values(body: &Body) -> (Atom, Value, Value) {
    value(
        "spellcaster_spell",
        Value::Int(int(&body.data, "spell")),
        Value::Int(0),
    )
}

/// `spellCastingTickCount`.
pub fn spell_ticks(data: &FamilyData) -> i64 {
    int(data, "spell_ticks")
}

/// `isCastingSpell` on the server: casting ticks left.
pub fn casting(data: &FamilyData) -> bool {
    spell_ticks(data) > 0
}

/// `setIsCastingSpell`.
pub fn set_spell(t: &mut Turn, spell: i64) {
    t.mob.body.data.set("spell", Value::Int(spell));
}

/// `SpellcasterIllager.customServerAiStep`: one casting tick fewer.
pub fn count_down(t: &mut Turn) {
    let ticks = spell_ticks(t.data());
    if ticks > 0 {
        t.mob.body.data.set("spell_ticks", Value::Int(ticks - 1));
    }
}

/// `SpellcasterUseSpellGoal.canUse` (its common part): a living target,
/// not casting, past the next time it may cast.
pub fn may_cast(t: &mut Turn, next: i64) -> bool {
    match t.target() {
        Some(target) if target.alive => !casting(t.data()) && t.mind.tick >= next,
        _ => false,
    }
}

/// `SpellcasterUseSpellGoal.canContinueToUse`: a living target while the
/// warmup lasts.
pub fn may_continue(t: &mut Turn, warmup: i64) -> bool {
    t.target().is_some_and(|target| target.alive) && warmup > 0
}

/// `SpellcasterUseSpellGoal.start`: returns the warmup and the next time it
/// may cast.
pub fn start(
    t: &mut Turn,
    warmup: i64,
    casting_time: i64,
    interval: i64,
    prepare: &str,
    spell: i64,
) -> (i64, i64) {
    t.mob.body.data.set("spell_ticks", Value::Int(casting_time));
    let next = t.mind.tick + interval;
    t.sound(prepare, 1.0, 1.0);
    set_spell(t, spell);
    (warmup, next)
}
