defmodule Valimc.PickConnectionTest do
  @moduledoc "The pick button on blocks over a connection (VMC-005d)."
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, GameMode, PlayerList}
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestConn

  defp join(mode, slots) do
    name = "Pick" <> Integer.to_string(System.unique_integer([:positive]))
    {_, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)
    Client.send_packet(client, :play, "player_loaded", <<>>)
    pid = Enum.find(PlayerList.all(), &(&1.name == name)).pid
    Client.barrier(client)
    creative = mode == :creative

    TestConn.replace(pid, fn state ->
      player = %{
        state.player
        | game_mode: GameMode.new(mode),
          abilities: Abilities.for_mode(mode)
      }

      inventory = %{Inventory.new(creative) | slots: slots}
      %{state | player: player, inventory: inventory}
    end)

    %{x: x, y: y, z: z} = TestConn.state(pid).player
    %{client: client, pid: pid, at: {floor(x), floor(y) + 2, floor(z)}}
  end

  defp pick(player, position, data),
    do:
      Client.send_packet(player.client, :play, "pick_item_from_block", [
        Wire.position(position),
        <<if(data, do: 1, else: 0)>>
      ])

  defp inventory(player), do: TestConn.state(player.pid).inventory
  defp held(player), do: Inventory.held(inventory(player), :main)

  # The player with what its client has read: a copy from before would miss
  # the half of a packet that came with the last read.
  defp synced(player), do: %{player | client: Client.barrier(player.client)}

  test "a survival player's pick finds the item; a creative player's makes it, with data on asking" do
    survival = join(:survival, %{36 => ItemStack.new("dirt"), 20 => ItemStack.new("ladder", 7)})
    {x, y, z} = survival.at
    wall = {x, y, z}
    chest = {x + 1, y, z}

    named = %{
      ItemStack.new("chest")
      | components: %{"minecraft:custom_name" => {:string, "Mine"}}
    }

    states = Valimc.Data.Blocks

    on_exit(fn ->
      for at <- [wall, chest], do: Valimc.TestBlocks.set(at, 0)
    end)

    Valimc.TestBlocks.set(chest, states.default_state("chest"))
    Valimc.TestBlocks.set(wall, states.default_state("ladder"))

    # The ladder in the inventory comes to the next free hotbar slot.
    pick(survival, wall, true)
    {payload, _} = Client.await(survival.client, :play, "set_held_slot")
    assert payload == Wire.varint(1)
    assert held(survival) == ItemStack.new("ladder", 7)
    assert inventory(survival).slots[20] == nil

    # What the player does not have changes nothing; out of reach neither.
    pick(survival, chest, false)
    survival = synced(survival)
    assert held(survival) == ItemStack.new("ladder", 7)

    creative = join(:creative, %{})
    section = Valimc.Data.Grid.section(:overworld, Valimc.Data.Grid.chunk_key(x + 1, z))
    {:ok, owner} = Valimc.World.existing_owner(section)
    compound = Valimc.Blocks.BlockData.compound(named, states.default_state("chest"), chest, true)
    {:compound, fields} = compound
    type = Valimc.Blocks.BlockEntityTypes.type_named("minecraft:chest")

    nbt =
      IO.iodata_to_binary(Valimc.Data.NBT.write({:compound, Map.delete(fields, "components")}))

    {:ok, :applied} = Valimc.World.Region.put_block_entities(owner, %{chest => {type, nbt}})

    pick(creative, chest, false)
    Valimc.TestWait.until(fn -> held(creative) == ItemStack.new("chest") end)
    pick(creative, chest, true)
    Valimc.TestWait.until(fn -> held(creative) == named end)
    # A placed banner keeps its patterns, turned as the item says.
    {^x, ground_y, ^z} = ground = {x, y - 3, z}
    ground = put_elem(ground, 2, z + 2)
    on = put_elem(ground, 1, ground_y + 1)
    on_exit(fn -> Valimc.TestBlocks.set(on, 0) end)
    Valimc.TestBlocks.set(ground, states.default_state("stone"))
    Valimc.TestBlocks.set(on, 0)

    patterns = [%{"pattern" => "minecraft:creeper", "color" => "black"}]

    {:ok, banner} =
      Valimc.Protocol.ItemData.stack(
        {:compound,
         %{
           "id" => {:string, "minecraft:white_banner"},
           "components" =>
             {:compound,
              %{
                "minecraft:banner_patterns" =>
                  Valimc.Data.NBT.list(
                    for p <- patterns,
                        do: {:compound, Map.new(p, fn {k, v} -> {k, {:string, v}} end)}
                  )
              }}
         }}
      )

    turned = put_in(banner.components["minecraft:block_state"], %{"rotation" => "7"})

    TestConn.replace(creative.pid, fn state ->
      put_in(state.inventory.slots[36 + state.inventory.selected], turned)
    end)

    Client.send_packet(creative.client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(ground),
      <<1, 0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(1)
    ])

    Valimc.TestWait.until(fn ->
      Valimc.TestBlocks.get(on) == states.state("white_banner", %{"rotation" => "7"})
    end)

    pick(creative, on, false)
    Valimc.TestWait.until(fn -> held(creative) == banner end)
    # Air gives nothing.
    pick(creative, {x, y + 1, z}, false)
    creative = synced(creative)
    assert held(creative) == banner
    assert Process.alive?(creative.pid)
  end
end
