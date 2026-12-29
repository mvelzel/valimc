//! Riding over the living fixture with a ravager, a pillager and a slime
//! (the entity facts' attachments of vanilla).

use super::super::combat::{NoFamilies, NoMind};
use super::super::living::LivingFacts;
use super::super::living::tests::{living_facts, mob_facts_with};
use super::super::model::Seated;
use super::*;

const TYPES: &str = r#",
  "minecraft:ravager": {"id": 3, "category": "monster", "width": 1.95, "height": 2.2,
    "eye_height": 2.1, "fire_immune": false, "summonable": true, "saved": true,
    "peaceful": false, "spawn_far": false, "enemy": true, "tracking_range": 10,
    "update_interval": 3, "track_deltas": true, "description": "entity.minecraft.ravager",
    "loot_table": "minecraft:entities/ravager", "attributes": {"minecraft:max_health": 100.0},
    "passenger_attachments": [[0.0, 2.2625, -0.0625]], "vehicle_attachment": [0.0, 0.0, 0.0]},
  "minecraft:pillager": {"id": 4, "category": "monster", "width": 0.6, "height": 1.95,
    "eye_height": 1.62, "fire_immune": false, "summonable": true, "saved": true,
    "peaceful": false, "spawn_far": false, "enemy": true, "tracking_range": 8,
    "update_interval": 3, "track_deltas": true, "description": "entity.minecraft.pillager",
    "loot_table": "minecraft:entities/pillager", "attributes": {"minecraft:max_health": 24.0},
    "passenger_attachments": [[0.0, 2.0, 0.0]], "vehicle_attachment": [0.0, 0.6000000238418579, 0.0]},
  "minecraft:slime": {"id": 5, "category": "monster", "width": 0.52, "height": 0.52,
    "eye_height": 0.325, "fire_immune": false, "summonable": true, "saved": true,
    "peaceful": false, "spawn_far": false, "enemy": true, "tracking_range": 10,
    "update_interval": 3, "track_deltas": true, "description": "entity.minecraft.slime",
    "loot_table": "minecraft:entities/slime", "attributes": {"minecraft:max_health": 1.0}},
  "minecraft:oak_boat": {"id": 6, "category": "misc", "width": 1.375, "height": 0.5625,
    "eye_height": 0.5625, "fire_immune": false, "summonable": true, "saved": true,
    "peaceful": true, "spawn_far": true, "enemy": false, "tracking_range": 10,
    "update_interval": 3, "track_deltas": true, "description": "entity.minecraft.oak_boat"}"#;

const TAGS: &str = r#", "minecraft:dismounts_underwater": [3], "minecraft:raiders": [4],
  "minecraft:non_controlling_rider": [5]"#;

struct Fixture {
    mob: MobFacts,
    living: LivingFacts,
}

impl Fixture {
    fn new() -> Fixture {
        let mob = mob_facts_with(TYPES, TAGS);
        let living = living_facts(&mob);
        Fixture { mob, living }
    }

    fn rules(&self) -> Rules<'_> {
        Rules {
            facts: &self.mob,
            living: &self.living,
            families: &NoFamilies,
            mind: &NoMind,
        }
    }

    fn ty(&self, name: &str) -> Type<'_> {
        Type::of(&self.mob, name).unwrap()
    }

    fn mob(&self, name: &str, uuid: u8, position: [f64; 3]) -> NativeMob {
        NativeMob {
            uuid: [uuid; 16],
            position,
            hops: 0,
            body: living_body::fresh(&self.rules(), self.ty(name)),
        }
    }
}

fn close(a: [f64; 3], b: [f64; 3]) -> bool {
    a.iter().zip(b).all(|(x, y)| (x - y).abs() < 1e-6)
}

fn riding(section: &MobSection, id: i32) -> &super::super::model::Riding {
    &section.get(id).unwrap().mob.body.mob.riding
}

/// A ravager (1) carrying a pillager (2), inserted rider first.
fn stack(fx: &Fixture) -> MobSection {
    let mut s = MobSection::new((0, 0));
    let mut rider = fx.mob("minecraft:pillager", 2, [8.5, 64.0, 8.5]);
    rider.body.mob.riding.vehicle = Some([1; 16]);
    s.insert(2, rider, None).unwrap();
    s.insert(1, fx.mob("minecraft:ravager", 1, [8.5, 64.0, 8.5]), None)
        .unwrap();
    s
}

#[test]
fn a_rider_sits_on_the_ravagers_back_turned_with_it() {
    let fx = Fixture::new();
    let rules = fx.rules();
    let (ravager, pillager) = (fx.ty("minecraft:ravager"), fx.ty("minecraft:pillager"));
    let mut v = fx.mob("minecraft:ravager", 1, [0.5, 64.0, 0.5]);
    let r = fx.mob("minecraft:pillager", 2, [0.5, 64.0, 0.5]);
    // Facing south: the seat is 1/16 behind its centre, the rider's feet
    // 0.6 below its seat.
    let at = seat(&rules, ravager, &v, 0, pillager, &r);
    assert!(
        close(at, [0.5, 64.0 + 2.2625 - 0.6000000238418579, 0.4375]),
        "{at:?}"
    );
    // Facing west (yaw 90): behind is east.
    v.body.yaw = 90.0;
    let at = seat(&rules, ravager, &v, 0, pillager, &r);
    assert!(close(at, [0.5625, 65.6625, 0.5]), "{at:?}");
    // Its dismount location is on top of its box.
    assert!(close(top(&rules, ravager, &v), [0.5, 66.2, 0.5]));
}

#[test]
fn a_section_links_a_rider_to_its_vehicle_in_either_order() {
    let fx = Fixture::new();
    let mut s = stack(&fx);
    assert_eq!(riding(&s, 2).vehicle_id, Some(1));
    assert_eq!(riding(&s, 1).passengers, vec![Seated::mob([2; 16], 2)]);
    assert_eq!(root(&s, 2), 1);
    assert_eq!(indirect_passengers(&s, 1), vec![2]);
    assert!(s.waiting().is_empty());
    // Its vehicle leaving keeps the saved link: it waits for it again.
    let vehicle = s.remove(1).unwrap();
    assert_eq!(riding(&s, 2).vehicle_id, None);
    assert_eq!(riding(&s, 2).vehicle, Some([1; 16]));
    assert_eq!(s.waiting(), vec![2]);
    s.insert(1, vehicle.mob, None).unwrap();
    assert_eq!(riding(&s, 2).vehicle_id, Some(1));
    // A vehicle that never comes: the rider stands alone.
    s.remove(1).unwrap();
    assert_eq!(stand_alone(&mut s), vec![2]);
    assert_eq!(riding(&s, 2).vehicle, None);
    assert!(s.waiting().is_empty());
}

#[test]
fn a_rider_may_live_outside_the_section_but_a_lone_mob_may_not() {
    let fx = Fixture::new();
    let mut s = MobSection::new((0, 0));
    let mut rider = fx.mob("minecraft:pillager", 2, [1000.5, 64.0, 8.5]);
    assert!(s.insert(2, rider.clone(), None).is_err());
    rider.body.mob.riding.vehicle = Some([1; 16]);
    assert!(s.insert(2, rider, None).is_ok());
}

#[test]
fn starting_and_stopping_riding_follows_entity() {
    let fx = Fixture::new();
    let rules = fx.rules();
    let mut s = MobSection::new((0, 0));
    s.insert(1, fx.mob("minecraft:ravager", 1, [8.5, 64.0, 8.5]), None)
        .unwrap();
    s.insert(2, fx.mob("minecraft:pillager", 2, [9.5, 64.0, 8.5]), None)
        .unwrap();
    s.insert(3, fx.mob("minecraft:pillager", 3, [7.5, 64.0, 8.5]), None)
        .unwrap();
    assert!(!start_riding(&rules, &mut s, 1, 1, false));
    assert!(start_riding(&rules, &mut s, 2, 1, false));
    assert!(
        !start_riding(&rules, &mut s, 2, 1, false),
        "rides it already"
    );
    assert!(!start_riding(&rules, &mut s, 1, 2, false), "a loop");
    assert!(
        !start_riding(&rules, &mut s, 3, 1, false),
        "its seat is taken"
    );
    assert_eq!(riding(&s, 2).vehicle, Some([1; 16]));
    // Off where it is, with the boarding cooldown.
    let at = stop_riding(&rules, &mut s, 2, Off::Gone).unwrap();
    assert!(close(at, [9.5, 64.0, 8.5]), "{at:?}");
    assert_eq!(s.get(2).unwrap().mob.position, at);
    let r = riding(&s, 2);
    assert_eq!((r.vehicle, r.vehicle_id), (None, None));
    assert_eq!(r.boarding_cooldown, BOARDING_COOLDOWN);
    assert!(riding(&s, 1).passengers.is_empty());
    assert!(!start_riding(&rules, &mut s, 2, 1, false), "cooling down");
    assert!(start_riding(&rules, &mut s, 2, 1, true), "forced");
    assert_eq!(
        stop_riding(&rules, &mut s, 3, Off::Gone),
        None,
        "rides nothing"
    );
}

#[test]
fn a_removed_vehicle_puts_its_rider_down_where_it_sits() {
    let fx = Fixture::new();
    let rules = fx.rules();
    let mut s = stack(&fx);
    s.get_mut(2).unwrap().mob.position = [8.5, 65.6625, 8.4375];
    assert_eq!(removed(&rules, &mut s, 1), vec![2]);
    s.remove(1).unwrap();
    let r = s.get(2).unwrap();
    assert_eq!(r.mob.position, [8.5, 65.6625, 8.4375]);
    assert_eq!(r.mob.body.mob.riding.vehicle, None);
    // A removed rider frees its vehicle's seat.
    let mut s = stack(&fx);
    assert_eq!(removed(&rules, &mut s, 2), vec![1]);
    assert!(riding(&s, 1).passengers.is_empty());
}

/// `ConversionType.SINGLE` (VMC-046f2).
#[test]
fn a_mobs_successor_takes_its_first_rider() {
    let fx = Fixture::new();
    let mut s = stack(&fx);
    assert_eq!(hand_over(&mut s, 2, [9; 16]), None);
    assert_eq!(hand_over(&mut s, 1, [9; 16]), Some(2));
    assert!(s.passengers(1).is_empty());
    assert_eq!(riding(&s, 2).vehicle, Some([9; 16]));
    assert_eq!(s.waiting(), [2]);
    removed(&fx.rules(), &mut s, 1);
    s.remove(1);
    let next = fx.mob("minecraft:ravager", 9, [8.5, 64.0, 8.5]);
    s.insert(9, next, None).unwrap();
    assert_eq!(riding(&s, 2).vehicle_id, Some(9));
    assert_eq!(s.passengers(9)[0].id, 2);
}

#[test]
fn a_raider_keeps_the_ravagers_goals_and_others_take_them() {
    use super::super::ai::goal::{JUMP, LOOK, MOVE, TARGET};
    let fx = Fixture::new();
    let rules = fx.rules();
    let ravager = fx.ty("minecraft:ravager").id;
    let pillager = fx.ty("minecraft:pillager").id;
    let zombie = fx.ty("minecraft:zombie").id;
    assert_eq!(control_flags(&fx.mob, ravager, None), 0);
    assert_eq!(control_flags(&fx.mob, ravager, Some(pillager)), 0);
    assert_eq!(
        control_flags(&fx.mob, ravager, Some(zombie)),
        MOVE | JUMP | LOOK | TARGET
    );
    assert_eq!(
        control_flags(&fx.mob, zombie, Some(pillager)),
        MOVE | JUMP | LOOK
    );
    let mut s = stack(&fx);
    assert_eq!(controller(&rules, &s, 1).map(|c| c.0), Some(pillager));
    assert_eq!(controller(&rules, &s, 2), None);
    s.get_mut(1).unwrap().mob.body.mob.no_ai = true;
    assert_eq!(controller(&rules, &s, 1), None, "a vehicle without AI");
    // A slime never steers.
    let mut s = MobSection::new((0, 0));
    s.insert(1, fx.mob("minecraft:ravager", 1, [8.5, 64.0, 8.5]), None)
        .unwrap();
    s.insert(2, fx.mob("minecraft:slime", 2, [8.5, 64.0, 8.5]), None)
        .unwrap();
    assert!(start_riding(&rules, &mut s, 2, 1, false));
    assert_eq!(controller(&rules, &s, 1), None);
    assert!(dismounts_underwater(&rules, fx.ty("minecraft:ravager")));
    assert!(!dismounts_underwater(&rules, fx.ty("minecraft:pillager")));
}

fn boat(position: [f64; 3], yaw: f64, spin: f32) -> Mount {
    Mount {
        uuid: [7; 16],
        type_id: 6,
        position,
        yaw,
        spin,
        sunken: false,
        ticks: true,
        passengers: Vec::new(),
        trail: Trail::default(),
    }
}

const PLAYER: Seated = Seated {
    uuid: [9; 16],
    id: 90,
    player: true,
    holds: [0; 2],
};

fn seated(uuid: u8, id: i32) -> Seated {
    Seated {
        uuid: [uuid; 16],
        id,
        player: false,
        holds: [0; 2],
    }
}

fn ids(section: &MobSection) -> Vec<i32> {
    section.passengers(70).iter().map(|p| p.id).collect()
}

#[test]
fn a_mount_keeps_its_riders_through_the_order_its_owner_gives() {
    let fx = Fixture::new();
    let mut s = MobSection::new((0, 0));
    for id in [2, 3] {
        let mob = fx.mob("minecraft:pillager", id as u8, [8.5, 64.0, 8.5]);
        s.insert(id, mob, None).unwrap();
    }
    let here = || boat([8.5, 64.0, 8.5], 0.0, 0.0);
    s.set_mounts(vec![(70, here(), vec![])]);
    assert!(board(&mut s, 2, 70, false));
    assert!(!board(&mut s, 2, 70, false), "it rides");
    assert_eq!(riding(&s, 2).vehicle, Some([7; 16]));
    // A player who got in front of it stays there; a mob its owner still
    // names that rides nothing does not.
    s.set_mounts(vec![(70, here(), vec![PLAYER, seated(3, 3), seated(2, 2)])]);
    assert_eq!(ids(&s), vec![90, 2]);
    // One that rides it and is not named comes last.
    s.set_mounts(vec![(70, here(), vec![PLAYER])]);
    assert_eq!(ids(&s), vec![90, 2]);
    // Its vehicle gone, it waits for it, and gets it back.
    s.set_mounts(vec![]);
    assert_eq!((s.waiting(), riding(&s, 2).vehicle_id), (vec![2], None));
    s.set_mounts(vec![(70, here(), vec![])]);
    assert_eq!(ids(&s), vec![2]);
    assert_eq!(riding(&s, 2).vehicle_id, Some(70));
    // Put down, it rides nothing and cools down.
    assert!(alight(&mut s, 2, [9.5, 64.0, 9.5]));
    assert!(!alight(&mut s, 2, [9.5, 64.0, 9.5]));
    assert!(ids(&s).is_empty() && !board(&mut s, 2, 70, false));
    assert_eq!(s.get(2).unwrap().mob.position, [9.5, 64.0, 9.5]);
    // A command seats it in spite of the cooldown, but not twice.
    assert!(board(&mut s, 2, 70, true) && !board(&mut s, 2, 70, true));
}

#[test]
fn a_boat_turns_its_mobs_as_vanilla_does() {
    // Two rows of `VehicleOracle`: a head at 140 degrees in a boat at 37.5
    // that turned by -3.5.
    let fx = Fixture::new();
    let rules = fx.rules();
    let at = [12.3, 64.2, 7.7];
    let mut s = MobSection::new((0, 0));
    for id in [2, 3] {
        let mut mob = fx.mob("minecraft:pillager", id as u8, at);
        mob.body.head_yaw = 140.0;
        s.insert(id, mob, None).unwrap();
    }
    s.set_mounts(vec![(70, boat(at, 37.5, -3.5), vec![])]);
    assert!(board(&mut s, 2, 70, false) && board(&mut s, 3, 70, false));
    for id in [2, 3] {
        mount_seat(&rules, &mut s, id, 70);
    }
    let front = &s.get(2).unwrap().mob;
    // The seat of a player, whose attachment is a pillager's.
    let seat = [12.178242645833532, 63.7875, 7.858666779975098];
    assert!(close(front.position, seat), "{:?}", front.position);
    assert_eq!((front.body.yaw, front.body.head_yaw), (37.5, 112.5));
    let back = s.get(3).unwrap().mob.position;
    assert!(
        close(back, [12.665272071571035, 63.7875, 7.22399964825311]),
        "{back:?}"
    );
}

// The mobs of the sections around are guests of a ticking one (VMC-097c).

use super::super::section::guests::Reach;

#[test]
fn guests_come_from_three_chunks_around_the_turning_mobs() {
    let fx = Fixture::new();
    // Section (-1, 2): chunks -8..=-1 by 16..=23.
    let mut section = MobSection::new((-1, 2));
    let slime = fx.mob("minecraft:slime", 7, [-8.5, 64.0, 264.5]);
    section.insert(7, slime, None).unwrap();
    let reach = Reach::of(&section, &[7]);
    for (chunk, held) in [
        ((-1, 16), true),
        ((2, 13), true),
        ((2, 19), true),
        ((-4, 19), true),
        ((3, 16), false),
        ((-1, 12), false),
        ((-1, 20), false),
        ((-5, 16), false),
    ] {
        assert_eq!(reach.holds(chunk), held, "{chunk:?}");
    }
    assert!(!Reach::of(&section, &[]).holds((-1, 16)));
}

#[test]
fn a_stack_is_a_guest_whole_and_goes_home_as_it_was_left() {
    let fx = Fixture::new();
    for copy in [false, true] {
        let mut home = stack(&fx);
        let mut section = MobSection::new((-1, 0));
        let slime = fx.mob("minecraft:slime", 9, [-8.5, 64.0, 8.5]);
        section.insert(9, slime, None).unwrap();
        let reach = Reach::of(&section, &[9]);
        let mut guests = Vec::new();
        section.take_in(&mut home, 0, &reach, copy, &mut guests);
        assert_eq!(guests.iter().map(|g| g.id).collect::<Vec<_>>(), [1, 2]);
        assert_eq!(riding(&section, 2).vehicle_id, Some(1));
        assert_eq!(home.get(1).is_some(), copy);
        assert!(!section.guest_changed(1) && !section.guest_changed(2));

        section.pushed(1, [0.0; 3], false);
        assert!(!section.guest_changed(1), "no push");
        section.pushed(1, [0.5, 0.0, 0.0], false);
        assert!(section.guest_changed(1) && !section.guest_changed(2));
        for guest in &guests {
            section.send_home(Some(&mut home), guest, &guests);
        }
        section.close();

        // A copy was only seen: what became of it is forgotten.
        let moves = if copy { 0.0 } else { 0.5 };
        assert_eq!(home.get(1).unwrap().mob.body.velocity[0], moves);
        assert_eq!(riding(&home, 2).vehicle_id, Some(1));
        assert_eq!((home.len(), section.len()), (2, 1));
        assert_eq!(
            (home.id_of(&[1; 16]), section.id_of(&[1; 16])),
            (Some(1), None)
        );
    }
}
