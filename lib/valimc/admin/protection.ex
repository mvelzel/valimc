defmodule Valimc.Admin.Protection do
  @moduledoc """
  Where a player may change the world (VMC-010h2, `ServerLevel.mayInteract`): inside the
  world border and, for who is no operator, further than `spawn-protection` blocks from
  the world spawn (`DedicatedServer.isUnderSpawnProtection`). A server without
  operators protects nothing. Positions are of the caller's dimension.
  """
  alias Valimc.Admin.Lists
  alias Valimc.Protocol.Packets
  alias Valimc.Text
  alias Valimc.World.{Border, Clock, Dimension, Spawn}

  @doc "Whether the player `uuid` may break, place and use at `position`."
  def may_interact?(uuid, position),
    do: Border.interactable?(Clock.border_physics(), position) and not protected?(uuid, position)

  @doc "Whether the spawn's protection keeps the player `uuid` from `position`."
  def protected?(uuid, {x, _y, z}) do
    radius = Valimc.config(:spawn_protection)

    radius > 0 and near_spawn?(x, z, radius) and Lists.ops?() and Lists.op(uuid) == nil and
      Valimc.config(:operators) != :all
  end

  @doc "What tells a player that the spawn's protection kept it from `position`."
  def message({x, y, z}) do
    refused(Text.translatable("build.spawn_protection", ["#{x}, #{y}, #{z}"]))
  end

  @doc "What tells a player that nothing is built above (`:above`) or below (`:below`) `limit`."
  def limit_message(:above, limit), do: refused(Text.translatable("build.tooHigh", [limit]))
  def limit_message(:below, limit), do: refused(Text.translatable("build.tooLow", [limit]))

  defp refused(text), do: Packets.overlay(Text.style(text, [{"color", "red"}]))

  defp near_spawn?(x, z, radius) do
    {sx, _, sz} = Spawn.position()
    max(abs(x - sx), abs(z - sz)) <= radius and Spawn.dimension() == Dimension.current()
  end
end
