//! The mobs of the sections around a ticking one, for its tick (VMC-097c).
//!
//! Vanilla's mobs look for others in boxes that know no sections. A group's
//! sections tick one after the other in one process, so the ticking one takes
//! in the mobs around it as guests: they are sensed, pushed, hit and changed
//! as its own, but take no turn there. After its turns each goes back where
//! it lives, with what it went through. A guest of a section whose owner
//! holds it still (a plan runs on it) is a copy that is only seen.

use super::{MobSection, Slot, note};
use crate::mobs::riding::{self, Mount};

/// How far around the turning mobs guests are taken in at most, in chunks:
/// the widest box a common mob looks in (48 blocks).
const REACH: i32 = 3;

/// How many chunks away the mobs are that `slot`'s turn may look for.
fn looks(slot: &Slot) -> i32 {
    // One at rest looks for none; it may be woken before its turn.
    if slot.quiet {
        return 1;
    }
    match slot.mob.body.entity_type.as_str() {
        // Those that look for their own kind, for whom to flee or for nobody
        // at all look 10 blocks far, and follow to 16.
        "minecraft:bat"
        | "minecraft:chicken"
        | "minecraft:cod"
        | "minecraft:cow"
        | "minecraft:glow_squid"
        | "minecraft:mooshroom"
        | "minecraft:pig"
        | "minecraft:rabbit"
        | "minecraft:salmon"
        | "minecraft:sheep"
        | "minecraft:squid"
        | "minecraft:tropical_fish" => 1,
        _ => REACH,
    }
}

/// The chunks around a section's turning mobs in which others matter to them.
#[derive(Clone, Copy, Debug, Default)]
pub struct Reach {
    corner: (i32, i32),
    rows: [u32; SIDE],
}

/// A section's chunks and those around it that `REACH` spans, in a row.
const SIDE: usize = (8 + 2 * REACH) as usize;

/// `rows` and what is within `reach` chunks of them.
fn spread(mut rows: [u32; SIDE], reach: usize) -> [u32; SIDE] {
    for row in rows.iter_mut() {
        *row = (1..=reach).fold(*row, |all, d| all | *row << d | *row >> d);
    }
    let own = rows;
    for (z, row) in rows.iter_mut().enumerate() {
        let near = &own[z.saturating_sub(reach)..SIDE.min(z + reach + 1)];
        *row = near.iter().fold(0, |all, r| all | r);
    }
    rows
}

impl Reach {
    /// Around the mobs `ids` of `section`.
    pub fn of(section: &MobSection, ids: &[i32]) -> Reach {
        let (sx, sz) = section.section;
        let corner = (sx * 8 - REACH, sz * 8 - REACH);
        // Where those stand that look one chunk far, two, three.
        let mut standing = [[0u32; SIDE]; REACH as usize];
        for slot in ids.iter().filter_map(|&id| section.get(id)) {
            let (x, z) = (slot.chunk.0 - corner.0, slot.chunk.1 - corner.1);
            if (0..SIDE as i32).contains(&x) && (0..SIDE as i32).contains(&z) {
                standing[looks(slot) as usize - 1][z as usize] |= 1 << x;
            }
        }
        let mut rows = [0u32; SIDE];
        for (i, standing) in standing.into_iter().enumerate() {
            for (row, more) in rows.iter_mut().zip(spread(standing, i + 1)) {
                *row |= more;
            }
        }
        Reach { corner, rows }
    }

    pub fn holds(&self, chunk: (i32, i32)) -> bool {
        let (x, z) = (chunk.0 - self.corner.0, chunk.1 - self.corner.1);
        (0..32).contains(&x)
            && usize::try_from(z)
                .ok()
                .and_then(|z| self.rows.get(z))
                .is_some_and(|row| row >> x & 1 == 1)
    }
}

/// A guest, and how it was at home.
#[derive(Clone, Copy, Debug)]
pub struct Guest {
    pub id: i32,
    /// The section it lives in, by the caller's number.
    pub home: usize,
    /// Only seen: its home keeps the mob.
    pub copy: bool,
    chunk: (i32, i32),
    touched: bool,
    noted: bool,
    vehicle: Option<i32>,
}

impl MobSection {
    /// Takes in the mobs of `home` in the chunks of `reach`, whole stacks,
    /// and where its other vehicles there are.
    pub fn take_in(
        &mut self,
        home: &mut MobSection,
        number: usize,
        reach: &Reach,
        copy: bool,
        guests: &mut Vec<Guest>,
    ) {
        let mounts = home.mounts.iter();
        let mounts = mounts.filter(|(_, m)| reach.holds(super::chunk_of(m.position)));
        self.mounts_around
            .extend(mounts.map(|(id, m)| (*id, m.clone())));
        let near = home.chunks.iter().filter(|(c, _)| reach.holds(**c));
        let mut ids: Vec<i32> = near.flat_map(|(_, ids)| ids).copied().collect();
        let riding: Vec<i32> = ids
            .iter()
            .copied()
            .filter(|&id| home.get(id).is_some_and(stacked))
            .collect();
        for id in riding {
            let root = riding::root(home, id);
            ids.push(root);
            ids.extend(riding::indirect_passengers(home, root));
        }
        ids.sort_unstable();
        ids.dedup();
        for id in ids {
            let Some(slot) = home.slots.get_mut(&id).filter(|s| !s.pending) else {
                continue;
            };
            if self.slots.contains_key(&id) || self.uuids.contains_key(&slot.mob.uuid) {
                continue;
            }
            MobSection::settle_counters(&home.clocks, slot);
            guests.push(Guest {
                id,
                home: number,
                copy,
                chunk: slot.chunk,
                touched: slot.touched,
                noted: slot.noted,
                vehicle: slot.mob.body.mob.riding.vehicle_id,
            });
            let mut slot = if copy {
                slot.clone()
            } else {
                home.slots.remove(&id).expect("slot")
            };
            slot.touched = false;
            // Its counts stand still here, and it is none of this section's
            // census.
            slot.clock = 0;
            slot.noted = true;
            self.uuids.insert(slot.mob.uuid, id);
            self.slots.insert(id, slot);
        }
    }

    /// The vehicles that are not mobs here and in the sections around.
    pub fn mounts_near(&self) -> impl Iterator<Item = (i32, &Mount)> {
        let around = self.mounts_around.iter().map(|(id, m)| (*id, m));
        self.mounts().chain(around)
    }

    /// Forgets the vehicles around.
    pub fn close(&mut self) {
        self.mounts_around.clear();
    }

    /// Guest `id` moves by `velocity` from its next turn on. Where that turn
    /// is still to come in this tick (`waits`), it tells where it went.
    pub fn pushed(&mut self, id: i32, velocity: [f64; 3], waits: bool) {
        if let Some(slot) = self.slots.get_mut(&id)
            && !crate::mobs::tick::dragon(&slot.mob)
            && slot.mob.body.velocity != velocity
        {
            slot.mob.body.velocity = velocity;
            slot.quiet = false;
            slot.touched |= !waits;
        }
    }

    /// Whether anything changed guest `id` here.
    pub fn guest_changed(&self, id: i32) -> bool {
        self.slots.get(&id).is_some_and(|s| s.touched)
    }

    /// Guest `guest` leaves, back to its section `home` (None: a copy goes
    /// nowhere).
    pub fn send_home(&mut self, home: Option<&mut MobSection>, guest: &Guest, guests: &[Guest]) {
        let Some(mut slot) = self.slots.remove(&guest.id) else {
            return;
        };
        self.uuids.remove(&slot.mob.uuid);
        self.timed.remove(&guest.id);
        if slot.chunk != guest.chunk
            && let Some(ids) = self.chunks.get_mut(&slot.chunk)
        {
            ids.remove(&guest.id);
            if ids.is_empty() {
                self.chunks.remove(&slot.chunk);
            }
        }
        self.leave_riders(&mut slot, guests);
        let Some(home) = home.filter(|_| !guest.copy) else {
            return;
        };
        let moved = slot.chunk != guest.chunk;
        let changed = slot.touched;
        slot.chunk = guest.chunk;
        slot.clock = home.clocks.get(&guest.chunk).map_or(0, |c| c.total);
        slot.touched |= guest.touched;
        slot.noted = guest.noted;
        // It got off a boat or a minecart here.
        if let (Some(v), None) = (guest.vehicle, slot.mob.body.mob.riding.vehicle_id)
            && let Some(mount) = home.mounts.get_mut(&v)
        {
            mount.passengers.retain(|p| p.id != guest.id);
        }
        if changed {
            let limit = home.note_limit();
            note(&mut home.census, guest.id, &mut slot, limit);
            home.timed.insert(guest.id);
            home.revision += 1;
        }
        home.slots.insert(guest.id, slot);
        if moved {
            home.relocate(guest.id);
        }
    }

    /// The mobs of here that got on the departing guest `slot` are on their
    /// way to its section (`tick::finish`): until then they wait for it.
    fn leave_riders(&mut self, slot: &mut Slot, guests: &[Guest]) {
        let own = |id: i32| guests.iter().all(|g| g.id != id);
        let riding = &mut slot.mob.body.mob.riding;
        let left = riding.passengers.extract_if(.., |p| !p.player && own(p.id));
        for rider in left {
            if let Some(slot) = self.slots.get_mut(&rider.id) {
                slot.mob.body.mob.riding.vehicle_id = None;
            }
            let waiting = self.waiting.entry(slot.mob.uuid).or_default();
            waiting.insert(rider.id);
        }
    }
}

fn stacked(slot: &Slot) -> bool {
    let riding = &slot.mob.body.mob.riding;
    riding.is_passenger() || riding.passengers.iter().any(|p| !p.player)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_around_a_chunk_spreads_as_far_as_asked() {
        let mut rows = [0u32; SIDE];
        rows[5] = 1 << 4;
        rows[SIDE - 1] = 1;
        for reach in 1..=REACH as usize {
            let wide = spread(rows, reach);
            for (z, row) in wide.iter().enumerate() {
                for x in 0..SIDE {
                    let within = |cx: usize, cz: usize| x.abs_diff(cx).max(z.abs_diff(cz)) <= reach;
                    let near = within(4, 5) || within(0, SIDE - 1);
                    assert_eq!(row >> x & 1 == 1, near, "{x}, {z} at {reach}");
                }
            }
        }
    }
}
