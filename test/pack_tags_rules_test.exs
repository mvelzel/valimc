defmodule Valimc.PackTagsRulesTest do
  @moduledoc """
  Rules whose tag vanilla fills with one obvious thing (VMC-008b4), with other
  tags in force: they follow the tag and not the thing.
  """
  # The tags in force are the whole server's.
  use ExUnit.Case, async: false
  alias Valimc.Blocks.FallingBlock
  alias Valimc.Data.{Blocks, EntityTypes, PotionTypes, Tags}
  alias Valimc.Entity.Projectile
  alias Valimc.Protocol.{ItemStack, PotionContents}
  alias Valimc.World.Projectiles

  @owner %{uuid: <<9::128>>, id: 900, player: true}

  defp in_force(changes) do
    tags =
      for {{registry, tag}, ids} <- changes, reduce: Tags.vanilla() do
        tags -> put_in(tags, ["minecraft:" <> registry, "minecraft:" <> tag], ids)
      end

    Tags.publish(Tags.prepare(Tags.complete(tags)))
    on_exit(fn -> Tags.publish(nil) end)
  end

  defp target(type),
    do: %{
      ref: {:mob, 7},
      uuid: <<7::128>>,
      type: type,
      position: {5.5, 64.0, 0.5},
      box: {5.2, 64.0, 0.2, 5.8, 65.95, 0.8}
    }

  test "what turns a projectile back, and which one an attack does" do
    ids = &Enum.map(&1, fn name -> EntityTypes.id("minecraft:" <> name) end)

    in_force(%{
      {"entity_type", "deflects_projectiles"} => ids.(["zombie"]),
      {"entity_type", "redirectable_projectile"} => ids.(["arrow", "zombie"])
    })

    body = %{Projectile.new("minecraft:snowball", @owner) | velocity: {1.5, 0.0, 0.0}}
    at = {5.2, 65.0, 0.5}
    entity = %{x: 0.5, y: 65.0, z: 0.5, uuid: <<4::128>>, entity_id: 40}
    motion = {at, body.velocity, {body.yaw, body.pitch}, 1, {false, false, true}, -1}
    result = {:ok, motion, {:entity, 70, at}, {0.0, 0.0, [], []}, false}
    entry = %{entity: entity, body: body, revision: 1}
    met = &Projectiles.plan(entry, result, %{70 => target(&1)}, %{mob_griefing: true})

    # Only a breeze is heard as it does.
    assert {:keep, back, _, []} = met.("minecraft:zombie")
    assert elem(back.velocity, 0) == -0.75
    assert {:hurt, _, _, _} = met.("minecraft:breeze")

    assert Projectile.redirectable?("minecraft:arrow")

    refute Projectile.redirectable?("minecraft:fireball") or
             Projectile.redirectable?("minecraft:zombie")
  end

  test "what a bottle that breaks does goes by three tags of its potion" do
    [water, awkward] = Enum.map(~w(water awkward), &PotionTypes.id/1)

    in_force(%{
      {"potion", "extinguishes_entities"} => [awkward],
      {"potion", "hurts_water_sensitive_entities"} => []
    })

    bottle = fn potion ->
      contents = %{PotionContents.empty() | potion: potion}
      stack = ItemStack.new("splash_potion")
      stack = %{stack | components: %{"minecraft:potion_contents" => contents}}
      Projectile.new("minecraft:splash_potion", @owner, stack)
    end

    done = fn potion ->
      targets = Enum.map(~w(minecraft:blaze minecraft:axolotl), &target/1)
      for {_, does} <- Projectiles.soak(bottle.(potion), {5.5, 64.0, 0.5}, targets), do: does
    end

    assert done.(awkward) == [[:douse], [:douse]]
    assert done.(water) == [[], [:rehydrate]]
  end

  test "sand falls through what is fire, not through what is called so" do
    [stone, campfire] = Enum.map(~w(stone campfire), &Blocks.default_state/1)
    refute FallingBlock.free?(stone) or FallingBlock.free?(campfire)
    in_force(%{{"block", "fire"} => [Blocks.id("stone")]})
    assert FallingBlock.free?(stone)
  end
end
