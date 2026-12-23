defmodule Valimc.Player.Noise do
  @moduledoc """
  The game events a player makes (VMC-051e): `Valimc.World.GameEvents` with
  the player as their source, and those of its own movement (`moved/3`,
  `Entity.applyMovementEmissionAndPlaySound`): its steps and strokes, its
  landings and splashes. A player far from any listener is not followed.
  """
  import Bitwise, only: [&&&: 2]
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.{Footsteps, GameEvents, View}

  # The armour's slots in `Valimc.Player.Equipment`.
  @armour 2..5

  @doc "The player as the source of a game event."
  def source(player),
    do: %{
      uuid: player.uuid,
      kind: "minecraft:player",
      id: player.entity_id,
      player: player.uuid,
      spectator: player.game_mode.current == :spectator,
      # `isSteppingCarefully`: `isShiftKeyDown`.
      careful: sneaking?(player),
      dampens: false
    }

  defp sneaking?(%{input: %{shared_flags: flags}}), do: (flags &&& 2) != 0
  defp sneaking?(_), do: false

  @doc "The game event `event` where the player stands."
  def make(player, event, block \\ nil),
    do: GameEvents.emit(event, {player.x, player.y, player.z}, fn -> source(player) end, block)

  @doc """
  The player after a move it was granted, from where it stood `before`: what
  the move sounded like to a listener near.
  """
  def moved(player, before) do
    if GameEvents.near?({player.x, player.y, player.z}) and
         player.game_mode.current != :spectator,
       do: heard(player, before),
       else: player
  end

  defp heard(player, before) do
    view = View.new(player.dimension)
    at = {player.x, player.y, player.z}
    wet = Footsteps.wet?(view, at)
    from = {before.x, before.y, before.z}
    # The first move near a listener finds the player as it is.
    strides = Map.get(player, :strides) || Footsteps.new(from, wet)
    strides = %{strides | at: from, fall: before.motion.fall_distance}
    ground = player.motion.on_ground
    flying = player.abilities.flying

    {strides, events} =
      Footsteps.stride(strides, %{
        to: at,
        ground: ground and not flying,
        block: Footsteps.block(view, at, 0.6),
        wet: wet,
        swimming: player.pose == :swimming,
        crouching: player.pose == :crouching,
        # `Player.getMovementEmission`: a flying or sneaking player makes no step.
        quiet: flying or (ground and sneaking?(player))
      })

    for {event, block} <- events, do: make(player, event, block)
    Map.put(player, :strides, strides)
  end

  @doc "One tick of the session's player on what it stands on (`Block.stepOn` of sculk)."
  def tick(%{life_stage: :alive, player: %{motion: %{on_ground: true}} = player} = state) do
    if player.game_mode.current != :spectator,
      do: step_on(player)

    state
  end

  def tick(state), do: state

  defp step_on(player) do
    at = {player.x, player.y, player.z}
    GameEvents.step_on(Footsteps.under(at), fn -> source(player) end, at)
  end

  @doc "The game event `event` at the centre of the block at `position`."
  def make_at(player, event, position, block \\ nil),
    do: GameEvents.emit_at(event, position, fn -> source(player) end, block)

  @doc "The game event `event` of the player at `at`, a place of its own."
  def make_near(player, event, at, block \\ nil),
    do: GameEvents.emit(event, at, fn -> source(player) end, block)

  @doc """
  A use of the held stack begins or ends (`ItemStack.causeUseVibration`),
  unless the item's `use_effects` keep it quiet, as a spear's do.
  """
  def use_item(player, stack, event) do
    with true <- GameEvents.near?({player.x, player.y, player.z}),
         false <- quiet?(stack),
         do: make(player, event)

    :ok
  end

  defp quiet?(nil), do: true

  defp quiet?(stack) do
    case ItemStack.component(stack, "minecraft:use_effects") do
      %{"interact_vibrations" => false} -> true
      %{interact_vibrations: false} -> true
      _ -> false
    end
  end

  @doc "The equipment went from `before` to `now`: armour put on and taken off."
  def equipped(player, before, now) do
    for slot <- @armour,
        not same?(before[slot], now[slot]),
        do: make(player, if(now[slot] != nil, do: :equip, else: :unequip))

    :ok
  end

  defp same?(nil, nil), do: true
  defp same?(nil, _), do: false
  defp same?(_, nil), do: false
  defp same?(a, b), do: ItemStack.same_item?(a, b)

  @doc """
  The player died: the nearest catalyst takes the experience it would have
  left (`ServerPlayer.die`), of which `keep` leaves none. Whether one did.
  """
  def died(player, keep) do
    at = {player.x, player.y, player.z}
    make(player, :entity_die)

    case GameEvents.catalyst(at) do
      nil ->
        false

      taker ->
        charge = if keep, do: 0, else: min(player.progression.experience.level * 7, 100)

        GameEvents.charge(
          taker,
          {floor(player.x), floor(player.y + 0.5), floor(player.z)},
          charge
        )

        true
    end
  end
end
