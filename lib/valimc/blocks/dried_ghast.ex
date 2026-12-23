defmodule Valimc.Blocks.DriedGhast do
  @moduledoc """
  Dried ghasts (`DriedGhastBlock`, VMC-031d). A random tick of one in water,
  or that has drunk before, has it look at itself 5000 ticks later: in water
  it drinks one step, three at the most; out of water it dries one step. The
  ghastling that comes out at the look after waits for happy ghasts to have a
  baby's body (VMC-046d): until then the block stays as it is.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.Blocks

  @look 5000
  @name "dried_ghast"

  @impl true
  def random_tick(position, state, _read, _random) do
    if wet?(state) or hydration(state) > 0,
      do: [{:schedule, position, Blocks.default_state(@name), @look, 0}],
      else: []
  end

  @impl true
  def scheduled_tick(position, state, _read, _random) do
    case {wet?(state), hydration(state)} do
      {true, 3} ->
        []

      {true, n} ->
        [
          {:sound, position, "minecraft:block.dried_ghast.transition", 1.0, 1.0},
          {:set, position, hydrated(state, n + 1)}
        ]

      {false, 0} ->
        []

      {false, n} ->
        [{:set, position, hydrated(state, n - 1)}]
    end
  end

  @doc "The sound placing `state` makes for everyone (`setPlacedBy`), or nil for another block."
  def placed_sound(state) do
    if Blocks.class(state) == "DriedGhastBlock" do
      if wet?(state),
        do: "minecraft:block.dried_ghast.place_in_water",
        else: "minecraft:block.dried_ghast.place"
    end
  end

  defp hydrated(state, n),
    do: Blocks.state(@name, Map.put(properties(state), "hydration", "#{n}"))

  defp hydration(state), do: String.to_integer(properties(state)["hydration"])
  defp wet?(state), do: properties(state)["waterlogged"] == "true"
  defp properties(state), do: Map.new(Blocks.properties(state))
end
