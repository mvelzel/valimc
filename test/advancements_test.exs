defmodule Valimc.AdvancementsTest do
  @moduledoc """
  Advancements (VMC-052c) without a connection. Vanilla's own packets, files,
  command and conditions are the vanilla stage's (`advancements`).
  """
  use ExUnit.Case, async: true
  alias Valimc.Commands.{Source, Suggestions}
  alias Valimc.Data.Blocks
  alias Valimc.Player.Advancements
  alias Valimc.Player.Advancements.{Checks, Events, Facts, Progress}
  alias Valimc.Protocol.ItemStack

  test "a target's strength falls from its face's centre to its edge" do
    assert Valimc.Blocks.Target.strength({0.5, 5.0, 0.5}, 1) == 15
    assert Valimc.Blocks.Target.strength({-3.5, 7.5, 2.0}, 2) == 15
    assert Valimc.Blocks.Target.strength({0.99, 5.0, 0.5}, 0) == 1
    assert Valimc.Blocks.Target.strength({2.0, 5.25, 0.5}, 4) == 8
    # Without the coordinate the face holds still, an edge is an edge.
    assert Valimc.Blocks.Target.strength({2.0, 5.0, 0.0}, 5) == 1
  end

  test "events gather by player; those no advancement asks for are dropped" do
    [here, there] = [<<1::128>>, <<2::128>>]
    Advancements.trigger(nil, :slept_in_bed)
    Advancements.trigger(here, :used_ender_eye)
    Advancements.trigger(here, :slept_in_bed)
    Advancements.trigger(there, :consume_item, %{item: ItemStack.new("apple")})
    Advancements.trigger(there, :slept_in_bed)

    # Newest first, as the player's own group takes them.
    assert Advancements.away(&(&1 == here)) == %{
             there => [
               {:slept_in_bed, %{}},
               {:consume_item, %{item: ItemStack.new("apple")}}
             ]
           }

    assert Advancements.away(&(&1 == here)) == %{}
    assert Process.delete(Advancements) == %{here => [{:slept_in_bed, %{}}]}
  end

  test "a potion out of a brewing stand was brewed, water too; what goes in was not" do
    [player, at] = [<<3::128>>, {8, 64, 8}]
    alias Valimc.Menus.Inventory
    alias Valimc.World.{ContainerClicks, Containers}
    water = Valimc.Data.PotionTypes.id("water")
    contents = %{Valimc.Protocol.PotionContents.empty() | potion: water}
    bottle = ItemStack.new("potion")
    bottle = %{bottle | components: %{"minecraft:potion_contents" => contents}}
    {:ok, stand, _} = Containers.create_owned(%Containers{}, {0, 0}, at, :brewing_stand)
    click = %{action: :quick_move, slot: 5, button: 0, player: player}
    held = %Inventory{slots: %{9 => bottle}}

    {:ok, stand, held, [], [], []} =
      ContainerClicks.apply(stand, at, held, click, {0.0, 0.0, 0.0})

    assert Process.get(Advancements, %{}) == %{}

    {:ok, _, _, _, _, _} =
      ContainerClicks.apply(stand, at, held, %{click | slot: 0}, {0.0, 0.0, 0.0})

    assert Process.delete(Advancements) == %{player => [{:brewed_potion, %{}}]}
  end

  test "a strider carries its rider fifty blocks over the overworld's lava" do
    riding = fn type ->
      put_in(state().player[:vehicle], %{type: type, position: {0.5, 64.0, 0.5}})
    end

    far = &%{distance: {&1, 0.0, 0.0}}
    listeners = Facts.listeners(:ride_entity_in_lava)
    counts = &Advancements.passing(riding.(&1), listeners, far.(&2))
    ride = {"minecraft:nether/ride_strider_in_overworld_lava", "ride_entity_distance"}
    assert counts.("minecraft:strider", 50.5) == [ride]
    assert counts.("minecraft:strider", 49.5) == []
    assert counts.("minecraft:pig", 50.5) == []
  end

  test "a boat with a goat in it counts, one with a cow does not" do
    ride = fn type ->
      riders = [%{type: "minecraft:player"}, %{type: type}]
      %{vehicle: %{type: "minecraft:oak_boat", position: {0.5, 64.0, 0.5}, passengers: riders}}
    end

    counts = &Advancements.passing(state(), Facts.listeners(:started_riding), ride.(&1))

    assert counts.("minecraft:goat") ==
             [{"minecraft:husbandry/ride_a_boat_with_a_goat", "ride_a_boat_with_a_goat"}]

    assert counts.("minecraft:cow") == []
  end

  defp state(slots \\ %{}) do
    player = %{
      uuid: <<1::128>>,
      name: "Alex",
      x: 0.5,
      y: 64.0,
      z: 0.5,
      dimension: :overworld,
      living: %{effects: %{}, health: %{value: 20.0}},
      motion: %{on_ground: true, fall_distance: 0.0},
      progression: %Valimc.Player.Progression{}
    }

    # Every criterion of the inventory's obtained but those the test is about.
    state = %{
      player: player,
      inventory: %Valimc.Menus.Inventory{slots: slots},
      connection: self(),
      socket: nil,
      threshold: nil
    }

    Map.put(state, :advancements_view, Advancements.view(state))
  end

  defp passed(state, trigger, event),
    do: state |> Advancements.passing(Facts.listeners(trigger), event) |> Enum.sort()

  test "a hit names what dealt it: a mace smash of 100, a trident thrown" do
    mace = %{type: "minecraft:player", mainhand: ItemStack.new("mace"), player: true}
    hit = %{attacker: Map.put(mace, :uuid, <<1::128>>), source: :mace_smash, amount: 120.0}
    Events.struck(hit, %{hurt: true})
    Events.struck(%{hit | amount: 90.0}, %{hurt: true})
    Events.struck(hit, %{hurt: false})
    trident = %{type: "minecraft:trident"}
    Events.struck(Map.merge(hit, %{direct: trident, source: :trident}), %{hurt: true})
    [thrown, weak, smash] = Process.delete(Advancements)[<<1::128>>]

    assert passed(state(), :player_hurt_entity, elem(smash, 1)) ==
             [{"minecraft:adventure/overoverkill", "overoverkill"}]

    assert passed(state(), :player_hurt_entity, elem(weak, 1)) == []

    assert passed(state(), :player_hurt_entity, elem(thrown, 1)) == [
             {"minecraft:adventure/throw_trident", "shot_trident"}
           ]
  end

  test "a piercing arrow counts all it killed, a plain one its own victim" do
    owner = %{player: true, uuid: <<1::128>>}
    phantom = %{type: "minecraft:phantom", position: {0.0, 70.0, 0.0}}
    data = %{owner: owner, weapon: ItemStack.new("crossbow"), pierce: 2}
    data = Events.arrow(data, phantom, false)
    data = Events.arrow(data, phantom, true)
    data = Events.arrow(data, phantom, true)
    assert length(data.killed) == 2
    Events.arrow(Map.delete(data, :pierce), phantom, true)
    [plain, second, first, none] = Process.delete(Advancements)[<<1::128>>]
    two = [{"minecraft:adventure/two_birds_one_arrow", "two_birds"}]

    assert Enum.map([none, first, second, plain], &passed(state(), :killed_by_arrow, elem(&1, 1))) ==
             [[], [], two, []]
  end

  test "a block is as the event had it, or as it is now" do
    waxed = Blocks.default_state("waxed_copper_block")
    honeycomb = ItemStack.new("honeycomb")
    Events.used_on_block(<<1::128>>, honeycomb, {0, 64, 0}, Blocks.default_state("copper_block"))
    Events.used_on_block(<<1::128>>, honeycomb, {0, 64, 0}, waxed)
    [on_waxed, on_copper] = Process.delete(Advancements)[<<1::128>>]

    assert passed(state(), :item_used_on_block, elem(on_copper, 1)) ==
             [{"minecraft:husbandry/wax_on", "wax_on"}]

    assert passed(state(), :item_used_on_block, elem(on_waxed, 1)) == []
  end

  test "effects count when the player has others than before" do
    all =
      for %{"id" => "minecraft:nether/all_potions", "criteria" => criteria} <-
            JSON.decode!(File.read!("priv/advancements/advancements.json"))["advancements"],
          %{"conditions" => %{"effects" => effects}} <- Map.values(criteria),
          "minecraft:" <> name <- Map.keys(effects),
          into: %{},
          do: {Valimc.Data.EffectTypes.id(name), %{duration: 100}}

    [_ | rest] = Map.keys(all)
    listeners = Facts.listeners(:effects_changed)
    assert Advancements.passing(state(), listeners, %{effects: Map.take(all, rest)}) == []

    assert Advancements.passing(state(), listeners, %{effects: all}) ==
             [{"minecraft:nether/all_potions", "all_effects"}]
  end

  test "an unchanged inventory is one comparison; a change looks at its item alone" do
    slots = %{36 => ItemStack.new("dirt", 3), 9 => ItemStack.new("cobweb")}
    seen = put_in(state(slots).advancements_view.checks.slots, slots)
    assert Checks.inventory(seen) === seen

    # Slots of the crafting grid are not the inventory's.
    grid = put_in(seen.inventory.slots[1], ItemStack.new("crafting_table"))
    assert Advancements.progress(Checks.inventory(grid)) == %{}
  end

  test "files read back as they were written, and refuse half of one" do
    progress = %{
      "story" => %{"minecraft:story/root" => %{"crafting_table" => 1_800_000_000}},
      "recipes/tools" => %{"minecraft:recipes/tools/stone_axe" => %{"has_the_recipe" => 5}}
    }

    assert Progress.valid?(progress)
    text = Progress.encode(progress)
    assert Progress.decode(text) == progress
    assert JSON.decode!(text)["minecraft:story/root"]["done"]
    assert Progress.decode(String.replace(text, "+0000", "0000")) == %{}
    refute Progress.valid?(%{"story" => %{"minecraft:end/root" => %{"entered_end" => 5}}})
    refute Progress.valid?(%{"story" => %{"minecraft:story/root" => %{}}})
  end

  test "the command suggests advancements and their criteria" do
    source = Source.parse_only(4)

    assert {29, 8, names} = Suggestions.suggest("/advancement grant Alex only story/ro", source)
    assert names == ["minecraft:story/root"]

    assert {_, _, ["crafting_table"]} =
             Suggestions.suggest(
               "/advancement grant Alex only minecraft:story/root ",
               source
             )
  end
end
