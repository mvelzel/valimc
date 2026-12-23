defmodule Valimc.Player.Fights do
  @moduledoc """
  Whom a player fights, which its tame animals join in (VMC-043g): who last
  hurt it (`getLastHurtByMob`), by what (`getLastDamageSource`) and what it
  last hurt (`getLastHurtMob`), each with its game tick. The session keeps
  them beside its state, not saved; `Player.Host.sensed/1` shows them to the
  mobs of its group. An entity is `{:player | :mob, uuid}`.
  """
  alias Valimc.Living.DamageSource
  alias Valimc.World.GameTick

  # `LivingEntity.baseTick` and `getLastDamageSource(100)`.
  @memory 100
  @none %{hurt_by: nil, source: nil, hurt: nil}

  @doc "Another entity's `hit` landed on the player; `took`: it did damage."
  def struck(state, %{attacker: %{uuid: _} = attacker, source: source}, took) do
    now = GameTick.current()
    fights = of(state)

    fights =
      if DamageSource.is?(source, :no_anger),
        do: fights,
        else: %{fights | hurt_by: {ref(attacker), now}}

    avenged = not DamageSource.is?(source, :no_wolf_retaliation)
    Map.put(state, :fights, if(took, do: %{fights | source: {avenged, now}}, else: fights))
  end

  def struck(state, _hit, _took), do: state

  @doc "The player hurt the entity of `view`, or `ref`."
  def dealt(state, %{kind: :player, uuid: uuid}), do: dealt(state, {:player, uuid})
  def dealt(state, %{uuid: uuid}), do: dealt(state, {:mob, uuid})

  def dealt(state, {_, _} = ref),
    do: Map.put(state, :fights, %{of(state) | hurt: {ref, GameTick.current()}})

  @doc "What mobs sense of them: `%{hurt_by, avenged, hurt}`, or nil without any."
  def sensed(%{fights: fights}) do
    now = GameTick.current()
    recent = fn at -> now - at <= @memory end

    hurt_by =
      with {_, at} = by <- fights.hurt_by, true <- recent.(at) do
        by
      else
        _ -> nil
      end

    avenged = match?({true, _}, fights.source) and recent.(elem(fights.source, 1))
    %{hurt_by: hurt_by, avenged: avenged, hurt: fights.hurt}
  end

  def sensed(_session), do: nil

  defp of(state), do: Map.get(state, :fights, @none)

  defp ref(%{player: true, uuid: uuid}), do: {:player, uuid}
  defp ref(%{uuid: uuid}), do: {:mob, uuid}
end
