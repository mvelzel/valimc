defmodule Valimc.Blocks.Jukebox do
  @moduledoc """
  Jukeboxes (`JukeboxBlock`, `JukeboxBlockEntity`, `JukeboxSongPlayer`,
  VMC-032c6a): an owned holder entry (`Valimc.Blocks.Holders`) of one disc,
  the song it plays, `nil` or `{song, ticks}` (the song's registry id and
  `ticksSinceSongStarted`), and `playlist`, the slot its last disc came from
  of the container on it (VMC-110), or nil.

  - A use with an item that has `minecraft:jukebox_playable` on a jukebox
    without `has_record` inserts one (`JukeboxPlayable.tryInsertIntoJukebox`);
    a main-hand use of one with `has_record` pops its disc out above it
    (`popOutTheItem`).
  - Setting the disc (`setTheItem`, by a use or a hopper) writes
    `has_record` and starts its song: level event 1010 with the song's id.
    Taking it out stops the song: level event 1011.
  - While it plays, the entry ticks (`JukeboxSongPlayer.tick`): every 20th
    tick a note particle above it, and once the song's length and 20 more
    ticks have passed, it stops.
  - Under a container of `#jukebox_containers` it is in `playlist_mode`: once
    a song ends the container's next disc changes places with its disc.
  - A comparator reads the disc's song's `comparator_output`.

  The song facts are generated (`PotJukeboxOracle facts`,
  `priv/physics/jukebox_songs.json`).
  """
  use Valimc.Blocks.Behaviour
  use Valimc.Data.Tags
  alias Valimc.Data.{Blocks, Facts, Float32, Registries, TagFacts}
  alias Valimc.Protocol.ItemStack

  @states Blocks.states("jukebox")
  # `{has_record, playlist_mode, without a record, with one}`.
  @with Map.new(@states, fn state ->
          values = Map.new(Blocks.properties(state))
          record = &Blocks.state("jukebox", Map.put(values, "has_record", &1))

          {state,
           {values["has_record"] == "true", values["playlist_mode"] == "true", record.("false"),
            record.("true")}}
        end)
  @playable "minecraft:jukebox_playable"
  @file_name "physics/jukebox_songs.json"
  @external_resource Facts.path(@file_name)
  tagged(songs(tags), do: List.to_tuple(TagFacts.read!(@file_name, tags)["songs"]))
  @play 1010
  @stop 1011

  @impl true
  def block_entity(state) when state in @states, do: :jukebox
  def block_entity(_state), do: nil

  @doc "Whether a block state is a jukebox."
  def jukebox?(state), do: is_integer(state) and state in @states

  @doc "Whether a jukebox state shows `has_record`."
  def has_record?(state), do: is_map_key(@with, state) and elem(@with[state], 0)

  @doc "Whether a jukebox state is in `playlist_mode`, a container on it."
  def playlist_mode?(state), do: is_map_key(@with, state) and elem(@with[state], 1)

  @doc "The jukebox `state` with `has_record` set."
  def with_record(state \\ Blocks.default_state("jukebox"), record) when is_boolean(record),
    do: elem(@with[state], if(record, do: 3, else: 2))

  @doc "The song a stack plays (`JukeboxSong.fromStack`): its registry id, or nil."
  def song(%ItemStack{} = stack) do
    case ItemStack.component(stack, @playable) do
      name when is_binary(name) -> Registries.id("minecraft:jukebox_song", name)
      _ -> nil
    end
  end

  def song(_), do: nil

  @doc "Whether a stack can play in a jukebox (`has(JUKEBOX_PLAYABLE)`)."
  def playable?(%ItemStack{} = stack), do: is_binary(ItemStack.component(stack, @playable))
  def playable?(_), do: false

  @doc "A song's facts by registry id: `%{\"name\", \"length_ticks\", \"comparator_output\"}`."
  def facts(id), do: elem(songs(), id)

  @doc "The number of songs in the registry."
  def count, do: tuple_size(songs())

  @doc "A comparator's reading of a jukebox holding `disc` (`getComparatorOutput`)."
  def comparator(disc) do
    case song(disc) do
      nil -> 0
      id -> elem(songs(), id)["comparator_output"]
    end
  end

  @doc """
  A use of a jukebox whose block is `state` with `held` (nil for an empty
  hand) from `hand`, as `useItemOn` and then `useWithoutItem` decide:
  `{:insert, disc}` (one of the held stack goes in), `:eject` (its disc pops
  out) or `:pass` (the use goes on to the item).
  """
  def use(state, held, hand) do
    cond do
      has_record?(state) -> if hand == :main, do: :eject, else: :pass
      playable?(held) -> {:insert, %{held | count: 1}}
      true -> :pass
    end
  end

  @doc """
  `setTheItem(disc)` on an entry whose song is `song`: `{song, events}`,
  the song afterwards and the level events (`{type, data}`) it sends:
  1010 with the new song's id when a disc with a song goes in, 1011 when a
  playing song stops.
  """
  def set_disc(song, disc) do
    case {disc && song(disc), song} do
      {nil, nil} -> {nil, []}
      {nil, _playing} -> {nil, [{@stop, 0}]}
      {id, _} -> {{id, 0}, [{@play, id}]}
    end
  end

  @doc """
  One tick of a playing song (`JukeboxSongPlayer.tick`): `{song, effects}`
  with `:note` (a note particle) every 20th tick and `{:stop, 1011}` when it
  has finished (`hasFinished`: its length and 20 more ticks).
  """
  def tick(nil), do: {nil, []}

  def tick({id, ticks}) do
    if ticks >= elem(songs(), id)["length_ticks"] + 20,
      do: {nil, [{:level_event, @stop, 0}]},
      else: {{id, ticks + 1}, if(rem(ticks, 20) == 0, do: [:note], else: [])}
  end

  @doc """
  The next slot of a container's playlist after `last`, -1 to begin
  (`findNextPlaylistPosition`): nil where nothing in it plays.
  """
  def next_slot(slots, last) do
    size = tuple_size(slots)
    last = last |> max(-1) |> min(size)

    Enum.find_value(1..size//1, fn offset ->
      slot = rem(last + offset, size)
      if playable?(elem(slots, slot)), do: slot
    end)
  end

  @doc "Where a disc appears that pops out under a container, above both."
  def eject_over({x, y, z}), do: {x + 0.5, y + Float32.round(2.2), z + 0.5}

  @doc """
  Where an ejected disc appears (`popOutTheItem`): above the block's centre,
  spread over 0.7 by two `nextFloat` draws.
  """
  def eject_at({x, y, z}, {dx, dz}),
    do: {x + 0.5 + spread(dx), y + 1.01, z + 0.5 + spread(dz)}

  # `(nextFloat() - 0.5F) * 0.7F`, in float arithmetic.
  defp spread(draw), do: Float32.round(Float32.round(draw - 0.5) * Float32.round(0.7))

  @doc "The note particle's colour (`nextInt(4) / 24.0F`) for draw `n` in 0..3."
  def note_color(n) when n in 0..3, do: Float32.round(n / 24.0)
end
