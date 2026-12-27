defmodule Valimc.Player.MotionQuery do
  @moduledoc """
  One move packet's validation and observations in one physics-kernel call
  (VMC-077l2), run synchronously by the player's connection over published
  snapshots: the collision with step-up, vanilla's "moved wrongly" and
  new-collision rules, the pose, fluids, powder snow, landing, exhaustion and
  the server's own tick. The living rules stay here: burning plans from the
  tick's contacts, landing damage from the landing block, air from the eye's
  block and rain from the column. Only the connection applies the result.
  """
  import Bitwise
  alias Valimc.Living.{Air, Burning}
  alias Valimc.Data.PlayerPose
  alias Valimc.Living.Landing
  alias Valimc.Player.{Kinetics, Motion}
  alias Valimc.World.{RainQuery, View}

  @doc """
  Validate a move of `player` to `target` (`%{x, y, z}`) with packet `flags`,
  over the published snapshots (or a supplied `view`).
  """
  def run(player, target, flags \\ 0, view \\ nil) do
    # The kernel refuses a box past its `QUERY_CELLS`: only a forged packet's
    # cost; the speed check bounds a vanilla client's move first.
    body = Kinetics.player(player)

    with {:ok, query} <- Kinetics.player_query(body, target, flags),
         view = view || View.load(View.new(), query),
         {:ok, entities} <- Kinetics.colliders(view, query, player),
         {:ok, r} <- Kinetics.player_move(view, query, body, target, flags, entities),
         {:ok, tick} <- kinetics(r.tick),
         {:ok, rain} <- RainQuery.sample({target.x, target.y, target.z}, r.top, view, player),
         {:ok, landing} <- landing(r.landing, player) do
      {:ok,
       %{
         accepted: r.accepted,
         accepted_unchecked: r.accepted_unchecked,
         pose: PlayerPose.from_id(r.pose),
         swimming: r.swimming,
         moved: r.moved,
         powder_snow: r.powder_snow,
         submerged: Air.submerged?(r.eye_water, r.eye_state),
         eye_water: r.eye_water,
         exhaustion: r.exhaustion,
         jumped: r.jumped,
         travelled: r.travelled,
         kinetics: %{packet: r.packet, tick: Map.put(tick, :rain, rain)},
         landing: landing,
         landed: landed(r),
         motion: Map.merge(%Motion{}, r.motion),
         ticked: Map.merge(%Motion{}, r.ticked),
         sources: View.owners(view),
         # The world as the move saw it, for what else reads it there.
         view: view
       }}
    end
  end

  @doc false
  # A tick's kinetics with its contacts as the burning rules order them:
  # immediate damage first, then the planned fire and fluid operations.
  def kinetics(%{fire_contacts: fires} = tick) do
    with {:ok, operations} <- Burning.plan(fires.steps) do
      immediate =
        for {source, amount} <- fires.immediate do
          if source == :wither_rose, do: {:wither, trunc(amount)}, else: {:damage, source, amount}
        end

      contacts = %{
        operations: immediate ++ operations,
        active: fires.active,
        snow: for(step <- fires.steps, {:powder_snow, cell} <- step, do: cell)
      }

      {:ok, %{tick | fire_contacts: contacts}}
    end
  end

  # The landing block, distance and cell (farmland's trampling, VMC-039a).
  defp landed(%{landing: {state, distance}, landing_pos: cell}) when cell != nil,
    do: {state, distance, cell}

  defp landed(_), do: nil

  defp landing(nil, _player), do: {:ok, nil}

  defp landing({state, distance}, player),
    do: Landing.call(state, distance, (player.input.shared_flags &&& 2) != 0)
end
