defmodule Valimc.Protocol.ItemDataTest do
  use ExUnit.Case, async: true
  alias Valimc.Living.DamageSource
  alias Valimc.Text.Codec
  alias Valimc.Protocol.{ItemStack, Packets, ServerText}
  alias Valimc.Data.NBT

  test "composed hover exceeds input budgets without widening client text admission" do
    stack = %{
      ItemStack.new("potion")
      | components: %{
          "minecraft:custom_name" => {:string, String.duplicate("N", 30_000)},
          "minecraft:custom_data" =>
            {:compound, %{"payload" => {:string, String.duplicate("D", 25_000)}}}
        }
    }

    assert IO.iodata_length(ItemStack.encode(stack)) < 65_536

    assert %ServerText{tag: tag} =
             message = DamageSource.death_message("Player", {:self_magic, stack})

    assert IO.iodata_length(ServerText.encode(message)) > 65_536
    assert {_, _} = Packets.death(1, message)
    refute Codec.valid?(tag)
    assert catch_throw(NBT.encode(tag)) == {:nbt_error, :nbt_byte_limit}

    oversized = %ServerText{
      tag: {:compound, %{"data" => {:byte_array, :binary.copy(<<0>>, 2_097_152)}}}
    }

    assert catch_throw(ServerText.encode(oversized)) == {:nbt_error, :nbt_byte_limit}
    deep = Enum.reduce(1..65, {:compound, %{}}, fn _, child -> {:compound, %{"x" => child}} end)

    assert catch_throw(ServerText.encode(%ServerText{tag: deep})) ==
             {:nbt_error, :nbt_depth_limit}

    nodes = {:list, {:byte, List.duplicate(0, 65_536)}}

    assert catch_throw(ServerText.encode(%ServerText{tag: nodes})) ==
             {:nbt_error, :nbt_node_limit}
  end

  test "deep admitted custom data fits the added server wrappers; input depth stays bounded" do
    data = Enum.reduce(1..32, {:compound, %{}}, fn _, child -> {:compound, %{"x" => child}} end)

    stack = %{
      ItemStack.new("potion")
      | components: %{
          "minecraft:custom_name" => {:string, "Deep"},
          "minecraft:custom_data" => data
        }
    }

    assert {:ok, ^stack} =
             stack |> ItemStack.encode() |> IO.iodata_to_binary() |> ItemStack.decode()

    message = DamageSource.death_message("Player", {:self_magic, stack})
    assert IO.iodata_length(ServerText.encode(message)) > 0

    assert {:error, :nbt_depth_limit} =
             message |> ServerText.encode() |> IO.iodata_to_binary() |> NBT.decode()
  end
end
