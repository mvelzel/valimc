defmodule Valimc.Blocks.DriedGhast do
  @moduledoc """
  Dried ghasts (`DriedGhastBlock`, VMC-031d). A random tick of one in water,
  or that has drunk before, has it look at itself 5000 ticks later: in water
  it drinks one step, three at the most, and at the look after a ghastling
  comes out of it (VMC-046d4); out of water it dries one step.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.{BlockFacts, Blocks}

  @look 5000
  @name "dried_ghast"
  @baby_age -24_000

  @impl true
  def random_tick(position, state, _read, _random) do
    if wet?(state) or hydration(state) > 0,
      do: [{:schedule, position, Blocks.default_state(@name), @look, 0}],
      else: []
  end

  @impl true
  def scheduled_tick({x, y, z} = position, state, _read, _random) do
    case {wet?(state), hydration(state)} do
      {true, 3} ->
        at = {x + 0.5, y * 1.0, z + 0.5}
        ghastling = %{data: %{age: @baby_age}, yaw: yaw(properties(state)["facing"])}

        [
          {:set, position, BlockFacts.fluid_remains(state)},
          {:mob, "minecraft:happy_ghast", at, ghastling},
          {:sound, position, "minecraft:entity.ghastling.spawn", 1.0, 1.0}
        ]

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

  # `Direction.getYRot`.
  defp yaw("south"), do: 0.0
  defp yaw("west"), do: 90.0
  defp yaw("north"), do: 180.0
  defp yaw("east"), do: 270.0

  defp hydrated(state, n),
    do: Blocks.state(@name, Map.put(properties(state), "hydration", "#{n}"))

  defp hydration(state), do: String.to_integer(properties(state)["hydration"])
  defp wet?(state), do: properties(state)["waterlogged"] == "true"
  defp properties(state), do: Map.new(Blocks.properties(state))
end
