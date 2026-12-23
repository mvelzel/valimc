defmodule Valimc.SpringsConnectionTest do
  @moduledoc """
  What conduits and potent sulfur do to a player (VMC-045d): a conduit's power
  in the water alone, nausea over still water, and a geyser that starts with
  its sound and block event and keeps the player's fall short.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.{Blocks, EffectTypes}
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestPlayer, TestWait}

  @power EffectTypes.id("conduit_power")
  @nausea EffectTypes.id("nausea")

  setup do
    ctx = TestPlayer.scope("Springs", {192_000, 1037}, survival: {0, false})
    TestPlayer.tick_rate(200)
    Map.put(ctx, :cell, {floor(ctx.pose.x), 64, floor(ctx.pose.z)})
  end

  defp join(ctx, {x, y, z}) do
    player = %{
      living: %Valimc.Living{},
      x: x + 0.5,
      y: y * 1.0,
      z: z + 0.5,
      yaw: 0.0,
      pitch: 0.0,
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      input: %Valimc.Player.Input{},
      last_death: nil,
      food: %Valimc.Player.Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{slots: %{}})
    TestPlayer.login(ctx)
  end

  defp set(cell, name), do: :ok = TestBlocks.set(cell, Blocks.default_state(name))

  test "a conduit gives its power to who is in the water", ctx do
    {x, y, z} = ctx.cell
    {cx, cy, cz} = conduit = {x, y + 2, z + 1}

    for dx <- -2..2, dy <- -2..2, dz <- -2..2 do
      far = max(abs(dx), max(abs(dy), abs(dz)))
      cell = {cx + dx, cy + dy, cz + dz}

      cond do
        cell == conduit -> set(cell, "conduit")
        far < 2 -> set(cell, "water")
        dx == 0 or dy == 0 or dz == 0 -> set(cell, "prismarine")
        true -> set(cell, "glass")
      end
    end

    {client, pid} = join(ctx, {x, y + 1, z})
    # 13 seconds of it, ambient.
    [{ticks, 0, true, true, true}] =
      TestWait.until(fn -> TestPlayer.living(pid).effects[@power] end)

    assert ticks in 200..260
    # The water around its feet and head gone, the conduit rests: no more.
    set({x, y + 1, z}, "stone")
    TestPlayer.put_living(pid, &%{&1 | effects: %{}})
    Process.sleep(500)
    refute Map.has_key?(TestPlayer.living(pid).effects, @power)
    Client.close(client)
  end

  test "potent sulfur sickens, and as a geyser breaks a fall", ctx do
    {x, y, z} = ctx.cell

    for dx <- -2..2, dz <- -2..2, dy <- 0..1 do
      edge? = max(abs(dx), abs(dz)) == 2 or dy == 0
      set({x + dx, y + dy, z + dz}, if(edge?, do: "stone", else: "water"))
    end

    sulfur = {x, y, z}
    {client, pid} = join(ctx, {x, y + 1, z})
    set(sulfur, "potent_sulfur")
    # What changes under it gives it its state: here still water.
    set({x, y - 1, z}, "stone")

    assert [{ticks, 0, true, true, true}] =
             TestWait.until(fn -> TestPlayer.living(pid).effects[@nausea] end)

    assert ticks in 40..80

    client = Client.sync(client)
    set({x, y - 1, z}, "lava")
    {event, client} = Client.await(client, :play, "block_event")

    assert event ==
             IO.iodata_to_binary([
               Wire.position(sulfur),
               <<0, 0>>,
               Wire.varint(Blocks.id("potent_sulfur"))
             ])

    Valimc.TestConn.replace(pid, &put_in(&1.player.motion.fall_distance, 9.0))
    TestWait.until(fn -> TestPlayer.state(pid).player.motion.fall_distance <= 1.0 end)
    Client.close(client)
  end
end
