defmodule Valimc.Entity.TrialMob do
  @moduledoc """
  The mob a trial spawner's spawn data makes (VMC-034u, `TrialSpawner.spawnMob`):
  one with nothing but its type finishes its spawn, any other is as its data
  says; either stays (`setPersistenceRequired`) and wears what its equipment table
  gives (`EquipmentUser.equip`).
  """
  alias Valimc.Data.{HostileFacts, NBT}
  alias Valimc.Entity.{Body, EntityData, EntityTag, Mob, Store}
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @doc """
  The mob of `spawn` (`%{type, data, position}`) before it is known to fit, as
  `%{records, size, light}`: the records of it and its riders with their teams,
  its width and height where its data may have set them, and the block and sky
  light it takes, or nil for any. `:error` for what ValiMC does not model.
  """
  def made(%{type: type, data: data, position: position}) do
    {:compound, entity} = data["entity"]
    uuid = :crypto.strong_rand_bytes(16)
    plain? = map_size(entity) == 1

    records =
      if plain? do
        with {:ok, body} <- Body.spawned(type, :trial_spawner),
             do: {:ok, [{Store.body_record(body, uuid, position), nil}]}
      else
        EntityData.made(type, Map.drop(entity, ["id", "Pos"]), position, uuid)
      end

    with {:ok, [{record, _} | _] = records} <- records do
      {:ok,
       %{
         records: records,
         size: if(not plain?, do: size(record)),
         light: light(data["custom_spawn_rules"])
       }}
    else
      _ -> :error
    end
  end

  defp size(%{mob: _} = record) do
    {:ok, size} = Valimc.Native.mob_record_size(record)
    size
  end

  defp size(_object), do: nil

  # `SpawnData.CustomSpawnRules`: a range is one number or its two ends.
  defp light({:compound, rules}),
    do: {range(rules["block_light_limit"]), range(rules["sky_light_limit"])}

  defp light(_), do: nil

  defp range({:compound, ends}) do
    {NBT.to_integer(ends["min_inclusive"], 32) || 0,
     NBT.to_integer(ends["max_inclusive"], 32) || 15}
  end

  defp range({:list, _} = list) do
    case Enum.map(NBT.items(list), &NBT.to_integer(&1, 32)) do
      [least, most] when is_integer(least) and is_integer(most) -> {least, most}
      _ -> {0, 15}
    end
  end

  defp range(tag) do
    case NBT.to_integer(tag, 32) do
      nil -> {0, 15}
      only -> {only, only}
    end
  end

  @doc "The records of a mob that fits, facing `yaw`, staying and wearing `worn` (`equipment/2`)."
  def placed([{record, team} | riders], yaw, worn) do
    {:ok, body} = Body.restore(record)
    body = %{body | yaw: yaw, head_yaw: yaw}

    body =
      case body do
        %{mob: %Mob{finalize: nil}} ->
          EntityTag.apply(body, %{mob: Map.put(worn, :persistent, true)})

        # Put on after its spawn is finished, which dresses it too.
        %{mob: %Mob{} = mob} ->
          %{body | mob: %{mob | patch: %{mob: Map.put(worn, :persistent, true)}}}

        _ ->
          body
      end

    [{Store.body_record(body, record.uuid, {record.x, record.y, record.z}), team} | riders]
  end

  @doc """
  What spawn data's equipment table puts on its mob: `%{equipment, drop_chances}`
  by slot, `roll.(table)` giving the table's stacks. The first stack for a
  slot counts; what no slot takes is held.
  """
  def equipment(%{"equipment" => {:compound, %{"loot_table" => {:string, table}} = fields}}, roll) do
    chances = fields["slot_drop_chances"]

    equipment =
      for stack <- roll.(table), reduce: %{} do
        worn ->
          slot = slot(stack)

          if is_map_key(worn, slot),
            do: worn,
            else: Map.put(worn, slot, if(armor?(slot), do: %{stack | count: 1}, else: stack))
      end

    %{
      equipment: equipment,
      drop_chances:
        for({slot, _} <- equipment, chance = chance(chances, slot), into: %{}, do: {slot, chance})
    }
  end

  def equipment(_data, _roll), do: %{}

  defp slot(%ItemStack{} = stack) do
    case HostileFacts.equippable(ItemTypes.item(stack.item_id)["name"]) do
      {slot, _types} -> slot
      nil -> :mainhand
    end
  end

  # `EquipmentSlot.limit`: a hand holds a whole stack.
  defp armor?(slot), do: slot not in [:mainhand, :offhand]

  # `EquipmentTable`: one chance for all slots or each slot's own.
  defp chance({:compound, slots}, slot), do: NBT.to_double(slots[Atom.to_string(slot)])
  defp chance(tag, _slot), do: NBT.to_double(tag)
end
