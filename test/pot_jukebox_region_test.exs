defmodule Valimc.PotJukeboxRegionTest do
  @moduledoc """
  Decorated pots and jukeboxes in region owners (VMC-032c6a): a use puts one
  of the held stack in a pot or a disc in a jukebox, or wobbles the pot and
  pops the disc out; the song plays, ticks and stops; hoppers and
  comparators reach both; a pot keeps its sides and stack through placement
  and breaking; both survive a restart.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.{DecoratedPot, Jukebox}
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.TestScope
  alias Valimc.World.{BlockBatch, Containers, Region}

  setup do
    nonce = System.unique_integer([:positive])
    a = {91_000 + rem(nonce, 3_333) * 3, 2290}
    base = Path.join(System.tmp_dir!(), "valimc-pot-jukebox-#{nonce}")

    TestScope.isolate([a],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(a), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, oa} = Valimc.TestWorld.item_owner(a)
    {rx, rz} = a
    %{a: a, oa: oa, base: base, x: rx * 128, z: rz * 128}
  end

  defp pot(cracked \\ false),
    do: Registry.state("decorated_pot", %{"facing" => "north", "cracked" => "#{cracked}"})

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp entry(owner, at), do: Valimc.TestRegion.section(owner).containers.entries[at]

  defp use(owner, at, held, hand \\ :main) do
    {x, y, z} = at

    Region.menu(owner, self(), at, %{
      kind: :open,
      mode: :survival,
      eye: {x + 0.5, y + 1.6, z + 2.5},
      expires: Valimc.TestRegion.grant_expires(),
      hand: hand,
      secondary: false,
      main: hand == :main and held != nil,
      off: hand == :off and held != nil,
      item: held && held.item_id,
      held: held
    })
  end

  defp put(owner, at, fields) do
    Valimc.TestRegion.replace_section(owner, fn section ->
      %{revision: revision} = section.containers.entries[at]
      {:ok, containers, _} = Containers.put_holder(section.containers, at, revision, fields)
      %{section | containers: containers}
    end)
  end

  defp items(owner) do
    for {_, %{kind: :item} = record} <- Valimc.TestRegion.section(owner).entities.store.entries,
        do: record
  end

  defp level_events do
    receive do
      {:event, {:level_events, events}} -> events
    after
      200 -> []
    end
  end

  defp drain do
    receive do
      {:event, _} -> drain()
    after
      0 -> :ok
    end
  end

  test "a pot takes one item at a time; another item or an empty hand wobbles it", ctx do
    at = {ctx.x + 20, 64, ctx.z + 20}
    {x, y, z} = at
    set(ctx.oa, %{at => pot()})
    Valimc.TestWorld.subscribe(MapSet.new([ctx.a]), MapSet.new())

    stack = ItemStack.new("diamond", 5)
    assert {:consumed, ^stack} = use(ctx.oa, at, stack)
    assert %{kind: :decorated_pot, slots: {item}} = entry(ctx.oa, at)
    assert item == ItemStack.new("diamond", 1)

    # The wobble (block event 1, `POSITIVE`) to players within 64.
    assert_receive {:event, {:sound, {cx, cy, cz}, 64.0, _}}
    assert {cx, cy, cz} == {x + 0.5, y + 0.5, z + 0.5}
    assert_receive {:event, {:sound, _, 16.0, _}}
    assert_receive {:event, {:sound, _, 32.0, _}}

    assert {:consumed, _} = use(ctx.oa, at, ItemStack.new("diamond", 4))
    assert entry(ctx.oa, at).slots == {ItemStack.new("diamond", 2)}
    drain()

    # Another item, or an empty main hand: `insert_fail` and a `NEGATIVE` wobble.
    assert :used = use(ctx.oa, at, ItemStack.new("stone", 1))
    assert :used = use(ctx.oa, at, nil)
    assert entry(ctx.oa, at).slots == {ItemStack.new("diamond", 2)}
    assert_receive {:event, {:sound, _, 16.0, _}}
    assert_receive {:event, {:sound, _, 64.0, _}}

    # An empty off hand never reaches `useWithoutItem`.
    assert use(ctx.oa, at, nil, :off) == :pass
  end

  test "a pot placed from an item keeps its sides and stack; breaking returns both", ctx do
    at = {ctx.x + 30, 64, ctx.z + 20}
    angler = ItemStack.new("angler_pottery_sherd", 1)
    brick = ItemStack.new("brick", 1)

    stack =
      ItemStack.new("decorated_pot", 1)
      |> Map.update!(:components, fn components ->
        components
        |> Map.put("minecraft:pot_decorations", %{
          "back" => brick,
          "left" => angler,
          "right" => brick,
          "front" => brick
        })
        |> Map.put("minecraft:container", [ItemStack.new("emerald", 3)])
      end)

    assert Valimc.Blocks.Placement.placeable_stack?(stack)
    sides = DecoratedPot.sides(stack)
    assert sides == {brick, angler, brick, brick}

    {:ok, observed} = Region.observe_blocks(ctx.oa, [at])
    {:ok, batch} = BlockBatch.prepare(%{at => pot()})

    fill = %{
      at => %{slots: nil, name: nil, holder: %{slots: {DecoratedPot.item(stack)}, sides: sides}}
    }

    {:ok, _} =
      Region.place_block(ctx.oa, observed.fence, batch, Valimc.TestRegion.grant_expires(), fill)

    assert %{kind: :decorated_pot, slots: {emeralds}, sides: ^sides} = entry(ctx.oa, at)
    assert emeralds == ItemStack.new("emerald", 3)

    # Its update tag carries the sherds and the stack.
    {:ok, update} = Region.block_entity_update(ctx.oa, at)
    body = IO.iodata_to_binary(elem(update, 1))
    assert body =~ "sherds" and body =~ "angler_pottery_sherd" and body =~ "item"

    assert :ok =
             Region.mine_block(ctx.oa, at, %{at => {pot(), Registry.state("air")}}, [
               Valimc.Entity.ItemDrop.pop(at, ItemStack.new("decorated_pot", 1))
             ])

    assert entry(ctx.oa, at) == nil
    stacks = Enum.map(items(ctx.oa), & &1.stack)
    assert ItemStack.new("emerald", 3) in stacks
    dropped = Enum.find(stacks, &(&1.item_id == ItemTypes.id("decorated_pot")))
    assert DecoratedPot.sides(dropped) == sides
  end

  test "a cracked pot drops its sherds in place of the bricks", ctx do
    at = {ctx.x + 40, 64, ctx.z + 20}
    angler = ItemStack.new("angler_pottery_sherd", 1)
    set(ctx.oa, %{at => pot(true)})
    put(ctx.oa, at, %{sides: {nil, angler, nil, ItemStack.new("brick", 1)}})

    bricks =
      for _ <- 1..4,
          do: Valimc.Entity.ItemDrop.pop(at, ItemStack.new("brick", 1))

    assert :ok =
             Region.mine_block(ctx.oa, at, %{at => {pot(true), Registry.state("air")}}, bricks)

    stacks = Enum.map(items(ctx.oa), & &1.stack)
    # Left, back, front, right: the angler sherd and the front brick.
    assert Enum.sort_by(stacks, & &1.item_id) ==
             Enum.sort_by([angler, ItemStack.new("brick", 1)], & &1.item_id)
  end

  test "a jukebox plays a disc, pops it out and stops; the song ends on its own", ctx do
    TestScope.simulate(ctx.oa, ctx.a)
    at = {ctx.x + 50, 64, ctx.z + 20}
    comparator = {elem(at, 0) + 1, 64, elem(at, 2)}

    set(ctx.oa, %{
      at => Jukebox.with_record(false),
      comparator =>
        Registry.state("comparator", %{
          "facing" => "west",
          "mode" => "compare",
          "powered" => "false"
        })
    })

    Valimc.TestWorld.subscribe(MapSet.new([ctx.a]), MapSet.new())

    # A non-disc passes; a disc goes in and plays (level event 1010, its song id).
    assert use(ctx.oa, at, ItemStack.new("stone", 1)) == :pass
    disc = ItemStack.new("music_disc_13", 1)
    song = Jukebox.song(disc)
    assert {:consumed, ^disc} = use(ctx.oa, at, disc)
    assert Valimc.TestBlocks.get(at) == Jukebox.with_record(true)
    assert %{slots: {^disc}, song: {^song, 0}} = entry(ctx.oa, at)
    assert {at, 1010, song} in level_events()

    {:ok, _} = Region.step(ctx.oa, 3)
    assert %{song: {^song, 3}} = entry(ctx.oa, at)
    assert Valimc.TestRegion.section(ctx.oa).comparators[comparator] == Jukebox.comparator(disc)

    # The main hand with anything pops the disc out above the block.
    assert :used = use(ctx.oa, at, ItemStack.new("stone", 1))
    assert Valimc.TestBlocks.get(at) == Jukebox.with_record(false)
    assert %{slots: {nil}, song: nil} = entry(ctx.oa, at)
    assert [%{stack: ^disc, entity: %{y: y}}] = items(ctx.oa)
    assert y == 65.01
    assert {at, 1011, 0} in (level_events() ++ level_events())

    # A song stops a second after its length; the disc stays.
    length = Jukebox.facts(song)["length_ticks"]
    assert {:consumed, _} = use(ctx.oa, at, disc)
    put(ctx.oa, at, %{song: {song, length + 19}})
    drain()
    {:ok, _} = Region.step(ctx.oa, 1)
    assert %{song: {^song, _}} = entry(ctx.oa, at)
    {:ok, _} = Region.step(ctx.oa, 1)
    assert %{slots: {^disc}, song: nil} = entry(ctx.oa, at)
    assert Valimc.TestBlocks.get(at) == Jukebox.with_record(true)
    assert {at, 1011, 0} in level_events()
  end

  test "hoppers put a disc in and take it out; breaking spills it", ctx do
    TestScope.simulate(ctx.oa, ctx.a)
    at = {ctx.x + 60, 64, ctx.z + 20}
    {x, y, z} = at
    above = {x, y + 1, z}
    below = {x, y - 1, z}
    disc = ItemStack.new("music_disc_cat", 1)

    set(ctx.oa, %{
      at => Jukebox.with_record(false),
      above => Registry.state("hopper", %{"facing" => "down", "enabled" => "true"})
    })

    Valimc.TestRegion.replace_section(ctx.oa, fn section ->
      %{revision: revision} = section.containers.entries[above]
      slots = {disc, ItemStack.new("music_disc_cat", 1), nil, nil, nil}
      {:ok, containers, _} = Containers.replace(section.containers, above, revision, slots)
      %{section | containers: containers}
    end)

    Valimc.TestWorld.subscribe(MapSet.new([ctx.a]), MapSet.new())
    {:ok, _} = Region.step(ctx.oa, 20)
    # One disc only (`canPlaceItem`); it plays.
    assert %{slots: {^disc}, song: {_, _}} = entry(ctx.oa, at)
    assert elem(entry(ctx.oa, above).slots, 1) == disc
    assert Valimc.TestBlocks.get(at) == Jukebox.with_record(true)

    # A hopper below takes it out into its empty slots.
    Valimc.TestRegion.replace_section(ctx.oa, fn section ->
      %{revision: revision} = section.containers.entries[above]
      empty = Tuple.duplicate(nil, 5)
      {:ok, containers, _} = Containers.replace(section.containers, above, revision, empty)
      %{section | containers: containers}
    end)

    set(ctx.oa, %{
      above => Registry.state("air"),
      below => Registry.state("hopper", %{"facing" => "east", "enabled" => "true"})
    })

    {:ok, _} = Region.step(ctx.oa, 20)
    assert %{slots: {nil}, song: nil} = entry(ctx.oa, at)
    assert elem(entry(ctx.oa, below).slots, 0) == disc
    assert Valimc.TestBlocks.get(at) == Jukebox.with_record(false)

    # A disc in a broken jukebox pops out; the song stops.
    put(ctx.oa, at, %{slots: {disc}, song: {Jukebox.song(disc), 5}})
    drain()

    assert :ok =
             Region.mine_block(
               ctx.oa,
               at,
               %{at => {Jukebox.with_record(false), Registry.state("air")}},
               []
             )

    assert entry(ctx.oa, at) == nil
    assert disc in Enum.map(items(ctx.oa), & &1.stack)
    assert {at, 1011, 0} in level_events()
  end

  test "pots and jukeboxes keep what they hold through a restart", ctx do
    pot_at = {ctx.x + 70, 64, ctx.z + 20}
    box_at = {ctx.x + 72, 64, ctx.z + 20}
    angler = ItemStack.new("angler_pottery_sherd", 1)
    disc = ItemStack.new("music_disc_pigstep", 1)
    set(ctx.oa, %{pot_at => pot(), box_at => Jukebox.with_record(true)})
    put(ctx.oa, pot_at, %{slots: {ItemStack.new("emerald", 7)}, sides: {angler, nil, nil, nil}})
    put(ctx.oa, box_at, %{slots: {disc}, song: {Jukebox.song(disc), 123}})

    {pid, _} = ctx.oa
    :ok = Region.flush(pid)
    TestScope.kill(pid)
    {:ok, oa} = Valimc.TestWorld.item_owner(ctx.a)

    assert %{slots: {emeralds}, sides: {^angler, nil, nil, nil}} = entry(oa, pot_at)
    assert emeralds == ItemStack.new("emerald", 7)
    song = Jukebox.song(disc)
    assert %{slots: {^disc}, song: {^song, 123}} = entry(oa, box_at)
  end
end
