defmodule Valimc.ChunkViewTest do
  use ExUnit.Case, async: true
  alias Valimc.Protocol.ClientInformation
  alias Valimc.Session.ChunkSender
  alias Valimc.Player.ChunkView

  # Views and their differences are the `chunk_view` oracle stage.
  test "a region intersects the view when any of its chunks is tracked" do
    view = {{0, 0}, 2}
    assert ChunkView.intersects?(view, {3, 3, 10, 10})
    refute ChunkView.intersects?(view, {4, 0, 10, 10})
    refute ChunkView.intersects?(nil, {0, 0, 1, 1})
  end

  test "the sender paces batches like vanilla's PlayerChunkSender" do
    sender = %ChunkSender{}
    assert ChunkSender.batch_size(sender) == 0
    sender = ChunkSender.tick(sender)
    assert ChunkSender.batch_size(sender) == 9
    sender = ChunkSender.sent(sender, 9)
    # One unacknowledged batch until the first acknowledgement.
    assert ChunkSender.batch_size(ChunkSender.tick(sender)) == 0

    sender = ChunkSender.acknowledged(sender, <<20.5::float-32>>)
    assert sender.quota == 1.0 and sender.max_unacknowledged == 10
    sender = ChunkSender.tick(sender)
    assert ChunkSender.batch_size(sender) == 20

    # Up to ten unacknowledged batches; a tick's quota caps at one tick's worth.
    sender =
      Enum.reduce(1..10, sender, fn _, s -> s |> ChunkSender.tick() |> ChunkSender.sent(20) end)

    assert sender.unacknowledged == 10 and ChunkSender.batch_size(ChunkSender.tick(sender)) == 0
    assert ChunkSender.tick(%ChunkSender{desired: 5.0, quota: 4.5}).quota == 5.0

    for {payload, rate} <- [
          {<<0.0::float-32>>, 0.01},
          {<<-3.0::float-32>>, 0.01},
          {<<1000.0::float-32>>, 64.0},
          {<<0x7F800000::32>>, 64.0},
          {<<0xFF800000::32>>, 0.01},
          {<<0x7FC00000::32>>, 0.01}
        ] do
      assert_in_delta ChunkSender.acknowledged(%ChunkSender{}, payload).desired, rate, 1.0e-6
    end

    # A slow client gets one chunk every fourth tick at a quarter chunk per tick.
    slow = ChunkSender.acknowledged(%ChunkSender{unacknowledged: 2}, <<0.25::float-32>>)
    slow = Enum.reduce(1..3, slow, fn _, s -> ChunkSender.tick(s) end)
    assert ChunkSender.batch_size(slow) == 0
    assert ChunkSender.batch_size(ChunkSender.tick(slow)) == 1
  end

  test "a chunk that is about to change goes out first, past the quota" do
    alias Valimc.Protocol.Codec
    alias Valimc.Session.{Events, PendingChunks, Replication}

    # Without quota both would wait: the change of {0, 0} came first.
    state = %{
      phase: :play,
      teleport_pending: false,
      socket: nil,
      threshold: nil,
      player: %{dimension: :overworld},
      chunks: MapSet.new(),
      chest_lids: %Valimc.World.ChestLidReplication{},
      pending: PendingChunks.put(PendingChunks.new(), [{0, 0}, {1, 0}]),
      chunk_sender: %ChunkSender{ready: %{{0, 0} => "first", {1, 0} => "second", {9, 9} => "out"}}
    }

    Codec.open_outbox()
    after_change = Events.view(state, {:block_batch, [{{0, 0}, "change"}]})
    written = Codec.take_outbox() |> Enum.reverse() |> Enum.map(&IO.iodata_to_binary(elem(&1, 1)))

    assert [batch, "change"] = written
    assert batch =~ "first"
    assert after_change.chunks == MapSet.new([{0, 0}])
    assert PendingChunks.size(after_change.pending) == 1
    assert Map.keys(after_change.chunk_sender.ready) == [{1, 0}, {9, 9}]

    # One out of the view is only forgotten, and before the player stands nothing is sent.
    Codec.open_outbox()
    assert Replication.send_ready(state, [{9, 9}]).chunks == MapSet.new()
    waiting = Replication.send_ready(%{state | teleport_pending: true}, [{0, 0}])
    assert waiting.chunks == MapSet.new() and not is_map_key(waiting.chunk_sender.ready, {0, 0})
    assert Codec.take_outbox() == []
  end

  test "client information decodes vanilla's layout and rejects malformed settings" do
    payload = fn language, distance, tail ->
      IO.iodata_to_binary([Valimc.Protocol.Wire.string(language), <<distance::signed-8>>, tail])
    end

    settings = <<0, 1, 0x7F, 1, 0, 1, 0>>

    assert {:ok, %{language: "en_us", view_distance: 12, main_hand: 1, allows_listing: true}} =
             ClientInformation.decode(payload.("en_us", 12, settings))

    assert {:ok, %{view_distance: -3}} = ClientInformation.decode(payload.("nl_nl", -3, settings))

    for bad <- [
          payload.(String.duplicate("a", 17), 8, settings),
          payload.("en_us", 8, settings <> <<0>>),
          payload.("en_us", 8, binary_part(settings, 0, 5)),
          <<0xFF, 0xFF>>,
          <<>>
        ] do
      assert ClientInformation.decode(bad) == {:error, :invalid_client_information}
    end
  end
end

defmodule Valimc.ChunkViewTest.Serial do
  # Changes the server view distance, which every connection reads.
  use ExUnit.Case, async: false
  alias Valimc.Player.ChunkView

  setup do
    old = Application.fetch_env!(:valimc, :view_distance)
    Application.put_env(:valimc, :view_distance, 10)
    on_exit(fn -> Application.put_env(:valimc, :view_distance, old) end)
  end

  test "the requested distance clamps between 2 and the server's, which clamps to 2..32" do
    assert Enum.map([-128, 0, 1, 2, 6, 10, 16, 127], &ChunkView.distance/1) ==
             [2, 2, 2, 2, 6, 10, 10, 10]

    for {setting, server} <- [{1, 2}, {2, 2}, {12, 12}, {40, 32}] do
      Application.put_env(:valimc, :view_distance, setting)
      assert ChunkView.server_distance() == server
      assert ChunkView.distance(127) == server
    end
  end
end
