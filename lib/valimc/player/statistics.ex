defmodule Valimc.Player.Statistics do
  @moduledoc """
  What a player did, counted (VMC-052a): vanilla's `ServerStatsCounter`.

  `award/3` counts for a player from anywhere in a group: its session, a
  section's rules, a mob's death. It adds to a map in the group's own memory
  (its process dictionary), so an event costs no message and no process is
  asked. A hosted player takes what gathered for it in its own tick
  (`settle/1`); what gathered for a player another group hosts goes there at
  the end of the group's tick, one message a player (`away/1`). An offline
  player's is lost: nothing it did can still count.

  The counts are the session's `:statistics`, `%{type id => %{value id =>
  count}}`, durable with the player (`Valimc.Player.State`), and what every
  tick counts is beside them until something else counts: `:statistics_ticks`,
  so many ticks that count the same (`counts/1` adds them). A statistic an
  objective counts goes on to the scoreboard (`Scoreboard.Feed`).
  """
  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.Statistics
  alias Valimc.World.Scoreboard
  alias Valimc.World.Scoreboard.{Feed, Names}

  @gathered __MODULE__
  @max 2_147_483_647
  @min -2_147_483_648
  # `Entity.isShiftKeyDown`, bit 1 of the shared flags.
  @shift 2

  @doc """
  Count `statistic` (`:bell_ring`, `{:used, item}`, `Valimc.Protocol.Statistics`)
  for the player `uuid`; nothing happens without one (nil).
  """
  def award(uuid, statistic, count \\ 1)
  def award(nil, _statistic, _count), do: :ok
  def award(uuid, statistic, count), do: gather(uuid, Statistics.key(statistic), {:add, count})

  @doc "The player's `statistic` starts over (`resetStat`)."
  def reset(nil, _statistic), do: :ok
  def reset(uuid, statistic), do: gather(uuid, Statistics.key(statistic), {:set, 0})

  @doc "The session's player used `item` (a stack or an item's id)."
  def used(state, %{item_id: item}), do: used(state, item)
  def used(%{player: %{uuid: uuid}}, item), do: award(uuid, {:used, item})

  @doc "The player's `stack` broke; nil: it did not."
  def broke(_state, nil), do: :ok
  def broke(%{player: %{uuid: uuid}}, %{item_id: item}), do: award(uuid, {:broken, item})

  # What opening a block's menu counts.
  @opened %{
            "chest" => :open_chest,
            "ender_chest" => :open_enderchest,
            "trapped_chest" => :trigger_trapped_chest,
            "barrel" => :open_barrel,
            "hopper" => :inspect_hopper,
            "dropper" => :inspect_dropper,
            "dispenser" => :inspect_dispenser,
            "crafting_table" => :interact_with_crafting_table,
            "furnace" => :interact_with_furnace,
            "smoker" => :interact_with_smoker,
            "blast_furnace" => :interact_with_blast_furnace,
            "brewing_stand" => :interact_with_brewingstand,
            "lectern" => :interact_with_lectern,
            "anvil" => :interact_with_anvil,
            "chipped_anvil" => :interact_with_anvil,
            "damaged_anvil" => :interact_with_anvil,
            "grindstone" => :interact_with_grindstone,
            "smithing_table" => :interact_with_smithing_table,
            "cartography_table" => :interact_with_cartography_table,
            "loom" => :interact_with_loom,
            "stonecutter" => :interact_with_stonecutter,
            "beacon" => :interact_with_beacon
          }
          |> Map.new(fn {name, statistic} -> {Blocks.id(name), statistic} end)
          |> Map.merge(
            for id <- 0..(Blocks.block_count() - 1),
                {suffix, statistic} <- [
                  {"copper_chest", :open_chest},
                  {"shulker_box", :open_shulker_box}
                ],
                String.ends_with?(Blocks.name(id), suffix),
                into: %{},
                do: {id, statistic}
          )

  @doc "The custom statistic that opening `block`'s menu counts, or nil."
  def opened(block), do: @opened[block]

  @doc "The session's player opened the menu of `block` (its id); a spectator's look is none."
  def opened(%{player: player}, block) do
    if (statistic = opened(block)) && player.game_mode.current != :spectator,
      do: award(player.uuid, statistic),
      else: :ok
  end

  @doc "The player threw `stacks` from its hand (`ServerPlayer.drop`, `thrownFromHand`)."
  def threw(state, stacks) do
    for %{item_id: item, count: count} <- stacks do
      award(state.player.uuid, {:dropped, item}, count)
      award(state.player.uuid, :drop)
    end

    :ok
  end

  @doc "The player crafted, cooked, smithed or bought `count` of `item`."
  def crafted(state, item, count) when count > 0,
    do: award(state.player.uuid, {:crafted, item}, count)

  def crafted(_state, _item, _count), do: :ok

  @doc """
  A click in the player's own menu or a crafting table's, which leaves
  `inventory` and throws `drops`. A taken result was crafted as far as it
  reached the player or its throw (`ResultSlot`); what of a shift-click did
  not fit, and what the inputs leave behind, falls without counting.
  """
  def clicked(state, %{slot: 0} = click, inventory, drops) do
    result = Inventory.crafting_result(state.inventory)

    if result != nil and click.action == :pickup do
      # On the cursor, or in the bundle there.
      if Inventory.grid(inventory) != Inventory.grid(state.inventory),
        do: crafted(state, result.item_id, result.count)
    end

    if result != nil and click.action not in [:clone, :pickup] do
      thrown =
        if click.action == :throw,
          do: Enum.filter(drops, &(&1.item_id == result.item_id)),
          else: []

      taken(state, result.item_id, inventory, thrown)
      threw(state, thrown)
    end

    :ok
  end

  def clicked(state, _click, _inventory, drops), do: threw(state, drops)

  @doc """
  A merchant's `result` taken by a click that leaves `inventory` and throws
  `drops`; one swapped into the hotbar does not count (`MerchantResultSlot`).
  """
  def bought(_state, _result, %{action: :swap}, _inventory, _drops), do: :ok

  def bought(state, %{item_id: item}, _click, inventory, drops),
    do: taken(state, item, inventory, drops)

  defp taken(state, item, inventory, thrown) do
    count = held(inventory, item) - held(state.inventory, item) + total(thrown)
    crafted(state, item, count)
  end

  # How much of `item` is in the cursor and the inventory, without the grid.
  defp held(inventory, item) do
    stacks = [inventory.carried | Enum.map(5..45, &Inventory.get(inventory, &1))]
    stacks |> Enum.filter(&(&1 != nil and &1.item_id == item)) |> total()
  end

  defp total(stacks), do: stacks |> Enum.map(& &1.count) |> Enum.sum()

  @doc "The damage a player took, and what Resistance and absorption spared it."
  def damaged(uuid, %{resisted: resisted, absorbed: absorbed, taken: taken}) do
    points(uuid, :damage_resisted, resisted)
    points(uuid, :damage_absorbed, absorbed)
    points(uuid, :damage_taken, taken)
  end

  @doc "What a mob's Resistance and absorption spared it of a player's `hit`."
  def spared(%{attacker: %{player: true, uuid: uuid}}, %{spared: {resisted, absorbed}}) do
    points(uuid, :damage_dealt_resisted, resisted)
    points(uuid, :damage_dealt_absorbed, absorbed)
  end

  def spared(_hit, _outcome), do: :ok

  @doc "Damage in tenths of a health point; none, or one without a measure, does not count."
  def points(uuid, statistic, damage) do
    if damage > 0.0 and damage < 3.4028235e37,
      do: award(uuid, statistic, tenths(damage)),
      else: :ok
  end

  # `Math.round(damage * 10.0F)`.
  defp tenths(damage), do: floor(Valimc.Data.Float32.round(damage * 10.0) + 0.5)

  defp gather(uuid, key, change) do
    gathered = Process.get(@gathered, %{})
    changes = Map.get(gathered, uuid, %{})
    changes = Map.update(changes, key, change, &fold(&1, change))
    Process.put(@gathered, Map.put(gathered, uuid, changes))
    :ok
  end

  defp fold({kind, old}, {:add, count}), do: {kind, old + count}
  defp fold(_old, set), do: set

  @doc "What gathered here for the session's player counts now."
  def settle(%{player: %{uuid: uuid}} = state) do
    case Process.get(@gathered) do
      %{^uuid => changes} = gathered ->
        Process.put(@gathered, Map.delete(gathered, uuid))
        apply_changes(state, changes)

      _ ->
        state
    end
  end

  @doc "Changes another group gathered for the session's player."
  def apply_changes(state, changes) do
    objectives = Scoreboard.statistics()

    counts =
      Enum.reduce(changes, counts(state), fn {{type, id} = key, change}, counts ->
        if criterion = objectives[key], do: score(state.player, criterion, change)
        values = Map.get(counts, type, %{})
        Map.put(counts, type, Map.put(values, id, changed(values, id, change)))
      end)

    state |> Map.put(:statistics, counts) |> Map.put(:statistics_ticks, nil)
  end

  defp changed(values, id, {:add, count}), do: min(Map.get(values, id, 0) + count, @max)
  defp changed(_values, _id, {:set, count}), do: min(count, @max)

  defp score(player, criterion, {kind, count}) do
    holder = Names.player_holder(player.name, player.uuid)

    if kind == :add,
      do: Feed.add(criterion, holder, count),
      else: Feed.set(criterion, holder, count)
  end

  @doc """
  Take what gathered here for players this group does not host
  (`hosted?.(uuid)`), `%{uuid => changes}`; a hosted player's next tick
  takes its own.
  """
  def away(hosted?) do
    gathered = Process.get(@gathered, %{})
    {here, away} = Map.split_with(gathered, fn {uuid, _} -> hosted?.(uuid) end)
    if away != %{}, do: Process.put(@gathered, here)
    away
  end

  # What a player's own tick counts (`Player.tick`): time played and passed,
  # and since its last death and rest, and its time sneaking.
  @ticks for name <- [:play_time, :total_world_time], do: Statistics.key(name)
  @alive Statistics.key(:time_since_death)
  @awake Statistics.key(:time_since_rest)
  @sneaking Statistics.key(:sneak_time)
  @custom elem(@alive, 0)

  @doc "A tick of the session's player, and what gathered for it since the last."
  def tick(%{player: player} = state) do
    import Bitwise
    state = settle(state)
    keys = if state.life_stage == :alive, do: [@alive | @ticks], else: @ticks
    keys = if Map.get(player, :sleeping), do: keys, else: [@awake | keys]
    keys = if (player.input.shared_flags &&& @shift) != 0, do: [@sneaking | keys], else: keys

    if Scoreboard.statistics() == %{} do
      case state do
        %{statistics_ticks: {^keys, ticks}} ->
          %{state | statistics_ticks: {keys, ticks + 1}}

        _ ->
          state
          |> Map.put(:statistics, counts(state))
          |> Map.put(:statistics_ticks, {keys, 1})
      end
    else
      apply_changes(state, Map.new(keys, &{&1, {:add, 1}}))
    end
  end

  @doc "A session's count of `statistic`."
  def get(state, statistic) do
    {type, id} = key = Statistics.key(statistic)
    count = state |> Map.get(:statistics) |> Kernel.||(%{}) |> count(type, id)

    case state do
      %{statistics_ticks: {keys, ticks}} ->
        if key in keys, do: min(count + ticks, @max), else: count

      _ ->
        count
    end
  end

  @doc "The counts of a session or a saved state."
  def counts(%{statistics_ticks: {keys, ticks}} = state) do
    counts = Map.get(state, :statistics) || %{}

    custom =
      Enum.reduce(keys, Map.get(counts, @custom, %{}), fn {_, id}, custom ->
        Map.put(custom, id, changed(custom, id, {:add, ticks}))
      end)

    Map.put(counts, @custom, custom)
  end

  def counts(state), do: Map.get(state, :statistics) || %{}

  defp count(counts, type, id), do: counts |> Map.get(type, %{}) |> Map.get(id, 0)

  @doc """
  The statistics screen asks (`sendStats`): the packet of every count that
  changed since the last answer, all of them the first time.
  """
  def answer(state) do
    state = settle(state)
    counts = counts(state)
    sent = Map.get(state, :statistics_sent) || %{}

    changed =
      for {type, values} <- counts,
          known = Map.get(sent, type, %{}),
          values != known,
          {id, count} <- values,
          Map.get(known, id) != count,
          do: {{type, id}, count}

    {Statistics.packet(changed), Map.put(state, :statistics_sent, counts)}
  end

  @doc "`counts` with `ticks` since the player's last rest."
  def rested(counts, ticks) do
    {type, id} = @awake
    put_in(counts, [Access.key(type, %{}), id], ticks)
  end

  @doc "Whether `counts` are ones a player may have."
  def valid?(counts) when is_map(counts) do
    Enum.all?(counts, fn {type, values} ->
      is_integer(type) and is_map(values) and
        Enum.all?(values, fn {id, count} ->
          is_integer(count) and count in @min..@max and Statistics.names({type, id}) != nil
        end)
    end)
  end

  def valid?(_), do: false

  ## Vanilla's files

  @doc "The path of a player's statistics in a vanilla world."
  def file(uuid), do: Path.join("players/stats", Valimc.Data.UUID.to_string(uuid) <> ".json")

  @doc """
  What a player new to this world did in the vanilla world it was imported
  from, whose files the import kept.
  """
  def imported(uuid) do
    with base when base != nil <- Valimc.config(:world_path, uuid),
         {:ok, text} <- File.read(Path.join([base, "vanilla", file(uuid)])) do
      decode(text)
    else
      _ -> %{}
    end
  end

  @doc "`ServerStatsCounter.toJson`: counts as vanilla's file holds them."
  def encode(counts) do
    stats =
      for {type, values} <- counts, values != %{}, into: %{} do
        named = for {id, count} <- values, do: {Statistics.names({type, id}), count}

        {"minecraft:" <> (named |> hd() |> elem(0) |> elem(0)),
         Map.new(named, fn {{_, value}, count} -> {value, count} end)}
      end

    Jason.encode!(%{"stats" => stats, "DataVersion" => Valimc.Storage.Schema.data_version()},
      pretty: true
    )
  end

  @doc """
  The counts in a file's text, as vanilla reads them: what is no statistic or
  no number is left out, and a file that is not JSON holds none.
  """
  def decode(text) do
    with {:ok, %{"stats" => %{} = stats}} <- Jason.decode(text) do
      for {type, %{} = values} <- stats,
          {:ok, "minecraft:" <> type} <- [Valimc.Text.Identifier.parse(type)],
          {name, count} when is_number(count) <- values,
          {:ok, name} <- [Valimc.Text.Identifier.parse(name)],
          {type, id} <- [Statistics.named(type, name)],
          reduce: %{} do
        counts -> put_in(counts, [Access.key(type, %{}), id], int(count))
      end
    else
      _ -> %{}
    end
  end

  # `Number.intValue`.
  defp int(count) when is_float(count), do: count |> trunc() |> max(@min) |> min(@max)

  defp int(count) do
    <<count::signed-32>> = <<count::32>>
    count
  end
end
