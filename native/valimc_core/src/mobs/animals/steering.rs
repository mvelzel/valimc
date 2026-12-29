//! What a pig and a strider share under a saddle (VMC-046d1,
//! `ItemBasedSteering`): a rider steers one only with its stick in a hand,
//! and spurs it on by using it. How long a spurt lasts is its data
//! (`boost_time`, which clients see), as is how far it is; it is saved in one.
//! How fast it runs is its rider's client's to reckon.

use super::{Species, age};
use crate::mobs::ai::fmath::f;
use crate::mobs::ai::turn::Turn;
use crate::mobs::combat;
use crate::mobs::kinds::interact::{Done, Hand, Interaction, Outcome};
use crate::mobs::kinds::{Kind, gear};
use crate::mobs::living::mob as living_mob;
use crate::mobs::model::{Body, FamilyData, NativeMob, Slot};
use crate::mobs::term::{Atom, Value};

const BOOST_TIME: &str = "boost_time";
/// Whether one lasts, and for how long it has.
const BOOSTING: &str = "boosting";
const BOOSTED: &str = "boosted";
/// `MIN_BOOST_TIME`, and how many times are drawn from there to `MAX_BOOST_TIME`.
const LEAST: i32 = 140;
const TIMES: i32 = 561;

/// `boostTimeTotal`.
fn total(data: &FamilyData) -> i64 {
    data.get(BOOST_TIME).and_then(Value::as_int).unwrap_or(0)
}

pub fn defaults() -> [(Atom, Value); 3] {
    [
        (Atom::from_static(BOOST_TIME), Value::Int(0)),
        (Atom::from_static(BOOSTING), Value::bool(false)),
        (Atom::from_static(BOOSTED), Value::Int(0)),
    ]
}

fn boosting(data: &FamilyData) -> bool {
    data.get(BOOSTING).is_some_and(Value::truthy)
}

/// Its entity data `field`.
pub fn field(field: &'static str, data: &FamilyData) -> (Atom, Value, Value) {
    let value = Value::Int(total(data));
    (Atom::from_static(field), value, Value::Int(0))
}

/// `getControllingPassenger`: its first rider holds `stick`.
pub fn steered(body: &Body, stick: i32) -> bool {
    body.mob.equipment.get(Slot::Saddle).is_some() && body.mob.riding.driver_holds(stick)
}

/// `boost`: unless a spurt still lasts.
pub fn boost(mob: &mut NativeMob) -> bool {
    if boosting(&mob.body.data) {
        return false;
    }
    let uuid = mob.uuid;
    let time = combat::random(&mut mob.body.mob, &uuid).int(TIMES) + LEAST;
    let data = &mut mob.body.data;
    data.set(BOOSTING, Value::bool(true));
    data.set(BOOSTED, Value::Int(0));
    data.set(BOOST_TIME, Value::Int(time.into()));
    true
}

/// `tickRidden`: it turns as its rider looks, its nose half as far, and its
/// spurt goes on (`tickBoost`).
pub fn ridden(t: &mut Turn, yaw: f64, pitch: f64) {
    let yaw = f64::from(yaw as f32 % 360.0);
    let body = &mut t.mob.body;
    body.yaw = yaw;
    body.head_yaw = yaw;
    body.pitch = f64::from(pitch as f32 * 0.5 % 360.0);
    t.mind.body_yaw = yaw;
    let data = &mut body.data;
    if boosting(data) {
        let time = data.get(BOOSTED).and_then(Value::as_int).unwrap_or(0);
        data.set(BOOSTED, Value::Int(time + 1));
        if time > total(data) {
            data.set(BOOSTING, Value::bool(false));
            data.set(BOOST_TIME, Value::Int(0));
        }
    }
}

/// `canUseSlot`: a grown one is saddled.
pub fn uses_slot(body: &Body, slot: Slot) -> bool {
    slot != Slot::Saddle || (living_mob::alive(&body.mob) && age(&body.data) >= 0)
}

/// `mobInteract` before its super: a player with no `food` gets on a saddled
/// one that carries nobody.
pub fn mounts(i: &Interaction, type_id: u16) -> Outcome {
    let food = i.rules.facts.animal.food(type_id, i.request.item_id());
    let mob = &i.mob.body.mob;
    if food
        || i.request.sneaking
        || mob.equipment.get(Slot::Saddle).is_none()
        || mob.riding.is_vehicle()
    {
        return Outcome::Pass;
    }
    Outcome::Done(Done {
        hand: Some(Hand::Keep),
        ride: true,
        ..Done::default()
    })
}

/// `mobInteract` after its super: the held saddle goes on it.
pub fn saddled<S: Species>(a: &super::Animal<S>, i: &mut Interaction) -> Outcome {
    let fits = i.request.item.as_ref().is_some_and(|item| {
        let kind = a as &dyn Kind;
        gear::fits(i.rules.facts, kind, &i.mob.body, item, Slot::Saddle)
    });
    if fits {
        gear::use_on(i, a)
    } else {
        Outcome::Pass
    }
}

/// The pitch it eats at: 1, a fifth more or less, of its own random.
pub fn eating_pitch(i: &mut Interaction) -> f64 {
    f(1.0 + i.spread(0.2))
}
