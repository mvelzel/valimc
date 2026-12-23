defmodule Valimc.OwnAttributesTest do
  @moduledoc "An entity's own base values and modifiers (VMC-053q6)."
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, Mob}
  alias Valimc.Living
  alias Valimc.Living.{Attributes, OwnAttributes}
  alias Valimc.Protocol.ItemStack

  @health "minecraft:max_health"

  test "a change keeps only what differs from the type" do
    {:changed, own} = OwnAttributes.run(%{}, @health, {:set_base, 30.0}, 20.0, [])
    {:changed, own} = OwnAttributes.run(own, @health, {:add, {"my:a", 5.0, 0}}, 20.0, [])
    assert {:ok, 35.0} = OwnAttributes.run(own, @health, :value, 20.0, [])
    assert OwnAttributes.valid?(own)
    assert OwnAttributes.bases(own) == %{@health => %{base: 30.0, modifiers: []}}
    {:changed, own} = OwnAttributes.run(own, @health, :reset_base, 20.0, [])
    assert {:ok, 25.0} = OwnAttributes.run(own, @health, :value, 20.0, [])
    assert OwnAttributes.bases(own) == %{}
    {:changed, own} = OwnAttributes.run(own, @health, {:remove, "my:a"}, 20.0, [])
    assert own == %{}
  end

  test "values past the largest double end at the attribute's bounds" do
    big = [{"my:a", 1.0e308, 0}, {"my:b", 1.0e308, 0}]
    assert Attributes.value(@health, 20.0, big) == 1024.0
    assert Attributes.value(@health, 20.0, big ++ [{"my:c", -2.0, 2}]) == 1.0

    assert Attributes.value(@health, 20.0, for({id, n, op} <- big, do: {id, -n, op})) == 1.0
  end

  test "a player's file keeps them and its health with them" do
    own = %{@health => %{base: 40.0, modifiers: [{"my:a", 2.0, 0}]}}
    living = %Living{attributes: own, health: %Living.Health{value: 41.0, maximum: 42.0}}
    assert {:ok, restored} = living |> Living.saved() |> Living.restore()
    assert restored.attributes == own
    assert %{value: 41.0, maximum: 42.0} = restored.health
    assert %{value: 40.0, maximum: 40.0} = Living.respawn(living).health
  end

  test "a mob's items add to its attributes and stay theirs" do
    {:ok, zombie} = Body.new("minecraft:zombie")
    plate = ItemStack.new("diamond_chestplate")
    mob = %{zombie.mob | equipment: %{chest: plate}, attributes: %{}}
    record = %{type: "minecraft:zombie", mob: mob}
    armor = "minecraft:armor"
    assert Mob.attribute(record, armor, :value) == {:ok, 10.0}
    assert Mob.attribute(record, armor, :base) == {:ok, 2.0}
    id = "minecraft:armor.chestplate"
    assert Mob.attribute(record, armor, {:modifier, id}) == {:ok, 8.0}
    assert Mob.attribute(record, armor, {:add, {id, 1.0, 0}}) == {:error, :modifier_present}
    assert Mob.attribute(record, armor, {:remove, id}) == {:error, :derived}
    assert Mob.attribute(record, "minecraft:luck", :value) == {:error, :no_attribute}
  end
end
