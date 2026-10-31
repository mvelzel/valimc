//! Illagers and the raider base (VMC-044d): the raider families' shared
//! patrols, captains and allies (`raider`), and the vindicator.

pub mod raider;
pub mod vindicator;

use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::Kind;

pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn Kind>>, String> {
    Ok(vec![Box::new(vindicator::Vindicator::new(facts)?)])
}
