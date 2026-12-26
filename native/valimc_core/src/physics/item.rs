//! One item tick (vanilla's `ItemEntity.tick` with `Entity.move`): fluid
//! currents, gravity or buoyancy, collision with the blocks and border,
//! bounce, block speed and friction, then currents again, with what the
//! blocks it passed do to it (`loose`), with fire, lava, water and cactus for
//! the owner's burning and health. An item in a block is pushed out of it.
//! Ageing and pickup delays stay with the owner.

use super::border::Border;
use super::facts::Facts;
use super::fluid::{Depths, Pushed, current};
use super::loose::{Met, Mover, bounded, f32r, position_ok};
use super::player::Fault;
use super::player::contacts::Touched;
use super::player::pose::Dimensions;
use super::source::{BlockSource, Unreadable};
use super::table::Context;

/// An item's physical state.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct ItemBody {
    pub position: [f64; 3],
    pub velocity: [f64; 3],
    pub on_ground: bool,
    pub no_gravity: bool,
    /// What slows its next move (`stuckSpeedMultiplier`), zero for nothing.
    pub stuck: [f64; 3],
    /// How far it has fallen: a long fall ends on powder snow.
    pub fall: f64,
    /// Whether it was in water after its last tick.
    pub wet: bool,
    /// Whether this is its first tick: water it is made in makes no splash.
    pub first: bool,
}

/// Why an item could not take its step (it stays as it was).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum ItemFault {
    Unreadable([i32; 3]),
    /// Velocity or position outside the item bounds.
    Limit,
}

impl From<Unreadable> for ItemFault {
    fn from(u: Unreadable) -> ItemFault {
        ItemFault::Unreadable(u.0)
    }
}

impl From<Fault> for ItemFault {
    fn from(f: Fault) -> ItemFault {
        match f {
            Fault::Unreadable(p) => ItemFault::Unreadable(p),
            Fault::Limit(_) => ItemFault::Limit,
        }
    }
}

/// One tick of an item or orb: its body after it, whether it began the tick
/// in lava (`isInLava` for `Entity.baseTick`'s burning), what the blocks it
/// passed did to it (`applyEffectsFromBlocks`) and what else it met.
#[derive(Clone, Debug, PartialEq)]
pub struct Stepped<B> {
    pub body: B,
    pub lava: bool,
    pub touched: Touched,
    pub met: Met,
}

/// `EntityType.ITEM`'s 0.25F box with its 0.85 eye.
const SIZE: Dimensions = Dimensions {
    width: 0.25,
    height: 0.25,
    eye: 0.2125000059604645,
};
const GRAVITY: f64 = 0.04;

/// How far a body has fallen once its tick begins in what `depths` say: water
/// ends its fall and lava halves it (`Entity.baseTick`).
pub(super) fn fallen(fall: f64, depths: &Depths) -> f64 {
    match (depths.water > 0.0, depths.lava > 0.0) {
        (true, _) => 0.0,
        (_, true) => fall * 0.5,
        _ => fall,
    }
}

pub(super) fn context(bottom: f64) -> Context {
    Context {
        entity: true,
        bottom,
        entity_present: true,
        ..Context::default()
    }
}

/// One tick of an item, `fast_lava` in the Nether. `draw` is the `nextFloat`
/// (24 bits) of the push out of a block. A resting item moves every tick,
/// where vanilla moves one in four.
pub fn step(
    source: &dyn BlockSource,
    facts: &Facts,
    item: &ItemBody,
    draw: u32,
    border: Option<&Border>,
    fast_lava: bool,
) -> Result<Stepped<ItemBody>, ItemFault> {
    if !bounded(item.velocity) || !position_ok(item.position) {
        return Err(ItemFault::Limit);
    }
    let mover = Mover {
        source,
        facts,
        border,
        size: SIZE,
        gravity: if item.no_gravity { 0.0 } else { GRAVITY },
        reach: 0.999999,
        falling_block: false,
    };
    let mut met = Met::default();
    let flow = |at: [f64; 3], velocity: [f64; 3]| {
        current(
            source,
            facts,
            &mover.body(at),
            velocity,
            true,
            fast_lava,
            Pushed::Item,
        )?
        .ok_or(ItemFault::Limit)
    };
    let (depths, velocity) = flow(item.position, item.velocity)?;
    let wet = depths.water > 0.0;
    if wet && !item.wet && !item.first {
        met.splash = Some(item.velocity);
    }
    // ItemEntity: buoyancy above 0.1F of water or lava, else gravity.
    let threshold = 0.10000000149011612;
    let fluid = if depths.water > threshold {
        Some(f32r(0.99))
    } else if depths.lava > threshold {
        Some(f32r(0.95))
    } else {
        None
    };
    let [x, y, z] = velocity;
    let next = match fluid {
        Some(drag) => {
            let rise = if y < f32r(0.06) { f32r(0.0005) } else { 0.0 };
            [x * drag, y + rise, z * drag]
        }
        None if item.no_gravity => [x, y, z],
        None => [x + 0.0, y - GRAVITY, z + 0.0],
    };
    if !bounded(next) {
        return Err(ItemFault::Limit);
    }
    let mut stuck = item.stuck;
    let mut fall = fallen(item.fall, &depths);
    let (position, velocity, on_ground, friction, touched) =
        if mover.blocked(&mover.body(item.position), item.position, item.fall)? {
            // `noPhysics`: straight through, and no block acts on it.
            let out = mover.out_of_block(item.position, next, draw)?;
            let to: [f64; 3] = std::array::from_fn(|i| item.position[i] + out[i]);
            if !position_ok(to) {
                return Err(ItemFault::Limit);
            }
            let friction = if item.on_ground {
                mover.friction(None, to)?
            } else {
                1.0
            };
            (to, out, item.on_ground, friction, Touched::default())
        } else {
            let m = mover.travel(item.position, next, &mut stuck, &mut fall, wet, &mut met)?;
            (m.position, m.velocity, m.on_ground, m.friction, m.touched)
        };
    let air = f32r(0.98);
    let horizontal = if on_ground {
        f32r(air * friction as f64)
    } else {
        air
    };
    let mut y = velocity[1] * air;
    if on_ground && y < 0.0 {
        y *= -0.5;
    }
    let velocity = [velocity[0] * horizontal, y, velocity[2] * horizontal];
    let (after, pushed) = flow(position, velocity)?;
    if after.water > 0.0 && !wet {
        met.splash = Some(velocity);
    }
    if !bounded(pushed) {
        return Err(ItemFault::Limit);
    }
    Ok(Stepped {
        body: ItemBody {
            position,
            velocity: pushed,
            on_ground,
            no_gravity: item.no_gravity,
            stuck,
            fall: if after.water > 0.0 { 0.0 } else { fall },
            wet: after.water > 0.0,
            first: false,
        },
        lava: depths.lava > 0.0,
        touched,
        met,
    })
}
