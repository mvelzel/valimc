defmodule Valimc.World.Section.Storms do
  @moduledoc """
  Weather's work on what the section holds beyond its blocks (VMC-039d):
  lightning bolts tick and strike the entities around them
  (`Entity.thunderHit` and its overrides), and growing snow lifts what stands
  in it. The columns lightning strikes start their bolts through
  `Valimc.World.Lightning`.
  """
  import Valimc.World.Section
  alias Valimc.Native
  alias Valimc.Data.Box
  alias Valimc.Entity.{Body, ItemBurning, ItemMotionState, LightningBolt, Store, Tags}
  alias Valimc.Living.{DamageSource, LocalDifficulty}
  alias Valimc.Player.Advancements.Events
  alias Valimc.World.{Clock, Explosion, GameEvents, GameRules, Lightning, NearDifficulty}
  alias Valimc.World.Scoreboard.Feed
  alias Valimc.World.Section.{Hangings, Rules, Shots}

  @damage 5.0
  # Turtles take all of it (`Float.MAX_VALUE`).
  @fatal 3.4028234663852886e38
  @animals %{
    "minecraft:pig" => "minecraft:zombified_piglin",
    "minecraft:villager" => "minecraft:witch"
  }

  @doc """
  What the random phase's weather did beyond the blocks (`BlockRules.run/4`):
  lightning struck columns, and snow grew under what stands on it.
  """
  def weathered(state, nil), do: state
  def weathered(state, %{strikes: [], raised: []}), do: state

  def weathered(state, %{strikes: strikes, raised: raised}) do
    if strikes != [] do
      players = for {position, _} <- state.player_targets, do: position

      living =
        for target <- Shots.projectile_targets(state),
            Valimc.Data.EntityTypes.living?(target.type),
            do: target

      stores = Map.new(state.siblings, fn {key, sibling} -> {key, sibling.blocks} end)
      stores = Map.put(stores, state.key, state.blocks)
      Lightning.strike(strikes, state.dimension, players, living, stores)
    end

    if raised == [], do: state, else: lift(state, raised)
  end

  # `Block.pushEntitiesUp`: what is in the slab a layer added to the snow's
  # collision box stands on it.
  defp lift(state, raised) do
    slabs =
      for {{x, y, z}, layers} <- raised, layers > 1 do
        top = y + (layers - 1) / 8.0
        {{x * 1.0, top - 0.125, z * 1.0, x + 1.0, top, z + 1.0}, top}
      end

    store =
      for {id, entry} <- state.entities.store.entries,
          {slab, top} <- slabs,
          Explosion.box_hit?(entry, slab),
          reduce: state.entities.store do
        store -> lift_entry(store, state.key, id, entry, top)
      end

    effect = {:players, {:raised, slabs}}
    %{put_entities(state, store) | sibling_effects: state.sibling_effects ++ [effect]}
  end

  defp lift_entry(store, _key, id, %{native: ref}, top) when ref != nil do
    case Native.mob_section_effect(ref, id, {:raise, top}) do
      {:ok, {_, events, {position, row}}} -> Store.native_change(store, id, position, row, events)
      _ -> store
    end
  end

  defp lift_entry(store, key, id, %{kind: kind, entity: e} = entry, top)
       when kind in [:item, :orb] do
    motion = Map.get(entry, :motion) || %ItemMotionState{}
    step = %{id: id, revision: entry.revision, position: {e.x, top, e.z}, motion: motion}

    case Store.advance(store, key, store.epoch, [step]) do
      {:ok, store, _} -> store
      _ -> store
    end
  end

  defp lift_entry(store, _key, _id, _entry, _top), do: store

  @doc "One tick of the lightning bolt `id` (`LightningBolt.tick/4`)."
  def tick_bolt(state, id, %{entity: e, body: body, revision: revision} = entry) do
    position = {e.x, e.y, e.z}
    {difficulty, _} = Clock.difficulty()

    players = for {at, _} <- state.player_targets, do: at
    radius = GameRules.get(:fire_spread_radius_around_player)
    spreads? = LightningBolt.spreads?(position, radius, players)

    {data, actions, hits?} =
      LightningBolt.tick(body.data, position, spreads?, difficulty.level >= 2)

    # `LightningBolt.tick`'s first: where it struck.
    if body.data.life == 2,
      do: GameEvents.emit(:lightning_strike, position, fn -> GameEvents.source(entry) end)

    store = state.entities.store

    changed =
      if data do
        next = %{body | data: %{data | world_tick: state.game_tick}}
        Store.step_body(store, state.key, id, revision, position, next)
      else
        Store.remove(store, store.epoch, id, revision)
      end

    state =
      case changed do
        {:ok, store, _} -> put_entities(state, store)
        {:ok, store} -> put_entities(state, store)
        _ -> state
      end

    {state, fires} = burn(state, actions)

    state =
      if fires > 0 and data, do: note(state, id, &%{&1 | fires: &1.fires + fires}), else: state

    cond do
      hits? -> hit_around(state, id, position)
      data == nil -> tell_seen(state, position, body.data)
      true -> state
    end
  end

  # What it does to blocks, and how many fires it set.
  defp burn(state, []), do: {state, 0}

  defp burn(state, actions) do
    {state, outcome} = Rules.rule_run(state, %{actions: actions})
    lit = for {{:spark, _}, 1} <- Enum.zip(actions, Map.get(outcome || %{}, :results, [])), do: 1
    {state, length(lit)}
  end

  defp note(state, id, change) do
    case state.entities.store.entries[id] do
      %{body: %Body{} = body} ->
        body = %{body | data: change.(body.data)}
        put_entities(state, Store.change_body(state.entities.store, id, body, []))

      _ ->
        state
    end
  end

  # The advancements of whom saw it (VMC-052c): the mobs near it that it
  # never struck.
  defp tell_seen(state, position, data) do
    box = LightningBolt.seen_box(position)

    bystanders =
      for {_, %{kind: :mob} = entry} <- group_entries(state),
          entry.entity.uuid not in data.struck,
          Explosion.box_hit?(entry, box),
          do: Events.mob(entry, state.dimension)

    players = for %{uuid: uuid, position: at} <- state.player_bodies, do: {uuid, at}
    Events.lightning(players, position, state.dimension, data.fires, bystanders)
    state
  end

  # Everything the group holds around the bolt, then its players.
  defp hit_around(state, bolt, position) do
    box = LightningBolt.box(position)
    # `DamageSources.lightningBolt`: no entity deals it.
    hit = %{source: DamageSource.new(:lightning_bolt), amount: @damage}

    around =
      for {id, entry} <- group_entries(state), Explosion.box_hit?(entry, box), do: {id, entry}

    near = for {id, _} <- around, do: id
    mobs = for {_, %{kind: :mob} = entry} <- around, do: entry
    players = for p <- state.player_bodies, Box.intersects?(box, p.box), do: p.uuid
    struck = for({_, %{entity: %{uuid: uuid}}} <- around, do: uuid) ++ players

    with %{body: %Body{data: %{cause: cause}}} when cause != nil <-
           state.entities.store.entries[bolt],
         do: Events.channeled(cause, Enum.map(mobs, &Events.mob(&1, state.dimension)))

    state = note(state, bolt, &%{&1 | struck: Enum.uniq(struck ++ &1.struck)})
    state = Enum.reduce(Enum.sort(near), state, &strike(&2, bolt, &1, hit))

    for uuid <- players, do: send(self(), {:player, uuid, {:hurt, hit}})
    state
  end

  defp strike(state, bolt, id, hit) do
    case group_entry(state, id) do
      nil -> state
      {key, store, entry} -> struck(state, bolt, id, {key, store, entry}, hit)
    end
  end

  # One bolt changes a mooshroom's colour once, and never hurts it.
  defp struck(state, bolt, id, {_, _, %{native: ref, body: %{type: "minecraft:mooshroom"}}}, _hit)
       when ref != nil do
    case first(state, bolt, id) do
      {true, state} -> Shots.native_effect(state, id, {:thunder, true}) || state
      {false, state} -> state
    end
  end

  # `ArmorStand.thunderHit` does nothing.
  defp struck(state, _bolt, _id, {_, _, %{body: %{type: "minecraft:armor_stand"}}}, _hit),
    do: state

  defp struck(state, bolt, id, {key, store, %{native: ref, body: %{type: type}} = entry}, hit)
       when ref != nil do
    {difficulty, _} = Clock.difficulty()

    case @animals[type] do
      into when into != nil and difficulty.level > 0 ->
        convert(state, id, {key, store, entry}, into)

      _ when type == "minecraft:turtle" ->
        hurt(state, id, entry, %{hit | amount: @fatal})

      _ ->
        # It takes a stage off a copper golem once (VMC-043m2).
        {first, state} =
          if type == "minecraft:copper_golem", do: first(state, bolt, id), else: {true, state}

        state = Shots.native_effect(state, id, {:thunder, first}) || state
        hurt(state, id, entry, hit)
    end
  end

  defp struck(state, _bolt, id, {key, store, %{kind: kind} = entry}, _hit)
       when kind in [:item, :orb] do
    motion = Map.get(entry, :motion) || %ItemMotionState{}

    case if(Tags.invulnerable?(entry[:preserved]),
           do: {motion, false},
           else: ItemBurning.hurt(motion, @damage)
         ) do
      {_, true} ->
        state = change_group_entry(state, key, store, id, :remove)
        spill(state, entry)

      {motion, false} ->
        change_group_entry(state, key, store, id, {:motion, motion})
    end
  end

  defp struck(state, _bolt, id, {_, _, %{body: %Body{type: "minecraft:cushion"}}} = held, _hit),
    do: Hangings.thunder(state, id, held)

  defp struck(state, _bolt, id, {_, _, %{body: %Body{type: type} = body} = entry}, hit) do
    if type == "minecraft:end_crystal" or Body.vehicle?(body),
      do: hurt(state, id, entry, hit),
      else: state
  end

  defp struck(state, _bolt, _id, _entry, _hit), do: state

  # Whether `bolt` has not turned mob `id` before (`lastLightningBoltUUID`).
  defp first(state, bolt, id) do
    case state.entities.store.entries[bolt] do
      %{body: %Body{data: %{turned: turned}}} ->
        if id in turned,
          do: {false, state},
          else: {true, note(state, bolt, &%{&1 | turned: [id | turned]})}

      _ ->
        {false, state}
    end
  end

  defp hurt(state, id, entry, hit) do
    target = %{ref: {:mob, id}, uuid: entry.entity.uuid}
    elem(Shots.projectile_hurt(state, target, hit), 1)
  end

  # A destroyed shulker box's or bundle's items (`ItemEntity.onDestroyed`).
  defp spill(state, %{kind: :item, stack: stack, entity: e}) do
    stack
    |> Valimc.Entity.ItemSpill.records({e.x, e.y, e.z})
    |> Enum.reduce(state, &create_group_body(&2, &1))
  end

  defp spill(state, _entry), do: state

  # `Pig.thunderHit` and `Villager.thunderHit`: a zombified piglin with its
  # golden weapon, or a witch made as one that converted; neither keeps the
  # gear, both stay.
  defp convert(state, id, {key, store, entry}, into) do
    %{x: x, y: y, z: z} = entry.entity
    special = LocalDifficulty.special(NearDifficulty.in_section(state, {x, y, z}))
    uuid = :crypto.strong_rand_bytes(16)

    case converted(entry, id, uuid, into, special, {x, y, z}) do
      {:ok, record} ->
        Feed.inherit(uuid, entry.entity.uuid)

        state
        |> change_group_entry(key, store, id, :remove)
        |> create_group_body(%{record | mob: gear(record.mob, into)})
        |> remount(entry, record)

      _ ->
        state
    end
  end

  defp gear(mob, into) do
    mob = mob |> Map.delete(:drop_chances) |> Map.put(:persistent, true)

    if into == "minecraft:witch" do
      mob |> Map.merge(%{equipment: %{}, finalize: :conversion}) |> Map.delete(:can_pick_up_loot)
    else
      weapon = if :rand.uniform(20) == 1, do: "golden_spear", else: "golden_sword"
      %{mob | equipment: %{mainhand: Valimc.Protocol.ItemStack.new(weapon)}}
    end
  end
end
