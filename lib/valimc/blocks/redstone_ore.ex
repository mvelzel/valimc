defmodule Valimc.Blocks.RedstoneOre do
  @moduledoc """
  Redstone ore (`RedStoneOreBlock`, VMC-005e): a step, a hit or a use lights
  it, and a random tick puts it out.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.Blocks

  @lit for block <- ~w(redstone_ore deepslate_redstone_ore),
           into: %{},
           do: {Blocks.state(block, %{"lit" => "false"}), Blocks.state(block, %{"lit" => "true"})}
  @unlit Map.new(@lit, fn {unlit, lit} -> {lit, unlit} end)

  def ore?(state), do: is_map_key(@lit, state) or is_map_key(@unlit, state)

  @doc "The lit state of an unlit ore, or nil."
  def lights(state), do: @lit[state]

  @impl true
  def random_tick(position, state, _read, _random) do
    case @unlit do
      %{^state => unlit} -> [{:set, position, unlit}]
      _ -> []
    end
  end
end
