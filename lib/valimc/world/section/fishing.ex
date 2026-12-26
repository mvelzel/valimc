defmodule Valimc.World.Section.Fishing do
  @moduledoc """
  Fishing hooks (VMC-034q, `Valimc.Entity.FishingHook`): each flies, holds
  something or bobs in the section it is in and passes to the next as other
  bodies do. A hook lives by its angler, a player of the group with a rod in a
  hand within 32 blocks; without one it is gone at its next tick, so nothing
  need tell it of a death, a dimension left or a connection lost. Reeling in
  (`reel/3`) pulls what it holds or lands the fish that bites.
  """
  import Valimc.World.Section
  alias Valimc.Entity.{Body, ExperienceOrbs, FishingHook, ItemMotionState, Projectile, Store}
  alias Valimc.Physics.Kernel
  alias Valimc.Player.Advancements.Events
  alias Valimc.Protocol.{Data, Particles}
  alias Valimc.World.{Attributes, Clock, Explosion, GameEvents, Lightning, View}
  alias Valimc.World.Section.{Hangings, Plans, Shots, Vehicles}

  # What a hook sticks to beside what any projectile hits (`isPickable`).
  @loose ~w(minecraft:tnt minecraft:falling_block)
  # `Entity.checkBelowWorld`.
  @below Valimc.Data.Grid.min_y() - 64
  # `Level.isRaining`.
  @raining 0.2

  @doc "One tick of the section's `hooks` (`[{id, entry}]`)."
  def tick(state, []), do: state

  def tick(state, hooks) do
    hooks = Enum.sort(hooks)
    flying = for {_, %{body: %{data: %{state: :flying}}}} = hook <- hooks, do: hook
    targets = if flying == [], do: [], else: targets(state, flying)
    view = View.new(state.dimension)
    rain = Attributes.moment(state.dimension).rain > @raining

    inputs =
      for {_, %{entity: e, body: body}} = hook <- hooks do
        at = {e.x * 1.0, e.y * 1.0, e.z * 1.0}
        {FishingHook.input(body, at), around(state, hook, view, rain)}
      end

    {:ok, results} =
      Kernel.hooks(
        view,
        inputs,
        for(t <- targets, do: {t.id, floats(t.position), floats(t.box)}),
        for(
          %{type: type, id: id} <- targets,
          Valimc.Data.EntityTypes.tag?(type, "deflects_projectiles"),
          do: id
        ),
        Clock.border_snapshot(),
        Attributes.fast_lava?(state.dimension)
      )

    by_id = Map.new(targets, &{&1.id, &1})

    {state, moves} =
      hooks
      |> Enum.zip(results)
      |> Enum.reduce({state, []}, fn {{id, entry}, result}, {state, moves} ->
        stepped(state, id, entry, result, by_id, moves)
      end)

    moved = Enum.map(moves, & &1.id)
    store = Store.mark_simulated(state.entities.store, moved, state.game_tick)
    Plans.route_bodies(put_in(state.entities.store, store), Enum.reverse(moves))
  end

  defp floats(tuple), do: tuple |> Tuple.to_list() |> Enum.map(&(&1 * 1.0)) |> List.to_tuple()

  # What a hook's tick reads beside the blocks and what it may hit.
  defp around(state, {_, %{entity: e, body: %{data: data}}}, view, rain) do
    angler = Enum.find(state.player_bodies, &(&1.uuid == data.owner.uuid))
    above = {floor(e.x), floor(e.y) + 1, floor(e.z)}
    bobbing = data.state == :bobbing

    %{
      owner: angler && {floats(angler.position), Map.get(angler, :fishing) == e.uuid},
      kin: if(data.left_owner, do: [data.owner.id], else: kin(state, data.owner.id)),
      held: data.hooked && held(state, data.hooked),
      rains: bobbing and rain and Lightning.rains?(view, above),
      sky: bobbing and Lightning.sees_sky?(view, above),
      shared: FishingHook.shared(e.uuid, state.game_tick)
    }
  end

  # The angler with its vehicle and who else rides that.
  defp kin(state, id) do
    Enum.find_value(group_entries(state), [id], fn
      {vehicle, %{body: %{} = body}} ->
        {passengers, _} = Body.riding(body)
        if id in passengers, do: [vehicle | passengers]

      _ ->
        nil
    end)
  end

  # Where what a hook holds is, and how tall, while it is here and lives.
  defp held(state, id) do
    found =
      case group_entry(state, id, true) do
        {_, _, %{kind: :item, entity: e}} ->
          {{e.x, e.y, e.z}, 0.25}

        {_, _, %{entity: e, body: body}} ->
          at = {e.x, e.y, e.z}
          if Body.alive?(body), do: {at, height(Body.box(body, at))}

        nil ->
          case Enum.find(Shots.projectile_targets(state, :shots), &(&1.id == id)) do
            nil ->
              nil

            %{dragon_part: _, box: {x0, y0, z0, x1, _, z1} = box} ->
              {{(x0 + x1) / 2, y0, (z0 + z1) / 2}, height(box)}

            %{position: at, box: box} ->
              {at, height(box)}
          end
      end

    with {at, height} <- found, do: {floats(at), height * 1.0}
  end

  defp height({_, y0, _, _, y1, _}), do: y1 - y0

  # What the `flying` hooks may stick to (`FishingHook.canHitEntity`): what
  # any projectile hits, items, and what else can be picked.
  defp targets(state, flying) do
    chunks =
      for {_, %{entity: %{x: x, z: z}}} <- flying,
          dx <- -1..1,
          dz <- -1..1,
          uniq: true,
          do: {Integer.floor_div(floor(x), 16) + dx, Integer.floor_div(floor(z), 16) + dz}

    loose =
      for {_, store} <- stores_of(state, chunks),
          kind <- [:item, :object],
          {id, %{entity: e} = entry} <- Store.in_chunks(store, chunks, kind),
          kind == :item or entry.body.type in @loose,
          do: %{
            id: id,
            ref: {:mob, id},
            type: if(kind == :item, do: "minecraft:item", else: entry.body.type),
            position: {e.x, e.y, e.z},
            box: Explosion.box(entry)
          }

    Shots.projectile_targets(state, :shots) ++ Hangings.targets(state, flying) ++ loose
  end

  defp stepped(state, id, entry, {:ok, hook, outcome}, targets, moves) do
    {gone, hit, turned, cues, fell, lava, bubbles} = outcome
    {_, y, _} = at = hook.position
    body = FishingHook.advance(entry.body, hook, lava)
    first = entry.body.data.age == 0

    if first,
      do: GameEvents.emit(:projectile_shoot, position(entry), fn -> angler(body) end)

    state = met(state, entry, hit, turned, targets, at)
    state = Enum.reduce(cues, state, &cue(&2, entry, FishingHook.cue(&1), at))
    state = landed(state, entry, fell, at)

    state =
      for top <- bubbles, {name, at, spread, speed} <- Particles.bubbles(top), reduce: state do
        state -> cue(state, entry, {:particles, name, at, 1, spread, speed}, at)
      end

    # Another group's players are none of its angler's.
    if gone or y < @below or not here?(state, at) do
      {remove(state, id), moves}
    else
      body = %{body | data: %{body.data | world_tick: state.game_tick}}
      {state, [%{id: id, revision: entry.revision, position: at, body: body} | moves]}
    end
  end

  # Its chunks are not all here, or it reaches too far: it waits.
  defp stepped(state, _id, _entry, _result, _targets, moves), do: {state, moves}

  defp position(%{entity: e}), do: {e.x, e.y, e.z}

  defp here?(state, at) do
    key = route_of(state, at)
    key == state.key or is_map_key(state.siblings, key)
  end

  defp met(state, _entry, nil, _turned, _targets, _at), do: state

  # A breeze's sound; the border turns it back without one.
  defp met(state, entry, {:entity, id, _}, true, targets, _at) do
    targets[id]
    |> Map.put(:id, id)
    |> Valimc.World.Projectiles.deflected_sound()
    |> Enum.reduce(state, &Shots.projectile_effect(&2, entry, &1))
  end

  defp met(state, _entry, _hit, true, _targets, _at), do: state

  # A fireball it meets flies off along its angler's look (`onRedirectProjectile`),
  # with the hook on it.
  defp met(state, entry, {:entity, id, _}, false, targets, _at) do
    state =
      if Projectile.redirectable?(targets[id].type),
        do: Shots.redirect(state, targets[id], entry.body.data.owner),
        else: state

    GameEvents.emit(:projectile_land, targets[id].position, fn -> GameEvents.source(entry) end)
    state
  end

  defp met(state, entry, {:block, at, face, cell, _inside, _border}, false, _targets, _),
    do: Shots.projectile_effect(state, entry, {:block_hit, cell, face, at})

  defp cue(state, entry, {:sound, name, source, volume, pitch}, at) do
    if name == FishingHook.splash(),
      do: GameEvents.emit(:splash, at, fn -> GameEvents.source(entry) end)

    Shots.projectile_effect(state, entry, {:sound, name, source, at, volume, pitch})
  end

  defp cue(state, _entry, {:particles, name, at, count, spread, speed}, _at) do
    packet = Particles.spread(name, at, spread, speed, count)
    Valimc.World.publish(route_key(state), {:sound, at, 32.0, packet})
    state
  end

  defp landed(state, _entry, nil, _at), do: state

  defp landed(state, entry, {block, _distance} = fell, at) do
    GameEvents.emit(:hit_ground, at, fn -> GameEvents.source(entry) end, block)
    Enum.reduce(FishingHook.landing(fell), state, &cue(&2, entry, &1, at))
  end

  defp angler(%{data: %{owner: %{uuid: uuid, id: id}}}),
    do: %{
      uuid: uuid,
      kind: "minecraft:player",
      id: id,
      player: uuid,
      spectator: false,
      careful: false,
      dampens: false
    }

  defp remove(state, id) do
    case group_entry(state, id, true) do
      {key, store, _} -> change_group_entry(state, key, store, id, :remove)
      nil -> state
    end
  end

  @doc """
  `FishingHook.retrieve` of the hook `uuid` by its angler, `%{uuid,
  position, luck}`: `{result, state}`, `result` `{:ok, %{wear, items,
  hooked, caught, entity}}` (what the rod wears by; what was `caught`, or the item it
  held; whether it held anything), or `:missing` when there is no such hook
  any more.
  """
  def reel(state, uuid, %{position: owner} = angler) do
    with id when id != nil <- group_id(state, uuid),
         {_, _, %{entity: e, body: body} = entry} <- group_entry(state, id, true) do
      at = {e.x, e.y, e.z}
      {result, state} = retrieve(state, entry, body, floats(owner), at, angler.luck)
      {{:ok, result}, remove(state, id)}
    else
      _ -> {:missing, state}
    end
  end

  defp retrieve(state, entry, %{data: data} = body, owner, at, luck) do
    held = data.hooked && holding(state, data.hooked)

    cond do
      far?(owner, at) ->
        {%{wear: 0, items: [], hooked: false, caught: false, entity: nil}, state}

      held != nil ->
        state = Shots.projectile_effect(state, entry, {:event, 31, at})
        items = with {:item, stack} <- held, do: [stack], else: (_ -> [])
        kind = if items == [], do: :entity, else: :item
        entity = hooked(state, data.hooked)
        state = pull(state, data.hooked, FishingHook.pull(owner, at))
        wear = FishingHook.wear(body, kind)
        {%{wear: wear, items: items, hooked: true, caught: false, entity: entity}, state}

      data.nibble > 0 ->
        {items, state} = land(state, body, owner, at, luck)
        wear = FishingHook.wear(body, nil)
        hook = Events.mob(entry, state.dimension)
        {%{wear: wear, items: items, hooked: false, caught: true, entity: hook}, state}

      true ->
        {%{
           wear: FishingHook.wear(body, nil),
           items: [],
           hooked: false,
           caught: false,
           entity: nil
         }, state}
    end
  end

  defp far?({ox, oy, oz}, {x, y, z}) do
    {dx, dy, dz} = {ox - x, oy - y, oz - z}
    dx * dx + dy * dy + dz * dz > 1024.0
  end

  defp holding(state, id) do
    case group_entry(state, id, true) do
      {_, _, %{kind: :item, stack: stack}} -> {:item, stack}
      _ -> :entity
    end
  end

  # What the hook holds, for the advancements.
  defp hooked(state, id) do
    case group_entry(state, id, true) do
      {_, _, %{kind: :item, entity: e}} ->
        %{type: "minecraft:item", position: {e.x, e.y, e.z}, dimension: state.dimension}

      {_, _, entry} ->
        Events.mob(entry, state.dimension)

      _ ->
        nil
    end
  end

  # `pullEntity`. A player and what one steers move on their own client,
  # which the event tells.
  defp pull(state, id, impulse) do
    case group_entry(state, id) do
      {_, _, %{kind: :item}} ->
        Vehicles.push(state, id, impulse)

      {_, _, %{body: body}} ->
        {passengers, _} = Body.riding(body)

        if Enum.any?(state.player_bodies, &(&1.id == List.first(passengers))),
          do: state,
          else: Vehicles.push(state, id, impulse)

      _ ->
        state
    end
  end

  # The fish that bites flies to its angler, an orb with each.
  defp land(state, %{data: data}, owner, {x, y, z} = at, luck) do
    biome =
      case View.biome(View.new(state.dimension), {floor(x), floor(y), floor(z)}) do
        {:ok, biome} -> Data.registry_name("minecraft:worldgen/biome", biome)
        _ -> nil
      end

    {:ok, stacks} =
      FishingHook.catch_items(at, data.open_water, data.luck + luck, biome: biome)

    velocity = FishingHook.thrown(owner, at)
    {ox, oy, oz} = owner

    {state, _} =
      Enum.reduce(stacks, {state, data.random}, fn stack, {state, random} ->
        {value, random} = FishingHook.orb(random)

        item = %{
          uuid: :crypto.strong_rand_bytes(16),
          x: x,
          y: y,
          z: z,
          stack: stack,
          motion: %ItemMotionState{velocity: velocity}
        }

        orb = ExperienceOrbs.single({ox, oy + 0.5, oz + 0.5}, value)
        {state |> create_group_body(item) |> create_group_body(orb), random}
      end)

    {stacks, state}
  end
end
