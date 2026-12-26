defmodule Valimc.Storage.Anvil.Entity do
  @moduledoc """
  Vanilla entities (the `Entities` lists of `entities/` region files) as ValiMC
  holds them (VMC-021e2).

  A dropped item, an XP orb, a boat, a minecart, what hangs, an armour stand, a
  display, an interaction, a marker, an end crystal and every mob ValiMC runs
  (`Valimc.Entity.Body.runs?/1`) become records of the entity model
  (`Valimc.Entity.Store`), read through the one table of entity names
  (`Valimc.Entity.EntityTag`) and, for the state of the moment,
  `Valimc.Entity.MobState` (VMC-055b1). So a new family crosses once it runs
  and has its row; nothing here names one. A name neither of them holds is
  kept as the record's `preserved` text and written back.

  Riders are saved inside what they ride (`Passengers`). A tree of mobs on
  mobs, boats and minecarts comes apart into records that name their vehicle
  (VMC-055b2), and `tags/2` puts it together again.

  What cannot be held without losing some of it stays its compound, whole
  trees at a time: a type ValiMC does not run, a value it has no place for (an
  item with an owner, a data pack's variant, an unknown effect) and a mob that
  is dying.
  """
  alias Valimc.Data.{EntityTypes, Grid, NBT}

  alias Valimc.Entity.{
    Attached,
    Boat,
    Body,
    Cart,
    Display,
    EntityData,
    EntityTag,
    ItemMotionState,
    MobState,
    Projectile,
    Store,
    Tags,
    Vehicle
  }

  alias Valimc.Protocol.ItemData
  alias Valimc.Storage.Anvil.{BlockEntity, Raids}
  alias Valimc.Text.SavedData

  # What a vehicle's body is read from, beside its type's own fields.
  @vehicle ~w(Fire Items LootTable LootTableSeed)
  # What a record holds of every entity, and its riders, which are their own.
  @own ~w(id UUID Pos Passengers)
  # A raider's raid goes by another name here (`Valimc.Storage.Anvil.Raids`).
  @raid "RaidId"
  @picks_up "CanPickUpLoot"
  @taken [:allowed, :creative_only]

  # The objects read and written through it too (VMC-051c).
  # What is thrown, shot or falls (VMC-097h) too, but the few that last a
  # moment and need whom they are after: bullets, spit, and flying charges.
  @flying Projectile.types() -- ~w(minecraft:shulker_bullet minecraft:llama_spit)
  @falling ~w(minecraft:tnt minecraft:falling_block)
  @objects ["minecraft:end_crystal", "minecraft:ominous_item_spawner"] ++
             @flying ++ @falling ++ Attached.types() ++ Display.types()

  @doc """
  The records of an entity and its riders, the ones they ride first:
  `{:live, records}`, or `:preserve` for a compound to keep as it is.
  `{:error, message}` is one whose reading failed: to keep too, and to tell.
  """
  def convert(tag) do
    case tree(tag, nil) do
      {:ok, records} -> {:live, records}
      :preserve -> :preserve
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, reason -> {:error, inspect({kind, reason})}
  end

  # Only a mob rides, and only a mob, a boat, a minecart or a cushion takes it;
  # but for a boat in a minecart (VMC-046g).
  defp tree({:compound, %{"id" => {:string, _}} = fields} = tag, vehicle) do
    with {:ok, record} <- record(tag),
         {:ok, record} <- seated(record, vehicle),
         true <- Store.valid_record?(Grid.region_key(Grid.chunk_key(record.x, record.z)), record),
         {:ok, riders} <- riders(fields["Passengers"], record) do
      {:ok, [record | riders]}
    else
      _ -> :preserve
    end
  end

  defp tree(_tag, _vehicle), do: :preserve

  defp seated(record, nil), do: {:ok, record}

  # It is where its vehicle is, as vanilla saves it.
  defp seated(%{kind: :mob, mob: mob} = record, %{kind: kind, uuid: uuid} = vehicle) do
    if kind == :mob or (kind == :object and Vehicle.seats(vehicle.type) > 0),
      do: {:ok, %{record | x: vehicle.x, z: vehicle.z, mob: Map.put(mob, :vehicle, uuid)}},
      else: :error
  end

  defp seated(%{type: type} = record, %{type: cart, uuid: uuid} = vehicle) do
    if Boat.boat?(type) and Cart.cart?(cart),
      do: {:ok, Map.merge(record, %{x: vehicle.x, z: vehicle.z, mount: uuid})},
      else: :error
  end

  defp seated(_record, _vehicle), do: :error

  defp riders(nil, _vehicle), do: {:ok, []}
  defp riders({:list, {:end, []}}, _vehicle), do: {:ok, []}

  defp riders({:list, {:compound, list}}, vehicle) do
    Enum.reduce_while(list, {:ok, []}, fn rider, {:ok, records} ->
      case tree({:compound, rider}, vehicle) do
        {:ok, more} -> {:cont, {:ok, records ++ more}}
        :preserve -> {:halt, :preserve}
      end
    end)
  end

  defp riders(_other, _vehicle), do: :preserve

  defp record({:compound, %{"id" => {:string, "minecraft:item"}} = fields}), do: item(fields)

  defp record({:compound, %{"id" => {:string, "minecraft:experience_orb"}} = fields}),
    do: orb(fields)

  defp record({:compound, %{"id" => {:string, type}} = fields}) do
    cond do
      type in @objects -> object(type, fields)
      Vehicle.vehicle?(type) -> vehicle(type, fields)
      EntityTypes.living?(type) and Body.runs?(type) -> mob(type, fields)
      true -> :preserve
    end
  end

  # An orb starts from its saved velocity and ground flag (VMC-077i), and keeps
  # the saved motion for export.
  defp orb(fields) do
    with {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, {x, y, z}} <- doubles(fields["Pos"]),
         {:ok, motion} <- motion(fields["Motion"]),
         {:short, value} when value in 0..32_767 <- fields["Value"],
         count when count in 1..2_147_483_647 <- orb_count(fields["Count"]) do
      on_ground = flag(fields["OnGround"])
      saved = %{velocity: motion, on_ground: on_ground, no_gravity: flag(fields["NoGravity"])}

      {:ok,
       %{
         kind: :orb,
         uuid: uuid,
         x: x,
         y: y,
         z: z,
         value: value,
         count: count,
         # Vanilla discards an orb at age 6,000; one saved there goes on the next tick.
         age: min(age(fields["Age"]), 5999),
         saved: saved,
         motion: %ItemMotionState{
           velocity: motion,
           on_ground: on_ground,
           health: short(fields["Health"], 5),
           fire_ticks: short(fields["Fire"], 0)
         }
       }
       |> keep(left("minecraft:experience_orb", fields))}
    end
  end

  defp item(fields) do
    with nil <- fields["Owner"],
         {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, {x, y, z}} <- doubles(fields["Pos"]),
         {:ok, motion} <- motion(fields["Motion"]),
         {:ok, stack} when stack != nil <- ItemData.stack(fields["Item"]) do
      state = %ItemMotionState{
        velocity: motion,
        age: age(fields["Age"]),
        pickup_delay: delay(fields["PickupDelay"]),
        on_ground: flag(fields["OnGround"]),
        no_gravity: flag(fields["NoGravity"]),
        portal_cooldown: cooldown(fields["PortalCooldown"]),
        health: short(fields["Health"], 5),
        fire_ticks: short(fields["Fire"], 0),
        thrower: with({:ok, thrower} <- uuid(fields["Thrower"]), do: thrower, else: (_ -> nil))
      }

      record = %{kind: :item, uuid: uuid, x: x, y: y, z: z, stack: stack, motion: state}
      {:ok, keep(record, left("minecraft:item", fields))}
    end
  end

  defp keep(record, nil), do: record
  defp keep(record, snbt), do: Map.put(record, :preserved, snbt)

  # What `fields` say of an entity of `type` that no field of ValiMC holds, as
  # text: what its loading reads, and the names vanilla does not know.
  defp left(type, fields) do
    fields = Map.drop(fields, @own ++ [@raid | Map.keys(MobState.passing())])
    names = SavedData.entity(type).names

    unknown =
      Map.reject(fields, fn {name, _} -> name in names or name in EntityTag.keys(type) end)

    # A bed only a command puts such a mob in.
    unknown =
      if EntityTypes.living?(type),
        do:
          unknown |> Map.drop(MobState.names()) |> Map.merge(Map.take(fields, ["sleeping_pos"])),
        else: unknown

    type |> EntityData.extra(fields) |> Tags.fields() |> Map.merge(unknown) |> Tags.text()
  end

  # A projectile knows whom it is from by a uuid. Whether that is a player
  # shows in what it lets one do: a pearl is a player's, and so is an arrow or
  # a trident one may pick up.
  defp object(type, %{"Owner" => tag} = fields) when type in @flying do
    with {:ok, uuid} <- uuid(tag),
         {:ok, record} <- object(type, Map.delete(fields, "Owner")) do
      player = type == "minecraft:ender_pearl" or Map.get(record.data, :pickup) in @taken
      {:ok, put_in(record.data.owner, %{uuid: uuid, id: 0, player: player})}
    end
  end

  # An object with what its fields do not hold kept beside them, unless one of
  # its own fields holds what ValiMC cannot (a data pack's painting).
  defp object(type, fields) do
    with {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, position} <- doubles(fields["Pos"]),
         {:ok, motion} <- motion(fields["Motion"]),
         {patch, left} = EntityTag.read(type, Map.drop(fields, @own)),
         false <- Enum.any?(EntityTag.keys(type), &is_map_key(left, &1)),
         {:ok, body} <- fresh(type, patch) do
      patch = patch |> keep(left(type, left)) |> Map.put(:velocity, motion)
      {:ok, Store.body_record(EntityTag.apply(body, patch), uuid, position)}
    end
  end

  # What a projectile's item gives it (a tipped arrow's effects, a trident's
  # loyalty) is of its item.
  defp fresh("minecraft:trident", %{data: %{item: stack}}),
    do: {:ok, Projectile.trident(nil, stack)}

  defp fresh(type, patch) when type in @flying,
    do: {:ok, Projectile.new(type, nil, get_in(patch, [:data, :item]))}

  defp fresh(type, _patch), do: Body.new(type)

  # A mob none of whose save would be lost, and that is not dying.
  defp mob(type, fields) do
    keys = EntityTag.keys(type)

    with {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, position} <- doubles(fields["Pos"]),
         {:ok, motion} <- motion(fields["Motion"]),
         {patch, left} = EntityTag.read(type, Map.drop(fields, @own)),
         # A field whose value is none it takes would be lost.
         true <- Enum.all?(Map.take(left, keys), &unset?/1),
         true <- alive?(patch),
         {:ok, body} <- Body.new(type) do
      left = type |> left(Map.drop(left, keys)) |> told(type, fields)
      patch = patch |> keep(left) |> Map.put(:velocity, motion)
      body = body |> EntityTag.apply(patch) |> MobState.read(fields) |> raid(fields)
      {:ok, Store.body_record(body, uuid, position)}
    end
  end

  # One told not to pick up that does so here all the same: what it was told is
  # kept beside its fields, and goes over them in an export.
  defp told(text, type, %{@picks_up => {:byte, 0} = no}) do
    if EntityTag.taker?(type),
      do: text |> Tags.fields() |> Map.put(@picks_up, no) |> Tags.text(),
      else: text
  end

  defp told(text, _type, _fields), do: text

  # Without a health it has all of it.
  defp alive?(%{mob: %{health: health}}), do: health > 0
  defp alive?(_patch), do: true

  defp raid(%Body{data: %{raid: _} = data} = body, %{@raid => {:int, n}}),
    do: %{body | data: %{data | raid: Raids.uuid_of(n)}}

  defp raid(body, _fields), do: body

  defp vehicle(type, fields) do
    with {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, {x, y, z}} <- doubles(fields["Pos"]),
         {:ok, motion} <- motion(fields["Motion"]),
         {:ok, {yaw, pitch}} <- rotation(fields["Rotation"]),
         {:ok, name} <- BlockEntity.name(fields["CustomName"]),
         {:ok, held} <- held(type, fields),
         {:ok, own} <- own(type, fields) do
      {:ok, %{data: fresh}} = Body.new(type)
      data = %{fresh | fire_ticks: short(fields["Fire"], 0)}

      body = %Body{
        type: type,
        yaw: yaw,
        pitch: pitch,
        velocity: motion,
        on_ground: flag(fields["OnGround"]),
        no_gravity: flag(fields["NoGravity"]),
        portal_cooldown: cooldown(fields["PortalCooldown"]),
        custom_name: name,
        preserved: left(type, Map.drop(fields, @vehicle ++ EntityTag.vehicle_keys(type))),
        data: data |> Map.merge(held) |> Map.merge(own) |> Cart.loaded(data)
      }

      {:ok, Map.merge(Body.record(body), %{kind: :object, uuid: uuid, x: x, y: y, z: z})}
    end
  end

  defp unset?({_, {kind, 0}}) when kind in [:byte, :short], do: true
  defp unset?(_), do: false

  # What a minecart saves of its own, or a boat of its lead; a block ValiMC
  # does not know keeps a minecart a compound.
  defp own(type, fields) do
    if Cart.cart?(type) do
      {patch, left} = EntityTag.read(type, Map.take(fields, EntityTag.vehicle_keys(type)))

      if is_map_key(left, "DisplayState"),
        do: :error,
        else: {:ok, Map.merge(%{first: false}, patch[:data] || %{})}
    else
      {patch, _} = EntityTag.read(type, Map.take(fields, EntityTag.vehicle_keys(type)))
      {:ok, patch[:data] || %{}}
    end
  end

  # A chest form's contents (`readChestVehicleSaveData`): its loot table, or
  # its items.
  defp held(type, fields) do
    case {Vehicle.slots(type) > 0, fields["LootTable"]} do
      {false, _} ->
        {:ok, %{}}

      {true, {:string, table}} ->
        {:ok, %{loot_table: table, loot_seed: long(fields["LootTableSeed"])}}

      {true, nil} ->
        with {:ok, slots} <- BlockEntity.items(fields["Items"], Vehicle.slots(type)) do
          {:ok,
           %{
             items:
               for(
                 {stack, slot} when stack != nil <- Enum.with_index(Tuple.to_list(slots)),
                 into: %{},
                 do: {slot, stack}
               )
           }}
        end

      _ ->
        :error
    end
  end

  defp long({:long, value}), do: value
  defp long(_), do: 0

  defp rotation({:list, {:float, [<<yaw::float-32>>, <<pitch::float-32>>]}}),
    do: {:ok, {yaw, pitch}}

  defp rotation(nil), do: {:ok, {0.0, 0.0}}
  defp rotation(_), do: :error

  defp orb_count(nil), do: 1
  defp orb_count({:int, count}), do: count
  defp orb_count(_), do: 0

  @doc "The 16 UUID bytes of a vanilla `[I; a, b, c, d]`."
  def uuid({:int_array, <<_::128>> = uuid}), do: {:ok, uuid}
  def uuid(_), do: :error

  defp doubles({:list, {:double, [<<x::float-64>>, <<y::float-64>>, <<z::float-64>>]}}),
    do: {:ok, {x, y, z}}

  defp doubles(_), do: :error

  defp motion(nil), do: {:ok, {0.0, 0.0, 0.0}}

  defp motion(tag) do
    with {:ok, {x, y, z}} <- doubles(tag), do: {:ok, {clamp(x), clamp(y), clamp(z)}}
  end

  defp clamp(v) when abs(v) > 10.0, do: 0.0
  defp clamp(v), do: v

  # Vanilla discards an item once its age reaches 6,000 (-32,768 never ages).
  defp age({:short, age}), do: min(age, 6000)
  defp age(_), do: 0

  # A negative delay never counts down nor reaches 0: the item can never be picked
  # up, which ValiMC writes as the infinite delay.
  defp delay({:short, delay}) when delay < 0, do: 32_767
  defp delay({:short, delay}), do: delay
  defp delay(_), do: 0

  defp cooldown({:int, ticks}), do: ticks |> max(0) |> min(32_767)
  defp cooldown(_), do: 0

  defp short({:short, value}, _default), do: value
  defp short(_, default), do: default

  defp flag({:byte, value}), do: value != 0
  defp flag(_), do: false

  @doc """
  The compounds of `records` for entities files (export): `[{chunk, compound}]`,
  each with its riders in it, in the chunk of the one that rides nothing.
  `raids` is vanilla's number of each raid (`Raids.to_nbt/2`), nil for none.
  """
  def tags(records, raids \\ nil) do
    uuids = MapSet.new(records, & &1.uuid)
    {riders, roots} = Enum.split_with(records, &(vehicle_of(&1) in uuids))
    by_vehicle = Enum.group_by(riders, &vehicle_of/1)

    for record <- roots, tag = whole(record, by_vehicle, raids || %{}), tag != nil do
      {Grid.chunk_key(record.x, record.z), tag}
    end
  end

  defp vehicle_of(%{mob: %{vehicle: uuid}}), do: uuid
  defp vehicle_of(%{mount: uuid}), do: uuid
  defp vehicle_of(_record), do: nil

  defp whole(record, by_vehicle, raids) do
    with {:compound, fields} <- tag(record, raids) do
      riders =
        for rider <- by_vehicle[record.uuid] || [],
            tag = whole(rider, by_vehicle, raids),
            tag != nil,
            # `Entity.saveWithoutId`: a rider is saved over what it rides.
            do: over(tag, fields["Pos"])

      {:compound,
       if(riders == [], do: fields, else: Map.put(fields, "Passengers", NBT.list(riders)))}
    end
  end

  defp over({:compound, %{"Pos" => {:list, {:double, [_, y, _]}}} = fields}, below) do
    {:list, {:double, [x, _, z]}} = below
    {:compound, %{fields | "Pos" => {:list, {:double, [x, y, z]}}}}
  end

  # A record's own compound; nil for what vanilla would save and ValiMC's
  # export has no form for (a potion's cloud, a shulker's bullet).
  defp tag(%{kind: :orb} = orb, _raids), do: orb_tag(orb)
  defp tag(%{kind: :mob} = mob, raids), do: mob_tag(mob, raids)

  defp tag(%{kind: :object, type: type} = object, _raids) do
    cond do
      type in @flying -> shot_tag(object)
      type in @objects -> object_tag(object)
      Vehicle.vehicle?(type) -> vehicle_tag(object)
      true -> nil
    end
  end

  defp tag(item, _raids), do: item_tag(item)

  # With vanilla's fields.
  defp item_tag(%{uuid: uuid, x: x, y: y, z: z, stack: stack} = record) do
    motion = Map.get(record, :motion) || %ItemMotionState{}

    {:compound, fields} =
      base(
        "minecraft:item",
        uuid,
        {x, y, z},
        motion.velocity,
        motion.on_ground,
        motion.no_gravity
      )

    # Vanilla saves the portal cooldown only while it runs.
    cooldown =
      if motion.portal_cooldown > 0,
        do: %{"PortalCooldown" => {:int, motion.portal_cooldown}},
        else: %{}

    {:compound,
     fields
     |> Map.merge(%{
       "Age" => {:short, motion.age},
       "PickupDelay" => {:short, motion.pickup_delay},
       "Health" => {:short, motion.health},
       "Fire" => {:short, motion.fire_ticks},
       "Item" => ItemData.tag(stack)
     })
     |> Map.merge(cooldown)
     |> Map.merge(thrower(Map.get(motion, :thrower)))
     |> Map.merge(Tags.fields(record[:preserved]))}
  end

  defp thrower(nil), do: %{}
  defp thrower(<<_::128>> = uuid), do: %{"Thrower" => {:int_array, uuid}}

  defp orb_tag(%{uuid: uuid, value: value, count: count, age: age} = orb) do
    motion = Map.get(orb, :motion) || %ItemMotionState{}
    still = %{velocity: {0.0, 0.0, 0.0}, on_ground: false, no_gravity: false}
    saved = Map.get(orb, :saved, still)
    at = {orb.x, orb.y, orb.z}

    {:compound, fields} =
      base(
        "minecraft:experience_orb",
        uuid,
        at,
        saved.velocity,
        saved.on_ground,
        saved.no_gravity
      )

    {:compound,
     Map.merge(fields, %{
       "Age" => {:short, age},
       "Value" => {:short, value},
       "Count" => {:int, count},
       "Health" => {:short, motion.health},
       "Fire" => {:short, motion.fire_ticks}
     })
     |> Map.merge(Tags.fields(orb[:preserved]))}
  end

  defp vehicle_tag(%{uuid: uuid, type: type, data: data, rotation: {yaw, pitch, _}} = record) do
    {:compound, fields} =
      base(
        type,
        uuid,
        {record.x, record.y, record.z},
        record.velocity,
        record.on_ground,
        record.no_gravity
      )

    name = if name = Map.get(record, :custom_name), do: %{"CustomName" => name}, else: %{}

    held =
      case data do
        %{loot_table: table, loot_seed: seed} when table != nil ->
          %{"LootTable" => {:string, table}, "LootTableSeed" => {:long, seed}}

        %{items: items} ->
          slots = List.to_tuple(for slot <- 0..(Vehicle.slots(type) - 1), do: items[slot])
          %{"Items" => BlockEntity.slot_list(slots)}

        _ ->
          %{}
      end

    {:compound,
     fields
     |> Map.delete("Health")
     |> Map.merge(%{
       "Rotation" => {:list, {:float, [<<yaw::float-32>>, <<pitch::float-32>>]}},
       "Fire" => {:short, data.fire_ticks},
       "PortalCooldown" => {:int, Map.get(record, :portal_cooldown, 0)}
     })
     |> Map.merge(name)
     |> Map.merge(held)
     |> Map.merge(own_tags(record))
     |> Map.merge(Tags.fields(record[:preserved]))}
  end

  defp own_tags(%{type: type, data: data}) do
    Map.take(EntityTag.write(type, %{data: data}), EntityTag.vehicle_keys(type))
  end

  defp mob_tag(%{uuid: uuid} = record, raids) do
    {:ok, body} = Body.restore(record)

    {:compound, fields} =
      base(
        body.type,
        uuid,
        {record.x, record.y, record.z},
        body.velocity,
        body.on_ground,
        body.no_gravity
      )

    raid =
      with %{raid: raid} when raid != nil <- body.data, {:ok, n} <- Map.fetch(raids, raid) do
        %{@raid => {:int, n}}
      else
        _ -> %{}
      end

    kept = Tags.fields(body.preserved)

    {:compound,
     [
       %{"FallFlying" => {:byte, 0}, "current_impulse_context_reset_grace_time" => {:int, 0}},
       MobState.write(body),
       kept,
       EntityTag.write(body),
       Map.take(kept, [@picks_up]),
       raid
     ]
     |> Enum.reduce(fields, &Map.merge(&2, &1))}
  end

  defp object_tag(%{type: type, uuid: uuid} = record) do
    {:ok, body} = Body.restore(record)
    at = {record.x, record.y, record.z}
    {:compound, fields} = base(type, uuid, at, body.velocity, body.on_ground, body.no_gravity)

    {:compound,
     fields
     |> Map.delete("Health")
     |> Map.merge(Tags.fields(body.preserved))
     |> Map.merge(EntityTag.write(body))}
  end

  defp shot_tag(record) do
    {:compound, fields} = object_tag(record)
    # One that is in the world has told of its shot (`Projectile.tick`).
    {:compound, Map.put(fields, "HasBeenShot", {:byte, 1})}
  end

  # The fields every entity saves (`Entity.saveWithoutId`); NoGravity only when set.
  defp base(id, uuid, {x, y, z}, {vx, vy, vz}, on_ground, no_gravity) do
    fields = %{
      "id" => {:string, id},
      "UUID" => {:int_array, uuid},
      "Pos" => doubles_tag([x, y, z]),
      "Motion" => doubles_tag([vx, vy, vz]),
      "Rotation" => {:list, {:float, [<<0.0::float-32>>, <<0.0::float-32>>]}},
      "fall_distance" => {:double, <<0.0::float-64>>},
      "Fire" => {:short, 0},
      "Air" => {:short, 300},
      "OnGround" => {:byte, if(on_ground, do: 1, else: 0)},
      "Invulnerable" => {:byte, 0},
      "PortalCooldown" => {:int, 0},
      "Health" => {:short, 5}
    }

    {:compound, if(no_gravity, do: Map.put(fields, "NoGravity", {:byte, 1}), else: fields)}
  end

  defp doubles_tag(values), do: {:list, {:double, Enum.map(values, &<<&1 * 1.0::float-64>>)}}
end
