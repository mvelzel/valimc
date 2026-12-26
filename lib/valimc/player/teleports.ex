defmodule Valimc.Player.Teleports do
  @moduledoc """
  Teleports in the owning connection (VMC-053b). Motion stops, flight
  continues and dead players stay where they are. A command's pose may say
  more (VMC-060a, `TeleportCommand.performTeleport`): `relative`, the axes and
  turns written with `~`, whose motion and view the client keeps; and `look`,
  where it then faces, `{rotation, shown}` as `/rotate` has it. A fall goes on
  through such a teleport, as in vanilla: it still hurts where it ends.
  """
  alias Valimc.Player.{Gliding, Motion, Movement, Packets, PlayerList}

  # Another dimension's pose travels there (VMC-026b): vanilla's cross-level
  # `teleportTo` arrives at rest and starts no portal cooldown.
  def apply(%{life_stage: :alive} = state, %{dimension: dimension} = pose)
      when dimension != state.player.dimension do
    state = state |> Valimc.Player.Camera.clear() |> Valimc.Player.Sleep.stop(true)

    Valimc.Player.Travel.request(state, %{
      dimension: dimension,
      x: pose.x * 1.0,
      y: pose.y * 1.0,
      z: pose.z * 1.0,
      yaw: pose.yaw * 1.0,
      pitch: pose.pitch * 1.0,
      velocity: {0.0, 0.0, 0.0},
      portal: false
    })
  end

  def apply(%{life_stage: :alive} = state, pose) do
    # A teleported sleeper gets up first (`ServerPlayer.teleportTo`, VMC-040a).
    state = state |> Valimc.Player.Camera.clear() |> Valimc.Player.Sleep.stop(true)
    from = state.player
    relative = pose[:relative]

    player =
      Map.merge(state.player, %{
        x: pose.x * 1.0,
        y: pose.y * 1.0,
        z: pose.z * 1.0,
        yaw: pose.yaw * 1.0,
        pitch: pose.pitch * 1.0
      })

    state =
      if relative,
        do: Movement.relocate(state, player, true, {:by, from, relative}),
        else: Movement.relocate(state, player)

    motion = if relative, do: moving(state.player, from, relative.axes), else: state.player.motion
    player = %{state.player | motion: Motion.flight(motion, player.abilities.flying)}
    look(%{state | player: player}, pose[:look])
  end

  def apply(state, _pose), do: state

  # What is left of its motion: that along the relative axes, up and down only
  # for who glides.
  defp moving(player, from, {rx, ry, rz}) do
    {vx, vy, vz} = from.motion.velocity
    along = &if(&1, do: &2, else: 0.0)
    velocity = {along.(rx, vx), along.(ry and Gliding.gliding?(from), vy), along.(rz, vz)}
    %{player.motion | velocity: velocity, fall_distance: from.motion.fall_distance}
  end

  defp look(state, nil) do
    PlayerList.update(state.connection, state.player)
    state
  end

  defp look(state, %{rotation: {yaw, pitch}, shown: shown}) do
    state = %{state | player: %{state.player | yaw: yaw * 1.0, pitch: pitch * 1.0}}
    PlayerList.update(state.connection, state.player)
    Valimc.Protocol.Codec.send_packets(state, [Packets.turn(shown)])
    state
  end
end
