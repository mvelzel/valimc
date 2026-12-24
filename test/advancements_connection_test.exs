defmodule Valimc.AdvancementsConnectionTest do
  @moduledoc """
  A connected player's advancements (VMC-052c): what its client is told, what
  play awards, what a rejoin keeps and `/advancement`.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, EntityTag, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Advancements.{Facts, Progress}
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait}
  alias Valimc.World.{Clock, Lightning, Region}

  @root "minecraft:story/root"

  setup tags do
    ctx = TestPlayer.scope("Advance", {152_000, 1210})

    if tags[:simulated],
      do: Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)

    # The player's section is there before its login.
    beside = {floor(ctx.pose.x) + 5, 64, floor(ctx.pose.z)}
    :ok = TestBlocks.set(beside, Blocks.default_state("stone"))
    ctx
  end

  defp survival(ctx),
    do:
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

  # `{reset, added, removed, %{id => obtained criteria}, toasts}`.
  defp update(client) do
    {<<reset, body::binary>>, client} = Client.await(client, :play, "update_advancements", 3000)
    {count, body} = Wire.take_varint(body)

    {added, body} =
      times(count, body, fn body ->
        {id, _} = Wire.take_string(body)

        {id,
         binary_part(
           body,
           byte_size(Facts.fetch!(id).entry),
           byte_size(body) - byte_size(Facts.fetch!(id).entry)
         )}
      end)

    {count, body} = Wire.take_varint(body)
    {removed, body} = times(count, body, &Wire.take_string/1)
    {count, body} = Wire.take_varint(body)

    {told, <<toasts>>} =
      times(count, body, fn body ->
        {id, body} = Wire.take_string(body)
        {count, body} = Wire.take_varint(body)

        {criteria, body} =
          times(count, body, fn body ->
            case Wire.take_string(body) do
              {name, <<1, _at::64, body::binary>>} -> {[name], body}
              {_, <<0, body::binary>>} -> {[], body}
            end
          end)

        {{id, Enum.concat(criteria)}, body}
      end)

    {{reset, Enum.sort(added), removed, Map.new(told), toasts}, client}
  end

  defp times(0, body, _take), do: {[], body}
  defp times(n, body, take), do: Enum.map_reduce(1..n, body, fn _, body -> take.(body) end)

  defp use_on(client, position, sequence) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(position),
      Wire.varint(1),
      <<0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(sequence)
    ])

    {_, client} = Client.await(client, :play, "block_changed_ack")
    client
  end

  defp select(client, pid, slot) do
    Client.send_packet(client, :play, "set_carried_item", <<slot::16>>)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.selected == slot end)
  end

  defp obtained(pid, id), do: pid |> TestPlayer.state() |> obtained_of(id)
  defp obtained_of(state, id), do: state.advancements |> Progress.criteria(id) |> Map.keys()

  # Ticks until the criterion is there: a used block is read as it is published.
  defp await_done(pid, id) do
    TestWait.until(fn ->
      TestPlayer.tick(pid)
      Progress.done?(TestPlayer.state(pid).advancements, id)
    end)
  end

  test "a taken item awards, is announced, teaches its recipes and outlives a rejoin", ctx do
    TestPlayer.save(ctx, survival(ctx), Inventory.new())
    {client, pid} = TestPlayer.login(ctx)
    TestPlayer.tick(pid)
    state = TestPlayer.state(pid)
    # The crafting table's recipe is anyone's at once.
    assert "minecraft:crafting_table" in state.recipes
    {{1, added, [], _, 1}, client} = update(client)
    assert added == ["minecraft:recipes/decorations/crafting_table", "minecraft:recipes/root"]

    TestConn.replace(pid, fn s ->
      put_in(s.inventory.slots[9], ItemStack.new("crafting_table"))
    end)

    TestPlayer.tick(pid)
    assert obtained(pid, @root) == ["crafting_table"]
    {{0, added, [], told, 1}, client} = update(client)
    assert added == ["minecraft:story/mine_stone", @root, "minecraft:story/upgrade_tools"]
    assert told[@root] == ["crafting_table"]
    assert told["minecraft:story/mine_stone"] == []

    # A tick without news says nothing, and compares the same slots.
    before = TestPlayer.state(pid)
    TestPlayer.tick(pid)
    assert TestPlayer.state(pid).advancements === before.advancements
    assert TestPlayer.state(pid).advancements_view.changed == MapSet.new()

    # The root is not announced, as its data says; the next one is.
    TestConn.replace(pid, fn s ->
      put_in(s.inventory.slots[10], ItemStack.new("cobblestone"))
    end)

    TestPlayer.tick(pid)
    {body, client} = Client.await(client, :play, "system_chat")
    assert body =~ "chat.type.advancement.task"
    assert body =~ "advancements.story.mine_stone.title"

    # The screen opened on a tab: the server says which stays selected.
    Client.send_packet(client, :play, "seen_advancements", [Wire.varint(0), Wire.string(@root)])
    {<<1, tab::binary>>, client} = Client.await(client, :play, "select_advancements_tab")
    assert Wire.take_string(tab) == {@root, ""}

    saved = TestPlayer.state(pid).advancements
    Client.close(client)
    TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    {client, pid} = TestPlayer.login(ctx)
    assert TestPlayer.state(pid).advancements == saved
    TestPlayer.tick(pid)
    {{1, added, [], told, 1}, client} = update(client)
    assert @root in added and "minecraft:recipes/root" in added
    assert told[@root] == ["crafting_table"]
    assert "minecraft:crafting_table" in TestPlayer.state(pid).recipes
    Client.close(client)
  end

  test "used and placed blocks award as they were and as they became", ctx do
    slots = %{
      36 => ItemStack.new("honeycomb", 4),
      37 => ItemStack.new("wheat_seeds", 4),
      38 => ItemStack.new("glowstone", 4),
      39 => ItemStack.new("diamond_axe")
    }

    TestPlayer.save(ctx, survival(ctx), %Inventory{slots: slots})
    {bx, bz} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    copper = {bx + 2, 64, bz}
    farmland = {bx, 64, bz + 2}
    anchor = {bx - 2, 64, bz}
    :ok = TestBlocks.set(copper, Blocks.default_state("copper_block"))
    :ok = TestBlocks.set(farmland, Blocks.default_state("farmland"))
    :ok = TestBlocks.set(anchor, Blocks.state("respawn_anchor", %{"charges" => "3"}))
    {client, pid} = TestPlayer.login(ctx)

    client = use_on(client, copper, 1)
    await_done(pid, "minecraft:husbandry/wax_on")
    select(client, pid, 3)
    client = use_on(client, copper, 2)
    await_done(pid, "minecraft:husbandry/wax_off")

    select(client, pid, 1)
    client = use_on(client, farmland, 3)
    await_done(pid, "minecraft:husbandry/plant_seed")
    assert obtained(pid, "minecraft:husbandry/plant_seed") == ["wheat"]

    select(client, pid, 2)
    client = use_on(client, anchor, 4)
    await_done(pid, "minecraft:nether/charge_respawn_anchor")
    Client.close(client)
  end

  # VMC-043j2.
  test "honey taken over smoke and a nest moved with its bees award", ctx do
    silk = %{"minecraft:enchantments" => %{"minecraft:silk_touch" => 1}}

    slots = %{
      36 => ItemStack.new("glass_bottle", 2),
      37 => %{ItemStack.new("diamond_axe") | components: silk}
    }

    TestPlayer.save(ctx, survival(ctx), %Inventory{slots: slots})
    {x, z} = {floor(ctx.pose.x) + 2, floor(ctx.pose.z)}
    hive = {x, 64, z}
    :ok = TestBlocks.set({x, 63, z}, Blocks.state("campfire", %{"lit" => "true"}))
    full = %{"honey_level" => "5", "facing" => "north"}
    :ok = TestBlocks.set(hive, Blocks.state("bee_nest", full))

    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    bee =
      {:compound,
       %{
         "entity_data" => {:compound, %{"id" => {:string, "minecraft:bee"}}},
         "ticks_in_hive" => {:int, 0},
         "min_ticks_in_hive" => {:int, 100_000}
       }}

    Valimc.TestRegion.replace_section(owner, fn section ->
      {:ok, entities} =
        Valimc.World.BlockEntities.write(
          section.block_entities,
          hive,
          Valimc.Blocks.BlockEntityTypes.type_named("minecraft:beehive"),
          {:compound, %{"bees" => Valimc.Data.NBT.list([bee, bee, bee])}}
        )

      %{section | block_entities: entities}
    end)

    {client, pid} = TestPlayer.login(ctx)
    client = use_on(client, hive, 1)
    await_done(pid, "minecraft:husbandry/safely_harvest_honey")
    stacks = Map.values(TestPlayer.state(pid).inventory.slots)
    assert ItemStack.new("honey_bottle") in stacks and ItemStack.new("glass_bottle") in stacks
    assert TestBlocks.get(hive) == Blocks.state("bee_nest", %{full | "honey_level" => "0"})

    select(client, pid, 1)

    for {action, sequence} <- [{"start_destroy_block", 2}, {"stop_destroy_block", 3}] do
      Client.send_packet(client, :play, "player_action", [
        Wire.varint(Valimc.Protocol.ItemTypes.action_id(action)),
        Wire.position(hive),
        <<1>>,
        Wire.varint(sequence)
      ])

      if sequence == 2, do: for(_ <- 1..12, do: TestPlayer.tick(pid))
    end

    await_done(pid, "minecraft:husbandry/silk_touch_nest")
    nest = Valimc.Protocol.ItemTypes.id("bee_nest")
    store = Valimc.TestRegion.section(owner).entities.store
    stacks = for {_, %{kind: :item, stack: %{item_id: ^nest} = stack}} <- store.entries, do: stack
    held = for %{item_id: ^nest} = s <- Map.values(TestPlayer.state(pid).inventory.slots), do: s
    assert [%{components: %{"minecraft:bees" => _}}] = stacks ++ held
    Client.close(client)
  end

  # VMC-043j3: at a honey wall's side, falling.
  test "sliding down honey awards, and landing on it shows", ctx do
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    honey = Blocks.default_state("honey_block")
    for y <- 98..104, do: :ok = TestBlocks.set({x + 1, y, z}, honey)
    pose = %{survival(ctx) | x: x + 0.7625, y: 101.0, z: z + 0.5}
    TestPlayer.save(ctx, pose, Inventory.new())
    {client, pid} = TestPlayer.login(ctx)
    await_done(pid, "minecraft:adventure/honey_block_slide")
    player = TestPlayer.state(pid).player
    assert_in_delta elem(player.motion.velocity, 1), -0.13 * 0.98, 1.0e-6
    assert player.motion.fall_distance == 0.0

    TestConn.replace(pid, fn s ->
      %{s | player: %{s.player | motion: %{s.player.motion | fall_distance: 2.0}}}
    end)

    :ok = TestBlocks.set({x, 99, z}, honey)
    at = <<x + 0.7625::float-64, 99.9375::float-64, z + 0.5::float-64, 1>>
    Client.send_packet(client, :play, "move_player_pos", at)
    id = player.entity_id

    find = fn find, client ->
      case Client.await(client, :play, "entity_event") do
        {<<^id::signed-32, 54>>, client} -> client
        {_, client} -> find.(find, client)
      end
    end

    Client.close(find.(find, client))
  end

  test "eating, crafting and an unknown gesture", ctx do
    log = ItemStack.new("oak_log", 2)
    TestPlayer.save(ctx, survival(ctx), %Inventory{slots: %{36 => log}})
    {client, pid} = TestPlayer.login(ctx)

    # The log into the grid, then the planks out of the result.
    TestConn.replace(pid, fn s ->
      %{s | inventory: %{s.inventory | slots: %{1 => log}}}
    end)

    TestPlayer.tick(pid)
    refute "minecraft:oak_planks" in TestPlayer.state(pid).recipes
    inventory = TestPlayer.state(pid).inventory
    {:ok, state} = {:ok, TestPlayer.state(pid)}
    {:ok, result} = {:ok, Inventory.crafting_result(inventory)}
    assert result == ItemStack.new("oak_planks", 4)

    TestConn.replace(pid, fn s ->
      left = %{s.inventory | slots: %{1 => %{log | count: 1}}, carried: result}
      s = %{s | inventory: left}
      click = %{slot: 0, action: :pickup}
      Valimc.Player.RecipeBook.crafted(s, click, state.inventory, left)
    end)

    assert "minecraft:oak_planks" in TestPlayer.state(pid).recipes

    # What the player ate, as the stack it was.
    Valimc.TestConn.replace(pid, fn s ->
      Valimc.Player.Advancements.trigger(ctx.uuid, :consume_item, %{item: ItemStack.new("apple")})
      s
    end)

    TestPlayer.tick(pid)
    assert Progress.done?(TestPlayer.state(pid).advancements, "minecraft:husbandry/root")
    assert obtained(pid, "minecraft:husbandry/balanced_diet") == ["apple"]
    Client.close(client)
  end

  defp put_mob(owner, type, uuid, position, data) do
    {:ok, body} = Body.new(type)
    {patch, left} = EntityTag.read(type, Map.put(data, "NoAI", {:byte, 1}))
    true = left == %{}
    record = Store.body_record(EntityTag.apply(body, patch), uuid, position)
    :ok = Region.drop_items(owner, [record])
  end

  defp mob_id(owner, uuid) do
    TestWait.until(fn ->
      Enum.find_value(Valimc.TestRegion.section(owner).entities.store.entries, fn {id, entry} ->
        entry.entity.uuid == uuid && id
      end)
    end)
  end

  defp use_mob(client, id),
    do: Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])

  @tag :simulated
  test "wolves tamed and their armour, and lightning seen and called", ctx do
    {level, _} = Clock.difficulty()
    :ok = Clock.configure({:difficulty, 1, true})
    on_exit(fn -> Clock.configure({:difficulty, level.level, true}) end)

    slots = %{
      36 => ItemStack.new("bone", 64),
      37 => ItemStack.new("armadillo_scute", 8),
      38 => ItemStack.new("shears")
    }

    %{x: x, z: z} = ctx.pose
    TestPlayer.save(ctx, survival(ctx), %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    ashen = %{"variant" => {:string, "minecraft:ashen"}}
    put_mob(owner, "minecraft:wolf", <<1::128>>, {x + 2.0, 64.0, z}, ashen)
    wolf = mob_id(owner, <<1::128>>)

    TestWait.until(fn ->
      use_mob(client, wolf)
      Process.sleep(30)
      TestPlayer.tick(pid)
      Progress.done?(TestPlayer.state(pid).advancements, "minecraft:husbandry/tame_an_animal")
    end)

    assert obtained(pid, "minecraft:husbandry/whole_pack") == ["minecraft:ashen"]

    # One of its own that sits in scratched armour: a scute mends it whole.
    put_mob(owner, "minecraft:wolf", <<2::128>>, {x + 2.0, 64.0, z + 1.0}, %{
      "Owner" => {:int_array, ctx.uuid},
      "Sitting" => {:byte, 1},
      "equipment" =>
        {:compound,
         %{
           "body" =>
             {:compound,
              %{
                "id" => {:string, "minecraft:wolf_armor"},
                "count" => {:int, 1},
                "components" => {:compound, %{"minecraft:damage" => {:int, 8}}}
              }}
         }}
    })

    armoured = mob_id(owner, <<2::128>>)
    select(client, pid, 1)
    use_mob(client, armoured)
    await_done(pid, "minecraft:husbandry/repair_wolf_armor")
    select(client, pid, 2)
    use_mob(client, armoured)
    await_done(pid, "minecraft:husbandry/remove_wolf_armor")

    # A bolt on a rod sets no fire; the villager near it is not struck.
    {bx, bz} = {floor(x), floor(z)}
    :ok = TestBlocks.set({bx - 8, 64, bz}, Blocks.default_state("lightning_rod"))
    villager = {bx - 2.5, 64.0, bz + 0.5}
    put_mob(owner, "minecraft:villager", <<3::128>>, villager, %{})
    mob_id(owner, <<3::128>>)
    :ok = Region.drop_items(owner, [Lightning.record({bx - 7.5, 65.0, bz + 0.5})])
    await_done(pid, "minecraft:adventure/lightning_rod_with_villager_no_fire")

    refute Progress.done?(
             TestPlayer.state(pid).advancements,
             "minecraft:adventure/very_very_frightening"
           )

    # One its trident called strikes the villager.
    :ok = Region.drop_items(owner, [Lightning.record(villager, false, ctx.uuid)])
    await_done(pid, "minecraft:adventure/very_very_frightening")
    Client.close(client)
  end

  test "a ghast seen through a spyglass counts, not one behind a wall (VMC-005e)", ctx do
    player = %{survival(ctx) | yaw: 0.0, pitch: 0.0}
    inventory = %{Inventory.new() | slots: %{36 => ItemStack.new("spyglass")}}
    TestPlayer.save(ctx, player, inventory)
    {client, pid} = TestPlayer.login(ctx)
    TestPlayer.tick(pid)
    %{x: x, y: y, z: z} = TestPlayer.state(pid).player
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    # South of the player, its body across the look.
    put_mob(owner, "minecraft:ghast", <<1::128>>, {x, y, z + 6.0}, %{"NoAI" => {:byte, 1}})
    mob_id(owner, <<1::128>>)
    eye = {floor(x), floor(y + 1.62), floor(z) + 2}
    :ok = TestBlocks.set(eye, Blocks.default_state("stone"))

    Client.send_packet(client, :play, "use_item", [
      Wire.varint(0),
      Wire.varint(1),
      <<0.0::float-32, 0.0::float-32>>
    ])

    Client.sync(client)
    seen = "minecraft:adventure/spyglass_at_ghast"
    TestPlayer.ticks(pid, 12)
    assert %{kind: :spyglass} = TestPlayer.state(pid).active_use
    refute Progress.done?(TestPlayer.state(pid).advancements, seen)

    :ok = TestBlocks.set(eye, 0)
    await_done(pid, seen)
    Client.close(client)
  end

  test "/advancement on oneself, and the selector that asks for them", ctx do
    TestPlayer.save(ctx, survival(ctx), Inventory.new())
    {client, pid} = TestPlayer.login(ctx)
    TestPlayer.tick(pid)
    {_, client} = update(client)
    alone = "@a[name=#{ctx.name},advancements={story/root=true}]"

    command = fn client, line ->
      Client.send_packet(client, :play, "chat_command", Wire.string(line))
    end

    client = command.(client, "advancement grant #{alone} only story/iron_tools")
    {body, client} = Client.await(client, :play, "system_chat")
    assert body =~ "argument.entity.notfound.player"

    client = command.(client, "advancement grant @s until minecraft:story/smelt_iron")
    TestWait.until(fn -> obtained(pid, "minecraft:story/smelt_iron") == ["iron"] end)
    TestPlayer.tick(pid)
    {{0, added, [], _, 1}, client} = update(client)
    assert "minecraft:story/iron_tools" in added

    client = command.(client, "advancement grant #{alone} only story/iron_tools")
    TestWait.until(fn -> obtained(pid, "minecraft:story/iron_tools") == ["iron_pickaxe"] end)
    client = command.(client, "advancement revoke @s everything")
    TestWait.until(fn -> TestPlayer.state(pid).advancements == %{} end)
    TestPlayer.tick(pid)
    {{0, _, removed, _, 1}, client} = update(client)
    assert @root in removed
    Client.close(client)
  end
end
