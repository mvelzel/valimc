//! The living rules' facts (VMC-081d, `valimc_core::mobs::living::facts`),
//! installed once per VM by `Valimc.Entity.NativeLiving.install!` after the
//! mob facts, from the decoded generated files the Elixir decodes too.

use crate::installed::Cell;
use rustler::{Atom, NifResult, Term};
use valimc_core::mobs::living::LivingFacts;

mod atoms {
    rustler::atoms! { living_facts_missing }
}

pub(crate) static LIVING_FACTS: Cell<LivingFacts> = Cell::new();

/// What of each enchantment is left out, as ValiMC does not know it.
type LeftOut = Vec<(String, String)>;

/// Install the living facts (a map of the files' decoded JSON) over the
/// newest mob facts; later ones wait for `facts_commit`. `{:ok, {in force,
/// left out}}`; facts that do not parse raise with the reason.
#[rustler::nif(schedule = "DirtyCpu")]
fn mob_living_facts_init(facts: Term) -> NifResult<(Atom, (bool, LeftOut))> {
    crate::reply((|| {
        let mob = crate::mob_facts::MOB_FACTS
            .newest()
            .ok_or("mob facts are not installed")?;
        let json = crate::worldgen::json_of(facts)?;
        let facts = LivingFacts::parse(&json, &mob)?;
        let left_out = facts.enchant.unsupported.clone();
        Ok((LIVING_FACTS.install(facts), left_out))
    })())
}

/// The installed facts, or `{:error, :living_facts_missing}`.
#[allow(dead_code)]
pub(crate) fn facts() -> NifResult<&'static LivingFacts> {
    LIVING_FACTS.get().ok_or(rustler::Error::Term(
        Box::new(atoms::living_facts_missing()),
    ))
}
