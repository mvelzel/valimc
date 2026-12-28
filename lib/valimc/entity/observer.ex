defmodule Valimc.Entity.Observer do
  @moduledoc """
  One observer's tracked entities (VMC-077h, VMC-081i): it forwards the
  frames its regions' owners encoded once, for the entities it tracks, and
  encodes nothing on the hot path.

  - A newly visible entity spawns from its row: the spawn packet at its
    tracker's base and its metadata (a player's is all of its data and
    equipment, VMC-077i4), paced by a batch budget and bundled, so that a
    client shows it whole. Frames up to the row's tick are already in that
    spawn.
  - A tracked entity gets each later frame's packets, in tick order.
  - An entity seen under another owner or tracker (a handoff keeps its id; the reader
    keeps the newer owner's sight while both publish it) or in a region whose
    frames the observer fell behind on resyncs: an absolute position, its
    motion and metadata, never a respawn. A vehicle a player drives keeps
    the motion its driver's client gives it.
  - Riders are seated once both they and their vehicle are spawned: a
    vehicle's metadata names its passengers, and a rider spawned later has
    its vehicle name them again (VMC-046a2).
  - An entity no longer visible is removed.

  What it should observe comes as sights (`sight/2`) by id, with the ids
  whose sight changed (`Valimc.Session.EntitySight`): only those are
  examined, and the entities waiting for a spawn's budget (`waiting`); `:all`
  examines every desired and tracked one. The views themselves it asks for
  only where it spawns or resyncs one.

  What it forwards comes ready for the socket (`{:framed, bytes, count}`): in a
  crowd each connection forwards the packets of everyone else, twenty times a
  second, so native code picks and frames them (VMC-100).
  """
  alias Valimc.Data.Grid
  alias Valimc.Native
  alias Valimc.Protocol.{BossPackets, EntityPackets, Packets}
  alias Valimc.Entity.View

  # `framed`: the maps in the item frames it tracks (`Hanging.framed/1`).
  # `bars`: the boss bars of the entities it tracks (`NativeBody.boss_bar/2`).
  # `packed`: by region the ids it tracks there and since when, as native code
  # takes them, but for those in `changed` (`{id, since}`, the newest first).
  defstruct tracked: %{},
            packed: %{},
            changed: %{},
            regions: %{},
            counts: %{},
            waiting: MapSet.new(),
            framed: %{},
            bars: %{}

  @max_visible 1024
  @max_spawns 64
  @max_bytes 262_144
  @delimiter Valimc.Protocol.Packets.packet("bundle_delimiter", "")

  def new, do: %__MODULE__{}
  def max_visible, do: @max_visible

  @doc """
  What an observer goes by of a published `view`, of the section `key`:
  `{{key, chunk, epoch}, tracker, framed, generation, whether it is a player}`.
  It stays the same while the entity moves in its chunk.
  """
  def sight(key, view) do
    {{key, view.chunk, view.epoch}, view.tracker, framed(view), view.ownership_generation,
     view.kind == :player}
  end

  @doc "Tells the map in an item frame (`Hanging.framed/1`) from another, 0 for none."
  def framed(%{framed: framed}), do: 1 + :erlang.phash2(framed, 0xFFFFFFFE)
  def framed(_view), do: 0

  @doc """
  Bring the observer toward the `desired` sights, examining the ids
  `touched` (or `:all`). `views` reads the views of a list of ids, of those
  there are; one missing is spawned or resynced once it is there. `frames` reads a region's frames after a tick
  (`Valimc.Entity.Publication.frames/2`): `fn region, last -> {:ok, newest,
  frames} | {:gap, newest} end`. Returns `{state, packets}`: packets, and
  `{:framed, bytes, count}` for so many as a socket with the compression
  `threshold` takes them.
  """
  def reconcile(state, desired, touched, frames, views, threshold \\ nil)
      when map_size(desired) <= @max_visible do
    bars = state.bars
    {state, removed, changed} = membership(state, desired, touched)

    removal =
      if removed == [], do: [], else: [binary_packet(EntityPackets.remove(Enum.sort(removed)))]

    {state, resyncs} = resee(state, changed, desired, views)
    {state, updates} = forward(state, desired, resyncs, frames, views, threshold)
    {state, spawns} = appear(state, desired, views)
    {state, gone(bars, removed) ++ removal ++ Enum.reverse(updates) ++ spawns}
  end

  # The bars of entities no longer seen (`stopSeenByPlayer`).
  defp gone(bars, _removed) when bars == %{}, do: []

  defp gone(bars, removed),
    do: for(id <- removed, bar = bars[id], do: binary_packet(BossPackets.remove(bar)))

  @doc "Forget the entity `id` (a peer that respawned): its row spawns it again."
  def untrack(state, id) do
    case state.tracked do
      %{^id => entry} ->
        %{
          drop(state, id, entry)
          | waiting: MapSet.put(state.waiting, id)
        }

      _ ->
        state
    end
  end

  # Removals and changed sights among the examined ids; the others desired and
  # not tracked wait for a spawn.
  defp membership(state, desired, :all) do
    {state, removed} =
      Enum.reduce(state.tracked, {state, []}, fn {id, entry}, {state, removed} ->
        if is_map_key(desired, id),
          do: {state, removed},
          else: {drop(state, id, entry), [id | removed]}
      end)

    changed = for {id, %{sight: sight}} <- state.tracked, desired[id] != sight, do: id

    waiting =
      for {id, _} <- desired, not is_map_key(state.tracked, id), into: MapSet.new(), do: id

    {%{state | waiting: waiting}, removed, changed}
  end

  defp membership(state, desired, touched) do
    Enum.reduce(touched, {state, [], []}, fn id, {state, removed, changed} ->
      case {state.tracked, desired} do
        {%{^id => %{sight: sight}}, %{^id => sight}} ->
          {state, removed, changed}

        {%{^id => _}, %{^id => _}} ->
          {state, removed, [id | changed]}

        {%{^id => entry}, _} ->
          {drop(state, id, entry), [id | removed], changed}

        {_, %{^id => _}} ->
          {%{state | waiting: MapSet.put(state.waiting, id)}, removed, changed}

        _ ->
          {%{state | waiting: MapSet.delete(state.waiting, id)}, removed, changed}
      end
    end)
  end

  # An entity seen under another owner (its id survived a handoff), with a
  # new tracker (handed back to its section) or in another section: a player's
  # new section publishes it a tick before its position is there, and its
  # frames are then the new section's.
  defp resee(state, [], _desired, _views), do: {state, []}

  defp resee(state, changed, desired, views) do
    {moved, other} =
      Enum.split_with(changed, fn id ->
        {place, tracker, framed, _, _} = desired[id]
        {{_, _, epoch}, was, map, _, _} = state.tracked[id].sight

        elem(place, 2) == epoch and tracker == was and framed == map and
          region(elem(place, 1)) == state.tracked[id].region
      end)

    state = Enum.reduce(moved, state, &put_in(&2.tracked[&1].sight, desired[&1]))
    views = if other == [], do: %{}, else: views.(other)

    Enum.reduce(other, {state, []}, fn id, {state, packets} ->
      case views do
        %{^id => view} ->
          entry = state.tracked[id]
          state = frame(state, id, view)
          sight = desired[id]

          if view.epoch == entry.epoch and view.tracker == entry.tracker and
               region(sight) == entry.region,
             do: {put_in(state.tracked[id].sight, sight), packets},
             else: resync(state, packets, id, view, sight)

        # Its sight changes again with the chunk that has it.
        _ ->
          {state, packets}
      end
    end)
  end

  defp drop(state, id, entry) do
    %{
      state
      | tracked: Map.delete(state.tracked, id),
        changed: change(state.changed, entry.region, {id, nil}),
        counts: uncount(state.counts, entry.region),
        framed: Map.delete(state.framed, id),
        bars: Map.delete(state.bars, id)
    }
  end

  defp frame(%{framed: framed} = state, id, view) do
    case view do
      %{framed: map} -> %{state | framed: Map.put(framed, id, map)}
      _ when is_map_key(framed, id) -> %{state | framed: Map.delete(framed, id)}
      _ -> state
    end
  end

  defp bar(state, id, %{boss_bar: bar}), do: %{state | bars: Map.put(state.bars, id, bar)}
  defp bar(state, _id, _view), do: state

  defp uncount(counts, region) do
    case counts do
      %{^region => 1} -> Map.delete(counts, region)
      %{^region => n} -> Map.put(counts, region, n - 1)
      _ -> counts
    end
  end

  defp change(changed, region, change),
    do: Map.update(changed, region, [change], &[change | &1])

  defp track(state, id, entry) do
    {counts, changed} =
      case state.tracked do
        %{^id => old} ->
          {uncount(state.counts, old.region), change(state.changed, old.region, {id, nil})}

        _ ->
          {state.counts, state.changed}
      end

    %{
      state
      | tracked: Map.put(state.tracked, id, entry),
        changed: change(changed, entry.region, {id, entry.since}),
        counts: Map.update(counts, entry.region, 1, &(&1 + 1))
    }
  end

  # Each tracked region's frames; a region read for the first time starts
  # at its entities' oldest view, one the observer fell behind on resyncs.
  defp forward(state, desired, resyncs, frames, views, threshold) do
    state = pack(state)

    reads =
      Map.new(state.counts, fn {region, _} ->
        last =
          case state.regions do
            %{^region => last} -> last
            _ -> oldest(state.tracked, region)
          end

        {region, frames.(region, last)}
      end)

    {state, packets} =
      Enum.reduce(reads, {state, resyncs}, fn
        {region, {:gap, _}}, {state, packets} ->
          ids = for {id, %{region: ^region}} <- state.tracked, do: id

          Enum.reduce(views.(ids), {state, packets}, fn {id, view}, {state, packets} ->
            resync(state, packets, id, view, desired[id])
          end)

        {_region, {:ok, _, []}}, acc ->
          acc

        {region, {:ok, _, ticks}}, {state, packets} ->
          # Again: a resync may have brought one here from another region.
          state = pack(state)
          tracked = Map.get(state.packed, region, <<>>)
          {state, Enum.reverse(Native.observer_forward(ticks, tracked, threshold), packets)}
      end)

    regions = Map.new(reads, fn {region, read} -> {region, elem(read, 1)} end)
    {%{state | regions: regions}, packets}
  end

  defp oldest(tracked, region) do
    for({_, %{region: ^region, since: since}} <- tracked, do: since) |> Enum.min(fn -> nil end)
  end

  defp pack(%{changed: changed} = state) when changed == %{}, do: state

  defp pack(%{changed: changed} = state) do
    packed =
      Enum.reduce(changed, state.packed, fn {region, changes}, packed ->
        case Native.observer_retrack(Map.get(packed, region, <<>>), changes) do
          <<>> -> Map.delete(packed, region)
          tracked -> Map.put(packed, region, tracked)
        end
      end)

    %{state | packed: packed, changed: %{}}
  end

  # A player moves every tick and is seldom seen for the first time.
  defp spawn_packet(%{kind: :player, base: {x, y, z}} = view),
    do: view |> Map.merge(%{x: x, y: y, z: z}) |> Packets.add_entity() |> binary_packet()

  defp spawn_packet(view), do: view.spawn

  defp resync(state, packets, id, view, sight) do
    entry = entry(view, sight)
    {x, y, z} = view.base

    entity = %{
      entity_id: id,
      x: x,
      y: y,
      z: z,
      yaw: Map.get(view, :yaw, 0.0),
      pitch: Map.get(view, :pitch, 0.0),
      head_yaw: Map.get(view, :head_yaw, Map.get(view, :yaw, 0.0)),
      on_ground: view.on_ground
    }

    motion =
      if Map.get(view, :driven, false),
        do: [],
        else: [binary_packet(EntityPackets.motion(id, view.velocity))]

    sync = [binary_packet(EntityPackets.position(entity)) | motion] ++ List.wrap(view.metadata)

    {track(state, id, entry), Enum.reverse(sync, packets)}
  end

  # New entities in id order, within the batch budget; the rest wait a pass.
  # A region first read for spawned entities starts after the oldest spawn's
  # tick; the frames up to each spawn's own tick are skipped by `since`.
  defp appear(%{waiting: waiting} = state, _desired, _views) when map_size(waiting) == 0,
    do: {state, []}

  defp appear(state, desired, views) do
    waiting =
      for id <- state.waiting,
          is_map_key(desired, id),
          not is_map_key(state.tracked, id),
          do: id

    state = %{state | waiting: MapSet.new(waiting)}
    # Those not there yet do not keep all others waiting.
    next = waiting |> Enum.sort() |> Enum.take(4 * @max_spawns)
    seen = if next == [], do: %{}, else: views.(next)

    next
    |> Enum.reduce_while({state, [], 0, 0, []}, fn id, {state, packets, spawned, bytes, riders} ->
      case seen do
        %{^id => view} ->
          bundle = [spawn_packet(view) | List.wrap(view.metadata)]
          cost = Enum.reduce(bundle, 0, &(View.packet_bytes(&1) + &2))

          # One over the budget alone (an item holding books) goes by itself.
          if spawned >= @max_spawns or (spawned > 0 and bytes + cost > @max_bytes) do
            {:halt, {state, packets, spawned, bytes, riders}}
          else
            entry = entry(view, desired[id])
            state = %{track(state, id, entry) | waiting: MapSet.delete(state.waiting, id)}
            state = state |> frame(id, view) |> bar(id, view)

            regions =
              Map.update(state.regions, entry.region, view.tick, &min(&1, view.tick))

            {:cont,
             {%{state | regions: regions}, Enum.reverse(bundle, packets), spawned + 1,
              bytes + cost, rider(view, riders)}}
          end

        _ ->
          {:cont, {state, packets, spawned, bytes, riders}}
      end
    end)
    |> then(fn {state, packets, _, _, riders} ->
      {state, whole(Enum.reverse(packets) ++ seated(state, desired, Enum.uniq(riders), views))}
    end)
  end

  # What appears does so in one frame, with its data, equipment and riders
  # (`ClientboundBundlePacket`, which vanilla sends an entity at a time).
  defp whole([]), do: []
  defp whole([_] = packets), do: packets
  defp whole(packets), do: [@delimiter | packets] ++ [@delimiter]

  defp rider(view, riders) do
    case view do
      %{vehicle: vehicle} when vehicle != nil -> [vehicle | riders]
      _ -> riders
    end
  end

  # The vehicles newly spawned riders sit in, with all who ride them.
  defp seated(_state, _desired, [], _views), do: []

  defp seated(state, desired, vehicles, views) do
    vehicles = Enum.filter(vehicles, &(is_map_key(state.tracked, &1) and is_map_key(desired, &1)))

    for {id, %{passengers: [_ | _] = passengers}} <- views.(vehicles),
        do: binary_packet(EntityPackets.passengers(id, passengers))
  end

  defp entry(view, sight) do
    %{
      epoch: view.epoch,
      tracker: view.tracker,
      since: view.tick,
      region: Grid.region_key(view.chunk),
      sight: sight
    }
  end

  # The section whose frames move it. A chunk's still entities have a row of
  # their own (`Publication`).
  defp region({{_, chunk, _}, _, _, _, _}), do: region(chunk)
  defp region({cx, cz, :still}), do: Grid.region_key({cx, cz})
  defp region({_, _} = chunk), do: Grid.region_key(chunk)

  defp binary_packet({id, payload}), do: {id, IO.iodata_to_binary(payload)}
end
