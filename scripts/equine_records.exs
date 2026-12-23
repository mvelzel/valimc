# Horses and llamas between AnimalOracle's rows and ours (VMC-046c1), for
# `check_animals`: a row's data and base attributes on a body, and back.
defmodule EquineRecords do
  @types ~w(minecraft:horse minecraft:donkey minecraft:mule minecraft:skeleton_horse
            minecraft:zombie_horse minecraft:llama minecraft:trader_llama
            minecraft:camel minecraft:camel_husk)
  @plain ~w(age in_love tame temper bred eating standing mouth variant strength chest trap
            dash pose_tick)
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

    # A camel sits by when it last sat down (VMC-046d2).
    own =
      if tick = data["pose_tick"],
        do: Map.put(own, :pose, if(tick < 0, do: :sitting, else: :standing)),
        else: own

    own = if items = data["items"], do: Map.put(own, :items, chest(items)), else: own

    equipment =
      for {slot, stack} <- [
            saddle: data["saddle"] && Valimc.Protocol.ItemStack.new("minecraft:saddle"),
            body: stack(data["body"])
          ],
          stack,
          into: %{},
          do: {slot, stack}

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
      "saddle" => is_map(body.mob.equipment[:saddle]),
      "body" => held(body.mob.equipment[:body])
    })
    |> Map.merge(items(body))
    |> Map.merge(for({:pose, pose} <- body.data, into: %{}, do: {"pose", "#{pose}"}))
    |> Map.merge(Map.new(@bases, fn {key, name} -> {key, hex(base(body, name))} end))
  end

  # The chest's slots, a column of three for each it has.
  defp items(%{type: type, data: %{items: items} = data}) do
    columns =
      cond do
        not data.chest -> 0
        type =~ "llama" -> data.strength
        true -> 5
      end

    %{"items" => for(n <- 0..(columns * 3 - 1)//1, do: held(items[n]))}
  end

  defp items(_), do: %{}

  defp chest(items) do
    for {[_, _, _] = row, n} <- Enum.with_index(items), into: %{}, do: {n, stack(row)}
  end

  @doc "A row's `[item, count, damage]` as a stack, and back."
  def stack(nil), do: nil
  def stack([name, count, damage]), do: TameRecords.item(name, count, damage)

  def held(nil), do: nil

  def held(stack),
    do: [
      Valimc.Protocol.ItemTypes.item(stack.item_id)["name"],
      stack.count,
      TameRecords.worn(stack)
    ]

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
