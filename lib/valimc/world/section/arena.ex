defmodule Valimc.World.Section.Arena do
  @moduledoc """
  The End's arena as its section runs it: the dragon's native kernel, the
  crystals and the summoning ritual, the exit portal and the gateways.
  """
  import Valimc.World.Section
  alias Valimc.Native
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Body, EffectCloud, ExperienceOrbs, Projectile, Store}
  alias Valimc.World.{BlockEntities, Explosion}
  alias Valimc.World.Section.{Rules, Shots}

  def dragon_effect({entity, {x, y, z}, {:dragon_contact, target, push, amount, wing}}, state) do
    # Its wing or head's `mob_attack` from where it is now.
    me = %{
      uuid: entity.uuid,
      entity_id: entity.entity_id,
      player: false,
      type: "minecraft:ender_dragon",
      mainhand: nil
    }

    hit = %{
      source: Valimc.Living.DamageSource.new(:mob_attack),
      amount: amount,
      attacker: me,
      direct: me,
      position: {x * 1.0, y * 1.0, z * 1.0}
    }

    case target do
      {:player, uuid} ->
        send(self(), {:player, uuid, {:dragon_contact, hit, push, wing}})
        state

      {:mob, uuid} ->
        case Enum.find(group_entries(state), fn {_, e} -> e.entity.uuid == uuid end) do
          {id, _} ->
            case group_entry(state, id) do
              {key, store, %{native: ref} = entry} when ref != nil ->
                # A native mob (VMC-081d): pushed, then hit, in its section.
                recent = wing and entry.body.recent
                hit = if amount > 0.0 and not recent, do: hit, else: %{hit | amount: 0.0}

                case Native.mob_section_hit(ref, id, hit, push) do
                  {:ok, {_, events, {position, row}}} ->
                    change_group_entry(state, key, store, id, {:native, position, row, events})

                  _ ->
                    state
                end

              _ ->
                state
            end

          _ ->
            state
        end
    end
  end

  def dragon_effect({e, _, {:fireball, at, direction}}, state) do
    owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: "minecraft:ender_dragon"}
    body = Projectile.new("minecraft:dragon_fireball", owner)

    body =
      Projectile.impulse(%{
        body
        | velocity: direction,
          data: Map.put(body.data, :world_tick, state.game_tick)
      })

    create_group_body(state, Store.body_record(body, :crypto.strong_rand_bytes(16), at))
  end

  def dragon_effect({e, _, {:dragon_flame, uuid, at}}, state) do
    owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: "minecraft:ender_dragon"}
    body = EffectCloud.dragon_breath(owner)

    body = %{
      body
      | data:
          body.data
          |> Map.merge(%{radius: 5.0, duration: 200, radius_per_tick: 0.0})
          |> Map.put(:world_tick, state.game_tick)
    }

    create_group_body(state, Store.body_record(body, uuid, at))
  end

  def dragon_effect({_, _, {:dragon_end_flame, uuid}}, state) do
    case Enum.find(group_entries(state), fn {_, e} -> e.entity.uuid == uuid end) do
      {id, _} ->
        case group_entry(state, id) do
          {key, store, _} -> change_group_entry(state, key, store, id, :remove)
          _ -> state
        end

      _ ->
        state
    end
  end

  def dragon_effect({_, _, {:dragon_xp, amount, at}}, state),
    do: Enum.reduce(ExperienceOrbs.drop(at, amount), state, &create_group_body(&2, &1))

  def dragon_effect({_, {x, y, z}, {:global_event, id}}, state) do
    Valimc.World.global_level_event(route_key(state), id, {floor(x), floor(y), floor(z)}, 0)
    state
  end

  def dragon_effect({e, _, :dragon_killed}, state) do
    if state.key == {0, 0},
      do: Valimc.World.Dragon.Arena.complete(state, e.uuid, arena_ops()),
      else: sibling_effect(state, {0, 0}, {:dragon_killed, e.uuid})
  end

  def dragon_effect(_, state), do: state

  def arena_ops do
    %{
      ready: fn state ->
        write_busy(state) == nil and Enum.all?(state.siblings, fn {_, peer} -> not peer.busy end)
      end,
      entries: &group_entries/1,
      edits: &arena_edits/2,
      spawn: &arena_spawn/1,
      gateway: &arena_gateway/2,
      ritual: &arena_ritual/2,
      queue: fn state, effect ->
        %{state | sibling_effects: state.sibling_effects ++ [{state.key, effect}]}
      end,
      event: fn state, id, at ->
        {x, _, z} = at
        route = Grid.section(state.dimension, Grid.chunk_key(x, z))
        Valimc.World.publish(route, {:level_events, [{at, id, 0}]})
        state
      end,
      packet: fn uuid, packet -> send(self(), {:player, uuid, {:boss_packet, packet}}) end
    }
  end

  defp arena_spawn(state) do
    {:ok, body} = Body.new("minecraft:ender_dragon")

    {yaw, random} =
      Valimc.Data.JavaRandom.next_float(state.ai_random || Valimc.Data.JavaRandom.create())

    yaw = Valimc.Data.Float32.round(yaw * 360.0)
    body = %{body | yaw: yaw, head_yaw: yaw, data: %{body.data | phase: 0}}
    uuid = :crypto.strong_rand_bytes(16)
    record = Store.body_record(body, uuid, {0.0, 128.0, 0.0})
    state = create_body(%{state | ai_random: random}, record)

    case Store.find(state.entities.store, uuid) do
      {:ok, _} -> {state, uuid}
      _ -> {state, nil}
    end
  end

  # Native feature intents use the existing fenced rules, drops, container
  # spills, neighbour updates and one shared group frame.
  defp arena_edits(state, intents) do
    view = Valimc.World.View.new(state.dimension)
    {min_y, height} = Valimc.World.Dimension.bounds(state.dimension)

    intents =
      Enum.filter(intents, fn {{_, y, _}, _, _} -> y >= min_y and y < min_y + height end)

    cells = Enum.map(intents, &elem(&1, 0))
    initial = Map.new(Enum.zip(cells, Valimc.World.View.blocks(view, cells)))

    {_projected, actions} =
      Enum.reduce(intents, {initial, []}, fn {cell, block, drops}, {projected, actions} ->
        old = Map.get(projected, cell)

        next =
          cond do
            old == nil or old == block ->
              []

            drops and not Valimc.Data.BlockFacts.air?(old) ->
              [
                {:edit, cell, old, nil, nil, [:drops]},
                {:edit, cell, Valimc.Data.BlockFacts.fluid_remains(old), block, nil, [:updates]}
              ]

            true ->
              [{:edit, cell, old, block, nil, [:updates]}]
          end

        {Map.put(projected, cell, block), Enum.reverse(next, actions)}
      end)

    {state, _} = Rules.rule_run(state, %{actions: Enum.reverse(actions)})
    state
  end

  defp arena_gateway(state, at) do
    type = Valimc.Blocks.BlockEntityTypes.type_id(Valimc.Data.Blocks.default_state("end_gateway"))
    {:ok, nbt} = BlockEntities.encode_nbt({:compound, %{"Age" => {:long, 0}}})
    key = Grid.region_key(Grid.chunk_key(elem(at, 0), elem(at, 2)))
    entry = %{at => {type, nbt}}

    state =
      if key == state.key do
        {:ok, entities} = BlockEntities.add(state.block_entities, entry)
        %{state | block_entities: entities}
      else
        sibling_effect(state, key, {:arena_entries, entry})
      end

    intents =
      for {cell, block} <- Valimc.World.Portal.Gateway.structure(at), do: {cell, block, false}

    arena_edits(state, intents)
  end

  defp arena_ritual(state, {:beam, uuids, target}) do
    arena_crystals(state, fn entry ->
      if entry.entity.uuid in uuids, do: %{entry.body.data | beam: target}, else: entry.body.data
    end)
  end

  defp arena_ritual(state, :reset_spike_crystals) do
    arena_crystals(state, fn entry ->
      if Valimc.World.Dragon.Ritual.on_spike?(entry.entity, state.arena_spikes),
        do: %{entry.body.data | invulnerable: false, beam: nil},
        else: entry.body.data
    end)
  end

  defp arena_ritual(state, {kind, spike}) when kind in [:pillar_clear, :pillar_build] do
    {clear, build} = Map.fetch!(state.arena_pillars, {spike.x, spike.z})
    intents = Valimc.World.Dragon.Ritual.intents(if kind == :pillar_clear, do: clear, else: build)
    state = arena_edits(state, intents)

    if kind == :pillar_build do
      {:ok, body} = Body.new("minecraft:end_crystal")

      {yaw, random} =
        Valimc.Data.JavaRandom.next_float(state.ai_random || Valimc.Data.JavaRandom.create())

      body = %{
        body
        | yaw: Valimc.Data.Float32.round(yaw * 360.0),
          data: %{body.data | invulnerable: true, beam: {0, 128, 0}}
      }

      record =
        Store.body_record(
          body,
          :crypto.strong_rand_bytes(16),
          {spike.x + 0.5, spike.height + 1.0, spike.z + 0.5}
        )

      create_group_body(%{state | ai_random: random}, record)
    else
      state
    end
  end

  defp arena_ritual(state, {:pillar_blast, spike}) do
    # Every block the power-five rays can reach lies inside the cleared
    # 21-cube. Keep the native entity damage and large particle without
    # starting an asynchronous empty crater.
    Shots.explode(state, %Explosion{
      center: {spike.x + 0.5, spike.height * 1.0, spike.z + 0.5},
      radius: 5.0,
      blocks: false
    })
  end

  defp arena_ritual(state, {:ritual_explode, uuid, position}) do
    # Capture all positions before the first blast: earlier blasts may
    # discard later crystals, but native still explodes every listed one.
    state =
      arena_crystals(state, fn entry ->
        if entry.entity.uuid == uuid, do: %{entry.body.data | beam: nil}, else: entry.body.data
      end)

    state =
      case Enum.find(group_entries(state), fn {_, e} -> e.entity.uuid == uuid end) do
        {id, _} ->
          {key, store, _} = group_entry(state, id)
          change_group_entry(state, key, store, id, :remove)

        nil ->
          state
      end

    Shots.explode(state, %Explosion{
      center: position,
      radius: 6.0,
      blocks: false,
      interacts: false
    })
  end

  defp arena_crystals(state, change) do
    ids = for {id, %{body: %Body{type: "minecraft:end_crystal"}}} <- group_entries(state), do: id

    Enum.reduce(ids, state, fn id, state ->
      {key, store, entry} = group_entry(state, id)
      data = change.(entry)

      if data == entry.body.data,
        do: state,
        else: change_group_entry(state, key, store, id, {:body, %{entry.body | data: data}, []})
    end)
  end

  def crystal_destroyed(state, crystal, hit) do
    if Valimc.World.Dimension.facts(state.dimension).dragon_fight do
      state = arena_crystal_change(state, crystal.uuid)
      point = {floor(crystal.x), floor(crystal.y), floor(crystal.z)}

      player =
        case hit[:attacker] do
          %{player: true, uuid: uuid} ->
            Enum.find(state.player_sensed, &(&1.uuid == uuid))

          _ ->
            state.player_sensed
            |> Enum.filter(fn p ->
              p.alive and p.mode not in [:creative, :spectator] and not p.invulnerable and
                squared({p.x, p.y, p.z}, point) <= 4096.0
            end)
            |> Enum.min_by(&squared({&1.x, &1.y, &1.z}, point), fn -> nil end)
        end

      player =
        if player do
          %{
            id: player.id,
            position: {player.x, player.y, player.z},
            height: player.height,
            eligible:
              player.alive and player.mode not in [:creative, :spectator] and
                not player.invulnerable,
            attacker: %{
              uuid: player.uuid,
              entity_id: player.id,
              player: true,
              type: "minecraft:player",
              mainhand: nil
            }
          }
        end

      arena = state.arena || get_in(state.siblings, [{0, 0}, :arena])

      dragons =
        for {id, %{body: %{type: "minecraft:ender_dragon"}, entity: e}} <-
              group_entries(state),
            arena == nil or arena.dragon == e.uuid,
            do: id

      Enum.reduce(dragons, state, fn id, state ->
        case group_entry(state, id) do
          # A native dragon (VMC-081d) in its section, over its arena.
          {key, store, %{native: ref}} when ref != nil ->
            striker =
              player &&
                {player.id, player.position, player.height * 1.0, player.eligible,
                 player.attacker}

            direct =
              {crystal.uuid, crystal.entity_id,
               {crystal.x * 1.0, crystal.y * 1.0, crystal.z * 1.0}}

            case Native.mob_section_dragon_crystal(
                   ref,
                   state.mob_world,
                   Shots.native_level(state.dimension, state.game_tick),
                   id,
                   {crystal.uuid, direct, striker},
                   native_dragon(state)
                 ) do
              {:ok, {_, events, {position, row}}} ->
                change_group_entry(state, key, store, id, {:native, position, row, events})

              _ ->
                state
            end

          _ ->
            state
        end
      end)
    else
      state
    end
  end

  defp arena_crystal_change(state, uuid) do
    arena = state.arena || get_in(state.siblings, [{0, 0}, :arena])

    if arena do
      count = Valimc.World.Dragon.Arena.count_crystals(state, arena_ops())
      arena = %{arena | alive_crystals: count, scan: 0}

      if state.arena do
        Valimc.World.Dragon.Ritual.destroyed(%{state | arena: arena}, uuid, arena_ops())
      else
        {projected, _} = Valimc.World.Dragon.Fight.crystal_destroyed(arena, uuid)
        state = put_in(state.siblings[{0, 0}].arena, projected)
        sibling_effect(state, {0, 0}, {:arena_crystal_destroyed, count, uuid})
      end
    else
      state
    end
  end

  defp squared({x, y, z}, {a, b, c}),
    do: (x - a) * (x - a) + (y - b) * (y - b) + (z - c) * (z - c)

  # A dragon's arena (VMC-081d, `mob_tick`'s `dragon`): the fight's crystal
  # count and whether it was won before and the group's end crystals (its
  # section reads the mobs its wings and head may touch).
  def native_dragon(state) do
    arena = state.arena || get_in(state.siblings, [{0, 0}, :arena])
    entries = group_entries(state)

    crystals =
      for {_, %{body: %Body{type: "minecraft:end_crystal"} = body, entity: e}} <- entries do
        {w, h, _} = Body.dimensions(body)
        {x, y, z} = {e.x * 1.0, e.y * 1.0, e.z * 1.0}
        {e.uuid, {x, y, z}, {x - w / 2, y, z - w / 2, x + w / 2, y + h, z + w / 2}}
      end

    %{
      crystals: arena && arena.alive_crystals,
      previous_kill: arena == nil or arena.previous_kill,
      crystal_bodies: crystals
    }
  end
end
