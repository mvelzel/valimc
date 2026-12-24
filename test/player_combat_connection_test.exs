defmodule Valimc.PlayerCombatConnectionTest do
  @moduledoc """
  Players fighting players over two connections (VMC-037r): the hit runs in
  the other's session and its answer finishes the attack, with shields,
  sweeps, spears, Thorns, teams and the `pvp` rule.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Living.{Damage, Weapons}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Attack, GameMode, PlayerList}
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestConn
  alias Valimc.World.{GameRules, Scoreboard}

  # A survival player `dx` blocks east of the spawn, loaded, facing `yaw`.
  defp join(dx, yaw, slots) do
    name = "Pv" <> Integer.to_string(System.unique_integer([:positive]))
    {_, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)
    Client.send_packet(client, :play, "player_loaded", <<>>)
    pid = Enum.find(PlayerList.all(), &(&1.name == name)).pid
    %{x: x, z: z} = TestConn.state(pid).player
    pose = %{x: floor(x) + 0.5 + dx, y: 64.0, z: floor(z) + 0.5, yaw: yaw, pitch: 0.0}
    client = Client.teleport(client, pid, pose)

    TestConn.replace(pid, fn state ->
      inventory = %{Inventory.new(false) | slots: slots}

      player = %{
        state.player
        | game_mode: GameMode.new(:survival),
          abilities: Abilities.for_mode(:survival)
      }

      # The spawn's protection and the first swing's charge are over.
      %{state | player: player, inventory: inventory}
      |> put_in([:player, Access.key(:motion), Access.key(:on_ground)], true)
    end)

    Valimc.TestWait.until(fn -> Valimc.Player.Input.loaded?(TestConn.state(pid).player.input) end)
    %{name: name, client: client, pid: pid, id: TestConn.state(pid).player.entity_id}
  end

  # Each sees the other in its published rows.
  defp pair(attacker_slots, defender_slots) do
    attacker = join(0, -90.0, attacker_slots)
    defender = join(2, 90.0, defender_slots)
    see(attacker, defender)
    {attacker, defender}
  end

  # The published row says where the other stands now, and the client tracks it.
  defp see(attacker, defender) do
    Valimc.TestWait.until(fn ->
      %{x: x, y: y, z: z} = TestConn.state(defender.pid).player

      TestConn.call(attacker.pid, fn state ->
        case Attack.target(state, defender.id) do
          {:ok, %{kind: :player, at: at}, _} -> {:reply, at == {x, y, z}, state}
          _ -> {:reply, false, state}
        end
      end) and
        is_map_key(:sys.get_state(attacker.pid).entity_replication.tracked, defender.id)
    end)
  end

  defp charge(player),
    do: TestConn.replace(player.pid, &put_in(&1.attack.ticker, 100))

  defp attack(attacker, defender) do
    # The held item is counted before its charge.
    Valimc.TestWait.until(fn ->
      state = TestConn.state(attacker.pid)
      state.attack.mainhand == Inventory.held(state.inventory, :main)
    end)

    charge(attacker)
    Client.send_packet(attacker.client, :play, "attack", Wire.varint(defender.id))
  end

  defp health(player), do: TestConn.state(player.pid).player.living.health.value

  defp enchanted(item, enchantment, level) do
    stack = ItemStack.new(item)
    levels = %{("minecraft:" <> enchantment) => level}
    %{stack | components: Map.put(stack.components, "minecraft:enchantments", levels)}
  end

  # The player with what its client has read: a copy from before would miss
  # the half of a packet that came with the last read.
  defp synced(player), do: %{player | client: Client.barrier(player.client)}

  test "a sword's hit hurts, pushes and wears, and shows on both sides" do
    {attacker, defender} = pair(%{36 => ItemStack.new("diamond_sword")}, %{})
    attack(attacker, defender)
    Valimc.TestWait.until(fn -> health(defender) < 20.0 end)
    # Difficulty does not scale a player's hit.
    assert health(defender) == 13.0
    {vx, _, _} = TestConn.state(defender.pid).player.motion.known_movement
    assert is_float(vx)

    {payload, client} = Client.await(defender.client, :play, "damage_event")
    assert {id, _} = Wire.take_varint(payload)
    assert id == defender.id
    {_, _} = Client.await(attacker.client, :play, "damage_event")

    # The camera tilts from the attacker's side: relative to where it faces.
    {tilt, _} = Client.await(client, :play, "hurt_animation")
    assert {^id, <<yaw::float-32>>} = Wire.take_varint(tilt)
    [from, to] = for p <- [attacker, defender], do: TestConn.state(p.pid).player
    side = :math.atan2(from.z - to.z, from.x - to.x) * 180 / :math.pi() - to.yaw
    assert_in_delta yaw, side, 1.0

    Valimc.TestWait.until(fn ->
      TestConn.state(attacker.pid).inventory.slots[36].components["minecraft:damage"] == 1
    end)

    assert Process.alive?(attacker.pid)
  end

  test "a spinning trident hits a player it meets, and the spin is over" do
    attacker = join(0, -90.0, %{})
    defender = join(0, 90.0, %{})
    see(attacker, defender)

    TestConn.replace(attacker.pid, fn state ->
      Map.put(state, :spin_attack, %{ticks: 20, damage: 8.0, item: ItemStack.new("trident")})
    end)

    Valimc.TestWait.until(fn -> health(defender) < 20.0 end)
    assert health(defender) == 12.0
    assert TestConn.state(attacker.pid).spin_attack.ticks == 0
  end

  # VMC-097i, `CombatTracker`: the stage `combat_log` has the rules.
  test "a player knocked off a height was doomed to fall, one who flees is named with its fear" do
    {attacker, defender} = pair(%{36 => ItemStack.new("diamond_sword")}, %{})

    dies = fn source, fall ->
      TestConn.call(defender.pid, fn state ->
        {:ok, selected} = Valimc.Living.Health.hurt_window(state.player.living.health, 30.0, true)

        {result, state} =
          Valimc.Player.Vitals.apply_damage(state, selected, source, nil, fall: fall)

        {:reply, result, state}
      end)
    end

    attack(attacker, defender)
    Valimc.TestWait.until(fn -> health(defender) < 20.0 end)
    assert dies.(:fall, 12.0) == :dead
    {body, _} = Client.await(defender.client, :play, "player_combat_kill")
    assert body =~ "death.fell.assist" and body =~ attacker.name

    {attacker, defender} = pair(%{36 => ItemStack.new("diamond_sword")}, %{})

    dies = fn source ->
      TestConn.call(defender.pid, fn state ->
        {:ok, selected} = Valimc.Living.Health.hurt_window(state.player.living.health, 30.0, true)
        {result, state} = Valimc.Player.Vitals.apply_damage(state, selected, source)
        {:reply, result, state}
      end)
    end

    attack(attacker, defender)
    Valimc.TestWait.until(fn -> health(defender) < 20.0 end)
    assert dies.(:cactus) == :dead
    {body, _} = Client.await(defender.client, :play, "player_combat_kill")
    assert body =~ "death.attack.cactus.player" and body =~ attacker.name
  end

  test "a falling anvil wears the helmet, which takes a quarter" do
    {_, defender} = pair(%{}, %{5 => ItemStack.new("diamond_helmet")})
    before = health(defender)
    %{x: x, z: z} = TestConn.state(defender.pid).player
    box = {x - 0.49, 65.0, z - 0.49, x + 0.49, 65.98, z + 0.49}
    send(defender.pid, {:falling_block, box, 8.0, :falling_anvil})
    Valimc.TestWait.until(fn -> health(defender) < before end)
    # 8 less a quarter, then the 2.4% a diamond helmet's armour still stops.
    assert_in_delta before - health(defender), 6 * 0.976, 0.001
    helmet = TestConn.state(defender.pid).inventory.slots[5]
    # Two points for the helmet's part, one for its armour.
    assert helmet.components["minecraft:damage"] == 3
  end

  test "attacking oneself ends the session, a spectator or creative player is not hurt" do
    {attacker, defender} = pair(%{36 => ItemStack.new("diamond_sword")}, %{})

    TestConn.replace(defender.pid, fn state ->
      player = %{
        state.player
        | game_mode: GameMode.new(:creative),
          abilities: Abilities.for_mode(:creative)
      }

      %{state | player: player}
    end)

    attack(attacker, defender)
    attacker = synced(attacker)
    assert health(defender) == 20.0

    ref = Process.monitor(attacker.pid)
    Client.send_packet(attacker.client, :play, "attack", Wire.varint(attacker.id))
    assert_receive {:DOWN, ^ref, :process, _, :normal}
  end

  test "armor takes its share and Thorns hurts the attacker" do
    # Thorns above level 6 always strikes back.
    chest = enchanted("diamond_chestplate", "thorns", 7)
    {attacker, defender} = pair(%{36 => ItemStack.new("diamond_sword")}, %{6 => chest})
    attack(attacker, defender)
    Valimc.TestWait.until(fn -> health(defender) < 20.0 end)
    {:ok, dealt} = Damage.armor_absorb(7.0, 8.0, 2.0)
    assert_in_delta health(defender), 20.0 - dealt, 1.0e-4
    Valimc.TestWait.until(fn -> health(attacker) < 20.0 end)
  end

  test "a raised shield blocks; an axe puts it on cooldown" do
    shield = ItemStack.new("shield")
    {attacker, defender} = pair(%{36 => ItemStack.new("diamond_sword")}, %{45 => shield})

    raise_shield = fn ->
      Client.send_packet(defender.client, :play, "use_item", [
        Wire.varint(1),
        Wire.varint(1),
        <<90.0::float-32, 0.0::float-32>>
      ])
    end

    raise_shield.()

    Valimc.TestWait.until(fn ->
      use = TestConn.state(defender.pid).active_use
      use != nil and Valimc.Player.Use.elapsed(use) >= 6
    end)

    attack(attacker, defender)
    # The refused hit still answers: the weak "no damage" sound, no wear.
    attacker = synced(attacker)
    defender = synced(defender)
    assert health(defender) == 20.0

    assert TestConn.state(attacker.pid).inventory.slots[36].components["minecraft:damage"] in [
             nil,
             0
           ]

    TestConn.replace(attacker.pid, fn state ->
      put_in(state.inventory.slots[36], ItemStack.new("diamond_axe"))
    end)

    attack(attacker, defender)

    Valimc.TestWait.until(fn -> TestConn.state(defender.pid).active_use == nil end)
    assert health(defender) == 20.0
    assert %{"minecraft:shield" => left} = TestConn.state(defender.pid).cooldowns
    assert left in 60..100

    {payload, _} = Client.await(defender.client, :play, "cooldown", 2000)
    assert payload == IO.iodata_to_binary([Wire.string("minecraft:shield"), Wire.varint(100)])

    raise_shield.()
    defender = synced(defender)
    assert TestConn.state(defender.pid).active_use == nil
  end

  test "pvp off and a team without friendly fire keep players unhurt" do
    {attacker, defender} = pair(%{36 => ItemStack.new("diamond_sword")}, %{})
    :ok = GameRules.set(:pvp, false)
    on_exit(fn -> GameRules.set(:pvp, true) end)
    attack(attacker, defender)
    attacker = synced(attacker)
    defender = synced(defender)
    assert health(defender) == 20.0
    :ok = GameRules.set(:pvp, true)

    team = "t#{System.unique_integer([:positive])}"
    {:ok, _} = Scoreboard.run(:add_team, [team, Valimc.Text.literal(team)])
    on_exit(fn -> Scoreboard.run(:remove_team, [team]) end)
    Scoreboard.run(:join_team, [team, [attacker.name, defender.name]])
    Scoreboard.run(:modify_team, [team, :friendly_fire, false])
    attack(attacker, defender)
    attacker = synced(attacker)
    defender = synced(defender)
    assert health(defender) == 20.0

    Scoreboard.run(:modify_team, [team, :friendly_fire, true])
    attack(attacker, defender)
    Valimc.TestWait.until(fn -> health(defender) < 20.0 end)
  end

  test "a sweep hits a second player, a spear's jab the one it points at" do
    {attacker, defender} = pair(%{36 => ItemStack.new("diamond_sword")}, %{})
    bystander = join(2, 90.0, %{})

    TestConn.replace(bystander.pid, fn state ->
      put_in(state.player.z, state.player.z + 0.8)
    end)

    see(attacker, bystander)
    attack(attacker, defender)
    Valimc.TestWait.until(fn -> health(bystander) < 20.0 end)
    assert health(bystander) == 19.0

    TestConn.replace(attacker.pid, fn state ->
      put_in(state.inventory.slots[36], ItemStack.new("diamond_spear"))
    end)

    for player <- [defender, bystander],
        do:
          TestConn.replace(player.pid, fn state ->
            state = put_in(state.player.living.health.value, 20.0)
            put_in(state.player.living.health.cooldown, 0)
          end)

    assert Weapons.piercing(ItemStack.new("diamond_spear")) != nil

    Valimc.TestWait.until(fn ->
      state = TestConn.state(attacker.pid)
      state.attack.mainhand == Inventory.held(state.inventory, :main)
    end)

    charge(attacker)

    Client.send_packet(attacker.client, :play, "player_action", [
      Wire.varint(ItemTypes.action_id("stab")),
      Wire.position({0, 0, 0}),
      <<0>>,
      Wire.varint(0)
    ])

    Valimc.TestWait.until(fn -> health(defender) < 20.0 end)
  end
end
