defmodule Valimc.Player.Advancements do
  @moduledoc """
  A player's advancements (VMC-052c): vanilla's `PlayerAdvancements` and
  `CriteriaTriggers`.

  **Events.** `trigger/3` says that something happened to a player, from
  anywhere in a group, as `Valimc.Player.Statistics.award/3` counts: it adds to
  what gathered in the group's own memory, with the plain facts of that
  moment, and costs no message. The hosted player takes what gathered for it
  in its own tick (`tick/1`); what gathered for a player another group hosts
  goes there at the end of the group's tick (`away/1`). An event of a trigger
  no advancement uses is dropped where it happens.

  **Criteria.** The facts index the criteria by trigger
  (`Valimc.Player.Advancements.Facts`). One listens while it is not obtained and
  its advancement is not done, read from the progress itself.

  **Without an event.** The inventory is looked at only when its slots are not
  the ones looked at last, and then only the slots that differ; the biome and
  structure the player is in every 20 ticks, vanilla's interval
  (`Valimc.Player.Advancements.Checks`).

  The session holds `:advancements` (`Valimc.Player.Advancements.Progress`),
  durable with the player, and `:advancements_view`, what its client was
  told and what the checks compare with, which a login starts anew.
  """
  import Valimc.Protocol.Codec, only: [send_packets: 2]
  alias Valimc.Player.Advancements.{Checks, Facts, Packets, Packs, Predicate, Progress}
  alias Valimc.Player.{Experience, PlayerList, RecipeBook, Scores}
  alias Valimc.Text
  alias Valimc.World.GameRules

  @gathered __MODULE__

  @doc """
  `trigger` happened to the player `uuid` (nil: to none), with the subjects its
  criteria test (`Valimc.Player.Advancements.Predicate`).
  """
  def trigger(uuid, trigger, event \\ %{})
  def trigger(nil, _trigger, _event), do: :ok

  def trigger(uuid, trigger, event) do
    if Facts.used?(trigger) do
      gathered = Process.get(@gathered, %{})

      Process.put(
        @gathered,
        Map.update(gathered, uuid, [{trigger, event}], &[{trigger, event} | &1])
      )
    end

    :ok
  end

  @doc """
  Take what gathered here for players this group does not host
  (`hosted?.(uuid)`), `%{uuid => events}`.
  """
  def away(hosted?) do
    gathered = Process.get(@gathered, %{})
    {here, away} = Map.split_with(gathered, fn {uuid, _} -> hosted?.(uuid) end)
    if away != %{}, do: Process.put(@gathered, here)
    away
  end

  @doc "A session's progress."
  def progress(state), do: Map.get(state, :advancements) || %{}

  @doc "What the client was told, as a login starts it: all progress is news."
  def view(state) do
    case state do
      %{advancements_view: %{} = view} ->
        view

      _ ->
        started = Progress.started(progress(state))

        %{
          first: true,
          visible: MapSet.new(),
          changed: MapSet.new(started),
          roots: MapSet.new(started, &Facts.fetch!(&1).root),
          tab: nil,
          checks: Checks.new()
        }
    end
  end

  @doc "A tick of the session's player: its checks, what gathered for it, and its packet."
  def tick(state) do
    state
    |> Map.put(:advancements_view, view(state))
    |> Checks.tick()
    |> settle()
    |> flush()
  end

  @doc "What gathered here for the session's player counts now."
  def settle(%{player: %{uuid: uuid}} = state) do
    case Process.get(@gathered) do
      %{^uuid => events} = gathered ->
        Process.put(@gathered, Map.delete(gathered, uuid))
        # A reward may be an event of its own (a recipe learned).
        state |> apply_events(events) |> settle()

      _ ->
        state
    end
  end

  @doc "Events another group gathered for the session's player, newest first."
  def apply_events(state, events),
    do: events |> Enum.reverse() |> Enum.reduce(state, &happened/2)

  defp happened({:recipe_unlocked, %{recipes: name} = event}, state),
    do: test(state, Facts.recipe_listeners(name), event)

  defp happened({trigger, event}, state), do: test(state, Facts.listeners(trigger), event)

  @doc "Award the criteria of `listeners` whose tests `event` passes."
  def test(state, [], _event), do: state

  def test(state, listeners, event) do
    # All are tested before any is awarded, as a trigger's listeners are.
    state
    |> passing(listeners, event)
    |> Enum.reduce(state, fn {id, criterion}, state ->
      state |> award(id, criterion) |> elem(1)
    end)
  end

  @doc """
  The `{advancement id, criterion}` of `listeners` that still listen and
  whose tests `event` passes in `world` (`world/2` by default).
  """
  def passing(state, listeners, event, world \\ nil) do
    progress = progress(state)

    case for({id, name, _} = l <- listeners, Progress.listens?(progress, id, name), do: l) do
      [] ->
        []

      listening ->
        world = world || world(state, event)

        for {id, criterion, tests} <- listening,
            passes?(tests, event, world, state),
            do: {id, criterion}
    end
  end

  defp passes?(tests, event, world, state) do
    Enum.all?(tests, fn
      {:player, test} -> Predicate.match?(test, player(state, event), world)
      {key, test} -> Predicate.match?(test, Map.get(event, key), world)
    end)
  end

  # What the player rides, the event knows.
  defp player(state, event), do: Map.merge(Checks.player(state), Map.take(event, [:vehicle]))

  @doc "What a test asks of the world around the session's player."
  def world(%{player: player}, event \\ %{}) do
    %{
      origin: {player.x, player.y, player.z},
      dimension: player.dimension,
      block: &Checks.block(player.dimension, &1),
      biome: &Checks.biome(player.dimension, &1),
      structure: &Checks.structure?(player.dimension, &1, &2),
      looking_at: event[:looking_at] || fn -> nil end
    }
  end

  @doc """
  `PlayerAdvancements.award`: `{true, state}` when `criterion` of `id` was not
  obtained yet. An advancement it completes gives its rewards and is
  announced.
  """
  def award(state, id, criterion) do
    progress = progress(state)
    criteria = Progress.criteria(progress, id)
    # Nil when a reload took it a moment ago.
    advancement = Facts.get(id)

    if advancement == nil or is_map_key(criteria, criterion) or
         criterion not in advancement.criteria do
      {false, state}
    else
      done = Progress.done?(progress, id)
      progress = Progress.put(progress, id, Map.put(criteria, criterion, System.os_time(:second)))
      state = changed(state, progress, id)

      if not done and Progress.done?(progress, id) do
        state = state |> updated(advancement) |> reward(advancement)
        announce(state, advancement)
        {true, state}
      else
        {true, state}
      end
    end
  end

  @doc "`PlayerAdvancements.revoke`: `{true, state}` when `criterion` of `id` was obtained."
  def revoke(state, id, criterion) do
    progress = progress(state)
    criteria = Progress.criteria(progress, id)

    if is_map_key(criteria, criterion) do
      done = Progress.done?(progress, id)
      progress = Progress.put(progress, id, Map.delete(criteria, criterion))
      state = changed(state, progress, id)

      if done and not Progress.done?(progress, id),
        do: {true, updated(state, Facts.get(id))},
        else: {true, state}
    else
      {false, state}
    end
  end

  defp changed(state, progress, id) do
    view = view(state)
    # The client knows no pack's.
    changed = if Facts.vanilla(id), do: MapSet.put(view.changed, id), else: view.changed
    Map.merge(state, %{advancements: progress, advancements_view: %{view | changed: changed}})
  end

  defp updated(state, %{listeners: _}), do: state

  defp updated(%{advancements_view: view} = state, %{root: root}),
    do: %{state | advancements_view: %{view | roots: MapSet.put(view.roots, root)}}

  # `AdvancementRewards.grant`.
  defp reward(state, %{experience: points, recipes: recipes} = advancement) do
    state = if points != 0, do: experience(state, points), else: state
    state = if recipes == [], do: state, else: RecipeBook.learn(state, recipes)

    with %{commands: [_ | _] = commands} <- advancement,
         do: Packs.reward(state, commands)

    state
  end

  defp experience(state, points) do
    player =
      update_in(state.player.progression.experience, &Experience.add_points(&1, points)).player

    PlayerList.update(state.connection, player)
    send_packets(state, [Valimc.Player.Packets.experience(player.progression.experience)])
    before = state.player.progression.experience
    Valimc.Player.Progression.chime(%{state | player: player}, before)
  end

  # `AdvancementType.createAnnouncement`, to every player.
  defp announce(state, %{announce: true, type: type, name: name}) do
    if GameRules.get(:show_advancement_messages) do
      message =
        Text.translatable("chat.type.advancement.#{type}", [Scores.name(state.player), name])

      require Logger
      Logger.info(Text.Render.string(message))
      PlayerList.broadcast({:chat, Text.encode(message)})
    end
  end

  defp announce(_state, _advancement), do: :ok

  @doc "`PlayerAdvancements.flushDirty`: tell the client what changed since the last time."
  def flush(%{advancements_view: view} = state, toasts \\ true) do
    if not view.first and MapSet.size(view.changed) == 0 and MapSet.size(view.roots) == 0 do
      state
    else
      progress = progress(state)

      {visible, added, removed} =
        Enum.reduce(view.roots, {view.visible, [], []}, fn root, {visible, added, removed} ->
          {new, gone} = shown(progress, root, visible, view.changed)

          {visible |> MapSet.union(MapSet.new(new)) |> MapSet.difference(MapSet.new(gone)),
           new ++ added, gone ++ removed}
        end)

      told =
        view.changed
        |> MapSet.union(MapSet.new(added))
        |> Enum.filter(&MapSet.member?(visible, &1))

      if told != [] or added != [] or removed != [],
        do:
          send_packets(state, [Packets.update(view.first, added, removed, told, progress, toasts)])

      view = %{view | first: false, visible: visible, changed: MapSet.new(), roots: MapSet.new()}
      %{state | advancements_view: view}
    end
  end

  # What of the tree of `root` the client is to see and does not, and the
  # reverse. A tree without displays, the recipes', shows what is done and its
  # root, so only what changed is looked at.
  defp shown(progress, root, visible, changed) do
    if Facts.fetch!(root).type == nil do
      members = Enum.filter(changed, &(&1 != root and Facts.fetch!(&1).root == root))
      {done, open} = Enum.split_with(members, &Progress.done?(progress, &1))
      new = Enum.reject(done, &MapSet.member?(visible, &1))
      gone = Enum.filter(open, &MapSet.member?(visible, &1))

      any =
        new != [] or Progress.done?(progress, root) or
          Enum.any?(visible, &(&1 != root and &1 not in gone and Facts.fetch!(&1).root == root))

      case {any, MapSet.member?(visible, root)} do
        {true, false} -> {[root | new], gone}
        {false, true} -> {new, [root | gone]}
        _ -> {new, gone}
      end
    else
      shown = MapSet.new(Progress.visible(progress, root))
      was = MapSet.filter(visible, &(Facts.fetch!(&1).root == root))

      {MapSet.to_list(MapSet.difference(shown, was)),
       MapSet.to_list(MapSet.difference(was, shown))}
    end
  end

  @doc """
  `ServerboundSeenAdvancementsPacket`: the client opened the tab of `id`, which
  stays selected. (A closed screen changes nothing.)
  """
  def seen(state, id) do
    view = view(state)

    case Facts.get(id) do
      nil ->
        state

      %{parent: parent, type: type} ->
        tab = if parent == nil and type != nil, do: id
        if tab != view.tab, do: send_packets(state, [Packets.tab(tab)])
        Map.put(state, :advancements_view, %{view | tab: tab})
    end
  end

  ## Commands

  @doc """
  `/advancement` on the session's player: `:grant` or `:revoke` all of `ids`,
  or `criterion` of the one there; `{how many changed, state}`. `:all` is
  every advancement: granting them all shows no toasts.
  """
  def command(state, :revoke, :all, nil), do: command(state, :revoke, Facts.ids(), nil)

  def command(state, :grant, :all, nil) do
    state = state |> Map.put(:advancements_view, view(state)) |> flush()
    {count, state} = command(state, :grant, Facts.ids(), nil)
    {count, flush(state, false)}
  end

  def command(state, action, [id], criterion) when criterion != nil do
    {changed, state} =
      if action == :grant, do: award(state, id, criterion), else: revoke(state, id, criterion)

    {if(changed, do: 1, else: 0), state}
  end

  def command(state, action, ids, nil) do
    Enum.reduce(ids, {0, state}, fn id, {count, state} ->
      progress = progress(state)

      case {action, Progress.criteria(progress, id)} do
        {:revoke, criteria} when criteria != %{} ->
          {count + 1, each(state, id, Map.keys(criteria), &revoke/3)}

        {:grant, criteria} ->
          if Progress.done?(progress, id),
            do: {count, state},
            else: {count + 1, each(state, id, left(id, criteria), &award/3)}

        _ ->
          {count, state}
      end
    end)
  end

  defp left(id, criteria) do
    case Facts.get(id) do
      nil -> []
      advancement -> Enum.reject(advancement.criteria, &is_map_key(criteria, &1))
    end
  end

  defp each(state, id, criteria, change),
    do: Enum.reduce(criteria, state, &elem(change.(&2, id, &1), 1))

  @doc """
  The selector's `advancements`: whether the player's match `expected`, for
  each id whether it is done or, by criterion, whether that is obtained.
  """
  def matches?(state, expected) do
    progress = progress(state)

    Enum.all?(expected, fn {id, value} ->
      case {Facts.get(id), value} do
        {nil, _} ->
          false

        {_, value} when is_boolean(value) ->
          Progress.done?(progress, id) == value

        {%{criteria: known}, criteria} ->
          obtained = Progress.criteria(progress, id)

          Enum.all?(criteria, fn {name, value} ->
            name in known and is_map_key(obtained, name) == value
          end)
      end
    end)
  end

  ## Events with rules of their own

  @doc """
  `ServerPlayer.triggerDimensionChangeTriggers`: the session's player goes on as
  `player`, in another dimension. `:entered_nether` is where it left the
  overworld for the nether, durable with the player.
  """
  def travelled(%{player: %{dimension: same}} = state, %{dimension: same}), do: state

  def travelled(%{player: %{dimension: from} = left} = state, %{dimension: to} = player) do
    state =
      if from == :overworld and to == :the_nether,
        do: Map.put(state, :entered_nether, {left.x, left.y, left.z}),
        else: state

    trigger(player.uuid, :changed_dimension, %{from: from, to: to})

    with {x, y, z} <- Map.get(state, :entered_nether),
         {:the_nether, :overworld} <- {from, to},
         do:
           trigger(player.uuid, :nether_travel, %{
             distance: {x - player.x, y - player.y, z - player.z}
           })

    if to != :the_nether, do: Map.put(state, :entered_nether, nil), else: state
  end
end
