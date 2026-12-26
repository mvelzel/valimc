defmodule Valimc.Player.Eating do
  @moduledoc """
  What a meal does beside its nutrition and effects (VMC-097i): the chewing
  and drinking the others hear (`Consumable.emitParticlesAndSounds`; the
  eater's own client plays its own), the swallow and the burp after food
  (`FoodProperties.onConsume`), and chorus fruit's teleport
  (`TeleportRandomlyConsumeEffect`).
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{BlockFacts, Blocks, Float32}
  alias Valimc.Living.{FoodItems, PlayerBody}
  alias Valimc.Physics.{BorderSnapshot, CollisionContext, Kernel}
  alias Valimc.Player.{Movement, Noise, Riding, Teleports, Use}
  alias Valimc.Protocol.{EntityPackets, ItemStack, Packets}
  alias Valimc.World.{Clock, Dimension, GameEvents, Sounds, View}
  import Bitwise
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  tagged(landings(tags), do: MapSet.new(ids(tags, "block", "entities_can_teleport_to")))
  # Vanilla's own data puts nothing in it.
  tagged(avoided(tags),
    do: MapSet.new(ids(tags, "block", "consumable_does_not_teleport_to"))
  )

  @diameter 16.0
  @tries 16

  @doc "The player at tick `use.remaining` of eating `stack`: every fourth is heard, once it is a fifth in."
  def chew(state, %Use{blocking: false, kind: nil, remaining: left}, %ItemStack{} = stack) do
    with %{consumable: %{"ticks" => ticks} = consumable} <- FoodItems.properties(stack),
         true <- ticks - left > trunc(Float32.round(ticks * 0.21875)) and rem(left, 4) == 0,
         do: bite(state, consumable)

    state
  end

  def chew(state, _use, _stack), do: state

  @doc "The last bite of `props`, and for food the swallow and the burp."
  def finish(state, %{consumable: consumable} = props) do
    bite(state, consumable)

    if props.food do
      everyone(state, consumable["sound"], :neutral, 1.0, triangle(1.0, 0.4))
      everyone(state, "minecraft:entity.player.burp", :player, 0.5, between(0.9, 1.0))
    end

    state
  end

  defp bite(state, consumable) do
    {volume, pitch} =
      if consumable["animation"] == "drink",
        do: {0.5, between(0.9, 1.0)},
        else: {Enum.random([0.5, 1.0]), triangle(1.0, 0.2)}

    packet = packet(state.player, consumable["sound"], :player, volume, pitch)
    Movement.broadcast_player_packet(state, packet)
  end

  defp everyone(state, sound, source, volume, pitch) do
    packet = packet(state.player, sound, source, volume, pitch)
    Movement.broadcast_player_packet(state, packet)
    send_packets(state, [packet])
  end

  defp packet(%{x: x, y: y, z: z}, sound, source, volume, pitch) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    Sounds.packet(sound, source, {x, y, z}, seed, pitch, volume)
  end

  defp triangle(mode, spread), do: mode + spread * (:rand.uniform() - :rand.uniform())
  defp between(low, high), do: low + :rand.uniform() * (high - low)

  @doc """
  Chorus fruit takes the player to a place up to eight blocks away, if
  sixteen tries find one; another item up to half its own `diameter`, and
  perhaps without the `trail`.
  """
  def teleport(state, diameter \\ @diameter, trail? \\ true) do
    # Every try is made on foot (`stopRiding`).
    state = Riding.get_off(state)
    player = state.player
    view = View.new(player.dimension)

    case Enum.find_value(1..@tries, fn _ -> landing(view, player, somewhere(player, diameter)) end) do
      nil -> state
      to -> arrive(state, player, to, trail?)
    end
  end

  defp somewhere(%{x: x, y: y, z: z, dimension: dimension}, diameter) do
    # `getLogicalHeight`: nothing takes anybody over the Nether's roof.
    %{min_y: min_y, logical_height: height} = Dimension.facts(dimension)
    away = fn -> (:rand.uniform() - 0.5) * diameter end
    {x + away.(), (y + away.()) |> max(min_y * 1.0) |> min(min_y + height - 1.0), z + away.()}
  end

  @doc """
  Where `randomTeleport` puts a player who aims at `{x, y, z}`: down that
  column on the first block one may stand on, where it fits, nothing is wet
  and no block it must avoid is; nil for nowhere.
  """
  def landing(view, player, {x, y, z}) do
    {x, z} = inside(player.dimension, x, z)
    {min_y, _} = Dimension.bounds(player.dimension)

    with {y, block} <- ground(view, {floor(x), floor(y), floor(z)}, y, min_y),
         false <- avoided?(block),
         at = {x, y, z},
         {:ok, %{box: box}} = PlayerBody.geometry(player, :standing, at),
         {:ok, false} <- Kernel.colliding?(view, box, CollisionContext.entity(y, false)),
         false <- Enum.any?(cells(box, &(ceil(&1) - 1)), &wet?(view, &1)),
         false <- Enum.any?(cells(box, &floor/1), &avoided?(View.block(view, &1))) do
      at
    else
      _ -> nil
    end
  end

  defp inside(dimension, x, z) do
    case BorderSnapshot.bounds(Clock.border_snapshot(dimension)) do
      {:ok, {x0, z0, x1, z1}} ->
        {x |> max(x0) |> min(x1 - 1.0e-5), z |> max(z0) |> min(z1 - 1.0e-5)}

      _ ->
        {x, z}
    end
  end

  defp ground(view, {bx, by, bz}, y, min_y) when by > min_y do
    case View.block(view, {bx, by - 1, bz}) do
      block when is_integer(block) ->
        if MapSet.member?(landings(), Blocks.block_id(block)),
          do: {y, block},
          else: ground(view, {bx, by - 1, bz}, y - 1.0, min_y)

      _ ->
        nil
    end
  end

  defp ground(_view, _cell, _y, _min_y), do: nil

  defp avoided?(block),
    do: is_integer(block) and MapSet.member?(avoided(), Blocks.block_id(block))

  defp wet?(view, cell) do
    block = View.block(view, cell)
    is_integer(block) and BlockFacts.fluid(block).kind != :empty
  end

  defp cells({x0, y0, z0, x1, y1, z1}, last) do
    for x <- floor(x0)..last.(x1)//1,
        y <- floor(y0)..last.(y1)//1,
        z <- floor(z0)..last.(z1)//1,
        do: {x, y, z}
  end

  defp arrive(state, from, {x, y, z}, trail?) do
    state = Teleports.apply(state, %{from | x: x, y: y, z: z})
    old = {from.x, from.y, from.z}
    GameEvents.emit(:teleport, old, fn -> Noise.source(from) end)
    portal = EntityPackets.entity_event(from.entity_id, 46)
    sound = packet(state.player, "minecraft:item.chorus_fruit.teleport", :player, 1.0, 1.0)
    origin = cell(old)

    trail =
      if trail?,
        do: [Packets.level_event(2017, origin, difference(origin, cell({x, y, z})))],
        else: []

    packets = [portal, sound | trail]
    for each <- packets, do: Movement.broadcast_player_packet(state, each)
    send_packets(state, packets)
    state
  end

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  # `BlockUtil.clampedPackDifferenceInPosition` within 127 blocks.
  defp difference({ax, ay, az}, {bx, by, bz}) do
    [x, y, z] = for d <- [bx - ax, by - ay, bz - az], do: (d |> max(-127) |> min(127)) + 127
    x <<< 16 ||| y <<< 8 ||| z
  end
end
