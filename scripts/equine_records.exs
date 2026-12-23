# Horses and llamas between AnimalOracle's rows and ours (VMC-046c1), for
# `check_animals`: a row's data and base attributes on a body, and back.
defmodule EquineRecords do
  @types ~w(minecraft:horse minecraft:donkey minecraft:mule minecraft:skeleton_horse
            minecraft:zombie_horse minecraft:llama minecraft:trader_llama)
  @plain ~w(age in_love tame temper bred eating standing mouth variant strength chest)
  @bases %{
    "health_base" => "minecraft:max_health",
    "jump_base" => "minecraft:jump_strength",
    "speed_base" => "minecraft:movement_speed"
  }

  def types, do: @types
  def equine?(type), do: type in @types

  @doc "A fresh `body` with a row's `data`."
  def put(body, data) do
    own =
      for key <- @plain, Map.has_key?(data, key), into: %{}, do: {String.to_atom(key), data[key]}

    own = Map.put(own, :owner, data["owner"] && <<1::64, data["owner"]::64>>)

    equipment =
      if data["saddle"],
        do: %{saddle: Valimc.Protocol.ItemStack.new("minecraft:saddle")},
        else: %{}

    attributes =
      for {key, name} <- @bases, into: body.mob.attributes do
        {name, %{base: double(data[key]), modifiers: []}}
      end

    maximum = float32(attributes["minecraft:max_health"].base)
    living = body.mob.living

    living = %{
      living
      | health: %{living.health | maximum: maximum, value: data["health"] || maximum}
    }

    %{
      body
      | data: Map.merge(body.data, own),
        mob: %{body.mob | living: living, attributes: attributes, equipment: equipment}
    }
  end

  @doc "What a row shows of `body`."
  def data(body) do
    for(
      key <- @plain,
      value = Map.fetch(body.data, String.to_atom(key)),
      value != :error,
      into: %{}
    ) do
      {key, elem(value, 1)}
    end
    |> Map.merge(%{
      "owner" => with(<<1::64, n::64>> <- body.data.owner, do: n),
      "saddle" => is_map(body.mob.equipment[:saddle])
    })
    |> Map.merge(Map.new(@bases, fn {key, name} -> {key, hex(base(body, name))} end))
  end

  # A foal's health as its first tick finds it: vanilla makes it with its
  # type's and brings it under its own most when attributes are next read.
  def born_health(%{"data" => %{"health_base" => base}} = row) do
    min(row["health"], float32(double(base)))
  end

  def born_health(row), do: row["health"]

  defp base(body, name), do: Valimc.Entity.Mob.base(body.type, body.mob.attributes, name)

  defp float32(value) do
    <<v::float-32>> = <<value::float-32>>
    v
  end

  defp double(hex) do
    <<v::float-64>> = Base.decode16!(hex, case: :lower)
    v
  end

  defp hex(v), do: Base.encode16(<<v::float-64>>, case: :lower)
end
