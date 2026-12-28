defmodule Valimc.AnvilBlockEntityTest do
  @moduledoc "Vanilla block entity compounds and item tags as ValiMC holds them (VMC-021e1)."
  use ExUnit.Case, async: true
  alias Valimc.Storage.Anvil.BlockEntity
  alias Valimc.Data.NBT
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Protocol.{ItemData, ItemStack}
  alias Valimc.Data.Blocks, as: BlockRegistry
  alias Valimc.World.BlockEntities

  @chest BlockRegistry.default_state("chest")
  @furnace BlockRegistry.default_state("furnace")
  @sign BlockRegistry.default_state("oak_sign")
  @stone BlockRegistry.default_state("stone")

  defp stack(name, count, components \\ %{}),
    do: %{ItemStack.new(name, count) | components: components}

  defp compound(fields), do: {:compound, fields}

  defp be(id, {x, y, z}, extra \\ %{}) do
    compound(
      Map.merge(
        %{
          "id" => {:string, id},
          "x" => {:int, x},
          "y" => {:int, y},
          "z" => {:int, z},
          "keepPacked" => {:byte, 0},
          "components" => compound(%{})
        },
        extra
      )
    )
  end

  defp item_tag(stack, slot) do
    {:compound, fields} = ItemData.tag(stack)
    Map.put(fields, "Slot", {:byte, slot})
  end

  describe "item tags" do
    test "components, bad counts and unknown items are read or reported, air is empty" do
      book =
        compound(%{
          "id" => {:string, "minecraft:writable_book"},
          "count" => {:int, 1},
          "components" =>
            compound(%{"minecraft:writable_book_content" => compound(%{"pages" => NBT.list([])})})
        })

      assert {:ok, %{components: %{"minecraft:writable_book_content" => %{"pages" => []}}}} =
               ItemData.stack(book)

      bad = compound(%{"id" => {:string, "minecraft:stone"}, "count" => {:int, 100}})
      assert ItemData.stack(bad) == {:error, :invalid_item_count}
      unknown = compound(%{"id" => {:string, "minecraft:nope"}, "count" => {:int, 1}})
      assert ItemData.stack(unknown) == {:error, :unknown_item}
      assert ItemData.stack(compound(%{"id" => {:string, "minecraft:air"}})) == {:ok, nil}
      # Bounds the network encoder enforces: damageable items do not stack.
      swords = compound(%{"id" => {:string, "minecraft:diamond_sword"}, "count" => {:int, 2}})
      assert {:error, _} = ItemData.stack(swords)
    end
  end

  describe "block entities" do
    test "a chest holding only items it can hold becomes an owned container" do
      sword = stack("diamond_sword", 1, %{"minecraft:damage" => 3})
      items = NBT.list([compound(item_tag(sword, 0)), compound(item_tag(stack("dirt", 5), 26))])
      tag = be("minecraft:chest", {1, 64, 2}, %{"Items" => items})
      assert {:ok, {1, 64, 2}, {:chest, slots}} = BlockEntity.convert(tag, @chest)
      assert elem(slots, 0) == sword and elem(slots, 26) == stack("dirt", 5)
      assert slots |> Tuple.to_list() |> Enum.count(&(&1 != nil)) == 2

      # A barrel's items become its storage entry and export as they came.
      barrel = BlockRegistry.state("barrel", %{"facing" => "up", "open" => "true"})
      tag = be("minecraft:barrel", {1, 64, 2}, %{"Items" => items})

      assert {:ok, {1, 64, 2}, {:storage, %{kind: :barrel, slots: ^slots}}} =
               BlockEntity.convert(tag, barrel)

      assert BlockEntity.container_tag({1, 64, 2}, "minecraft:barrel", %{
               kind: :barrel,
               slots: slots
             }) == be("minecraft:barrel", {1, 64, 2}, %{"Items" => items}) |> without_components()

      loot = be("minecraft:barrel", {1, 64, 2}, %{"LootTable" => {:string, "minecraft:x"}})
      assert {:ok, _, {:preserved, _}} = BlockEntity.convert(loot, barrel)

      # So do a shulker box's (VMC-032c2).
      box = BlockRegistry.state("cyan_shulker_box", %{"facing" => "down"})
      tag = be("minecraft:shulker_box", {1, 64, 2}, %{"Items" => items})

      assert {:ok, {1, 64, 2}, {:storage, %{kind: :shulker_box, slots: ^slots}}} =
               BlockEntity.convert(tag, box)
    end

    defp without_components({:compound, fields}),
      do: {:compound, Map.delete(fields, "components")}

    test "a named container is owned with its name and exports it (VMC-032c5)" do
      name = compound(%{"text" => {:string, "Ore"}, "color" => {:string, "gold"}})
      items = NBT.list([compound(item_tag(stack("dirt", 5), 3))])

      for {id, state, kind} <- [
            {"minecraft:chest", @chest, :chest},
            {"minecraft:furnace", @furnace, :cooking},
            {"minecraft:barrel", BlockRegistry.default_state("barrel"), :storage},
            {"minecraft:hopper", BlockRegistry.default_state("hopper"), :machine}
          ] do
        tag = be(id, {0, 64, 0}, %{"CustomName" => name, "Items" => items})
        assert {:ok, {0, 64, 0}, {:tagged, tags, {^kind, _}}} = BlockEntity.convert(tag, state)
        assert tags == %{name: name}
      end

      entry = %{rows: 3, slots: put_elem(Tuple.duplicate(nil, 27), 3, stack("dirt", 5))}

      assert BlockEntity.container_tag({0, 64, 0}, "minecraft:chest", Map.put(entry, :name, name)) ==
               be("minecraft:chest", {0, 64, 0}, %{"CustomName" => name, "Items" => items})
               |> without_components()

      # A name ValiMC cannot hold (NBT contents) keeps the chest preserved.
      read = compound(%{"nbt" => {:string, "Pos"}, "entity" => {:string, "@s"}})

      assert {:ok, _, {:preserved, _}} =
               BlockEntity.convert(
                 be("minecraft:chest", {0, 64, 0}, %{"CustomName" => read}),
                 @chest
               )
    end

    test "a locked container is owned with its lock and exports it (VMC-051f2)" do
      lock = compound(%{"items" => {:string, "stick"}, "count" => {:int, 2}})
      written = compound(%{"items" => {:string, "minecraft:stick"}, "count" => {:int, 2}})
      tag = be("minecraft:chest", {0, 64, 0}, %{"lock" => lock})

      assert {:ok, _, {:tagged, %{lock: ^written}, {:chest, slots}}} =
               BlockEntity.convert(tag, @chest)

      assert {:compound, %{"lock" => ^written}} =
               BlockEntity.container_tag({0, 64, 0}, "minecraft:chest", %{
                 rows: 3,
                 slots: slots,
                 lock: written
               })

      # One that asks for nothing stays, as vanilla writes it again; what is no
      # lock at all is none (`LockCode.fromTag`).
      for {lock, kept} <- [
            {compound(%{}), compound(%{})},
            {compound(%{"count" => {:string, "x"}}), compound(%{})}
          ] do
        tag = be("minecraft:chest", {0, 64, 0}, %{"lock" => lock})

        assert {:ok, _, {:tagged, %{lock: ^kept}, {:chest, _}}} =
                 BlockEntity.convert(tag, @chest)
      end

      tag = be("minecraft:chest", {0, 64, 0}, %{"lock" => {:string, "key"}})
      assert {:ok, _, {:chest, _}} = BlockEntity.convert(tag, @chest)
    end

    test "a loot table leaves the chest preserved, components nothing reads go with it" do
      table = %{"LootTable" => {:string, "minecraft:chests/village/village_plains_house"}}
      tag = be("minecraft:chest", {0, 64, 0}, table)

      assert BlockEntity.convert(tag, @chest) ==
               {:ok, {0, 64, 0}, {:preserved, Types.type_id(@chest)}}

      assert BlockEntity.holds_data?(tag)

      lore = compound(%{"minecraft:lore" => {:list, {:string, ["Old"]}}})
      tag = be("minecraft:chest", {0, 64, 0}, %{"components" => lore})
      assert {:ok, at, {:tagged, tags, {:chest, slots}}} = BlockEntity.convert(tag, @chest)
      entry = Map.merge(%{kind: :chest, slots: slots}, tags)

      assert {:compound, %{"components" => ^lore}} =
               BlockEntity.container_tag(at, "minecraft:chest", entry)
    end

    test "a furnace's items, times, speed and recipe uses become a cooking entry" do
      tag =
        be("minecraft:furnace", {0, 64, 0}, %{
          "Items" =>
            NBT.list([
              compound(item_tag(stack("raw_iron", 5), 0)),
              compound(item_tag(stack("coal", 3), 1)),
              compound(item_tag(stack("iron_ingot", 2), 2))
            ]),
          "cooking_time_spent" => {:int, 50},
          "cooking_total_time" => {:int, 200},
          "lit_time_remaining" => {:int, 1000},
          "lit_total_time" => {:int, 1600},
          "speed_multiplier" => NBT.float(1.0),
          "RecipesUsed" => compound(%{"minecraft:iron_ingot_from_smelting_raw_iron" => {:int, 2}})
        })

      assert {:ok, _, {:cooking, entry}} = BlockEntity.convert(tag, @furnace)
      assert entry.kind == :furnace
      assert entry.recipes == %{"minecraft:iron_ingot_from_smelting_raw_iron" => 2}

      assert %{progress: 50, total: 200, burn_left: 1000, burn_total: 1600, speed: 1.0} =
               entry.cooking

      assert elem(entry.cooking.slots, 1) == stack("coal", 3)
    end

    test "a campfire's slots and counters become an owned entry and export back (VMC-032c6d)" do
      campfire = BlockRegistry.default_state("campfire")
      ints = fn values -> {:int_array, for(v <- values, into: <<>>, do: <<v::signed-32>>)} end

      tag =
        be("minecraft:campfire", {0, 64, 0}, %{
          "Items" =>
            NBT.list([
              compound(item_tag(stack("beef", 1), 0)),
              compound(item_tag(stack("kelp", 1), 2))
            ]),
          "CookingTimes" => ints.([10, 0, 3]),
          "CookingTotalTimes" => ints.([600, 0, 600, 0, 99])
        })

      assert {:ok, _, {:campfire, entry}} = BlockEntity.convert(tag, campfire)
      assert entry.slots == {stack("beef", 1), nil, stack("kelp", 1), nil}
      # `System.arraycopy` of at most four: a short array leaves zeros.
      assert entry.progress == {10, 0, 3, 0}
      assert entry.totals == {600, 0, 600, 0}

      # No arrays at all read as zeros.
      bare = be("minecraft:campfire", {0, 64, 0})

      assert {:ok, _, {:campfire, %{progress: {0, 0, 0, 0}}}} =
               BlockEntity.convert(bare, campfire)

      {:compound, fields} =
        BlockEntity.container_tag({0, 64, 0}, "minecraft:campfire", %{campfire: entry})

      assert fields["CookingTimes"] == ints.([10, 0, 3, 0])
      assert fields["CookingTotalTimes"] == ints.([600, 0, 600, 0])

      assert {:ok, _, {:campfire, ^entry}} =
               BlockEntity.convert({:compound, fields}, campfire)
    end
  end

  describe "item holders" do
    # VMC-032c6: each holder exports its block entity's own fields.
    test "pots and jukeboxes save their own fields" do
      sides = put_elem(Valimc.Blocks.DecoratedPot.no_sides(), 0, stack("angler_pottery_sherd", 1))

      {:compound, pot} =
        BlockEntity.container_tag({0, 64, 0}, "minecraft:decorated_pot", %{
          kind: :decorated_pot,
          revision: 1,
          slots: {stack("wheat", 5)},
          sides: sides
        })

      assert {:compound, %{"id" => {:string, "minecraft:wheat"}}} = pot["item"]
      assert {:compound, %{"back" => _}} = pot["sherds"]
      refute Map.has_key?(pot, "Items")

      disc = stack("music_disc_cat", 1)

      {:compound, jukebox} =
        BlockEntity.container_tag({0, 64, 0}, "minecraft:jukebox", %{
          kind: :jukebox,
          revision: 1,
          slots: {disc},
          song: {Valimc.Blocks.Jukebox.song(disc), 40},
          playlist: 5
        })

      assert {:compound, %{"id" => {:string, "minecraft:music_disc_cat"}}} =
               jukebox["RecordItem"]

      assert jukebox["ticks_since_song_started"] == {:long, 40}
      assert jukebox["playlist_position"] == {:int, 5}

      {:compound, empty} =
        BlockEntity.container_tag({0, 64, 0}, "minecraft:jukebox", %{
          kind: :jukebox,
          revision: 1,
          slots: {nil},
          song: nil,
          playlist: nil
        })

      refute Map.has_key?(empty, "RecordItem") or Map.has_key?(empty, "Items")
    end

    test "a crafter and every item holder read back from a world file as they were" do
      crafter =
        %{
          Valimc.Blocks.Crafter.new()
          | slots: put_elem(Tuple.duplicate(nil, 9), 2, stack("stick", 7)),
            ticks: 3
        }
        |> Valimc.Blocks.Crafter.set_slot_state(5, false)

      pages = Enum.map(1..4, &%{"raw" => "page #{&1}", "filtered" => nil})

      book =
        stack("writable_book", 1, %{"minecraft:writable_book_content" => %{"pages" => pages}})

      disc = stack("music_disc_cat", 1)

      sides =
        put_elem(Valimc.Blocks.DecoratedPot.no_sides(), 1, stack("angler_pottery_sherd", 1))

      holders = [
        {"lectern", %{kind: :lectern, slots: {book}, page: 2}},
        {"decorated_pot", %{kind: :decorated_pot, slots: {stack("wheat", 5)}, sides: sides}},
        {"decorated_pot", Valimc.Blocks.Holders.new(:decorated_pot)},
        {"jukebox",
         %{
           kind: :jukebox,
           slots: {disc},
           song: {Valimc.Blocks.Jukebox.song(disc), 40},
           playlist: nil
         }},
        {"jukebox", %{kind: :jukebox, slots: {disc}, song: nil, playlist: 26}},
        {"chiseled_bookshelf",
         %{
           kind: :chiseled_bookshelf,
           slots: put_elem(Tuple.duplicate(nil, 6), 4, stack("book", 1)),
           last: 4
         }},
        {"oak_shelf", %{kind: :shelf, slots: {nil, stack("stone", 64), nil}, align: true}}
      ]

      for {block, kind, entry} <-
            [{"crafter", :crafter, crafter}] ++ for({b, e} <- holders, do: {b, :holder, e}) do
        state = BlockRegistry.default_state(block)
        type = Types.type_name(Types.type_id(state))
        tag = BlockEntity.container_tag({1, 64, 2}, type, entry)
        assert BlockEntity.convert(tag, state) == {:ok, {1, 64, 2}, {kind, entry}}
      end
    end

    test "chiseled bookshelves and shelves save their slots and own fields" do
      book = stack("book", 1)

      {:compound, shelf} =
        BlockEntity.container_tag({0, 64, 0}, "minecraft:chiseled_bookshelf", %{
          kind: :chiseled_bookshelf,
          revision: 1,
          slots: put_elem(Tuple.duplicate(nil, 6), 4, book),
          last: 4
        })

      assert shelf["last_interacted_slot"] == {:int, 4}
      assert {:list, {:compound, [%{"Slot" => {:byte, 4}}]}} = shelf["Items"]

      {:compound, items} =
        BlockEntity.container_tag({0, 64, 0}, "minecraft:shelf", %{
          kind: :shelf,
          revision: 1,
          slots: {nil, nil, nil},
          align: true
        })

      assert items["align_items_to_bottom"] == {:byte, 1}
      assert items["Items"] == {:list, {:end, []}}
    end
  end

  describe "preserved block entities" do
    defp preserved(tag, state) do
      {:ok, nbt} = BlockEntities.encode_nbt(tag)
      {:ok, entities} = BlockEntities.new(%{{1, 64, 1} => {Types.type_id(state), nbt}})
      entities
    end

    test "stored entries round trip, render while their block lives and protect their data" do
      sign =
        be("minecraft:sign", {1, 64, 1}, %{
          "front_text" => compound(%{"color" => {:string, "red"}})
        })

      entities = preserved(sign, @sign)
      assert {:ok, ^entities} = BlockEntities.new(BlockEntities.stored(entities))

      assert [{{1, 64, 1}, type, update}] =
               BlockEntities.chunk_entries(entities, {0, 0}, %{{1, 64, 1} => @sign})

      assert type == Types.type_id(@sign) and is_binary(update)
      assert BlockEntities.chunk_entries(entities, {0, 0}, %{{1, 64, 1} => @stone}) == []
      assert BlockEntities.chunk_entries(entities, {1, 0}, %{}) == []

      # A sign's text goes with it; what a banner and a hive hold goes with
      # their items. A shelf's items have nowhere to go.
      refute BlockEntities.protected?(entities, %{{1, 64, 1} => 0}, fn _ -> @sign end)
      banner = BlockRegistry.default_state("white_banner")
      patterns = NBT.list([compound(%{"color" => {:string, "red"}})])
      banners = preserved(be("minecraft:banner", {1, 64, 1}, %{"patterns" => patterns}), banner)
      current = fn _ -> banner end
      refute BlockEntities.protected?(banners, %{{1, 64, 1} => 0}, current)
      hive = BlockRegistry.default_state("beehive")
      bees = NBT.list([compound(%{"ticks_in_hive" => {:int, 1}})])
      hives = preserved(be("minecraft:beehive", {1, 64, 1}, %{"bees" => bees}), hive)
      refute BlockEntities.protected?(hives, %{{1, 64, 1} => 0}, fn _ -> hive end)
      shelf = BlockRegistry.default_state("oak_shelf")
      items = NBT.list([compound(item_tag(stack("stick", 1), 0))])
      shelves = preserved(be("minecraft:shelf", {1, 64, 1}, %{"Items" => items}), shelf)
      current = fn _ -> shelf end
      assert BlockEntities.protected?(shelves, %{{1, 64, 1} => 0}, current)
      turned = BlockRegistry.state("oak_shelf", %{"powered" => "true"})
      refute BlockEntities.protected?(shelves, %{{1, 64, 1} => turned}, current)
      refute BlockEntities.protected?(shelves, %{{2, 64, 1} => 0}, current)
      # A stale entry (its block already replaced) protects nothing.
      refute BlockEntities.protected?(shelves, %{{1, 64, 1} => 0}, fn _ -> @stone end)
      # It goes once its block does.
      was = %{{1, 64, 1} => @sign}
      assert BlockEntities.changed(entities, %{{1, 64, 1} => @sign + 1}, was) == entities
      assert BlockEntities.changed(entities, %{{1, 64, 1} => @stone}, was).entries == %{}

      # Another kind of sign starts blank, though its type is the same.
      spruce = Valimc.Data.Blocks.default_state("spruce_sign")
      assert BlockEntities.changed(entities, %{{1, 64, 1} => spruce}, was).entries == %{}
    end

    test "an entry without data can be removed with its block; invalid stores are refused" do
      empty = preserved(be("minecraft:sign", {1, 64, 1}), @sign)
      refute BlockEntities.protected?(empty, %{{1, 64, 1} => 0}, fn _ -> @sign end)
      assert [{_, _, nil}] = BlockEntities.chunk_entries(empty, {0, 0}, %{{1, 64, 1} => @sign})

      assert {:error, _} = BlockEntities.new(%{{0, 0, 0} => {9999, <<>>}})
      assert {:error, _} = BlockEntities.new(%{{0, 0, 0} => {1, <<1, 2, 3>>}})
      assert {:error, _} = BlockEntities.new(%{"x" => 1})
    end
  end
end
