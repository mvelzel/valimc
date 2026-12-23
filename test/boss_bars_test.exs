defmodule Valimc.BossBarsTest do
  @moduledoc """
  The boss bars of `/bossbar` (VMC-053q3): what players are sent of them, and
  their file. The `command_scripts` stage compares the command with vanilla.
  """
  # The owner is one per node.
  use ExUnit.Case, async: false
  alias Valimc.Data.NBT
  alias Valimc.Protocol.BossPackets
  alias Valimc.Text
  alias Valimc.World.BossBars
  alias Valimc.World.BossBars.Bar

  setup do
    id = "test:bar#{System.unique_integer([:positive])}"
    on_exit(fn -> BossBars.remove(id) end)
    %{id: id, player: :crypto.strong_rand_bytes(16)}
  end

  # The packets of the test's player, sent up to now.
  defp sent do
    BossBars.join(:crypto.strong_rand_bytes(16), spawn(fn -> :ok end))
    :sys.get_state(BossBars)
    received([])
  end

  defp received(packets) do
    receive do
      {:event, {:packet, packet}} -> received([packet | packets])
    after
      0 -> Enum.reverse(packets)
    end
  end

  test "a player sees the bars that name it, from its join on", %{id: id, player: player} do
    assert {:ok, bar} = BossBars.create(id, Text.literal("One"))
    assert :exists = BossBars.create(id, Text.literal("Two"))
    assert {:ok, bar} = BossBars.set(bar.id, :players, MapSet.new([player]))
    assert {:ok, bar} = BossBars.set(id, :value, 50)
    # Named while away: nothing is sent until it joins, then the bar as it is.
    assert sent() == []
    BossBars.join(player, self())
    assert sent() == [Bar.add(bar)]
    assert Bar.add(bar) == BossPackets.add(bar.uuid, Text.literal("One"), 0.5, 6, 0, 0)

    assert {:ok, _} = BossBars.set(id, :max, 200)
    assert sent() == [BossPackets.progress(bar.uuid, 0.25)]
    # A value past the end fills it once.
    assert {:ok, _} = BossBars.set(id, :value, 300)
    assert {:ok, _} = BossBars.set(id, :value, 400)
    assert sent() == [BossPackets.progress(bar.uuid, 1.0)]
    assert :unchanged = BossBars.set(id, :value, 400)
    assert {:ok, _} = BossBars.set(id, :color, "pink")
    assert {:ok, _} = BossBars.set(id, :overlay, "notched_20")
    assert {:ok, _} = BossBars.set(id, :name, Text.literal("Three"))

    assert sent() == [
             BossPackets.style(bar.uuid, 0, 0),
             BossPackets.style(bar.uuid, 0, 4),
             BossPackets.name(bar.uuid, Text.literal("Three"))
           ]

    # Hidden, what changes is not sent; shown again, it is sent whole.
    assert {:ok, _} = BossBars.set(id, :visible, false)
    assert {:ok, _} = BossBars.set(id, :color, "red")
    assert sent() == [BossPackets.remove(bar.uuid)]
    assert {:ok, shown} = BossBars.set(id, :visible, true)
    assert sent() == [Bar.add(shown)]

    assert {:ok, _} = BossBars.set(id, :players, MapSet.new())
    assert sent() == [BossPackets.remove(bar.uuid)]
    assert {:ok, named} = BossBars.set(id, :players, MapSet.new([player]))
    assert {:ok, _} = BossBars.remove(id)
    assert sent() == [Bar.add(named), BossPackets.remove(bar.uuid)]
    assert :unknown = BossBars.set(id, :value, 1)
    assert :unknown = BossBars.remove(id)
  end

  test "an owner that starts again keeps the bars and their players", ctx do
    {:ok, _} = BossBars.create(ctx.id, Text.literal("Kept"))
    Valimc.TestScope.kill(Process.whereis(BossBars))
    Valimc.TestWait.until(fn -> Process.whereis(BossBars) end)
    assert %{name: name} = BossBars.get(ctx.id)
    assert name == Text.literal("Kept")
    assert {:ok, _} = BossBars.set(ctx.id, :value, 3)
  end

  test "a bar reads back from its saved form; vanilla's defaults are left out" do
    bar = Bar.new("a:b", Text.literal("N"))
    assert Bar.to_nbt(bar) == {:compound, %{"Name" => bar.name, "Visible" => {:byte, 1}}}

    bar = %{
      bar
      | color: "purple",
        overlay: "notched_12",
        visible: false,
        value: -3,
        max: 7,
        darken: true,
        music: true,
        fog: true,
        players: MapSet.new([<<1::128>>, <<2::128>>])
    }

    assert {:ok, read} = Bar.from_nbt("a:b", Bar.to_nbt(bar))
    assert %{read | uuid: bar.uuid} == bar
    # A bar saved without `Visible` is hidden.
    assert {:ok, %{visible: false, max: 100}} =
             Bar.from_nbt("a:b", {:compound, %{"Name" => {:string, "N"}}})

    assert :error = Bar.from_nbt("a:b", {:compound, %{}})
  end

  test "vanilla's file comes in and goes out" do
    base = Path.join(System.tmp_dir!(), "valimc-bars-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    [vanilla, world, out] = for n <- ~w(vanilla world out), do: Path.join(base, n)
    assert :ok = BossBars.import_file(vanilla, world)
    refute File.exists?(BossBars.path(world))

    root =
      {:compound,
       %{
         "data" =>
           {:compound, %{"a:b" => Bar.to_nbt(%{Bar.new("a:b", Text.literal("N")) | value: 9})}},
         "DataVersion" => {:int, Valimc.Data.Version.data_version()}
       }}

    file = Path.join(vanilla, BossBars.vanilla_path())
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, NBT.write_compressed(root, :gzip))
    assert :ok = BossBars.import_file(vanilla, world)
    assert :ok = BossBars.export_file(world, out)

    assert {:ok, ^root} =
             out
             |> Path.join(BossBars.vanilla_path())
             |> File.read!()
             |> NBT.read_compressed(:gzip)
  end
end
