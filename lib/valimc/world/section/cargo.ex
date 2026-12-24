defmodule Valimc.World.Section.Cargo do
  @moduledoc """
  The chests of a section's vehicles (`ContainerEntity`, VMC-046a3): a body
  whose data holds `items` (occupied slots by index), `loot_table` and
  `loot_seed`. They move, save and hand off with their body.

  A player's menu (`Valimc.Player.Cargo`) reads and writes the slots through
  `handle/3` in one callback of the group that hosts both, so the player's
  frame and the vehicle's hold a click together. Hoppers and droppers of the
  group reach a vehicle whose box meets their cell where no block holds items
  (`near/2`, `at/2`, `put/3`; `Valimc.World.Hoppers`). Whatever first reads the
  slots fills them from the loot table (`unpackChestVehicleLootTable`).
  """
  import Valimc.World.Section
  alias Valimc.Blocks.Loot
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.{Body, NativeBody, Store, Vehicle}
  alias Valimc.World.{Blocks, Containers, Hoppers}
  alias Valimc.World.Section.Saddlebags

  @doc """
  A player's `action` on the chest of vehicle `uuid`: `{reply, state}`.

  - `{:open, %{spectator, luck, player}}`: its loot rolls, then as `:view`;
    `:sealed` for a spectator while its loot is not rolled.
  - `:view`: `{:ok, %{id, title, box, slots}}`.
  - `{:put, slots}`: `:ok`, or `:refused` for what no container may hold.

  A horse's gear and chest answer the same (`Section.Saddlebags`).
  `:gone` when no such chest is here, `:busy` while a plan holds the store.
  """
  def handle(state, uuid, action) do
    store = state.entities.store

    with nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid) do
      case store.entries[id] do
        %{body: %Body{data: %{items: _}}} = entry ->
          act(state, {state.key, id}, entry, action)

        %{native: ref, body: %NativeBody{}} = entry when ref != nil ->
          Saddlebags.act(state, id, entry, action)

        _ ->
          {:gone, state}
      end
    else
      {:retry, _} -> {:busy, state}
      _ -> {:gone, state}
    end
  end

  defp act(state, _ref, %{body: %{data: %{loot_table: table}}}, {:open, %{spectator: true}})
       when table != nil,
       do: {:sealed, state}

  defp act(state, {_, id} = ref, _entry, {:open, %{luck: luck}}) do
    state = unpack(state, ref, luck)
    {{:ok, view(id, state.entities.store.entries[id])}, state}
  end

  defp act(state, {_, id} = ref, _entry, :view) do
    state = unpack(state, ref, 0.0)
    {{:ok, view(id, state.entities.store.entries[id])}, state}
  end

  defp act(state, ref, _entry, {:put, slots}) do
    if Containers.valid_slots?(slots),
      do: {:ok, put(state, ref, slots)},
      else: {:refused, state}
  end

  defp view(id, %{body: body} = entry) do
    "minecraft:" <> name = body.type

    %{
      id: id,
      title: body.custom_name || Valimc.Text.translatable("entity.minecraft." <> name),
      box: box(entry),
      slots: slots(body)
    }
  end

  defp slots(%{type: type, data: %{items: items}}),
    do: List.to_tuple(for slot <- 0..(Vehicle.slots(type) - 1), do: items[slot])

  defp box(%{entity: %{x: x, y: y, z: z}, body: %{type: type}}) do
    %{width: width, height: height} = EntityTypes.fetch(type)
    half = width / 2
    {x - half, y * 1.0, z - half, x + half, y + height, z + half}
  end

  @doc """
  The group's chests whose vehicles meet any of `cells` (or boxes), their loot rolled:
  `{%{ref => %{box, entry}}, state}`, `entry` as `Blocks.ItemTransfer` moves
  stacks. Those of a section whose store a plan holds are left out.
  """
  def near(state, cells) do
    refs =
      for {ref, entry} <- all(state),
          box = box(entry),
          Enum.any?(cells, &Hoppers.meets?(box, &1)),
          do: ref

    state = Enum.reduce(refs, state, &unpack(&2, &1, 0.0))

    found =
      for {key, id} = ref <- refs, into: %{} do
        entry = store(state, key).entries[id]
        {ref, %{box: box(entry), entry: %{kind: :vehicle, ref: ref, slots: slots(entry.body)}}}
      end

    {found, state}
  end

  @doc "The chest a machine's front `cell` reaches: `{entry | nil, state}`."
  def at(state, cell) do
    {found, state} = near(state, [cell])
    {Hoppers.vehicle_at(found, cell), state}
  end

  @doc "Whether the group has a chest on a vehicle."
  def any?(state), do: all(state) != []

  defp all(state) do
    own = if planning?(state), do: [], else: [{state.key, state.entities.store}]

    stores =
      own ++
        for {key, peer} <- state.siblings,
            key != state.key and not peer.busy,
            do: {key, peer.entities}

    for {key, %{spatial: %{vehicles: vehicles}} = store} when map_size(vehicles) > 0 <- stores,
        {id, _} <- vehicles,
        %{body: %Body{data: %{items: _}}} = entry <- [store.entries[id]],
        do: {{key, id}, entry}
  end

  @doc "The chest `ref` holds `slots` now."
  def put(state, ref, slots) do
    items =
      for {stack, slot} when stack != nil <- Enum.with_index(Tuple.to_list(slots)),
          into: %{},
          do: {slot, stack}

    change(state, ref, &%{&1 | items: items})
  end

  @doc "The chest `ref`, `{section key, id}`, with its loot rolled (`unpackChestVehicleLootTable`)."
  def unpack(state, {key, id} = ref, luck) do
    %{entity: %{x: x, y: y, z: z}, body: %{type: type, data: data}} =
      store(state, key).entries[id]

    if data.loot_table == nil do
      state
    else
      biome = fn -> biome(state, {floor(x), floor(y), floor(z)}) end
      items = loot(Map.put(data, :slots, Vehicle.slots(type)), {x, y, z}, luck, biome)
      change(state, ref, &%{&1 | items: items, loot_table: nil, loot_seed: 0})
    end
  end

  @doc "What the loot table of `data` puts in its `slots`: the occupied ones by index."
  def loot(%{loot_table: table, loot_seed: seed, slots: size}, {x, y, z}, luck, biome) do
    # The table's origin is the vehicle's place, not a block's middle.
    at = {x - 0.5, y - 0.5, z - 0.5}

    with true <- Loot.known?(table),
         {:ok, slots, _} <-
           Loot.fill(table, seed, at, size: size, luck: luck, biome: biome.()) do
      for {stack, slot} when stack != nil <- Enum.with_index(Tuple.to_list(slots)),
          into: %{},
          do: {slot, stack}
    else
      _ -> %{}
    end
  end

  defp biome(state, {x, _, z} = cell) do
    if route_of(state, {x, 0, z}) == state.key do
      {zoom_seed, _} = Valimc.Worldgen.Generator.client_info()
      Blocks.biome(state.blocks, zoom_seed, cell)
    end
  end

  defp change(state, {key, id}, change) do
    store = store(state, key)
    body = store.entries[id].body
    change_group_entry(state, key, store, id, {:body, %{body | data: change.(body.data)}, []})
  end

  defp store(%{key: key} = state, key), do: state.entities.store
  defp store(state, key), do: state.siblings[key].entities
end
