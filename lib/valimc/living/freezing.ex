defmodule Valimc.Living.Freezing do
  @moduledoc """
  A living entity's freezing (vanilla `Entity.ticksFrozen` and powder snow's
  cold damage) and the Freezing effect: contact comes from complete body
  samples, the counter advances on the owner's admitted clock, and a due hit is
  consumed against a fresh sample and current gear.
  """
  alias Valimc.Data.Float32
  alias Valimc.Living.Armor
  defstruct powder_snow: false, frozen_ticks: 0, damage_phase: 0, damage_due: false, chill: false

  def valid_ticks?(value), do: is_integer(value) and value in 0..140
  def active?(%__MODULE__{} = env), do: env.powder_snow or env.chill or env.frozen_ticks > 0

  @doc "A tick of the Freezing effect (`FreezingMobEffect`), which the tick's body sample counts."
  def chill(%__MODULE__{} = env), do: %{env | chill: true}

  @doc "What a hit takes (`LivingEntity.aiStep`): half as much again with the effect."
  def damage(true), do: 1.5
  def damage(false), do: 1.0

  @doc "Advance only on the player's admitted clock; delayed geometry retains at most one consequence."
  def tick(%__MODULE__{} = env, true) do
    phase = rem(env.damage_phase + 1, 40)
    %{env | damage_phase: phase, damage_due: env.damage_due or phase == 0}
  end

  def tick(%__MODULE__{} = env, false),
    do: %{env | damage_phase: 0, damage_due: false, chill: false}

  @doc "Consume against a fresh body sample and current gear; body clock phase is deliberately unsaved."
  def consume_damage(%__MODULE__{damage_due: false} = env, _allowed), do: {false, env}

  def consume_damage(%__MODULE__{} = env, allowed) when is_boolean(allowed),
    do: {env.frozen_ticks >= 140 and allowed, %{env | damage_due: false}}

  def freeze_effect(ticks, allowed) when ticks in 0..140 and is_boolean(allowed),
    do: if(allowed, do: min(140, ticks + 1), else: ticks)

  @doc """
  What the cold takes off a body's movement speed
  (`updateFrozenEffectMovementSpeedPenalty`): up to 0.05 when frozen through.
  """
  def modifiers(%__MODULE__{frozen_ticks: ticks}) when ticks > 0 do
    frozen = Float32.round(min(ticks, 140) / 140)
    [{"minecraft:powder_snow", Float32.round(Float32.round(-0.05) * frozen), 0}]
  end

  def modifiers(%__MODULE__{}), do: []

  @doc "Whether a player can freeze: not a spectator nor burning, and wearing nothing that keeps it warm."
  def can_freeze?(spectator, burning, equipment)
      when is_boolean(spectator) and is_boolean(burning),
      do: not spectator and not burning and not Armor.freeze_immune?(equipment)

  @doc """
  The body as sampled: in powder snow (`powder`), with the Freezing effect
  (`effect`) and able to freeze (`allowed`). On a `due` tick each of the
  effect and the snow freezes it one tick further; without either it thaws by two.
  """
  def observe(%__MODULE__{} = env, powder, _effect, false, _allowed),
    do: %{env | powder_snow: powder}

  def observe(%__MODULE__{} = env, powder, effect, true, allowed) do
    ticks = if env.chill, do: freeze_effect(env.frozen_ticks, allowed), else: env.frozen_ticks
    ticks = if powder, do: freeze_effect(ticks, allowed), else: ticks
    ticks = if allowed and (powder or effect), do: ticks, else: max(0, ticks - 2)
    %{env | powder_snow: powder, frozen_ticks: ticks, chill: false}
  end
end
