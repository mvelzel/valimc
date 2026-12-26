defmodule Valimc.Blocks.NetherPortal do
  @moduledoc """
  A nether portal's random tick (`NetherPortalBlock.randomTick`, VMC-031d): in
  the overworld, where monsters spawn, a zombified piglin steps out onto the
  floor under it, with a chance of the difficulty's level in 2000.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.{Blocks, SpawnFacts}

  @portal Blocks.id("nether_portal")
  @piglin "minecraft:zombified_piglin"
  # `Entity.setPortalCooldown`: `getDimensionChangingDelay`.
  @cooldown 300

  @doc "A random tick with the region's `context` (its `piglin_chance` at a position, in 2000)."
  @impl true
  def random_tick({x, _, z} = position, _state, read, random, context) do
    with true <- random.(2000) < context.piglin_chance.(position),
         true <- context.spawns_near?.(position),
         {floor, block} when block != nil <- floor(position, read),
         true <- SpawnFacts.valid_spawn?(block, @piglin) do
      [
        {:mob, @piglin, {x + 0.5, floor + 1.0, z + 0.5},
         %{finalize: :structure, portal_cooldown: @cooldown, yaw: :rand.uniform() * 360.0 - 180.0}}
      ]
    else
      _ -> []
    end
  end

  @impl true
  def random_tick(_position, _state, _read, _random), do: []

  # Down out of the portal.
  defp floor({x, y, z}, read) do
    case read.({x, y, z}) do
      nil ->
        {y, nil}

      state ->
        if Blocks.block_id(state) == @portal, do: floor({x, y - 1, z}, read), else: {y, state}
    end
  end
end
