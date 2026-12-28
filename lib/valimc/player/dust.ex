defmodule Valimc.Player.Dust do
  @moduledoc """
  What a player raises where it lands and swims (VMC-042d): the dust of a
  landing (`LivingEntity.checkFallDamage`), more of it after a mace's smash
  (`ServerPlayer.checkFallDamage`), the sounds of a landing that hurts, and
  the bubbles over a column (`Entity.sendBubbleColumnParticles`). Everyone
  near sees them, the player too; the sounds go to the others, as its own
  client plays them itself (`Player.playSound`).
  """
  alias Valimc.Data.{AiFacts, BlockFacts, Float32, Grid}
  alias Valimc.Living.Attributes
  alias Valimc.Protocol.{CombatPackets, Particles}
  alias Valimc.World

  @reach 32.0
  @heard 16.0
  @still {0.0, 0.0, 0.0}
  @scale Float32.round(0.2)
  @honey Valimc.Data.Blocks.default_state("honey_block")

  @doc """
  After a move that landed on `{state, distance, cell}` (or nil) having
  fallen `fall` before it.
  """
  def land(state, {block, _distance, cell}, fall) when fall > 0.0 do
    state = smashed(state, block, cell, fall)
    %{player: %{x: x, y: y, z: z, living: living}} = state

    {:ok, %{safe_distance: safe}} =
      Attributes.jump_boost(living.effects, Valimc.Living.attributes(living))

    power = floor(fall + 1.0e-6 - safe)

    if power > 0 and not BlockFacts.air?(block) do
      count = trunc(150.0 * min(@scale + power / 15.0, 2.5))
      raise(state, block, edge({x, y, z}, cell), @still, count)
    end

    state
  end

  def land(state, _landed, _fall), do: state

  @doc "A mace's smash of a body on the ground: the player's next landing raises more dust."
  def smash(player), do: Map.put(player, :smashes, true)

  @doc """
  The sounds of a landing that hurts by `damage`: the player's own and its
  block's (`LivingEntity.playBlockFallSound`).
  """
  def thud(%{player: %{x: x, y: y, z: z} = player} = state, damage) do
    own = Valimc.Player.Gliding.wall_sound(damage)
    play(state, own, 1.0, 1.0)
    under = {floor(x), floor(y - @scale), floor(z)}

    with block when is_integer(block) <- World.View.block(World.View.new(player.dimension), under),
         false <- BlockFacts.air?(block),
         {sound, volume, pitch} <- AiFacts.fall_sound(block) do
      play(state, sound, volume * 0.5, pitch * 0.75)
      # `HoneyBlock.fallOn` plays it once more.
      if block == @honey, do: play(state, sound, volume * 0.5, pitch * 0.75)
    end

    :ok
  end

  @doc """
  A bounce on `{cell, block}`: a shelf mushroom's sound, which the player hears
  too (`ShelfMushroomBlock.bounceOn`), and the game event.
  """
  def bounce(state, bounced) do
    with {:sound, name, source, at, volume, pitch} <- World.Loose.chime(bounced) do
      packet = CombatPackets.sound(name, source, at, volume, pitch, seed())
      World.publish(key(state, at), {:sound, at, @heard, packet})
    end

    Valimc.Player.Noise.make(state.player, :bounce)
  end

  @doc "A server tick whose kinetics had the player in the open tops of bubble columns."
  def bubble(%{simulation_due: true} = state, %{bubbles: [_ | _] = tops}) do
    for top <- tops,
        {name, at, spread, speed} <- Particles.bubbles(top),
        do: seen(state, at, Particles.spread(name, at, spread, speed, 1))

    state
  end

  def bubble(state, _tick), do: state

  defp smashed(%{player: %{smashes: true} = player} = state, block, {x, y, z}, fall) do
    count = trunc(min(50.0 * fall, 200.0))
    raise(state, block, {x + 0.5, y + 1.0, z + 0.5}, {0.3, 0.3, 0.3}, count)
    %{state | player: Map.delete(player, :smashes)}
  end

  defp smashed(state, _block, _cell, _fall), do: state

  # Over the side of the block it landed on, the dust rises at that side.
  defp edge({x, y, z}, {cx, _, cz}) do
    if cx != floor(x) or cz != floor(z) do
      {dx, dz} = {x - cx - 0.5, z - cz - 0.5}
      most = max(abs(dx), abs(dz))
      {cx + 0.5 + dx / most * 0.5, y, cz + 0.5 + dz / most * 0.5}
    else
      {x, y, z}
    end
  end

  defp raise(state, block, at, spread, count),
    do: seen(state, at, Particles.block("minecraft:block", block, at, spread, 0.15, count))

  defp seen(state, at, packet), do: World.publish(key(state, at), {:sound, at, @reach, packet})

  @doc "A sound of the player's, for everyone near but itself (`Player.playSound`)."
  def play(state, sound, volume, pitch) do
    at = {state.player.x, state.player.y, state.player.z}
    packet = CombatPackets.sound(sound, "player", at, volume, pitch, seed())
    World.publish(key(state, at), {:sound, at, @heard, packet, state.connection})
  end

  defp key(state, {x, _, z}),
    do: Grid.section(state.player.dimension, Grid.chunk_key(floor(x), floor(z)))

  defp seed do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    seed
  end
end
