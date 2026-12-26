defmodule Valimc.Living do
  @moduledoc """
  The state every living entity has (vanilla `LivingEntity`): health and its
  hurt timers, golden-heart absorption, status effects, burning, air and
  freezing. Players hold it as one field; mobs will too. The rules are in
  `Valimc.Living.*` (health, damage and its sources, effects, attributes, armor,
  air, burning, freezing); owners commit and replicate their outcomes.
  """
  alias Valimc.Data.{EffectTypes, HostileFacts}
  alias Valimc.Living.{Air, Attributes, Burning, Effects, Freezing, Health, OwnAttributes}

  defstruct health: %Health{},
            # Transient admission time for dragon wing contacts (lastHurtByMobTimestamp).
            last_mob_hurt: nil,
            # The last living entity and player that hurt it, each with the game
            # tick (`lastHurtByMob`, `lastHurtByPlayer`), not saved.
            hurt_by: nil,
            hurt_by_player: nil,
            absorption: 0.0,
            effects: %{},
            # A player's own base values and modifiers (VMC-053q6); a mob's are in
            # its `Mob.attributes`.
            attributes: %{},
            # What a player's items and their enchantments add to its attributes,
            # `%{name => [modifier]}` (`Valimc.Player.OwnAttributes.refresh/1`), not saved.
            worn: %{},
            # Which piece gave what of it, `%{slot => {stack, [{name, modifier}]}}`.
            worn_by: %{},
            fire_ticks: 0,
            air_supply: 300,
            freezing: %Freezing{}

  @type t :: %__MODULE__{}

  def valid?(%__MODULE__{} = living),
    do:
      Health.valid?(living.health) and Health.valid_absorption?(living.absorption) and
        Effects.valid?(living.effects) and OwnAttributes.valid?(living.attributes) and
        Burning.valid?(living.fire_ticks) and
        Air.valid?(living.air_supply) and Freezing.valid_ticks?(living.freezing.frozen_ticks)

  def valid?(_), do: false

  @doc "A player's own attributes with what it wears, as `OwnAttributes.merge/4` takes them."
  def attributes(%{worn: worn, attributes: own}) when worn != %{},
    do: OwnAttributes.with_worn(own, worn)

  def attributes(%{attributes: own}), do: own

  @doc "Effect `id` begins, changes or ends: its modifiers are its own again, whatever a command did to them."
  def renewed(%__MODULE__{attributes: own} = living, _id) when own == %{}, do: living

  def renewed(%__MODULE__{} = living, id) do
    given =
      for {name, modifier, _, _} <- HostileFacts.effect_modifiers(EffectTypes.name(id), 0),
          do: {name, modifier}

    %{living | attributes: OwnAttributes.renew(living.attributes, given)}
  end

  @doc """
  The living state saved in a player file: health, absorption, effects, its
  own attributes, fire, air and frozen ticks, each optional in older files;
  health is clamped to the maximum its effects and attributes give, and
  absorption is as it was: vanilla lowers it only when its maximum changes.
  """
  def restore(saved) do
    effects = Map.get(saved, :effects, %{})
    attributes = Map.get(saved, :attributes, %{})

    with true <- Effects.valid?(effects) || {:error, :invalid_effects},
         maximum = Attributes.max_health(effects, attributes),
         {:ok, health} <- Health.restore(Map.get(saved, :health), maximum),
         {:ok, absorption} <-
           Health.set_absorption(Map.get(saved, :absorption, 0.0), Attributes.max_absorption()) do
      {:ok,
       %__MODULE__{
         health: health,
         effects: effects,
         attributes: attributes,
         absorption: absorption,
         fire_ticks: Map.get(saved, :fire_ticks, 0),
         air_supply: Map.get(saved, :air_supply, Air.maximum()),
         freezing: %Freezing{frozen_ticks: Map.get(saved, :frozen_ticks, 0)}
       }}
    end
  end

  @doc "The fields `restore/1` reads, as a player file stores them."
  def saved(%__MODULE__{} = living) do
    {:ok, health} = Health.saved(living.health)

    %{
      health: health,
      absorption: living.absorption,
      effects: living.effects,
      attributes: OwnAttributes.saved(living.attributes),
      fire_ticks: living.fire_ticks,
      air_supply: living.air_supply,
      frozen_ticks: living.freezing.frozen_ticks
    }
  end

  @doc "Advance hurt timers and the freezing clock on the owner's admitted tick."
  def tick(%__MODULE__{} = living, alive),
    do: %{
      living
      | health: Health.tick(living.health),
        freezing: Freezing.tick(living.freezing, alive)
    }

  @doc "At death: burning stops (a cooldown is kept) and the freezing clock resets."
  def die(%__MODULE__{} = living),
    do: %{
      living
      | fire_ticks: min(0, living.fire_ticks),
        freezing: Freezing.tick(living.freezing, false)
    }

  @doc """
  A respawned body: full health without effects (no Health Boost); of what it
  had only the base values of its attributes carry over (the next tick adds what it still wears).
  """
  def respawn(%__MODULE__{} = living) do
    attributes = OwnAttributes.bases(living.attributes)
    maximum = Attributes.max_health(%{}, attributes)

    %__MODULE__{
      health: %Health{value: maximum, maximum: maximum},
      attributes: attributes
    }
  end

  @doc "Whether something about the body needs the per-tick environment sample."
  def environment_active?(%__MODULE__{} = living),
    do:
      Freezing.active?(living.freezing) or living.fire_ticks > 0 or
        living.air_supply < Air.maximum()
end
