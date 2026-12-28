defmodule Valimc.TrackingPublicationCacheTest do
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, NativeMobs, Publication, Store, Tracking}

  defp create(type, store \\ Store.new()) do
    {:ok, body} = Body.new(type)

    {:ok, store, {_, id, _}} =
      Store.create_record(
        store,
        {0, 0},
        Store.body_record(body, <<1::128>>, {0.5, 64.0, 0.5})
      )

    {tracking, publication} = pass(%Tracking{}, store.views, 0, nil)
    assert %{{0, 0} => %{^id => _}} = publication.rows
    {store, id, tracking}
  end

  defp pass(tracking, views, tick, simulated, outgoing \\ nil),
    do: Tracking.pass(tracking, views, {%{}, %{}}, outgoing, tick, simulated: simulated)

  defp frame(publication),
    do: publication.frame |> Tracking.decode() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  test "a static section publishes nothing; its trackers tick only in simulated chunks" do
    {store, id, tracking} = create("minecraft:cow")
    here = MapSet.new([{0, 0}])

    # The new tracker ticks once (its view is new), then every tick in a
    # simulated chunk: an unchanged position goes out every 60 ticks.
    sent =
      Enum.reduce(1..121, {tracking, []}, fn tick, {tracking, sent} ->
        {tracking, publication} = pass(tracking, store.views, tick, here)
        assert publication.rows == %{} and publication.sources == []
        {tracking, if(publication.frame == <<>>, do: sent, else: [tick | sent])}
      end)
      |> elem(1)
      |> Enum.reverse()

    assert sent == [1, 61, 121]
    assert frame(elem(pass(tracking, store.views, 1, here), 1))[id] != nil

    # Outside simulated chunks only a changed view ticks its tracker.
    {quiet, _} = pass(tracking, store.views, 1, MapSet.new())

    Enum.reduce(2..130, quiet, fn tick, tracking ->
      {tracking, publication} = pass(tracking, store.views, tick, MapSet.new())
      assert publication == %{views: %{}, rows: %{}, sources: [], sheets: [], frame: <<>>}
      tracking
    end)
  end

  test "a tracker left alone while its entity rests sends what one ticked every tick does" do
    for type <- ["minecraft:minecart", "minecraft:arrow", "minecraft:cow"] do
      {store, id, tracking} = create(type)
      here = MapSet.new([{0, 0}])
      :rand.seed(:exsss, {5, 6, 7})

      Enum.reduce(1..900, {tracking, tracking, store.views}, fn tick, {rests, ticks, views} ->
        views =
          if :rand.uniform(45) == 1 do
            {x, y, z} = views[id].at
            put_in(views[id].at, {x + :rand.uniform(3) / 100, y, z})
          else
            views
          end

        # One whose view may have changed is ticked, whatever its interval.
        ticks = %{ticks | pending: MapSet.new([id])}
        {rests, a} = pass(rests, views, tick, here)
        {ticks, b} = pass(ticks, views, tick, here)
        assert a == b, "#{type} at #{tick}"
        {rests, ticks, views}
      end)
    end
  end

  test "moves, data, colliders, a new tracker and removal rewrite the rows they touch" do
    # A native shulker, as an owner's is; its section changes it.
    {store, id, tracking} =
      create("minecraft:shulker", %{Store.new() | native: NativeMobs.new({0, 0})})

    ref = store.native.ref
    before = Tracking.published(tracking, id)

    change = fn store, {:ok, {_, events, {position, row}}}, at ->
      Store.native_change(store, id, at || position, row, events)
    end

    store = change.(store, Valimc.Native.mob_section_data(ref, id, :peek_amount, 1.0), nil)
    {tracking, publication} = pass(tracking, store.views, 1, MapSet.new())
    assert [{^id, _}] = publication.sources
    assert %{{0, 0} => %{^id => row}} = publication.rows
    refute row.collider == before.collider
    assert publication.views == %{id => row}

    named = Valimc.Native.mob_section_name(ref, id, Valimc.Text.literal("shell"))
    store = change.(store, named, {20.5, 64.0, 0.5})

    {tracking, publication} = pass(tracking, store.views, 2, MapSet.new())
    assert publication.rows[{0, 0}] == %{}
    assert %{^id => %{at: {20.5, 64.0, 0.5}}} = publication.rows[{1, 0}]

    reset = elem(pass(%Tracking{}, store.views, 2, nil), 0)
    refute Tracking.published(reset, id).tracker == Tracking.published(tracking, id).tracker

    departure = %{records: [Map.put(Store.record(store.entries[id]), :entity_id, id)]}
    {leaving, publication} = pass(tracking, %{}, 3, MapSet.new(), departure)
    assert publication.rows == %{} and publication.sources == [{id, nil}]
    assert Tracking.published(leaving, id).at == {20.5, 64.0, 0.5}
    {cleared, publication} = pass(leaving, %{}, 4, MapSet.new())
    assert publication.rows == %{{1, 0} => %{}}
    assert Tracking.published(cleared) == %{} and cleared.trackers == %{}
  end

  test "a native mob that only moved changes its sheet alone, over which its rows are read" do
    epoch = make_ref()
    table = :ets.new(:publication, [:set])
    :ok = Publication.init(table, epoch)

    {store, id, _} = create("minecraft:cow", %{Store.new() | native: NativeMobs.new({0, 0})})

    follow = fn tracking, store, tick, opts ->
      opts = [native: store.native] ++ opts

      {tracking, publication} =
        Tracking.pass(tracking, store.views, {%{}, %{}}, nil, tick, opts)

      :ok = Publication.publish(table, epoch, tick, publication)
      {tracking, publication}
    end

    {tracking, publication} = follow.(%Tracking{}, store, 0, [])
    assert [{{0, 0}, _, _}] = publication.sheets
    [spawned] = Map.values(Publication.views(table, {0, 0}))
    assert %{at: {0.5, 64.0, 0.5}, base: {0.5, 64.0, 0.5}, box: box} = spawned
    assert <<^id::32-signed, 0, _::binary>> = Publication.sights(table, {0, 0})
    {_, revision} = Publication.revision(table)
    route = fn _ -> {self(), nil, %{publication: table}} end
    look = &Valimc.World.EntityViews.read([{:overworld, 0, 0}], [{0, 0}], &1, route)
    {%{^id => ^spawned}, cache} = look.(%{})

    move = fn store, {x, y, z} = at ->
      stance = {at, {90.0, 10.0, 80.0}, {0.1, 0.0, 0.2}, true}
      {:ok, _} = Valimc.Native.mob_section_sync(store.native.ref, id, stance, 0)
      floats = for f <- [x, y, z, 90.0, 10.0, 80.0, 0.1, 0.0, 0.2], into: <<>>, do: <<f::float>>
      Store.native_moves(store, <<id::32-signed, floats::binary, 1>>)
    end

    here = [simulated: MapSet.new([{0, 0}, {1, 0}]), mask: :all]
    moved = move.(store, {3.5, 65.0, 0.5})
    assert moved.views === store.views
    {tracking, publication} = follow.(tracking, moved, 1, here)
    assert %{views: v, rows: r, sources: [], sheets: [{{0, 0}, _, _}]} = publication
    assert v == %{} and r == %{} and publication.frame != <<>>
    assert {_, later} = Publication.revision(table)
    assert later > revision and Publication.index(table) == %{{0, 0} => later}

    assert %{^id => row} = Publication.views(table, {0, 0})
    assert %{at: {3.5, 65.0, 0.5}, base: {3.5, 65.0, 0.5}, tick: 1, yaw: 90.0} = row
    assert elem(row.box, 0) == elem(box, 0) + 3 and row.spawn != spawned.spawn
    assert Tracking.published(tracking, id) == Map.delete(row, :tick)
    assert {%{^id => ^row}, _} = look.(cache)

    view = Publication.view(table, id)
    assert %{at: {3.5, 65.0, 0.5}, head_yaw: 80.0, velocity: {0.1, 0.0, 0.2}} = view
    assert %{yaw: 90.0, pitch: 10.0, head_yaw: 80.0, on_ground: true} = view.body
    assert Publication.source(table) == %{id => view}

    # Another chunk's now, and then leaving: frozen where it last was.
    away = move.(moved, {17.5, 65.0, 0.5})
    {tracking, publication} = follow.(tracking, away, 2, here)
    assert [{{0, 0}, <<>>, <<>>}, {{1, 0}, _, _}] = Enum.sort(publication.sheets)
    assert Publication.views(table, {0, 0}) == %{} and Publication.sights(table, {0, 0}) == <<>>
    assert %{^id => %{at: {17.5, 65.0, 0.5}}} = Publication.views(table, {1, 0})

    _ = Valimc.Native.mob_section_remove(store.native.ref, [id])
    departure = %{records: [%{entity_id: id}]}

    {tracking, publication} =
      Tracking.pass(tracking, %{}, {%{}, %{}}, departure, 3, [native: store.native] ++ here)

    :ok = Publication.publish(table, epoch, 3, publication)
    assert %{^id => %{at: {17.5, 65.0, 0.5}} = left} = Publication.views(table, {1, 0})
    assert left.tracker == row.tracker
    assert <<^id::32-signed, 0, _::binary>> = Publication.sights(table, {1, 0})
    {_, publication} = follow.(tracking, %{store | views: %{}}, 4, here)
    assert publication.rows == %{{1, 0} => %{}} and Publication.index(table) == %{}
  end
end
