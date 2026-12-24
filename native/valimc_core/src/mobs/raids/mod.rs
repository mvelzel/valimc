//! Raids (VMC-044e1): vanilla's `Raid` and what of `Raids` a group runs.
//!
//! A raid is a record its centre's section keeps (`Valimc.World.Raids`);
//! the group ticks its raids once a tick, in id order, through
//! `valimc_nif::raid_world`, which reads the group's blocks, POI claims,
//! players and mobs as a [`RaidWorld`]. A tick returns what leaves the raid
//! ([`Output`]): the raiders a wave spawns, the bar's operations per
//! player, the horn, Hero of the Village grants and the changes to its
//! raiders' data.
//!
//! - **Membership** is a raider's `raid` data (the raid's id). The raid keeps
//!   its members (uuid, wave, last health, whether it leads) and learns of
//!   changes from its raiders' sections ([`Note`]): a raider that joined in
//!   its turn adds its health (`joinRaid`), one that arrived with the id (a
//!   load, a handoff, a walk across a section line) rejoins without it
//!   (`addWaveMob(updateHealth = false)`). A raider that died since the last
//!   tick leaves at the start of the next one, naming its killer a hero; a
//!   raider not in the group leaves at the 20-tick update and is kept as
//!   away, so its return adds no health.
//! - **The random** is a legacy random seeded from the id's first eight
//!   bytes and saved with the raid. Vanilla's is unseeded and draws the
//!   bar's uuid first; here the bar's uuid is the raid's id.
//! - **The bar** is a `ServerBossEvent`'s state: its players, name, progress
//!   and visibility; each change sends what vanilla's would.
//!
//! Not yet: the raiders' raid goals (VMC-044e3), omens and heroes in other
//! groups (VMC-044e2).

#[cfg(test)]
mod tests;

use crate::mobs::level::Difficulty;
use crate::mobs::mth;
use crate::mobs::random::LegacyRandom;
use crate::mobs::term::{Map, Value};

pub type Uuid = [u8; 16];

/// `VALID_RAID_RADIUS_SQR`: `getRaidAt`'s reach.
pub const VALID_RADIUS_SQR: f64 = 9216.0;
/// `RAID_REMOVAL_THRESHOLD_SQR`: a raider this far from the centre leaves.
pub const REMOVAL_SQR: f64 = 12544.0;
pub const TIMEOUT_TICKS: i64 = 48000;
pub const PRE_RAID_TICKS: i32 = 300;
pub const POST_RAID_TICKS: i32 = 40;
pub const CELEBRATION_TICKS: i32 = 600;
/// `MAX_NO_ACTION_TIME`: a raider idle longer may not join, and idles
/// outside a raid.
pub const MAX_NO_ACTION: i64 = 2400;
pub const OUTSIDE_TIMEOUT: i32 = 30;
pub const MAX_OMEN_LEVEL: i32 = 5;
pub const HERO_DURATION: i32 = 48000;
/// The ticks a raider lives before it can idle out of a raid.
const SETTLED_AGE: i64 = 600;

/// A raid's types in vanilla's order (`Raid.RaiderType`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RaiderKind {
    Vindicator,
    Evoker,
    Pillager,
    Witch,
    Ravager,
}

impl RaiderKind {
    pub const ALL: [RaiderKind; 5] = [
        RaiderKind::Vindicator,
        RaiderKind::Evoker,
        RaiderKind::Pillager,
        RaiderKind::Witch,
        RaiderKind::Ravager,
    ];

    pub fn name(self) -> &'static str {
        match self {
            RaiderKind::Vindicator => "minecraft:vindicator",
            RaiderKind::Evoker => "minecraft:evoker",
            RaiderKind::Pillager => "minecraft:pillager",
            RaiderKind::Witch => "minecraft:witch",
            RaiderKind::Ravager => "minecraft:ravager",
        }
    }

    /// `spawnsPerWaveBeforeBonus`.
    fn per_wave(self) -> [i32; 8] {
        match self {
            RaiderKind::Vindicator => [0, 0, 2, 0, 1, 4, 2, 5],
            RaiderKind::Evoker => [0, 0, 0, 0, 0, 1, 1, 2],
            RaiderKind::Pillager => [0, 4, 3, 3, 4, 4, 4, 2],
            RaiderKind::Witch => [0, 0, 0, 0, 3, 0, 0, 1],
            RaiderKind::Ravager => [0, 0, 0, 1, 0, 1, 0, 2],
        }
    }

    /// `canBeLeader`: not a witch or a ravager.
    pub fn can_lead(self) -> bool {
        !matches!(self, RaiderKind::Witch | RaiderKind::Ravager)
    }
}

/// `getNumGroups(difficulty)`.
pub fn num_groups(difficulty: Difficulty) -> i32 {
    match difficulty {
        Difficulty::Peaceful => 0,
        Difficulty::Easy => 3,
        Difficulty::Normal => 5,
        Difficulty::Hard => 7,
    }
}

/// `getEnchantOdds()` at omen level `level`.
pub fn enchant_odds(level: i32) -> f32 {
    match level {
        2 => 0.1,
        3 => 0.25,
        4 => 0.5,
        5 => 0.75,
        _ => 0.0,
    }
}

/// `Raid.RaidStatus`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Ongoing,
    Victory,
    Loss,
    Stopped,
}

impl Status {
    pub fn name(self) -> &'static str {
        match self {
            Status::Ongoing => "ongoing",
            Status::Victory => "victory",
            Status::Loss => "loss",
            Status::Stopped => "stopped",
        }
    }

    pub fn of(name: &str) -> Option<Status> {
        Some(match name {
            "ongoing" => Status::Ongoing,
            "victory" => Status::Victory,
            "loss" => Status::Loss,
            "stopped" => Status::Stopped,
            _ => return None,
        })
    }
}

/// What the bar says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BarName {
    /// `event.minecraft.raid`.
    Raid,
    /// `event.minecraft.raid` with " - Raiders Remaining: n".
    Remaining(i32),
    /// `event.minecraft.raid.victory.full`.
    Victory,
    /// `event.minecraft.raid.defeat.full`.
    Defeat,
}

/// One operation of the bar for one player (`ServerBossEvent`'s packets).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum BarOp {
    Add { name: BarName, progress: f32 },
    Remove,
    Name(BarName),
    Progress(f32),
}

/// The raid's `ServerBossEvent`: its players, name, progress and whether
/// it shows.
#[derive(Clone, Debug, PartialEq)]
pub struct Bar {
    pub players: Vec<Uuid>,
    pub name: BarName,
    pub progress: f32,
    pub visible: bool,
}

impl Bar {
    fn op_all(&self, op: BarOp, out: &mut Output) {
        if self.visible {
            for p in &self.players {
                out.bar.push((*p, op));
            }
        }
    }

    fn add_op(&self) -> BarOp {
        BarOp::Add {
            name: self.name,
            progress: self.progress,
        }
    }

    fn set_name(&mut self, name: BarName, out: &mut Output) {
        if self.name != name {
            self.name = name;
            self.op_all(BarOp::Name(name), out);
        }
    }

    fn set_progress(&mut self, progress: f32, out: &mut Output) {
        // `progress != this.progress` on floats: NaN always differs.
        #[allow(clippy::float_cmp)]
        if progress != self.progress {
            self.progress = progress;
            self.op_all(BarOp::Progress(progress), out);
        }
    }

    fn set_visible(&mut self, visible: bool, out: &mut Output) {
        if visible != self.visible {
            self.visible = visible;
            let op = if visible {
                self.add_op()
            } else {
                BarOp::Remove
            };
            for p in &self.players {
                out.bar.push((*p, op));
            }
        }
    }

    fn add_player(&mut self, player: Uuid, out: &mut Output) {
        if !self.players.contains(&player) {
            self.players.push(player);
            if self.visible {
                out.bar.push((player, self.add_op()));
            }
        }
    }

    fn remove_player(&mut self, player: Uuid, out: &mut Output) {
        if let Some(i) = self.players.iter().position(|p| *p == player) {
            self.players.remove(i);
            if self.visible {
                out.bar.push((player, BarOp::Remove));
            }
        }
    }
}

/// A raider of the raid: its wave, the health it had when last seen and
/// whether it led its patrol then.
#[derive(Clone, Debug, PartialEq)]
pub struct Member {
    pub uuid: Uuid,
    pub wave: i32,
    pub health: f32,
    pub leader: bool,
}

/// A raider as the group holds it.
#[derive(Clone, Debug, PartialEq)]
pub struct Seen {
    pub position: [f64; 3],
    pub alive: bool,
    pub health: f32,
    /// `tickCount`.
    pub tick_count: i64,
    /// `noActionTime`.
    pub no_action: i64,
    pub ticks_outside: i32,
    /// `isPatrolLeader`.
    pub patrol_leader: bool,
    /// Its `raid` data.
    pub raid: Option<Uuid>,
    /// The wave it saved.
    pub wave: i32,
    /// The player whose hit killed it, once dead.
    pub hero: Option<Uuid>,
}

/// A player of the group.
#[derive(Clone, Debug, PartialEq)]
pub struct RaidPlayer {
    pub uuid: Uuid,
    pub position: [f64; 3],
    pub alive: bool,
    pub spectator: bool,
}

/// A raid as `getRaidAt` and a raider's turn read it.
#[derive(Clone, Debug, PartialEq)]
pub struct Spot {
    pub id: Uuid,
    pub center: [i32; 3],
    pub active: bool,
    pub started: bool,
    pub groups_spawned: i32,
    pub omen_level: i32,
    pub groups: i32,
    /// Its status (VMC-044e6: villagers celebrate a victory, go back to
    /// their day after a loss or stop).
    pub status: Status,
    /// `isBetweenWaves`: a wave was out, none of its raiders is left, and
    /// the next is counting down.
    pub between_waves: bool,
    /// Its captains by wave (`getLeader`), as it last ticked; a raider that
    /// took a banner this tick adds itself (`Note::Captain`, VMC-044e3).
    pub leaders: Vec<(i32, Uuid)>,
}

impl Spot {
    /// `isVictory`.
    pub fn victory(&self) -> bool {
        self.status == Status::Victory
    }

    /// `isLoss`.
    pub fn loss(&self) -> bool {
        self.status == Status::Loss
    }

    /// `isStopped`.
    pub fn stopped(&self) -> bool {
        self.status == Status::Stopped
    }

    /// `isOver`: won or lost.
    pub fn over(&self) -> bool {
        self.victory() || self.loss()
    }

    /// `hasFirstWaveSpawned`.
    pub fn first_wave_spawned(&self) -> bool {
        self.groups_spawned > 0
    }

    /// `getLeader(wave)`.
    pub fn leader(&self, wave: i32) -> Option<Uuid> {
        self.leaders
            .iter()
            .find(|(w, _)| *w == wave)
            .map(|(_, u)| *u)
    }
}

/// `Raids.getNearbyRaid(pos, VALID_RAID_RADIUS_SQR)` (`getRaidAt`): the
/// nearest active raid whose centre is nearer than 96 blocks, the first in
/// id order of the nearest.
pub fn raid_at(spots: &[Spot], pos: [i32; 3]) -> Option<&Spot> {
    let mut best: Option<(&Spot, f64)> = None;
    let mut closest = VALID_RADIUS_SQR;
    for s in spots {
        let d = dist_sq(s.center, pos);
        if s.active && d < closest {
            best = Some((s, d));
            closest = d;
        }
    }
    best.map(|(s, _)| s)
}

/// `Vec3i.distSqr`.
pub fn dist_sq(a: [i32; 3], b: [i32; 3]) -> f64 {
    let d = |i: usize| (a[i] as f64) - (b[i] as f64);
    d(0) * d(0) + d(1) * d(1) + d(2) * d(2)
}

/// `BlockPos.containing`.
pub fn block_of(p: [f64; 3]) -> [i32; 3] {
    p.map(|v| v.floor() as i32)
}

/// What a raider's section tells its raid between ticks.
#[derive(Clone, Debug, PartialEq)]
pub enum Note {
    /// It joined in its turn (`Raider.aiStep`'s `joinRaid`): its health
    /// adds to the total.
    Joined { raid: Uuid, uuid: Uuid, wave: i32 },
    /// It entered a section with the raid's id: it rejoins without adding
    /// health (`addWaveMob(updateHealth = false)`).
    Arrived { raid: Uuid, uuid: Uuid },
    /// It took the ominous banner and leads its wave (`Raider.pickUpItem`'s
    /// `setLeader`, VMC-044e3).
    Captain { raid: Uuid, uuid: Uuid, wave: i32 },
}

impl Note {
    pub fn raid(&self) -> &Uuid {
        match self {
            Note::Joined { raid, .. } | Note::Arrived { raid, .. } | Note::Captain { raid, .. } => {
                raid
            }
        }
    }
}

/// What the raid reads of its group.
pub trait RaidWorld {
    fn difficulty(&self) -> Difficulty;
    /// `hasChunkAt`: the block's chunk is loaded.
    fn loaded(&self, block: [i32; 3]) -> bool;
    /// `isVillage`: at most a section from one with an occupied village POI.
    fn village(&self, block: [i32; 3]) -> bool;
    /// `isPositionEntityTicking`.
    fn entity_ticking(&self, block: [i32; 3]) -> bool;
    /// `hasChunksAt(x0, z0, x1, z1)`.
    fn area_loaded(&self, x0: i32, z0: i32, x1: i32, z1: i32) -> bool;
    /// `getHeight(WORLD_SURFACE, x, z)`.
    fn surface(&self, x: i32, z: i32) -> i32;
    /// The ravager's spawn placement at the block, or snow below and air
    /// at it.
    fn spawnable(&self, block: [i32; 3]) -> bool;
    /// A raider the group holds.
    fn raider(&self, uuid: &Uuid) -> Option<Seen>;
    /// The group's players.
    fn players(&self) -> &[RaidPlayer];
    /// A fresh raider's health.
    fn max_health(&self, kind: RaiderKind) -> f32;
    /// A new raider's uuid.
    fn fresh_uuid(&mut self) -> Uuid;
}

/// A raider a wave spawns: as vanilla's `joinRaid` places it, then
/// `finalizeSpawn` with reason `EVENT` and `applyRaidBuffs` on its first
/// turn.
#[derive(Clone, Debug, PartialEq)]
pub struct Spawn {
    pub kind: RaiderKind,
    pub uuid: Uuid,
    pub position: [f64; 3],
    pub wave: i32,
    /// The wave's captain (`setLeader`): it wears the ominous banner.
    pub leader: bool,
    /// The ravager a rider spawns riding (VMC-044e4), else none.
    pub vehicle: Option<Uuid>,
}

/// The horn (`playSound`) for one player.
#[derive(Clone, Debug, PartialEq)]
pub struct Horn {
    pub player: Uuid,
    pub position: [f64; 3],
    pub seed: i64,
}

/// What a raid's tick sends out.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Output {
    pub spawns: Vec<Spawn>,
    pub bar: Vec<(Uuid, BarOp)>,
    pub horns: Vec<Horn>,
    /// Hero of the Village: the hero and the amplifier.
    pub heroes: Vec<(Uuid, i32)>,
    /// Raiders whose `raid` data clears (`setCurrentRaid(null)`).
    pub leave: Vec<Uuid>,
    /// Raiders' new `ticks_outside_raid`.
    pub outside: Vec<(Uuid, i32)>,
}

/// A raid.
#[derive(Clone, Debug, PartialEq)]
pub struct Raid {
    pub id: Uuid,
    pub random: LegacyRandom,
    pub started: bool,
    pub active: bool,
    pub ticks_active: i64,
    pub omen_level: i32,
    pub groups_spawned: i32,
    pub cooldown: i32,
    pub post_raid: i32,
    pub total_health: f32,
    pub groups: i32,
    pub status: Status,
    pub center: [i32; 3],
    pub heroes: Vec<Uuid>,
    /// Not saved (vanilla's are not).
    pub celebration: i32,
    pub spawn_pos: Option<[i32; 3]>,
    pub bar: Bar,
    /// The members by wave (`groupRaiderMap`) and the captains
    /// (`groupToLeaderMap`), rebuilt from the raiders as they load.
    pub members: Vec<Member>,
    pub leaders: Vec<(i32, Uuid)>,
    /// Members that left because the group no longer held them: their
    /// return adds no health.
    pub away: Vec<Uuid>,
}

fn seed_of(id: &Uuid) -> i64 {
    let mut first = [0u8; 8];
    first.copy_from_slice(&id[..8]);
    i64::from_be_bytes(first)
}

/// `Mth.clamp(float)`: NaN stays NaN (`Math.min`).
fn clamp01(v: f32) -> f32 {
    if v < 0.0 {
        0.0
    } else if v.is_nan() || v > 1.0 {
        if v.is_nan() {
            v
        } else {
            1.0
        }
    } else {
        v
    }
}

impl Raid {
    /// `new Raid(center, difficulty)`: active, 300 ticks before the first
    /// wave, an empty bar.
    pub fn new(id: Uuid, center: [i32; 3], difficulty: Difficulty) -> Raid {
        Raid {
            id,
            random: LegacyRandom::new(seed_of(&id)),
            started: false,
            active: true,
            ticks_active: 0,
            omen_level: 0,
            groups_spawned: 0,
            cooldown: PRE_RAID_TICKS,
            post_raid: 0,
            total_health: 0.0,
            groups: num_groups(difficulty),
            status: Status::Ongoing,
            center,
            heroes: Vec::new(),
            celebration: 0,
            spawn_pos: None,
            bar: Bar {
                players: Vec::new(),
                name: BarName::Raid,
                progress: 0.0,
                visible: true,
            },
            members: Vec::new(),
            leaders: Vec::new(),
            away: Vec::new(),
        }
    }

    pub fn spot(&self) -> Spot {
        Spot {
            id: self.id,
            center: self.center,
            active: self.active,
            started: self.started,
            groups_spawned: self.groups_spawned,
            omen_level: self.omen_level,
            groups: self.groups,
            status: self.status,
            between_waves: self.between_waves(),
            leaders: self.leaders.clone(),
        }
    }

    /// `isBetweenWaves`.
    pub fn between_waves(&self) -> bool {
        self.groups_spawned > 0 && self.alive() == 0 && self.cooldown > 0
    }

    pub fn is_stopped(&self) -> bool {
        self.status == Status::Stopped
    }

    pub fn is_over(&self) -> bool {
        matches!(self.status, Status::Victory | Status::Loss)
    }

    /// `getTotalRaidersAlive`.
    pub fn alive(&self) -> usize {
        self.members.len()
    }

    /// `getLeader(wave)`.
    pub fn leader(&self, wave: i32) -> Option<Uuid> {
        self.leaders
            .iter()
            .find(|(w, _)| *w == wave)
            .map(|(_, u)| *u)
    }

    /// `absorbRaidOmen`'s level: `level + amplifier + 1`, clamped to 0..5
    /// (its statistic is `Valimc.World.Raids.triggered/2`).
    pub fn absorb_omen(&mut self, amplifier: i32) {
        self.omen_level = (self.omen_level + amplifier + 1).clamp(0, MAX_OMEN_LEVEL);
    }

    /// `stop()`.
    pub fn stop(&mut self, out: &mut Output) {
        self.active = false;
        let players = std::mem::take(&mut self.bar.players);
        if self.bar.visible {
            for p in players {
                out.bar.push((p, BarOp::Remove));
            }
        }
        self.status = Status::Stopped;
    }

    fn has_bonus_wave(&self) -> bool {
        self.omen_level > 1
    }

    fn final_wave(&self) -> bool {
        self.groups_spawned == self.groups
    }

    fn has_more_waves(&self) -> bool {
        if self.has_bonus_wave() {
            self.groups_spawned <= self.groups
        } else {
            !self.final_wave()
        }
    }

    fn should_spawn_bonus(&self) -> bool {
        self.final_wave() && self.alive() == 0 && self.has_bonus_wave()
    }

    fn should_spawn_group(&self) -> bool {
        self.cooldown == 0
            && (self.groups_spawned < self.groups || self.should_spawn_bonus())
            && self.alive() == 0
    }

    /// `getHealthOfLivingRaiders`: from `0.0F` (Rust's float `sum` starts
    /// at `-0.0`, which the bar would send for a raid with none left).
    fn living_health(&self) -> f32 {
        self.members.iter().fold(0.0, |a, m| a + m.health)
    }

    /// `updateBossbar`.
    fn update_bar(&mut self, out: &mut Output) {
        let p = clamp01(self.living_health() / self.total_health);
        self.bar.set_progress(p, out);
    }

    fn set_leader(&mut self, wave: i32, uuid: Uuid) {
        self.leaders.retain(|(w, _)| *w != wave);
        self.leaders.push((wave, uuid));
    }

    fn remove_leader(&mut self, wave: i32) {
        self.leaders.retain(|(w, _)| *w != wave);
    }

    /// `addWaveMob(wave, raider, updateHealth)`.
    fn add_member(&mut self, member: Member, health: bool, out: &mut Output) {
        self.members.retain(|m| m.uuid != member.uuid);
        self.away.retain(|u| *u != member.uuid);
        if health {
            self.total_health += member.health;
        }
        self.members.push(member);
        self.update_bar(out);
    }

    /// `removeFromRaid(raider, removeFromTotalHealth)`: false if it was no
    /// member.
    fn remove_member(&mut self, uuid: &Uuid, health: bool, out: &mut Output) -> Option<Member> {
        let i = self.members.iter().position(|m| m.uuid == *uuid)?;
        let m = self.members.remove(i);
        if health {
            self.total_health -= m.health;
        }
        self.update_bar(out);
        Some(m)
    }

    /// What its raiders' sections told it since the last tick, and the
    /// raiders that died or were hurt meanwhile (vanilla's `die` and
    /// `hurtServer` during the entity phase before).
    pub fn settle(&mut self, world: &dyn RaidWorld, notes: &[Note], out: &mut Output) {
        if self.is_stopped() {
            return;
        }
        let me = self.id;
        for note in notes.iter().filter(|n| *n.raid() == me) {
            match note {
                Note::Joined { uuid, wave, .. } => {
                    let Some(seen) = world.raider(uuid) else {
                        continue;
                    };
                    let m = Member {
                        uuid: *uuid,
                        wave: *wave,
                        health: seen.health,
                        leader: seen.patrol_leader,
                    };
                    self.add_member(m, true, out);
                }
                Note::Arrived { uuid, .. } => {
                    if self.members.iter().any(|m| m.uuid == *uuid) {
                        continue;
                    }
                    let Some(seen) = world.raider(uuid) else {
                        continue;
                    };
                    if !seen.alive || seen.raid != Some(self.id) {
                        continue;
                    }
                    let m = Member {
                        uuid: *uuid,
                        wave: seen.wave,
                        health: seen.health,
                        leader: seen.patrol_leader,
                    };
                    self.add_member(m, false, out);
                    if seen.patrol_leader {
                        self.set_leader(seen.wave, *uuid);
                    }
                }
                Note::Captain { uuid, wave, .. } => {
                    if let Some(m) = self.members.iter_mut().find(|m| m.uuid == *uuid) {
                        m.leader = true;
                    }
                    self.set_leader(*wave, *uuid);
                }
            }
        }
        // Hurts first: vanilla's bar takes the living raiders' health before
        // the hit lands.
        let seen: Vec<(Uuid, Option<Seen>)> = self
            .members
            .iter()
            .map(|m| (m.uuid, world.raider(&m.uuid)))
            .collect();
        let hurt = self.active
            && self.members.iter().zip(&seen).any(|(m, (_, s))| {
                s.as_ref()
                    .is_some_and(|s| s.raid == Some(self.id) && s.health < m.health)
            });
        if hurt {
            let p = clamp01(self.living_health() / self.total_health);
            self.bar.set_progress(p, out);
        }
        for (uuid, s) in seen {
            let Some(s) = s else { continue };
            if s.raid != Some(self.id) {
                self.members.retain(|m| m.uuid != uuid);
                continue;
            }
            if let Some(m) = self.members.iter_mut().find(|m| m.uuid == uuid) {
                m.health = s.health.max(0.0);
                m.leader = s.patrol_leader;
            }
            if !s.alive {
                let wave = self
                    .members
                    .iter()
                    .find(|m| m.uuid == uuid)
                    .map_or(s.wave, |m| m.wave);
                if s.patrol_leader {
                    self.remove_leader(wave);
                }
                if let Some(hero) = s.hero {
                    if !self.heroes.contains(&hero) {
                        self.heroes.push(hero);
                    }
                }
                if self.remove_member(&uuid, false, out).is_some() {
                    out.leave.push(uuid);
                }
            }
        }
    }

    /// `Raid.tick(level)`. `spots` holds every raid of the group as
    /// `getRaidAt` reads them, this one's kept current.
    pub fn tick(&mut self, world: &mut dyn RaidWorld, spots: &mut [Spot], out: &mut Output) {
        if self.is_stopped() {
            return;
        }
        if self.status == Status::Ongoing {
            let was_active = self.active;
            self.active = world.loaded(self.center);
            if world.difficulty() == Difficulty::Peaceful {
                self.stop(out);
                return;
            }
            if was_active != self.active {
                self.bar.set_visible(self.active, out);
            }
            if !self.active {
                return;
            }
            if !world.village(self.center) {
                self.move_center(world);
            }
            if !world.village(self.center) && self.village_known(world) {
                if self.groups_spawned > 0 {
                    self.status = Status::Loss;
                } else {
                    self.stop(out);
                }
            }
            self.ticks_active += 1;
            if self.ticks_active >= TIMEOUT_TICKS {
                self.stop(out);
                return;
            }
            let alive = self.alive();
            if alive == 0 && self.has_more_waves() {
                if self.cooldown <= 0 {
                    if self.cooldown == 0 && self.groups_spawned > 0 {
                        self.cooldown = PRE_RAID_TICKS;
                        self.bar.set_name(BarName::Raid, out);
                        return;
                    }
                } else {
                    let cached = self.spawn_pos.is_some();
                    let mut find = !cached && self.cooldown % 5 == 0;
                    if let Some(p) = self.spawn_pos {
                        if !world.entity_ticking(p) {
                            find = true;
                        }
                    }
                    if find {
                        self.spawn_pos = self.find_spawn_pos(world, 8);
                    }
                    if self.cooldown == PRE_RAID_TICKS || self.cooldown % 20 == 0 {
                        self.update_players(&*world, spots, out);
                    }
                    self.cooldown -= 1;
                    let p = clamp01((PRE_RAID_TICKS - self.cooldown) as f32 / 300.0);
                    self.bar.set_progress(p, out);
                }
            }
            if self.ticks_active % 20 == 0 {
                self.update_players(&*world, spots, out);
                self.update_raiders(&*world, out);
                let name = if alive > 0 && alive <= 2 {
                    BarName::Remaining(alive as i32)
                } else {
                    BarName::Raid
                };
                self.bar.set_name(name, out);
            }
            let mut sounded = false;
            let mut attempt = 0;
            while self.should_spawn_group() {
                let pos = match self.spawn_pos {
                    Some(p) => Some(p),
                    None => self.find_spawn_pos(world, 20),
                };
                match pos {
                    Some(p) => {
                        self.started = true;
                        self.spawn_group(world, p, out);
                        if !sounded {
                            self.play_sound(&*world, p, out);
                            sounded = true;
                        }
                    }
                    None => attempt += 1,
                }
                if attempt > 5 {
                    self.stop(out);
                    break;
                }
            }
            // `raidersAlive` as it was before the waves spawned.
            if self.started && !self.has_more_waves() && alive == 0 {
                if self.post_raid < POST_RAID_TICKS {
                    self.post_raid += 1;
                } else {
                    self.status = Status::Victory;
                    for hero in &self.heroes {
                        out.heroes.push((*hero, self.omen_level - 1));
                    }
                }
            }
        } else if self.is_over() {
            self.celebration += 1;
            if self.celebration >= CELEBRATION_TICKS {
                self.stop(out);
                return;
            }
            if self.celebration % 20 == 0 {
                self.update_players(&*world, spots, out);
                self.bar.set_visible(true, out);
                if self.status == Status::Victory {
                    self.bar.set_progress(0.0, out);
                    self.bar.set_name(BarName::Victory, out);
                } else {
                    self.bar.set_name(BarName::Defeat, out);
                }
            }
        }
    }

    /// `updatePlayers`: the living players whose `getRaidAt` is this raid.
    fn update_players(&mut self, world: &dyn RaidWorld, spots: &mut [Spot], out: &mut Output) {
        let me = self.spot();
        if let Some(s) = spots.iter_mut().find(|s| s.id == self.id) {
            *s = me;
        }
        let valid: Vec<Uuid> = world
            .players()
            .iter()
            .filter(|p| {
                p.alive && raid_at(spots, block_of(p.position)).is_some_and(|s| s.id == self.id)
            })
            .map(|p| p.uuid)
            .collect();
        for p in &valid {
            if !self.bar.players.contains(p) {
                self.bar.add_player(*p, out);
            }
        }
        let current = self.bar.players.clone();
        for p in current {
            if !valid.contains(&p) {
                self.bar.remove_player(p, out);
            }
        }
    }

    /// Whether every village section `move_center` could have found is
    /// loaded: vanilla reads POIs of chunks that are not from their file,
    /// here a village is what loaded villagers hold, so a raid whose
    /// surroundings still load goes on.
    fn village_known(&self, world: &dyn RaidWorld) -> bool {
        let [x, _, z] = crate::mobs::ai::pois::section(self.center).map(|s| s * 16);
        world.area_loaded(x - 48, z - 48, x + 63, z + 63)
    }

    /// `moveRaidCenterToNearbyVillageSection`: the village section within
    /// two whose centre is nearest, the first of the nearest.
    fn move_center(&mut self, world: &dyn RaidWorld) {
        let section = crate::mobs::ai::pois::section(self.center);
        let mut best: Option<([i32; 3], f64)> = None;
        for s in crate::mobs::ai::pois::cube(section, 2) {
            let c = [s[0] * 16 + 8, s[1] * 16 + 8, s[2] * 16 + 8];
            if !world.village(c) {
                continue;
            }
            let d = dist_sq(c, self.center);
            if best.is_none_or(|(_, b)| d < b) {
                best = Some((c, d));
            }
        }
        if let Some((c, _)) = best {
            self.center = c;
        }
    }

    /// `updateRaiders`, every 20 ticks.
    fn update_raiders(&mut self, world: &dyn RaidWorld, out: &mut Output) {
        let mut remove: Vec<(Uuid, bool)> = Vec::new();
        for m in &self.members {
            match world.raider(&m.uuid) {
                None => remove.push((m.uuid, true)),
                Some(s) => {
                    let at = block_of(s.position);
                    if dist_sq(self.center, at) >= REMOVAL_SQR {
                        remove.push((m.uuid, false));
                    } else if s.tick_count > SETTLED_AGE {
                        let mut outside = s.ticks_outside;
                        if !world.village(at) && s.no_action > MAX_NO_ACTION {
                            outside += 1;
                            out.outside.push((m.uuid, outside));
                        }
                        if outside >= OUTSIDE_TIMEOUT {
                            remove.push((m.uuid, false));
                        }
                    }
                }
            }
        }
        for (uuid, absent) in remove {
            if let Some(m) = self.remove_member(&uuid, true, out) {
                if absent {
                    self.away.push(uuid);
                } else {
                    out.leave.push(uuid);
                }
                if m.leader {
                    self.remove_leader(m.wave);
                }
            }
        }
    }

    /// `findRandomSpawnPos(level, maxTries)`.
    fn find_spawn_pos(&mut self, world: &dyn RaidWorld, tries: i32) -> Option<[i32; 3]> {
        let seconds = self.cooldown / 20;
        let how_far: f32 = 0.22_f32 * seconds as f32 - 0.24_f32;
        let start = self.random.float() * (std::f64::consts::PI * 2.0) as f32;
        let step = how_far.floor() as i32;
        let [cx, cy, cz] = self.center;
        for i in 0..tries {
            let angle: f32 = start + std::f32::consts::PI * i as f32 / 8.0;
            let x = cx
                + (mth::cos(angle as f64) * 32.0 * how_far).floor() as i32
                + self.random.int(3) * step;
            let z = cz
                + (mth::sin(angle as f64) * 32.0 * how_far).floor() as i32
                + self.random.int(3) * step;
            let y = world.surface(x, z);
            if (y - cy).abs() > 96 {
                continue;
            }
            let p = [x, y, z];
            if (!world.village(p) || seconds <= 7)
                && world.area_loaded(x - 10, z - 10, x + 10, z + 10)
                && world.entity_ticking(p)
                && world.spawnable(p)
            {
                return Some(p);
            }
        }
        None
    }

    /// `getPotentialBonusSpawns`, on the raid's random.
    fn bonus_spawns(&mut self, kind: RaiderKind, wave: i32, d: Difficulty, bonus: bool) -> i32 {
        let easy = d == Difficulty::Easy;
        let normal = d == Difficulty::Normal;
        let n = match kind {
            RaiderKind::Vindicator | RaiderKind::Pillager => {
                if easy {
                    self.random.int(2)
                } else if normal {
                    1
                } else {
                    2
                }
            }
            RaiderKind::Evoker => return 0,
            RaiderKind::Witch => {
                if easy || wave <= 2 || wave == 4 {
                    return 0;
                }
                1
            }
            RaiderKind::Ravager => i32::from(!easy && bonus),
        };
        if n > 0 {
            self.random.int(n + 1)
        } else {
            0
        }
    }

    /// `spawnGroup(level, pos)`: each type's default count and bonus
    /// spawns, the first that can lead is the captain, each joins at the
    /// spawn position. A ravager of wave `getNumGroups(NORMAL)` carries a
    /// pillager, of `getNumGroups(HARD)` and later an evoker (the wave's
    /// first ravager) or a vindicator; the rider joins too, snapped to the
    /// spawn's bottom centre, and rides it (VMC-044e4).
    fn spawn_group(&mut self, world: &mut dyn RaidWorld, pos: [i32; 3], out: &mut Output) {
        let mut leader_set = false;
        let wave = self.groups_spawned + 1;
        self.total_health = 0.0;
        let difficulty = world.difficulty();
        let bonus = self.should_spawn_bonus();
        let at = [
            pos[0] as f64 + 0.5,
            pos[1] as f64 + 1.0,
            pos[2] as f64 + 0.5,
        ];
        for kind in RaiderKind::ALL {
            let index = if bonus { self.groups } else { wave } as usize;
            let default = kind.per_wave().get(index).copied().unwrap_or(0);
            let n = default + self.bonus_spawns(kind, wave, difficulty, bonus);
            let mut ravagers = 0;
            for _ in 0..n {
                let uuid = world.fresh_uuid();
                let leader = !leader_set && kind.can_lead();
                if leader {
                    self.set_leader(wave, uuid);
                    leader_set = true;
                }
                let m = Member {
                    uuid,
                    wave,
                    health: world.max_health(kind),
                    leader,
                };
                self.add_member(m, true, out);
                out.spawns.push(Spawn {
                    kind,
                    uuid,
                    position: at,
                    wave,
                    leader,
                    vehicle: None,
                });
                if kind == RaiderKind::Ravager {
                    let rider = if wave == num_groups(Difficulty::Normal) {
                        Some(RaiderKind::Pillager)
                    } else if wave >= num_groups(Difficulty::Hard) {
                        Some(if ravagers == 0 {
                            RaiderKind::Evoker
                        } else {
                            RaiderKind::Vindicator
                        })
                    } else {
                        None
                    };
                    ravagers += 1;
                    if let Some(rider) = rider {
                        self.spawn_rider(world, rider, uuid, pos, wave, out);
                    }
                }
            }
        }
        self.spawn_pos = None;
        self.groups_spawned += 1;
        self.update_bar(out);
    }

    /// A ravager's rider: it joins the wave (`joinRaid`), `snapTo(pos, 0,
    /// 0)` puts it at the spawn's bottom centre and it starts riding.
    fn spawn_rider(
        &mut self,
        world: &mut dyn RaidWorld,
        kind: RaiderKind,
        vehicle: Uuid,
        pos: [i32; 3],
        wave: i32,
        out: &mut Output,
    ) {
        let uuid = world.fresh_uuid();
        let m = Member {
            uuid,
            wave,
            health: world.max_health(kind),
            leader: false,
        };
        self.add_member(m, true, out);
        out.spawns.push(Spawn {
            kind,
            uuid,
            position: [pos[0] as f64 + 0.5, pos[1] as f64, pos[2] as f64 + 0.5],
            wave,
            leader: false,
            vehicle: Some(vehicle),
        });
    }

    /// `playSound(level, pos)`: the horn 13 blocks from each player toward
    /// the spawn, for those within 64 blocks across or in the bar.
    fn play_sound(&mut self, world: &dyn RaidWorld, pos: [i32; 3], out: &mut Output) {
        let seed = self.random.long();
        let raid = [
            pos[0] as f64 + 0.5,
            pos[1] as f64 + 0.5,
            pos[2] as f64 + 0.5,
        ];
        for p in world.players() {
            let [px, py, pz] = p.position;
            let dist = ((raid[0] - px) * (raid[0] - px) + (raid[2] - pz) * (raid[2] - pz)).sqrt();
            let x = px + 13.0 / dist * (raid[0] - px);
            let z = pz + 13.0 / dist * (raid[2] - pz);
            if dist <= 64.0 || self.bar.players.contains(&p.uuid) {
                out.horns.push(Horn {
                    player: p.uuid,
                    position: [x, py, z],
                    seed,
                });
            }
        }
    }

    // ## The record

    /// The raid as its section's record keeps it (`Valimc.World.Raids`):
    /// vanilla's saved fields with its id, random, members and bar.
    pub fn to_value(&self) -> Value {
        let uuid = |u: &Uuid| Value::Binary(u.to_vec());
        let ivec = |p: [i32; 3]| Value::ivec3(p.map(i64::from));
        let name = |n: BarName| match n {
            BarName::Raid => Value::atom("raid"),
            BarName::Remaining(k) => Value::tuple([Value::atom("remaining"), Value::Int(k as i64)]),
            BarName::Victory => Value::atom("victory"),
            BarName::Defeat => Value::atom("defeat"),
        };
        let members = self
            .members
            .iter()
            .map(|m| {
                Value::tuple([
                    uuid(&m.uuid),
                    Value::Int(m.wave as i64),
                    Value::Float(m.health as f64),
                    Value::bool(m.leader),
                ])
            })
            .collect();
        let leaders = self
            .leaders
            .iter()
            .map(|(w, u)| Value::tuple([Value::Int(*w as i64), uuid(u)]))
            .collect();
        Value::Map(Map::from_atoms([
            ("id", uuid(&self.id)),
            ("random", Value::Int(self.random.seed as i64)),
            ("started", Value::bool(self.started)),
            ("active", Value::bool(self.active)),
            ("ticks_active", Value::Int(self.ticks_active)),
            ("omen_level", Value::Int(self.omen_level as i64)),
            ("groups_spawned", Value::Int(self.groups_spawned as i64)),
            ("cooldown", Value::Int(self.cooldown as i64)),
            ("post_raid", Value::Int(self.post_raid as i64)),
            ("total_health", Value::Float(self.total_health as f64)),
            ("groups", Value::Int(self.groups as i64)),
            ("status", Value::atom(self.status.name())),
            ("center", ivec(self.center)),
            (
                "heroes",
                Value::List(self.heroes.iter().map(uuid).collect()),
            ),
            ("celebration", Value::Int(self.celebration as i64)),
            ("spawn_pos", Value::or_nil(self.spawn_pos, ivec)),
            ("members", Value::List(members)),
            ("leaders", Value::List(leaders)),
            ("away", Value::List(self.away.iter().map(uuid).collect())),
            (
                "bar",
                Value::Map(Map::from_atoms([
                    (
                        "players",
                        Value::List(self.bar.players.iter().map(uuid).collect()),
                    ),
                    ("name", name(self.bar.name)),
                    ("progress", Value::Float(self.bar.progress as f64)),
                    ("visible", Value::bool(self.bar.visible)),
                ])),
            ),
        ]))
    }

    /// The raid of a record (`to_value`'s), None if it is not one.
    pub fn from_value(v: &Value) -> Option<Raid> {
        let m = v.as_map()?;
        let get = |k: &str| m.get_atom(k);
        let int = |k: &str| get(k).and_then(Value::as_int);
        let uuid = |v: &Value| -> Option<Uuid> { v.as_binary()?.try_into().ok() };
        let ivec = |v: &Value| -> Option<[i32; 3]> { v.as_ivec3().map(|p| p.map(|c| c as i32)) };
        let list = |k: &str| get(k).and_then(Value::as_list).unwrap_or(&[]);
        let bar = get("bar")?.as_map()?;
        let name = match bar.get_atom("name")? {
            v if v.is_atom("raid") => BarName::Raid,
            v if v.is_atom("victory") => BarName::Victory,
            v if v.is_atom("defeat") => BarName::Defeat,
            v => {
                let [_, n] = v.as_tuple_n::<2>()?;
                BarName::Remaining(n.as_int()? as i32)
            }
        };
        let members = list("members")
            .iter()
            .map(|t| {
                let [u, w, h, l] = t.as_tuple_n::<4>()?;
                Some(Member {
                    uuid: uuid(u)?,
                    wave: w.as_int()? as i32,
                    health: h.as_number()? as f32,
                    leader: l.as_bool()?,
                })
            })
            .collect::<Option<Vec<_>>>()?;
        let leaders = list("leaders")
            .iter()
            .map(|t| {
                let [w, u] = t.as_tuple_n::<2>()?;
                Some((w.as_int()? as i32, uuid(u)?))
            })
            .collect::<Option<Vec<_>>>()?;
        let uuids = |k: &str| list(k).iter().map(uuid).collect::<Option<Vec<_>>>();
        let spawn_pos = match get("spawn_pos") {
            Some(v) if !v.is_nil() => Some(ivec(v)?),
            _ => None,
        };
        Some(Raid {
            id: uuid(get("id")?)?,
            random: LegacyRandom::from_state(int("random")? as u64)?,
            started: get("started")?.as_bool()?,
            active: get("active")?.as_bool()?,
            ticks_active: int("ticks_active")?,
            omen_level: int("omen_level")? as i32,
            groups_spawned: int("groups_spawned")? as i32,
            cooldown: int("cooldown")? as i32,
            post_raid: int("post_raid")? as i32,
            total_health: get("total_health")?.as_number()? as f32,
            groups: int("groups")? as i32,
            status: Status::of(get("status")?.as_atom()?.as_str())?,
            center: ivec(get("center")?)?,
            heroes: uuids("heroes")?,
            celebration: int("celebration").unwrap_or(0) as i32,
            spawn_pos,
            bar: Bar {
                players: bar
                    .get_atom("players")
                    .and_then(Value::as_list)
                    .unwrap_or(&[])
                    .iter()
                    .map(uuid)
                    .collect::<Option<Vec<_>>>()?,
                name,
                progress: bar.get_atom("progress")?.as_number()? as f32,
                visible: bar.get_atom("visible")?.as_bool()?,
            },
            members,
            leaders,
            away: uuids("away")?,
        })
    }
}

/// A record's id, without decoding the rest.
pub fn id_of(v: &Value) -> Option<Uuid> {
    v.as_map()?.get_atom("id")?.as_binary()?.try_into().ok()
}
