//! The goals of horses and llamas alone.

use super::{int, modify_temper, other, own, put, rear, Breed, CaravanTail, EquineOwn};
use crate::mobs::ai::effect::Effect;
use crate::mobs::ai::fmath::{block, reduced};
use crate::mobs::ai::goal::Goal;
use crate::mobs::ai::goals::target::{TargetFields, TargetOptions};
use crate::mobs::ai::goals::{
    HurtByTarget, MobTypes, NearestAttackableTarget, TargetKind, TargetTest,
};
use crate::mobs::ai::turn::{Kinds, Seen, Targeting, Turn};
use crate::mobs::ai::{leash, navigation, random_pos};
use crate::mobs::animals::{age, tamable};
use crate::mobs::sensing::{inflate, Ref, Uuid};

/// Its breed, by its type.
fn breed(t: &Turn) -> Breed {
    let name = t.level.facts.entities.name(t.type_id);
    name.and_then(Breed::of).unwrap_or(Breed::Llama)
}

/// `makeMad`: one that does not stand rears, with its angry sound.
fn make_mad(t: &mut Turn) {
    if tamable::flag(t.data(), "standing") {
        return;
    }
    let breed = breed(t);
    stand(t, breed);
    if breed != Breed::Skeleton {
        let baby = age(t.data()) < 0;
        t.make_sound(&breed.sound("angry", baby), if baby { 1.5 } else { 1.0 });
    }
}

// `standIfPossible` in its turn, where its mind is the turn's.
fn stand(t: &mut Turn, breed: Breed) {
    if breed.rears() {
        rear(breed, &mut t.mob.body);
        let stand = super::STAND;
        put(t, EquineOwn { stand, ..own(t) });
    }
}

/// `RunAroundLikeCrazyGoal`: an untamed one runs about with whoever rides
/// it. Now and then its rider either tamed it, by its temper, or is thrown
/// off, which leaves its temper better.
#[derive(Clone, Debug, PartialEq)]
pub struct RunAround {
    speed: f64,
    to: [f64; 3],
}

impl RunAround {
    pub fn new(speed: f64) -> RunAround {
        RunAround {
            speed,
            to: [0.0; 3],
        }
    }

    fn wild(t: &Turn) -> bool {
        !tamable::tame(t.data()) && t.mob.body.mob.riding.is_vehicle()
    }
}

impl Goal for RunAround {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let led = breed(t) == Breed::Zombie && t.mob.body.mob.riding.controller.is_some();
        if led || !RunAround::wild(t) {
            return false;
        }
        match random_pos::default(t, 5, 4) {
            Some(to) => {
                self.to = to;
                true
            }
            None => false,
        }
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        RunAround::wild(t) && !navigation::done(t)
    }

    fn start(&mut self, t: &mut Turn) {
        navigation::move_to(t, self.to, self.speed);
    }

    fn tick(&mut self, t: &mut Turn) {
        if tamable::tame(t.data()) || t.int(self.adjusted(50) as i32) != 0 {
            return;
        }
        let Some(rider) = t.mob.body.mob.riding.passengers.first().map(|p| p.uuid) else {
            return;
        };
        let breed = breed(t);
        if t.sensing.mob(&rider).is_none() {
            let temper = int(t.data(), "temper");
            if i64::from(t.int(breed.max_temper())) < temper {
                tamable::tamed(&mut t.mob.body.data, rider);
                t.effect(Effect::TamedBy(rider));
                t.effect(Effect::Event(7));
                return;
            }
            modify_temper(breed, &mut t.mob.body.data, 5);
        }
        let off = std::mem::take(&mut t.mob.body.mob.riding.passengers);
        t.effect(Effect::Eject(off));
        make_mad(t);
        t.effect(Effect::Event(6));
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Equine.RunAround"
    }
}

/// `RandomStandGoal`: now and then it rears, more likely the longer it did
/// not.
#[derive(Clone, Debug, PartialEq)]
pub struct RandomStand {
    next: i32,
}

/// `getAmbientStandInterval`.
const STAND_INTERVAL: i32 = 400;

impl RandomStand {
    pub fn new() -> RandomStand {
        RandomStand {
            next: -STAND_INTERVAL,
        }
    }
}

impl Default for RandomStand {
    fn default() -> RandomStand {
        RandomStand::new()
    }
}

impl Goal for RandomStand {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.next += 1;
        if self.next <= 0 || t.int(1000) >= self.next {
            return false;
        }
        self.next = -STAND_INTERVAL;
        let hold = tamable::flag(t.data(), "eating") || tamable::flag(t.data(), "standing");
        !hold && t.int(10) == 0
    }

    fn can_continue(&mut self, _t: &mut Turn) -> bool {
        false
    }

    fn start(&mut self, t: &mut Turn) {
        let breed = breed(t);
        stand(t, breed);
        let which = if breed == Breed::Skeleton && t.submerged() {
            "ambient_water"
        } else {
            "ambient"
        };
        let name = breed.sound(which, age(t.data()) < 0);
        t.sound(&name, 1.0, 1.0);
    }

    fn every_tick(&self) -> bool {
        true
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Equine.RandomStand"
    }
}

/// `LlamaFollowCaravanGoal`: a loose llama joins the end of the nearest
/// caravan, or a leashed llama, and walks two blocks behind it. A caravan
/// holds while one of its first eight is on a lead.
#[derive(Clone, Debug, PartialEq)]
pub struct FollowCaravan {
    llamas: Vec<u16>,
    speed: f64,
    check: i64,
}

/// Its walking speed there, `2.1F` as it is made and `2.1` after.
const PACE: f64 = 2.0999999046325684;
/// `CARAVAN_LIMIT`.
const CARAVAN: i32 = 8;

impl FollowCaravan {
    pub fn new(llamas: Vec<u16>) -> FollowCaravan {
        FollowCaravan {
            llamas,
            speed: PACE,
            check: 0,
        }
    }

    fn closest(&self, t: &Turn, fits: impl Fn(&EquineOwn) -> bool) -> Option<(Seen, f64)> {
        let b = inflate(&t.bbox(), 9.0, 4.0, 9.0);
        let mut best: Option<(Seen, f64)> = None;
        for llama in t.mobs_in(Kinds::Types(&self.llamas), &b) {
            let one = llama.uuid();
            if one == t.uuid || !other(t, &one).is_some_and(|o| o.tail.is_none() && fits(&o)) {
                continue;
            }
            let d = t.distance_sq(llama.position);
            if best.is_none_or(|(_, least)| d <= least) {
                best = Some((llama, d));
            }
        }
        best
    }
}

/// `firstIsLeashed`: whether one of the eight before `head`'s follower is on
/// a lead.
fn led(t: &Turn, mut head: Option<Uuid>, from: i32) -> bool {
    for _ in from..=CARAVAN {
        let Some(o) = head.and_then(|h| other(t, &h)) else {
            return false;
        };
        if o.leashed {
            return true;
        }
        head = o.head;
    }
    false
}

/// `joinCaravan` behind `head`, or `leaveCaravan`.
fn follow(t: &mut Turn, head: Option<Uuid>) {
    let mut o = own(t);
    if let Some(old) = o.head {
        t.effect(Effect::Own {
            mob: old,
            change: Box::new(CaravanTail(None)),
        });
    }
    if let Some(new) = head {
        let me = t.uuid;
        t.effect(Effect::Own {
            mob: new,
            change: Box::new(CaravanTail(Some(me))),
        });
    }
    o.head = head;
    put(t, o);
}

impl Goal for FollowCaravan {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        if t.mob.body.mob.leash.is_some() || own(t).head.is_some() {
            return false;
        }
        let found = self
            .closest(t, |o| o.head.is_some())
            .or_else(|| self.closest(t, |o| o.leashed));
        let Some((llama, d)) = found else {
            return false;
        };
        let uuid = llama.uuid();
        if d < 4.0 || !(led(t, Some(uuid), 0)) {
            return false;
        }
        follow(t, Some(uuid));
        true
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        let head = own(t).head;
        let Some(before) = head.and_then(|h| t.sensing.mob(&h)) else {
            return false;
        };
        let (at, alive) = (before.position, before.alive);
        if !alive || !led(t, head, 0) {
            return false;
        }
        if t.distance_sq(at) > 676.0 {
            if self.speed <= 3.0 {
                self.speed *= 1.2;
                self.check = reduced(40);
                return true;
            }
            if self.check == 0 {
                return false;
            }
        }
        self.check = (self.check - 1).max(0);
        true
    }

    fn stop(&mut self, t: &mut Turn) {
        follow(t, None);
        self.speed = 2.1;
    }

    fn tick(&mut self, t: &mut Turn) {
        use crate::mobs::model::{Leash, LeashHolder};
        let knotted = matches!(
            &t.mob.body.mob.leash,
            Some(Leash {
                holder: LeashHolder::Knot(_),
                ..
            })
        );
        let head = own(t).head.and_then(|h| t.sensing.mob(&h));
        let Some(at) = head.filter(|_| !knotted).map(|h| h.position) else {
            return;
        };
        let from = t.pos();
        let by = [0, 1, 2].map(|i| at[i] - from[i]);
        let length = (by[0] * by[0] + by[1] * by[1] + by[2] * by[2]).sqrt();
        let distance = f64::from(length as f32);
        let scale = (distance - 2.0).max(0.0);
        let way = if length < 1.0e-5 {
            [0.0; 3]
        } else {
            by.map(|v| v / length * scale)
        };
        let to = [0, 1, 2].map(|i| from[i] + way[i]);
        navigation::move_to(t, to, self.speed);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Equine.FollowCaravan"
    }
}

/// `LlamaHurtByTargetGoal`: it spits back once.
#[derive(Clone, Debug, PartialEq)]
pub struct SpitBack(HurtByTarget);

impl SpitBack {
    pub fn new() -> SpitBack {
        SpitBack(HurtByTarget::new(false, Vec::new(), Vec::new()))
    }
}

impl Default for SpitBack {
    fn default() -> SpitBack {
        SpitBack::new()
    }
}

impl Goal for SpitBack {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        self.0.can_use(t)
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        let o = own(t);
        if o.spat {
            put(t, EquineOwn { spat: false, ..o });
            return false;
        }
        self.0.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        self.0.start(t);
    }

    fn stop(&mut self, t: &mut Turn) {
        self.0.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Equine.SpitBack"
    }
}

/// `LlamaAttackWolfGoal`: a wild wolf within a quarter of its follow range.
pub fn wild_wolf(wolf: u16) -> NearestAttackableTarget {
    let mut goal = NearestAttackableTarget::new(
        TargetKind::Mob,
        Some(MobTypes::Types(vec![wolf])),
        false,
        TargetOptions {
            selector: Some(TargetTest::Untamed),
            interval: 16,
            ..TargetOptions::default()
        },
    );
    goal.fields.share = 0.25;
    goal
}

/// `TraderLlamaDefendWanderingTraderGoal`: what hurt the wandering trader
/// that leads it.
#[derive(Clone, Debug, PartialEq)]
pub struct DefendTrader {
    fields: TargetFields,
    found: Option<Ref>,
    timestamp: i64,
}

impl DefendTrader {
    pub fn new() -> DefendTrader {
        DefendTrader {
            fields: TargetFields::new(false),
            found: None,
            timestamp: 0,
        }
    }
}

impl Default for DefendTrader {
    fn default() -> DefendTrader {
        DefendTrader::new()
    }
}

impl Goal for DefendTrader {
    fn can_use(&mut self, t: &mut Turn) -> bool {
        let Some((by, at)) = leash::leader(t).and_then(|l| l.hurt_by) else {
            return false;
        };
        self.found = Some(by);
        if at == self.timestamp || !t.test(&by, &Targeting::new(true)) {
            return false;
        }
        let Some(target) = t.entity(Some(&by)) else {
            return false;
        };
        random_pos::within_home(t, block(target.position))
    }

    fn can_continue(&mut self, t: &mut Turn) -> bool {
        self.fields.can_continue(t)
    }

    fn start(&mut self, t: &mut Turn) {
        t.set_target(self.found);
        if let Some((_, at)) = leash::leader(t).and_then(|l| l.hurt_by) {
            self.timestamp = at;
        }
        self.fields.start();
    }

    fn stop(&mut self, t: &mut Turn) {
        self.fields.stop(t);
    }

    fn name(&self) -> &'static str {
        "Valimc.Entity.Animals.Equine.DefendTrader"
    }
}
