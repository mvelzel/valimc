defmodule Valimc.AttributeConnectionTest do
  @moduledoc "`/attribute` on a player and `/spectate` over sockets (VMC-053q6)."
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Living.Attributes
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.TestConn

  defp join(prefix) do
    name = prefix <> Integer.to_string(System.unique_integer([:positive]))
    {_, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)
    pid = Enum.find(Valimc.Player.PlayerList.all(), &(&1.name == name)).pid
    {client, pid, name}
  end

  defp command(client, input, keys) do
    client = Client.send_packet(client, :play, "chat_command", Wire.string(input))
    {body, client} = answer(client)
    for key <- List.wrap(keys), do: assert(body =~ key, "#{input}: #{inspect(body)}")
    client
  end

  # An advancement the command earns is announced too, before or after, and
  # who joins and what other operators do.
  defp answer(client) do
    {body, client} = Client.await(client, :play, "system_chat")

    if body =~ "chat.type.advancement" or body =~ "multiplayer.player" or
         body =~ "chat.type.admin",
       do: answer(client),
       else: {body, client}
  end

  defp player(pid), do: TestConn.state(pid).player

  # What the client was last told of attribute `name`, once it is `expected`.
  defp told(client, pid, name, expected, tries \\ 100) do
    client = Client.sync(client)

    case client.attributes[{player(pid).entity_id, Attributes.fetch(name)["id"]}] do
      ^expected ->
        client

      _ when tries > 0 ->
        Process.sleep(10)
        told(client, pid, name, expected, tries - 1)

      other ->
        flunk("#{name}: #{inspect(other)}")
    end
  end

  test "a player's own base values and modifiers act, are told and kept over death" do
    {client, pid, _} = join("Attr")
    client = command(client, "gamemode survival", "commands.gamemode.success.self")

    client =
      command(client, "attribute @s max_health base set 30", "attribute.base_value.set.success")

    assert player(pid).living.health.maximum == 30.0
    client = told(client, pid, "max_health", {30.0, []})

    client =
      command(
        client,
        "attribute @s minecraft:movement_speed modifier add my:fast 1 add_multiplied_total",
        "attribute.modifier.add.success"
      )

    client =
      told(client, pid, "movement_speed", {0.10000000149011612, [{"my:fast", 1.0, 2}]})

    client =
      command(
        client,
        "attribute @s movement_speed modifier add my:fast 1 add_value",
        "attribute.failed.modifier_already_present"
      )

    client = command(client, "attribute @s max_health get", "attribute.value.get.success")
    client = command(client, "attribute @s gravity base set 0", "base_value.set.success")
    client = told(client, pid, "gravity", {0.0, []})
    assert Valimc.Player.Kinetics.attributes(player(pid)).gravity == 0.0
    client = command(client, "attribute @s follow_range get", "attribute.failed.no_attribute")
    client = command(client, "kill", "death.attack.genericKill")
    client = Client.send_packet(client, :play, "client_command", Wire.varint(0))
    Valimc.TestWait.until(fn -> TestConn.state(pid).life_stage == :alive end)

    # A new life keeps the base values, not the modifiers.
    assert %{health: %{value: 30.0, maximum: 30.0}, attributes: own} = player(pid).living

    assert own == %{
             "minecraft:max_health" => %{base: 30.0, modifiers: []},
             "minecraft:gravity" => %{base: 0.0, modifiers: []}
           }

    client = told(client, pid, "gravity", {0.0, []})
    client = told(client, pid, "max_health", {30.0, []})
    told(client, pid, "movement_speed", {0.10000000149011612, []})
  end

  test "every attribute a player has can be changed, is told where vanilla tells it, and acts" do
    {client, pid, _} = join("Attr")
    client = command(client, "gamemode survival", "commands.gamemode.success.self")

    client =
      for name <- Valimc.Living.Weapons.player_attributes(), reduce: client do
        client ->
          "minecraft:" <> short = name
          fact = Attributes.fetch(short)
          set = fact["min"] + (fact["max"] - fact["min"]) / 1000
          # Commands read no exponent.
          text = :erlang.float_to_binary(set, [:compact, decimals: 20])
          answer = "base_value.set.success"
          client = command(client, "attribute @s #{short} base set #{text}", answer)
          assert %{^name => %{base: ^set}} = player(pid).living.attributes

          client =
            if fact["syncable"] and short not in ["armor", "waypoint_receive_range"],
              do: told(client, pid, short, {set, []}),
              else: client

          command(client, "attribute @s #{short} base reset", "base_value.reset.success")
      end

    # Armour of its own, a longer arm, a stronger one.
    client = command(client, "attribute @s armor base set 7.5", "base_value.set.success")
    assert Valimc.Player.OwnAttributes.worn(TestConn.state(pid)).armor == 7
    client = told(client, pid, "armor", {7.0, []})

    client =
      command(
        client,
        "attribute @s block_interaction_range base set 20",
        "base_value.set.success"
      )

    client = told(client, pid, "block_interaction_range", {20.0, []})
    assert Valimc.Living.Interaction.block_range(player(pid)) == 20.0

    client =
      command(client, "attribute @s max_absorption base set 6", "base_value.set.success")

    client = command(client, "effect give @s absorption 60 0", "effect.give.success")
    assert player(pid).living.absorption == 4.0

    _client =
      command(client, "attribute @s max_absorption base set -1", "base_value.set.success")

    assert player(pid).living.absorption == 3.0
  end

  test "what items, effects and the game mode add is read, and taken away until they give it anew" do
    {client, pid, _} = join("Attr")

    client =
      command(
        client,
        "attribute @s entity_interaction_range modifier value get creative_mode_entity_range",
        "attribute.modifier.value.get.success"
      )

    client =
      command(
        client,
        "attribute @s entity_interaction_range base set 5",
        "attribute.base_value.set.success"
      )

    assert Valimc.Living.Interaction.entity_range(player(pid)) == 7.0

    range = {5.0, [{"minecraft:creative_mode_entity_range", 2.0, 0}]}
    client = told(client, pid, "entity_interaction_range", range)

    client = command(client, "give @s diamond_sword", "commands.give.success.single")

    client =
      command(
        client,
        "attribute @s attack_damage modifier remove base_attack_damage",
        "attribute.modifier.remove.success"
      )

    sword = Valimc.Protocol.ItemStack.new("diamond_sword")
    assert Valimc.Player.Attack.attack_damage(sword, player(pid).living) == 1.0

    client =
      command(
        client,
        "attribute @s attack_damage modifier remove my:none",
        "attribute.failed.no_modifier"
      )

    client = command(client, "attribute @s attack_damage base set 11", "base_value.set.success")
    assert Valimc.Player.Attack.attack_damage(sword, player(pid).living) == 11.0

    # Another sword in the hand gives it again; what the mode gives comes back by itself.
    client = command(client, "clear", "commands.clear.success")
    client = command(client, "give @s diamond_sword", "commands.give.success.single")
    assert Valimc.Player.Attack.attack_damage(sword, player(pid).living) == 17.0
    remove = "attribute @s entity_interaction_range modifier remove creative_mode_entity_range"
    client = command(client, remove, "attribute.modifier.remove.success")
    assert Valimc.Living.Interaction.entity_range(player(pid)) == 7.0

    client = command(client, "effect give @s speed 60 0", "effect.give.success")
    remove = "attribute @s movement_speed modifier remove effect.speed"
    client = command(client, remove, "attribute.modifier.remove.success")
    client = told(client, pid, "movement_speed", {0.10000000149011612, []})
    client = command(client, "effect give @s speed 60 1", "effect.give.success")
    fast = {"minecraft:effect.speed", 0.4000000059604645, 2}
    told(client, pid, "movement_speed", {0.10000000149011612, [fast]})
  end

  test "what an item adds to any attribute acts while it is worn" do
    {client, pid, _} = join("Attr")
    client = command(client, "gamemode survival", "commands.gamemode.success.self")

    added =
      for {name, amount} <- [
            jump_strength: 0.3,
            gravity: -0.05,
            step_height: 1.0,
            max_health: 10.0,
            scale: 1.0,
            block_interaction_range: 3.0,
            knockback_resistance: 0.5,
            armor: 4.0,
            luck: 2.0
          ] do
        ~s({type:"#{name}",id:"my:#{name}",amount:#{amount},operation:"add_value",slot:"feet"})
      end

    boots = "leather_boots[attribute_modifiers=[#{Enum.join(added, ",")}]]"

    client =
      command(client, "item replace entity @s armor.feet with #{boots}", "commands.item.entity")

    client = told(client, pid, "step_height", {0.6, [{"my:step_height", 1.0, 0}]})
    state = TestConn.state(pid)
    living = state.player.living
    travel = Valimc.Player.Kinetics.attributes(state.player)
    assert_in_delta travel.jump_strength, 0.72, 1.0e-6
    assert_in_delta travel.gravity, 0.03, 1.0e-6
    assert_in_delta travel.step_height, 1.6, 1.0e-6
    assert living.health.maximum == 30.0
    assert Valimc.Living.PlayerBody.scale(state.player) == 2.0
    assert Valimc.Living.Interaction.block_range(state.player) == 7.5
    assert Valimc.Player.Hurt.knockback_resistance(state) == 0.5
    assert Attributes.luck(%{}, Valimc.Living.attributes(living)) == 2.0
    # Its own modifiers are in the place of the item's.
    assert Valimc.Player.OwnAttributes.worn(state).armor == 4

    client = command(client, "clear", "commands.clear.success")
    told(client, pid, "step_height", {0.6, []})
    assert player(pid).living.worn == %{}
    assert Valimc.Player.OwnAttributes.worn(TestConn.state(pid)).armor == 0
  end

  # The client looks through the entity `id`.
  defp sees(client, id, tries \\ 200) do
    client = Client.sync(client)

    cond do
      client[:camera] == id ->
        client

      tries > 0 ->
        Process.sleep(10)
        sees(client, id, tries - 1)

      true ->
        flunk("camera #{inspect(client[:camera])}, not #{id}")
    end
  end

  test "a spectator looks through a player until it sneaks" do
    {client, pid, _} = join("Watch")
    {other, other_pid, other_name} = join("Shown")
    client = command(client, "spectate #{other_name}", "commands.spectate.not_spectator")
    client = command(client, "gamemode spectator", "commands.gamemode.success.self")
    client = command(client, "spectate @s", "commands.spectate.self")
    other = command(other, "tp @s 40 150 40 90 10", "commands.teleport.success")
    client = command(client, "spectate #{other_name}", "commands.spectate.success.started")
    client = sees(client, player(other_pid).entity_id)

    other = command(other, "tp @s 45 150 40 90 10", "commands.teleport.success")
    Valimc.TestWait.until(fn -> match?(%{x: 45.5, yaw: 90.0, pitch: 10.0}, player(pid)) end)

    # Far away it still does: told again if the client lost the player on the
    # way, and else it never stopped (the wait outlasts what is held back).
    _other = command(other, "tp @s 445 150 40 90 10", "commands.teleport.success")
    Valimc.TestWait.until(fn -> match?(%{x: 445.5}, player(pid)) end)
    Process.sleep(300)
    client = sees(client, player(other_pid).entity_id)

    # Sneaking gives it its own eyes back, where it is.
    client = Client.send_packet(client, :play, "player_loaded", [])
    client = Client.send_packet(client, :play, "player_input", <<32>>)
    sees(client, player(pid).entity_id)
    refute Map.has_key?(player(pid), :camera)
    assert %{x: 445.5, y: 150.0} = player(pid)
  end

  test "a spectator's camera ends with its mob, a teleport and the game mode" do
    {client, pid, _} = join("Watch")
    client = command(client, "gamemode spectator", "commands.gamemode.success.self")
    client = command(client, "tp @s 20 150 20", "commands.teleport.success")

    client =
      command(
        client,
        "summon bat 22 150 20 {NoAI:1b,Tags:[watched],PersistenceRequired:1b}",
        "commands.summon.success"
      )

    bat = "@e[tag=watched,limit=1]"
    own = player(pid).entity_id

    client = command(client, "spectate #{bat}", "commands.spectate.success.started")
    client = sees(client, player(pid).camera.entity_id)
    Valimc.TestWait.until(fn -> player(pid).x == 22.5 end)
    client = command(client, "tp @s 20 150 20", "commands.teleport.success")
    client = sees(client, own)
    assert player(pid).x == 20.5

    client = command(client, "spectate #{bat}", "commands.spectate.success.started")
    client = sees(client, player(pid).camera.entity_id)
    client = command(client, "kill #{bat}", "commands.kill.success.single")
    client = sees(client, own)
    _client = command(client, "spectate", "commands.spectate.success.stopped")
  end
end
