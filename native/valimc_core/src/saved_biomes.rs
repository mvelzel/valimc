//! The biome ids column images hold (VMC-008c5). A biome's network id is its
//! place in the registry of the world's packs and moves when a pack comes or
//! goes, so images hold the biome's place in the world's own list of names,
//! which only grows (`Valimc.Storage.SavedBiomes`). The two are the same until
//! a pack brings a biome of its own.

use std::sync::{Arc, PoisonError, RwLock};

/// Both ways between network ids and saved ones.
#[derive(Debug, PartialEq, Eq)]
pub struct SavedBiomes {
    /// The saved id of each network id.
    pub saved: Vec<u16>,
    /// The network id of each saved one; plains for a biome that is gone.
    pub live: Vec<u16>,
}

static CURRENT: RwLock<Option<Arc<SavedBiomes>>> = RwLock::new(None);

/// Sets the world's lists; `None` where both ids are the same.
pub fn install(biomes: Option<SavedBiomes>) {
    *CURRENT.write().unwrap_or_else(PoisonError::into_inner) = biomes.map(Arc::new);
}

pub fn current() -> Option<Arc<SavedBiomes>> {
    CURRENT
        .read()
        .unwrap_or_else(PoisonError::into_inner)
        .clone()
}

impl SavedBiomes {
    /// The saved id of `biome`; one outside the registry stays as it is.
    pub fn saved(&self, biome: u16) -> u16 {
        self.saved.get(biome as usize).copied().unwrap_or(biome)
    }

    /// The network id of the saved `biome`; `None` for one the world's list lacks.
    pub fn live(&self, biome: u16) -> Option<u16> {
        self.live.get(biome as usize).copied()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_biome_keeps_its_name_when_its_id_moves() {
        // Saved as [desert, plains, a pack's]; now [another's, desert, plains].
        let biomes = SavedBiomes {
            saved: vec![3, 0, 1],
            live: vec![1, 2, 2, 0],
        };
        assert_eq!([0, 1, 2].map(|id| biomes.saved(id)), [3, 0, 1]);
        for id in 0..3 {
            assert_eq!(biomes.live(biomes.saved(id)), Some(id));
        }
        assert_eq!(biomes.live(2), Some(2), "a biome that is gone is plains");
        assert_eq!(biomes.live(4), None);
    }
}
