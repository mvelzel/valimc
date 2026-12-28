defmodule Valimc.RegionLightTest do
  @moduledoc "Region owners keep vanilla light current and send it (VMC-022c, VMC-077c)."
  use ExUnit.Case, async: true
  import Bitwise
  alias Valimc.Protocol.{Data, Wire}
  alias Valimc.Data.Blocks, as: BlockRegistry
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup do
    nonce = System.unique_integer([:positive])
    key = {80_000 + rem(nonce, 3_333) * 3, 1850}
    base = Path.join(System.tmp_dir!(), "valimc-light-#{nonce}")
    TestScope.isolate(key, world_path: base, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key),
          do: TestScope.kill(pid)

      File.rm_rf(base)
    end)

    {rx, rz} = key
    size = Valimc.Data.Grid.region_size()
    {:ok, owner} = Valimc.TestWorld.owner(key)
    %{key: key, owner: owner, origin: {rx * size * 16, rz * size * 16}}
  end

  # One cell's level from a light image (26 sections from y −80, sky then block).
  defp level(image, kind, {x, y, z}) do
    section = div(y + 80, 16)
    layers = decode(image)
    {sky, block} = Enum.at(layers, section)
    layer = if kind == :sky, do: sky, else: block
    i = (y &&& 15) <<< 8 ||| (z &&& 15) <<< 4 ||| (x &&& 15)
    byte = :binary.at(layer, i >>> 1)
    if (i &&& 1) == 0, do: byte &&& 15, else: byte >>> 4
  end

  defp decode(<<>>), do: []

  defp decode(bytes) do
    {sky, rest} = take(bytes)
    {block, rest} = take(rest)
    [{sky, block} | decode(rest)]
  end

  defp take(<<1, value, rest::binary>>), do: {:binary.copy(<<value>>, 2048), rest}
  defp take(<<2, data::binary-size(2048), rest::binary>>), do: {data, rest}

  defp image(owner, chunk), do: Region.light_image(owner, chunk)

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  test "edits relight their surroundings, across chunk borders, and send light updates", ctx do
    {x0, z0} = ctx.origin
    Valimc.TestWorld.subscribe(MapSet.new([ctx.key]), MapSet.new())
    # Served chunks get light updates.
    _ = packet_light(Valimc.Data.Grid.chunk_key(x0 + 47, z0 + 40))
    _ = packet_light(Valimc.Data.Grid.chunk_key(x0 + 48, z0 + 40))
    glowstone = BlockRegistry.default_state("glowstone")
    # At the east edge of its chunk, so the light crosses into the next chunk.
    lamp = {x0 + 47, 70, z0 + 40}
    set(ctx.owner, %{lamp => glowstone})

    assert_receive {:event, {:block_batch, blocks}}
    refute Enum.any?(blocks, fn {_, frame} -> light_update?(frame) end)
    # After the block changes, for clients that have the chunk at the edge of their view.
    assert_receive {:event, {:block_batch, updates}}
    light = for {{:light, chunk}, frame} <- updates, light_update?(frame), do: {chunk, frame}
    assert Valimc.Data.Grid.chunk_key(x0 + 47, z0 + 40) in Enum.map(light, &elem(&1, 0))
    assert Valimc.Data.Grid.chunk_key(x0 + 48, z0 + 40) in Enum.map(light, &elem(&1, 0))
    # Each carries only its changed sections around the lamp, not the 26 of a
    # chunk packet.
    for {_, frame} <- light, do: assert(byte_size(payload(frame)) < 5 * 2048)

    here = image(ctx.owner, Valimc.Data.Grid.chunk_key(x0 + 47, z0 + 40))
    east = image(ctx.owner, Valimc.Data.Grid.chunk_key(x0 + 48, z0 + 40))
    assert level(here, :block, lamp) == 15
    assert level(here, :block, {x0 + 46, 70, z0 + 40}) == 14
    assert level(east, :block, {x0 + 48, 70, z0 + 40}) == 14
    assert level(east, :block, {x0 + 61, 70, z0 + 40}) == 1

    # A shaft through the grass and dirt opens the stone below to the sky.
    shaft = for y <- 50..63, into: %{}, do: {{x0 + 20, y, z0 + 20}, 0}
    set(ctx.owner, shaft)
    pit = image(ctx.owner, Valimc.Data.Grid.chunk_key(x0 + 20, z0 + 20))
    assert level(pit, :sky, {x0 + 20, 50, z0 + 20}) == 15

    # Removing the lamp takes its light away again.
    set(ctx.owner, %{lamp => 0})

    assert level(
             image(ctx.owner, Valimc.Data.Grid.chunk_key(x0 + 48, z0 + 40)),
             :block,
             {x0 + 48, 70, z0 + 40}
           ) == 0
  end

  # Light reaches a neighbour region's ring asynchronously: poll briefly.
  defp eventually(fun, _budget \\ nil), do: Valimc.TestWait.until(fun)

  test "light crosses region borders both ways, also when a neighbour loads later", ctx do
    {rx, rz} = ctx.key
    east = {rx + 1, rz}

    # In another group (the regionizer would merge them): light crosses by halo.
    TestScope.isolate(east,
      world_path: Valimc.config(:world_path, ctx.key),
      region_ticks: :manual,
      regionizer: false
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(east),
          do: TestScope.kill(pid)
    end)

    {:ok, neighbour} = Valimc.TestWorld.owner(east)
    {x0, z0} = ctx.origin
    edge = x0 + Valimc.Data.Grid.region_size() * 16 - 1
    glowstone = BlockRegistry.default_state("glowstone")
    lamp = {edge, 70, z0 + 40}
    across = {edge + 2, 70, z0 + 40}
    across_chunk = Valimc.Data.Grid.chunk_key(edge + 2, z0 + 40)
    # The neighbour's chunk was sent before the lamp, as to a player nearby.
    _ = packet_light(across_chunk)
    set(ctx.owner, %{lamp => glowstone})

    assert eventually(fn -> level(image(neighbour, across_chunk), :block, across) == 13 end)
    # A freshly joining player gets that light too, not a cached packet.
    expected =
      IO.iodata_to_binary(Valimc.Storage.Anvil.Light.packet(image(neighbour, across_chunk)))

    assert String.ends_with?(packet_light(across_chunk), expected)

    set(ctx.owner, %{lamp => 0})

    assert eventually(fn ->
             level(
               image(neighbour, Valimc.Data.Grid.chunk_key(edge + 2, z0 + 40)),
               :block,
               across
             ) == 0
           end)

    # A lamp in the neighbour, then this owner restarts: its hello brings the light back.
    set(neighbour, %{{edge + 1, 70, z0 + 40} => glowstone})
    {pid, _} = ctx.owner
    :ok = DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    assert eventually(fn ->
             level(
               image(owner, Valimc.Data.Grid.chunk_key(edge, z0 + 40)),
               :block,
               {edge - 1, 70, z0 + 40}
             ) ==
               13
           end)
  end

  test "light crosses section borders inside one group (VMC-077j)", ctx do
    {rx, rz} = ctx.key
    east = {rx + 1, rz}

    TestScope.isolate(east,
      world_path: Valimc.config(:world_path, ctx.key),
      region_ticks: :manual
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(east), do: TestScope.kill(pid)
    end)

    # Neighbours share a group (the regionizer, VMC-077j2).
    group = fn key -> elem(elem(Valimc.TestWorld.owner(key), 1), 0) end
    assert eventually(fn -> group.(east) == group.(ctx.key) end)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, neighbour} = Valimc.TestWorld.owner(east)
    {x0, z0} = ctx.origin
    edge = x0 + Valimc.Data.Grid.region_size() * 16 - 1
    glowstone = BlockRegistry.default_state("glowstone")
    across = {edge + 2, 70, z0 + 40}
    across_chunk = Valimc.Data.Grid.chunk_key(edge + 2, z0 + 40)
    set(owner, %{{edge, 70, z0 + 40} => glowstone})
    assert eventually(fn -> level(image(neighbour, across_chunk), :block, across) == 13 end)
    set(owner, %{{edge, 70, z0 + 40} => 0})
    assert eventually(fn -> level(image(neighbour, across_chunk), :block, across) == 0 end)
    set(neighbour, %{{edge + 1, 70, z0 + 40} => glowstone})

    assert eventually(fn ->
             level(
               image(owner, Valimc.Data.Grid.chunk_key(edge, z0 + 40)),
               :block,
               {edge - 1, 70, z0 + 40}
             ) ==
               13
           end)
  end

  # The section east of `ctx.key`'s goes to its group, which is held up before it takes
  # it; `late` lies east of that. The test, not the regionizer, moves sections.
  defp moving(ctx) do
    {rx, rz} = ctx.key
    {x0, z0} = ctx.origin
    size = Valimc.Data.Grid.region_size()
    [moving, late] = keys = [{rx + 1, rz}, {rx + 2, rz}]

    for key <- keys do
      TestScope.isolate(key,
        world_path: Valimc.config(:world_path, ctx.key),
        region_ticks: :manual,
        regionizer: false
      )
    end

    on_exit(fn ->
      for key <- keys, {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
    end)

    {:ok, giver} = Valimc.TestWorld.owner(moving)
    # `edge` is the last column of `moving`, west of `late`.
    Map.merge(ctx, %{
      moving: moving,
      giver: giver,
      late: late,
      edge: x0 + 2 * size * 16 - 1,
      z: z0 + 40
    })
  end

  defp lit?(owner, {x, _, z} = position, level) do
    level(image(owner, Valimc.Data.Grid.chunk_key(x, z)), :block, position) == level
  end

  test "a section that loads greets a neighbour on its way to another group", ctx do
    %{edge: edge, z: z, giver: {giver, _}} = ctx = moving(ctx)
    {target, _} = ctx.owner
    set(ctx.giver, %{{edge, 70, z} => BlockRegistry.default_state("glowstone")})

    :sys.suspend(target)
    {:ok, [_]} = Region.hand_over(giver, target)
    {:ok, neighbour} = Valimc.TestWorld.owner(ctx.late)
    assert lit?(neighbour, {edge + 2, 70, z}, 0)
    :sys.resume(target)

    assert eventually(fn -> lit?(neighbour, {edge + 2, 70, z}, 13) end)
  end

  test "a block changed at the border of a section on its way to another group lights it", ctx do
    %{edge: edge, z: z, giver: {giver, _}} = ctx = moving(ctx)
    {target, _} = ctx.owner
    {:ok, neighbour} = Valimc.TestWorld.owner(ctx.late)

    :sys.suspend(target)
    {:ok, [_]} = Region.hand_over(giver, target)
    set(neighbour, %{{edge + 1, 70, z} => BlockRegistry.default_state("glowstone")})
    :sys.resume(target)

    assert eventually(fn ->
             {:ok, moved} = Valimc.TestWorld.owner(ctx.moving)
             elem(moved, 0) == target and lit?(moved, {edge - 1, 70, z}, 13)
           end)
  end

  test "a neighbour sends border light updates only for chunks a client asked for", ctx do
    {rx, rz} = ctx.key
    east = {rx + 1, rz}

    # In another group (the regionizer would merge them): light crosses by halo.
    TestScope.isolate(east,
      world_path: Valimc.config(:world_path, ctx.key),
      region_ticks: :manual,
      regionizer: false
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(east),
          do: TestScope.kill(pid)
    end)

    {:ok, neighbour} = Valimc.TestWorld.owner(east)
    {x0, z0} = ctx.origin
    edge = x0 + Valimc.Data.Grid.region_size() * 16 - 1
    sent = Valimc.Data.Grid.chunk_key(edge + 2, z0 + 40)
    unsent = Valimc.Data.Grid.chunk_key(edge + 2, z0 + 48)
    _ = packet_light(sent)
    Valimc.TestWorld.subscribe(MapSet.new([east]), MapSet.new())
    set(ctx.owner, %{{edge, 70, z0 + 44} => BlockRegistry.default_state("glowstone")})

    assert eventually(fn ->
             level(image(neighbour, unsent), :block, {edge + 2, 70, z0 + 48}) > 0
           end)

    assert_receive {:event, {:block_batch, frames}}
    light = for {{:light, chunk}, frame} <- frames, light_update?(frame), do: chunk
    assert sent in light
    refute unsent in light
    refute_received {:event, {:block_batch, _}}
  end

  # The light data a freshly joining client gets: the tail of the chunk packet.
  defp packet_light(key) do
    frame = Valimc.TestWorld.chunk(key)

    {:ok, _id, payload, <<>>} =
      Wire.next_frame(
        IO.iodata_to_binary(frame),
        2_097_152,
        Valimc.config(:compression_threshold)
      )

    payload
  end

  test "fresh chunk packets carry current light after edits in and beside the chunk", ctx do
    {x0, z0} = ctx.origin
    here = Valimc.Data.Grid.chunk_key(x0 + 40, z0 + 40)
    east = Valimc.Data.Grid.chunk_key(x0 + 48, z0 + 40)
    # Both chunks were sent (and cached) before the edit, as for a player nearby.
    _ = packet_light(here)
    _ = packet_light(east)
    lamp = {x0 + 47, 70, z0 + 40}
    set(ctx.owner, %{lamp => BlockRegistry.default_state("glowstone")})

    for {role, chunk} <- [lamp_chunk: here, neighbour: east] do
      expected = IO.iodata_to_binary(Valimc.Storage.Anvil.Light.packet(image(ctx.owner, chunk)))

      assert String.ends_with?(packet_light(chunk), expected),
             "stale light in the #{role} #{inspect(chunk)}"
    end

    assert level(image(ctx.owner, east), :block, {x0 + 48, 70, z0 + 40}) == 14
  end

  defp light_update?(frame) do
    id = Data.id(:play, :clientbound, "light_update")
    match?({:ok, ^id, _payload, <<>>}, next_frame(frame))
  end

  defp payload(frame) do
    {:ok, _id, payload, <<>>} = next_frame(frame)
    payload
  end

  defp next_frame(frame),
    do:
      Wire.next_frame(
        IO.iodata_to_binary(frame),
        2_097_152,
        Valimc.config(:compression_threshold)
      )
end
