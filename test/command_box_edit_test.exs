defmodule Valimc.CommandBoxEditTest do
  @moduledoc """
  Command block edits commit all or nothing across region owners (VMC-077o;
  commands audit E1–E3, E18): a part an owner refuses leaves every part as it
  was, `/clone … move` never clears a source whose destination is refused, a
  box edit's cells are locked against other writes until it commits, and
  unloaded positions are refused.
  """
  use ExUnit.Case, async: true
  alias Valimc.Commands.Source
  alias Valimc.World
  alias Valimc.World.Region

  # Two regions side by side: x -512000..-511873 and -511872..-511745, z 896..1023.
  @keys [{-4000, 7}, {-3999, 7}]
  @y 70

  setup do
    # Two owners for the whole test: neighbours would soon merge into one group.
    Valimc.TestScope.isolate(@keys, regionizer: false)

    owners =
      Map.new(@keys, fn key ->
        {:ok, owner} = Valimc.TestWorld.owner(key)
        {key, owner}
      end)

    on_exit(fn ->
      for key <- @keys,
          {pid, _} <- Valimc.TestWorld.registered(key),
          do: Valimc.TestScope.kill(pid)
    end)

    %{owners: owners}
  end

  defp run(input) do
    source = %{Source.rcon() | dimension: :overworld, position: {-511_872.5, 70.0, 900.5}}
    Valimc.Commands.run(source, input)
    Source.collect(source)
  end

  defp block(name), do: Valimc.Data.Blocks.default_state(name)

  # Lock one cell of the eastern region as another box edit would.
  defp lock(owners, position) do
    token = :crypto.strong_rand_bytes(16)
    owner = owners[{-3999, 7}]
    :ok = Region.prepare_box(owner, token, %{position => block("glass")}, %{}, %{})
    on_exit(fn -> Region.abort_box(owner, token) end)
    {owner, token}
  end

  test "a fill across two regions commits both or neither", %{owners: owners} do
    {owner, token} = lock(owners, {-511_871, @y, 900})
    output = run("fill -511875 #{@y} 900 -511870 #{@y} 900 stone")
    assert output =~ "box_edit_pending"
    # The western cells, which their own owner could have changed, stayed air.
    assert Valimc.TestBlocks.get({-511_875, @y, 900}) == block("air")
    # Other writes to a locked cell are refused until its edit ends.
    assert Valimc.TestBlocks.set({-511_871, @y, 900}, block("dirt")) ==
             {:error, :box_edit_pending}

    Region.abort_box(owner, token)
    assert run("fill -511875 #{@y} 900 -511870 #{@y} 900 stone") =~ "Successfully filled 6 block"

    for x <- -511_875..-511_870,
        do: assert(Valimc.TestBlocks.get({x, @y, 900}) == block("stone"))
  end

  test "solid, hollow and outline fills write every cell they count, interior included" do
    {min, max} = {{-511_874, @y, 930}, {-511_870, @y + 4, 934}}
    shell? = fn {x, y, z} -> x in [-511_874, -511_870] or y in [@y, @y + 4] or z in [930, 934] end

    states = fn ->
      {:ok, read} = World.BoxEdit.read(:overworld, min, max)
      assert map_size(read) == 125
      read
    end

    assert run("fill -511874 #{@y} 930 -511870 #{@y + 4} 934 gold_block") =~
             "Successfully filled 125 block"

    assert Enum.all?(states.(), fn {_, state} -> state == block("gold_block") end)
    assert run("setblock -511872 #{@y + 2} 932 gold_block") =~ "Could not set the block"

    assert run("fill -511874 #{@y} 930 -511870 #{@y + 4} 934 glass hollow") =~
             "Successfully filled 125 block"

    for {position, state} <- states.(),
        do: assert(state == if(shell?.(position), do: block("glass"), else: block("air")))

    assert run("fill -511874 #{@y} 930 -511870 #{@y + 4} 934 stone outline") =~
             "Successfully filled 98 block"

    for {position, state} <- states.(),
        do: assert(state == if(shell?.(position), do: block("stone"), else: block("air")))
  end

  test "a fill runs in vanilla's order in each group it spans: what loses its support drops",
       %{owners: owners} do
    {min, max} = {{-511_874, @y, 940}, {-511_871, @y + 1, 940}}
    run("fill -511874 #{@y} 940 -511871 #{@y} 940 stone strict")
    run("fill -511874 #{@y + 1} 940 -511871 #{@y + 1} 940 torch strict")

    # The torches are gone at their turn, so only the stone counts.
    assert run("fill -511874 #{@y} 940 -511871 #{@y + 1} 940 air") =~
             "Successfully filled 4 block"

    {:ok, states} = World.BoxEdit.read(:overworld, min, max)
    assert Enum.all?(states, fn {_, state} -> state == block("air") end)

    torch = Valimc.Protocol.ItemStack.new("torch").item_id

    for {_, owner} <- owners do
      entries = Map.values(Valimc.TestRegion.section(owner).entities.store.entries)
      assert Enum.count(entries, &match?(%{stack: %{item_id: ^torch}}, &1)) == 2
    end

    # Both groups let go of the cells.
    assert run("fill -511874 #{@y} 940 -511871 #{@y} 940 stone") =~ "Successfully filled 4 block"
  end

  test "clone … move keeps its source when the destination is refused", %{owners: owners} do
    assert run("setblock -511875 #{@y} 910 gold_block") =~ "Changed the block"
    lock(owners, {-511_871, @y, 910})
    output = run("clone -511875 #{@y} 910 -511875 #{@y} 910 -511871 #{@y} 910 replace move")
    assert output =~ "box_edit_pending"
    assert Valimc.TestBlocks.get({-511_875, @y, 910}) == block("gold_block")
    assert Valimc.TestBlocks.get({-511_871, @y, 910}) == block("air")
  end

  test "read_box reads what single-cell reads do (native parity)" do
    :ok = Valimc.TestBlocks.set({-511_873, @y, 920}, block("dirt"))
    :ok = Valimc.TestBlocks.set({-511_872, @y + 1, 921}, block("glass"))
    {min, max} = {{-511_874, @y, 920}, {-511_871, @y + 1, 921}}
    {:ok, read} = World.BoxEdit.read(:overworld, min, max)
    assert map_size(read) == 16

    for {position, state} <- read, do: assert(Valimc.TestBlocks.get(position) == state)
    assert read[{-511_873, @y, 920}] == block("dirt")
    assert read[{-511_872, @y + 1, 921}] == block("glass")
  end

  defp grant({x, y, z}) do
    %{
      kind: :open,
      mode: :creative,
      eye: {x + 0.5, y + 1.5, z + 0.5},
      hand: :main,
      secondary: false,
      main: false,
      off: false,
      expires: Valimc.TestRegion.grant_expires(200)
    }
  end

  defp entry(owner, position), do: Valimc.TestRegion.section(owner).containers.entries[position]

  # Vanilla's `/setblock` makes the block entity with the block
  # (`EntityBlock.newBlockEntity`): containers set by commands open, and a
  # command that replaces one clears it (VMC-077 final client run, failure E).
  test "chests and furnaces set by commands open; a replaced one starts empty",
       %{owners: owners} do
    owner = owners[{-4000, 7}]
    chest = {-511_874, @y, 902}
    furnace = {-511_876, @y, 902}
    run("setblock -511874 #{@y} 902 chest")
    run("setblock -511876 #{@y} 902 furnace")
    assert {:chest, _, view} = Region.menu(owner, self(), chest, grant(chest))
    assert view.slots == Tuple.duplicate(nil, 27)
    assert {:cooking, _, _} = Region.menu(owner, self(), furnace, grant(furnace))

    run("fill -511876 #{@y} 902 -511874 #{@y} 902 stone")
    assert entry(owner, chest) == nil and entry(owner, furnace) == nil
    run("setblock -511874 #{@y} 902 chest")
    assert {:chest, _, _} = Region.menu(owner, self(), chest, grant(chest))
  end

  test "positions in regions that are not loaded are refused" do
    assert run("setblock 9000000 70 9000000 stone") =~ "That position is not loaded"

    assert run("fill 9000000 70 9000000 9000001 70 9000000 stone") =~
             "That position is not loaded"

    refute Enum.any?(Valimc.TestWorld.registered({70_312, 70_312}))
  end
end
