defmodule Valimc.Living.Damage do
  @moduledoc """
  Damage to a living entity after its hurt window (vanilla
  `LivingEntity.hurtServer` and `actuallyHurt`): invulnerability, enchantment
  and Fire Resistance immunity, armor wear, armor and toughness, Resistance,
  enchantment protection, absorption, then health. Every decision asks the
  damage source's tags. Pure: the owner commits, replicates and runs death.
  """
  alias Valimc.Data.Float32
  alias Valimc.Living.{Armor, DamageSource, Enchant, Health}
  alias Valimc.Data.EffectTypes
  @float_max 3.4028234663852886e38
  @resistance EffectTypes.id("resistance")
  @fire_resistance EffectTypes.id("fire_resistance")

  @doc """
  Resolve a selected hit (`Health.hurt_window/3`) of `source` on `living`
  (health, absorption and effects) wearing `equipment`. Options: `:effects`
  for the defenses (default the living's), `:invulnerable`, `:immune` (a
  caller's own immunity, such as a player's flight against falls),
  `:infinite` (no armor wear), `:parties` (whom the hit is between, as
  enchantments ask it: a `Living.Enchant` context) and `:armor` (`%{armor, toughness}`, the
  wearer's attribute values; by default the equipment's stock armor). Returns `:ignored`, `:immune` or `{:ok, %{living,
  equipment, broken, exhaustion, shares}}`; `exhaustion` is the food a player
  spends, or nil when no damage got through absorption, and `shares` what
  Resistance and absorption took and what was left for health.
  """
  def resolve(living, equipment, selected, source, opts \\ [])

  # `/kill` (vanilla `genericKill`): bypasses invulnerability, armour, effects
  # and absorption with Float.MAX_VALUE damage; exhaustion is zero.
  def resolve(living, equipment, selected, :generic_kill, _opts) do
    if living.health.value <= 0 or not selected.accepted do
      :ignored
    else
      {:ok, health} = Health.reduce(selected.state, @float_max)

      {:ok,
       %{
         living: Map.merge(living, %{health: health, absorption: 0.0}),
         equipment: equipment,
         broken: [],
         exhaustion: nil,
         shares: %{resisted: 0.0, absorbed: 0.0, taken: @float_max}
       }}
    end
  end

  def resolve(living, equipment, selected, source, opts) do
    invulnerable = Keyword.get(opts, :invulnerable, false)
    parties = Keyword.get(opts, :parties, %{})

    cond do
      living.health.value <= 0 or not selected.accepted ->
        :ignored

      Keyword.get(opts, :immune, false) or
        (invulnerable and not DamageSource.is?(source, :bypasses_invulnerability)) or
        enchantment_immune?(equipment, source, parties) or status_immune?(living.effects, source) ->
        :immune

      true ->
        {:ok, equipment, broken} =
          if DamageSource.wears_armor?(source),
            do:
              Armor.wear(equipment, source, selected.damage, Keyword.get(opts, :infinite, false)),
            else: {:ok, equipment, []}

        effects = Keyword.get(opts, :effects, living.effects)

        {:ok, damage, resisted} =
          shares(
            equipment,
            source,
            selected.damage,
            effects,
            Keyword.get_lazy(opts, :armor, fn -> own(equipment, opts) end),
            parties
          )

        {:ok, absorbed} =
          Health.spend_absorption(Map.get(living, :absorption, 0.0), damage)

        {:ok, health} = Health.reduce(selected.state, absorbed.damage)

        {:ok,
         %{
           living: Map.merge(living, %{health: health, absorption: absorbed.pool}),
           equipment: equipment,
           broken: broken,
           exhaustion: if(absorbed.damage > 0, do: DamageSource.exhaustion(source)),
           shares: %{
             resisted: resisted,
             absorbed: Float32.round(damage - absorbed.damage),
             taken: absorbed.damage
           }
         }}
    end
  end

  @doc """
  Defenses after the hurt window, in vanilla's order: armor and toughness unless
  the source bypasses armor, then (`getDamageAfterMagicAbsorb`) Resistance and
  enchantment protection unless bypassed. Wear belongs to the caller.
  """
  def protect(equipment, source, amount, effects \\ %{}, armor \\ nil) do
    with {:ok, damage, _resisted} <- shares(equipment, source, amount, effects, armor, %{}),
         do: {:ok, damage}
  end

  # The armor of one with attributes of its own, else worked out where it is needed.
  defp own(equipment, opts) do
    own = Keyword.get(opts, :own, %{})
    if own != %{}, do: Armor.attributes(equipment, own)
  end

  # The damage left, and what Resistance took.
  defp shares(equipment, source, amount, effects, armor, parties)
       when is_map(equipment) and is_number(amount) and amount >= 0 and amount <= @float_max do
    if DamageSource.known?(source) do
      armored =
        if DamageSource.wears_armor?(source) do
          attributes = armor || Armor.attributes(equipment)
          {:ok, damage} = armor_absorb(amount, attributes.armor, attributes.toughness)
          damage
        else
          Float32.round(amount)
        end

      if DamageSource.is?(source, :bypasses_effects) do
        {:ok, armored, 0.0}
      else
        with {:ok, left} <- resistance(armored, source, effects) do
          resisted = Float32.round(armored - left)

          if left <= 0 or DamageSource.is?(source, :bypasses_enchantments) do
            {:ok, left, resisted}
          else
            fraction = Float32.round(points(equipment, source, parties) / 25.0)
            {:ok, Float32.round(left * Float32.round(1.0 - fraction)), resisted}
          end
        end
      end
    else
      {:error, :invalid_damage_protection}
    end
  end

  defp shares(_, _, _, _, _, _), do: {:error, :invalid_damage_protection}

  @doc "Enchantment protection points of the equipment against `source`."
  def protection(equipment, source, parties \\ %{}),
    do: Enchant.protection(Armor.enchantments(equipment), hit(source, parties))

  # What of them counts (`CombatRules.getDamageAfterMagicAbsorb`).
  defp points(equipment, source, parties),
    do: equipment |> protection(source, parties) |> max(0.0) |> min(20.0)

  defp hit(source, parties), do: Map.put_new(parties, :damage, {DamageSource.id(source), false})

  @doc "Native armor and toughness reduction, without weapon-dependent effects."
  def armor_absorb(amount, armor, toughness)
      when is_number(amount) and amount >= 0 and amount <= @float_max and
             is_number(armor) and armor >= 0 and armor <= 30 and
             is_number(toughness) and toughness >= 0 and toughness <= 20 do
    amount = Float32.round(amount)
    armor = Float32.round(armor)
    divisor = Float32.round(2.0 + Float32.round(Float32.round(toughness) / 4.0))

    effective =
      min(
        20.0,
        max(
          Float32.round(armor * Float32.round(0.2)),
          Float32.round(armor - Float32.round(amount / divisor))
        )
      )

    {:ok, Float32.round(amount * Float32.round(1.0 - Float32.round(effective / 25.0)))}
  end

  def armor_absorb(_, _, _), do: {:error, :invalid_armor_damage}

  @doc "Resistance's reduction by the active amplifier, before enchantments."
  def resistance(amount, source, effects)
      when is_number(amount) and amount >= 0 and amount <= @float_max do
    if DamageSource.known?(source) and Valimc.Living.Effects.valid?(effects) do
      amount = Float32.round(amount)

      case effects[@resistance] do
        nil ->
          {:ok, amount}

        [{_, amplifier, _, _, _} | _] ->
          bypass =
            DamageSource.is?(source, :bypasses_effects) or
              DamageSource.is?(source, :bypasses_resistance)

          {:ok, if(bypass, do: amount, else: resist(amount, amplifier))}
      end
    else
      {:error, :invalid_resistance_damage}
    end
  end

  def resistance(_, _, _), do: {:error, :invalid_resistance_damage}

  defp resist(_amount, amplifier) when amplifier >= 4, do: 0.0

  defp resist(amount, amplifier) do
    factor = 25 - (amplifier + 1) * 5

    case <<amount * factor::float-32>> do
      <<0x7F800000::32>> ->
        # Native overflows to +infinity. Saturate its lethal magnitude for bounded
        # health arithmetic; finite native results keep their exact bits.
        @float_max

      <<product::float-32>> ->
        max(0.0, Float32.round(product / 25.0))
    end
  end

  @doc """
  Fire Resistance immunity: vanilla's `hasEffect` tests map presence (a
  zero-duration entry counts until the effect clock removes it) for `is_fire`
  sources; amplifier and suppressed rungs do not matter.
  """
  def status_immune?(effects, source) when is_map(effects),
    do: Map.has_key?(effects, @fire_resistance) and DamageSource.is?(source, :is_fire)

  @doc "Whether equipment enchantments make the wearer immune to `source` (Frost Walker and hot floors)."
  def enchantment_immune?(equipment, source, parties \\ %{}),
    do: Enchant.immune?(Armor.enchantments(equipment), hit(source, parties))

  @doc "Below-world damage at height `y` in a dimension whose floor is `minimum`."
  def void(y, minimum)
      when is_number(y) and abs(y) <= 1_000_000 and is_integer(minimum) and
             abs(minimum) <= 1_000_000,
      do: if(y < minimum - 64, do: 4.0, else: 0.0)
end
