defmodule Valimc.Player.Floating do
  @moduledoc """
  Who hangs in the air without flying (VMC-010h2, `allow-flight`): a player, or the
  vehicle it drives, whose client moves it no further down with only air around it is
  disconnected after 80 ticks, a boat, which falls half as fast, after 160
  (`ServerGamePacketListenerImpl.tickPlayer`).

  The session holds `floating`, `{the player's ticks, its vehicle's}`, nil for one that does
  not float.
  """
  import Valimc.Protocol.Codec, only: [reject: 2]
  alias Valimc.Data.{BlockFacts, EntityTypes}
  alias Valimc.Entity.Boat
  alias Valimc.Living.Attributes
  alias Valimc.Player.Gliding
  alias Valimc.World.View
  require Logger

  @none {nil, nil}
  # A client on the ground still sends falls of less.
  @falls -0.03125
  @ticks 80
  @boat_ticks 160
  @flying "minecraft:happy_ghast"

  def none, do: @none

  @doc "After its client moved the player by `dy`; `rested` whether it stood on something."
  def moved(%{player: player, floating: {ticks, ridden}} = state, dy, rested) do
    floats =
      dy >= @falls and not rested and not player.abilities.may_fly and
        not Valimc.config(:allow_flight) and player.game_mode.current != :spectator and
        not levitates?(player) and not Gliding.gliding?(player) and not spins?(state) and
        in_air?({player.x, player.y, player.z}, size(player))

    %{state | floating: {if(floats, do: ticks || 0), ridden}}
  end

  @doc "After its client moved the vehicle of `type` it drives by `dy` to `position`."
  def drove(%{floating: {feet, ticks}} = state, type, dy, position, rested) do
    floats =
      dy >= @falls and not rested and type != @flying and not Valimc.config(:allow_flight) and
        in_air?(position, vehicle_size(type))

    %{state | floating: {feet, if(floats, do: ticks || 0)}}
  end

  @doc "One tick: who floated too long is disconnected."
  def tick(%{floating: @none} = state), do: state

  def tick(%{floating: {feet, ridden}, player: player} = state) do
    vehicle = Map.get(player, :vehicle)
    awake = state.life_stage == :alive and not match?(%{sleeping: %{}}, player)

    feet = if vehicle == nil and awake, do: later(state, feet, limit(player), "floating")

    ridden =
      if drives?(player), do: later(state, ridden, limit(vehicle.type), "floating a vehicle")

    %{state | floating: {feet, ridden}}
  end

  # Nobody drives a boat in a minecart.
  defp drives?(%{vehicle: %{carried: true}}), do: false
  defp drives?(%{entity_id: id, vehicle: %{passengers: [id | _]}}), do: true
  defp drives?(_player), do: false

  # `getMaximumFlyingTicks`: one that falls slower may hang longer.
  defp limit(%{living: _} = player) do
    gravity = Valimc.Player.Kinetics.attributes(player).gravity

    if gravity < Valimc.Data.Float32.round(1.0e-5),
      do: :infinity,
      else: ceil(@ticks * max(0.08 / gravity, 1.0))
  end

  defp limit(type), do: if(Boat.boat?(type), do: @boat_ticks, else: @ticks)

  defp later(_state, nil, _limit, _how), do: nil

  defp later(state, ticks, limit, how) do
    if ticks >= limit do
      Logger.warning("#{state.player.name} was kicked for #{how} too long!")
      reject(state, Valimc.Text.message("multiplayer.disconnect.flying"))
    end

    ticks + 1
  end

  defp levitates?(player),
    do: elem(Attributes.travel_signature(player.living.effects), 1) != nil

  defp spins?(%{spin_attack: %{ticks: ticks}}), do: ticks > 0
  defp spins?(_state), do: false

  defp size(player) do
    {:ok, size} = Valimc.Living.PlayerBody.dimensions(player)
    {size["width"], size["height"]}
  end

  defp vehicle_size(type) do
    %{width: width, height: height} = EntityTypes.fetch(type)
    {width, height}
  end

  # `noBlocksAround`: a sixteenth around it and half a block below.
  defp in_air?({x, y, z}, {width, height}) do
    half = width / 2 + 0.0625

    cells =
      for cx <- floor(x - half)..floor(x + half),
          cy <- floor(y - 0.0625 - 0.55)..floor(y + height + 0.0625),
          cz <- floor(z - half)..floor(z + half),
          do: {cx, cy, cz}

    View.new() |> View.blocks(cells) |> Enum.all?(&(&1 != nil and BlockFacts.air?(&1)))
  end
end
