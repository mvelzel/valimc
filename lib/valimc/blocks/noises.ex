defmodule Valimc.Blocks.Noises do
  @moduledoc """
  The game event a block raises as its state becomes another (VMC-051e): a
  door that opens, a button that clicks, a berry bush that grows. The blocks
  call `gameEvent` beside the change itself; the block rules only hand on the
  change, so this reads it back from the two states.
  """
  alias Valimc.Data.Blocks

  kind = fn name, p ->
    cond do
      name == "barrel" ->
        nil

      p["open"] != nil ->
        {:open, {p["open"] == "true", p["half"] != "upper" or p["hinge"] == nil}}

      name == "tripwire_hook" ->
        {:hook, {p["powered"] == "true", p["attached"] == "true"}}

      name == "lever" or String.ends_with?(name, "_button") ->
        {:switch, p["powered"] == "true"}

      String.ends_with?(name, "weighted_pressure_plate") ->
        {:switch, p["power"] != "0"}

      String.ends_with?(name, "_pressure_plate") ->
        {:switch, p["powered"] == "true"}

      String.ends_with?(name, "_shelf") ->
        {:switch, p["powered"] == "true"}

      String.ends_with?(name, "campfire") ->
        {:light, p["lit"] == "true"}

      String.contains?(name, "candle") ->
        {:light, p["lit"] == "true"}

      name == "sweet_berry_bush" ->
        {:change, p["age"]}

      name in ["cave_vines", "cave_vines_plant"] ->
        {:berries, p["berries"] == "true"}

      String.ends_with?(name, "cauldron") ->
        {:cauldron, {name, p["level"]}}

      name == "turtle_egg" ->
        {:eggs, String.to_integer(p["eggs"])}

      name == "dried_ghast" ->
        {:change, p["hydration"]}

      name == "big_dripleaf" ->
        {:tilt, p["tilt"]}

      name in ["open_eyeblossom", "closed_eyeblossom"] ->
        {:change, name}

      name == "daylight_detector" ->
        {:change, p["inverted"]}

      name in ["farmland", "dirt_path", "dirt"] ->
        {:ground, name == "dirt"}

      name in ["mud", "clay"] ->
        {:ground, name == "clay"}

      # `WATER_EVAPORATES` leaves air.
      name in ["ice", "frosted_ice", "brittle_ice", "water", "air"] ->
        {:melt, {name in ["water", "air"], p["age"]}}

      true ->
        nil
    end
  end

  @kinds for id <- 0..(Blocks.block_count() - 1),
             name = Blocks.name(id),
             state <- Blocks.states(name),
             kind = kind.(name, Map.new(Blocks.properties(state))),
             into: %{},
             do: {state, kind}

  @doc """
  The game event of the state `old` becoming `new`, or nil. A door's two
  halves turn together: only the lower one's speaks, unless `own?`, the half
  someone used.
  """
  def of(old, old, _own?), do: nil

  def of(old, new, own?) do
    with {kind, from} <- Map.get(@kinds, old),
         {^kind, to} when to != from <- Map.get(@kinds, new),
         do: noise(kind, from, to, own?),
         else: (_ -> nil)
  end

  defp noise(:open, {same, _}, {same, _}, _own?), do: nil

  defp noise(:open, _from, {open, lower}, own?),
    do: if(lower or own?, do: if(open, do: :block_open, else: :block_close))

  defp noise(:switch, _, on, _own?), do: if(on, do: :block_activate, else: :block_deactivate)

  defp noise(:hook, {was, _}, {powered, _}, _own?) when was != powered,
    do: if(powered, do: :block_activate, else: :block_deactivate)

  defp noise(:hook, _, {_, attached}, _own?),
    do: if(attached, do: :block_attach, else: :block_detach)

  defp noise(:change, _, _, _own?), do: :block_change
  # What a hand does to a cauldron has events of its own (`Section.Hands`).
  defp noise(:cauldron, _, _, own?), do: if(own?, do: nil, else: :block_change)
  defp noise(:eggs, more, fewer, _own?) when fewer < more, do: :block_change
  defp noise(kind, true, false, _own?) when kind in [:light, :berries], do: :block_change
  # `Tilt.causesVibration`.
  defp noise(:tilt, _, tilt, _own?) when tilt in ["partial", "full"], do: :block_change
  defp noise(:ground, _, true, _own?), do: :block_change
  defp noise(:melt, {false, _}, {true, _}, _own?), do: :block_destroy
  # `CrackingIceBlock.slightlyMelt`.
  defp noise(:melt, {false, age}, {false, next}, _own?) when age != nil and next != nil,
    do: :block_change

  defp noise(_, _, _, _own?), do: nil
end
