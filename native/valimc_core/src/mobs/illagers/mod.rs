//! Illagers and the raider base (VMC-044d): the raider families' shared
//! patrols, captains and allies (`raider`), the vindicator and the
//! pillager.

pub mod pillager;
pub mod raider;
pub mod vindicator;

use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::Kind;

pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn Kind>>, String> {
    Ok(vec![
        Box::new(vindicator::Vindicator::new(facts)?),
        Box::new(pillager::Pillager::new(facts)?),
    ])
}
