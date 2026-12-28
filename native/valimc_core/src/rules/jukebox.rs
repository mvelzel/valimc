//! Jukeboxes' playlist mode (VMC-110, `JukeboxBlock`): on while a container of
//! `#jukebox_containers` stands on one, a chest only on its own. The disc, the
//! song and the playlist are the owner's (`Valimc.Blocks.Jukebox`).

use super::at;
use super::updater::{CLIENTS, Engine, UPDATE_LIMIT, World};
use crate::worldgen::blocks::{BlockSet, BlockTable, SINGLE_CONTAINER};

const ABOVE: usize = 1;

#[derive(Debug)]
pub struct Jukeboxes {
    block: u16,
    containers: BlockSet,
}

impl Jukeboxes {
    pub fn new(table: &BlockTable) -> Result<Jukeboxes, String> {
        Ok(Jukeboxes {
            block: table.block("jukebox")?,
            containers: table.tag("minecraft:jukebox_containers")?.clone(),
        })
    }

    pub fn is(&self, table: &BlockTable, state: u16) -> bool {
        table.block_of(state) == self.block
    }

    /// `withUpdatedPlaylistMode` of the jukebox `state` below `above`
    /// (`JukeboxBlockEntity.isInPlaylistMode`).
    pub fn below(&self, table: &BlockTable, state: u16, above: u16) -> u16 {
        let on = table.in_tag(above, &self.containers) && table.flag2(above, SINGLE_CONTAINER);
        table
            .with(state, "playlist_mode", if on { "true" } else { "false" })
            .unwrap_or(state)
    }
}

impl<W: World> Engine<'_, W> {
    /// `JukeboxBlock.neighborChanged`. Whether `state` is a jukebox.
    pub(super) fn jukebox_neighbor_changed(&mut self, pos: [i32; 3], state: u16) -> bool {
        let rules = self.rules;
        if !rules.jukeboxes.is(&rules.table, state) {
            return false;
        }
        let above = self.world.get(at(pos, ABOVE));
        let next = rules.jukeboxes.below(&rules.table, state, above);
        if next != state {
            self.set_block(pos, next, CLIENTS, UPDATE_LIMIT);
        }
        true
    }
}
