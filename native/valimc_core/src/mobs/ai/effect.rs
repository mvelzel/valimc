//! What leaves a mob in its tick (`Valimc.AI.Self.effects`): the typed
//! form of the effect tuples the owner applies after the section moved
//! (`RegionData.move_mobs`) and of the changes one mob makes to another
//! (`AI.other_change`). Each variant names its tuple; a payload the core
//! does not interpret (an item stack, a hit's extras, a spawn's options) is
//! the Elixir term (`Value`). A change carried as a closure in the Elixir
//! (`{:own, ...}`, `{:remote, ...}`, `{:brain, ...}`) is a family's typed
//! change behind `Opaque`.

use super::Opaque;
use crate::mobs::cue::Cue;
use crate::mobs::model::{Hand, Seated};
use crate::mobs::sensing::{Ref, Uuid};
use crate::mobs::term::Value;

/// How an eaten block goes (`{:eat_block, cell, how}`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Eaten {
    /// Grass under it turns to dirt.
    Dirt,
    /// The plant it stands in is destroyed.
    Destroy,
}

/// An arrow a skeleton looses (`{:shoot, %{...}}`).
#[derive(Clone, Debug, PartialEq)]
pub struct Shot {
    pub target: Ref,
    /// The target's `{x, y, z, height}`.
    pub at: [f64; 4],
    /// The shooter's eye.
    pub from: [f64; 3],
    pub power: f64,
    pub pitch: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    /// `{:sound, id, source, volume, pitch, seed}`: a sound from the mob.
    Sound {
        id: i32,
        source: i32,
        volume: f64,
        pitch: f64,
        seed: i64,
    },
    /// A sound or particles for the players near (`mobs::cue`).
    Cue(Cue),
    /// `{:sound_at, id, source, {x, y, z}, volume, pitch}`.
    SoundAt {
        id: i32,
        source: &'static str,
        at: [f64; 3],
        volume: f64,
        pitch: f64,
    },
    /// `{:sound_block, ...}`: a block's sound (a family's).
    SoundBlock(Value),
    /// `{:swing, hand}`.
    Swing(Hand),
    /// `{:event, id}`: an entity event.
    Event(i32),
    /// `{:level_event, cell, type, data}`.
    LevelEvent {
        cell: [i32; 3],
        kind: i32,
        data: i32,
    },
    /// `{:attack, ref}`: a melee hit (`doHurtTarget`).
    Attack(Ref),
    /// `{:stab, ref, hit, dismounts}`: a charging spear's stab, `hit` with
    /// what it does, and whether it throws its target off what it rides.
    Stab {
        target: Ref,
        hit: Box<crate::mobs::combat::Hit>,
        dismounts: bool,
    },
    /// `{:attack_extra, ref, extras}`: what its family adds to a hit.
    AttackExtra(Ref, Value),
    /// `{:hurt, target, type, amount, actions}`: a hurt beyond its melee.
    Hurt {
        target: Ref,
        kind: Value,
        amount: f64,
        actions: Value,
    },
    /// `{:touch, target, amount, sound}`: a cube's touch.
    Touch {
        target: Ref,
        amount: f64,
        sound: Value,
    },
    /// `{:effect, target, actions}`: effects given without a hurt.
    GiveEffect {
        target: Ref,
        actions: Value,
    },
    /// `{:alert, uuid, target}`: another mob's target set at once.
    Alert {
        mob: Uuid,
        target: Ref,
    },
    /// `{:bred, ref}`: a partner bred (its age and love).
    Bred(Ref),
    /// `{:bred_by, uuid}`: the player whose animals bred.
    BredBy(Uuid),
    /// `{:tamed_by, uuid}`: the player that rode it until it was tame.
    TamedBy(Uuid),
    /// `{:offspring, type, data, at}`: a bred child.
    Offspring {
        type_id: u16,
        data: Value,
        at: [f64; 3],
    },
    /// `{:orb, value, at}`: an experience orb.
    Orb {
        value: i32,
        at: [f64; 3],
    },
    /// `{:own, uuid, change}`: another mob's own state changed.
    Own {
        mob: Uuid,
        change: Box<dyn Opaque>,
    },
    /// `{:remote, uuid, change}`: another mob's mind changed.
    Remote {
        mob: Uuid,
        change: Box<dyn Opaque>,
    },
    /// `{:brain, uuid, change}`: another brain mob's reaction.
    Brain {
        mob: Uuid,
        change: Box<dyn Opaque>,
    },
    /// `{:eat_block, cell, how}`.
    EatBlock {
        cell: [i32; 3],
        how: Eaten,
    },
    /// `{:remove_block, cell}`.
    RemoveBlock([i32; 3]),
    /// `{:destroy_progress, cell, progress}`: `destroyBlockProgress` by the
    /// mob, 0..=9 or -1 to clear (a vindicator breaking a door).
    DestroyProgress {
        cell: [i32; 3],
        progress: i32,
    },
    /// `{:destroy_block, cell, state}`: `destroyBlock(pos, true, mob)` of
    /// the block while it still holds `state` (a ravager's leaves).
    DestroyBlock {
        cell: [i32; 3],
        state: u16,
    },
    /// `{:push, target, velocity}`: `push(x, y, z)` on another (a ravager's
    /// roar throwing a mob back).
    Push {
        target: Ref,
        velocity: [f64; 3],
    },
    /// `{:ram, target, amount, power, {x, z}, from}`: a goat's ram from
    /// where it stood: a hurt that angers no one, then a knockback of its
    /// own whether it landed or not (halved by a shield).
    Ram {
        target: Ref,
        amount: f64,
        power: f64,
        direction: [f64; 2],
        from: [f64; 3],
    },
    /// Another mob's motion set at once (a frog's tongue pulling it in).
    Tug {
        target: Ref,
        velocity: [f64; 3],
    },
    /// `{:swallow, target}`: a frog's bite; what it killed is gone at once.
    Swallow(Ref),
    /// `{:hop, uuid}`: another mob that stands jumps (`jumpFromGround`,
    /// a panda's sneeze); its section lands it at once.
    Hop(Uuid),
    /// `{:pick_berries, cell, state}`: a fox picks the glow berries of the
    /// cave vines there, or leaves the sweet berry bush it picked at age 1.
    PickBerries {
        cell: [i32; 3],
        state: u16,
    },
    /// `{:take_block, ...}`, `{:place_carried, cell, state}`: an
    /// enderman's block.
    TakeBlock(Value),
    PlaceCarried {
        cell: [i32; 3],
        state: i32,
    },
    /// `{:grow, cell, from, to}`: `setBlockAndUpdate` of the crop a bee grew
    /// while it still is `from`.
    Grow {
        cell: [i32; 3],
        from: u16,
        to: u16,
    },
    /// `{:ripen, cell, from, to}`: the crop a farmer's bone meal grew
    /// (`setBlock` with flag 2: no neighbour hears it).
    Ripen {
        cell: [i32; 3],
        from: u16,
        to: u16,
    },
    /// `{:enter_hive, cell}`: a bee goes into the hive there
    /// (`BeehiveBlockEntity.addOccupant`), out of the world.
    EnterHive([i32; 3]),
    /// `{:trample, cell}`.
    Trample([i32; 3]),
    /// `{:raid_carrot, cell}`.
    RaidCarrot([i32; 3]),
    /// `{:lay_eggs, cell, ...}`.
    LayEggs(Value),
    /// `{:place_block, cell, state}`: a block it puts where the air still
    /// is (a frog's spawn, a snow golem's snow).
    PlaceBlock {
        cell: [i32; 3],
        state: u16,
    },
    /// `{:freeze, cell, from, to}`: the ice its Frost Walker makes of water
    /// no body stands in.
    Freeze {
        cell: [i32; 3],
        from: u16,
        to: u16,
    },
    /// `{:statue, cell, state}`: the statue a copper golem becomes, of its
    /// name.
    Statue {
        cell: [i32; 3],
        state: u16,
    },
    /// `{:flower, target}`: an iron golem's poppy on a copper golem's
    /// antenna.
    Flower(Ref),
    /// `{:chest, cell, open}`: the chest a copper golem is at and whether it
    /// holds it open, every tick it is near (VMC-043m3).
    Chest {
        cell: [i32; 3],
        open: bool,
    },
    /// `{:carry, cell, take}`: up to sixteen of a chest's first stack into
    /// a copper golem's hand, or what it holds into the chest.
    Carry {
        cell: [i32; 3],
        take: bool,
    },
    /// `{:infest, cell, state}`, `{:wake_infested, cell, state, spawn}`.
    Infest {
        cell: [i32; 3],
        state: i32,
    },
    WakeInfested(Value),
    /// `{:door, pos, open}`, `{:bed, pos, occupied}`.
    Door {
        cell: [i32; 3],
        open: bool,
    },
    Bed {
        cell: [i32; 3],
        occupied: bool,
    },
    /// `{:shoot, shot}`: an arrow.
    Shoot(Shot),
    /// `{:projectile, type, position, power, ...}`, `{:launch, type,
    /// %{...}}` (a witch's potion, a drowned's trident, a snow golem's
    /// snowball), `{:throw, ...}`, `{:shoot_bullet, ...}`.
    Projectile(Value),
    Launch(&'static str, Value),
    Throw(Value),
    ShootBullet(Value),
    /// `{:shoot_crossbow, %{...}}`: one projectile a mob's crossbow looses
    /// (VMC-044d2, `ai::crossbow::shoot`).
    ShootCrossbow(Value),
    /// `{:explode, blast}`.
    Explode(Value),
    /// A piglin's barter (`stopHoldingOffHandItem` of a gold ingot): the
    /// bartering table rolled with `seed` (`World.loot_seed`, the Elixir's
    /// `Loot.barter/1`) and each item thrown from `from` at `velocity`
    /// (`{:throw, stack, from, velocity}` per item).
    Barter {
        seed: i64,
        from: [f64; 3],
        velocity: [f64; 3],
    },
    /// `{:pickup, {:item, uuid}, count}`.
    Pickup {
        item: Uuid,
        count: i32,
    },
    /// `{:drop, stack}`.
    Drop(Value),
    /// `{:spill, stack, at}`: an item made at a place, with a new item's own
    /// motion (a farmer's bread, a composter's bone meal).
    Spill {
        stack: Value,
        at: [f64; 3],
    },
    /// `{:lay, velocity}`, `{:gift, table, velocity}`: drops of a table.
    Lay([f64; 3]),
    Gift {
        table: String,
        velocity: [f64; 3],
    },
    /// `{:throw_gift, table, from, velocity}`: a villager's gift to its
    /// hero (VMC-044e6), the table's items each thrown from `from`.
    ThrowGift {
        table: String,
        from: [f64; 3],
        velocity: [f64; 3],
    },
    /// `{:leave_gift, table, at}`: a cat's gift in the morning (VMC-043h),
    /// the table's items lying at `at`, moving as a new item does.
    LeaveGift {
        table: String,
        at: [f64; 3],
    },
    /// `{:perch, player}`: a parrot sits down on its owner's shoulder
    /// (VMC-043h), out of the world and into the player's data.
    Perch(Uuid),
    /// `{:ring_bell, pos}`: a villager rings the bell there with its facing
    /// (`BellBlock.attemptToRing`, VMC-044e6).
    RingBell([i32; 3]),
    /// `{:firework, at, dye, flight}`: a celebrating villager's rocket
    /// (VMC-044e6), one burst of the dye's firework colour.
    Firework {
        at: [f64; 3],
        dye: i32,
        flight: i32,
    },
    /// `{:lead, at}`, `{:knot_free, pos}`, `{:make_knot, pos}`.
    Lead([f64; 3]),
    KnotFree([i32; 3]),
    MakeKnot([i32; 3]),
    /// `{:spawn, type, opts}`, `{:spawn_body, body, uuid}`,
    /// `{:spawn_mob, ...}`, `{:jockey, uuid, at}`.
    Spawn {
        type_id: u16,
        options: Value,
    },
    SpawnBody(Box<crate::mobs::model::NativeMob>),
    /// `{:bolt, at}`: lightning that only shows (a skeleton trap's).
    Bolt([f64; 3]),
    /// `{:summon, body, uuid}`: a mob it summoned (an evoker's vex), made
    /// whole where it stands.
    Summon(Box<crate::mobs::model::NativeMob>),
    /// `{:fang, at, yaw, warmup}`: evoker fangs it conjured.
    Fang {
        at: [f64; 3],
        /// An `f32` value.
        yaw: f64,
        warmup: i32,
    },
    SpawnMob(Value),
    /// `{:seek, owner}`: it teleports to its owner in another group.
    Seek(Uuid),
    /// `{:jockey, uuid}`: the chicken it rides from now.
    Jockey(Uuid),
    /// `ejectPassengers`: these riders, no longer on it, get off.
    Eject(Vec<Seated>),
    /// `{:convert, type}`, `:discard`.
    Convert(u16),
    Discard,
    /// `{:elder_curse, at}`, `{:shulker_push, ...}`.
    ElderCurse([f64; 3]),
    /// `{:darkness, at}`: a warden darkens the players within 20 blocks.
    Darkness([f64; 3]),
    /// `{:sonic_boom, target, from, toward, steps}`: a warden's, along the
    /// unit vector `toward`, a block a step.
    SonicBoom {
        target: Ref,
        from: [f64; 3],
        toward: [f64; 3],
        steps: i32,
    },
    /// `{:game_event, name, cell}`: one it makes at a cell (a sniffer
    /// digging).
    GameEvent {
        event: &'static str,
        cell: [i32; 3],
    },
    /// `{:delivered, player, cell, stack}`: an allay threw `stack` to where
    /// it delivers, above block `cell`, for `player`.
    Delivered {
        player: Uuid,
        cell: [i32; 3],
        stack: Value,
    },
    ShulkerPush(Value),
    /// `{:locate, uuid, request, query}`: a structure query.
    Locate(Value),
    /// `{:merchant, request}`: a merchant's request of its owner
    /// (VMC-044b3: `{:offers_wanted, uuid, demand updates}`).
    Merchant(Value),
    /// An event of the living rules the AI made happen to the mob (a
    /// family's air drowning it), as its hurt path returns it.
    Living(crate::mobs::combat::Event),
}
