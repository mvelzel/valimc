defmodule Valimc.M4PersistenceTest do
  @moduledoc """
  The M4 gate's persistence check (VMC-084 item 3), for what a section
  owns: enchanted items (enchantments, stored enchantments, repair costs,
  damage), potions (plain, splash, lingering, custom effects, tipped
  arrows), a carried shulker box holding them, every container block
  VMC-032c landed with them inside, the same items on the ground, and a
  villager's trades, uses, demand, experience and level.

  One scene is built in section `b`, then each test takes it through one
  way of stopping or moving and compares the whole of it: a crash with the
  changes only in the log, a crash after a checkpoint (with frames after
  it), a clean shutdown, and a merge into another group and a split out
  of it (each then saving from the group that holds it). The raid has its
  own (`Valimc.RaidRegionTest` and the serial module below); the player's
  inventory and ender chest are `Valimc.M4PersistenceTest.Player`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.{Brewing, Campfire, Jukebox}
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Data.{Float32, PotionTypes}
  alias Valimc.Entity.{Body, ItemMotionState, Store}
  alias Valimc.Protocol.{ItemStack, PotionContents}
  alias Valimc.TestScope
  alias Valimc.World.{Containers, Region}

  # The stacks the gate names, each with the components play gives them.
  def sword do
    %{
      ItemStack.new("diamond_sword")
      | components: %{
          "minecraft:enchantments" => %{
            "minecraft:sharpness" => 5,
            "minecraft:looting" => 3,
            "minecraft:fire_aspect" => 2,
            "minecraft:mending" => 1
          },
          "minecraft:repair_cost" => 7,
          "minecraft:damage" => 213
        }
    }
  end

  def book do
    %{
      ItemStack.new("enchanted_book")
      | components: %{
          "minecraft:stored_enchantments" => %{
            "minecraft:protection" => 4,
            "minecraft:unbreaking" => 3
          },
          "minecraft:repair_cost" => 3
        }
    }
  end

  def pickaxe do
    %{
      ItemStack.new("netherite_pickaxe")
      | components: %{
          "minecraft:enchantments" => %{"minecraft:efficiency" => 5, "minecraft:silk_touch" => 1},
          "minecraft:repair_cost" => 31
        }
    }
  end

  def potion(item, name, count \\ 1) do
    contents = %{PotionContents.empty() | potion: PotionTypes.id(name)}
    %{ItemStack.new(item, count) | components: %{"minecraft:potion_contents" => contents}}
  end

  # A potion of custom effects, colour and name (`/give` and loot make these).
  def custom_potion do
    contents = %{
      PotionContents.empty()
      | color: 0x3F76E4,
        name: "valimc_test",
        effects: [{5, [{600, 1, false, true, true}]}, {1, [{1200, 0, true, false, true}]}]
    }

    %{ItemStack.new("splash_potion") | components: %{"minecraft:potion_contents" => contents}}
  end

  def potions do
    [
      potion("potion", "strong_healing"),
      potion("splash_potion", "strength"),
      potion("lingering_potion", "weakness"),
      potion("tipped_arrow", "long_fire_resistance", 16),
      custom_potion()
    ]
  end

  # A shulker box as an item: what breaking a full one leaves to carry.
  def carried_box do
    inside =
      [sword(), book() | potions()] ++ List.duplicate(nil, 27 - 2 - length(potions()))

    %{ItemStack.new("black_shulker_box") | components: %{"minecraft:container" => inside}}
  end

  def rich, do: [sword(), book(), pickaxe(), carried_box() | potions()]

  def slots(stacks, size),
    do: List.to_tuple(stacks ++ List.duplicate(nil, size - length(stacks)))

  setup do
    nonce = System.unique_integer([:positive])
    a = {93_500 + rem(nonce, 3_333) * 3, 2611}
    b = {elem(a, 0) + 1, elem(a, 1)}
    base = Path.join(System.tmp_dir!(), "valimc-m4-persist-#{nonce}")

    # Changes wait for a flush, so each test decides what reaches the log;
    # the test, not the regionizer, moves sections.
    TestScope.isolate([a, b],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false
    )

    on_exit(fn ->
      for key <- [a, b], {pid, _} <- Valimc.TestWorld.registered(key) do
        try do
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    {:ok, {pa, _}} = Valimc.TestWorld.item_owner(a)
    {:ok, ob} = Valimc.TestWorld.item_owner(b)
    {bx, bz} = b
    %{a: a, b: b, base: base, pa: pa, ob: ob, x: bx * 128, z: bz * 128}
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  # Change the entry at `at` through its kind's own fenced replace.
  defp fill(owner, at, change) do
    Valimc.TestRegion.replace_section(owner, fn section ->
      entry = section.containers.entries[at]
      {:ok, containers, _} = change.(section.containers, entry)
      %{section | containers: containers}
    end)
  end

  defp group(key) do
    {:ok, {pid, _}} = Valimc.TestWorld.owner(key)
    pid
  end

  @villager <<0x5E1::128>>

  # Every container block of VMC-032c with the gate's items in it, the same
  # items on the ground, and a librarian of level 3 with used trades.
  defp scene(ctx) do
    {x, z} = {ctx.x + 10, ctx.z + 10}
    at = fn i -> {x + 2 * i, 64, z} end

    blocks = %{
      at.(0) => Registry.state("barrel", %{"facing" => "up", "open" => "false"}),
      at.(1) => Registry.state("black_shulker_box", %{"facing" => "up"}),
      at.(2) => Registry.default_state("chest"),
      at.(3) => Registry.default_state("copper_chest"),
      at.(4) => Registry.default_state("decorated_pot"),
      at.(5) => Jukebox.with_record(true),
      at.(6) => Registry.state("chiseled_bookshelf", %{"facing" => "south"}),
      at.(7) => Registry.state("oak_shelf", %{"facing" => "south", "powered" => "false"}),
      at.(8) => Registry.state("lectern", %{"facing" => "south", "has_book" => "true"}),
      at.(9) => Registry.state("campfire", %{"lit" => "false", "facing" => "east"}),
      at.(10) => Registry.state("crafter", %{"orientation" => "north_up"}),
      at.(11) => Registry.default_state("brewing_stand")
    }

    set(ctx.ob, blocks)

    for {position, _} <- blocks,
        do:
          assert(
            Valimc.TestRegion.section(ctx.ob).containers.entries[position],
            inspect(position)
          )

    # A placed shulker box takes no box (`ShulkerBoxBlockEntity.canPlaceItemThroughFace`).
    for i <- 0..3 do
      stacks = if i == 1, do: rich() -- [carried_box()], else: rich()

      fill(ctx.ob, at.(i), fn c, e ->
        Containers.replace(c, at.(i), e.revision, slots(stacks, tuple_size(e.slots)))
      end)
    end

    disc = ItemStack.new("music_disc_pigstep")
    sherd = ItemStack.new("angler_pottery_sherd")

    holders = [
      {4,
       %{
         slots: {potion("tipped_arrow", "long_fire_resistance", 16)},
         sides: {sherd, nil, nil, nil}
       }},
      {5, %{slots: {disc}, song: {Jukebox.song(disc), 321}}},
      {6, %{slots: slots([book(), nil, book()], 6), last: 2}},
      {7, %{slots: {sword(), potion("lingering_potion", "weakness"), pickaxe()}, align: true}},
      {8, %{slots: {writable_book()}, page: 2}}
    ]

    for {i, fields} <- holders,
        do: fill(ctx.ob, at.(i), &Containers.put_holder(&1, at.(i), &2.revision, fields))

    {:ok, campfire} = Campfire.place_food(%Campfire{}, ItemStack.new("cod"))
    campfire = %{campfire | progress: {120, 0, 0, 0}, totals: {600, 600, 600, 600}}
    fill(ctx.ob, at.(9), &Containers.replace_campfire(&1, at.(9), &2.revision, campfire))

    fill(ctx.ob, at.(10), fn c, e ->
      crafter = %{e | slots: slots([sword(), nil, book()], 9), disabled: 0b10010, ticks: 3}
      Containers.replace_crafter(c, at.(10), e.revision, crafter)
    end)

    brewing = %Brewing{
      slots: {
        potion("potion", "strength"),
        potion("splash_potion", "fire_resistance"),
        potion("lingering_potion", "weakness"),
        ItemStack.new("gunpowder", 3),
        ItemStack.new("blaze_powder", 4)
      },
      fuel: 17,
      total_fuel: 20
    }

    fill(ctx.ob, at.(11), &Containers.replace_brewing(&1, at.(11), &2.revision, brewing))

    ground =
      for {stack, i} <- Enum.with_index(rich()),
          do: %{
            uuid: <<0x6E0 + i::128>>,
            x: x + 0.5 + i,
            y: 64.0,
            z: z + 6.5,
            kind: :item,
            stack: stack,
            motion: %ItemMotionState{age: 40 + i, pickup_delay: 0, no_gravity: true}
          }

    :ok = Region.drop_items(ctx.ob, ground ++ [villager_record(x, z)])
    Map.keys(blocks)
  end

  defp writable_book do
    content = %{"pages" => for(n <- 1..3, do: %{"raw" => "page #{n}", "filtered" => nil})}

    %{
      ItemStack.new("writable_book")
      | components: %{"minecraft:writable_book_content" => content}
    }
  end

  defp villager_record(x, z) do
    emerald = ItemStack.new("emerald", 20)

    offers = [
      %{
        buy: emerald,
        buy_b: ItemStack.new("book"),
        sell: %{book() | components: Map.delete(book().components, "minecraft:repair_cost")},
        uses: 3,
        max_uses: 12,
        reward_exp: true,
        special_price: -2,
        demand: 4,
        price_multiplier: Float32.round(0.2),
        xp: 10
      },
      %{
        buy: ItemStack.new("paper", 24),
        buy_b: nil,
        sell: ItemStack.new("emerald"),
        uses: 16,
        max_uses: 16,
        reward_exp: true,
        special_price: 0,
        demand: 9,
        price_multiplier: Float32.round(0.05),
        xp: 2
      }
    ]

    {:ok, body} = Body.new("minecraft:villager")

    data = %{
      body.data
      | profession: "minecraft:librarian",
        level: 3,
        xp: 75,
        finalized: true,
        offers: offers,
        last_restock: 12_000,
        restocks_today: 1,
        restock_day: 3
    }

    body = %{body | data: data, mob: %{body.mob | no_ai: true}}
    Store.body_record(body, @villager, {x + 0.5, 64.0, z + 3.5})
  end

  # What the gate asks to survive, read from wherever the section is now.
  defp observed(ctx, positions) do
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.b)
    section = Valimc.TestRegion.section(owner)
    store = section.entities.store

    ground =
      for {_, %{kind: :item, entity: e, stack: stack}} <- store.entries,
          into: %{},
          do: {e.uuid, stack}

    {:ok, {_, id, _}} = Store.find(store, @villager)

    %{
      containers: Map.new(positions, &{&1, section.containers.entries[&1]}),
      ground: ground,
      villager: Map.take(store.entries[id].body.data, villager_fields())
    }
  end

  defp villager_fields,
    do: [
      :profession,
      :level,
      :xp,
      :offers,
      :finalized,
      :last_restock,
      :restocks_today,
      :restock_day,
      :villager_type
    ]

  # The scene as built, checked against what was asked for.
  defp built(ctx) do
    positions = scene(ctx)
    seen = observed(ctx, positions)
    assert map_size(seen.ground) == length(rich())
    assert Enum.sort(Map.values(seen.ground)) == Enum.sort(rich())
    assert seen.villager.level == 3 and seen.villager.xp == 75
    assert [%{uses: 3, demand: 4, special_price: -2}, %{uses: 16}] = seen.villager.offers
    assert Enum.all?(seen.containers, fn {_, entry} -> entry != nil end)
    {positions, seen}
  end

  defp flush_and_kill(key) do
    pid = group(key)
    :ok = Region.flush(pid)
    TestScope.kill(pid)
  end

  # A checkpoint of section `key` (`/save-all`), waited for.
  defp checkpoint(key) do
    {pid, epoch, _} = Valimc.TestWorld.lookup(key)
    :ok = Region.flush(pid)
    send(pid, {:resource, epoch, {:save, :force}})

    Valimc.TestWait.until(fn ->
      storage = Valimc.TestRegion.section(pid, key).storage
      storage.checkpointing == nil and storage.seq > 0 and storage.checkpoint_seq == storage.seq
    end)
  end

  test "a crash keeps what reached the log", ctx do
    {positions, seen} = built(ctx)
    flush_and_kill(ctx.b)
    assert observed(ctx, positions) == seen
  end

  test "a crash after a checkpoint keeps it and the frames after it", ctx do
    {positions, seen} = built(ctx)
    checkpoint(ctx.b)
    assert Valimc.TestDisk.read(ctx.base, ctx.b, :containers) != nil

    # After the checkpoint, a slot changes: only a frame holds it.
    barrel = Enum.min(positions)

    fill(ctx.ob, barrel, fn c, e ->
      Containers.replace(c, barrel, e.revision, put_elem(e.slots, 26, sword()))
    end)

    seen = %{seen | containers: Map.update!(seen.containers, barrel, &put_elem_slots(&1, 26))}
    flush_and_kill(ctx.b)
    back = observed(ctx, positions)
    assert elem(back.containers[barrel].slots, 26) == sword()

    assert Map.update!(back, :containers, &Map.new(&1, fn {k, v} -> {k, drop_revision(v)} end)) ==
             Map.update!(seen, :containers, &Map.new(&1, fn {k, v} -> {k, drop_revision(v)} end))
  end

  test "a clean shutdown keeps everything without a flush", ctx do
    {positions, seen} = built(ctx)
    :ok = DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, group(ctx.b))
    assert observed(ctx, positions) == seen
  end

  test "a merge and a split carry the scene, and each group saves it", ctx do
    {positions, seen} = built(ctx)
    {pb, _} = ctx.ob

    # The merge: section b joins a's group.
    {:ok, [_]} = Region.hand_over(pb, ctx.pa)
    Valimc.TestWait.until(fn -> group(ctx.b) == ctx.pa end)
    assert Enum.sort(Region.sections(ctx.pa)) == Enum.sort([ctx.a, ctx.b])
    assert observed(ctx, positions) == seen

    # Saved from the merged group: a crash there loses nothing.
    flush_and_kill(ctx.b)
    assert observed(ctx, positions) == seen

    # Merged again, then split into a new group of its own.
    {:ok, {pa, _}} = Valimc.TestWorld.owner(ctx.a)
    {:ok, [_]} = Region.hand_over(group(ctx.b), pa)
    Valimc.TestWait.until(fn -> group(ctx.b) == pa end)
    {:ok, split, [_]} = Region.split(pa, :overworld, [ctx.b])
    Valimc.TestWait.until(fn -> group(ctx.b) == split end)
    assert Region.sections(split) == [ctx.b]
    assert observed(ctx, positions) == seen

    # And saved from there.
    flush_and_kill(ctx.b)
    assert observed(ctx, positions) == seen
  end

  defp put_elem_slots(entry, i), do: %{entry | slots: put_elem(entry.slots, i, sword())}
  defp drop_revision(nil), do: nil
  defp drop_revision(entry), do: Map.delete(entry, :revision)
end

defmodule Valimc.M4PersistenceTest.Player do
  @moduledoc """
  The M4 gate's persistence check for what a player holds (VMC-084 item 3):
  the gate's enchanted and potion items, and a carried shulker box of them,
  in the inventory (armour and offhand too) and the ender chest, written by
  the server's own frames and checkpoints, through a crash of the group
  hosting the player, a checkpoint and a crash after it, a move to another
  group, and a clean leave.
  """
  use ExUnit.Case, async: false
  # Socket player sessions, which drive the shared login path.
  @moduletag :tcp
  @moduletag timeout: 180_000

  import Valimc.M4PersistenceTest,
    only: [sword: 0, book: 0, pickaxe: 0, potions: 0, carried_box: 0, rich: 0]

  alias Valimc.Menus.Inventory
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.Region

  setup do
    ctx = TestPlayer.scope("Persist", {149_000, 1013}, cleanup_radius: 2)
    # The test, not the regionizer, decides which group holds which section.
    TestScope.isolate(TestScope.neighborhood(ctx.key, 2), regionizer: false)
    TestPlayer.save(ctx, ctx.pose, Inventory.new())
    ctx
  end

  defp chestplate do
    %{
      ItemStack.new("diamond_chestplate")
      | components: %{
          "minecraft:enchantments" => %{
            "minecraft:protection" => 4,
            "minecraft:unbreaking" => 3,
            "minecraft:mending" => 1
          },
          "minecraft:repair_cost" => 15
        }
    }
  end

  defp slots(first, stacks),
    do: stacks |> Enum.with_index(first) |> Map.new(fn {s, i} -> {i, s} end)

  # The inventory and ender chest the server is given to keep.
  defp held do
    inventory =
      slots(9, rich())
      |> Map.merge(%{36 => sword(), 37 => hd(potions()), 6 => chestplate(), 45 => book()})

    %{slots: inventory, ender: slots(0, Enum.reverse(rich()))}
  end

  defp group(pid), do: :sys.get_state(pid).owner

  # Put `held` into the playing session (a hosted callback, which its
  # group's next frame takes).
  defp give(pid, held) do
    :ok =
      TestConn.call(pid, fn s ->
        {:reply, :ok,
         %{
           s
           | inventory: %{s.inventory | slots: held.slots},
             player: %{s.player | ender_items: held.ender}
         }}
      end)
  end

  defp holds?(pid, held) do
    s = TestPlayer.state(pid)
    s.inventory.slots == held.slots and s.player.ender_items == held.ender
  end

  defp file_holds?(ctx, held) do
    with {:ok, bytes} <- File.read(ctx.path),
         {:ok, saved} <- PlayerState.decode(bytes, ctx.uuid) do
      saved.inventory.slots == held.slots and saved.ender_items == held.ender
    else
      _ -> false
    end
  end

  # Crash the group hosting the player once its frames are durable; the
  # player is disconnected, and the next login reads every durable frame.
  defp crash(ctx, pid) do
    owner = group(pid)
    :ok = Region.flush(owner)
    TestScope.kill(owner)
    TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    TestPlayer.login(ctx)
  end

  test "the inventory and ender chest survive crashes, a checkpoint, a group move and a leave",
       ctx do
    {_client, pid} = TestPlayer.login(ctx)
    held = held()
    give(pid, held)

    # 1. A crash with the items only in the group's log.
    refute file_holds?(ctx, held)
    {_client, pid} = crash(ctx, pid)
    assert holds?(pid, held)

    # 2. A checkpoint replaces the file; a change after it is a frame; a
    # crash keeps both.
    TestPlayer.checkpointed(pid)
    assert file_holds?(ctx, held)

    moved = %{
      held
      | slots: held.slots |> Map.delete(36) |> Map.put(44, sword()),
        ender: Map.put(held.ender, 26, pickaxe())
    }

    give(pid, moved)
    {client, pid} = crash(ctx, pid)
    assert holds?(pid, moved)

    # 3. The player moves to another group with its items and saves from there.
    source = group(pid)
    {rx, rz} = ctx.key
    {:ok, {target, _}} = TestWorld.owner({rx + 1, rz})
    assert target != source
    {:ok, [_]} = Region.hand_over(source, target)
    TestWait.until(fn -> group(pid) == target end)
    assert holds?(pid, moved)
    again = %{moved | slots: Map.put(moved.slots, 35, carried_box())}
    give(pid, again)
    _ = TestPlayer.saved(ctx, pid, &(&1.inventory.slots == again.slots))
    assert file_holds?(ctx, again)

    # 4. A clean leave writes the file; the next login reads it.
    Client.close(client)
    TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    assert file_holds?(ctx, again)
    {_client, pid} = TestPlayer.login(ctx)
    assert holds?(pid, again)
  end
end
