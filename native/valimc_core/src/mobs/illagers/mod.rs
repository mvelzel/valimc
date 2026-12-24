//! Illagers and the raider base (VMC-044d): the raider families' shared
//! patrols, captains and allies (`raider`), the vindicator, the pillager,
//! the ravager, the spellcasters' base (`spellcaster`), the evoker and its
//! vexes, and the illusioner.

pub mod evoker;
pub mod illusioner;
pub mod pillager;
pub mod raid_goals;
pub mod raider;
pub mod ravager;
pub mod spellcaster;
pub mod vex;
pub mod vindicator;

use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::Kind;

pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn Kind>>, String> {
    Ok(vec![
        Box::new(vindicator::Vindicator::new(facts)?),
        Box::new(pillager::Pillager::new(facts)?),
        Box::new(ravager::Ravager::new(facts)?),
        Box::new(evoker::Evoker::new(facts)?),
        Box::new(vex::Vex::new(facts)?),
        Box::new(illusioner::Illusioner::new(facts)?),
    ])
}
