defmodule MobCues do
  @moduledoc """
  The particles mobs send and the sounds of the blocks they walk on, in one
  form for ValiMC's events and the oracles' records (VMC-042d), for the
  checks that replay mobs (`check_mob_ai.exs`, `check_animals.exs`,
  `check_village.exs`).
  """
  alias Valimc.Protocol.{ItemTypes, Particles, Wire}

  @names Map.new(Particles.ids(), fn {name, id} -> {id, name} end)
  @quiet "minecraft:intentionally_empty"

  @doc "The particles among a mob's `events`, in no order."
  def ours(events),
    do: events |> Enum.map(&particles/1) |> Enum.reject(&is_nil/1) |> Enum.sort()

  @doc "The particles an oracle recorded among a mob's `sounds`, in no order."
  def theirs(sounds) do
    Enum.sort(
      for %{"particle" => name} = p <- sounds,
          do: [[name, p["option"]], p["at"], p["spread"], p["speed"], [p["count"], p["mode"]]]
    )
  end

  @doc "Whether sound `name` is one a player hears: a liquid's step is empty."
  def audible?(name), do: name != @quiet

  defp particles({:particles, {id, option}, at, spread, speeds, count, mode})
       when is_integer(id) do
    name = Map.fetch!(@names, id)
    [[name, option(name, option)], at(at), floats(spread), floats(speeds), [count, mode]]
  end

  defp particles(_), do: nil

  defp option(_, <<>>), do: nil

  defp option("minecraft:block", option) do
    {state, <<>>} = Wire.take_varint(option)
    state
  end

  defp option("minecraft:item", option) do
    {item, <<1, 0, 0>>} = Wire.take_varint(option)
    ItemTypes.item(item)["name"]
  end

  defp option(_, option), do: Base.encode16(option, case: :lower)

  defp at({x, y, z}), do: for(v <- [x, y, z], do: Base.encode16(<<v::float-64>>, case: :lower))

  defp floats({x, y, z}) do
    for v <- [x, y, z] do
      <<bits::signed-32>> = <<v::float-32>>
      bits
    end
  end
end
