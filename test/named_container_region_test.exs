defmodule Valimc.NamedContainerRegionTest do
  @moduledoc """
  Occupied furnaces and named containers in region owners (VMC-032c5): an
  occupied furnace mined in survival or removed in creative spills its slots
  and pays out its stored experience once, in the commit that removes it; a
  container placed from a named item keeps the name in its entry, shows it as
  its menu title, keeps it through a restart and drops it with the block.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.{BlockData, Cooking}
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.TestScope
  alias Valimc.World.{BlockBatch, Containers, Region}

  @custom_name "minecraft:custom_name"
  @stick_lock {:compound, %{"items" => {:string, "minecraft:stick"}}}

  setup do
    nonce = System.unique_integer([:positive])
    key = {99_000 + rem(nonce, 3_333) * 3, 2610}
    base = Path.join(System.tmp_dir!(), "valimc-named-#{nonce}")

    TestScope.isolate(key,
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.item_owner(key)
    {rx, rz} = key
    %{key: key, owner: owner, x: rx * 128, z: rz * 128}
  end

  defp entry(owner, at), do: Valimc.TestRegion.section(owner).containers.entries[at]

  defp records(owner, kind) do
    for {_, %{kind: ^kind} = record} <- Valimc.TestRegion.section(owner).entities.store.entries,
        do: record
  end

  defp restart(ctx) do
    pids = for {pid, _} <- Valimc.TestWorld.registered(ctx.key), uniq: true, do: pid
    for pid <- pids, do: :ok = Region.flush(pid)
    for pid <- pids, do: TestScope.kill(pid)
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    owner
  end

  defp grant(kind, {x, y, z}) do
    %{
      kind: kind,
      mode: :survival,
      eye: {x + 0.5, y + 1.6, z + 2.5},
      expires: Valimc.TestRegion.grant_expires(),
      hand: :main,
      secondary: false,
      main: false,
      off: false
    }
  end

  defp place(owner, at, block, stack \\ nil) do
    {:ok, observed} = Region.observe_blocks(owner, [at])
    {:ok, batch} = BlockBatch.prepare(%{at => block})

    data = stack && {at, BlockData.compound(stack, block, at, false)}
    Region.place_block(owner, observed.fence, batch, Valimc.TestRegion.grant_expires(), data)
  end

  defp mine(owner, at, loot) do
    block = Valimc.TestBlocks.get(at)
    records = for stack <- loot, do: Valimc.Entity.ItemDrop.pop(at, stack)

    Region.mine_block(owner, at, %{at => {block, Valimc.Blocks.after_removal(block)}}, records)
  end

  defp count_of(records, name) do
    id = ItemTypes.id(name)
    Enum.sum(for %{stack: %{item_id: ^id, count: n}} <- records, do: n)
  end

  defp occupy(owner, at) do
    {:ok, block} = Valimc.Blocks.CookingBlocks.placement(:furnace, 0.0)
    {:ok, recipe} = Valimc.Blocks.CookingRecipes.find(ItemStack.new("raw_iron"), block)

    cooking = %Cooking{
      slots:
        {ItemStack.new("raw_iron", 5), ItemStack.new("coal", 3), ItemStack.new("iron_ingot", 9)},
      burn_left: 100,
      burn_total: 1600,
      progress: 40,
      total: 200
    }

    Valimc.TestRegion.replace_section(owner, fn section ->
      %{revision: revision} = section.containers.entries[at]

      {:ok, containers, _} =
        Containers.replace_cooking(section.containers, at, revision, cooking, %{
          recipe.key => 20
        })

      %{section | containers: containers}
    end)

    {:ok, xp} = Valimc.Blocks.CookingRecipes.experience(recipe.key)
    floor(20 * xp)
  end

  test "an occupied furnace spills its slots and pays out its experience once, in survival and creative",
       ctx do
    {:ok, block} = Valimc.Blocks.CookingBlocks.placement(:furnace, 0.0)
    survival = {ctx.x + 20, 64, ctx.z + 20}
    creative = {ctx.x + 24, 64, ctx.z + 20}

    for at <- [survival, creative] do
      {:ok, _} = place(ctx.owner, at, block)
    end

    xp = occupy(ctx.owner, survival)
    ^xp = occupy(ctx.owner, creative)

    assert :ok = mine(ctx.owner, survival, [ItemStack.new("furnace")])
    assert entry(ctx.owner, survival) == nil
    items = records(ctx.owner, :item)

    assert {count_of(items, "raw_iron"), count_of(items, "coal"), count_of(items, "iron_ingot"),
            count_of(items, "furnace")} == {5, 3, 9, 1}

    orbs = records(ctx.owner, :orb)
    total = Enum.sum(for orb <- orbs, do: orb.value * orb.count)
    assert total in [xp, xp + 1]
    {x, y, z} = survival

    assert Enum.all?(
             orbs,
             &({&1.entity.x, &1.entity.y, &1.entity.z} == {x + 0.5, y + 0.5, z + 0.5})
           )

    # The removal committed with its spill: a restart holds both, once.
    owner = restart(ctx)
    assert entry(owner, survival) == nil
    assert length(records(owner, :item)) == length(items)
    assert Enum.sum(for orb <- records(owner, :orb), do: orb.value * orb.count) == total

    # Creative removal (`destroy_block`) spills the same, with no block loot.
    {:ok, observed} = Region.observe_blocks(owner, [creative])
    :ok = Region.destroy_block(owner, observed.fence, creative, Valimc.TestRegion.grant_expires())
    assert entry(owner, creative) == nil
    items = records(owner, :item)

    assert {count_of(items, "raw_iron"), count_of(items, "coal"), count_of(items, "iron_ingot"),
            count_of(items, "furnace")} == {10, 6, 18, 1}

    all = Enum.sum(for orb <- records(owner, :orb), do: orb.value * orb.count)
    assert (all - total) in [xp, xp + 1]
  end

  test "a named container keeps its name through placement, its menu title, a restart and breaking",
       ctx do
    name = {:string, "Ore Store"}
    {:ok, furnace} = Valimc.Blocks.CookingBlocks.placement(:furnace, 0.0)

    cases = [
      {"chest", Registry.default_state("chest"), :chest},
      {"barrel", Registry.default_state("barrel"), :storage},
      {"furnace", furnace, :cooking},
      {"hopper", Registry.default_state("hopper"), :hopper},
      {"dropper", Registry.default_state("dropper"), :dispenser},
      {"blue_shulker_box", Registry.default_state("blue_shulker_box"), :storage}
    ]

    placed =
      for {{item, block, menu}, i} <- Enum.with_index(cases) do
        at = {ctx.x + 20 + 3 * i, 64, ctx.z + 30}
        stack = %{ItemStack.new(item) | components: %{@custom_name => name}}
        {:ok, _} = place(ctx.owner, at, block, stack)
        assert %{name: ^name} = entry(ctx.owner, at)
        assert {^menu, _, view} = Region.menu(ctx.owner, self(), at, grant(:open, at))
        assert view.name == name
        {item, at, menu, view}
      end

    # The title is the name in place of the default translation.
    for {_, _, menu, view} <- placed do
      {_, body} =
        case menu do
          :chest -> Valimc.Menus.Packets.open_chest(17, 3, view[:name])
          :storage -> Valimc.Menus.Packets.open_storage(17, view.kind, view[:name])
          :cooking -> Valimc.Menus.Packets.open_cooking(17, view.kind, view[:name])
          _ -> Valimc.Menus.Packets.open_machine(17, view.kind, view[:name])
        end

      body = IO.iodata_to_binary(body)
      assert :binary.match(body, "Ore Store") != :nomatch
      refute :binary.match(body, "container.") != :nomatch
    end

    owner = restart(ctx)

    for {item, at, _, _} <- placed do
      assert %{name: ^name} = entry(owner, at), item
      loot = if item == "blue_shulker_box", do: [], else: [ItemStack.new(item)]
      assert :ok = mine(owner, at, loot)
      assert entry(owner, at) == nil
    end

    dropped = records(owner, :item)
    assert length(dropped) == length(placed)

    for %{stack: stack} <- dropped do
      assert ItemStack.component(stack, @custom_name) == name
    end

    # An unnamed placement keeps no name.
    plain = {ctx.x + 60, 64, ctx.z + 30}
    {:ok, _} = place(owner, plain, Registry.default_state("barrel"))
    refute Map.has_key?(entry(owner, plain), :name)
  end

  test "a banner's patterns, a head's profile and a table's name go on their items", ctx do
    patterns = [%{"pattern" => "minecraft:creeper", "color" => "black"}]

    tags = [
      {"white_banner", %{"minecraft:banner_patterns" => pattern_tag(patterns)}},
      {"player_head", %{"minecraft:profile" => {:compound, %{"name" => {:string, "Someone"}}}}},
      {"enchanting_table", %{@custom_name => {:string, "Named"}}},
      # What these keep of a name nothing shows, nor does their loot copy it.
      {"ender_chest", %{@custom_name => {:string, "Named"}}},
      {"decorated_pot", %{@custom_name => {:string, "Named"}}},
      {"barrel", %{"minecraft:lore" => {:list, {:string, ["Old"]}}}}
    ]

    placed =
      for {{item, components}, i} <- Enum.with_index(tags) do
        at = {ctx.x + 20 + 3 * i, 64, ctx.z + 40}

        {:ok, stack} =
          Valimc.Protocol.ItemData.stack(
            {:compound,
             %{
               "id" => {:string, "minecraft:" <> item},
               "components" =>
                 {:compound, Map.put(components, "minecraft:rarity", {:string, "epic"})}
             }}
          )

        {:ok, _} = place(ctx.owner, at, Registry.default_state(item), stack)
        {item, at, stack}
      end

    owner = restart(ctx)

    for {item, at, stack} <- placed do
      {:ok, update} = Region.block_entity_update(owner, at)
      # Only a banner, a head and a pot show something of what they hold.
      assert update == nil == item in ~w(enchanting_table ender_chest barrel)

      # Only a banner's pick has its components without asking for the data.
      {:ok, plain} = Region.picked_block(owner, at, false)
      {:ok, full} = Region.picked_block(owner, at, true)
      assert ItemStack.same_item?(plain, stack) == (item == "white_banner")
      # A pot and a barrel say that they are empty, too.
      full = %{full | components: Map.take(full.components, Map.keys(stack.components))}
      assert ItemStack.same_item?(full, stack), item

      assert :ok = mine(owner, at, [ItemStack.new(item)])

      [dropped] =
        for %{stack: dropped} <- records(owner, :item),
            dropped.item_id == stack.item_id,
            do: dropped

      # The rarity only a banner's loot table copies.
      want =
        case item do
          "white_banner" -> stack
          item when item in ~w(ender_chest decorated_pot barrel) -> ItemStack.new(item)
          _ -> without_rarity(stack)
        end

      assert ItemStack.same_item?(dropped, want), item
    end
  end

  test "a banner that loses its support drops with its patterns", ctx do
    {x, y, z} = at = {ctx.x + 20, 64, ctx.z + 60}
    patterns = pattern_tag([%{"pattern" => "minecraft:border", "color" => "lime"}])

    {:ok, banner} =
      Valimc.Protocol.ItemData.stack(
        {:compound,
         %{
           "id" => {:string, "minecraft:red_banner"},
           "components" => {:compound, %{"minecraft:banner_patterns" => patterns}}
         }}
      )

    {:ok, _} = place(ctx.owner, {x, y - 1, z}, Registry.default_state("stone"))
    {:ok, _} = place(ctx.owner, at, Registry.default_state("red_banner"), banner)
    assert :ok = mine(ctx.owner, {x, y - 1, z}, [])
    Region.step(ctx.owner, 2)
    assert [^banner] = Enum.map(records(ctx.owner, :item), & &1.stack)
  end

  test "a locked chest spills its contents and drops with its name", ctx do
    at = {ctx.x + 20, 64, ctx.z + 50}

    {:ok, stack} =
      Valimc.Protocol.ItemData.stack(
        {:compound,
         %{
           "id" => {:string, "minecraft:chest"},
           "components" =>
             {:compound,
              %{
                @custom_name => {:string, "Vault"},
                "minecraft:lock" => @stick_lock,
                "minecraft:container" =>
                  {:list,
                   {:compound,
                    [
                      %{
                        "slot" => {:int, 3},
                        "item" => {:compound, %{"id" => {:string, "minecraft:diamond"}}}
                      }
                    ]}}
              }}
         }}
      )

    {:ok, _} = place(ctx.owner, at, Registry.default_state("chest"), stack)
    assert %{lock: @stick_lock, name: {:string, "Vault"}} = entry(ctx.owner, at)
    {:ok, full} = Region.picked_block(ctx.owner, at, true)
    assert ItemStack.same_item?(full, stack)

    assert :ok = mine(ctx.owner, at, [ItemStack.new("chest")])
    stacks = Enum.map(records(ctx.owner, :item), & &1.stack)
    named = %{ItemStack.new("chest") | components: %{@custom_name => {:string, "Vault"}}}
    assert Enum.sort(stacks) == Enum.sort([ItemStack.new("diamond"), named])
  end

  test "every locked container opens for its key alone, and a box keeps its lock (VMC-051f2)",
       ctx do
    {:ok, furnace} = Valimc.Blocks.CookingBlocks.placement(:furnace, 0.0)

    cases = [
      {"chest", :chest},
      {"barrel", :storage},
      {"furnace", :cooking},
      {"hopper", :hopper},
      {"dispenser", :dispenser},
      {"brewing_stand", :brewing},
      {"crafter", :crafter},
      {"red_shulker_box", :storage}
    ]

    placed =
      for {{item, menu}, i} <- Enum.with_index(cases) do
        at = {ctx.x + 20 + 3 * i, 64, ctx.z + 70}
        block = if item == "furnace", do: furnace, else: Registry.default_state(item)
        lock = Valimc.Protocol.ItemData.component_value("minecraft:lock", @stick_lock)
        stack = %{ItemStack.new(item) | components: %{"minecraft:lock" => lock}}
        {:ok, _} = place(ctx.owner, at, block, stack)
        {item, block, at, menu}
      end

    owner = restart(ctx)

    for {item, block, {x, y, z} = at, menu} <- placed do
      open = &Region.menu(owner, self(), at, Map.merge(grant(:open, at), &1))
      centre = {x + 0.5, y + 0.5, z + 0.5}
      assert {:locked, ^block, %{lock: @stick_lock}, ^centre} = open.(%{}), item
      wrong = %{key: ItemStack.new("dirt"), main: true}
      assert {:locked, _, _, _} = open.(wrong)
      # Sneaking with an item in the hand is no use of the block.
      assert :pass = open.(Map.put(wrong, :secondary, true))
      assert {^menu, ^block, _} = open.(%{key: ItemStack.new("stick"), main: true}), item
      assert {^menu, ^block, _} = open.(%{mode: :spectator})
    end

    {_, _, at, _} = List.last(placed)
    assert :ok = mine(owner, at, [ItemStack.new("red_shulker_box")])
    [%{stack: box}] = records(owner, :item)
    assert %{"items" => ["minecraft:stick"]} = ItemStack.component(box, "minecraft:lock")
    assert ItemStack.decode(IO.iodata_to_binary(ItemStack.encode(box))) == {:ok, box}
  end

  defp pattern_tag(patterns),
    do:
      Valimc.Data.NBT.list(
        for p <- patterns, do: {:compound, Map.new(p, fn {k, v} -> {k, {:string, v}} end)}
      )

  defp without_rarity(stack),
    do: %{stack | components: Map.delete(stack.components, "minecraft:rarity")}

  test "a joined chest is titled by its first half's name, else its second's", _ctx do
    name = {:string, "Left"}
    key = {0, 0}
    right = {1, 64, 1}
    left = {2, 64, 1}
    {:ok, containers, a} = Containers.create(%Containers{}, key, right, 3)
    {:ok, containers, b} = Containers.create(containers, key, left, 3)
    fetch = &containers.entries[&1]
    {:ok, view} = Containers.chest_view([right, left], fetch)
    refute Map.has_key?(view, :name)

    {:ok, named, _} = Containers.put_tags(containers, left, b.revision, %{name: name})
    {:ok, view} = Containers.chest_view([right, left], &named.entries[&1])
    assert view.name == name

    {:ok, both, _} = Containers.put_tags(named, right, a.revision, %{name: {:string, "Right"}})
    {:ok, view} = Containers.chest_view([right, left], &both.entries[&1])
    assert view.name == {:string, "Right"}

    revision = both.entries[right].revision

    assert {:error, :invalid_container_name} =
             Containers.put_tags(both, right, revision, %{name: :unsupported})
  end
end
