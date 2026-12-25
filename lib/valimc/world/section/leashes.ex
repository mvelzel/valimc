defmodule Valimc.World.Section.Leashes do
  @moduledoc """
  Leash knots and mobs, and the mobs tied to them, across a group's sections.
  """
  use Valimc.Data.Tags
  import Bitwise, only: [<<<: 2]
  import Valimc.World.Section
  alias Valimc.Data.{Box, Grid}
  alias Valimc.Entity.{Body, NativeBody, Store}
  alias Valimc.Native
  alias Valimc.World.{Blocks, GameEvents}
  alias Valimc.World.Section.{BoatLeads, Riding}

  # Fence knots (VMC-043c3, `LeashFenceKnotEntity`): `pos => network id`;
  # a knot's entity stands at its block's corner, as vanilla spawns it.
  @knot "minecraft:leash_knot"
  tagged(fences(tags), do: MapSet.new(ids(tags, "block", "fences")))
  @lead_item Valimc.Protocol.ItemTypes.id("minecraft:lead")

  def knots(state) do
    if group_knots?(state) do
      for {id, %{kind: :object, body: %Body{type: @knot}, entity: e}} <-
            near_entries(state),
          into: %{},
          do: {{floor(e.x), floor(e.y), floor(e.z)}, id}
    else
      %{}
    end
  end

  def fence?(state, pos) do
    case Blocks.get(state.blocks, pos) do
      nil -> false
      block -> MapSet.member?(fences(), Valimc.Data.Blocks.block_id(block))
    end
  end

  # Whether the group may hold a knot: this store's, or a sibling's as the
  # group handed in which do (`knotted`) without asking each sibling.
  def group_knots?(%{knotted: %MapSet{} = knotted} = state),
    do:
      Store.has_type?(state.entities.store, @knot) or
        Enum.any?(knotted, &(&1 != state.key and Map.has_key?(state.siblings, &1)))

  def group_knots?(state), do: group_has_type?(state, @knot)

  defp group_has_type?(state, type),
    do:
      Store.has_type?(state.entities.store, type) or
        Enum.any?(state.siblings, fn {key, peer} ->
          key != state.key and Store.has_type?(peer.entities, type)
        end)

  # The mobs and boats on leads around the section: `{id, body, position}`.
  def leash_mobs(state) do
    mobs =
      for {id, %{kind: :mob, body: body, entity: e}} <- near_entries(state),
          Valimc.Entity.Leashes.leash(body) != nil,
          do: {id, body, {e.x, e.y, e.z}}

    mobs ++ BoatLeads.led(state)
  end

  # Those of them that take another holder now (`canBeLeashed`: no wolf that
  # grew angry).
  def willing(state, mobs) do
    Enum.filter(mobs, fn
      {_, %Body{mob: nil}, _} ->
        true

      {id, _, _} ->
        {_, _, %{native: ref}} = group_entry(state, id, true)
        ref != nil and elem(Native.mob_section_leadable(ref, id), 0)
    end)
  end

  @doc """
  A player's use of mob `id` as far as other mobs' leads go (VMC-043n4,
  `Entity.interact` before the mob's own part): sneaking, the mobs it leads
  are tied to a grown one that takes a lead itself; shears cut its own lead
  and those of the mobs it holds. `{:ok, reply, state}` or `:pass`.
  """
  def mob_use(state, id, %{native: ref, body: body, entity: e} = entry, request) do
    at = {e.x, e.y, e.z}
    shears = Valimc.Entity.Leashes.tool(request.item) == :shears

    with true <- body.alive and (request[:sneaking] == true or shears),
         [_ | _] = mobs <- leash_mobs(state),
         :pass <-
           if(request[:sneaking] && Native.mob_section_leadable(ref, id) == {true, false},
             do: tie(state, {id, e.uuid, body, at}, request),
             else: :pass
           ),
         true <- shears,
         [_ | _] <- Valimc.Entity.Leashes.held(mobs, e.uuid, body, at),
         {:ok, state} <- shear(state, id, entry) do
      Valimc.World.Sounds.play(cell(at), "minecraft:item.shears.snip", :player)
      {:ok, %{hand: {:wear, 1}, swing: false, others: nil}, state}
    else
      {:ok, _, _} = done -> done
      _ -> :pass
    end
  end

  @doc """
  `shearOffAllLeashConnections` of the mob or boat `entry`: its own lead and
  those of what it leads. `{:ok, state}` or `:none`.
  """
  def shear(state, id, entry) do
    {changes, free} = connections(leash_mobs(state), id, entry)

    if changes != [] and leash_ready?(state, changes),
      do: {:ok, state |> cut(changes) |> free_knots(free)},
      else: :none
  end

  @doc """
  What the player of `request` leads around `target` (`{id, uuid, body,
  position}`) is tied to it: `{:ok, reply, state}` or `:pass`.
  """
  def tie(state, {_, _, _, at} = target, request) do
    with [_ | _] = moved <-
           Valimc.Entity.Leashes.tie(
             willing(state, leash_mobs(state)),
             request.player,
             target
           ),
         true <- leash_ready?(state, moved) do
      sound(state, at, "minecraft:item.lead.tied")

      {:ok, %{hand: :keep, swing: true, others: nil, noise: :entity_action},
       releash(state, moved)}
    else
      _ -> :pass
    end
  end

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  # A knot no mob is tied to any more goes (`notifyLeasheeRemoved`).
  def free_knots(state, []), do: state

  def free_knots(state, positions) do
    {own, other} = Enum.split_with(Enum.uniq(positions), &(block_section(&1) == state.key))

    held =
      for {_, body, _} <- leash_mobs(state),
          %{holder: {:knot, pos}} <- [Valimc.Entity.Leashes.leash(body)],
          into: MapSet.new(),
          do: pos

    state =
      own
      |> Enum.reject(&MapSet.member?(held, &1))
      |> Enum.flat_map(&List.wrap(knots(state)[&1]))
      |> Enum.reduce(state, &remove_entry(&2, &1))

    Enum.reduce(Enum.group_by(other, &block_section/1), state, fn {key, positions}, state ->
      sibling_effect(state, key, {:free_knots, positions})
    end)
  end

  # Restored leads make their knot in the section holding the fence.
  def make_knots(state, positions) do
    Enum.reduce(Enum.uniq(positions), state, fn pos, state ->
      cond do
        Map.has_key?(knots(state), pos) -> state
        block_section(pos) == state.key -> elem(new_knot(state, pos), 0)
        true -> sibling_effect(state, block_section(pos), {:make_knots, [pos]})
      end
    end)
  end

  def block_section({x, _, z}), do: Grid.region_key(Grid.chunk_key(x, z))

  defp new_knot(state, {x, y, z}) do
    {:ok, body} = Body.new(@knot)
    body = %{body | data: %{since: state.game_tick || 0}}
    record = Store.body_record(body, :crypto.strong_rand_bytes(16), {x * 1.0, y * 1.0, z * 1.0})

    case Store.create_record(state.entities.store, state.key, record) do
      {:ok, store, {_, id, _}} -> {put_entities(state, store), id}
      _ -> {state, nil}
    end
  end

  # A knot's sound (`playSound`: neutral, at the knot).
  def knot_sound(state, {x, y, z}, name) do
    sound(state, {x + 0.5, y + 0.375, z + 0.5}, name)
    state
  end

  def sound(state, at, name) do
    packet = Valimc.World.Sounds.packet(name, :neutral, at, :rand.uniform(1 <<< 62))
    Valimc.World.publish(route_key(state), {:sound, at, 16.0, packet})
  end

  # Mobs whose lead changed (`{id, body}`), each with its drops.
  def leash_ready?(state, changes) do
    Enum.all?(changes, fn change ->
      id = elem(change, 0)

      Enum.any?(group_stores(state), fn {key, store} ->
        Map.has_key?(store.entries, id) and (key == state.key or not state.siblings[key].busy)
      end)
    end)
  end

  def releash(state, changes) do
    Enum.reduce(changes, state, fn {id, body}, state ->
      {key, store} =
        Enum.find(group_stores(state), fn {_, store} -> Map.has_key?(store.entries, id) end)

      change =
        case body do
          %NativeBody{leash: leash} ->
            # Once, here: a sibling's store takes the row it left, which tells
            # that watchers see another holder.
            link = leash && {leash.holder, leash.id}
            ref = store.entries[id].native
            {:ok, {_, events, {position, row}}} = Native.mob_section_leash(ref, id, link)
            {:native, position, row, events}

          body ->
            {:body, body, []}
        end

      state = change_group_entry(state, key, store, id, change)

      # `setLeashedTo`: one that rides gets off.
      if match?(%NativeBody{leash: %{}}, body),
        do: Riding.led(state, key, id),
        else: state
    end)
  end

  @doc "Mobs that lose their lead (`Entity.Leashes.snip/3`): the leads drop where they stand."
  def cut(state, changes) do
    drops =
      for {mob, _, drops} <- changes,
          {stack, _, _} <- drops,
          {^mob, %{entity: m}} <- group_entries(state),
          do: {{m.x, m.y, m.z}, stack}

    state = releash(state, for({mob, body, _} <- changes, do: {mob, body}))

    Enum.reduce(
      Enum.group_by(drops, fn {at, _} -> block_section(at) end),
      state,
      fn {key, drops}, state ->
        if key == state.key,
          do: mob_drops(state, drops),
          else: sibling_effect(state, key, {:mob_drops, drops})
      end
    )
  end

  @doc """
  A dispenser's shears cut the leads of the first in `cell` that holds one
  or is held (`Entity.shearOffAllLeashConnections`): a mob, a fence's knot
  or a player. `{:ok, state}` or `:none`.
  """
  def shear_off(state, {cx, cy, cz} = cell) do
    box = {cx * 1.0, cy * 1.0, cz * 1.0, cx + 1.0, cy + 1.0, cz + 1.0}
    mobs = leash_mobs(state)

    if mobs != [] do
      entities =
        for {id, entry} <- Enum.sort_by(group_entries(state), &elem(&1, 0)),
            {{x0, y0, z0}, {x1, y1, z1}, _} <- [Valimc.Blocks.Redstone.entity_box(entry)],
            Box.intersects?(box, {x0, y0, z0, x1, y1, z1}),
            do: connections(mobs, id, entry)

      players =
        for %{uuid: uuid, box: player} <- state.player_bodies, Box.intersects?(box, player) do
          {x0, y0, z0, x1, y1, z1} = player
          center = {(x0 + x1) / 2, (y0 + y1) / 2, (z0 + z1) / 2}
          {dropped(Valimc.Entity.Leashes.leashed_to(mobs, {:player, uuid}, center)), []}
        end

      case Enum.find(entities ++ players, fn {changes, _} -> changes != [] end) do
        nil ->
          :none

        {changes, free} ->
          if leash_ready?(state, changes) do
            Valimc.World.Sounds.play(cell, "minecraft:item.shears.snip", :neutral)
            {:ok, state |> cut(changes) |> free_knots(free)}
          else
            :none
          end
      end
    else
      :none
    end
  end

  @doc """
  A player at `position` lets go of the mobs it leads around `center`
  (VMC-043j3, `Entity.dropAllLeashConnections`: a firework rocket used in
  flight).
  """
  def let_go(state, player, position, center) do
    changes =
      dropped(Valimc.Entity.Leashes.leashed_to(leash_mobs(state), {:player, player}, center))

    if changes != [] and leash_ready?(state, changes) do
      {x, y, z} = position
      GameEvents.emit_at(:shear, {floor(x), floor(y), floor(z)})

      for %{uuid: ^player, id: id} <- state.player_bodies do
        seed = :rand.uniform(1 <<< 62)
        packet = Valimc.World.Sounds.packet_from("minecraft:item.lead.break", :neutral, id, seed)
        Valimc.World.publish(route_key(state), {:sound, position, 16.0, packet})
      end

      cut(state, changes)
    else
      state
    end
  end

  # What a mob is led by and the mobs tied to it, or those tied to a knot, and
  # the knots let go.
  defp connections(mobs, _id, %{body: %Body{type: @knot}, entity: e}) do
    pos = {floor(e.x), floor(e.y), floor(e.z)}
    center = {e.x, e.y + 0.25, e.z}
    {dropped(Valimc.Entity.Leashes.leashed_to(mobs, {:knot, pos}, center)), [pos]}
  end

  defp connections(mobs, id, %{body: body, entity: e} = entry)
       when entry.kind == :mob or is_map_key(body.data, :paddles) do
    leash = Valimc.Entity.Leashes.leash(body)
    own = if match?(%{restored: false}, leash), do: [{id, body, nil}], else: []
    free = for {_, _, _} <- own, %{holder: {:knot, pos}} <- [leash], do: pos
    {dropped(own ++ Valimc.Entity.Leashes.held(mobs, e.uuid, body, {e.x, e.y, e.z})), free}
  end

  defp connections(_mobs, _id, _entry), do: {[], []}

  defp dropped(mobs) do
    for {id, body, _} <- mobs do
      {body, drops, _} = Valimc.Entity.Leashes.drop(body)
      {id, body, drops}
    end
  end

  # A player's use of a fence (VMC-043c3, `LeadItem.bindPlayerMobs`): the
  # player's mobs around it that reach it move to its knot, made where none
  # is; the knot's sound plays. `{:used, state}` or `:pass`.
  def fence_use(state, epoch, position, grant) do
    now = System.monotonic_time(:millisecond)

    with true <- epoch == state.epoch and valid_block_query?([position], :any),
         true <- in_region?(state, position),
         %{kind: :open, mode: mode, eye: eye, expires: expires, player: player} <- grant,
         true <- mode != :spectator and is_integer(expires) and now < expires,
         true <-
           Valimc.Living.Interaction.within_block?(
             Valimc.Menus.MenuAccess.reach(grant),
             eye,
             position
           ),
         # Sneaking with an item skips the fence's use; a lead binds anyway
         # (`LeadItem.useOn`).
         true <-
           not (grant[:secondary] == true and (grant[:main] == true or grant[:off] == true)) or
             grant[:main_item] == @lead_item,
         nil <- write_busy(state),
         true <- fence?(state, position),
         existing = knots(state)[position],
         [_ | _] = moved <-
           Valimc.Entity.Leashes.bind(
             willing(state, leash_mobs(state)),
             player,
             {position, existing}
           ),
         true <- leash_ready?(state, moved) do
      {state, id} = if existing, do: {state, existing}, else: new_knot(state, position)

      moved =
        for {mob, body} <- moved do
          case body do
            %NativeBody{} -> {mob, put_in(body.leash.id, id)}
            body -> {mob, put_in(body.data.leash.id, id)}
          end
        end

      {:swing, state |> releash(moved) |> knot_sound(position, "minecraft:item.lead.tied")}
    else
      _ -> :pass
    end
  end

  # `BlockAttachedEntity.tick`: support checks count executed turns. Inactive
  # gaps and global game-time jumps do not advance the 101-turn interval.
  def tick_knots(state) do
    if Store.has_type?(state.entities.store, @knot),
      do: tick_knot_checks(state),
      else: state
  end

  defp tick_knot_checks(state) do
    Enum.reduce(Store.in_chunks(state.entities.store, state.tickets.simulated, :object), state, fn
      {id, %{body: %Body{type: @knot}, entity: e} = entry}, state ->
        checks = div(Map.get(entry, :lived, 0), 101)

        if checks > Map.get(entry, :knot_checks, 0) do
          state = put_in(state.entities.store.entries[id], Map.put(entry, :knot_checks, checks))
          pos = {floor(e.x), floor(e.y), floor(e.z)}

          if fence?(state, pos),
            do: state,
            else: state |> remove_entry(id) |> knot_sound(pos, "minecraft:item.lead.untied")
        else
          state
        end

      _, state ->
        state
    end)
  end
end
