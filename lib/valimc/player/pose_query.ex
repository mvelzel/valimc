defmodule Valimc.Player.PoseQuery do
  @moduledoc """
  A resting player's pose, fluids, powder snow and server tick in one
  physics-kernel call (VMC-077l2), sampled synchronously by its connection on
  its tick; burning, air and rain are applied here as for a move.
  """
  import Bitwise
  alias Valimc.Living.Air
  alias Valimc.Data.PlayerPose
  alias Valimc.Player.{Kinetics, Motion, MotionQuery}
  alias Valimc.World.{RainQuery, View}

  @doc """
  What `current?/2` compares: the player as it is sampled and the solid
  entities around it. What of the player counts is told apart only then: a
  moving player is sampled again every tick without asking.
  """
  def checked(player), do: {player, Valimc.World.EntityColliders.signature(player)}

  @doc "Whether a sample of `player` would find what the one of `checked/1` did."
  def current?({old, stamps}, player) do
    (old === player or signature(old) == signature(player)) and
      stamps == Valimc.World.EntityColliders.signature(player)
  end

  defp signature(player) do
    {player.x, player.y, player.z, Map.get(player, :pose, :standing),
     (player.input.shared_flags &&& 2) != 0, player.abilities.flying,
     player.game_mode.current == :spectator, Motion.distance(player), Kinetics.signature(player)}
  end

  @doc """
  The pose and observations of `player` where it stands, sampled now over
  the published snapshots (or a supplied `view`).
  """
  def run(player, view \\ nil) do
    body = Kinetics.player(player)

    with {:ok, query} <- Kinetics.player_query(body, nil),
         true <- Kinetics.bounded?(player, query) or {:error, :pose_query_limit},
         view = view || View.load(View.new(), query),
         {:ok, entities} <- Kinetics.colliders(view, query, player),
         {:ok, r} <- Kinetics.player_rest(view, query, body, entities),
         {:ok, tick} <- MotionQuery.kinetics(r.tick),
         {:ok, rain} <- RainQuery.sample({player.x, player.y, player.z}, r.top, view, player) do
      {:ok,
       %{
         pose: PlayerPose.from_id(r.pose),
         swimming: r.swimming,
         powder_snow: r.powder_snow,
         submerged: Air.submerged?(r.eye_water, r.eye_state),
         eye_water: r.eye_water,
         kinetics: Map.put(tick, :rain, rain),
         ticked: Map.merge(%Motion{}, r.ticked),
         sources: View.owners(view)
       }}
    end
  end
end
