//! Ambient families (VMC-081d), ported from `Valimc.AI.Mobs`' ambient
//! module: the bat, built as the hostile families are (`monsters`), whose
//! helpers it shares, and what lives and is no mob: the armour stand
//! (VMC-051c2) and the mannequin (VMC-053r6).

pub mod armor_stand;
pub mod bat;
pub mod mannequin;

use crate::mobs::facts::MobFacts;
use crate::mobs::kinds::Kind;

/// Every ported ambient family.
pub fn kinds(facts: &MobFacts) -> Result<Vec<Box<dyn Kind>>, String> {
    Ok(vec![
        Box::new(bat::Bat::new(facts)?),
        Box::new(armor_stand::ArmorStand),
        Box::new(mannequin::Mannequin),
    ])
}
