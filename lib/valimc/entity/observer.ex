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
    keeps the newer owner's view while both publish it) or in a region whose
    frames the observer fell behind on resyncs: an absolute position, its
    motion and metadata, never a respawn. A vehicle a player drives keeps
    the motion its driver's client gives it.
  - Riders are seated once both they and their vehicle are spawned: a
    vehicle's metadata names its passengers, and a rider spawned later has
    its vehicle name them again (VMC-046a2).
  - An entity no longer visible is removed.

  Membership changes arrive as the ids they touch
  (`Valimc.Session.EntityMembership`): only those are examined, and the
  entities waiting for a spawn's budget (`waiting`); `:all` examines every
  desired and tracked one.
  """
  alias Valimc.Data.Grid
  alias Valimc.Protocol.{BossPackets, EntityPackets}
  alias Valimc.Entity.View

  # `framed`: the maps in the item frames it tracks (`Hanging.framed/1`).
  # `bars`: the boss bars of the entities it tracks (`NativeBody.boss_bar/2`).
  defstruct tracked: %{},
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
  Bring the observer toward `desired` views of any kind, examining the ids
  `touched` (or `:all`). `frames` reads a region's frames after a tick
  (`Valimc.Entity.Publication.frames/2`): `fn region, last -> {:ok, newest,
  frames} | {:gap, newest} end`. Returns `{state, packets}`.
  """
  def reconcile(state, desired, touched \\ :all, frames)

  def reconcile(state, desired, touched, frames) when map_size(desired) <= @max_visible do
    bars = state.bars
    {state, removed, resyncs} = membership(state, desired, touched)

    removal =
      if removed == [], do: [], else: [binary_packet(EntityPackets.remove(Enum.sort(removed)))]

    {state, updates} = forward(state, desired, resyncs, frames)
    {state, spawns} = spawn(state, desired)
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

  # Removals and resyncs among the examined ids; the others desired and not
  # tracked wait for a spawn.
  defp membership(state, desired, :all) do
    {state, removed} =
      Enum.reduce(state.tracked, {state, []}, fn {id, entry}, {state, removed} ->
        if is_map_key(desired, id),
          do: {state, removed},
          else: {drop(state, id, entry), [id | removed]}
      end)

    {state, resyncs} =
      Enum.reduce(state.tracked, {state, []}, fn {id, entry}, acc ->
        resync_changed(acc, id, entry, desired[id])
      end)

    waiting =
      for {id, _} <- desired, not is_map_key(state.tracked, id), into: MapSet.new(), do: id

    {%{state | waiting: waiting}, removed, resyncs}
  end

  defp membership(state, desired, touched) do
    Enum.reduce(touched, {state, [], []}, fn id, {state, removed, resyncs} ->
      case {state.tracked, desired} do
        {%{^id => entry}, %{^id => view}} ->
          {state, resyncs} = resync_changed({state, resyncs}, id, entry, view)
          {state, removed, resyncs}

        {%{^id => entry}, _} ->
          {drop(state, id, entry), [id | removed], resyncs}

        {_, %{^id => _}} ->
          {%{state | waiting: MapSet.put(state.waiting, id)}, removed, resyncs}

        _ ->
          {%{state | waiting: MapSet.delete(state.waiting, id)}, removed, resyncs}
      end
    end)
  end

  # An entity seen under another owner (its id survived a handoff), with a
  # new tracker (handed back to its section) or in another section: a player's
  # new section publishes it a tick before its position is there, and its
  # frames are then the new section's.
  defp resync_changed({state, packets}, id, entry, view) do
    state = frame(state, id, view)

    if view.epoch == entry.epoch and view.tracker == entry.tracker and
         region(view) == entry.region,
       do: {state, packets},
       else: resync(state, packets, id, view)
  end

  defp drop(state, id, entry) do
    %{
      state
      | tracked: Map.delete(state.tracked, id),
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

  defp track(state, id, entry) do
    counts =
      case state.tracked do
        %{^id => old} -> uncount(state.counts, old.region)
        _ -> state.counts
      end

    %{
      state
      | tracked: Map.put(state.tracked, id, entry),
        counts: Map.update(counts, entry.region, 1, &(&1 + 1))
    }
  end

  # Each tracked region's frames; a region read for the first time starts
  # at its entities' oldest view, one the observer fell behind on resyncs.
  defp forward(state, desired, resyncs, frames) do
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
          for({id, %{region: ^region}} <- state.tracked, do: id)
          |> Enum.reduce({state, packets}, fn id, {state, packets} ->
            resync(state, packets, id, desired[id])
          end)

        {region, {:ok, _, ticks}}, {state, packets} ->
          packets =
            Enum.reduce(ticks, packets, fn {tick, frame}, packets ->
              forward(frame, tick, region, state.tracked, packets)
            end)

          {state, packets}
      end)

    regions = Map.new(reads, fn {region, read} -> {region, elem(read, 1)} end)
    {%{state | regions: regions}, packets}
  end

  defp oldest(tracked, region) do
    for({_, %{region: ^region, since: since}} <- tracked, do: since) |> Enum.min(fn -> nil end)
  end

  # A frame's entries (`Valimc.Entity.Tracking`) of the entities this
  # observer tracks from `region` since before `tick`, newest first.
  defp forward(
         <<id::32-signed, packet::16, size::32, payload::binary-size(size), rest::binary>>,
         tick,
         region,
         tracked,
         packets
       ) do
    case tracked do
      %{^id => %{region: ^region, since: since}} when tick > since ->
        forward(rest, tick, region, tracked, [{packet, payload} | packets])

      _ ->
        forward(rest, tick, region, tracked, packets)
    end
  end

  defp forward(<<>>, _tick, _region, _tracked, packets), do: packets

  defp resync(state, packets, id, view) do
    entry = entry(view)
    {x, y, z} = view.base

    entity = %{
      entity_id: id,
      x: x,
      y: y,
      z: z,
      yaw: Map.get(view, :yaw, 0.0),
      pitch: Map.get(view, :pitch, 0.0),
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
  defp spawn(%{waiting: waiting} = state, _desired) when map_size(waiting) == 0,
    do: {state, []}

  defp spawn(state, desired) do
    state.waiting
    |> Enum.sort()
    |> Enum.reduce_while({state, [], 0, 0, []}, fn id, {state, packets, spawned, bytes, riders} ->
      view = desired[id]

      cond do
        view == nil or is_map_key(state.tracked, id) ->
          {:cont,
           {%{state | waiting: MapSet.delete(state.waiting, id)}, packets, spawned, bytes, riders}}

        true ->
          bundle = [view.spawn | List.wrap(view.metadata)]
          cost = Enum.reduce(bundle, 0, &(View.packet_bytes(&1) + &2))

          # One over the budget alone (an item holding books) goes by itself.
          if spawned >= @max_spawns or (spawned > 0 and bytes + cost > @max_bytes) do
            {:halt, {state, packets, spawned, bytes, riders}}
          else
            entry = entry(view)
            state = %{track(state, id, entry) | waiting: MapSet.delete(state.waiting, id)}
            state = state |> frame(id, view) |> bar(id, view)

            regions =
              Map.update(state.regions, entry.region, view.tick, &min(&1, view.tick))

            {:cont,
             {%{state | regions: regions}, Enum.reverse(bundle, packets), spawned + 1,
              bytes + cost, rider(view, riders)}}
          end
      end
    end)
    |> then(fn {state, packets, _, _, riders} ->
      {state, whole(Enum.reverse(packets) ++ seated(state, desired, Enum.uniq(riders)))}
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
  defp seated(state, desired, vehicles) do
    for id <- vehicles,
        is_map_key(state.tracked, id),
        %{passengers: [_ | _] = passengers} <- [desired[id]],
        do: binary_packet(EntityPackets.passengers(id, passengers))
  end

  defp entry(view),
    do: %{epoch: view.epoch, tracker: view.tracker, since: view.tick, region: region(view)}

  defp region(view), do: Grid.region_key(view.chunk)

  defp binary_packet({id, payload}), do: {id, IO.iodata_to_binary(payload)}
end
