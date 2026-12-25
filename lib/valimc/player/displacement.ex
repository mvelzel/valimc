defmodule Valimc.Player.Displacement do
  @moduledoc "An opening lid's external move of the hosted player, predicted alike by the client."
  alias Valimc.Data.Box
  alias Valimc.Physics.Kernel
  alias Valimc.Player.{Motion, PlayerList}
  alias Valimc.World.{Clock, EntityColliders, View}

  # Nothing moves a passenger but its vehicle (VMC-046a2).
  def push(%{player: %{vehicle: %{}}} = state, _area, _delta), do: state

  def push(
        %{phase: :play, life_stage: :alive, teleport_pending: false, player: player} = state,
        area,
        delta
      ) do
    with false <- player.game_mode.current == :spectator,
         {:ok, %{box: {x0, y0, _, x1, y1, _} = box}} <-
           Valimc.Living.PlayerBody.geometry(player),
         true <- Box.intersects?(box, area),
         view = View.new(player.dimension),
         {:ok, boxes} <- EntityColliders.collect(view, query(box), player.entity_id),
         motion = player.motion,
         body = input(player, {(x1 - x0) / 2, y1 - y0}),
         {:ok, {{x, y, z}, velocity, on_ground}} <-
           Kernel.displace(
             view,
             body,
             delta,
             boxes,
             Clock.border_snapshot(player.dimension),
             false
           ) do
      player = %{
        player
        | x: x,
          y: y,
          z: z,
          motion: Motion.moved(motion, velocity, on_ground)
      }

      PlayerList.update(state.connection, player)
      %{state | player: player}
    else
      _ -> state
    end
  end

  def push(state, _area, _delta), do: state

  @doc "A hosted player's shared external-move body, with native simulation and bounce policy."
  def input(player, size) do
    motion = player.motion
    suppress = Bitwise.band(player.input.shared_flags, 2) != 0

    has = Valimc.Player.Kinetics.attributes(player)
    drag = Valimc.Data.Float32.round(1.0 - 0.02 * has.air_drag_modifier)

    {{player.x, player.y, player.z}, size, motion.velocity,
     {motion.on_ground, has.step_height, true, false},
     {has.bounciness, suppress, true, has.gravity, max(drag, 0.0)}}
  end

  defp query({a, b, c, d, e, f}), do: {a - 2.0, b - 2.0, c - 2.0, d + 2.0, e + 2.0, f + 2.0}
end
