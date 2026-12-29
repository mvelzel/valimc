defmodule Valimc.World.Explosion do
  @moduledoc """
  An explosion (VMC-050a), as vanilla's `ServerExplosion.explode` runs it,
  in three parts:

  - **Reach.** The physics kernel casts the rays over the published rows
    (`Physics.Kernel.explosion/6`): the cells they reach, air included, as
    they stood when it went off.
  - **Entities.** Each owner whose entities lie in the reach box hits its
    own (`hits/3`): items and orbs lose the damage from their health
    (`ItemEntity.hurtServer`; a nether star resists) and are destroyed at 0,
    mobs are hurt, and everything left is pushed. Players are hit
    by their sessions (`Valimc.Player.Explosions`), so their hosts decide
    damage, knockback and the packet.
  - **Blocks.** The crater commits as one box edit across every owner it
    touches (`Valimc.World.BoxEdit`), from a job off the owner (`work/2`):
    its cells turn to air with the expected states they had, their loot
    (the tool-less mining loot, each item surviving `1 / radius` when the
    explosion decays drops) merges into stacks of at most 16 that pop at
    the first cell of each, and TNT it reaches primes with a short fuse
    (`TntBlock.wasExploded`). A cell whose state changed since is read
    again and planned from what stands there. A container spills as a mined
    one does; a block whose data ValiMC cannot drop is left standing
    (`Region.blown_contents/3`, VMC-095), and so is a moving piston.

  A wind burst (`wind`, a Wind Charged entity's death, VMC-037p) hurts
  nothing and shows gusts (`AbstractWindCharge.EXPLOSION_DAMAGE_CALCULATOR`):
  it only pushes. Its rays pass every block but `#blocks_wind_charge_explosions`,
  and what they reach is triggered instead of broken (`triggers/2`, VMC-043m5):
  doors, trapdoors, gates, buttons, levers, bells and lit candles, by a job
  that asks each owner (`Region.gust/2`). An enchantment's (`enchantment/5`), such as
  the mace's Wind Burst, may be one, with its own knockback multiplier
  (`knockback`, which scales every push), particles and sound; so
  is a wind charge's (`wind_charge/3`), whose type `charge` names: it moves no
  item, hanging or armour stand, and a breeze's triggers blocks only while
  mobs may grief.

  An explosion with `fire` (a ghast's fireball, VMC-037o) lights a third
  of its air cells over a solid block (`createFire`). Entity sources (who
  lit the TNT) come with their sources. Its `source` is the damage type it
  hurts with: a bed or respawn anchor's (VMC-040a) is
  `:bad_respawn_point`. One without `blocks` reaches no cell: an anchor
  next to water gives its own cell water's resistance, which every ray
  starts in and none outlasts. `by` is the uuid of the mob that blew up: it
  only pushes those its team keeps it from hurting (`doTeamsAllowDamage`).
  `wet`: what blew up was in water, which spares what hangs on walls.
  One without `rails`, a lit TNT minecart's, passes through rails and what
  they lie on and leaves them (`MinecartTNT.shouldBlockExplode`).
  """
  use Valimc.Data.Tags
  import Bitwise
  alias Valimc.Blocks.{Lightable, MiningLoot, Rails, Redstone}
  alias Valimc.Data.{BlockFacts, Blocks, Float32, Grid}

  alias Valimc.Entity.{
    Body,
    Attached,
    ItemBurning,
    ItemDrop,
    ItemMotionState,
    Projectile,
    Store,
    Tags,
    Vehicle
  }

  alias Valimc.Living.{Armor, Explosions}
  alias Valimc.Physics.Kernel
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.{BoxEdit, ContainerSpills, Dimension, GameRules, Region}
  alias Valimc.World.Scoreboard.Allies

  # An owner is busy while a plan holds its items, and a section on its way to
  # another group has none for a moment. How long a job (its deadline is 15 s)
  # goes on trying the craters it has, and how long each waits for a section
  # before it leaves out those that are gone (ms).
  @patience 10_000
  @handover 3_000

  defstruct [
    :center,
    :radius,
    decay: true,
    interacts: true,
    fire: false,
    source: :explosion,
    blocks: true,
    damages: true,
    wind: false,
    knockback: 1.0,
    by: nil,
    wet: false,
    rails: true,
    charge: nil,
    owner: nil,
    # Who caused it (a hit's `attacker`), and whether it treats every block
    # but `#wither_immune` as soft (`WitherSkull.getBlockExplosionResistance`).
    attacker: nil,
    soft: false,
    # Whether the hives it breaks let their bees out: TNT and creepers do
    # (`BeehiveBlock.getDrops`); any explosion angers the bees around them.
    frees_bees: false,
    # Whether the first mob it kills that has a head loses it (a charged
    # creeper's).
    beheads: false,
    # An enchantment's (`enchantment/4`): the only states that stop its rays, or
    # nil, and how clients show it (`ExplodePacket.shown/1`).
    immune: nil,
    shown: nil,
    # Whether what blew up is silent (`Entity.isSilent`): nobody hears it.
    silent: false
  ]

  # `#blocks_wind_charge_explosions`.
  tagged(windproof(tags), do: Enum.sort(block_states(tags, "blocks_wind_charge_explosions")))

  @tnt_offset Float32.round(0.98) * 0.0625
  @air Blocks.default_state("air")

  tagged(wither_immune(tags), do: Enum.sort(block_states(tags, "wither_immune")))

  @doc """
  A primed TNT's explosion at its position `{x, y, z}` (`PrimedTnt.explode`:
  power 4 at `getY(0.0625)`, drops decaying by the TNT game rule), `lit_by`
  behind it.
  """
  def tnt({x, y, z}, lit_by \\ nil),
    do:
      blame(
        %__MODULE__{
          center: {x, y + @tnt_offset, z},
          radius: 4.0,
          decay: GameRules.get(:tnt_explosion_drop_decay),
          frees_bees: true
        },
        lit_by
      )

  # Who lit it (an owner, or nil) is behind it (`getIndirectSourceEntity`).
  defp blame(explosion, lit_by),
    do: caused_by(explosion, lit_by && Projectile.attacker(lit_by))

  @doc """
  A TNT minecart's at `position` with `power` (`MinecartTNT.explode`), which
  spares the rails when it was `primed`, `lit_by` behind it.
  """
  def minecart(position, power, primed, lit_by \\ nil),
    do:
      blame(
        %__MODULE__{
          center: position,
          radius: power,
          decay: GameRules.get(:tnt_explosion_drop_decay),
          rails: not primed,
          frees_bees: true
        },
        lit_by
      )

  @doc "An End crystal's power-six block explosion (`EndCrystal.hurtServer`)."
  def crystal(position, silent \\ false),
    do: %__MODULE__{
      center: position,
      radius: 6.0,
      silent: silent,
      decay: GameRules.get(:block_explosion_drop_decay)
    }

  @doc """
  A bed's or respawn anchor's explosion at the centre of cell `{x, y, z}`
  (`BedBlock.destroyOnUse`, `RespawnAnchorBlock.explode`): power 5 with
  fire, hurting with `bad_respawn_point`, its drops decaying by the block
  explosion game rule; `blocks: false` for an anchor next to water.
  """
  def respawn_point({x, y, z}, blocks \\ true),
    do: %__MODULE__{
      center: {x + 0.5, y + 0.5, z + 0.5},
      radius: 5.0,
      fire: true,
      source: :bad_respawn_point,
      decay: GameRules.get(:block_explosion_drop_decay),
      blocks: blocks
    }

  @doc """
  A Wind Charged entity's burst at `center` of `strength`
  (`WindChargedMobEffect.onMobRemoved`: `ExplosionInteraction.TRIGGER`).
  """
  def wind(center, strength),
    do: %__MODULE__{
      center: center,
      radius: strength * 1.0,
      decay: false,
      damages: false,
      wind: true
    }

  @doc """
  An enchantment's explosion `about` (`Valimc.Living.Enchant.explosion/1`) at `{x, y, z}`
  (`ExplodeEffect`), of `radius`, every push scaled by `knockback` (nil: as any); `by` is
  the entity it goes off at (a hit's `attacker`).
  """
  def enchantment(about, {x, y, z}, radius, knockback, by) do
    {ox, oy, oz} = about.offset
    griefs = about.interaction != "mob" or GameRules.get(:mob_griefing)
    blocks = about.interaction != "none" and griefs

    decay =
      case about.interaction do
        "block" -> GameRules.get(:block_explosion_drop_decay)
        "mob" -> GameRules.get(:mob_explosion_drop_decay)
        "tnt" -> GameRules.get(:tnt_explosion_drop_decay)
        _ -> false
      end

    %__MODULE__{
      center: {x + ox, y + oy, z + oz},
      radius: radius * 1.0,
      fire: about.fire,
      decay: decay,
      blocks: blocks,
      interacts: blocks,
      damages: about.damage_type != nil,
      source: about.damage_type && Valimc.Protocol.DamageTypes.named(about.damage_type),
      attacker: if(about.blames, do: by),
      wind: about.interaction == "trigger",
      knockback: (knockback || 1.0) * 1.0,
      immune: about.immune,
      shown: about.shown,
      silent: about.blames and match?(%{silent: true}, by)
    }
  end

  defp wind_burst(center, radius, knockback),
    do: %__MODULE__{
      center: center,
      radius: radius * 1.0,
      decay: false,
      damages: false,
      wind: :wind_charge,
      knockback: knockback * 1.0
    }

  @doc """
  The burst of a wind charge of entity type `type` at `center`, shot by
  `owner` (a projectile's, or nil): a player's reaches 1.2 blocks and pushes
  1.22 times as hard, a breeze's 3 (`WindCharge` and `BreezeWindCharge.explode`).
  """
  def wind_charge("minecraft:wind_charge" = type, center, owner),
    do: %{
      wind_burst(center, Float32.round(1.2), Float32.round(1.22))
      | charge: type,
        owner: owner
    }

  def wind_charge("minecraft:breeze_wind_charge" = type, center, owner),
    do: %{wind(center, 3.0) | charge: type, owner: owner}

  # `shouldAffectBlocklikeEntities`.
  defp moves_blocklike?(%__MODULE__{charge: charge}) when charge != nil, do: false

  defp moves_blocklike?(%__MODULE__{interacts: interacts, wind: wind}),
    do: GameRules.get(:mob_griefing) or (interacts and wind == false)

  @doc """
  The explosion caused by `attacker` (a hit's, or nil): it hurts with
  `player_explosion` (`DamageSources.explosion`), which blames it.
  """
  def caused_by(%__MODULE__{} = explosion, nil), do: explosion

  def caused_by(%__MODULE__{} = explosion, %{uuid: _} = attacker),
    do: %{explosion | attacker: attacker, source: :player_explosion}

  @doc "Whether the explosion shows its small particle (`ServerExplosion.isSmall`)."
  def small?(%__MODULE__{radius: radius, interacts: interacts}),
    do: radius < 2.0 or not interacts

  @doc """
  The cells the explosion's rays reach in the current dimension, with their
  states: `{:ok, cells}`.
  """
  def reach(explosion, seed \\ random_seed())
  def reach(%__MODULE__{blocks: false}, _seed), do: {:ok, []}

  def reach(%__MODULE__{center: center, radius: radius} = explosion, seed) do
    {min_y, height} = Dimension.bounds(Dimension.current())

    view = Valimc.World.View.new()

    resist =
      cond do
        explosion.immune != nil -> {:only, explosion.immune}
        explosion.wind != false and explosion.shown == nil -> {:only, windproof()}
        explosion.soft -> {:soft, wither_immune()}
        explosion.rails -> {:spared, []}
        true -> {:spared, Rails.states()}
      end

    with {:ok, {cells, _unreadable}} <-
           Kernel.explosion(view, center, radius, seed, min_y, height, resist),
         do: {:ok, cells}
  end

  @doc """
  What the explosion does to entries of an owner's store (`id => entry`):
  `[{id, action}]` with `:destroy`, `{:push, impulse}`, an item's or orb's
  `{:push, impulse, health}` or `{:hurt, amount, impulse, source}` (with an
  explosion something caused, `{source, attacker}`). Entries outside its reach box or past twice its radius are left
  out.
  """
  def hits(%__MODULE__{center: center, radius: radius} = explosion, entries) do
    {x0, y0, z0, x1, y1, z1} = Explosions.reach(radius, center)

    candidates =
      for {id, %{entity: %{x: x, y: y, z: z}} = entry} <- entries,
          box = box(entry),
          intersects?(box, {x0, y0, z0, x1, y1, z1}),
          distance = Explosions.distance(radius, center, {x, y, z}),
          distance != nil,
          do: {id, entry, box, distance}

    {:ok, seen} =
      Kernel.exposure(Valimc.World.View.new(), center, Enum.map(candidates, &elem(&1, 2)))

    Enum.zip_with(candidates, seen, fn {id, entry, _box, distance}, seen ->
      {id, action(explosion, entry, distance, seen)}
    end)
  end

  @doc """
  An `action` of `hits/2` as `entry` rides or is ridden: a passenger is not
  pushed (`Entity.isPushedByExplosions`), nor is what a player steers, whose
  client adds the push to its own motion (`getControllingPassengerOrSelf`).
  `{action, nil | {player, impulse}}`.
  """
  def carried(%{body: body}, action) when elem(action, 0) in [:push, :hurt] do
    place = if elem(action, 0) == :push, do: 1, else: 2
    {_, vehicle} = Body.riding(body)

    case vehicle == nil && Body.pilot(body) do
      nil -> {action, nil}
      false -> {put_elem(action, place, {0.0, 0.0, 0.0}), nil}
      pilot -> {put_elem(action, place, {0.0, 0.0, 0.0}), {pilot, elem(action, place)}}
    end
  end

  def carried(_entry, action), do: {action, nil}

  defp action(explosion, %{kind: kind, entity: %{x: x, y: y, z: z}} = entry, distance, seen) do
    damage = Explosions.damage(explosion.radius, explosion.center, {x, y, z}, seen)
    origin = origin(entry)
    resistance = knockback_resistance(entry)

    impulse =
      explosion.center
      |> Explosions.knockback(origin, distance, seen, resistance)
      |> scale(explosion.knockback)

    cond do
      match?(%{body: %{type: "minecraft:end_crystal"}}, entry) ->
        if entry.body.data.invulnerable or not explosion.damages,
          do: {:push, {0.0, 0.0, 0.0}},
          else: :destroy

      # `BlockAttachedEntity.ignoreExplosion`.
      attached?(entry) ->
        if explosion.wet or not moves_blocklike?(explosion),
          do: {:hanging, {false, false}},
          else: {:hanging, {explosion.damages, impulse != {0.0, 0.0, 0.0}}}

      # Nor does it move or hurt a display, an interaction or a marker.
      inert?(entry) ->
        {:hanging, {false, false}}

      # `ArmorStand.ignoreExplosion`.
      match?(%{body: %{type: "minecraft:armor_stand"}}, entry) and
          (Map.get(entry.body.data, :invisible, false) or not moves_blocklike?(explosion)) ->
        {:push, {0.0, 0.0, 0.0}}

      # `ItemEntity.ignoreExplosion`.
      kind == :item and not moves_blocklike?(explosion) ->
        {:push, {0.0, 0.0, 0.0}}

      # One an explosion pushes is its source's now.
      match?(%{body: %Body{}}, entry) and Projectile.redirectable?(entry.body.type) ->
        {:redirect, impulse, explosion.owner}

      # `VehicleEntity.ignoreExplosion`: a mob's while mobs may not grief.
      vehicle?(entry) and not explosion.interacts ->
        {:push, {0.0, 0.0, 0.0}}

      not explosion.damages or spares?(explosion, entry.entity.uuid) ->
        {:push, impulse}

      kind == :mob or vehicle?(entry) ->
        {:hurt, damage, impulse, cause(explosion)}

      kind == :orb or (kind == :item and not Armor.resists?(entry.stack, explosion.source)) ->
        # `hurtServer` takes the damage off an item's or orb's health,
        # truncated (VMC-034n4e); one it leaves at 0 or below is gone.
        motion = Map.get(entry, :motion) || %ItemMotionState{}

        if spared?(entry[:preserved], explosion.attacker) do
          {:push, impulse}
        else
          case ItemBurning.hurt(motion, damage) do
            {_, true} -> :destroy
            {motion, false} -> {:push, impulse, motion.health}
          end
        end

      true ->
        {:push, impulse}
    end
  end

  # The damage type an explosion hurts with, and who is behind it.
  defp cause(%{attacker: nil, source: source}), do: source
  defp cause(%{attacker: attacker, source: source}), do: {source, attacker}

  @doc "Whether teams keep the explosion from hurting the entity `uuid`."
  def spares?(%__MODULE__{by: nil}, _uuid), do: false
  def spares?(%__MODULE__{by: by}, uuid), do: not Allies.allow_damage?(by, uuid)

  @doc """
  Apply `hits/2`'s actions to an authoritative store, resolving each change
  once and applying it at the entry's revision.
  """
  def apply_hits(store, key, actions) do
    Enum.reduce(actions, store, fn {id, action}, acc ->
      case acc.entries[id] do
        nil ->
          acc

        %{revision: revision} = entry ->
          # A destroyed shulker box or bundle spills in the same change (VMC-004b8).
          with {:ok, next} <- Store.change_entry(acc, id, revision, change(entry, action)),
               {:ok, next} <- spill(next, key, entry, action) do
            next
          else
            _ -> acc
          end
      end
    end)
  end

  defp spill(store, key, %{kind: :item, stack: stack, entity: e}, :destroy),
    do: Valimc.Entity.ItemSpill.spill(store, key, stack, {e.x, e.y, e.z})

  defp spill(store, _key, _entry, _action), do: {:ok, store}

  @doc "A resolved, revision-fenced store change for one authoritative explosion target."
  def change(_entry, :destroy), do: :remove
  # `Section.Hangings.blast/3` says what it does.
  def change(_entry, {:hanging, _}), do: :keep

  # A native mob (VMC-081d): its section hurts and pushes it now.
  def change(%{native: ref, entity: e}, {:hurt, amount, impulse, cause}) when ref != nil do
    {source, attacker} = with source when is_atom(source) <- cause, do: {source, nil}

    native(Valimc.Native.mob_section_blast(ref, e.entity_id, source, amount, impulse, attacker))
  end

  def change(%{body: %Body{data: %{hurt_dir: _}}} = entry, {:hurt, amount, impulse, {_, by}}),
    do: vehicle(entry.body, amount, impulse, by)

  def change(entry, {:hurt, amount, impulse, {source, _attacker}}),
    do: change(entry, {:hurt, amount, impulse, source})

  def change(%{native: ref, entity: e}, {:push, impulse}) when ref != nil,
    do: native(Valimc.Native.mob_section_push(ref, e.entity_id, impulse))

  def change(%{body: %Body{data: %{hurt_dir: _}} = body}, {:hurt, amount, impulse, _source}),
    do: vehicle(body, amount, impulse, nil)

  def change(%{body: body}, {:hurt, amount, impulse, source}) do
    {hurt, events} = Body.hurt(body, source, amount)
    {:body, Body.push(hurt, impulse), events}
  end

  def change(%{body: %Body{} = body}, {:push, impulse}),
    do: {:body, Body.push(body, impulse), []}

  # A wind charge is never pushed (`AbstractWindCharge.push`).
  def change(%{body: %Body{type: type, data: data} = body}, {:redirect, impulse, owner}) do
    body = %{body | data: %{data | owner: owner}}

    if Projectile.wind_charge?(type),
      do: {:body, body, []},
      else: {:body, Body.push(body, impulse), []}
  end

  def change(entry, {:push, impulse}), do: motion(entry, impulse, nil)
  def change(entry, {:push, impulse, health}), do: motion(entry, impulse, health)

  # `Invulnerable`, which no explosion passes: it only pushes.
  defp spared?(kept, by), do: Tags.invulnerable?(kept) and by[:creative] != true

  defp vehicle(body, amount, impulse, by) do
    case if(spared?(body.preserved, by), do: {body.data, false}, else: blown(body, amount, by)) do
      {_, true} -> {:break, Vehicle.drops(body)}
      {data, false} -> {:body, Body.push(%{body | data: data}, impulse), []}
    end
  end

  defp blown(body, amount, by), do: Vehicle.struck(body, amount, %{ignites: true, by: by})

  defp native({:ok, {_, events, {position, row}}}), do: {:native, position, row, events}
  defp native(_), do: :keep

  defp vehicle?(%{body: body}), do: Body.vehicle?(body)
  defp vehicle?(_entry), do: false

  defp attached?(%{body: %Body{type: type}}), do: Attached.attached?(type)
  defp attached?(_entry), do: false

  defp inert?(%{body: %Body{type: type}}), do: Valimc.Entity.Display.inert?(type)
  defp inert?(_entry), do: false

  # An item or orb pushed, with the health the explosion left it.
  defp motion(entry, impulse, health) do
    motion = Map.get(entry, :motion) || %ItemMotionState{}
    {vx, vy, vz} = motion.velocity
    {dx, dy, dz} = impulse
    motion = %{motion | velocity: {vx + dx, vy + dy, vz + dz}, health: health || motion.health}

    {:motion, motion}
  end

  @doc "The section keys (`{sx, sz}`) whose entities the explosion's reach box may hold."
  def sections(%__MODULE__{center: center, radius: radius}) do
    {x0, _, z0, x1, _, z1} = Explosions.reach(radius, center)
    chunk = fn v -> Integer.floor_div(floor(v), 16) end

    for cx <- chunk.(x0)..chunk.(x1),
        cz <- chunk.(z0)..chunk.(z1),
        uniq: true,
        do: Grid.region_key({cx, cz})
  end

  @doc "Whether store `entry`'s box meets `box` (`{x0, y0, z0, x1, y1, z1}`)."
  def box_hit?(entry, box), do: intersects?(box(entry), box)

  # An entity's box and the point it is pushed from.
  @doc "The collision box of a stored entry."
  def box(%{kind: kind, entity: %{x: x, y: y, z: z}} = entry) do
    if attached?(entry) do
      Attached.box(entry.body, {x, y, z})
    else
      {width, height} = size(kind, entry)
      {x - width / 2, y, z - width / 2, x + width / 2, y + height, z + width / 2}
    end
  end

  defp size(:item, _), do: fact_size("minecraft:item")
  defp size(:orb, _), do: fact_size("minecraft:experience_orb")
  defp size(_, %{body: %Valimc.Entity.NativeBody{dimensions: {w, h, _}}}), do: {w, h}
  defp size(_, %{body: %Body{mob: nil, type: type}}), do: fact_size(type)

  defp size(_, %{body: %Body{} = body}) do
    {w, h, _} = Body.dimensions(body)
    {w, h}
  end

  defp fact_size(type) do
    facts = Valimc.Data.EntityTypes.fetch(type)
    {facts.width, facts.height}
  end

  defp origin(%{entity: %{x: x, y: y, z: z}, body: %Body{type: "minecraft:tnt"}}), do: {x, y, z}

  defp origin(%{
         entity: %{x: x, y: y, z: z},
         body: %Valimc.Entity.NativeBody{dimensions: {_, _, eye}}
       }),
       do: {x, y + eye, z}

  defp origin(%{entity: %{x: x, y: y, z: z}, body: %Body{mob: %{}} = body}) do
    {_, _, eye} = Body.dimensions(body)
    {x, y + eye, z}
  end

  defp origin(%{kind: kind, entity: %{x: x, y: y, z: z}} = entry) do
    type =
      case {kind, entry} do
        {:item, _} -> "minecraft:item"
        {:orb, _} -> "minecraft:experience_orb"
        {_, %{body: body}} -> body.type
      end

    {x, y + Valimc.Data.EntityTypes.fetch(type).eye_height, z}
  end

  defp knockback_resistance(%{body: %Body{type: type, mob: %{attributes: attributes}}}),
    do: Valimc.Entity.Mob.base(type, attributes, "minecraft:explosion_knockback_resistance")

  defp knockback_resistance(%{body: %Valimc.Entity.NativeBody{explosion_resistance: resistance}}),
    do: resistance

  defp knockback_resistance(_entry), do: 0.0

  @doc "`impulse` times the explosion's knockback multiplier `k`."
  def scale(impulse, k) when k == 1.0, do: impulse
  def scale({x, y, z}, k), do: {x * k, y * k, z * k}

  defp intersects?({a0, b0, c0, a1, b1, c1}, {x0, y0, z0, x1, y1, z1}),
    do: a0 < x1 and a1 > x0 and b0 < y1 and b1 > y0 and c0 < z1 and c1 > z0

  ## Blocks

  @doc """
  The crater's plan from `cells` (`{position, state}`, as `reach/2` found
  them) for `dimension`: the box edit's parts by region key, with each part's
  edits, expected states and the entity records (drops and primed TNT) it
  adopts. `contents` has the block entities that go (`Region.blown_contents/3`);
  others stand.
  """
  def plan(%__MODULE__{} = explosion, cells, contents \\ %{}) do
    targets =
      cells
      |> Enum.reject(fn {position, state} ->
        BlockFacts.air?(state) or
          (BlockFacts.flag?(state, :block_entity) and not is_map_key(contents, position))
      end)
      |> Enum.shuffle()

    {records, stacks} =
      Enum.reduce(targets, {[], []}, fn {position, state}, {records, stacks} ->
        cond do
          not explosion.interacts ->
            {records, stacks}

          Blocks.name(Blocks.block_id(state)) == "tnt" ->
            if GameRules.get(:tnt_explodes),
              do: {[primed_tnt(position, explosion.attacker) | records], stacks},
              else: {records, stacks}

          true ->
            drops = drops(explosion, state, position, contents[position])
            {records, Enum.reduce(drops, stacks, &collect(&2, &1, position))}
        end
      end)

    records =
      records ++ Enum.map(stacks, fn {position, stack} -> ItemDrop.pop(position, stack) end)

    states = Map.new(targets)
    edits = if explosion.interacts, do: Map.new(targets, fn {p, _} -> {p, @air} end), else: %{}

    parts =
      edits
      |> Map.keys()
      |> Enum.group_by(&region/1)
      |> Map.new(fn {key, positions} ->
        {key,
         %{
           edits: Map.take(edits, positions),
           expected: Map.take(states, positions),
           entities: [],
           spill: Enum.any?(positions, &is_map_key(contents, &1))
         }}
      end)

    Enum.reduce(records, parts, fn %{x: x, z: z} = record, acc ->
      key = region({floor(x), 0, floor(z)})
      part = Map.get(acc, key, %{edits: %{}, expected: %{}, entities: []})
      Map.put(acc, key, %{part | entities: [record | part.entities]})
    end)
  end

  defp region({x, _, z}), do: Grid.region_key(Grid.chunk_key(x, z))

  # The block's tool-less loot with its source as breaker; with decay the
  # table's `survives_explosion` and `explosion_decay` read the radius.
  # Nothing drops without `block_drops` (`Block.popResource`, VMC-006d).
  # A container's own item is what its entry makes it (`ContainerSpills.loot/2`).
  # A block on its way drops as itself (`MovingPistonBlock.getDrops`).
  defp drops(explosion, _state, position, %{moved: moved}),
    do: drops(explosion, moved, position, nil)

  defp drops(explosion, state, position, entry) do
    with true <- GameRules.get(:block_drops),
         {:ok, stacks} <-
           MiningLoot.drops(state, position,
             entity: true,
             radius: if(explosion.decay, do: explosion.radius)
           ) do
      removed = if entry in [nil, %{}], do: [], else: [%{entry: entry, block: state}]

      stacks
      |> Enum.map(&%{stack: &1})
      |> ContainerSpills.loot(removed)
      |> Enum.map(& &1.stack)
    else
      _ -> []
    end
  end

  # `addOrAppendStack`: a drop merges into the collected stacks in order
  # (`ItemEntity.merge` up to 16, when both fit one stack), and what is left
  # starts a stack at its cell.
  defp collect(stacks, stack, position) do
    {stacks, left} =
      Enum.map_reduce(stacks, stack, fn {at, held}, left ->
        if left.count > 0 and ItemStack.same_item?(held, left) and
             held.count + left.count <= ItemStack.max_stack_size(held) do
          moved = max(0, min(min(ItemStack.max_stack_size(held), 16) - held.count, left.count))
          {{at, %{held | count: held.count + moved}}, %{left | count: left.count - moved}}
        else
          {{at, held}, left}
        end
      end)

    if left.count > 0, do: stacks ++ [{position, left}], else: stacks
  end

  # `TntBlock.wasExploded`: a primed TNT with a fuse of 10 to 29 ticks
  # (`getRandomShortFuse`).
  defp primed_tnt(position, attacker),
    do: primed_record(position, :rand.uniform(20) - 1 + 10, attacker)

  @doc """
  The record of a primed TNT with `fuse` at cell `{x, y, z}`'s bottom centre,
  lit by a hit's `attacker` or nobody.
  """
  def primed_record({x, y, z}, fuse, attacker \\ nil),
    do:
      Store.body_record(
        Body.primed_tnt(fuse, Projectile.lighter(attacker)),
        :crypto.strong_rand_bytes(16),
        {x + 0.5, y * 1.0, z + 0.5}
      )

  @doc """
  The job that commits the craters of `explosions` (`[{explosion, cells}]`)
  in `dimension` in order: `{:ok, committed}` with the count committed.
  """
  def work(dimension, explosions) do
    fn ->
      until = now() + @patience

      {:ok,
       Enum.count(explosions, fn {explosion, cells} ->
         result = commit(dimension, explosion, cells, until, now() + @handover)
         if result != :ok, do: lost(explosion, result)
         result == :ok
       end)}
    end
  end

  defp lost(explosion, reason) do
    require Logger
    Logger.warning("Explosion at #{inspect(explosion.center)} broke nothing: #{inspect(reason)}")
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  `createFire` over a crater's `parts`: each reached cell left air lights,
  one in three, over a block that renders solid (read where the reach did
  not cover it), as `BaseFireBlock.getState` picks the fire.
  """
  def fire(parts, %__MODULE__{fire: false}, _cells, _read), do: parts

  def fire(parts, %__MODULE__{}, cells, read) do
    states = Map.new(cells)
    edits = Enum.reduce(parts, %{}, fn {_, part}, acc -> Map.merge(acc, part.edits) end)
    after_edit = fn p -> Map.get(edits, p) || Map.get(states, p) || read.(p) end

    Enum.reduce(cells, parts, fn {{x, y, z} = position, state}, acc ->
      below = after_edit.({x, y - 1, z})

      if :rand.uniform(3) == 1 and BlockFacts.air?(Map.get(edits, position, state)) and
           below != nil and BlockFacts.flag?(below, :solid_render) do
        key = region(position)
        part = Map.get(acc, key, %{edits: %{}, expected: %{}, entities: []})

        Map.put(acc, key, %{
          part
          | edits: Map.put(part.edits, position, fire_state(below)),
            expected: Map.put_new(part.expected, position, state)
        })
      else
        acc
      end
    end)
  end

  @doc "`BaseFireBlock.getState` over a block that holds fire: soul fire on soul sand and soil."
  def fire_state(below) do
    if Blocks.name(Blocks.block_id(below)) in ["soul_sand", "soul_soil"],
      do: Blocks.default_state("soul_fire"),
      else: Blocks.default_state("fire")
  end

  @doc """
  The cells of `cells` a wind burst does something to; none for a breeze's
  while mobs may not grief (`ServerExplosion.canTriggerBlocks`).
  """
  def triggers(%__MODULE__{charge: charge}, cells) do
    if charge != "minecraft:breeze_wind_charge" or GameRules.get(:mob_griefing),
      do:
        Enum.filter(cells, fn {_, state} ->
          Redstone.gusted?(state) or (Lightable.candle?(state) and Lightable.lit?(state))
        end),
      else: []
  end

  # A wind burst's triggers, in vanilla's random order within each owner.
  defp commit(dimension, %__MODULE__{wind: wind}, cells, _until, handover) when wind != false do
    cells
    |> Enum.map(&elem(&1, 0))
    |> Enum.shuffle()
    |> Enum.group_by(&region/1)
    |> Enum.each(fn {key, positions} -> gust(dimension, key, positions, handover) end)
  end

  defp commit(_dimension, _explosion, [], _until, _handover), do: :ok

  defp commit(dimension, explosion, cells, until, handover) do
    read = fn position ->
      case BoxEdit.read(dimension, position, position) do
        {:ok, %{^position => state}} -> state
        _ -> nil
      end
    end

    result =
      with {:ok, contents} <- contents(dimension, explosion, cells) do
        parts = explosion |> plan(cells, contents) |> fire(explosion, cells, read)
        BoxEdit.commit(dimension, parts)
      end

    time = now()

    case result do
      :ok ->
        :ok

      {:error, _} = error when time >= until ->
        error

      {:error, :stale_revision} ->
        Process.sleep(10)
        commit(dimension, explosion, reread(dimension, cells), until, handover)

      {:error, busy}
      when busy in [:box_edit_pending, :box_edits_busy] or elem(busy, 0) == :retry ->
        Process.sleep(10)
        commit(dimension, explosion, cells, until, handover)

      {:error, :unloaded} when time < handover ->
        Process.sleep(10)
        commit(dimension, explosion, cells, until, handover)

      {:error, :unloaded} = error ->
        case Enum.filter(cells, fn {position, _} -> loaded?(dimension, position) end) do
          ^cells -> error
          left -> commit(dimension, explosion, left, until, handover)
        end

      error ->
        error
    end
  end

  defp loaded?(dimension, position),
    do:
      match?(
        {:ok, _},
        Valimc.World.existing_owner(Grid.section(dimension, region(position), :section))
      )

  defp gust(dimension, key, positions, until) do
    result =
      with {:ok, owner} <- Valimc.World.existing_owner(Grid.section(dimension, key, :section)),
           do: Region.gust(owner, positions)

    with {:error, {:retry, _}} <- result, true <- now() < until do
      Process.sleep(10)
      gust(dimension, key, positions, until)
    end
  end

  # The block entities that go, by position, from their owners.
  defp contents(_dimension, %__MODULE__{interacts: false}, _cells), do: {:ok, %{}}

  defp contents(dimension, explosion, cells) do
    for({position, state} <- cells, blowable?(state), do: position)
    |> Enum.group_by(&region/1)
    |> Enum.reduce_while({:ok, %{}}, fn {key, positions}, {:ok, acc} ->
      with {:ok, owner} <- Valimc.World.existing_owner(Grid.section(dimension, key, :section)),
           {:ok, contents} <- Region.blown_contents(owner, positions, explosion.frees_bees) do
        {:cont, {:ok, Map.merge(acc, contents)}}
      else
        {:error, {:retry, :region_unavailable}} -> {:halt, {:error, :unloaded}}
        {:error, {:retry, _}} = busy -> {:halt, busy}
        _ -> {:cont, {:ok, acc}}
      end
    end)
  end

  defp blowable?(state), do: BlockFacts.flag?(state, :block_entity)

  # What stands in the reached cells now, or stood there while no owner can say.
  defp reread(dimension, cells) do
    Enum.map(cells, fn {position, _} = cell ->
      case BoxEdit.read(dimension, position, position) do
        {:ok, %{^position => state}} -> {position, state}
        _ -> cell
      end
    end)
  end

  defp random_seed, do: :rand.uniform(1 <<< 62) - 1
end
