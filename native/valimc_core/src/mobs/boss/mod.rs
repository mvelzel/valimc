//! Boss families: the ender dragon (VMC-081d), ported from
//! `Valimc.Entity.Dragon`, and the wither (VMC-045b2a).

pub mod dragon;
pub mod wither;

use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::Kind;

/// Every ported boss family (no dragon without its facts).
pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn Kind>>, String> {
    let mut kinds: Vec<Box<dyn Kind>> = vec![Box::new(wither::Wither::new(facts)?)];
    if facts.dragon.is_some() {
        kinds.push(Box::new(dragon::Dragon::new(facts)));
    }
    Ok(kinds)
}
