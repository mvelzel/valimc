defmodule Valimc.Entity.EntityData do
  @moduledoc """
  An entity as the compound vanilla saves (`Entity.saveWithoutId`) and what
  loading one does (`Entity.load`), for `/data`, `/tag` and `/summon`
  (VMC-053q1).

  A compound is vanilla's fresh one (`Valimc.Text.SavedData`) under what the
  entity's fields give (`EntityTag`) and what it holds beyond them, its
  `preserved` text. Loading compares with the compound as it is: a name with
  the value it had is left alone, so an entity loses nothing the compound
  does not say; a name gone or unreadable goes back to its default; a name no
  field holds is kept as text if vanilla knows it, else dropped. Pure, over
  the store of the group that owns the entity.
  """
  alias Valimc.Data.{BlockStateTag, Blocks, NBT}

  alias Valimc.Entity.{
    Attached,
    Boat,
    Body,
    Cart,
    Display,
    EntityTag,
    ItemMotionState,
    MobState,
    Store,
    Tags
  }

  alias Valimc.Native
  alias Valimc.Protocol.Registries
  alias Valimc.Text.SavedData

  # The state of the moment, which only the entity's own ticks give.
  @live ~w(id UUID Pos Passengers Brain Team HurtTime DeathTime FallFlying sleeping_pos
           invulnerable_time home_pos leash last_hurt_by_player last_hurt_by_mob
           last_hurt_by_player_memory_time ticks_since_last_hurt_by_mob
           current_impulse_context_reset_grace_time current_explosion_impact_pos)
  # What vanilla saves only when set.
  @flags ~w(CustomNameVisible Silent Glowing HasVisualFire)
  @bits %{byte: 8, short: 16, int: 32, long: 64}
  # The rotation of what never turned.
  @straight {:list, {:float, [<<0.0::float-32>>, <<0.0::float-32>>]}}
  @cleared %{
    "CustomName" => :custom_name,
    "equipment" => :equipment,
    "drop_chances" => :drop_chances,
    "home_radius" => :home
  }

  @doc "The fields of entity `id` of `store`, without its passengers."
  def read(%Store{} = store, id) do
    record = Store.record(Store.settled(store, store.entries[id]))
    of(record)
  end

  @doc "`read/2` of each of the entities `uuids` in `store`, by uuid, with its riders."
  def read_all(%Store{} = store, uuids) do
    for uuid <- uuids, id = store.uuids[uuid], into: %{}, do: {uuid, whole(store, id)}
  end

  # `saveWithoutId`: its riders as they are saved, players aside.
  defp whole(store, id) do
    fields = read(store, id)

    riders =
      for rider <- riders(store.entries[id]), is_map_key(store.entries, rider) do
        type = {:string, type(Store.record(store.entries[rider]))}
        {:compound, Map.put(whole(store, rider), "id", type)}
      end

    if riders == [], do: fields, else: Map.put(fields, "Passengers", NBT.list(riders))
  end

  defp riders(%{body: %{shown: {_, _, _, _, passengers, _}}}), do: passengers
  defp riders(%{body: %{passengers: passengers}}), do: for({_, id, _} <- passengers, do: id)
  defp riders(_entry), do: []

  @doc "The fields of the entity of `record`."
  def of(%{uuid: uuid, x: x, y: y, z: z} = record) do
    type = type(record)
    %{saved: saved, names: names} = SavedData.entity(type)

    modelled = modelled(type, record)

    # A container saves its loot table or its items.
    saved = if modelled["LootTable"], do: Map.delete(saved, "Items"), else: saved

    saved
    |> Map.merge(modelled)
    |> Map.merge(Map.take(Tags.fields(record[:preserved]), MapSet.to_list(names)))
    |> Map.merge(%{
      "UUID" => {:int_array, uuid},
      "Pos" => NBT.list(Enum.map([x, y, z], &NBT.double(&1 * 1.0)))
    })
  end

  @doc "The entity type of a record."
  def type(%{type: type}), do: type
  def type(%{kind: :orb}), do: "minecraft:experience_orb"
  def type(_item), do: "minecraft:item"

  defp modelled(type, %{type: type} = record) do
    {:ok, body} = Body.restore(record)

    if body.mob,
      do: Map.merge(MobState.write(body), EntityTag.write(body)),
      else: EntityTag.write(body)
  end

  defp modelled(type, record) do
    motion = Map.get(record, :motion) || %ItemMotionState{}
    own = Map.take(record, [:stack, :value, :count, :age])
    fields = motion |> Map.from_struct() |> Map.merge(own)

    fields
    |> Map.take([:velocity, :on_ground, :no_gravity, :portal_cooldown])
    |> Map.merge(%{data: fields, custom_name: nil, rotation: {0.0, 0.0}})
    |> then(&EntityTag.write(type, &1))
  end

  @doc """
  What `/summon` makes of `type` with the data `fields` at `position`
  (`EntityType.loadEntityRecursive`): `{:ok, [{record, team}]}`, the entity's
  own first, then its `Passengers`', each naming what it rides, with the team
  tag its data gives or nil; `uuid` is its when the data gives none. `{:error, {:unmodelled_type, type}}` for one ValiMC does not
  model; a dropped item that holds nothing is made and gone, with no record.
  """
  def made(type, fields, position, uuid) do
    with {:ok, made} <- made(type, fields, position, uuid, nil),
         do: {:ok, Enum.reverse(made)}
  end

  defp made(type, fields, {x, y, z} = at, uuid, vehicle) do
    uuid = uuid(fields) || uuid
    base = %{uuid: uuid, x: x, y: y, z: z}

    with {:ok, record} <- load_fresh(type, base, at, fields) do
      record = if record, do: seated(record, vehicle)
      made = if record, do: [{record, fields["Team"]}], else: []

      fields["Passengers"]
      |> riders_of()
      |> Enum.reduce_while({:ok, made}, fn {rider, fields}, {:ok, made} ->
        case made(rider, fields, at, :crypto.strong_rand_bytes(16), record) do
          {:ok, more} -> {:cont, {:ok, more ++ made}}
          error -> {:halt, error}
        end
      end)
    end
  end

  # Only a mob rides, and only a mob, a boat or a minecart takes it; but for a
  # boat in a minecart (VMC-046g).
  defp seated(%{mob: mob} = record, vehicle) when vehicle != nil do
    if Map.has_key?(vehicle, :mob) or Valimc.Entity.Vehicle.seats(vehicle[:type]) > 0,
      do: %{record | mob: Map.put(mob, :vehicle, vehicle.uuid)},
      else: record
  end

  defp seated(%{type: type} = record, %{type: vehicle, uuid: uuid}) do
    if Boat.boat?(type) and Cart.cart?(vehicle),
      do: Map.put(record, :mount, uuid),
      else: record
  end

  defp seated(record, _vehicle), do: record

  defp riders_of({:list, _} = list) do
    for {:compound, %{"id" => {:string, id}} = fields} <- NBT.items(list),
        type = if(String.contains?(id, ":"), do: id, else: "minecraft:" <> id),
        Valimc.Data.EntityTypes.fetch(type) != nil,
        do: {type, fields}
  end

  defp riders_of(_none), do: []

  defp uuid(%{"UUID" => {:int_array, <<uuid::binary-16>>}}), do: uuid
  defp uuid(_fields), do: nil

  defp load_fresh("minecraft:item", base, _at, fields) do
    {patch, _} = patch("minecraft:item", nil, %{}, fields)
    motion = moved(%ItemMotionState{}, patch)

    case patch do
      %{data: %{stack: stack}} ->
        {:ok, Map.merge(base, %{kind: :item, stack: stack, motion: motion}) |> held(patch)}

      _ ->
        {:ok, nil}
    end
  end

  defp load_fresh("minecraft:experience_orb", base, _at, fields) do
    {patch, _} = patch("minecraft:experience_orb", nil, %{}, fields)
    motion = moved(%ItemMotionState{}, patch)
    data = Map.get(patch, :data, %{})
    worth = %{kind: :orb, value: data[:value] || 0, count: data[:count] || 1, motion: motion}
    {:ok, base |> Map.merge(worth) |> Map.put(:age, motion.age) |> held(patch)}
  end

  defp load_fresh(type, base, at, fields) do
    with {:ok, body} <- Body.new(type) do
      record = Store.body_record(body, base.uuid, at)

      fields =
        if Valimc.Entity.Cart.cart?(type),
          do: fields |> Map.put_new("HasTicked", {:byte, 0}) |> potentials(type),
          else: anvil(fields, type)

      {patch, _} = patch(type, nil, of(record), fields)
      {:ok, Store.body_record(EntityTag.apply(body, patch), base.uuid, at)}
    else
      {:error, :unmodelled_type} -> {:error, {:unmodelled_type, type}}
    end
  end

  # An anvil hurts what it lands on unless its data says otherwise.
  defp anvil(%{"BlockState" => tag} = fields, "minecraft:falling_block") do
    with {:ok, state} <- BlockStateTag.read(tag),
         true <-
           Blocks.block_id(state) in Registries.members("minecraft:block", "minecraft:anvil"),
         do: Map.put_new(fields, "HurtEntities", {:byte, 1}),
         else: (_ -> fields)
  end

  defp anvil(fields, _type), do: fields

  # `BaseSpawner.load`: without potentials its next spawn is the only one.
  defp potentials(fields, "minecraft:spawner_minecart")
       when not is_map_key(fields, "SpawnPotentials") do
    next = fields["SpawnData"] || {:compound, %{"entity" => {:compound, %{}}}}
    only = {:compound, %{"data" => next, "weight" => {:int, 1}}}
    Map.put(fields, "SpawnPotentials", NBT.list([only]))
  end

  defp potentials(fields, _type), do: fields

  defp held(record, %{preserved: text}), do: Map.put(record, :preserved, text)
  defp held(record, _patch), do: record

  # The motion of an item or orb under a patch.
  defp moved(%ItemMotionState{} = motion, patch) do
    motion
    |> struct!(Map.take(patch, [:velocity, :on_ground, :no_gravity, :portal_cooldown]))
    |> struct!(
      Map.take(patch[:data] || %{}, [:age, :pickup_delay, :health, :fire_ticks, :thrower])
    )
  end

  @doc """
  The SNBT of what `fields`, an entity's saved compound, say beyond the fields
  ValiMC holds of `type`, or nil when they say nothing more.
  """
  def extra(type, fields) do
    saved = SavedData.entity(type).saved
    said = Map.reject(fields, fn {name, tag} -> saved[name] == tag end)
    said = if said["Rotation"] == @straight, do: Map.delete(said, "Rotation"), else: said
    {patch, _} = patch(type, nil, %{}, Map.drop(said, EntityTag.keys(type)))
    patch[:preserved]
  end

  @doc """
  What loading `fields` over an entity of `type` that holds `kept` (its
  `preserved` text) and reads back as `old` changes: `{patch, position}`, an
  `EntityTag` patch and the place it goes to, or nil where it stays.
  """
  def patch(type, kept, old, fields) do
    changed = for {name, tag} <- fields, old[name] != tag, into: %{}, do: {name, tag}
    gone = for {name, _} <- old, not is_map_key(fields, name), do: name
    names = SavedData.entity(type).names
    given = changed |> Map.drop(@live) |> Map.filter(fn {name, _} -> name in names end)
    known = MapSet.new(EntityTag.keys(type))

    {patch, left} = EntityTag.read(type, given)
    {unread, free} = Map.split_with(left, fn {name, _} -> name in known end)

    # A name gone, or whose value is none it takes, is as if never given.
    reset = (Enum.filter(gone, &(&1 not in @live)) ++ Map.keys(unread)) -- EntityTag.sticky(type)
    {defaults, _} = EntityTag.read(type, defaults(type, reset))

    held = Tags.fields(kept)

    free =
      Enum.reduce(free, Map.drop(held, reset ++ Map.keys(given)), fn {name, tag}, acc ->
        case normal(type, name, tag) do
          nil -> acc
          tag -> Map.put(acc, name, tag)
        end
      end)

    cleared =
      for(name <- reset ++ Map.keys(given), field = @cleared[name], do: field) ++
        EntityTag.absent(type, reset)

    patch =
      defaults
      |> EntityTag.merge(EntityTag.without(type, reset))
      |> EntityTag.merge(patch)
      |> home(changed, given)
      |> EntityTag.keep(free)

    cleared = if free == %{} and held != %{}, do: [:preserved | cleared], else: cleared
    patch = if cleared == [], do: patch, else: Map.put(patch, :clear, cleared)
    patch = if free == held, do: Map.delete(patch, :preserved), else: patch
    {patch, position(changed["Pos"], "Pos" in gone)}
  end

  # A mob's home is its radius, with the place it is given with.
  defp home(patch, changed, _given) when is_map_key(changed, "home_radius") do
    with {_, radius} when is_integer(radius) and radius >= 0 <- changed["home_radius"] do
      cell =
        case changed["home_pos"] do
          {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>} -> {x, y, z}
          _ -> {0, 0, 0}
        end

      Map.update(patch, :mob, %{home: {cell, radius}}, &Map.put(&1, :home, {cell, radius}))
    else
      _ -> patch
    end
  end

  defp home(patch, _changed, _given), do: patch

  # Vanilla's defaults for the names a compound leaves out.
  defp defaults(type, names) do
    saved = SavedData.entity(type).saved

    zero = %{
      "Rotation" => NBT.list([NBT.float(0.0), NBT.float(0.0)]),
      "NoGravity" => {:byte, 0},
      "NoAI" => {:byte, 0},
      "TicksFrozen" => {:int, 0},
      # What a minecart reads for none, though it starts with it.
      "HasTicked" => {:byte, 0},
      "explosion_power" => NBT.float(4.0),
      "explosion_speed_factor" => NBT.float(1.0),
      "active_effects" => NBT.list([]),
      # Its maximum, which the health it is given is held to.
      "Health" => {:float, <<1.0e30::float-32>>}
    }

    zero =
      if type in ["minecraft:item", "minecraft:experience_orb"],
        do: Map.delete(zero, "Health"),
        else: zero

    saved |> Map.merge(zero) |> Map.take(names)
  end

  # A kept value as vanilla would save it again: of its own kind, and none
  # where vanilla saves nothing.
  defp normal(_type, name, tag) when name in @flags,
    do: if(NBT.to_integer(tag, 8) not in [nil, 0], do: {:byte, 1})

  defp normal(_type, "Tags", {:list, _} = list) do
    tags = NBT.items(list)

    if tags != [] and length(tags) <= 1024 and Enum.all?(tags, &match?({:string, _}, &1)),
      do: NBT.list(Enum.uniq(tags))
  end

  defp normal(_type, "Tags", _tag), do: nil
  defp normal(_type, "data", {:compound, fields} = tag), do: if(fields != %{}, do: tag)
  defp normal(_type, "data", _tag), do: nil

  defp normal(type, name, tag) do
    case SavedData.entity(type).saved[name] do
      {kind, _} when is_map_key(@bits, kind) ->
        with n when n != nil <- NBT.to_integer(tag, @bits[kind]), do: {kind, n}

      {:float, _} ->
        with n when is_float(n) <- number(tag), do: NBT.float(n)

      {:double, _} ->
        with n when is_float(n) <- number(tag), do: NBT.double(n)

      _ ->
        tag
    end
  end

  # A finite number, or nil.
  defp number(tag), do: with(n when not is_float(n) <- NBT.to_double(tag), do: nil)

  # `Entity.load`: nowhere readable is the origin.
  defp position(nil, false), do: nil

  defp position(tag, _gone) do
    with {:list, _} = list <- tag,
         [x, y, z] <- Enum.map(NBT.items(list), &number/1),
         true <- Enum.all?([x, y, z], &is_float/1) do
      {x, y, z}
    else
      _ -> {0.0, 0.0, 0.0}
    end
  end

  @doc """
  Loads `fields`, a changed copy of what entity `id` of `store` read back as
  (`old`), over it (`EntityDataAccessor.setData`): `{:ok, store, position}`,
  `position` where it goes to or nil.
  """
  def load(%Store{} = store, id, old, fields) do
    entry = store.entries[id]
    type = type(entry_type(entry))
    {patch, position} = patch(type, preserved(entry), old, fields)

    if patch == %{} and position == nil,
      do: {:ok, store, nil},
      else: put(store, id, entry, patch, position)
  end

  defp put(store, id, %{kind: kind} = entry, patch, position) when kind in [:item, :orb] do
    store = Store.wake(store, id)
    %{motion: old} = entry = Map.merge(%{motion: %ItemMotionState{}}, store.entries[id] || entry)
    data = Map.get(patch, :data, %{})

    with {:ok, store} <-
           Store.change_entry(store, id, entry.revision, {:motion, moved(old, patch)}),
         {:ok, store} <- worth(store, id, kind, data) do
      {:ok, kept(store, id, patch), position}
    end
  end

  defp put(store, id, entry, patch, position) do
    if Store.native_entry?(entry) do
      with {:ok, {_, events, {at, row}}} <- Native.mob_section_patch(entry.native, id, patch),
           do: {:ok, Store.native_change(store, id, at, row, events), position}
    else
      body = EntityTag.apply(entry.body, patch)
      {body, position} = settled(body, entry.entity, position, patch)
      {:ok, Store.change_body(store, id, body), position}
    end
  end

  # What hangs is where its cell and facing put it (`HangingEntity`, VMC-051c1),
  # and a cushion notes its cell.
  # A display shows the change from this load on (VMC-051c3).
  defp settled(%{type: type} = body, %{x: x, y: y, z: z}, position, patch) do
    if Attached.attached?(type) do
      {body, at} = Body.settle(body, position || {x, y, z})
      {body, if(at != {x, y, z}, do: at)}
    else
      {Display.loaded(body, patch[:data] || %{}), position}
    end
  end

  defp worth(store, id, :item, %{stack: stack}) do
    with {:ok, store, _} <-
           Store.replace(store, store.epoch, id, store.entries[id].revision, stack),
         do: {:ok, store}
  end

  defp worth(store, id, :orb, data) do
    entry = Map.merge(store.entries[id], Map.take(data, [:value, :count, :age]))
    {:ok, Store.put_worth(store, id, entry.value, entry.count, entry.age)}
  end

  defp worth(store, _id, _kind, _data), do: {:ok, store}

  defp kept(store, id, %{preserved: text}), do: Store.put_preserved(store, id, text)

  defp kept(store, id, patch) do
    if :preserved in (patch[:clear] || []), do: Store.put_preserved(store, id, nil), else: store
  end

  @doc """
  `/tag` on entity `id`: `{:add, tag}` or `{:remove, tag}`. `{:ok, store}`,
  or `:unchanged`.
  """
  def tag(%Store{} = store, id, {action, tag}) do
    entry = store.entries[id]
    fields = Tags.fields(preserved(entry))
    tags = Tags.of(fields)

    case if(action == :add, do: Tags.add(tags, tag), else: Tags.remove(tags, tag)) do
      nil ->
        :unchanged

      tags ->
        text = Tags.text(Tags.put(fields, tags))
        patch = if text, do: %{preserved: text}, else: %{clear: [:preserved]}
        with {:ok, store, _} <- put_text(store, id, entry, patch), do: {:ok, store}
    end
  end

  defp put_text(store, id, %{kind: kind}, patch) when kind in [:item, :orb],
    do: {:ok, kept(store, id, patch), nil}

  defp put_text(store, id, entry, patch), do: put(store, id, entry, patch, nil)

  defp entry_type(%{body: %{type: type}}), do: %{type: type}
  defp entry_type(entry), do: entry

  defp preserved(%{body: %{preserved: text}}), do: text
  defp preserved(entry), do: entry[:preserved]
end
