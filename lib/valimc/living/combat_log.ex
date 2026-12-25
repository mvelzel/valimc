defmodule Valimc.Living.CombatLog do
  @moduledoc """
  What lately hurt a player, and the death message it makes
  (`CombatTracker`, VMC-097i): who knocked it off a height, from what it
  fell, whose blow finished it and whom it fled. The log lives in the
  player's session and is forgotten five seconds after the last hurt, fifteen
  in a fight.

  Vanilla's own `CombatTracker` checks the messages (stage `combat_log`).

  An entry is `%{source, damage, fall, place, by, tick}`: the damage type,
  what it took, how far the player had fallen, where it climbed last
  (`place/1`, `:water` or nil) and the attacker `%{name, weapon, living,
  player}` or nil. Names are text tags.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Living.DamageSource
  alias Valimc.Protocol.{ItemData, ServerText}

  defstruct entries: [], last: 0, hurt: false, fight: false

  @rest 100
  @fight 300
  # How long an attacker is credited with what the player runs into.
  @credit 100
  @far 5.0
  @endless 3.4028234663852886e38
  # `DeathMessageType.FALL_VARIANTS`.
  tagged(trapdoors(tags), do: MapSet.new(ids(tags, "block", "trapdoors")))

  @doc "`recordDamage` at `tick` of an `entry` to a player who was `alive`."
  def record(log, tick, alive, entry) do
    log = recheck(log, tick, alive)

    %{
      log
      | entries: [Map.put(entry, :tick, tick) | log.entries],
        last: tick,
        hurt: true,
        fight: log.fight or (alive and living?(entry.by))
    }
  end

  @doc "`recheckStatus`."
  def recheck(%__MODULE__{hurt: true} = log, tick, alive) do
    rest = if log.fight, do: @fight, else: @rest
    if not alive or tick - log.last > rest, do: %__MODULE__{}, else: log
  end

  def recheck(log, _tick, _alive), do: log

  defp living?(%{living: true}), do: true
  defp living?(_by), do: false

  @doc "`FallLocation.blockToFallLocation` of the block `state` last climbed."
  def place(state) do
    id = Blocks.block_id(state)

    case Blocks.name(id) do
      "ladder" -> :ladder
      "vine" -> :vines
      name when name in ["weeping_vines", "weeping_vines_plant"] -> :weeping_vines
      name when name in ["twisting_vines", "twisting_vines_plant"] -> :twisting_vines
      "scaffolding" -> :scaffolding
      _ -> if MapSet.member?(trapdoors(), id), do: :ladder, else: :other_climbable
    end
  end

  @doc """
  `getDeathMessage` of the player `name` (a text tag): `credit` is whom
  `getKillCredit` names, or nil for the log's own (`credit/2`).
  """
  def message(log, name, credit \\ nil)

  def message(%__MODULE__{entries: []}, name, _credit),
    do: translated("death.attack.generic", [name])

  def message(%__MODULE__{entries: [blow | _] = entries}, name, credit) do
    kind = DamageSource.death_message_kind(blow.source)
    knocked = if kind == :fall_variants, do: significant(Enum.reverse(entries))

    cond do
      knocked != nil ->
        fell(knocked, name, blow.by)

      kind == :intentional_game_design ->
        DamageSource.death_message(name, blow.source)

      blow.by != nil ->
        DamageSource.killer_message(name, blow.source, blow.by.name, blow.by[:weapon])

      credit != nil ->
        translated(key(blow.source) <> ".player", [name, credit])

      true ->
        translated(key(blow.source), [name])
    end
  end

  defp key(source), do: "death.attack." <> DamageSource.message_id(source)

  @doc """
  Whom `getKillCredit` names at `tick`: the player who hurt this one last in
  five seconds, else the last mob, by its name.
  """
  def credit(%__MODULE__{entries: entries}, tick) do
    recent = Enum.filter(entries, &(living?(&1.by) and tick - &1.tick <= @credit))
    found = Enum.find(recent, & &1.by[:player]) || List.first(recent)
    found && found.by.name
  end

  # `getMostSignificantFall` of `entries`, oldest first.
  defp significant(entries) do
    {found, best, other, worst, _} =
      Enum.reduce(entries, {nil, 0.0, nil, 0.0, nil}, fn entry,
                                                         {found, best, other, worst, before} ->
        endless = DamageSource.is?(entry.source, :always_most_significant_fall)
        far = if endless, do: @endless, else: entry.fall

        {found, best} =
          if (endless or DamageSource.is?(entry.source, :is_fall)) and far > 0.0 and
               (found == nil or far > best),
             do: {before || entry, far},
             else: {found, best}

        {other, worst} =
          if entry.place != nil and (other == nil or entry.damage > worst),
            do: {entry, entry.damage},
            else: {other, worst}

        {found, best, other, worst, entry}
      end)

    cond do
      best > @far and found != nil -> found
      worst > @far -> other
      true -> nil
    end
  end

  # `getFallMessage`.
  defp fell(knocked, name, killer) do
    {attacker, killer} = {causing(knocked.by), causing(killer)}

    cond do
      DamageSource.is?(knocked.source, :is_fall) or
          DamageSource.is?(knocked.source, :always_most_significant_fall) ->
        translated("death.fell.accident.#{knocked.place || :generic}", [name])

      attacker != nil and attacker.name != (killer && killer.name) ->
        assisted("death.fell.assist", name, attacker)

      killer != nil ->
        assisted("death.fell.finish", name, killer)

      true ->
        translated("death.fell.killer", [name])
    end
  end

  defp assisted(key, name, by) do
    case ItemData.named_display(by[:weapon]) do
      nil ->
        translated(key, [name, by.name])

      # An item's hover is server text.
      item ->
        %ServerText{tag: translated(key <> ".item", [name, by.name, item])}
    end
  end

  # `DamageSource.getEntity`: an arrow nobody shot names only itself.
  defp causing(%{living: true} = by), do: by
  defp causing(_by), do: nil

  defp translated(key, names),
    do: {:compound, %{"translate" => {:string, key}, "with" => NBT.list(names)}}
end
