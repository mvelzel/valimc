defmodule Valimc.EntityReplicationTest do
  use ExUnit.Case, async: true
  alias Valimc.Protocol.{Data, EntityPackets, ItemStack, Wire}
  alias Valimc.Entity.{Observer, Tracking, Store}

  # Views as an owner publishes them at tracking tick `tick`.
  defp views(count, tick \\ 0) do
    store =
      Enum.reduce(1..count, Store.new(), fn _, state ->
        {:ok, next, _} = Store.create(state, {0, 0}, ItemStack.new("stone"), {0.5, 64, 0.5})
        next
      end)

    {tracking, _} = Tracking.pass(%Tracking{}, store.views, {%{}, %{}}, nil, tick)

    tracking
    |> Tracking.published()
    |> Map.new(fn {id, view} -> {id, Map.put(view, :tick, tick)} end)
  end

  # The observer over the views a connection's sights name.
  defp reconcile(state, views, frames) do
    sights = Map.new(views, fn {id, view} -> {id, Observer.sight({:overworld, 0, 0}, view)} end)
    Observer.reconcile(state, sights, :all, frames, &Map.take(views, &1))
  end

  # A region's frame ring, as `EntityPublication.frames/2` reads it.
  defp ring(frames) do
    newest = frames |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> 0 end)

    fn _region, last ->
      if last == nil or last >= newest,
        do: {:ok, newest, []},
        else: {:ok, newest, Enum.filter(frames, fn {tick, _} -> tick > last end)}
    end
  end

  defp names(packets), do: Enum.map(packets, fn {id, _} -> Data.name(:play, :clientbound, id) end)

  test "an entity spawns from its row, then gets each later frame once, then is removed" do
    desired = views(1, 5)
    [{id, _}] = Map.to_list(desired)
    {packet_id, payload} = EntityPackets.move(id, {4096, 0, 0}, false)
    move = {packet_id, IO.iodata_to_binary(payload)}
    sent = fn -> IO.iodata_to_binary(Tracking.encode(id, [move])) end
    {state, packets} = reconcile(Observer.new(), desired, ring([]))

    assert names(packets) ==
             ["bundle_delimiter", "add_entity", "set_entity_data", "bundle_delimiter"]

    # Tick 5 is already in the spawn; tick 6 is forwarded, once.
    frames = ring([{5, sent.()}, {6, sent.()}])
    state = %{state | regions: %{{0, 0} => 4}}
    {state, packets} = reconcile(state, desired, frames)
    assert packets == [move]
    assert {^state, []} = reconcile(state, desired, frames)

    {state, packets} = reconcile(state, %{}, frames)
    assert names(packets) == ["remove_entities"] and state.tracked == %{}
    {1, rest} = Wire.take_varint(elem(hd(packets), 1))
    assert {^id, <<>>} = Wire.take_varint(rest)
  end

  test "an entity under another owner or tracker, or behind a gap, resyncs and is never respawned" do
    desired = views(1)
    [{id, view}] = Map.to_list(desired)
    {state, _} = reconcile(Observer.new(), desired, ring([]))

    # Handed back to its section: same owner, a new tracker.
    returned = %{id => %{view | tracker: view.tracker + 1}}
    {_, packets} = reconcile(state, returned, ring([]))
    assert names(packets) == ["entity_position_sync", "set_entity_motion", "set_entity_data"]
    handed = %{id => %{view | epoch: make_ref(), base: {3.5, 64.0, 0.5}, tick: 9}}
    {state, packets} = reconcile(state, handed, ring([]))
    assert names(packets) == ["entity_position_sync", "set_entity_motion", "set_entity_data"]
    assert state.tracked[id].since == 9

    # A player's new section published it a tick before its position got there:
    # the same owner and tracker, but now the frames of the other section.
    [{_, moved}] = Map.to_list(handed)
    moved = %{id => %{moved | chunk: {40, 0}, tick: 10}}
    {across, packets} = reconcile(state, moved, ring([]))
    assert names(packets) == ["entity_position_sync", "set_entity_motion", "set_entity_data"]
    assert across.tracked[id].region == Valimc.Data.Grid.region_key({40, 0})

    gap = fn _, _ -> {:gap, 100} end
    {state, packets} = reconcile(state, handed, gap)
    assert names(packets) == ["entity_position_sync", "set_entity_motion", "set_entity_data"]
    assert state.regions == %{{0, 0} => 100}
  end

  test "new entities are paced in id order and the maximum population leaves in one batch" do
    desired = Enum.reduce(1..4, %{}, fn _, acc -> Map.merge(acc, views(256)) end)
    assert map_size(desired) == 1024

    state =
      Enum.reduce(1..16, Observer.new(), fn _, state ->
        {next, packets} = reconcile(state, desired, ring([]))
        assert length(packets) == 130
        next
      end)

    assert map_size(state.tracked) == 1024
    {cleared, [packet]} = reconcile(state, %{}, ring([]))
    assert cleared.tracked == %{}
    assert Valimc.Entity.View.packet_bytes(packet) < 262_144
    assert {1024, _} = Wire.take_varint(elem(packet, 1))
  end
end
