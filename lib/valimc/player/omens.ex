defmodule Valimc.Player.Omens do
  @moduledoc """
  Bad Omen and Raid Omen on a player (VMC-044e2, vanilla's `BadOmenMobEffect`
  and `RaidOmenMobEffect`), run in its effect tick
  (`Valimc.Player.Vitals.tick_effects/1`).

  - **Bad Omen** acts every tick: a player not a spectator, not on
    peaceful, standing in a village (`sectionsToVillage` at most 1) where no
    raid is or the raid's omen level is below 5 gets Raid Omen for 600 ticks
    at Bad Omen's amplifier, keeps its block as `raid_omen_position` and
    loses Bad Omen. The village and raid reads are its group's (`village/2`).
    When Raid Omen is new, vanilla's effect loop stops on the map's change
    (a `ConcurrentModificationException` it catches), so Bad Omen stays,
    unticked, and goes the next tick (`bad_omen/2`).
  - **Raid Omen** acts on its last tick: with a position kept,
    `createOrExtendRaid` there in the player's current dimension, then the
    position clears and the effect ends (`expired/3`).

  Where the raid is made: when the position's section is one of the
  player's group, inline (`Valimc.World.Region.raid_omen_here/4`), the
  player's and the sections' changes in one group frame. Otherwise the
  player's file takes an outgoing omen intent (`{sequence, dimension,
  position, amplifier, spectator}`) and, once that frame is durable, a
  session job delivers it to the section's group, admitting the section with
  a timed `raid_omen` ticket (`Valimc.World.Region.apply_raid_omen/2`). The
  receiver applies it once per sequence (`Valimc.Txn.Receipts`) and answers
  when its receipt is durable; the intent clears on that answer. An intent
  in a player's file goes again after a restart, its duplicate answered
  from the receipt. Intents go one at a time, in sequence order.
  """
  require Logger
  alias Valimc.Data.{EffectTypes, Grid}
  alias Valimc.Living.Effects
  alias Valimc.Player.{Host, Jobs, Vitals}
  alias Valimc.World.{Pois, Raids, Region}

  @bad_omen EffectTypes.id("bad_omen")
  @raid_omen EffectTypes.id("raid_omen")
  @trial_omen EffectTypes.id("trial_omen")
  @omen_ticks 600
  @max_level 5
  # Intents a player may keep waiting (one Raid Omen lasts 600 ticks).
  @max_outgoing 16
  @retry_ticks 100
  @delivery_ms 30_000
  @bound 30_000_000

  @doc "A new player's omen ledger: the last sequence and the intents waiting."
  def ledger, do: %{sequence: 0, outgoing: []}

  @doc "Whether `position` is what `raid_omen_position` may hold."
  def valid_position?(nil), do: true

  def valid_position?({x, y, z}) when is_integer(x) and is_integer(y) and is_integer(z),
    do: abs(x) <= @bound and abs(z) <= @bound and abs(y) <= 1_000_000

  def valid_position?(_), do: false

  @doc "Whether `ledger` is what a player's file may hold."
  def valid_ledger?(%{sequence: sequence, outgoing: outgoing})
      when is_integer(sequence) and sequence >= 0 and is_list(outgoing) and
             length(outgoing) <= @max_outgoing do
    Enum.all?(outgoing, fn
      %{
        sequence: s,
        dimension: dimension,
        position: position,
        amplifier: amplifier,
        spectator: spectator
      } ->
        is_integer(s) and s in 1..sequence and
          dimension in [:overworld, :the_nether, :the_end] and position != nil and
          valid_position?(position) and is_integer(amplifier) and amplifier in 0..255 and
          is_boolean(spectator)

      _ ->
        false
    end)
  end

  def valid_ledger?(_), do: false

  ## Trials

  @doc """
  A trial spawner that saw the player's Bad Omen turned it, at `amplifier`,
  into Trial Omen (VMC-034u, `transformBadOmenIntoTrialOmen`): a quarter of an
  hour for each level.
  """
  def trial(state, amplifier) do
    rung = {18_000 * (amplifier + 1), 0, false, true, true}

    with {:ok, _, state} <- Vitals.apply_effect(state, @bad_omen, :remove),
         {:ok, _, state} <- Vitals.apply_effect(state, @trial_omen, [rung]),
         do: state,
         else: (_ -> state)
  end

  ## The effect tick

  @doc """
  Bad Omen's tick on the effects before they tick (`effects`), reading the
  world through `reads` (`reads/1`'s by default): `{state, effects, held,
  events, added}`. `effects` is what ticks, `held` what is
  put back untouched after the tick, `events` the effect events this step
  raised (before the tick's) and `added` a Raid Omen rung to add after the
  tick (`Valimc.Player.Vitals.apply_effect/3`), or nil.
  """
  def bad_omen(state, effects, reads \\ nil)

  def bad_omen(
        state,
        %{@bad_omen => [{ticks, amplifier, _, _, _} | _] = instance} = effects,
        reads
      )
      when ticks != 0 do
    if omen_ready?(state, reads || reads(state)) do
      rung = {@omen_ticks, amplifier, false, true, true}
      state = put_position(state, block(state.player))
      rest = Map.delete(effects, @bad_omen)

      case Map.fetch(effects, @raid_omen) do
        :error ->
          # A new Raid Omen changes the map vanilla iterates: its loop ends
          # there, Bad Omen unticked; it goes the next tick.
          {state, rest, %{@bad_omen => instance}, [], rung}

        {:ok, _} ->
          {:ok, next, changed} = Effects.add(rest, @raid_omen, [rung])

          update =
            if changed, do: [{:update, @raid_omen, hd(next[@raid_omen]), false}], else: []

          {state, next, %{}, update ++ [{:remove, @bad_omen}], nil}
      end
    else
      {state, effects, %{}, [], nil}
    end
  end

  def bad_omen(state, effects, _reads), do: {state, effects, %{}, [], nil}

  @doc """
  Raid Omen's last tick (`ticked`, the effects as they ticked; `after`,
  after the tick): with a position kept and the player not a spectator,
  the raid is made or raised there (`act.(state, position, amplifier)`,
  by default in the group or by intent) and the position clears. `{state,
  remove}`: `remove` when a hidden rung outlived it (vanilla ends the
  whole effect).
  """
  def expired(state, ticked, after_tick, act \\ &act/3) do
    case ticked do
      %{@raid_omen => [{1, amplifier, _, _, _} | _]} ->
        position = Map.get(state.player, :raid_omen_position)

        if position != nil and not spectator?(state) do
          state = put_position(state, nil)
          {act.(state, position, amplifier), Map.has_key?(after_tick, @raid_omen)}
        else
          {state, false}
        end

      _ ->
        {state, false}
    end
  end

  @doc "Raid Omen's effect id."
  def raid_omen, do: @raid_omen

  # `BadOmenMobEffect.applyEffectTick`'s test, over what it reads of the
  # world (`reads/1`).
  defp omen_ready?(state, reads) do
    not spectator?(state) and reads.difficulty != 0 and
      case reads.village.(block(state.player)) do
        {:ok, {true, level}} -> level == nil or level < @max_level
        _ -> false
      end
  end

  @doc """
  What Bad Omen reads of the world: `%{difficulty: level, village: fn pos
  -> {:ok, {village?, raid omen level or nil}} | :none end}`, the clock's
  difficulty and the player's group (`village/2`).
  """
  def reads(state),
    do: %{
      difficulty: elem(Valimc.World.Clock.difficulty(), 0).level,
      village: &village(state, &1)
    }

  @doc """
  What Bad Omen reads of the player's group at block `pos`: `{:ok,
  {village?, omen level of the raid there or nil}}`, or `:none` outside a
  session callback.
  """
  def village(state, pos) do
    dimension = state.player.dimension

    Host.inline(fn group ->
      if group.dimension == dimension do
        resources = for {_, s} <- group.sections, do: s.resource
        world = Raids.world(dimension, resources)
        village = Pois.sections_to_village(world, Pois.section(pos)) <= 1
        raids = for r <- resources, {_, record} <- r.raids, do: record
        raid = Raids.raid_at(raids, pos)
        {{village, raid && raid.omen_level}, group}
      else
        {{false, nil}, group}
      end
    end)
  end

  defp spectator?(state), do: state.player.game_mode.current == :spectator

  defp block(player), do: {floor(player.x), floor(player.y), floor(player.z)}

  defp put_position(state, position),
    do: %{state | player: Map.put(state.player, :raid_omen_position, position)}

  ## Where the raid is made

  # `createOrExtendRaid` at `position` in the player's current dimension:
  # inline when the group holds it, else by intent.
  defp act(state, position, amplifier) do
    dimension = state.player.dimension

    case Host.inline(&Region.raid_omen_here(&1, dimension, position, amplifier)) do
      {:ok, :elsewhere} ->
        intent(state, dimension, position, amplifier)

      {:ok, {:ok, raid}} ->
        Raids.triggered(raid, state.player.uuid)
        state

      {:ok, _} ->
        state

      :none ->
        intent(state, dimension, position, amplifier)
    end
  end

  defp intent(state, dimension, position, amplifier) do
    %{sequence: sequence, outgoing: outgoing} = ledger_of(state)
    sequence = sequence + 1

    intent = %{
      sequence: sequence,
      dimension: dimension,
      position: position,
      amplifier: amplifier,
      spectator: false
    }

    outgoing =
      if length(outgoing) >= @max_outgoing do
        Logger.warning("Raid Omen intents full; the oldest is dropped")
        tl(outgoing)
      else
        outgoing
      end

    put_ledger(state, %{sequence: sequence, outgoing: outgoing ++ [intent]})
  end

  defp ledger_of(state), do: Map.get(state.player, :raid_omen, ledger())

  defp put_ledger(state, ledger),
    do: %{state | player: Map.put(state.player, :raid_omen, ledger)}

  ## Delivery

  @doc """
  The player's tick (VMC-044e2): its first waiting intent goes out once the
  frame that holds it is durable and no delivery runs.
  """
  def tick(%{player: %{raid_omen: %{outgoing: [intent | _]}}} = state) do
    now = state.simulation_clock.tick

    cond do
      Jobs.active?(state.jobs, :raid_omen) ->
        state

      Map.get(state, :raid_omen_retry, 0) > now ->
        state

      true ->
        state = mark(state)
        if durable?(state), do: start(state, intent), else: state
    end
  end

  def tick(state), do: state

  # The storage sequence of the frame that cut the intents' record, once it
  # is cut (its frame is at most the storage's last).
  defp mark(%{storage: %{base: base} = storage, player: %{raid_omen: ledger}} = state)
       when base != nil do
    case state do
      %{raid_omen_mark: {^ledger, _}} ->
        state

      _ ->
        if Map.get(storage.committed, {:player, :raid_omen}) == ledger,
          do: Map.put(state, :raid_omen_mark, {ledger, storage.seq}),
          else: Map.delete(state, :raid_omen_mark)
    end
  end

  defp mark(state), do: state

  # Every frame up to the one that cut the intents is durable (a player
  # without a world path has nothing to wait for).
  defp durable?(%{storage: %{base: base}}) when base == nil, do: true

  defp durable?(%{storage: storage, raid_omen_mark: {_, mark}}),
    do: Enum.all?(Map.keys(storage.in_flight), &(&1 > mark))

  defp durable?(%{storage: _}), do: false
  defp durable?(_), do: true

  defp start(state, intent) do
    uuid = state.player.uuid

    task =
      Task.Supervisor.async_nolink(Valimc.TransferWorkers, fn -> deliver(uuid, intent) end)

    {jobs, _} =
      Jobs.track(state.jobs, :raid_omen, task,
        timeout: @delivery_ms,
        data: %{sequence: intent.sequence}
      )

    %{state | jobs: jobs}
  end

  @doc """
  Deliver `intent` of player `uuid` to its section's group, admitting the
  section first: `{:ok, :applied | :rejected}` or `{:error, reason}`.
  """
  def deliver(uuid, %{dimension: dimension, position: {x, _, z}} = intent) do
    chunk = Grid.chunk_key(x, z)
    key = Grid.section(dimension, chunk)
    {_, plain} = Grid.split_section(key)

    with {:ok, owner} <- Valimc.World.owner(key) do
      Region.ticket(owner, plain, :raid_omen, [chunk])
      Region.apply_raid_omen(owner, Map.put(intent, :source, uuid))
    end
  catch
    :exit, _ -> {:error, :raid_omen_uncertain}
  end

  @doc """
  A delivery's answer for the intent of `sequence`: a durable receipt (or
  one that can never apply: stale or conflicting) clears it; anything else
  tries again later.
  """
  def delivered(state, sequence, result) do
    case {ledger_of(state), result} do
      {%{outgoing: [%{sequence: ^sequence} | rest]} = ledger, {:ok, _}} ->
        put_ledger(state, %{ledger | outgoing: rest})

      {%{outgoing: [%{sequence: ^sequence} | rest]} = ledger, {:error, reason}}
      when reason in [:stale_raid_omen, :raid_omen_conflict, :invalid_raid_omen] ->
        Logger.warning("Raid Omen #{sequence} dropped: #{inspect(reason)}")
        put_ledger(state, %{ledger | outgoing: rest})

      _ ->
        retry(state)
    end
  end

  @doc "A delivery failed or timed out: it goes again a few seconds later."
  def retry(state),
    do: Map.put(state, :raid_omen_retry, state.simulation_clock.tick + @retry_ticks)
end
