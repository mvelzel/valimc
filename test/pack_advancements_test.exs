defmodule Valimc.PackAdvancementsTest do
  @moduledoc """
  Advancements and predicates of data packs (VMC-053r3): which files are
  taken, and what a player obtains, is rewarded and keeps. How a predicate
  answers of a world and its mobs is compared with vanilla's server
  (`scripts/command_scripts/predicates.txt`).
  """
  use ExUnit.Case, async: false
  alias Valimc.Commands.{Predicates, Targets}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Advancements.{Facts, Packs, Progress}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestWait}

  defp file(fields),
    do:
      %{"criteria" => %{"a" => %{"trigger" => "impossible"}}}
      |> Map.merge(fields)
      |> JSON.encode!()

  defp criterion(trigger, conditions),
    do: file(%{"criteria" => %{"a" => %{"trigger" => trigger, "conditions" => conditions}}})

  defp reason(bytes) do
    {read, [{"t:x", reason}]} = Packs.read(%{"t:x" => bytes})
    assert read == %{}
    reason
  end

  test "a file is taken whole or left out with its reason" do
    {read, []} =
      Packs.read(%{
        "t:root" => file(%{}),
        "t:a" =>
          file(%{
            "parent" => "t:root",
            "criteria" => %{
              "a" => %{"trigger" => "tick"},
              "b" => %{"trigger" => "minecraft:tick"}
            },
            "requirements" => [["a", "b"]],
            "rewards" => %{
              "experience" => 5,
              "function" => "t:run",
              "loot" => ["blocks/stone"],
              "recipes" => ["minecraft:chest"]
            }
          }),
        "t:lost" => file(%{"parent" => "t:nowhere"}),
        "t:under" => file(%{"parent" => "story/iron_tools"}),
        "t:one" => file(%{"parent" => "t:two"}),
        "t:two" => file(%{"parent" => "t:one"})
      })

    assert %{
             root: "t:root",
             requirements: [["a", "b"]],
             experience: 5,
             recipes: ["minecraft:chest"],
             commands: ["loot give @s loot minecraft:blocks/stone", "function t:run"],
             listeners: [_, _]
           } = read["t:a"]

    assert read["t:root"].requirements == [["a"]]
    assert read["t:lost"].parent == nil and read["t:lost"].root == "t:lost"
    assert read["t:under"].root == "minecraft:story/root"
    # A circle is open somewhere.
    assert nil in [read["t:one"].parent, read["t:two"].parent]

    assert {%{}, [{"minecraft:story/root", _}]} =
             Packs.read(%{"minecraft:story/root" => file(%{})})

    assert reason("[]") =~ "JSON"
    assert reason("{") =~ "JSON"
    assert reason(file(%{"criteria" => %{}})) =~ "criteria"
    assert reason(file(%{"requirements" => [["b"]]})) =~ "requirements"
    assert reason(file(%{"rewards" => %{"experience" => "5"}})) =~ "experience"
    assert reason(file(%{"parent" => "No"})) =~ "ID"
    assert reason(criterion("bee_nest_destroyed", %{})) =~ "bee_nest_destroyed"
    assert reason(criterion("consume_item", %{"other" => 1})) =~ "a asks"
    # What no event tells of the one it is asked of.
    this = &%{"type" => "entity_properties", "entity" => "this", "predicate" => &1}
    armed = %{"equipment" => %{"mainhand" => %{"items" => "minecraft:stick"}}}
    assert reason(criterion("player_killed_entity", %{"entity" => this.(armed)})) =~ "entity"
    assert reason(criterion("placed_block", %{"location" => this.(%{})})) =~ "location"
    structure = %{"location" => %{"structures" => "minecraft:mineshaft"}}
    assert reason(criterion("tick", %{"player" => this.(structure)})) =~ "player"

    assert {%{"t:x" => _}, []} =
             Packs.read(%{"t:x" => criterion("tick", %{"player" => this.(armed)})})
  end

  describe "in play" do
    @describetag :tcp

    setup do
      on_exit(fn ->
        Packs.publish(%{}, nil)
        Predicates.publish(%{})
      end)

      ctx = TestPlayer.scope("PackAdv", {152_400, 1210})
      beside = {floor(ctx.pose.x) + 5, 64, floor(ctx.pose.z)}
      :ok = Valimc.TestBlocks.set(beside, Valimc.Data.Blocks.default_state("stone"))
      TestPlayer.save(ctx, ctx.pose, Inventory.new())
      ctx
    end

    test "one is obtained, rewarded, asked for, and kept when its pack is gone", ctx do
      {client, pid} = TestPlayer.login(ctx)
      TestPlayer.tick(pid)
      held = %{"items" => [%{"items" => "minecraft:stick"}]}

      {read, []} =
        Packs.read(%{
          "t:stick" =>
            JSON.encode!(%{
              "criteria" => %{"has" => %{"trigger" => "inventory_changed", "conditions" => held}},
              "rewards" => %{"experience" => 7, "function" => "t:run"}
            }),
          "t:again" =>
            JSON.encode!(%{
              "parent" => "t:stick",
              "criteria" => %{"now" => %{"trigger" => "minecraft:tick"}}
            })
        })

      # The function is one that lets it listen again, as packs do.
      test = self()

      Packs.publish(read, fn state, commands ->
        send(test, {:reward, commands})
        Valimc.Commands.Datapacks.reward(state, ["advancement revoke @s only t:stick"])
      end)

      assert "t:stick" in Facts.ids() and Facts.descendants("t:stick") == ["t:again"]
      TestConn.replace(pid, &put_in(&1.inventory.slots[9], ItemStack.new("stick")))
      TestPlayer.tick(pid)
      assert_receive {:reward, ["function t:run"]}
      state = TestPlayer.state(pid)
      assert Progress.done?(state.advancements, "t:again")
      assert state.player.progression.experience.level == 1
      TestWait.until(fn -> not Progress.done?(TestPlayer.state(pid).advancements, "t:stick") end)

      TestConn.replace(pid, &put_in(&1.inventory.slots[10], ItemStack.new("stick")))
      TestPlayer.tick(pid)
      assert_receive {:reward, _}

      # The client heard of none.
      refute Enum.any?(
               TestPlayer.state(pid).advancements_view.visible,
               &String.starts_with?(&1, "t:")
             )

      Packs.publish(%{}, nil)
      refute Progress.done?(TestPlayer.state(pid).advancements, "t:again")
      TestPlayer.tick(pid)
      saved = TestPlayer.state(pid).advancements
      assert saved["packs/t"]["t:again"]["now"]
      Client.close(client)
      TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
      {client, pid} = TestPlayer.login(ctx)
      assert TestPlayer.state(pid).advancements == saved
      TestPlayer.tick(pid)
      Client.close(client)
    end

    test "a predicate asks what a player is", ctx do
      {client, pid} = TestPlayer.login(ctx)
      TestPlayer.tick(pid)
      player = Targets.live(%{pid: pid})

      holds = fn parts ->
        {:ok, test} =
          Predicates.read(%{
            "type" => "entity_properties",
            "entity" => "this",
            "predicate" => parts
          })

        Predicates.holds?(test, %{
          entity: player,
          origin: {player.x, player.y, player.z},
          dimension: player.dimension
        })
      end

      specific = &%{"type_specific/player" => &1}
      assert holds.(%{"entity_type" => "player"})
      assert holds.(specific.(%{"level" => 0, "food" => %{"level" => %{"min" => 1}}}))
      refute holds.(specific.(%{"level" => %{"min" => 1}}))
      mode = to_string(Targets.game_mode(player))
      assert holds.(specific.(%{"gamemode" => [mode]}))
      refute holds.(specific.(%{"gamemode" => ["spectator"]}))
      assert holds.(%{"flags" => %{"is_sneaking" => false, "is_sprinting" => false}})
      refute holds.(%{"flags" => %{"is_swimming" => true}})
      assert holds.(%{"movement" => %{"speed" => %{"max" => 1}}})
      refute holds.(%{"equipment" => %{"mainhand" => %{"items" => "minecraft:stick"}}})
      Client.close(client)
    end
  end

  test "a pack's loot tables stand beside vanilla's or for them, those that cannot run apart" do
    alias Valimc.Blocks.Loot
    on_exit(fn -> Loot.publish(%{}) end)
    pool = fn entries -> JSON.encode!(%{"pools" => [%{"rolls" => 1, "entries" => entries}]}) end
    item = &%{"type" => "item", "name" => &1}

    drops = fn table ->
      {:ok, stacks} = Loot.entity_drops(table, 1, {0.0, 0.0, 0.0}, %{})
      Enum.map(stacks, &Valimc.Protocol.ItemTypes.item(&1.item_id)["name"])
    end

    dirt = drops.("minecraft:blocks/dirt")

    refused =
      Loot.publish(%{
        "t:a" => pool.([item.("stick")]),
        "t:b" => pool.([%{"type" => "loot_table", "value" => "t:a"}]),
        "t:c" => pool.([%{"type" => "minecraft:loot_table", "value" => "blocks/dirt"}]),
        "t:lost" => pool.([%{"type" => "loot_table", "value" => "t:nowhere"}]),
        "t:odd" => pool.([%{"type" => "minecraft:odd"}]),
        "t:none" => "[]",
        "t:nothing" => pool.([item.("nothing")]),
        "minecraft:blocks/stone" => pool.([item.("minecraft:apple")]),
        "minecraft:blocks/dirt" => "{\"pools\":[{}]}"
      })

    assert [
             {"minecraft:blocks/dirt", _},
             {"t:lost", lost},
             {"t:none", _},
             {"t:nothing", "there is no item minecraft:nothing"},
             {"t:odd", odd}
           ] = refused

    assert lost =~ "t:nowhere" and odd =~ "minecraft:odd"
    assert drops.("t:a") == ["minecraft:stick"] and drops.("t:b") == ["minecraft:stick"]
    assert drops.("minecraft:blocks/stone") == ["minecraft:apple"]
    assert drops.("minecraft:blocks/dirt") == dirt and drops.("t:c") == dirt
    assert Loot.known?("t:a") and not Loot.known?("t:odd")

    assert Loot.publish(%{}) == []
    refute Loot.known?("t:a")
    refute drops.("minecraft:blocks/stone") == ["minecraft:apple"]
  end

  test "what a predicate cannot be is refused; one that leads to it too" do
    ExUnit.CaptureLog.capture_log(fn ->
      Predicates.publish(%{
        "t:a" => ~s({"type":"inverted","term":"t:b"}),
        "t:b" => ~s({"type":"inverted","term":"t:a"}),
        "t:c" => ~s({"type":"all_of","terms":["t:d"]}),
        "t:d" => ~s({"type":"environment_attribute_check"}),
        "t:e" => ~s({"type":"any_of","terms":["t:f","t:f"]}),
        "t:f" => ~s({"type":"survives_explosion"})
      })
    end)

    on_exit(fn -> Predicates.publish(%{}) end)
    assert {:error, _} = Predicates.get("t:a")
    assert {:error, reason} = Predicates.get("t:c")
    assert reason =~ "environment_attribute_check"
    assert {:ok, test} = Predicates.get("t:e")
    assert Predicates.holds?(test, %{entity: nil, origin: {0.0, 0.0, 0.0}, dimension: :overworld})
    assert Predicates.get("t:none") == nil

    for {parts, word} <- [
          {%{"flags" => %{"is_in_water" => true}}, "is_in_water"},
          {%{"vehicle" => %{}}, "vehicle"},
          {%{"location" => %{"light" => %{}}}, "light"},
          {%{"entity_type" => "minecraft:nobody"}, "entity_type"},
          {%{"equipment" => %{"tail" => %{}}}, "tail"},
          {%{"slots" => %{"nowhere" => %{}}}, "nowhere"},
          {%{"effects" => %{"none" => %{}}}, "none"},
          {%{"nbt" => "{"}, "compound"}
        ] do
      assert {:error, reason} =
               Predicates.read(%{
                 "type" => "entity_properties",
                 "entity" => "this",
                 "predicate" => parts
               })

      assert reason =~ word
    end
  end
end
