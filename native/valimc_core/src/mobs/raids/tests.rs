use super::*;
use std::collections::HashMap;

/// A flat world: a stone floor at y 63 (surface 64), loaded and ticking
/// within `radius` of the origin, a village within `village` blocks of
/// the origin.
struct Flat {
    radius: i32,
    village: i32,
    difficulty: Difficulty,
    raiders: HashMap<Uuid, Seen>,
    players: Vec<RaidPlayer>,
    next: u8,
}

impl Flat {
    fn new() -> Flat {
        Flat {
            radius: 200,
            village: 40,
            difficulty: Difficulty::Normal,
            raiders: HashMap::new(),
            players: Vec::new(),
            next: 0,
        }
    }
}

impl RaidWorld for Flat {
    fn difficulty(&self) -> Difficulty {
        self.difficulty
    }
    fn loaded(&self, b: [i32; 3]) -> bool {
        b[0].abs() <= self.radius && b[2].abs() <= self.radius
    }
    fn village(&self, b: [i32; 3]) -> bool {
        b[0].abs() <= self.village && b[2].abs() <= self.village
    }
    fn entity_ticking(&self, b: [i32; 3]) -> bool {
        self.loaded(b)
    }
    fn area_loaded(&self, x0: i32, z0: i32, x1: i32, z1: i32) -> bool {
        self.loaded([x0, 0, z0]) && self.loaded([x1, 0, z1])
    }
    fn surface(&self, _x: i32, _z: i32) -> i32 {
        64
    }
    fn spawnable(&self, b: [i32; 3]) -> bool {
        b[1] == 64
    }
    fn raider(&self, uuid: &Uuid) -> Option<Seen> {
        self.raiders.get(uuid).cloned()
    }
    fn players(&self) -> &[RaidPlayer] {
        &self.players
    }
    fn max_health(&self, kind: RaiderKind) -> f32 {
        match kind {
            RaiderKind::Witch => 26.0,
            RaiderKind::Ravager => 100.0,
            _ => 24.0,
        }
    }
    fn fresh_uuid(&mut self) -> Uuid {
        self.next += 1;
        let mut u = [0u8; 16];
        u[15] = self.next;
        u
    }
}

fn id() -> Uuid {
    [7u8; 16]
}

/// The spawned raiders become the world's, alive, at their positions.
fn adopt(world: &mut Flat, raid: &Raid, out: &Output) {
    for s in &out.spawns {
        world.raiders.insert(
            s.uuid,
            Seen {
                position: s.position,
                alive: true,
                health: world.max_health(s.kind),
                tick_count: 0,
                no_action: 0,
                ticks_outside: 0,
                patrol_leader: s.leader,
                raid: Some(raid.id),
                wave: s.wave,
                hero: None,
            },
        );
    }
}

fn step(raid: &mut Raid, world: &mut Flat, notes: &[Note]) -> Output {
    let mut out = Output::default();
    let mut spots = vec![raid.spot()];
    raid.settle(world, notes, &mut out);
    raid.tick(world, &mut spots, &mut out);
    adopt(world, raid, &out);
    out
}

fn kill_all(world: &mut Flat, hero: Uuid) {
    for s in world.raiders.values_mut() {
        if s.alive {
            s.alive = false;
            s.health = 0.0;
            s.hero = Some(hero);
        }
    }
}

#[test]
fn waves_by_difficulty_and_the_counts() {
    assert_eq!(num_groups(Difficulty::Easy), 3);
    assert_eq!(num_groups(Difficulty::Normal), 5);
    assert_eq!(num_groups(Difficulty::Hard), 7);
    let mut world = Flat::new();
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    raid.absorb_omen(0);
    // 300 ticks of cooldown, then wave 1: four pillagers and the normal
    // bonus draw for each of vindicators and pillagers.
    let mut spawned = Vec::new();
    for _ in 0..301 {
        let out = step(&mut raid, &mut world, &[]);
        spawned.extend(out.spawns);
    }
    assert_eq!(raid.groups_spawned, 1);
    assert!(raid.started);
    let pillagers = spawned
        .iter()
        .filter(|s| s.kind == RaiderKind::Pillager)
        .count();
    assert!((4..=5).contains(&pillagers), "{pillagers}");
    // The first that can lead is the captain.
    assert!(spawned[0].leader);
    assert_eq!(spawned.iter().filter(|s| s.leader).count(), 1);
    assert_eq!(raid.leader(1), Some(spawned[0].uuid));
    assert_eq!(raid.alive(), spawned.len());
    assert_eq!(raid.total_health, 24.0 * spawned.len() as f32);
}

#[test]
fn a_raid_runs_to_victory_with_its_hero() {
    let mut world = Flat::new();
    let hero = [9u8; 16];
    world.players.push(RaidPlayer {
        uuid: hero,
        position: [0.5, 64.0, 0.5],
        alive: true,
        spectator: false,
    });
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Easy);
    raid.absorb_omen(0);
    let mut ticks = 0;
    let mut horns = 0;
    let mut heroes = Vec::new();
    let mut ops = Vec::new();
    while raid.status == Status::Ongoing && ticks < 5000 {
        let out = step(&mut raid, &mut world, &[]);
        horns += out.horns.len();
        heroes.extend(out.heroes.clone());
        ops.extend(out.bar.clone());
        if !out.spawns.is_empty() {
            // The wave dies a tick after it spawned.
            kill_all(&mut world, hero);
        }
        ticks += 1;
    }
    assert_eq!(raid.status, Status::Victory);
    assert_eq!(raid.groups_spawned, 3);
    assert_eq!(horns, 3);
    assert_eq!(heroes, vec![(hero, 0)]);
    assert_eq!(raid.heroes, vec![hero]);
    // The player saw the bar added first.
    assert!(matches!(ops.first(), Some((p, BarOp::Add { .. })) if *p == hero));
    // 600 ticks of celebration, then it stops and the bar goes.
    let mut last = Vec::new();
    for _ in 0..600 {
        last = step(&mut raid, &mut world, &[]).bar;
    }
    assert!(raid.is_stopped());
    assert_eq!(last, vec![(hero, BarOp::Remove)]);
}

#[test]
fn the_bonus_wave_follows_the_last_and_enchant_odds() {
    let mut world = Flat::new();
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Easy);
    raid.absorb_omen(2);
    assert_eq!(raid.omen_level, 3);
    assert_eq!(enchant_odds(raid.omen_level), 0.25);
    let mut waves = 0;
    for _ in 0..4000 {
        let out = step(&mut raid, &mut world, &[]);
        if !out.spawns.is_empty() {
            waves += 1;
            kill_all(&mut world, [1; 16]);
        }
        if raid.status != Status::Ongoing {
            break;
        }
    }
    assert_eq!(waves, 4);
    assert_eq!(raid.groups_spawned, 4);
    assert_eq!(raid.status, Status::Victory);
}

#[test]
fn a_centre_outside_a_village_moves_or_the_raid_stops_or_is_lost() {
    // Within two sections of a village: the centre moves there.
    let mut world = Flat::new();
    world.village = 8;
    let mut raid = Raid::new(id(), [30, 64, 0], Difficulty::Normal);
    step(&mut raid, &mut world, &[]);
    assert_eq!(raid.status, Status::Ongoing);
    assert!(world.village(raid.center), "{:?}", raid.center);
    // No village near: stopped before any wave.
    world.village = -1;
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    let out = step(&mut raid, &mut world, &[]);
    assert!(raid.is_stopped());
    assert!(out.bar.is_empty());
    // Unless its surroundings are not loaded yet (VMC-091): it goes on.
    world.radius = 40;
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    step(&mut raid, &mut world, &[]);
    assert_eq!((raid.status, raid.active), (Status::Ongoing, true));
    // After a wave: lost.
    let mut world = Flat::new();
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    for _ in 0..301 {
        step(&mut raid, &mut world, &[]);
    }
    assert_eq!(raid.groups_spawned, 1);
    world.village = -1;
    step(&mut raid, &mut world, &[]);
    assert_eq!(raid.status, Status::Loss);
}

#[test]
fn peaceful_timeout_and_spawn_failure_stop_it() {
    let mut world = Flat::new();
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    world.difficulty = Difficulty::Peaceful;
    step(&mut raid, &mut world, &[]);
    assert!(raid.is_stopped());

    let mut world = Flat::new();
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    raid.ticks_active = TIMEOUT_TICKS - 1;
    step(&mut raid, &mut world, &[]);
    assert!(raid.is_stopped());

    // Nowhere to spawn: six failed attempts in the wave's tick.
    let mut world = Flat::new();
    world.radius = 5;
    world.village = 2;
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    for _ in 0..300 {
        step(&mut raid, &mut world, &[]);
    }
    assert!(raid.is_stopped());
    assert_eq!(raid.groups_spawned, 0);
}

#[test]
fn members_join_arrive_die_and_leave() {
    let mut world = Flat::new();
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    let a = [1u8; 16];
    let b = [2u8; 16];
    let seen = |raid: Uuid, wave: i32| Seen {
        position: [3.5, 64.0, 3.5],
        alive: true,
        health: 24.0,
        tick_count: 1000,
        no_action: 0,
        ticks_outside: 0,
        patrol_leader: false,
        raid: Some(raid),
        wave,
        hero: None,
    };
    world.raiders.insert(a, seen(raid.id, 0));
    world.raiders.insert(b, seen(raid.id, 0));
    // A join adds its health, an arrival does not.
    let notes = [
        Note::Joined {
            raid: raid.id,
            uuid: a,
            wave: 0,
        },
        Note::Arrived {
            raid: raid.id,
            uuid: b,
        },
    ];
    step(&mut raid, &mut world, &notes);
    assert_eq!(raid.alive(), 2);
    assert_eq!(raid.total_health, 24.0);
    // Members hold the cooldown: no wave while they live.
    assert_eq!(raid.cooldown, PRE_RAID_TICKS);
    // A death names its killer.
    let hero = [9u8; 16];
    let s = world.raiders.get_mut(&a).unwrap();
    s.alive = false;
    s.health = 0.0;
    s.hero = Some(hero);
    let out = step(&mut raid, &mut world, &[]);
    assert_eq!(out.leave, vec![a]);
    assert_eq!(raid.heroes, vec![hero]);
    assert_eq!(raid.alive(), 1);
    // Out of the group: away at the 20-tick update, its health taken off;
    // back, it rejoins without adding any.
    world.raiders.remove(&b);
    for _ in 0..20 {
        step(&mut raid, &mut world, &[]);
    }
    assert_eq!(raid.alive(), 0);
    assert_eq!(raid.away, vec![b]);
    assert_eq!(raid.total_health, 0.0);
    world.raiders.insert(b, seen(raid.id, 0));
    let back = [Note::Arrived {
        raid: raid.id,
        uuid: b,
    }];
    step(&mut raid, &mut world, &back);
    assert_eq!(raid.alive(), 1);
    assert!(raid.away.is_empty());
    assert_eq!(raid.total_health, 0.0);
    // Beyond 112 blocks it leaves at the next update.
    world.raiders.get_mut(&b).unwrap().position = [200.0, 64.0, 0.0];
    let mut left = Vec::new();
    for _ in 0..20 {
        left.extend(step(&mut raid, &mut world, &[]).leave);
    }
    assert_eq!(left, vec![b]);
    assert_eq!(raid.alive(), 0);
}

#[test]
fn raid_at_is_the_nearest_active_within_96() {
    let spot = |n: u8, x: i32, active: bool| Spot {
        id: [n; 16],
        center: [x, 64, 0],
        active,
        started: false,
        groups_spawned: 0,
        omen_level: 1,
        groups: 5,
        status: Status::Ongoing,
        between_waves: false,
        leaders: Vec::new(),
    };
    let spots = vec![spot(1, 0, true), spot(2, 50, true), spot(3, 60, false)];
    assert_eq!(raid_at(&spots, [40, 64, 0]).unwrap().id, [2; 16]);
    assert_eq!(raid_at(&spots, [10, 64, 0]).unwrap().id, [1; 16]);
    assert!(raid_at(&spots, [146, 64, 0]).is_none());
    assert_eq!(raid_at(&spots, [145, 64, 0]).unwrap().id, [2; 16]);
}

#[test]
fn the_record_round_trips() {
    let mut world = Flat::new();
    world.players.push(RaidPlayer {
        uuid: [9; 16],
        position: [0.0, 64.0, 0.0],
        alive: true,
        spectator: false,
    });
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Hard);
    raid.absorb_omen(4);
    for _ in 0..305 {
        step(&mut raid, &mut world, &[]);
    }
    raid.heroes.push([3; 16]);
    let back = Raid::from_value(&raid.to_value()).unwrap();
    assert_eq!(back, raid);
    assert_eq!(id_of(&raid.to_value()), Some(raid.id));
}

#[test]
fn the_random_is_seeded_from_the_id() {
    let a = Raid::new(id(), [0, 64, 0], Difficulty::Normal);
    let b = Raid::new(id(), [5, 64, 5], Difficulty::Hard);
    assert_eq!(a.random, b.random);
    assert_eq!(a.random, LegacyRandom::new(0x0707_0707_0707_0707));
}

#[test]
fn ravagers_of_the_late_waves_carry_riders() {
    let mut world = Flat::new();
    let mut raid = Raid::new(id(), [0, 64, 0], Difficulty::Hard);
    raid.absorb_omen(0);
    let mut waves: Vec<Vec<Spawn>> = Vec::new();
    for _ in 0..8000 {
        let out = step(&mut raid, &mut world, &[]);
        if !out.spawns.is_empty() {
            waves.push(out.spawns);
            kill_all(&mut world, [1; 16]);
        }
        if raid.status != Status::Ongoing {
            break;
        }
    }
    assert_eq!(waves.len(), 7);
    for (i, spawns) in waves.iter().enumerate() {
        let wave = i as i32 + 1;
        let mut ravagers = 0;
        for (j, s) in spawns.iter().enumerate() {
            if s.kind != RaiderKind::Ravager {
                continue;
            }
            let rider = spawns.get(j + 1).filter(|r| r.vehicle == Some(s.uuid));
            let want = match wave {
                5 => Some(RaiderKind::Pillager),
                7 if ravagers == 0 => Some(RaiderKind::Evoker),
                7 => Some(RaiderKind::Vindicator),
                _ => None,
            };
            assert_eq!(rider.map(|r| r.kind), want, "wave {wave}");
            if let Some(r) = rider {
                // Snapped to the spawn's bottom centre, a member of the wave,
                // never its captain.
                let [x, y, z] = s.position;
                assert_eq!(r.position, [x, y - 1.0, z]);
                assert_eq!(r.wave, wave);
                assert!(!r.leader);
            }
            ravagers += 1;
        }
        assert!(spawns.iter().filter(|s| s.vehicle.is_some()).count() <= ravagers);
    }
    // Wave 5 carries one rider, wave 7 at least two.
    let riders: usize = waves
        .iter()
        .flatten()
        .filter(|s| s.vehicle.is_some())
        .count();
    assert!(riders >= 3, "{riders}");
}
