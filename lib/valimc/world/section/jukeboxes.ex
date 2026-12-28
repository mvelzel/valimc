defmodule Valimc.World.Section.Jukeboxes do
  @moduledoc """
  This section's jukeboxes (`Valimc.Blocks.Jukebox`, `JukeboxBlockEntity`): a
  disc set or taken out, the song that plays and, under a chest, the playlist
  (VMC-110).

  A playing one gives redstone power (`JukeboxBlock.ownSignal`), kept beside
  the comparators' outputs where the block rules look for it.
  """
  use Valimc.Data.Tags
  import Valimc.World.Section
  alias Valimc.Blocks.{ItemTransfer, Jukebox}
  alias Valimc.Data.{BlockFacts, Grid}
  alias Valimc.World.{BlockBatch, Blocks, Containers, ContainerSpills, GameEvents, Tickets}
  alias Valimc.World.Section.{Machines, Menus, Rules}

  tagged(containers(tags), do: MapSet.new(block_states(tags, "jukebox_containers")))
  @power 15

  @doc """
  The section's jukeboxes after its hoppers (`tickWithRecord`,
  `tickWithoutRecord`), in the chunks that simulate. One whose `has_record`
  disagrees with its disc had a hopper put a disc in or take it out: it starts
  or stops the song as `setTheItem` would. A playing one counts its song's
  ticks, sends a note every second and stops a second after the song's length;
  under a container the next disc of it then plays. Counting keeps the entry's
  revision.
  """
  def tick(%{containers: %{entries: entries}} = state) when map_size(entries) == 0, do: state

  def tick(state) do
    for {{x, _, z} = position, %{kind: :jukebox}} <- state.containers.entries,
        Tickets.simulated?(state.tickets, Grid.chunk_key(x, z)),
        reduce: state do
      state -> tick(state, position)
    end
  end

  defp tick(state, position) do
    %{slots: {disc}, song: song} = entry = state.containers.entries[position]
    block = Blocks.get(state.blocks, position)

    cond do
      not Jukebox.jukebox?(block) ->
        state

      Jukebox.has_record?(block) != (disc != nil) ->
        case set(state, position, disc) do
          {:ok, state} -> state
          :error -> state
        end

      song != nil ->
        play(state, position, entry)

      loops?(state, position, disc) ->
        advance(state, position, true)

      disc == nil and Jukebox.playlist_mode?(block) ->
        advance(state, position, false)

      true ->
        state
    end
  end

  # `JukeboxSongPlayer.tick`.
  defp play(state, position, entry) do
    {song, effects} = Jukebox.tick(entry.song)

    case Containers.put_holder(state.containers, position, entry.revision, %{song: song}, false) do
      {:ok, containers, _} ->
        state = %{state | containers: containers}
        Enum.each(effects, &effect(state, position, &1))

        cond do
          song == nil -> song_changed(state, position)
          # One loaded with the world.
          not is_map_key(state.comparators, position) -> power(state, position)
          true -> state
        end

      _ ->
        state
    end
  end

  defp effect(state, position, {:level_event, type, data}) do
    GameEvents.emit_at(:jukebox_stop_play, position, nil, Blocks.get(state.blocks, position))
    publish_level_events(state, [{position, type, data}])
  end

  # Every second it plays: the event allays dance to, and a note, above what
  # stands on it.
  defp effect(state, {x, y, z} = position, :note) do
    GameEvents.emit_at(:jukebox_play, position, nil, Blocks.get(state.blocks, position))
    {disc} = state.containers.entries[position].slots
    color = Jukebox.note_color(:rand.uniform(4) - 1)
    at = {x + 0.5, y + if(loops?(state, position, disc), do: 2.2, else: 1.2), z + 0.5}
    packet = Valimc.Protocol.Particles.spread("minecraft:note", at, {color, 0.0, 0.0}, 1.0, 0)
    Valimc.World.publish(route_key(state), {:sound, at, 32.0, packet})
  end

  @doc """
  `JukeboxBlockEntity.setTheItem`: the disc, `has_record` and the song, with
  its events. `:error` changes nothing.
  """
  def set(state, position, disc) do
    entry = state.containers.entries[position]
    {song, events} = Jukebox.set_disc(entry.song, disc)

    with {:ok, containers, _} <-
           Containers.put_holder(state.containers, position, entry.revision, %{
             slots: {disc},
             song: song
           }) do
      state = Rules.notify_container_changed(%{state | containers: containers}, position)
      state = record(state, position, disc != nil)

      if disc == nil or not playlist?(state, position),
        do: GameEvents.emit_at(:block_change, position)

      # `JukeboxSongPlayer.stop`; a playing one sounds as it ticks.
      if List.keymember?(events, 1011, 0),
        do:
          GameEvents.emit_at(
            :jukebox_stop_play,
            position,
            nil,
            Blocks.get(state.blocks, position)
          )

      if events == [] do
        {:ok, state}
      else
        publish_level_events(state, for({t, d} <- events, do: {position, t, d}))
        {:ok, song_changed(state, position)}
      end
    else
      _ -> :error
    end
  end

  # `notifyItemChangedInJukebox`: `has_record` follows the disc, the entry
  # staying through the state change.
  defp record(state, position, record) do
    block = Blocks.get(state.blocks, position)
    next = Jukebox.jukebox?(block) && Jukebox.with_record(block, record)

    with true <- is_integer(next) and next != block,
         {:ok, batch} <- BlockBatch.prepare(%{position => next}),
         {:ok, proposal} <- Rules.block_proposal(state, batch) do
      {state, effects} = Rules.apply_blocks(state, batch, proposal, true)
      Rules.release_blocks(state, effects)
    else
      _ -> state
    end
  end

  # `onSongChanged`: a song that ended goes on to the next disc, and the
  # neighbours hear of its power.
  defp song_changed(state, position) do
    %{slots: {disc}, song: song} = state.containers.entries[position]

    if song == nil and loops?(state, position, disc),
      do: state |> advance(position, true) |> power(position),
      else: power(state, position)
  end

  defp power(state, position) do
    playing = match?(%{song: {_, _}}, state.containers.entries[position])

    comparators =
      if playing,
        do: Map.put(state.comparators, position, @power),
        else: Map.delete(state.comparators, position)

    input = %{actions: [{:opened, position}]}

    case Rules.rule_run(%{state | comparators: comparators}, input) do
      {state, nil} -> %{state | rule_backlog: [input | state.rule_backlog]}
      {state, _} -> state
    end
  end

  @doc "A use's disc put in (`JukeboxPlayable.tryInsertIntoJukebox`)."
  def insert(state, position, disc) do
    with {:ok, state} <- set(state, position, disc) do
      GameEvents.emit_at(:block_change, position, &GameEvents.actor/0)
      {:ok, state}
    end
  end

  @doc "A use's disc popped out (`popOutTheItem`): `{:ok, state}`, or `:error`."
  def pop(state, position) do
    %{slots: {disc}} = state.containers.entries[position]
    playlist = playlist?(state, position)

    with {:ok, items} <-
           ContainerSpills.eject(state.entities.store, state.key, position, disc, playlist) do
      set(%{state | entities: %{state.entities | store: items}}, position, nil)
    end
  end

  @doc """
  `isInPlaylistMode`: a container of `#jukebox_containers` stands on the
  jukebox at `position`, a chest only on its own.
  """
  def playlist?(state, {x, y, z}) do
    above = read_block(state, {x, y + 1, z})

    above != nil and MapSet.member?(containers(), above) and
      BlockFacts.flag?(above, :single_container)
  end

  # `shouldLoop`.
  defp loops?(state, position, disc), do: Jukebox.playable?(disc) and playlist?(state, position)

  # `tryToAdvancePlaylist`: the container's next disc changes places with this
  # one; where it has none, this one plays again if `again?`.
  defp advance(state, {x, y, z} = position, again?) do
    above = {x, y + 1, z}
    state = Menus.read_container(state, above)
    entry = state.containers.entries[position]
    {disc} = entry.slots

    with nil <- write_busy(state),
         %{} = container <- state.containers.entries[above] do
      slots = ItemTransfer.slots(container)
      next = Jukebox.next_slot(slots, entry.playlist || -1)
      state = put_playlist(state, position, above, entry, next)

      cond do
        next != nil ->
          block = Blocks.get(state.blocks, above)
          moved = ItemTransfer.put(container, next, disc, block)
          entries = Map.put(state.containers.entries, above, moved)
          {:ok, containers, content} = Rules.put_container_entries(state.containers, entries)
          state = Machines.containers_moved(%{state | containers: containers}, content)
          set!(state, position, elem(slots, next))

        again? ->
          set!(state, position, disc)

        true ->
          state
      end
    else
      _ -> state
    end
  end

  defp set!(state, position, disc) do
    {:ok, state} = set(state, position, disc)
    state
  end

  # Where the playlist is, which those who look into the chest see.
  defp put_playlist(state, _position, _above, %{playlist: same}, same), do: state

  defp put_playlist(state, position, above, entry, next) do
    {:ok, containers, _} =
      Containers.put_holder(state.containers, position, entry.revision, %{playlist: next}, false)

    Rules.container_progressed(%{state | containers: containers}, above)
  end

  @doc """
  What the menu of the container at `position` shows of the jukebox below it
  (`JukeboxMenu`, its data slot): the playlist's slot, -1 for none; nil
  without a jukebox.
  """
  def playlist_below(state, {x, y, z}) do
    below = {x, y - 1, z}

    if Jukebox.jukebox?(read_block(state, below)),
      do: (state.containers.entries[below] || %{})[:playlist] || -1
  end
end
