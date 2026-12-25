defmodule Valimc.LootDataTest do
  # Publishes what packs hold, which all tests share.
  use ExUnit.Case, async: false
  alias Valimc.Blocks.{Loot, MiningLoot}
  alias Valimc.Commands.LootData
  alias Valimc.Commands.LootData.Play
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.{ItemData, ItemStack}

  # As `Valimc.Commands.Datapacks` publishes a world's packs.
  defp publish(given) do
    given = Map.new(given, fn {kind, files} -> {kind, {encoded(files), %{}}} end)
    refused = LootData.publish(given)
    elsewhere = {LootData.given(), &LootData.tables/1, &Play.run/2}
    {tables, _} = Map.get(given, :table, {%{}, %{}})
    {refused, Loot.publish(tables, elsewhere)}
  end

  defp encoded(files), do: Map.new(files, fn {id, json} -> {id, JSON.encode!(json)} end)

  setup do
    on_exit(fn -> publish(%{}) end)
  end

  defp pool(entry, rolls \\ 1), do: %{"pools" => [%{"rolls" => rolls, "entries" => [entry]}]}

  defp item(name, modifier),
    do: %{"type" => "item", "name" => name, "modifier" => modifier}

  # Rust runs vanilla's tables and Elixir those of packs it does not know (VMC-053r4a);
  # both must draw alike. Rust itself is held to vanilla by the stage `loot`.
  test "the two evaluators give the same items and leave the random alike" do
    [sword, pick, silk] =
      for {name, enchantment, level} <- [
            {"diamond_sword", "looting", 3},
            {"diamond_pickaxe", "fortune", 3},
            {"diamond_pickaxe", "silk_touch", 1}
          ] do
        levels = %{("minecraft:" <> enchantment) => level}
        %{ItemStack.new(name) | components: %{"minecraft:enchantments" => levels}}
      end

    drawn = fn table, i ->
      seed = {i * 7919 + :erlang.phash2(table), i * 104_729}
      at = {1, 64, 1}
      opts = [luck: rem(i, 3) * 1.0]

      death = %{
        type: String.replace(table, "entities/", ""),
        on_fire: rem(i, 2) == 0,
        killed_by_player: rem(i, 3) > 0,
        attacker: if(rem(i, 3) > 0, do: sword, else: :none),
        attacker_type: "minecraft:player",
        properties: [{"cube_mob/size", "#{rem(i, 3) + 1}"}]
      }

      [
        {Loot.items(table, seed, at, opts), Play.run(table, {:items, seed, at, opts})},
        {Loot.fill(table, i, at), Play.run(table, {:fill, i, at, []})}
      ] ++
        if String.contains?(table, "entities/") do
          at = {1.5, 64.0, 1.5}

          [
            {Loot.entity_drops(table, seed, at, death),
             Play.run(table, {:entity, seed, at, death, []})}
          ]
        else
          []
        end
    end

    broken = fn state ->
      for table when table != nil <- [MiningLoot.table(state)],
          {tool, i} <- Enum.with_index([nil, pick, silk, ItemStack.new("shears")]) do
        break = %{state: state, tool: tool, entity: true, radius: if(rem(i, 2) == 1, do: 4.0)}
        break = Map.merge(break, %{above: 0, below: 0, dynamic: []})
        seed = {state + 1, i + 3}

        {Loot.block_drops(table, seed, {0, 64, 0}, break),
         Play.run(table, {:block, seed, {0, 64, 0}, break, []})}
      end
    end

    tables = for table <- Loot.names(), i <- 1..3, do: {table, fn -> drawn.(table, i) end}
    states = for state <- 0..(Blocks.state_count() - 1)//14, do: {state, fn -> broken.(state) end}

    differ =
      (tables ++ states)
      |> Task.async_stream(
        fn {name, draw} ->
          for {rust, elixir} <- draw.(), plain(rust) != plain(elixir), do: name
        end,
        timeout: 60_000
      )
      |> Enum.flat_map(&elem(&1, 1))

    assert length(tables) > 4_000
    assert differ == []
  end

  defp plain({:ok, stacks}), do: {:ok, plain(stacks)}
  defp plain({:ok, stacks, state}), do: {:ok, plain(stacks), state}
  defp plain(stacks) when is_tuple(stacks), do: stacks |> Tuple.to_list() |> plain()

  defp plain([_ | _] = stacks),
    do: Enum.map(stacks, &(&1 && {&1.count, ItemStack.identity_key(&1)}))

  defp plain(other), do: other

  test "a pack's table drops in play what only Elixir makes, and its modifiers change" do
    named = &%{"type" => "set_name", "name" => &1}

    fallen = %{
      "type" => "entity_properties",
      "entity" => "this",
      "predicate" => %{"entity_type" => "pig"}
    }

    tables = %{
      "minecraft:blocks/stone" => pool(item("apple", "t:name")),
      # Runs in Elixir for what it leads to.
      "minecraft:entities/pig" =>
        Map.put(pool(%{"type" => "loot_table", "value" => "t:bone"}), "random_sequence", "t:pig"),
      "t:bone" => pool(Map.put(item("bone", "t:name"), "condition", fallen))
    }

    name = fn stack ->
      ItemData.component_tag(
        "minecraft:custom_name",
        ItemStack.component(stack, "minecraft:custom_name")
      )
    end

    broken = fn ->
      Loot.block_drops("minecraft:blocks/stone", 5, {0, 64, 0}, %{state: 1, entity: true})
    end

    assert publish(%{table: tables, modifier: %{"t:name" => named.("First")}}) == {[], []}
    assert {:ok, [apple]} = broken.()
    assert name.(apple) == {:string, "First"}

    assert {:ok, [bone]} =
             Loot.entity_drops("minecraft:entities/pig", 5, {0.0, 0.0, 0.0}, %{
               type: "minecraft:pig"
             })

    assert name.(bone) == {:string, "First"}

    # A reload, and then one with a name that is not there any more.
    publish(%{table: tables, modifier: %{"t:name" => named.("Second")}})
    assert {:ok, [apple]} = broken.()
    assert name.(apple) == {:string, "Second"}

    {_, refused} = publish(%{table: tables})

    assert Enum.sort(for {id, _} <- refused, do: id) == [
             "minecraft:blocks/stone",
             "minecraft:entities/pig",
             "t:bone"
           ]

    assert {:ok, [%{item_id: cobblestone}]} = broken.()
    assert cobblestone == ItemStack.new("cobblestone").item_id
  end

  test "a table that never ends is stopped, and one that holds itself is left out" do
    many = pool(item("stone", %{"type" => "set_name", "name" => "x"}), 2_000_000_000)
    own = pool(%{"type" => "loot_table", "value" => "t:own"})
    {refused, _} = publish(%{table: %{"t:many" => many, "t:own" => own}})
    assert [{:table, "t:own", reason}] = refused
    assert reason =~ "holds itself"
    assert {:error, reason} = Play.run("t:many", {:items, 1, {0, 0, 0}, []})
    assert reason =~ "too many steps"
  end

  test "what no slot can hold is refused" do
    components = %{"minecraft:damage" => 1, "minecraft:max_damage" => 5}

    worn =
      pool(
        item("stone", %{
          "type" => "copy_components",
          "source" => "tool",
          "include" => Map.keys(components)
        })
      )

    publish(%{table: %{"t:worn" => worn}})
    break = %{state: 1, tool: ItemStack.new("iron_sword"), entity: true}
    assert {:error, reason} = Loot.block_drops("t:worn", 1, {0, 0, 0}, break)
    assert reason =~ "no slot"
  end
end
