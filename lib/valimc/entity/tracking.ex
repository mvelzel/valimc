defmodule Valimc.Entity.Tracking do
  @moduledoc """
  An owner's replication state for its entities (VMC-077h, VMC-081i): one
  tracker per entity, the spawn packet at each tracker's base, what observers
  read of each entity (its row view), and the views of entities leaving in
  the outgoing handoff, kept until it clears so observers do not lose them on
  the way.

  It lives beside the entity store, never in it: planning workers copy the
  store, and a tracker must never go back to what clients already passed.

  A native mob's tracker lives on its section's slot (`valimc_core::tracker`,
  `Native.mob_sections_track/2`); this module keeps its Elixir half (`natives`:
  the last entity event and data shown). Every other entity's is a
  `Valimc.Entity.Tracker`. The section also writes where its mobs are and what
  an observer spawns each with, a sheet a chunk (`sheets`,
  `Valimc.Entity.Sheet`): a mob that only moved changes no view and no row here.

  Each pass works on what changed: the store's views are compared with the
  last pass's (an untouched store is the same term, so a static section
  costs nothing), only changed entities are projected again and only their
  chunks' rows are rewritten, and on a tick only the trackers of entities in
  simulated chunks (vanilla's entity-ticking chunks) and of entities whose
  view changed tick. Each tick's packets form one frame, a binary of entries
  `<<entity id::32, packet id::16, size::32, payload::binary-size(size)>>`
  encoded once for every observer; `tick` is the last tick tracked, which
  every view published carries.

  The trackers of still entities (`Body.still?/1`, VMC-051c) are kept apart
  (`stills`) and tick only once their view changed: a wall of frames costs a
  tick nothing.
  """
  alias Valimc.Entity.{Hanging, NativeBody, NativeMobs, Shared, Sheet, Tracker, View}
  alias Valimc.Protocol.Packets

  defstruct trackers: %{},
            stills: %{},
            natives: %{},
            sheets: %{},
            spawns: %{},
            departing: %{},
            last: %{},
            players: %{},
            published: %{},
            chunks: %{},
            pending: MapSet.new(),
            fresh: [],
            tick: 0

  @packets ~w(add_entity set_entity_motion entity_position_sync move_entity_pos
              move_entity_pos_rot move_entity_rot rotate_head)

  @doc "The packet ids a native tracker writes (`valimc_core::tracker::PacketIds`)."
  def packet_ids,
    do: @packets |> Enum.map(&elem(Packets.packet(&1, <<>>), 0)) |> List.to_tuple()

  @doc """
  One pass at `tick` over the store's `views` and the players standing in
  the section (`players`: `{views, frame}`), with the outgoing handoff
  `outgoing`. `opts`:

  - `native`: the section's native mobs (`NativeMobs`), nil where it has none;
  - `simulated`: the chunks whose entities' trackers tick (a MapSet), or nil
    for a publication between ticks, where no tracker ticks, and `mask`, the
    same as the native mobs' mask (`NativeMobs.simulated_mask/2`, or `:all`).

  Returns `{tracking, publication}`: what observers read of the entities that
  changed (`views`, `%{id => view | nil}`), the chunks where one did with all
  they hold (`rows`, `%{chunk => %{id => view}}`, empty for one that holds
  nothing now), the store views whose source changed (`[{id, view | nil}]`),
  the sheets of the chunks where a native mob did
  (`[{chunk, sheet, sights}]`, empty for one that holds none now) and the
  frame.
  """
  def pass(tracking, views, players, outgoing, tick, opts \\ []) do
    {tracking, pass} = begin(tracking, views, players, outgoing, tick, opts)
    finish(tracking, pass, [pass] |> follow() |> hd())
  end

  @doc """
  The first part of `pass/6`: `{tracking, pass}`. `follow/1` runs the trackers of
  the native mobs of several passes at once, and `finish/3` ends one.
  """
  def begin(tracking, views, players, outgoing, tick, opts) do
    native = Keyword.get(opts, :native)
    {changed, removed} = diff(tracking.last, views)
    {tracking, refresh} = sync(tracking, views, changed, removed, outgoing)

    {tracking, frame, respawned, run, mask} =
      case Keyword.get(opts, :simulated) do
        nil ->
          {tracking, [], [], [], 0}

        simulated ->
          mask = Keyword.get(opts, :mask, 0)
          {natives, run} = named(tracking, views, native, simulated)
          tracking = %{tracking | tick: tick, natives: natives}
          {tracking, frame, respawned} = tick_trackers(tracking, views, simulated)
          {tracking, frame, respawned, run, mask}
      end

    # Without any sheet of the section's mobs here (a tracking that starts over)
    # it gives them all.
    call =
      if native != nil and (mask != 0 or changed != [] or removed != []) do
        fresh = tracking.fresh |> Enum.reverse() |> IO.iodata_to_binary()
        {native, mask, fresh, run, tracking.sheets == %{}}
      end

    {tracking,
     %{
       views: views,
       players: players,
       changed: changed,
       removed: removed,
       refresh: refresh ++ respawned,
       frame: frame,
       native: native != nil,
       mobs: map_size(tracking.natives),
       call: call
     }}
  end

  @doc "What the sections of `passes` (`begin/6`) say of their own mobs' trackers, in order."
  def follow(passes) do
    waiting = for %{call: call} = pass when call != nil <- passes, do: pass
    mobs = Enum.sum_by(waiting, & &1.mobs)
    followed = NativeMobs.track(Enum.map(waiting, & &1.call), mobs, packet_ids_cached())
    followed(passes, followed)
  end

  defp followed([%{call: nil} | passes], followed), do: [nil | followed(passes, followed)]
  defp followed([_ | passes], [one | followed]), do: [one | followed(passes, followed)]
  defp followed([], []), do: []

  @doc "The end of `pass/6`: what `begin/6` and `follow/1` left to do."
  def finish(tracking, pass, followed) do
    %{views: views, players: {player_views, player_frame}, changed: changed} = pass

    {tracking, native_frame, sheets} =
      case followed do
        nil ->
          {tracking, [], []}

        {frame, sheets} ->
          {%{tracking | sheets: sheets(tracking, sheets), fresh: []}, frame, sheets}
      end

    {tracking, chunks, seen} = refresh(tracking, views, pass.refresh, pass.native)
    {tracking, chunks, seen} = refresh_players(tracking, player_views, chunks, seen)

    # A body's entity events are its tracker's, not its readers'.
    sources =
      Enum.map(changed, &{&1, quiet(views[&1])}) ++ Enum.map(pass.removed, &{&1, nil})

    publication = %{
      views: seen,
      rows: rows(tracking, chunks),
      sources: sources,
      sheets: sheets,
      frame: IO.iodata_to_binary([pass.frame, native_frame | encode_frame(player_frame)])
    }

    {%{tracking | last: views}, publication}
  end

  @doc """
  Whether a tick's pass has nothing to do: the store's views and the
  players' rows are the terms the last pass saw, nothing waits, and no
  tracker stands in a simulated chunk.
  """
  def idle?(tracking, views, {player_views, player_frame}, simulated) do
    views === tracking.last and player_views === tracking.players and player_frame == %{} and
      tracking.departing == %{} and tracking.fresh == [] and MapSet.size(tracking.pending) == 0 and
      (MapSet.size(simulated) == 0 or (tracking.trackers == %{} and tracking.natives == %{}))
  end

  @doc """
  An idle tracking (`idle?/4`) over `views` and `player_views`, which equal
  what it last saw: `{:rebased, tracking}` keeping these terms where they
  are other terms than its own (a state copied in by message), so the
  next `idle?/4` finds them identical without comparing them, else
  `:same`.
  """
  def same(%__MODULE__{} = tracking, views, player_views) do
    if :erts_debug.same(tracking.last, views) and :erts_debug.same(tracking.players, player_views),
      do: :same,
      else: {:rebased, %{tracking | last: views, players: player_views}}
  end

  @doc """
  A tracking that came in a message with a store: what it and the store's views,
  `views` before and `shared` after `Valimc.Entity.Shared.bodies/1`, have alike is
  one term again.
  """
  def shared(%__MODULE__{} = tracking, views, shared) do
    natives =
      Map.new(tracking.natives, fn {id, stub} ->
        {id, %{stub | shown: Shared.term(stub.shown)}}
      end)

    last = if tracking.last === views, do: shared, else: Shared.bodies(tracking.last)
    %{tracking | natives: natives, last: last}
  end

  defp quiet(%{events: [_ | _]} = view), do: %{view | events: []}
  defp quiet(view), do: view

  # The ids whose view is new or another term, and the ids gone.
  defp diff(last, views) when last === views, do: {[], []}

  defp diff(last, views) do
    {changed, added} =
      Enum.reduce(views, {[], 0}, fn {id, view}, {changed, added} = acc ->
        case last do
          %{^id => ^view} -> acc
          %{^id => _} -> {[id | changed], added}
          _ -> {[id | changed], added + 1}
        end
      end)

    removed =
      if map_size(last) + added == map_size(views),
        do: [],
        else: for({id, _} <- last, not is_map_key(views, id), do: id)

    {changed, removed}
  end

  # New entities get a tracker and gone ones lose it, except those leaving in
  # the outgoing handoff: their last view stays published, frozen, until it
  # clears, and an item a rejected merge returns keeps its tracker.
  defp sync(tracking, views, changed, removed, outgoing) do
    leaving =
      case outgoing do
        %{records: records} -> MapSet.new(records, &Map.get(&1, :entity_id))
        nil -> MapSet.new()
      end

    {tracking, refresh} =
      Enum.reduce(removed, {tracking, []}, fn id, {t, refresh} ->
        if MapSet.member?(leaving, id),
          do: {depart(t, id), [id | refresh]},
          else: {forget(t, id), [id | refresh]}
      end)

    # Departed entities whose handoff cleared.
    {tracking, refresh} =
      Enum.reduce(tracking.departing, {tracking, refresh}, fn {id, _}, {t, refresh} ->
        if MapSet.member?(leaving, id) or is_map_key(views, id),
          do: {t, refresh},
          else: {forget(t, id), [id | refresh]}
      end)

    Enum.reduce(changed, {tracking, refresh}, fn id, {t, refresh} ->
      view = views[id]
      native = match?(%NativeBody{}, Map.get(view, :body))

      t =
        cond do
          native and is_map_key(t.natives, id) and not is_map_key(t.departing, id) ->
            t

          not native and (is_map_key(t.trackers, id) or is_map_key(t.stills, id)) ->
            %{t | departing: Map.delete(t.departing, id)}

          true ->
            start(forget(t, id), id, view, native)
        end

      {%{t | pending: MapSet.put(t.pending, id)}, [id | refresh]}
    end)
  end

  # One leaving is published where it last was.
  defp depart(t, id) do
    view = t.last[id]

    with %{^id => stub} <- t.natives, entry when entry != nil <- entry(t, view.chunk, id) do
      %{base: base, spawn: spawn, tracker: tracker} = Sheet.row(t.published[id], entry)

      %{
        t
        | departing: Map.put(t.departing, id, Sheet.view(view, entry)),
          spawns: Map.put(t.spawns, id, spawn),
          natives: Map.put(t.natives, id, %{stub | base: base, incarnation: tracker})
      }
    else
      _ -> %{t | departing: Map.put(t.departing, id, view)}
    end
  end

  defp entry(t, chunk, id) do
    case t.sheets do
      %{^chunk => sheet} -> Sheet.find(sheet, id)
      _ -> nil
    end
  end

  defp forget(t, id),
    do: %{
      t
      | trackers: Map.delete(t.trackers, id),
        stills: Map.delete(t.stills, id),
        natives: Map.delete(t.natives, id),
        spawns: Map.delete(t.spawns, id),
        departing: Map.delete(t.departing, id),
        pending: MapSet.delete(t.pending, id)
    }

  defp start(t, id, view, true) do
    {x, y, z} = view.at
    {vx, vy, vz} = view.velocity
    angle = &Valimc.Protocol.EntityPackets.angle/1
    incarnation = System.unique_integer([:positive, :monotonic])

    fresh =
      <<id::32-signed, x::float-64, y::float-64, z::float-64, vx::float-64, vy::float-64,
        vz::float-64, if(view.on_ground, do: 1, else: 0), angle.(view.yaw), angle.(view.pitch),
        angle.(view.head_yaw), incarnation::64-signed>>

    native = %{
      base: view.at,
      incarnation: incarnation,
      event_seq: last_event(view),
      shown: view.body.shown,
      kept: view.body.preserved
    }

    %{
      t
      | natives: Map.put(t.natives, id, native),
        spawns: Map.put(t.spawns, id, View.spawn(view, view.at, view.velocity)),
        fresh: [fresh | t.fresh]
    }
  end

  defp start(t, id, view, false) do
    tracker =
      case view do
        %{kind: kind} when kind in [:mob, :object] ->
          Tracker.new_body(view)

        _ ->
          %{
            Tracker.new(view.at, view.velocity, view.on_ground)
            | previous: view.velocity,
              metadata: view.metadata_revision
          }
      end

    t = %{t | spawns: Map.put(t.spawns, id, View.spawn(view, view.at, view.velocity))}

    if view.kind == :object and Valimc.Entity.Body.still?(view.type),
      do: %{t | stills: Map.put(t.stills, id, tracker)},
      else: %{t | trackers: Map.put(t.trackers, id, tracker)}
  end

  defp last_event(%{events: [_ | _] = events}), do: events |> List.last() |> elem(0)
  defp last_event(_view), do: 0

  defp new_events(view, after_seq),
    do: for({seq, packet} <- view.events, seq > after_seq, do: packet)

  # The trackers of entities in simulated chunks and of those whose view
  # changed since the last tick: `{tracking, frame, respawned ids}`.
  defp tick_trackers(tracking, views, simulated) do
    pending = tracking.pending
    {stills, spawns, still_frame, still_respawned} = tick_stills(tracking, views, pending)
    tracking = %{tracking | stills: stills, spawns: spawns}

    # Without simulated chunks only the changed ones tick.
    candidates =
      if MapSet.size(simulated) == 0,
        do:
          for(id <- pending, tracker = tracking.trackers[id], tracker != nil, do: {id, tracker}),
        else: tracking.trackers

    {trackers, spawns, frame, respawned} =
      Enum.reduce(candidates, {tracking.trackers, tracking.spawns, [], []}, fn
        {id, tracker}, acc ->
          case views do
            %{^id => view} ->
              if MapSet.member?(pending, id) or
                   (not Tracker.idle?(tracker, tracking.tick) and
                      MapSet.member?(simulated, view.chunk)),
                 do: tick_one(acc, id, Tracker.counted(tracker, tracking.tick), view),
                 else: acc

            _ ->
              acc
          end
      end)

    tracking = %{tracking | trackers: trackers, spawns: spawns, pending: MapSet.new()}
    {tracking, [still_frame | frame], still_respawned ++ respawned}
  end

  defp tick_stills(%{stills: stills, spawns: spawns}, _views, _pending) when stills == %{},
    do: {stills, spawns, [], []}

  defp tick_stills(tracking, views, pending) do
    Enum.reduce(pending, {tracking.stills, tracking.spawns, [], []}, fn id, acc ->
      with %{^id => tracker} <- tracking.stills, %{^id => view} <- views do
        tick_one(acc, id, tracker, view)
      else
        _ -> acc
      end
    end)
  end

  defp tick_one({trackers, spawns, frame, respawned}, id, tracker, view) do
    {next, packets} = tick(tracker, view)

    {spawns, respawned} =
      if next.base != tracker.base or next.movement != tracker.movement or
           next.rotation != tracker.rotation or next.head != tracker.head,
         do: {Map.put(spawns, id, View.spawn(view, next.base, next.movement)), [id | respawned]},
         else: {spawns, respawned}

    frame = if packets == [], do: frame, else: [encode(id, packets) | frame]
    {Map.put(trackers, id, next), spawns, frame, respawned}
  end

  defp tick(tracker, %{kind: kind} = view) when kind in [:mob, :object] do
    {next, packets} = Tracker.tick_body(tracker, view)
    {%{next | previous: view.velocity}, packets}
  end

  defp tick(tracker, view) do
    sync = sharp?(view, tracker)
    metadata = if view.metadata_revision != tracker.metadata, do: view.metadata
    {next, packets} = Tracker.tick(tracker, entity(view), sync, metadata)
    {%{next | previous: view.velocity, metadata: view.metadata_revision}, packets}
  end

  # The native mobs whose view changed, named to their section with their new
  # entity events and data changes, unless one stands in a simulated chunk with
  # neither, where its tracker ticks anyway: `{natives, run}`.
  defp named(%{natives: natives}, _views, native, _simulated)
       when native == nil or natives == %{},
       do: {natives, []}

  defp named(tracking, views, _native, simulated) do
    Enum.reduce(tracking.pending, {tracking.natives, []}, fn id, {natives, run} = acc ->
      with %{^id => stub} <- natives, %{^id => view} <- views do
        seq = last_event(view)
        events = if seq == stub.event_seq, do: [], else: new_events(view, stub.event_seq)
        %{shown: shown, preserved: kept} = view.body

        changes =
          if (shown == stub.shown and kept == stub.kept) or shown == nil or stub.shown == nil do
            []
          else
            old = %NativeBody{shown: stub.shown, preserved: stub.kept}
            NativeBody.shown_changes(id, old, view.body)
          end

        natives =
          if seq == stub.event_seq and shown === stub.shown and kept === stub.kept,
            do: natives,
            else: Map.put(natives, id, %{stub | event_seq: seq, shown: shown, kept: kept})

        if events == [] and changes == [] and MapSet.member?(simulated, view.chunk) do
          {natives, run}
        else
          {natives,
           [
             {id, IO.iodata_to_binary(encode(id, events)),
              IO.iodata_to_binary(encode(id, changes))}
             | run
           ]}
        end
      else
        _ -> acc
      end
    end)
  end

  defp sheets(tracking, changed) do
    Enum.reduce(changed, tracking.sheets, fn
      {chunk, <<>>, _}, sheets -> Map.delete(sheets, chunk)
      {chunk, sheet, _}, sheets -> Map.put(sheets, chunk, sheet)
    end)
  end

  defp packet_ids_cached do
    case :persistent_term.get({__MODULE__, :packet_ids}, nil) do
      nil ->
        ids = packet_ids()
        :persistent_term.put({__MODULE__, :packet_ids}, ids)
        ids

      ids ->
        ids
    end
  end

  # Projects `ids` again: `{tracking, changed chunks, changed views}`.
  defp refresh(tracking, views, ids, native) do
    Enum.reduce(ids, {tracking, %{}, %{}}, fn id, {t, chunks, seen} ->
      view = Map.get(views, id) || Map.get(t.departing, id)
      old = t.published[id]

      case view do
        nil ->
          {%{t | published: Map.delete(t.published, id)} |> unindex(id, old), touch(chunks, old),
           Map.put(seen, id, nil)}

        view ->
          {base, incarnation} = info(t, id)
          observed = project(view, t.spawns[id], base, incarnation)

          observed =
            if native and is_map_key(t.natives, id),
              do: sheeted(observed, view, not is_map_key(t.departing, id)),
              else: observed

          cond do
            observed == old ->
              {t, chunks, seen}

            old != nil and row_key(old) == row_key(observed) ->
              {%{t | published: Map.put(t.published, id, observed)},
               Map.put(chunks, row_key(observed), true), Map.put(seen, id, observed)}

            true ->
              t = %{t | published: Map.put(t.published, id, observed)} |> unindex(id, old)
              t = %{t | chunks: Map.update(t.chunks, row_key(observed), [id], &[id | &1])}

              {t, chunks |> touch(old) |> Map.put(row_key(observed), true),
               Map.put(seen, id, observed)}
          end
      end
    end)
  end

  defp refresh_players(tracking, players, chunks, seen) when players === tracking.players,
    do: {tracking, chunks, seen}

  defp refresh_players(tracking, players, chunks, seen) do
    old = tracking.players

    gone = for {id, _} <- old, not is_map_key(players, id), do: id

    {t, chunks, seen} =
      Enum.reduce(gone, {tracking, chunks, seen}, fn id, {t, chunks, seen} ->
        prior = t.published[id]

        {%{t | published: Map.delete(t.published, id)} |> unindex(id, prior),
         touch(chunks, prior), Map.put(seen, id, nil)}
      end)

    {t, chunks, seen} =
      Enum.reduce(players, {t, chunks, seen}, fn {id, view}, {t, chunks, seen} ->
        prior = t.published[id]

        if prior == view do
          {t, chunks, seen}
        else
          t = %{t | published: Map.put(t.published, id, view)}

          # In a crowd a chunk's list is long, and most stay in their chunk.
          t =
            if prior != nil and row_key(prior) == view.chunk do
              t
            else
              t = unindex(t, id, prior)
              %{t | chunks: Map.update(t.chunks, view.chunk, [id], &[id | &1])}
            end

          {t, chunks |> touch(prior) |> Map.put(view.chunk, true), Map.put(seen, id, view)}
        end
      end)

    {%{t | players: players}, chunks, seen}
  end

  defp touch(chunks, nil), do: chunks
  defp touch(chunks, view), do: Map.put(chunks, row_key(view), true)

  # The row an entity is published in: its chunk's, or its still entities'.
  defp row_key(%{kind: :object, type: type, chunk: {cx, cz} = chunk}),
    do: if(Valimc.Entity.Body.still?(type), do: {cx, cz, :still}, else: chunk)

  defp row_key(%{chunk: chunk}), do: chunk

  defp unindex(t, _id, nil), do: t

  defp unindex(t, id, view) do
    chunk = row_key(view)

    case t.chunks do
      %{^chunk => [^id]} -> %{t | chunks: Map.delete(t.chunks, chunk)}
      %{^chunk => ids} -> %{t | chunks: Map.put(t.chunks, chunk, List.delete(ids, id))}
      _ -> t
    end
  end

  defp rows(t, chunks) do
    Map.new(chunks, fn {chunk, _} ->
      {chunk, Map.new(Map.get(t.chunks, chunk, []), &{&1, t.published[&1]})}
    end)
  end

  # The tracker's base and incarnation, which rows carry.
  defp info(t, id) do
    case t.trackers do
      %{^id => tracker} ->
        {tracker.base, tracker.incarnation}

      _ ->
        %{base: base, incarnation: incarnation} = t.stills[id] || t.natives[id]
        {base, incarnation}
    end
  end

  @doc "What observers read of entity `id` (its row view, without `tick`), or nil."
  def published(tracking, id) do
    case tracking.published[id] do
      %{sheet: true, chunk: chunk} = row -> Sheet.row(row, entry(tracking, chunk, id))
      row -> row
    end
  end

  @doc "Every row view, by id."
  def published(tracking),
    do: Map.new(tracking.published, fn {id, _} -> {id, published(tracking, id)} end)

  @doc "One frame (a map of each entity's packets) as frame entries."
  def encode_frame(frame) when frame == %{}, do: []
  def encode_frame(frame), do: Enum.map(frame, fn {id, packets} -> encode(id, packets) end)

  @doc "Entity `id`'s `packets` as frame entries (iodata)."
  def encode(id, packets) do
    Enum.map(packets, fn {packet, payload} ->
      payload = IO.iodata_to_binary(payload)
      [<<id::32-signed, packet::16, byte_size(payload)::32>> | payload]
    end)
  end

  @doc "The packets of a frame binary as `[{entity id, {packet id, payload}}]` (tests)."
  def decode(<<id::32-signed, packet::16, size::32, payload::binary-size(size), rest::binary>>),
    do: [{id, {packet, payload}} | decode(rest)]

  def decode(<<>>), do: []

  # A native mob's row, read over its entry in its chunk's sheet (`sheet`; one
  # leaving has none any more), with its box's width and height where that is
  # all its box is made of.
  defp sheeted(row, %{type: type, body: body}, sheet) do
    size =
      if type not in Valimc.Entity.Store.mirrored(),
        do: {elem(body.dimensions, 0), elem(body.dimensions, 1)}

    Map.merge(row, %{sheet: sheet, size: size})
  end

  # What observers read: only the fields connections use, with the spawn,
  # the base it is at and the tracker's incarnation (`tracker`). An item's
  # `pickup_delay` is 0 once it can be picked up, else 1, so a delay
  # counting down does not rewrite its row every tick.
  defp project(view, spawn, base, incarnation) do
    common =
      Map.take(view, [
        :kind,
        :entity_id,
        :uuid,
        :epoch,
        :ownership_generation,
        :chunk,
        :at,
        :velocity,
        :on_ground,
        :metadata
      ])

    common = Map.merge(common, %{spawn: spawn, base: base, tracker: incarnation})

    case view do
      %{kind: :item, pickup_delay: delay} -> Map.put(common, :pickup_delay, min(delay, 1))
      %{kind: :orb} -> Map.merge(common, Map.take(view, [:value, :consumed]))
      # A body: what selectors and observers read (its type and range, rotation, life).
      %{kind: kind} when kind in [:mob, :object] -> Map.merge(common, body_fields(view))
      _ -> common
    end
  end

  defp body_fields(view) do
    {passengers, vehicle} = Valimc.Entity.Body.riding(view.body)

    view
    |> Map.take([:type, :yaw, :pitch, :alive])
    |> Map.put(:box, Valimc.Entity.Body.box(view.body, view.at))
    |> Map.put(:collider, Valimc.Entity.Body.collider(view.body, view.at))
    |> Map.put(:passengers, passengers)
    |> Map.put(:vehicle, vehicle)
    |> Map.put(:driven, Valimc.Entity.Body.driven?(view.body))
    |> Map.put(:range, Valimc.Data.EntityTypes.tracking_range(view.type))
    |> takeable(view)
    |> framed(view)
    |> led(view)
    |> boss_bar(view)
    |> multipart(view)
    |> quiet(view)
  end

  # One no parrot on a shoulder imitates (`Entity.isSilent`).
  defp quiet(fields, %{body: body}),
    do: if(Valimc.Entity.Body.silent?(body), do: Map.put(fields, :silent, true), else: fields)

  # The map in an item frame, which who sees the frame gets (VMC-051d3).
  defp framed(fields, %{type: type, body: body})
       when type in ["minecraft:item_frame", "minecraft:glow_item_frame"] do
    case Hanging.framed(body) do
      nil -> fields
      framed -> Map.put(fields, :framed, framed)
    end
  end

  defp framed(fields, _view), do: fields

  # Who leads a boat, whose use of it lets it go (VMC-097b).
  defp led(fields, %{body: body}) do
    case Valimc.Entity.Boat.held_by(body) do
      nil -> fields
      holder -> Map.put(fields, :led_by, holder)
    end
  end

  # The bar that goes when who sees the entity no longer does.
  defp boss_bar(fields, view) do
    case NativeBody.boss_bar(view.entity_id, view.type) do
      nil -> fields
      bar -> Map.put(fields, :boss_bar, bar)
    end
  end

  # Keep the bounded part boxes in the observation, rather than copying the
  # dragon's phase paths and flight history to every nearby player.
  defp multipart(fields, %{type: "minecraft:ender_dragon", body: body}),
    do: Map.put(fields, :dragon_parts, body |> Valimc.Entity.Dragon.boxes() |> List.to_tuple())

  defp multipart(fields, _view), do: fields

  # A stuck arrow a player may take (`AbstractArrow.playerTouch`): in the
  # ground, its shake over, its pickup rule not disallowed. The owner checks
  # again when one is taken.
  defp takeable(fields, %{type: type, body: %{data: data}})
       when type in ["minecraft:arrow", "minecraft:spectral_arrow"] do
    Map.put(
      fields,
      :takeable,
      data.in_ground and data.shake <= 0 and data.pickup != :disallowed
    )
  end

  # A trident too, and one with Loyalty on its way back (`ThrownTrident.tryPickup`:
  # its owner only, which the owner checks).
  defp takeable(fields, %{type: "minecraft:trident", body: %{data: data}}) do
    Map.put(
      fields,
      :takeable,
      (data.in_ground and data.shake <= 0 and data.pickup != :disallowed) or
        Map.get(data, :returning, false)
    )
  end

  defp takeable(fields, _view), do: fields

  # Vanilla's `needsSync` for an item: its motion changed sharply this tick.
  defp sharp?(%{kind: :item, velocity: {x, y, z}}, %{previous: {px, py, pz}}),
    do: (x - px) * (x - px) + (y - py) * (y - py) + (z - pz) * (z - pz) > 0.01

  defp sharp?(_view, _tracker), do: false

  defp entity(view) do
    {x, y, z} = view.at

    %{
      entity_id: view.entity_id,
      x: x,
      y: y,
      z: z,
      velocity: view.velocity,
      on_ground: view.on_ground
    }
  end
end
