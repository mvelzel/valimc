defmodule Valimc.Blocks.Spawner do
  @moduledoc """
  A monster spawner's compound (`BaseSpawner.save`): what a new one holds and
  how a spawn egg sets its mob (VMC-043f).
  """
  alias Valimc.Data.NBT

  @doc "A new spawner's fields, spawning nothing or `mob`."
  def new(mob \\ nil) do
    fields = %{
      "Delay" => {:short, 20},
      "MinSpawnDelay" => {:short, 200},
      "MaxSpawnDelay" => {:short, 800},
      "SpawnCount" => {:short, 4},
      "MaxNearbyEntities" => {:short, 6},
      "RequiredPlayerRange" => {:short, 16},
      "SpawnRange" => {:short, 4},
      "SpawnPotentials" => NBT.list([])
    }

    if mob, do: set(fields, mob, %{}), else: fields
  end

  @doc """
  `fields` with its next spawn made `mob`, over what its spawn data held,
  and with the entity data `tags` (`setEntityId`, `setEntityData`). A
  spawner with no spawn data yet draws a potential's by weight
  (`getOrCreateNextSpawnData`).
  """
  def set(fields, mob, tags) do
    data =
      compound(
        fields["SpawnData"] || potential(NBT.items(fields["SpawnPotentials"] || NBT.list([])))
      )

    entity =
      compound(data["entity"])
      |> Map.put("id", {:string, mob})
      |> Map.merge(tags, &merge/3)

    Map.put(fields, "SpawnData", {:compound, Map.put(data, "entity", {:compound, entity})})
  end

  defp potential(potentials) do
    weighted =
      for {:compound, %{"data" => data, "weight" => {:int, weight}}} when weight > 0 <-
            potentials,
          do: {data, weight}

    total = weighted |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    if total > 0 do
      Enum.reduce_while(weighted, :rand.uniform(total), fn {data, weight}, left ->
        if left <= weight, do: {:halt, data}, else: {:cont, left - weight}
      end)
    end
  end

  # `CompoundTag.merge`: compounds merge, anything else is replaced.
  defp merge(_key, {:compound, old}, {:compound, new}),
    do: {:compound, Map.merge(old, new, &merge/3)}

  defp merge(_key, _old, new), do: new

  defp compound({:compound, fields}), do: fields
  defp compound(_), do: %{}
end
