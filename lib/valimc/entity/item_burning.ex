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

  What is heard of it (VMC-097j): `:hiss` as the blocks or the rain put it out
  (`playEntityOnFireExtinguishedSound`, once a second at most, of a minecart once), `:sizzle` for each hurt of lava
  (`lavaHurt`), `:scorch` for the one that took the last of it.
  """
  alias Valimc.Data.Float32
  alias Valimc.Living.Burning
  @quiet 20

  @doc """
  `{motion, dead, on_fire, doused, sounds}` for `motion` (health and fire ticks) after one
  tick: `immune` to fire, `lava` whether it began the tick in lava, `fires`
  its move's contacts (`%{immediate, steps}` as the kernel reports them),
  `rain` a function telling whether it stands in rain where its move ended
  (`isInRain`, asked only of one still burning). `on_fire` is the shared
  flag `baseTick` sets for clients (`setSharedFlagOnFire`): burning after
  its countdown, before the block effects. `doused` are the cells of powder
  snow or a cauldron that put it out (VMC-005f).
  """
  def tick(motion, immune, lava, fires, rain, spared \\ false),
    do: burn(motion, immune, lava, [fires], rain, if(spared, do: nil, else: &hurt/3))

  @doc """
  `tick/5` for whatever `hurt.(state, damage, source)` hurts (`{state, gone}`;
  the source `:cactus`, or a fire or lava), with
  the contacts of each pass over the blocks it met (a boat makes two). A nil
  `hurt` is one nothing here hurts (`Invulnerable`): it burns all the same.
  Powder snow that a pass `melts` the next does not meet.
  """
  def burn(state, immune, lava, passes, rain, hurt, melts \\ true) do
    {:ok, burned} = Burning.tick(state.fire_ticks, immune, lava)
    state = calm(state)
    acc = take({%{state | fire_ticks: burned.ticks}, false, []}, burned.damage, :on_fire, hurt)

    # One gone in `baseTick` skips the block effects (`isAffectedByBlocks`).
    {state, gone, met} =
      Enum.reduce(passes, acc, &pass(left(&1, &2, melts), &2, immune, rain, hurt))

    {doused, sounds} = met |> Enum.reverse() |> Enum.split_with(&is_tuple/1)
    {state, gone, burned.on_fire, doused, sounds}
  end

  @doc """
  Only the contacts of one pass, for what no fire hurts (a projectile):
  `{fire ticks, doused}`, `steps` those of its way (`Burning.plan/1`).
  """
  def lit(ticks, steps, immune, rain) do
    {%{fire_ticks: ticks}, _gone, met} =
      pass(%{immediate: [], steps: steps}, {%{fire_ticks: ticks}, false, []}, immune, rain, fn
        state, _damage, _source -> {state, false}
      end)

    {ticks, met |> Enum.filter(&is_tuple/1) |> Enum.reverse()}
  end

  @doc """
  Only the contacts of `burn/6`, for a minecart, which has no `baseTick`:
  `{state, gone, met}`, the sounds and the cells that put it out, after those
  `met` before.
  """
  def contacts(state, passes, rain, hurt, melts, met \\ []) do
    {state, gone, met} =
      Enum.reduce(
        passes,
        {state, false, Enum.reverse(met)},
        &pass(left(&1, &2, melts), &2, false, rain, hurt)
      )

    {state, gone, Enum.reverse(met)}
  end

  # A pass's contacts without the powder snow that earlier ones melted.
  defp left(fires, {_state, _gone, met}, melts) do
    if melts and Enum.any?(met, &is_tuple/1) do
      gone = for {_, _, _} = cell <- met, do: {:powder_snow, cell}
      %{fires | steps: Enum.map(fires.steps, &(&1 -- gone))}
    else
      fires
    end
  end

  # What a pass met: the cells that put it out, and what is heard of it.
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

    settled = settle(after_effects, state, immune)

    if state.fire_ticks > 0 and after_effects.fire_ticks <= 0 and quiet(state) == 0,
      do: {Map.put(settled, :quiet, @quiet), gone, [:hiss | doused]},
      else: {settled, gone, doused}
  end

  # `extinguishSoundCooldown`: ticks until its hiss is heard again (not saved).
  defp quiet(state), do: Map.get(state, :quiet, 0)

  defp calm(state) do
    case quiet(state) do
      0 -> state
      ticks -> Map.put(state, :quiet, ticks - 1)
    end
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

  # A gone vehicle still sizzles in the pass that broke it
  # (`VehicleEntity.hurtServer`: true once removed); a gone entity's later
  # hurts miss it otherwise (`isInvulnerableToBase`).
  defp apply_contact(:lava_hurt, {%{hurt_dir: _} = state, true, met}, _immune, _hurt),
    do: {state, true, [:sizzle | met]}

  defp apply_contact(_operation, {_state, true, _doused} = gone, _immune, _hurt), do: gone

  defp apply_contact(:fire_ignite, {state, gone, doused}, false, _hurt) do
    {:ok, ignition} = Burning.entity_fire(state.fire_ticks, false, 1.0)
    {%{state | fire_ticks: ignition.ticks}, gone, doused}
  end

  defp apply_contact(:lava_ignite, {state, gone, doused}, false, _hurt) do
    {:ok, ignition} = Burning.lava(state.fire_ticks, false, 1.0)
    {%{state | fire_ticks: ignition.ticks}, gone, doused}
  end

  defp apply_contact(:lava_hurt, acc, _immune, nil), do: acc

  defp apply_contact(:lava_hurt, acc, false, hurt) do
    {state, gone, met} = take(acc, 4.0, :lava, hurt)
    {state, gone, [if(gone, do: :scorch, else: :sizzle) | met]}
  end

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
  defp take({state, gone, doused}, damage, source, hurt) when damage > 0 and hurt != nil do
    {state, dead} = hurt.(state, damage, source)
    {state, gone or dead, doused}
  end

  defp take(acc, _damage, _source, _hurt), do: acc
end
