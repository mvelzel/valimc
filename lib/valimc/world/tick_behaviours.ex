defmodule Valimc.World.TickBehaviours do
  @moduledoc """
  The tick behaviours a region owner runs (VMC-066): the `Valimc.Blocks.Behaviour`
  modules whose callbacks react to ticks, by state. Tests may configure extra
  modules (`:tick_behaviours`), each with `states/0` and the same callbacks.
  """

  alias Valimc.World.Growth

  @doc "Extra configured behaviour modules (`:tick_behaviours`, scoped per region; tests)."
  def modules(key), do: Valimc.config(:tick_behaviours, key)

  @doc """
  State id => module, built once per owner: `Valimc.Blocks` behaviours that react
  to ticks, plus any extra configured modules (tests).
  """
  def index(modules) do
    configured = for module <- modules, state <- module.states(), into: %{}, do: {state, module}
    index = Map.merge(Map.new(Valimc.Blocks.tick_states()), configured)
    # Owners test callbacks with `function_exported?/3`, which does not load modules.
    index |> Map.values() |> Enum.uniq() |> Enum.each(&Code.ensure_loaded!/1)
    index
  end

  @doc """
  The states of `index` that tick at random: vanilla's (an unlit redstone ore
  does not, `RedStoneOreBlock.isRandomlyTicking`) and all of the configured
  `modules`.
  """
  def random(index, modules) do
    ticking = MapSet.new(Growth.ticking_states())

    for {state, module} <- index,
        function_exported?(module, :random_tick, 4),
        module in modules or MapSet.member?(ticking, state),
        do: state
  end
end
