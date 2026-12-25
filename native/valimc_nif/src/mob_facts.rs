//! The facts native mob AI reads (VMC-081d, `valimc_core::mobs::facts`),
//! installed once per VM by `Valimc.AI.NativeFacts.install!` from the
//! decoded generated files the Elixir AI decodes too.

use crate::installed::Cell;
use rustler::{Atom, NifResult, Term};
use valimc_core::mobs::facts::MobFacts;

mod atoms {
    rustler::atoms! { ok, facts_missing, ominous_banner, death_protection }
}

pub(crate) static MOB_FACTS: Cell<MobFacts> = Cell::new();

/// Install the mob facts (a map of the files' decoded JSON) and the families
/// over them; later ones wait for `facts_commit`. `{:ok, in force}`; facts that
/// do not parse raise with the reason.
#[rustler::nif(schedule = "DirtyCpu")]
/// The facts' installer map (JSON) and the item terms made in Elixir
/// (`%{ominous_banner: stack, death_protection: %{item_id => protection}}`).
fn mob_facts_init(facts: Term, terms: Term) -> NifResult<(Atom, bool)> {
    crate::reply((|| {
        let json = crate::worldgen::json_of(facts)?;
        let mut facts = MobFacts::parse(&json)?;
        let bad = |_| "mob facts: bad item terms".to_owned();
        let terms: std::collections::HashMap<Atom, Term> = terms.decode().map_err(bad)?;
        if let Some(&banner) = terms.get(&atoms::ominous_banner()) {
            facts.ominous_banner = crate::mob_term::decode(banner).map_err(bad)?;
        }
        if let Some(&protection) = terms.get(&atoms::death_protection()) {
            facts.death_protection = crate::mob_term::decode(protection).map_err(bad)?;
        }
        // The first families are made on first use.
        if MOB_FACTS.get().is_some() {
            KINDS.install(valimc_core::mobs::kinds::Registry::new(&facts)?);
        }
        Ok(MOB_FACTS.install(facts))
    })())
}

/// The installed facts, or `{:error, :facts_missing}`.
#[allow(dead_code)]
pub(crate) fn facts() -> NifResult<&'static MobFacts> {
    MOB_FACTS
        .get()
        .ok_or(rustler::Error::Term(Box::new(atoms::facts_missing())))
}

static KINDS: Cell<valimc_core::mobs::kinds::Registry> = Cell::new();

static FIRST: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// The native families over the installed facts (`kinds::Registry`), made
/// on first use: each type's goals checked against vanilla's.
pub(crate) fn kinds() -> NifResult<&'static valimc_core::mobs::kinds::Registry> {
    if let Some(kinds) = KINDS.get() {
        return Ok(kinds);
    }
    let _first = FIRST
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if KINDS.get().is_none() {
        let registry = valimc_core::mobs::kinds::Registry::new(facts()?).map_err(crate::raise)?;
        KINDS.install(registry);
    }
    KINDS
        .get()
        .ok_or(rustler::Error::Term(Box::new(atoms::facts_missing())))
}
