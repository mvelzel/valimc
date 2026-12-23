//! Golems (vanilla's `AbstractGolem`): mobs that never despawn and that
//! mostly come from a pumpkin on the right blocks (`rules::golem`).

pub mod carry;
pub mod copper;
pub mod iron;
pub mod snow;

use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::Kind;

/// Every ported golem family.
pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn Kind>>, String> {
    Ok(vec![
        Box::new(iron::IronGolem::new(facts)?),
        Box::new(snow::SnowGolem::new(facts)?),
        Box::new(copper::CopperGolem::new(facts)?),
    ])
}
