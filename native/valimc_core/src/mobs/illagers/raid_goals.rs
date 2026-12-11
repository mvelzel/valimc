//! A raider's raid goals (VMC-044e3, vanilla's `Raider` inner goals and
//! `PathfindToRaidGoal`), which every raider family registers after its
//! patrol:
//!
//! - **Banner** (`ObtainRaidLeaderBannerGoal`, priority 1): while its wave
//!   has no living captain and it may lead, an ominous banner item within
//!   its follow range (8 vertically) it can reach; one it cannot reach is
//!   skipped for 600 ticks. Within 1.414 it takes it (`pickUpItem`): its old
//!   head item drops by its chance and it captains its wave.
//! - **March** (`PathfindToRaidGoal`, 3): outside the village, with no
//!   target and no rider steering it, toward the raid's centre fifteen
//!   blocks at a time, recruiting the raiders within 16 that may join every
//!   20 ticks of its age.
//! - **Village** (`RaiderMoveThroughVillageGoal`, 4): a random `home` POI
//!   within 48 that it has not visited among its last three, walked to at
//!   1.05 in steps toward it.
//! - **Celebration** (`RaiderCelebration`, 5): after a lost raid with no
//!   target, the synced celebrating flag, its celebrate sound and jumps.

use super::raider::{self, RaiderChange};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::goal::{Goal, MOVE};
use crate::mobs::ai::navigation;
use crate::mobs::ai::paths::{bottom_center, NavPath};
use crate::mobs::ai::pois;
use crate::mobs::ai::random_pos;
use crate::mobs::ai::turn::{Kinds, Seen, Turn};
use crate::mobs::kinds::Registration;
use crate::mobs::living::items;
use crate::mobs::raids::{self, Note};
use crate::mobs::sensing::{inflate, intersects, Entity, SensedItem, Uuid};
use crate::mobs::term::Value;
use crate::physics::Aabb;

/// `(float) (Math.PI / 10)` and `(float) (Math.PI / 2)`, widened.
const TENTH_PI: f64 = (std::f64::consts::PI / 10.0) as f32 as f64;
const HALF_PI: f64 = std::f64::consts::FRAC_PI_2 as f32 as f64;

/// The four raid goals in `Raider.registerGoals` order.
pub fn registrations(
    raiders: &[u16],
    can_lead: bool,
    celebrate: &'static str,
) -> Vec<Registration> {
    vec![
        Registration::new(
            1,
            "ObtainRaidLeaderBannerGoal",
            MOVE,
            ObtainBanner::new(can_lead),
        ),
        Registration::new(3, "PathfindToRaidGoal", MOVE, PathfindToRaid::new(raiders)),
        Registration::new(
            4,
            "RaiderMoveThroughVillageGoal",
            MOVE,
            MoveThroughVillage::new(f(1.05), 1),
        ),
        Registration::new(5, "RaiderCelebration", MOVE, Celebration::new(celebrate)),
    ]
}

/// `hasActiveRaid` with its raid not over.
fn raid_going(t: &Turn) -> Option<raids::Spot> {
    raider::active_raid(t).filter(|s| !s.over()).cloned()
}

// ## PathfindToRaidGoal

/// `PathfindToRaidGoal`.
#[derive(Clone, Debug, PartialEq)]
pub struct PathfindToRaid {
    pub raiders: Vec<u16>,
    pub recruitment_tick: i64,
}

impl PathfindToRaid {
    pub fn new(raiders: &[u16]) -> PathfindToRaid {
        PathfindToRaid {
            raiders: raiders.to_vec(),
            recruitment_tick: 0,
        }
    }

    // `recruitNearby`: the raiders within 16 with no active raid that may
    // join join at the raid's current wave.
    fn recruit(&self, t: &mut Turn, spot: &raids::Spot) {
        if !spot.active {
            return;
        }
        let b = inflate(&t.bbox(), 16.0, 16.0, 16.0);
        let found: Vec<Uuid> = t
            .mobs_in(Kinds::Types(&self.raiders), &b)
            .into_iter()
            .filter(|m| raider::may_be_recruited(t, m))
            .map(|m| m.reference.uuid)
            .collect();
        for uuid in found {
            t.effect(Effect::Own {
                mob: uuid,
                change: Box::new(RaiderChange::JoinRaid {
                    raid: spot.id,
                    wave: spot.groups_spawned,
                }),
            });
            t.level.raid_notes.push(Note::Joined {
                raid: spot.id,
                uuid,
                wave: spot.groups_spawned,
            });
        }
    }
}

impl Goal for PathfindToRaid {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        t.mind.target.is_none()
            && t.mob.body.mob.riding.controller.is_none()
            && raid_going(t).is_some()
            && !pois::village(t.level, t.block())
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        raid_going(t).is_some() && !pois::village(t.level, t.block())
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(spot) = raider::active_raid(t).cloned() else {
            return;
        };
        if t.mind.tick > self.recruitment_tick {
            self.recruitment_tick = t.mind.tick + 20;
            self.recruit(t, &spot);
        }
        if navigation::done(t) {
            let centre = bottom_center(spot.center);
            if let Some(p) = random_pos::default_towards(t, 15, 4, centre, HALF_PI) {
                navigation::move_to(t, p, 1.0);
            }
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Raider.PathfindToRaid"
    }
}

// ## RaiderMoveThroughVillageGoal

/// `RaiderMoveThroughVillageGoal(speed, distanceToPoi)`.
#[derive(Clone, Debug, PartialEq)]
pub struct MoveThroughVillage {
    pub speed: f64,
    pub distance: i32,
    pub poi: [i32; 3],
    pub visited: Vec<[i32; 3]>,
    pub stuck: bool,
}

impl MoveThroughVillage {
    pub fn new(speed: f64, distance: i32) -> MoveThroughVillage {
        MoveThroughVillage {
            speed,
            distance,
            poi: [0; 3],
            visited: Vec::new(),
            stuck: false,
        }
    }

    // `hasSuitablePoi`: `getRandom(HOME, not visited, ANY, its block, 48,
    // its random)`.
    fn suitable(&mut self, t: &mut Turn) -> bool {
        let at = t.block();
        let found = pois::in_range_hashed(t.level, &["minecraft:home"], at, 48);
        let mut list: Vec<[i32; 3]> = found.into_iter().map(|(_, p)| p).collect();
        // `Util.shuffle`.
        for i in (2..=list.len()).rev() {
            let j = t.int(i as i32) as usize;
            list.swap(i - 1, j);
        }
        match list.into_iter().find(|p| !self.visited.contains(p)) {
            Some(p) => {
                self.poi = p;
                true
            }
            None => false,
        }
    }

    // `BlockPos.closerToCenterThan(position, distance)`.
    fn near(&self, t: &Turn, distance: f64) -> bool {
        let c = self.poi.map(|v| v as f64 + 0.5);
        let p = t.pos();
        let d = (0..3).map(|i| (c[i] - p[i]).powi(2)).sum::<f64>();
        d < distance * distance
    }
}

impl Goal for MoveThroughVillage {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        // `updateVisited`.
        if self.visited.len() > 2 {
            self.visited.remove(0);
        }
        raid_going(t).is_some() && self.suitable(t) && t.mind.target.is_none()
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        if navigation::done(t) {
            return false;
        }
        let reach = t.width + self.distance as f64;
        t.mind.target.is_none() && !self.near(t, reach) && !self.stuck
    }

    fn stop(&mut self, t: &mut Turn) {
        if self.near(t, self.distance as f64) {
            self.visited.push(self.poi);
        }
    }

    fn start(&mut self, t: &mut Turn) {
        t.mind.no_action = 0;
        navigation::move_to(t, self.poi.map(f64::from), self.speed);
        self.stuck = false;
    }

    fn tick(&mut self, t: &mut Turn) {
        if !navigation::done(t) {
            return;
        }
        let towards = bottom_center(self.poi);
        let next = random_pos::default_towards(t, 16, 7, towards, TENTH_PI)
            .or_else(|| random_pos::default_towards(t, 8, 7, towards, HALF_PI));
        match next {
            Some(p) => {
                navigation::move_to(t, p, self.speed);
            }
            None => self.stuck = true,
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Raider.MoveThroughVillage"
    }
}

// ## ObtainRaidLeaderBannerGoal

/// `ObtainRaidLeaderBannerGoal`: the banner it pursues by its item's uuid,
/// the path it set out on and the banners it found unreachable, by uuid,
/// until a game time.
#[derive(Clone, Debug, PartialEq)]
pub struct ObtainBanner {
    pub can_lead: bool,
    pub unreachable: Vec<(Uuid, i64)>,
    pub path: Option<NavPath>,
    pub pursued: Option<Uuid>,
}

impl ObtainBanner {
    pub fn new(can_lead: bool) -> ObtainBanner {
        ObtainBanner {
            can_lead,
            unreachable: Vec::new(),
            path: None,
            pursued: None,
        }
    }

    // `cannotPickUpBanner`.
    fn cannot(&self, t: &Turn) -> bool {
        let Some(spot) = raid_going(t) else {
            return true;
        };
        if !self.can_lead || raider::wears_banner(t) {
            return true;
        }
        raider::living_leader(t, &spot).is_some()
    }

    // `pathToBanner.isDone()`: the path it set out on, followed while the
    // navigation still holds it.
    fn path_done(&mut self, t: &Turn) -> bool {
        let Some(own) = &mut self.path else {
            return true;
        };
        if let Some(held) = navigation::path(t) {
            if held.nodes == own.nodes {
                own.index = held.index;
            }
        }
        own.done()
    }
}

/// `Raider.ALLOWED_ITEMS`: an ominous banner item without a pickup delay.
fn allowed(t: &Turn, item: &SensedItem) -> bool {
    item.pickup_delay == 0 && item.count > 0 && raider::is_banner(t, &stack_of(item))
}

fn stack_of(item: &SensedItem) -> Value {
    items::new_stack(item.item, item.count, item.components.clone())
}

fn item_box(item: &SensedItem) -> Aabb {
    let half = SensedItem::WIDTH / 2.0;
    let [x, y, z] = item.position;
    Aabb::new(
        [x - half, y, z - half],
        [x + half, y + SensedItem::HEIGHT, z + half],
    )
}

impl Goal for ObtainBanner {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if self.cannot(t) {
            return false;
        }
        let follow = t.attribute("minecraft:follow_range");
        let b = inflate(&t.bbox(), follow, 8.0, follow);
        let banners: Vec<SensedItem> = t
            .sensing
            .items
            .iter()
            .filter(|i| intersects(&item_box(i), &b) && allowed(t, i))
            .cloned()
            .collect();
        let now = t.level.time;
        let mut kept = Vec::new();
        for banner in banners {
            let until = self
                .unreachable
                .iter()
                .find(|(u, _)| *u == banner.uuid)
                .map_or(i64::MIN, |(_, until)| *until);
            if now < until {
                kept.push((banner.uuid, until));
                continue;
            }
            let seen = Seen::of(Entity::Item(&banner));
            let path = navigation::path_to_entity(t, &seen, 1);
            if let Some(path) = path.filter(|p| p.reached) {
                self.path = Some(path);
                self.pursued = Some(banner.uuid);
                return true;
            }
            kept.push((banner.uuid, now + 600));
        }
        self.unreachable = kept;
        false
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        let Some(pursued) = self.pursued else {
            return false;
        };
        if self.path.is_none()
            || !t
                .sensing
                .items
                .iter()
                .any(|i| i.uuid == pursued && i.count > 0)
        {
            return false;
        }
        !self.path_done(t) && !self.cannot(t)
    }

    fn start(&mut self, t: &mut Turn) {
        navigation::follow(t, self.path.clone(), f(1.15));
    }

    fn stop(&mut self, _t: &mut Turn) {
        self.path = None;
        self.pursued = None;
    }

    fn tick(&mut self, t: &mut Turn) {
        let Some(pursued) = self.pursued else { return };
        let Some(item) = t.sensing.items.iter().find(|i| i.uuid == pursued).cloned() else {
            return;
        };
        if item.count <= 0 {
            return;
        }
        let p = t.pos();
        let d = (0..3)
            .map(|i| (item.position[i] - p[i]).powi(2))
            .sum::<f64>();
        if d < 1.414 * 1.414 {
            raider::pick_up_banner(t, &item);
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Raider.ObtainBanner"
    }
}

// ## RaiderCelebration

/// `RaiderCelebration`: its family's celebrate sound.
#[derive(Clone, Debug, PartialEq)]
pub struct Celebration {
    pub sound: &'static str,
}

impl Celebration {
    pub fn new(sound: &'static str) -> Celebration {
        Celebration { sound }
    }
}

impl Goal for Celebration {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        crate::mobs::living::mob::alive(&t.mob.body.mob)
            && t.mind.target.is_none()
            && raider::current_raid(t).is_some_and(raids::Spot::loss)
    }

    fn start(&mut self, t: &mut Turn) {
        t.mob.body.data.set("celebrating", Value::bool(true));
    }

    fn stop(&mut self, t: &mut Turn) {
        t.mob.body.data.set("celebrating", Value::bool(false));
    }

    fn tick(&mut self, t: &mut Turn) {
        let sound = self.adjusted(100) as i32;
        if t.int(sound) == 0 {
            if let Some(id) = t.level.facts.sounds.id(self.sound) {
                crate::mobs::ai::think::make_sound(t, id);
            }
        }
        let jump = self.adjusted(50) as i32;
        if t.mob.body.mob.riding.vehicle_id.is_none() && t.int(jump) == 0 {
            t.jump();
        }
    }

    fn name(&self) -> &'static str {
        "Valimc.AI.Mobs.Raider.Celebration"
    }
}

/// A raider family's goals with the raid goals after its patrol (its first
/// goal), as `Raider.registerGoals` adds them after `PatrollingMonster`'s.
pub fn with(
    mut goals: Vec<Registration>,
    raiders: &[u16],
    can_lead: bool,
    celebrate: &'static str,
) -> Vec<Registration> {
    let at = 1.min(goals.len());
    let tail = goals.split_off(at);
    goals.extend(registrations(raiders, can_lead, celebrate));
    goals.extend(tail);
    goals
}
