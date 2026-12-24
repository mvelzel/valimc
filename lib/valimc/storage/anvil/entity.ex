defmodule Valimc.Storage.Anvil.Entity do
  @moduledoc """
  Vanilla entities (the `Store` lists of `entities/` region files) as ValiMC
  holds them (VMC-021e2).

  A dropped item ValiMC can represent becomes an item record of the entity model
  (`Valimc.Entity.Store`), read as vanilla's `Entity.load` and
  `ItemEntity.readAdditionalSaveData` read it: a motion component beyond ±10 is
  zero, `Age`, `PickupDelay`, `Health` and `Fire` are shorts. An XP orb becomes
  an orb entity record (VMC-077h) with its UUID, value, count, age, health and
  burning. A boat, raft, chest form or minecart nothing rides or leashes becomes
  its body (VMC-046a1, VMC-046b2), and so do the mobs of `@mobs` (VMC-043g),
  what hangs, an armour stand, a display, an interaction and a marker (VMC-051c).
  What any of them says that ValiMC holds no field for, its scoreboard tags
  among it, it keeps (VMC-053q1). Every other entity (mobs, items with an
  owner, riders or components ValiMC cannot hold) is preserved as its compound
  for export.
  """
  alias Valimc.Entity.{
    Body,
    Cart,
    Display,
    EntityData,
    EntityTag,
    Hanging,
    ItemMotionState,
    Store,
    Tags,
    Vehicle
  }

  alias Valimc.Protocol.ItemData
  alias Valimc.Storage.Anvil.BlockEntity

  # What ties an entity to another, which only whole mobs take over.
  @ties ~w(Passengers leash)
  # What a vehicle's body is read from, beside its type's own fields.
  @vehicle ~w(Fire Items LootTable LootTableSeed)

  # The mobs read and written through `Valimc.Entity.EntityTag`; the rest stay
  # compounds, and ValiMC's own of them are not exported.
  @mobs ~w(minecraft:cat minecraft:fox minecraft:ocelot minecraft:panda minecraft:parrot
           minecraft:polar_bear minecraft:sulfur_cube minecraft:wolf minecraft:armor_stand
           minecraft:horse minecraft:donkey minecraft:mule
           minecraft:skeleton_horse minecraft:zombie_horse minecraft:llama
           minecraft:trader_llama minecraft:camel minecraft:camel_husk
           minecraft:nautilus minecraft:zombie_nautilus minecraft:happy_ghast)
  # What a mob's save says that ends with the fight or the fall it was in.
  @passing ~w(id UUID Pos OnGround fall_distance HurtTime DeathTime invulnerable_time Brain
              current_impulse_context_reset_grace_time current_explosion_impact_pos
              last_hurt_by_player last_hurt_by_player_memory_time last_hurt_by_mob
              ticks_since_last_hurt_by_mob home_pos home_radius)

  # The same of one that is in none, which every living thing saves.
  @resting %{
    "Brain" => {:compound, %{"memories" => {:compound, %{}}}},
    "HurtTime" => {:short, 0},
    "DeathTime" => {:short, 0},
    "FallFlying" => {:byte, 0},
    "current_impulse_context_reset_grace_time" => {:int, 0}
  }

  # The objects read and written through it too (VMC-051c).
  @objects Hanging.types() ++ Display.types()

  @doc """
  `{:item, record}` for an importable dropped item, `{:orb, orb}` for an XP orb,
  `{:body, record}` for a boat, a minecart, one of `@mobs` or `@objects`, `:preserve` otherwise.
  """
  def convert({:compound, %{"id" => {:string, "minecraft:experience_orb"}} = fields}) do
    with nil <- fields["Passengers"],
         {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, position} <- doubles(fields["Pos"]),
         true <- Store.valid_position?(position),
         {:ok, motion} <- motion(fields["Motion"]),
         {:short, value} when value in 1..32_767 <- fields["Value"],
         count when count in 1..2_147_483_647 <- orb_count(fields["Count"]) do
      {:orb,
       %{
         uuid: uuid,
         position: position,
         velocity: motion,
         # Vanilla discards an orb at age 6,000; one saved there goes on the next tick.
         age: min(age(fields["Age"]), 5999),
         value: value,
         count: count,
         on_ground: flag(fields["OnGround"]),
         no_gravity: flag(fields["NoGravity"]),
         health: short(fields["Health"], 5),
         fire_ticks: short(fields["Fire"], 0),
         preserved: EntityData.extra("minecraft:experience_orb", fields)
       }}
    else
      _ -> :preserve
    end
  end

  def convert({:compound, %{"id" => {:string, type}} = fields}) when type in @mobs,
    do: mob(type, fields)

  def convert({:compound, %{"id" => {:string, type}} = fields}) when type in @objects,
    do: object(type, fields)

  def convert({:compound, %{"id" => {:string, type}} = fields}) when type != "minecraft:item",
    do: if(Vehicle.vehicle?(type), do: vehicle(type, fields), else: :preserve)

  def convert({:compound, fields}) do
    with {:string, "minecraft:item"} <- fields["id"],
         nil <- fields["Owner"],
         nil <- fields["Passengers"],
         {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, {x, y, z} = position} <- doubles(fields["Pos"]),
         true <- Store.valid_position?(position),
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

      record = %{uuid: uuid, x: x, y: y, z: z, stack: stack, motion: state}
      {:item, keep(record, EntityData.extra("minecraft:item", fields))}
    else
      _ -> :preserve
    end
  end

  def convert(_), do: :preserve

  defp keep(record, nil), do: record
  defp keep(record, snbt), do: Map.put(record, :preserved, snbt)

  # An object with what its fields do not hold kept beside them, unless one of
  # its own fields holds what ValiMC cannot (a data pack's painting).
  defp object(type, fields) do
    with nil <- fields["Passengers"],
         {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, position} <- doubles(fields["Pos"]),
         true <- Store.valid_position?(position),
         {:ok, motion} <- motion(fields["Motion"]),
         {patch, left} = EntityTag.read(type, Map.drop(fields, @passing)),
         false <- Enum.any?(EntityTag.keys(type), &is_map_key(left, &1)),
         {:ok, body} <- Body.new(type) do
      patch = patch |> keep(EntityData.extra(type, left)) |> Map.put(:velocity, motion)
      {:body, Store.body_record(EntityTag.apply(body, patch), uuid, position)}
    else
      _ -> :preserve
    end
  end

  # A mob none of whose save would be lost, and that is not dying.
  defp mob(type, fields) do
    with {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, {_, _, _} = position} <- doubles(fields["Pos"]),
         true <- Store.valid_position?(position),
         {:ok, motion} <- motion(fields["Motion"]),
         {:ok, leash} <- leash(fields["leash"]),
         {patch, left} = EntityTag.read(type, Map.drop(fields, ["leash" | @passing])),
         true <- not Map.has_key?(fields, "Passengers"),
         # A field whose value is none it takes would be lost.
         true <- Enum.all?(Map.take(left, EntityTag.keys(type)), &unset?/1),
         patch = keep(patch, EntityData.extra(type, Map.drop(left, @passing))),
         %{mob: %{health: health} = mob} when health > 0 <- patch,
         {:ok, body} <- Body.new(type) do
      patch = %{patch | mob: Map.merge(mob, home(fields))}
      body = EntityTag.apply(body, Map.put(patch, :velocity, motion))
      body = %{body | on_ground: flag(fields["OnGround"]), mob: %{body.mob | leash: leash}}
      {:body, Store.body_record(body, uuid, position)}
    else
      _ -> :preserve
    end
  end

  # `Mob`'s home (`home_radius` -1 or none: it has none).
  defp home(%{
         "home_radius" => {:int, radius},
         "home_pos" => {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}
       })
       when radius >= 0,
       do: %{home: {{x, y, z}, radius}}

  defp home(_fields), do: %{}

  # `Leashable.LeashData`: its holder's uuid, or its fence knot's cell.
  defp leash(nil), do: {:ok, nil}

  defp leash({:compound, %{"UUID" => {:int_array, <<uuid::binary-16>>}}}),
    do: {:ok, %{holder: {:player, uuid}}}

  defp leash({:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}),
    do: {:ok, %{holder: {:knot, {x, y, z}}}}

  defp leash(_tag), do: :error

  defp leash_tag({kind, uuid}) when kind in [:player, :mob],
    do: {:compound, %{"UUID" => {:int_array, uuid}}}

  defp leash_tag({:knot, cell}), do: cell_tag(cell)

  defp cell_tag({x, y, z}), do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}

  # A vehicle something rides or leads stays a compound.
  defp vehicle(type, fields) do
    with true <- Map.take(fields, @ties) == %{},
         {:ok, uuid} <- uuid(fields["UUID"]),
         {:ok, {x, y, z} = position} <- doubles(fields["Pos"]),
         true <- Store.valid_position?(position),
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
        preserved:
          EntityData.extra(type, Map.drop(fields, @vehicle ++ EntityTag.cart_keys(type))),
        data: data |> Map.merge(held) |> Map.merge(own) |> Cart.loaded(data)
      }

      {:body, Map.merge(Body.record(body), %{kind: :object, uuid: uuid, x: x, y: y, z: z})}
    else
      _ -> :preserve
    end
  end

  defp unset?({_, {kind, 0}}) when kind in [:byte, :short], do: true
  defp unset?(_), do: false

  # What a minecart saves of its own; a block ValiMC does not know keeps it a
  # compound.
  defp own(type, fields) do
    if Cart.cart?(type) do
      {patch, left} = EntityTag.read(type, Map.take(fields, EntityTag.cart_keys(type)))

      if is_map_key(left, "DisplayState"),
        do: :error,
        else: {:ok, Map.merge(%{first: false}, patch[:data] || %{})}
    else
      {:ok, %{}}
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

  @doc "An item record's compound for an entities file (export), with vanilla's fields."
  def item_tag(%{uuid: uuid, x: x, y: y, z: z, stack: stack} = record) do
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

  @doc "An XP orb's compound for an entities file (export)."
  def orb_tag(uuid, value, count, %{position: position, velocity: velocity, age: age} = body) do
    {:compound, fields} =
      base("minecraft:experience_orb", uuid, position, velocity, body.on_ground, body.no_gravity)

    {:compound,
     Map.merge(fields, %{
       "Age" => {:short, age},
       "Value" => {:short, value},
       "Count" => {:int, count},
       "Health" => {:short, Map.get(body, :health, 5)},
       "Fire" => {:short, Map.get(body, :fire_ticks, 0)}
     })
     |> Map.merge(Tags.fields(body[:preserved]))}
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
    Map.take(EntityTag.write(type, %{data: data}), EntityTag.cart_keys(type))
  end

  @doc "Whether `body_tag/1` writes a body of `type`."
  def written?(type), do: type in @mobs or type in @objects or Vehicle.vehicle?(type)

  @doc "A body record's compound for an entities file (export)."
  def body_tag(%{kind: :mob, uuid: uuid} = record) do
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

    home =
      case body.mob.home do
        {cell, radius} -> %{"home_radius" => {:int, radius}, "home_pos" => cell_tag(cell)}
        nil -> %{}
      end

    leash = if leash = body.mob.leash, do: %{"leash" => leash_tag(leash.holder)}, else: %{}

    {:compound,
     [@resting, Tags.fields(body.preserved), EntityTag.write(body), home, leash]
     |> Enum.reduce(fields, &Map.merge(&2, &1))}
  end

  def body_tag(%{type: type, uuid: uuid} = record) when type in @objects do
    {:ok, body} = Body.restore(record)
    at = {record.x, record.y, record.z}
    {:compound, fields} = base(type, uuid, at, body.velocity, body.on_ground, body.no_gravity)

    {:compound,
     fields
     |> Map.delete("Health")
     |> Map.merge(Tags.fields(body.preserved))
     |> Map.merge(EntityTag.write(body))}
  end

  def body_tag(vehicle), do: vehicle_tag(vehicle)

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
