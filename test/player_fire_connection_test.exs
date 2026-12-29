defmodule Valimc.PlayerFireConnectionTest do
  use ExUnit.Case, async: false
  alias Valimc.Living.{Freezing, Health}
  @moduletag :tcp
  alias Valimc.Menus.Inventory
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Protocol.{Data, ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  import Valimc.TestPlayer, only: [living: 1, state: 1]

  setup do: Valimc.TestPlayer.scope("Fire", {170_000, 983})

  defp tick(pid, settle \\ true),
    do: Valimc.TestPlayer.tick(pid, if(settle, do: :simulation, else: false))

  defp login(ctx, expected_effect \\ nil),
    do: Valimc.TestPlayer.login(ctx, before_load: &effect_on_join(&1, &2, expected_effect))

  defp effect_on_join(client, _pid, nil), do: client

  defp effect_on_join(client, pid, expected) do
    {{entity, id, ticks, level, flags}, client} = effect_packet(client)
    assert entity == state(pid).player.entity_id
    assert {id, ticks, level, flags} == expected
    client
  end

  defp wait(fun, _budget \\ nil), do: Valimc.TestWait.until(fun)

  # Lava and water fill both of the player's cells. Fire stands only at the
  # feet, as vanilla keeps it on a sturdy floor: fire above fire cannot survive
  # (`FireBlock.canSurvive`) and the block updates remove it.
  defp material(ctx, name) do
    id = Data.block(name)
    above = if name == "fire", do: 0, else: id

    for {y, block} <- [{64, id}, {65, above}],
        do:
          :ok = Valimc.TestRegion.set_published({floor(ctx.pose.x), y, floor(ctx.pose.z)}, block)
  end

  defp seed(ctx, opts) do
    mode = Keyword.get(opts, :mode, :survival)

    player =
      Map.merge(ctx.pose, %{
        living: %Valimc.Living{
          freezing: %Freezing{frozen_ticks: Keyword.get(opts, :frozen, 140)},
          health: %Health{value: Keyword.get(opts, :health, 20.0)},
          air_supply: 300,
          fire_ticks: Keyword.get(opts, :fire, 0),
          effects: Keyword.get(opts, :effects, %{})
        },
        game_mode: Valimc.Player.GameMode.new(mode),
        abilities: Valimc.Player.Abilities.for_mode(mode),
        motion: %Valimc.Player.Motion{},
        last_death: nil,
        food: %Valimc.Player.Food{level: 5, saturation: 0.0}
      })

    Valimc.TestPlayer.save(ctx, player, Keyword.get(opts, :inventory, %Inventory{}))
    material(ctx, Keyword.get(opts, :material, "lava"))
  end

  defp effect_packet(client) do
    {body, client} = Client.await(client, :play, "update_mob_effect")
    {entity, rest} = Wire.take_varint(body)
    {id, rest} = Wire.take_varint(rest)
    {level, rest} = Wire.take_varint(rest)
    {ticks, <<flags>>} = Wire.take_varint(rest)
    ticks = if ticks >= 2_147_483_648, do: ticks - 4_294_967_296, else: ticks
    {{entity, id, ticks, level, flags}, client}
  end

  test "fresh lava ignites, clears freezing, wears once per accepted cooldown and uses native damage packets",
       ctx do
    helmet = ItemStack.new("iron_helmet")
    seed(ctx, inventory: %Inventory{slots: %{5 => helmet}})
    {client, pid} = login(ctx)
    tick(pid)
    s = state(pid)
    assert s.player.living.fire_ticks == 300 and s.player.living.freezing.frozen_ticks == 0
    assert s.inventory.slots[5].components["minecraft:damage"] == 1
    assert s.player.living.health.value == 16.06399917602539
    assert s.player.food.exhaustion == 0.10000000149011612
    assert s.player.living.health.cooldown == 20 and not s.fire_damage_due
    {body, client} = Client.await(client, :play, "damage_event")
    {entity, rest} = Wire.take_varint(body)
    {source, <<0, 0, 0>>} = Wire.take_varint(rest)

    assert entity == s.player.entity_id and
             source == Data.registry_id("minecraft:damage_type", "minecraft:lava")

    for _ <- 1..9, do: tick(pid)
    assert state(pid).inventory.slots[5].components["minecraft:damage"] == 1
    tick(pid)
    assert state(pid).inventory.slots[5].components["minecraft:damage"] == 2
    assert living(pid).health.value < s.player.living.health.value
    Client.close(client)
  end

  test "fatal lava seals one death and respawn clears burning and pending damage", ctx do
    seed(ctx, health: 3.0, inventory: %Inventory{slots: %{36 => ItemStack.new("diamond", 2)}})
    {client, pid} = login(ctx)
    tick(pid, false)
    wait(fn -> state(pid).life_stage == :dead end)
    assert living(pid).fire_ticks == 0
    Valimc.TestPlayer.checkpointed(pid)
    {:ok, saved} = PlayerState.decode(File.read!(ctx.path), ctx.uuid)
    assert saved.health.value == 0.0 and saved.fire_ticks == 0
    assert saved.inventory.slots == %{}
    Client.send_packet(client, :play, "client_command", <<0>>)
    {_, _client} = Client.await(client, :play, "respawn")
    assert living(pid).fire_ticks == 0 and not state(pid).fire_damage_due
    assert living(pid).health.value == 20.0
  end

  test "unloaded lava cannot ignite or damage, and expired burning clears the visible flag",
       ctx do
    seed(ctx, fire: 1, material: "air")
    {_client, pid} = login(ctx)
    tick(pid)

    assert living(pid).fire_ticks == -20 and
             living(pid).health.value == 20.0

    assert Bitwise.band(Valimc.Player.Packets.shared_flags(state(pid).player), 1) == 0
    material(ctx, "lava")

    Valimc.TestConn.replace(pid, fn s ->
      %{s | player: %{s.player | input: %Valimc.Player.Input{load_ticks: 60}}}
    end)

    tick(pid, false)

    assert living(pid).fire_ticks == -20 and
             living(pid).health.value == 20.0
  end

  test "movement packets cannot advance ignition or damage without an admitted owner tick", ctx do
    seed(ctx, fire: -20, material: "fire")
    {client, pid} = login(ctx)

    for i <- 1..8 do
      target = ctx.pose.x + i * 0.01

      Client.send_packet(
        client,
        :play,
        "move_player_pos",
        <<target::float-64, ctx.pose.y::float-64, ctx.pose.z::float-64, 1>>
      )

      Client.send_packet(client, :play, "client_tick_end", <<>>)

      wait(fn -> state(pid).player.x == target end)

      assert living(pid).fire_ticks == -20 and
               living(pid).health.value == 20.0
    end

    tick(pid)

    assert living(pid).fire_ticks == -19 and
             living(pid).health.value == 19.0
  end

  defp rain do
    alias Valimc.World.Clock
    :ok = Clock.configure({:advance_weather, false})
    :ok = Clock.configure({:weather, :rain, 600})
    # Full intensity at once rather than the 0.01-per-tick ramp.
    rain_level(1.0)
    wait(fn -> Clock.weather().wet end)

    on_exit(fn ->
      :ok = Clock.configure({:weather, :clear, 0})
      rain_level(0.0)
      wait(fn -> not Clock.weather().wet end)
      :ok = Clock.configure({:advance_weather, true})
    end)
  end

  defp rain_level(level),
    do:
      :sys.replace_state(Valimc.World.Clock, fn s -> put_in(s.data.weather.rain_level, level) end)

  test "rain extinguishes after natural ignition when a transparent roof is removed", ctx do
    rain()
    seed(ctx, fire: -1, material: "fire")
    roof = {floor(ctx.pose.x), 66, floor(ctx.pose.z)}
    :ok = Valimc.TestRegion.set_published(roof, Data.block("glass"))
    {client, pid} = login(ctx)
    tick(pid)
    assert living(pid).fire_ticks == 160
    assert living(pid).health.value == 19.0
    :ok = Valimc.TestBlocks.remove(roof)
    assert living(pid).fire_ticks == 160
    tick(pid)
    assert living(pid).fire_ticks == -20
    assert state(pid).fire_contacts_active
    # The fire thawed them with a hiss, so soon after which the rain's is
    # not heard (`extinguishSoundCooldown`).
    client = until_sound(client, "minecraft:entity.generic.extinguish_fire")
    assert state(pid).fire_quiet == 19
    Client.close(client)
  end

  test "a wither rose withers who stands in it", ctx do
    seed(ctx, fire: -20, material: "air", frozen: 100)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    :ok = Valimc.TestRegion.set_published({x, 63, z}, Data.block("dirt"))
    :ok = Valimc.TestRegion.set_published({x, 64, z}, Data.block("wither_rose"))
    {client, pid} = login(ctx)
    tick(pid)
    wither = Valimc.Data.EffectTypes.id("wither")
    assert {{_, ^wither, 40, 0, _}, _} = effect_packet(client)
    tick(pid)
    assert living(pid).health.value == 19.0
    assert [{ticks, 0, false, true, true}] = living(pid).effects[wither]
    assert ticks in 39..40
  end

  test "powder snow slows who is frozen, hurts them, and snowflakes rise as they walk", ctx do
    seed(ctx, fire: -20, material: "air", frozen: 130)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}

    for dx <- 0..3,
        y <- [63, 64],
        do: :ok = Valimc.TestRegion.set_published({x + dx, y, z}, Data.block("powder_snow"))

    {client, pid} = login(ctx)
    for _ <- 1..60, do: tick(pid)
    assert living(pid).freezing.frozen_ticks == 140
    assert living(pid).health.value < 20.0
    client = frost(client, true)

    for _ <- 1..20 do
      p = state(pid).player
      move = <<p.x + 0.05::float-64, p.y::float-64, p.z::float-64, 1>>
      Client.send_packet(client, :play, "move_player_pos", move)
      Client.send_packet(client, :play, "client_tick_end", <<>>)
      wait(fn -> state(pid).player.x > p.x end)
      tick(pid)
    end

    {flake, client} = Client.await(client, :play, "level_particles")
    {_, flakes} = Valimc.Protocol.CombatPackets.snowflake({0.0, 0.0, 0.0}, {0.0, 0.0})
    {snowflake, _} = flakes |> IO.iodata_to_binary() |> Wire.take_varint()
    assert {^snowflake, <<0, 0, _x::64, 65.0::float-64, _::binary>>} = Wire.take_varint(flake)

    for dx <- 0..3, y <- [63, 64], do: :ok = Valimc.TestRegion.set_published({x + dx, y, z}, 0)

    for _ <- 1..70, do: tick(pid)
    assert living(pid).freezing.frozen_ticks == 0
    frost(client, false)
  end

  defp until_sound(client, name) do
    {body, client} = Client.await(client, :play, "sound")
    if :binary.match(body, name) != :nomatch, do: client, else: until_sound(client, name)
  end

  # The next movement speed the client hears of that has, or lacks, the frost.
  defp frost(client, cold) do
    {body, client} = Client.await(client, :play, "update_attributes")

    if :binary.match(body, "powder_snow") != :nomatch == cold,
      do: client,
      else: frost(client, cold)
  end

  defp published(cell), do: Valimc.World.View.block(Valimc.World.View.new(), cell)

  # VMC-005f.
  test "cauldrons burn a player with lava and put it out with water for a level", ctx do
    cell = {x, 64, z} = {floor(ctx.pose.x), 64, floor(ctx.pose.z)}
    ctx = %{ctx | pose: %{ctx.pose | x: x + 0.5, y: 64.25, z: z + 0.5}}
    seed(ctx, material: "air")

    [full, lower] =
      for n <- ["2", "1"], do: Valimc.Data.Blocks.state("water_cauldron", %{"level" => n})

    :ok = Valimc.TestRegion.set_published(cell, Data.block("lava_cauldron"))
    {_client, pid} = login(ctx)
    tick(pid)
    assert %{fire_ticks: 300, health: %{value: 16.0}} = living(pid)
    assert state(pid).fire_contacts_active

    :ok = Valimc.TestRegion.set_published(cell, full)
    tick(pid)
    assert living(pid).fire_ticks == -20
    wait(fn -> published(cell) == lower end)
    tick(pid)
    assert published(cell) == lower
  end
end
