defmodule Valimc.Entity.ItemBurning do
  @moduledoc """
  Fire and lava for a dropped item or experience orb (VMC-034n4d), after its
  kernel tick: `Entity.baseTick`'s burning (a second's damage unless in
  lava, counting down; a fire-immune item stops burning), then the contacts
  of its move in order (`Burning.plan/1`): cactus, fire's ignition and
  damage, lava's ignition and 4 damage, water putting it out, rain putting
  it out (VMC-034n4e), a counter not burning reset to 0. Damage comes
  off its health as `ItemEntity.hurtServer` and `ExperienceOrb.hurtServer`
  take it (an integer, truncated); at 0 or below it is gone and later hurts
  miss it. Fire-immune items (netherite) take no fire damage.
  """
  alias Valimc.Data.Float32
  alias Valimc.Living.Burning

  @doc """
  `{motion, dead, on_fire, doused}` for `motion` (health and fire ticks) after one
  tick: `immune` to fire, `lava` whether it began the tick in lava, `fires`
  its move's contacts (`%{immediate, steps}` as the kernel reports them),
  `rain` a function telling whether it stands in rain where its move ended
  (`isInRain`, asked only of one still burning). `on_fire` is the shared
  flag `baseTick` sets for clients (`setSharedFlagOnFire`): burning after
  its countdown, before the block effects. `doused` are the cells of powder
  snow or a cauldron that put it out (VMC-005f).
  """
  def tick(motion, immune, lava, fires, rain),
    do: burn(motion, immune, lava, [fires], rain, &hurt/3)

  @doc """
  `tick/5` for whatever `hurt.(state, damage, source)` hurts (`{state, gone}`;
  the source `:cactus`, or a fire or lava), with
  the contacts of each pass over the blocks it met (a boat makes two).
  """
  def burn(state, immune, lava, passes, rain, hurt) do
    {:ok, burned} = Burning.tick(state.fire_ticks, immune, lava)
    acc = take({%{state | fire_ticks: burned.ticks}, false, []}, burned.damage, :on_fire, hurt)

    # One gone in `baseTick` skips the block effects (`isAffectedByBlocks`).
    {state, gone, doused} = Enum.reduce(passes, acc, &pass(&1, &2, immune, rain, hurt))
    {state, gone, burned.on_fire, Enum.reverse(doused)}
  end

  @doc """
  Only the contacts of one pass, for what no fire hurts (a projectile):
  `{fire ticks, doused}`, `steps` those of its way (`Burning.plan/1`).
  """
  def lit(ticks, steps, immune, rain) do
    {%{fire_ticks: ticks}, _gone, doused} =
      pass(%{immediate: [], steps: steps}, {%{fire_ticks: ticks}, false, []}, immune, rain, fn
        state, _damage, _source -> {state, false}
      end)

    {ticks, Enum.reverse(doused)}
  end

  @doc "Only the contacts of `burn/6`, for a minecart: it has no `baseTick`."
  def contacts(state, passes, rain, hurt) do
    {state, gone, _doused} =
      Enum.reduce(passes, {state, false, []}, &pass(&1, &2, false, rain, hurt))

    {state, gone}
  end

  defp pass(_fires, {_state, true, _doused} = gone, _immune, _rain, _hurt), do: gone

  defp pass(fires, {state, false, _doused} = acc, immune, rain, hurt) do
    immediate = for {:cactus, amount} <- fires.immediate, do: {:damage, :cactus, amount}

    operations =
      case Burning.plan(fires.steps) do
        {:ok, operations} -> operations
        _ -> []
      end

    {after_effects, gone, doused} =
      Enum.reduce(immediate ++ operations, acc, &apply_contact(&1, &2, immune, hurt))

    # Rain puts out what still burns once the effects are applied, even
    # one they just destroyed.
    after_effects =
      if after_effects.fire_ticks > 0 and rain.(),
        do: %{after_effects | fire_ticks: 0},
        else: after_effects

    {settle(after_effects, state, immune), gone, doused}
  end

  @doc """
  `hurtServer`'s damage to an item's or orb's `motion`: `{motion, gone}`,
  its health less `damage` as a float, truncated; gone at 0 or below.
  """
  def hurt(motion, damage, source \\ nil)
  def hurt(%{spared: ticks} = motion, _damage, _source) when ticks > 0, do: {motion, false}

  def hurt(motion, damage, _source) do
    health = trunc(Float32.round(motion.health - damage))
    {%{motion | health: health}, health <= 0}
  end

  defp settle(state, before, immune),
    do: %{state | fire_ticks: Burning.settle(state.fire_ticks, before.fire_ticks, immune)}

  # A gone entity's later hurts miss it (`isInvulnerableToBase`: removed).
  defp apply_contact(_operation, {_state, true, _doused} = gone, _immune, _hurt), do: gone

  defp apply_contact(:fire_ignite, {state, gone, doused}, false, _hurt) do
    {:ok, ignition} = Burning.entity_fire(state.fire_ticks, false, 1.0)
    {%{state | fire_ticks: ignition.ticks}, gone, doused}
  end

  defp apply_contact(:lava_ignite, {state, gone, doused}, false, _hurt) do
    {:ok, ignition} = Burning.lava(state.fire_ticks, false, 1.0)
    {%{state | fire_ticks: ignition.ticks}, gone, doused}
  end

  defp apply_contact(:lava_hurt, acc, false, hurt), do: take(acc, 4.0, :lava, hurt)

  defp apply_contact({:damage, :cactus, amount}, acc, _immune, hurt),
    do: take(acc, amount, :cactus, hurt)

  defp apply_contact({:damage, fire, amount}, acc, false, hurt),
    do: take(acc, amount, fire, hurt)

  defp apply_contact({:douse, cell}, {%{fire_ticks: ticks} = state, gone, doused}, false, _hurt)
       when ticks > 0,
       do: {state, gone, [cell | doused]}

  defp apply_contact(:extinguish, {state, gone, doused}, _immune, _hurt) do
    {:ok, ticks} = Burning.clear(state.fire_ticks)
    {%{state | fire_ticks: ticks}, gone, doused}
  end

  defp apply_contact(_operation, acc, _immune, _hurt), do: acc

  # `hurtServer`: any hurt that leaves 0 or less discards it.
  defp take({state, gone, doused}, damage, source, hurt) when damage > 0 do
    {state, dead} = hurt.(state, damage, source)
    {state, gone or dead, doused}
  end

  defp take(acc, _damage, _source, _hurt), do: acc
end
