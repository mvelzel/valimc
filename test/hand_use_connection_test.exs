defmodule Valimc.HandUseConnectionTest do
  @moduledoc """
  What a player's hand does to plain blocks and wears, over a connection
  (VMC-005e). `HandUse`'s outcomes are the `hand_use` stage's.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode, PlayerList}
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestWait}

  defp join(mode, slots) do
    name = "Hand" <> Integer.to_string(System.unique_integer([:positive]))
    {_, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)
    Client.send_packet(client, :play, "player_loaded", <<>>)
    pid = Enum.find(PlayerList.all(), &(&1.name == name)).pid
    client = Client.barrier(client)

    TestConn.replace(pid, fn state ->
      player = %{
        state.player
        | game_mode: GameMode.new(mode),
          abilities: Abilities.for_mode(mode),
          food: %Food{level: 10, saturation: 0.0}
      }

      inventory = %{Inventory.new(mode == :creative) | slots: slots}
      %{state | player: player, inventory: inventory}
    end)

    %{x: x, y: y, z: z} = TestConn.state(pid).player
    %{client: client, pid: pid, at: {floor(x) + 1, floor(y) + 1, floor(z)}}
  end

  defp put(position, block) do
    on_exit(fn -> TestBlocks.set(position, 0) end)
    TestBlocks.set(position, block)
  end

  defp use_on(player, position, face \\ 1) do
    send_use(player, position, face)
    synced(player)
  end

  # What the server says until it acknowledges a use.
  defp messages(client) do
    {id, body, client} = Client.read(client)

    case Valimc.Protocol.Data.name(:play, :clientbound, id) do
      "block_changed_ack" -> []
      "system_chat" -> [body | messages(client)]
      _ -> messages(client)
    end
  end

  defp send_use(player, position, face \\ 1) do
    Client.send_packet(player.client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(position),
      <<face, 0.5::float-32, 0.25::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(1)
    ])
  end

  defp use_item(player, yaw \\ 0.0, pitch \\ 0.0) do
    Client.send_packet(player.client, :play, "use_item", [
      Wire.varint(0),
      Wire.varint(1),
      <<yaw::float-32, pitch::float-32>>
    ])
  end

  defp act(player, action, position) do
    Client.send_packet(player.client, :play, "player_action", [
      Wire.varint(ItemTypes.action_id(action)),
      Wire.position(position),
      <<1>>,
      Wire.varint(1)
    ])

    synced(player)
  end

  defp hold(player, stack),
    do: TestConn.replace(player.pid, &put_in(&1.inventory.slots, slots(stack)))

  defp slots(nil), do: %{}
  defp slots(stack), do: %{36 => stack}
  defp state(player), do: TestConn.state(player.pid)
  defp held(player), do: Inventory.held(state(player).inventory, :main)

  # The player with what its client has read: a copy from before would miss
  # the half of a packet that came with the last read.
  defp synced(player), do: %{player | client: Client.sync(player.client)}

  test "a composter takes what composts and gives its bone meal" do
    player = join(:survival, %{36 => ItemStack.new("pumpkin_pie", 9)})
    at = player.at
    level = fn -> Valimc.Blocks.Composter.level(TestBlocks.get(at)) end

    put(at, Blocks.default_state("composter"))
    player = Enum.reduce(1..7, player, fn _, player -> use_on(player, at) end)
    assert level.() == 7
    assert held(player).count == 2

    # A full one takes nothing, and is soon ready.
    player = use_on(player, at)
    assert held(player).count == 2
    TestWait.until(fn -> level.() == 8 end)
    player = use_on(player, at)
    assert level.() == 0
    assert held(player).count == 2

    # An empty hand does nothing to one that is not ready.
    hold(player, nil)
    use_on(player, at)
    assert level.() == 0

    creative = join(:creative, %{36 => ItemStack.new("wheat_seeds", 3)})
    creative = use_on(creative, at)
    assert level.() == 1
    assert held(creative).count == 3
  end

  test "cake is eaten, pots and cauldrons take and give, and dust turns to a dot" do
    player = join(:survival, %{36 => ItemStack.new("candle", 2)})
    {x, y, z} = at = player.at

    put(at, Blocks.default_state("cake"))
    player = use_on(player, at)
    assert TestBlocks.get(at) == Blocks.default_state("candle_cake")
    assert held(player).count == 1

    # The slice feeds, and the candle drops.
    hold(player, nil)
    player = use_on(player, at)
    assert TestBlocks.get(at) == Blocks.state("cake", %{"bites" => "1"})
    assert %{level: 12, saturation: saturation} = state(player).player.food
    assert_in_delta saturation, 0.1, 1.0e-6

    TestBlocks.set(at, Blocks.default_state("flower_pot"))
    hold(player, ItemStack.new("dandelion"))
    player = use_on(player, at)
    assert TestBlocks.get(at) == Blocks.default_state("potted_dandelion")
    assert held(player) == nil
    player = use_on(player, at)
    assert TestBlocks.get(at) == Blocks.default_state("flower_pot")
    assert held(player) == ItemStack.new("dandelion")

    TestBlocks.set(at, Blocks.default_state("cauldron"))
    hold(player, ItemStack.new("water_bucket"))
    player = use_on(player, at)
    assert TestBlocks.get(at) == Blocks.state("water_cauldron", %{"level" => "3"})
    assert held(player) == ItemStack.new("bucket")
    hold(player, ItemStack.new("glass_bottle", 3))
    player = use_on(player, at)
    assert TestBlocks.get(at) == Blocks.state("water_cauldron", %{"level" => "2"})
    assert held(player).count == 2
    bottle = Valimc.Blocks.HandUse.water_bottle()
    assert bottle in Map.values(state(player).inventory.slots)

    # The water bottle turns dirt to mud, from the side but not from below.
    TestBlocks.set(at, Blocks.default_state("dirt"))
    hold(player, bottle)
    player = use_on(player, at, 0)
    assert TestBlocks.get(at) == Blocks.default_state("dirt")
    player = use_on(player, at, 4)
    assert TestBlocks.get(at) == Blocks.default_state("mud")
    assert held(player) == ItemStack.new("glass_bottle")

    # It leaves what it says it does.
    TestBlocks.set(at, Blocks.default_state("dirt"))
    hold(player, %{bottle | removed: MapSet.new(["minecraft:use_remainder"])})
    player = use_on(player, at, 4)
    assert TestBlocks.get(at) == Blocks.default_state("mud")
    assert held(player) == nil

    ground = {x, y + 1, z}
    dot = %{"north" => "none", "south" => "none", "east" => "none", "west" => "none"}
    cross = Map.new(dot, fn {side, _} -> {side, "side"} end)
    put(ground, Blocks.state("redstone_wire", cross))
    use_on(player, ground)
    assert TestBlocks.get(ground) == Blocks.state("redstone_wire", dot)
  end

  test "a statue strikes another pose, and an axe wakes the golem in it" do
    player = join(:survival, %{})
    at = player.at
    pose = &Blocks.state("copper_golem_statue", %{"copper_golem_pose" => &1, "facing" => "east"})
    put(at, pose.("star"))
    player = use_on(player, at)
    assert TestBlocks.get(at) == pose.("standing")
    player = use_on(player, at)
    assert TestBlocks.get(at) == pose.("sitting")

    hold(player, ItemStack.new("iron_axe"))
    player = use_on(player, at)
    assert TestBlocks.get(at) == 0
    assert held(player).components["minecraft:damage"] == 1
    {x, y, z} = at

    golem =
      Enum.find(
        golems(at),
        &({&1.entity.x, &1.entity.y, &1.entity.z} == {x + 0.5, y * 1.0, z + 0.5})
      )

    assert golem
    gone(at, golem.entity.uuid)
  end

  # Nothing of this test stands in the next one's way.
  defp gone({x, _, z}, uuid) do
    {:ok, owner} = Valimc.TestWorld.owner({Integer.floor_div(x, 128), Integer.floor_div(z, 128)})

    on_exit(fn ->
      Valimc.TestRegion.replace_section(owner, fn section ->
        store = section.entities.store
        {:ok, {epoch, id, revision}} = Valimc.Entity.Store.find(store, uuid)
        {:ok, store} = Valimc.Entity.Store.remove(store, epoch, id, revision)
        put_in(section.entities.store, store)
      end)
    end)
  end

  defp golems({x, _, z}) do
    {:ok, owner} = Valimc.TestWorld.owner({Integer.floor_div(x, 128), Integer.floor_div(z, 128)})
    entries = Valimc.TestRegion.section(owner).entities.store.entries
    for {_, %{body: %{type: "minecraft:copper_golem"}} = entry} <- entries, do: entry
  end

  test "redstone ore lights by a use, a hit and a step, and a dragon egg jumps away" do
    player = join(:survival, %{})
    {x, y, z} = at = player.at
    dark = Blocks.default_state("redstone_ore")
    lit = Blocks.state("redstone_ore", %{"lit" => "true"})

    put(at, dark)
    player = use_on(player, at)
    assert TestBlocks.get(at) == lit
    assert [{:set, ^at, ^dark}] = Valimc.Blocks.behaviour(lit).random_tick(at, lit, nil, nil)

    TestBlocks.set(at, dark)
    player = act(player, "start_destroy_block", at)
    player = act(player, "abort_destroy_block", at)
    assert TestBlocks.get(at) == lit

    # A block placed against the ore still goes on it.
    TestBlocks.set(at, dark)
    put({x, y + 1, z}, 0)
    hold(player, ItemStack.new("stone"))
    player = use_on(player, at)
    TestWait.until(fn -> TestBlocks.get({x, y + 1, z}) == Blocks.default_state("stone") end)
    assert TestBlocks.get(at) == lit

    TestBlocks.set({x, y + 1, z}, 0)
    egg = Blocks.default_state("dragon_egg")
    TestBlocks.set(at, egg)
    hold(player, nil)
    use_on(player, at)
    assert TestBlocks.get(at) == 0

    jumped =
      for dx <- -15..15,
          dy <- -7..7,
          dz <- -15..15,
          Valimc.World.Chunk.valid_y?(y + dy),
          do: {x + dx, y + dy, z + dz}

    section = &Valimc.Data.Grid.section(:overworld, Valimc.Data.Grid.chunk_key(&1, &2))

    assert [landed] =
             jumped
             |> Enum.group_by(fn {cx, _, cz} -> section.(cx, cz) end)
             |> Enum.flat_map(fn {key, cells} ->
               {:ok, owner} = Valimc.World.existing_owner(key)

               cells
               |> Enum.chunk_every(64)
               |> Enum.flat_map(fn cells ->
                 {:ok, %{blocks: blocks}} = Valimc.World.Region.observe_blocks(owner, cells)
                 for {cell, ^egg} <- blocks, do: cell
               end)
             end)

    TestBlocks.set(landed, 0)
  end

  test "armour goes on by a use, with its sound; binding holds and a stack gives one" do
    helmet = ItemStack.new("iron_helmet")
    player = join(:survival, %{36 => helmet})
    use_item(player)
    {_payload, client} = Client.await(player.client, :play, "sound")
    player = %{player | client: client}
    assert state(player).inventory.slots == %{5 => helmet}

    # The worn piece comes back to the hand.
    golden = ItemStack.new("golden_helmet")
    TestConn.replace(player.pid, &put_in(&1.inventory.slots[36], golden))
    use_item(player)
    player = synced(player)
    assert state(player).inventory.slots == %{5 => golden, 36 => helmet}

    binding = %{"levels" => %{"minecraft:binding_curse" => 1}}
    assert {:ok, cursed} = enchanted(golden, binding["levels"])
    TestConn.replace(player.pid, &put_in(&1.inventory.slots, %{5 => cursed, 36 => helmet}))
    use_item(player)
    player = synced(player)
    assert state(player).inventory.slots == %{5 => cursed, 36 => helmet}

    # A stack of heads gives one; what was worn goes to the inventory.
    skulls = ItemStack.new("zombie_head", 3)
    carpet = ItemStack.new("white_carpet")
    TestConn.replace(player.pid, &put_in(&1.inventory.slots, %{36 => skulls, 37 => carpet}))
    use_item(player)
    player = synced(player)
    slots = state(player).inventory.slots
    # Heads are not swapped by a use (`swappable` is false).
    assert slots == %{36 => skulls, 37 => carpet}
  end

  defp enchanted(stack, levels) do
    Valimc.Protocol.ItemData.stack(
      {:compound,
       %{
         "id" => {:string, ItemTypes.item(stack.item_id)["name"]},
         "components" =>
           {:compound,
            %{
              "minecraft:enchantments" =>
                {:compound, Map.new(levels, fn {name, level} -> {name, {:int, level}} end)}
            }}
       }}
    )
  end

  test "a bottle fills at the water looked at, and a spyglass is held to the eye" do
    player = join(:survival, %{36 => ItemStack.new("glass_bottle")})
    %{x: x, y: y, z: z} = state(player).player
    feet = {floor(x), floor(y), floor(z)}
    put(feet, Blocks.default_state("water"))
    use_item(player, 0.0, 90.0)
    player = synced(player)
    assert held(player) == Valimc.Blocks.HandUse.water_bottle()

    spyglass = ItemStack.new("spyglass")
    hold(player, spyglass)
    use_item(player)
    player = synced(player)
    assert %{kind: :spyglass} = state(player).active_use
    player = act(player, "release_use_item", {0, 0, 0})
    assert state(player).active_use == nil
    assert held(player) == spyglass

    use_item(player)
    player = synced(player)
    assert %{kind: :spyglass} = state(player).active_use
    player = act(player, "cancel_use_item", {0, 0, 0})
    assert state(player).active_use == nil
  end

  test "what would build above the world's top says how high that is" do
    stone = ItemStack.new("stone")
    player = join(:survival, %{36 => stone})
    {x, _, z} = player.at
    TestConn.replace(player.pid, &put_in(&1.player.y, 318.0))
    top = {x, 319, z}
    put(top, Blocks.default_state("stone"))

    told = fn stack ->
      hold(player, stack)
      send_use(player, top)
      messages(player.client)
    end

    limit = Valimc.Admin.Protection.limit_message(:above, 319) |> elem(1) |> IO.iodata_to_binary()
    assert told.(stone) == [limit]
    assert told.(ItemStack.new("flint_and_steel")) == [limit]
    assert told.(ItemStack.new("stick")) == []
    assert TestBlocks.get(top) == Blocks.default_state("stone")
  end

  test "a compass follows the lodestone it was used on until that is gone" do
    player = join(:survival, %{36 => ItemStack.new("compass", 2)})
    at = player.at
    put(at, Blocks.default_state("lodestone"))
    player = use_on(player, at)
    slots = state(player).inventory.slots
    assert slots[36] == ItemStack.new("compass")

    set = %{
      "target" => %{"dimension" => "minecraft:overworld", "pos" => at},
      "tracked" => true
    }

    slot = Enum.find(9..45, &(slots[&1] && slots[&1].components["minecraft:lodestone_tracker"]))
    assert slots[slot].components["minecraft:lodestone_tracker"] == set

    # The last one becomes it.
    player = use_on(player, at)
    assert held(player).components["minecraft:lodestone_tracker"] == set
    TestBlocks.set(at, 0)

    TestWait.until(fn ->
      slots = state(player).inventory.slots

      Enum.all?([36, slot], fn slot ->
        slots[slot].components["minecraft:lodestone_tracker"] == %{set | "target" => nil}
      end)
    end)

    # A new lodestone does not call it back.
    TestBlocks.set(at, Blocks.default_state("lodestone"))
    player = synced(player)
    assert held(player).components["minecraft:lodestone_tracker"]["target"] == nil
  end

  test "a head goes on a note block's top, and nothing into a body" do
    player = join(:survival, %{36 => ItemStack.new("skeleton_skull", 2)})
    {x, y, z} = at = player.at
    tuned = fn -> Map.new(Blocks.properties(TestBlocks.get(at)))["note"] end
    put(at, Blocks.default_state("note_block"))
    put({x, y + 1, z}, 0)
    player = use_on(player, at)
    assert tuned.() == "0"
    assert Blocks.name(Blocks.block_id(TestBlocks.get({x, y + 1, z}))) == "skeleton_skull"
    TestBlocks.set({x, y + 1, z}, 0)

    # From the side it only tunes.
    player = use_on(player, at, 5)
    assert tuned.() == "1"
    assert held(player).count == 1

    # A pig where the block would go keeps it out.
    TestBlocks.set(at, Blocks.default_state("stone"))
    {:ok, pig} = Valimc.Entity.Body.new("minecraft:pig")
    pig = put_in(pig.mob.no_ai, true)
    uuid = :crypto.strong_rand_bytes(16)
    record = Valimc.Entity.Store.body_record(pig, uuid, {x + 0.5, y + 1.0, z + 0.5})
    key = Valimc.Data.Grid.section(:overworld, Valimc.Data.Grid.chunk_key(x, z))
    {:ok, owner} = Valimc.World.existing_owner(key)
    :ok = Valimc.World.Region.drop_items(owner, [record])
    gone(at, uuid)
    hold(player, ItemStack.new("stone", 5))
    player = use_on(player, at)
    assert TestBlocks.get({x, y + 1, z}) == 0
    assert held(player).count == 5
    # A torch has no shape to be in the way of.
    hold(player, ItemStack.new("torch", 5))
    player = use_on(player, at)
    assert TestBlocks.get({x, y + 1, z}) == Blocks.default_state("torch")
    assert held(player).count == 4
  end

  test "shears stop a vine's tip from growing" do
    player = join(:survival, %{36 => ItemStack.new("shears")})
    {x, y, z} = at = player.at
    put({x, y + 1, z}, Blocks.default_state("stone"))
    put(at, Blocks.state("cave_vines", %{"age" => "3", "berries" => "false"}))
    player = use_on(player, at)
    grown = Blocks.state("cave_vines", %{"age" => "25", "berries" => "false"})
    assert TestBlocks.get(at) == grown
    assert held(player).components["minecraft:damage"] == 1
    # Nothing is left to cut.
    player = use_on(player, at)
    assert TestBlocks.get(at) == grown
    assert held(player).components["minecraft:damage"] == 1
  end

  test "a goat horn sounds for the others, and cools down" do
    horn = ItemStack.new("goat_horn")

    sing =
      put_in(horn.components["minecraft:instrument"], "minecraft:sing_goat_horn")

    player = join(:survival, %{36 => horn, 37 => sing})
    other = join(:survival, %{})

    use_item(player)
    player = synced(player)
    assert %{kind: :horn, remaining: left} = state(player).active_use
    assert left in 100..140

    # The blower's own client plays its horn; the others hear it over 256 blocks.
    {sound, _} = Client.await(other.client, :play, "sound_entity")
    assert <<0, 32, "minecraft:item.goat_horn.sound.0", 0, _source, rest::binary>> = sound
    {_blower, <<volume::float-32, _::binary>>} = Wire.take_varint(rest)

    assert volume == 16.0

    # Every horn cools down while it sounds, whatever it plays.
    assert Valimc.Player.Cooldowns.active?(state(player), sing)
    player = act(player, "release_use_item", {0, 0, 0})
    assert held(player) == horn
    use_item(player)
    player = synced(player)
    assert state(player).active_use == nil
  end
end
