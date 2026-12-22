defmodule Valimc.UnreadableEntityTest do
  @moduledoc """
  A saved entity that can't be read is set aside in a file, and its section
  loads with everything else (VMC-092).
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.Storage.Checkpoint
  alias Valimc.{TestScope, TestWorld}
  alias Valimc.World.{Region, RegionStorage}

  setup do
    nonce = System.unique_integer([:positive])
    {rx, rz} = key = {73_000 + rem(nonce, 111) * 9, 2951}
    base = Path.join(System.tmp_dir!(), "valimc-unreadable-#{nonce}")
    File.mkdir_p!(base)
    TestScope.isolate(TestScope.neighborhood(key), world_path: base, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, cow} = Body.new("minecraft:cow")
    at = {rx * 128 + 20.5, 70.0, rz * 128 + 20.5}
    good = Store.body_record(cow, <<1::128>>, at)

    item = %{
      kind: :item,
      uuid: <<2::128>>,
      x: elem(at, 0),
      y: 70.0,
      z: elem(at, 2),
      stack: ItemStack.new("stone", 3)
    }

    %{key: key, base: base, good: good, item: item}
  end

  defp save(ctx, records) do
    path = Checkpoint.path(ctx.base, {:region, :overworld, ctx.key})
    :ok = Checkpoint.write(path, 0, Map.new(records, &{{:entity, &1.uuid}, &1}))
  end

  defp uuids(records), do: records |> Enum.map(& &1.uuid) |> Enum.sort()
  defp files(ctx), do: Path.wildcard(Path.join(ctx.base, "unreadable/*.etf"))

  test "a section loads without what it can't read, which stays in files", ctx do
    broken = [
      # Refused by the reader, raising in it, refused as an item, and
      # refused only for its place.
      %{ctx.good | uuid: <<3::128>>, type: "minecraft:nothing"},
      %{ctx.good | uuid: <<4::128>>, mob: nil},
      put_in(%{ctx.good | uuid: <<5::128>>}.mob.living.effects, %{999 => [{1, 0, false}]}),
      %{ctx.item | uuid: <<6::128>>, stack: :gone},
      %{ctx.item | uuid: <<7::128>>, x: 0.5}
    ]

    save(ctx, [ctx.good, ctx.item | broken])

    log =
      capture_log(fn ->
        {:ok, {pid, _} = owner} = TestWorld.item_owner(ctx.key)
        store = Valimc.TestRegion.section(owner).entities.store
        assert uuids(Store.records(store)) == [<<1::128>>, <<2::128>>]
        :ok = Region.flush(pid)
      end)

    assert log =~ ~s(loads without an entity it can't read, "minecraft:nothing" at)

    kept = for file <- files(ctx), do: file |> File.read!() |> :erlang.binary_to_term()
    assert Enum.sort(kept) == Enum.sort(broken)

    # The checkpoint left them out: the next load has nothing to set aside.
    {:ok, _, records} = RegionStorage.records(ctx.base, :overworld, ctx.key)

    assert for({{:entity, uuid}, _} <- records, do: uuid) |> Enum.sort() == [
             <<1::128>>,
             <<2::128>>
           ]
  end

  test "a record that can't be set aside keeps its section from loading", ctx do
    save(ctx, [ctx.good, %{ctx.good | uuid: <<3::128>>, type: "minecraft:nothing"}])
    # A file where the folder would go.
    File.write!(Path.join(ctx.base, "unreadable"), "")

    capture_log(fn ->
      {:ok, pid} = TestWorld.region(ctx.key)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5000
      assert inspect(reason) =~ "item_load_failed"
    end)

    {:ok, _, records} = RegionStorage.records(ctx.base, :overworld, ctx.key)
    assert Map.has_key?(records, {:entity, <<3::128>>})
  end
end
