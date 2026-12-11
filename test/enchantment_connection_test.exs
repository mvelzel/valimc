defmodule Valimc.EnchantmentConnectionTest do
  @moduledoc """
  Enchantments a player wears through a connection (VMC-037q): Soul Speed
  boots on soul sand add their speed and wear now and then; Frost Walker
  boots freeze the water about the player.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestClient, as: Client
  import Valimc.TestPlayer, only: [login: 1, state: 1]

  setup do: Valimc.TestPlayer.scope("Soul", {84_000, 982})

  test "Soul Speed boots on soul sand speed the player up until it steps off", ctx do
    boots = %{
      ItemStack.new("iron_boots")
      | components: %{"minecraft:enchantments" => %{"minecraft:soul_speed" => 3}}
    }

    player =
      Map.merge(ctx.pose, %{
        y: 64.0,
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival),
        motion: %Valimc.Player.Motion{on_ground: true},
        last_death: nil
      })

    Valimc.TestPlayer.save(ctx, player, %Inventory{slots: %{8 => boots}})
    below = {floor(ctx.pose.x), 63, floor(ctx.pose.z)}
    :ok = Valimc.TestRegion.set_published(below, Valimc.Data.Blocks.default_state("soul_sand"))
    {client, pid} = login(ctx)
    Valimc.TestPlayer.ticks(pid, 2, true)

    speed = fn ->
      state(pid)
      |> Map.get(:enchant_location, %{modifiers: %{}})
      |> Map.get(:modifiers)
      |> Map.get("minecraft:movement_speed", [])
    end

    # Soul Speed III: 0.0405 + 2 × 0.0105.
    Valimc.TestWait.until(fn ->
      match?([{"minecraft:enchantment.soul_speed/feet", _, 0}], speed.())
    end)

    [{_, amount, 0}] = speed.()
    assert_in_delta amount, 0.0615, 1.0e-6

    # Taken off, the speed goes with them.
    Valimc.TestConn.replace(pid, fn s ->
      %{s | inventory: %{s.inventory | slots: Map.delete(s.inventory.slots, 8)}}
    end)

    Valimc.TestPlayer.ticks(pid, 1, true)
    Valimc.TestWait.until(fn -> speed.() == [] end)
    _ = client
  end

  test "Frost Walker boots freeze the water within their radius", ctx do
    boots = %{
      ItemStack.new("iron_boots")
      | components: %{"minecraft:enchantments" => %{"minecraft:frost_walker" => 2}}
    }

    player =
      Map.merge(ctx.pose, %{
        y: 64.0,
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival),
        motion: %Valimc.Player.Motion{on_ground: true},
        last_death: nil
      })

    Valimc.TestPlayer.save(ctx, player, %Inventory{slots: %{8 => boots}})
    {bx, bz} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    water = Valimc.Data.Blocks.default_state("water")
    pond = for dx <- -5..5, dz <- -5..5, do: {bx + dx, 63, bz + dz}
    # One cell under a block stays water (its predicate wants air above).
    covered = {bx + 1, 63, bz}
    # The player stands on a stone in the pond.
    stand = {bx, 63, bz}
    stone = Valimc.Data.Blocks.default_state("stone")

    for cell <- pond,
        do: :ok = Valimc.TestRegion.set_published(cell, if(cell == stand, do: stone, else: water))

    :ok =
      Valimc.TestRegion.set_published({bx + 1, 64, bz}, Valimc.Data.Blocks.default_state("stone"))

    {_client, pid} = login(ctx)

    # On the ground (as the client says it is), stepping onto its block.
    Valimc.TestConn.replace(pid, fn s ->
      motion = %{s.player.motion | on_ground: true}
      %{s | player: %{s.player | motion: motion}} |> Map.delete(:enchant_location)
    end)

    Valimc.TestPlayer.ticks(pid, 1, true)

    frosted = Valimc.Data.Blocks.id("frosted_ice")
    # Frost Walker II: radius 4 about the player's position.
    inside =
      for {x, _, z} = cell <- pond,
          cell not in [covered, stand],
          dx = x + 0.5 - ctx.pose.x,
          dz = z + 0.5 - ctx.pose.z,
          dx * dx + dz * dz < 16,
          do: cell

    dimension = state(pid).player.dimension
    block = &Valimc.Data.Blocks.block_id(Valimc.Player.Buckets.block_at(dimension, &1))
    Valimc.TestWait.until(fn -> Enum.all?(inside, &(block.(&1) == frosted)) end)
    assert block.(covered) == Valimc.Data.Blocks.id("water")
    assert Enum.count(pond, &(block.(&1) == frosted)) == length(inside)
  end
end
