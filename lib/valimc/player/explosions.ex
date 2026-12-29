defmodule Valimc.Player.Explosions do
  @moduledoc """
  An explosion near a hosted player (VMC-050a), as its group hands it to the
  session: the player's share of `ServerExplosion.hurtEntities` and of
  `ServerLevel.explode`'s packets. A player within 64 blocks is sent the
  explode packet; one within reach (not a spectator) is hurt by the
  explosion's damage type (`:explosion`, a bed's `:bad_respawn_point`),
  scaled by the difficulty, and pushed unless it rides something or flies in
  creative. The push goes to the client to add to its own motion, ahead of the
  explode packet, and to the server's own velocity, less Blast Protection's
  explosion knockback resistance and by the explosion's knockback multiplier
  (Wind Burst's, VMC-037q). A mace's smash beside the player pushes it too
  (`smash/2`).

  A landing anvil (VMC-050a2) hurts a living player in its box who is in
  neither creative nor spectator mode (`FallingBlockEntity.causeFallDamage`).
  """
  alias Valimc.Living.{DamageSource, Explosions, Health}
  alias Valimc.Physics.Kernel
  alias Valimc.Player.{Impulse, Kinetics, Vitals}
  alias Valimc.Protocol.{EntityPackets, ExplodePacket}
  alias Valimc.World.Explosion
  alias Valimc.World.Scoreboard.Allies
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @doc "The session after `explosion`, whose rays reached `count` cells."
  def hit(%{phase: :play, player: player} = state, %Explosion{center: center} = explosion, count) do
    feet = {player.x, player.y, player.z}

    if squared(feet, center) >= 4096.0 do
      state
    else
      state = affect(state, explosion)

      packet =
        ExplodePacket.packet(
          center,
          explosion.radius,
          count,
          Explosion.small?(explosion),
          explosion.shown || explosion.wind,
          explosion.silent
        )

      send_packets(state, [packet])
      state
    end
  end

  def hit(state, _explosion, _count), do: state

  defp affect(%{player: player} = state, %Explosion{center: center, radius: radius} = explosion) do
    feet = {player.x, player.y, player.z}
    {:ok, geometry} = Valimc.Living.PlayerBody.geometry(player)
    distance = Explosions.distance(radius, center, feet)

    if player.game_mode.current == :spectator or distance == nil or
         not intersects?(geometry.box, Explosions.reach(radius, center)) do
      state
    else
      {:ok, [seen]} = Kernel.exposure(Valimc.World.View.new(), center, [geometry.box])
      damage = Explosions.damage(radius, center, feet, seen)
      hurts = explosion.damages and not Explosion.spares?(explosion, player.uuid)
      state = if hurts, do: blown(state, damage, explosion), else: state
      # Blast Protection's `explosion_knockback_resistance` (VMC-037q).
      resistance =
        state
        |> Valimc.Player.OwnAttributes.worn()
        |> Valimc.Living.Armor.enchanted_value("minecraft:explosion_knockback_resistance")

      pushed =
        not match?(%{vehicle: %{}}, player) and
          not (player.game_mode.current == :creative and player.abilities.flying)

      # A wind burst's calculator pushes no flying player.
      impulse =
        if (explosion.wind != false or explosion.shown != nil) and player.abilities.flying,
          do: {0.0, 0.0, 0.0},
          else:
            center
            |> Explosions.knockback(geometry.eye, distance, seen, resistance)
            |> Explosion.scale(explosion.knockback)

      state = if pushed, do: thrown(state, impulse), else: state
      struck(state, explosion, feet)
    end
  end

  @doc "Tells the client of an explosion's `impulse` on `mount`, which it moves itself."
  def mount_pushed(%{phase: :play} = state, mount, impulse) do
    send_packets(state, [EntityPackets.add_motion(mount, impulse)])
    state
  end

  def mount_pushed(state, _mount, _impulse), do: state

  defp thrown(state, impulse) do
    send_packets(state, [EntityPackets.add_motion(state.player.entity_id, impulse)])
    push(state, impulse)
  end

  # `ServerPlayer.onExplosionHit`: the fall that follows is this explosion's
  # (`fall_after_explosion`), and a player's own wind charge spares it down to
  # where the player was (VMC-043m5).
  defp struck(state, explosion, {_, y, _} = feet) do
    cause = explosion.charge && %{type: explosion.charge, position: explosion.center}
    state = Valimc.Player.Advancements.Checks.exploded(state, feet, cause)

    player =
      if explosion.charge == "minecraft:wind_charge",
        do: Impulse.begin(state.player, y),
        else: Impulse.cut(state.player)

    %{state | player: player}
  end

  @doc """
  The session after a mace's smash beside the player (`MaceItem.knockback`,
  VMC-037q, `Valimc.World.Smash`): a player that is neither the attacker nor
  the target, nor a spectator nor flying in creative, whose box meets the
  smash's reach is pushed by its knockback resistance, and its client told.
  """
  def smash(%{phase: :play, life_stage: :alive, player: player} = state, smash) do
    {:ok, geometry} =
      Valimc.Living.PlayerBody.geometry(player)

    flying = player.game_mode.current == :creative and player.abilities.flying

    with true <- player.uuid not in [smash.attacker, smash.target],
         false <- Allies.allied?(smash.attacker, player.uuid),
         true <- player.game_mode.current != :spectator and not flying,
         true <- intersects?(geometry.box, Valimc.World.Smash.reach(smash)),
         resistance =
           Valimc.Player.Hurt.knockback_resistance(state),
         {_, _, _} = impulse <-
           Valimc.World.Smash.impulse(smash, {player.x, player.y, player.z}, resistance) do
      state = push(state, impulse)
      Valimc.Player.Movement.send_velocity(state, Kinetics.velocity(state.player))
      state
    else
      _ -> state
    end
  end

  def smash(state, _smash), do: state

  @doc """
  The session after a block landing in `box` with `amount` of damage of type
  `source`: a hit from the block's place, which a shield or helmet may meet.
  """
  def falling_block(%{phase: :play, player: player} = state, box, amount, source) do
    {:ok, geometry} =
      Valimc.Living.PlayerBody.geometry(player)

    {x0, y, z0, x1, _, z1} = box

    if player.game_mode.current in [:survival, :adventure] and intersects?(geometry.box, box),
      do:
        Valimc.Player.Hurt.struck(state, %{
          source: DamageSource.new(source),
          amount: amount,
          position: {(x0 + x1) / 2, y, (z0 + z1) / 2}
        }),
      else: state
  end

  def falling_block(state, _box, _amount, _source), do: state

  # One something caused is a hit of its (VMC-045b2a).
  defp blown(state, damage, %{attacker: nil, source: source}), do: hurt(state, damage, source)

  defp blown(state, damage, %{attacker: attacker, source: source, center: center}) do
    Valimc.Player.Hurt.struck(state, %{
      source: DamageSource.new(source),
      amount: damage,
      attacker: attacker,
      direct: attacker,
      position: center
    })
  end

  # `Player.hurtServer`: a source that scales takes the difficulty's share;
  # no damage is no hit.
  defp hurt(state, damage, source) do
    {difficulty, _} = Valimc.World.Clock.difficulty()

    amount =
      if DamageSource.scales_with_difficulty?(source),
        do: Explosions.scale(damage, difficulty.level),
        else: damage

    with true <- amount > 0.0,
         {:ok, selected} <- Health.hurt_window(state.player.living.health, amount) do
      {_, state} = Vitals.apply_damage(state, selected, source)
      state
    else
      _ -> state
    end
  end

  defp push(%{player: player} = state, {dx, dy, dz}) do
    {x, y, z} = Kinetics.velocity(player)
    velocity = {x + dx, y + dy, z + dz}

    if Map.has_key?(player, :motion) and Kinetics.admissible?(player, velocity),
      do: %{state | player: %{player | motion: %{player.motion | velocity: velocity}}},
      else: state
  end

  defp intersects?({a0, b0, c0, a1, b1, c1}, {x0, y0, z0, x1, y1, z1}),
    do: a0 < x1 and a1 > x0 and b0 < y1 and b1 > y0 and c0 < z1 and c1 > z0

  defp squared({x, y, z}, {cx, cy, cz}),
    do: (x - cx) * (x - cx) + (y - cy) * (y - cy) + (z - cz) * (z - cz)
end
