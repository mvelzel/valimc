defmodule Valimc.PackTagsConnectionTest do
  @moduledoc """
  A pack's tags while people play (VMC-008b1): clients are told, and rules in
  Elixir and in Rust, commands and selectors follow, from one tick on and back.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Commands.{Datapacks, Source}
  alias Valimc.Data.{EntityTypes, Tags}
  alias Valimc.Protocol.Data
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer

  setup do
    TestPlayer.scope("Tags", {166_000, 1213})
  end

  defp command(ctx, input) do
    source = %{
      Source.rcon()
      | dimension: :overworld,
        position: {ctx.pose.x, ctx.pose.y, ctx.pose.z}
    }

    Valimc.Commands.run(source, input)
    Source.collect(source)
  end

  defp tag!(ctx, name, values) do
    path = Path.join([ctx.base, "datapacks/own/data", name <> ".json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(%{"values" => values}))
  end

  # Two fences beside each other: whether the oak one joins the other is a rule of
  # Rust's on `#wooden_fences`.
  defp joined?(ctx) do
    command(ctx, "setblock ~2 ~4 ~ air")
    command(ctx, "setblock ~3 ~4 ~ air")
    assert command(ctx, "setblock ~2 ~4 ~ oak_fence") =~ "Changed"
    assert command(ctx, "setblock ~3 ~4 ~ nether_brick_fence") =~ "Changed"
    passes?(ctx, "block ~2 ~4 ~ oak_fence[east=true]")
  end

  # Fire does not hurt a blaze; a mob's hits are Rust's too. A second hit has to be harder.
  defp hurt?(ctx, amount) do
    target = "@e[type=blaze,distance=..9,limit=1]"
    command(ctx, "damage #{target} #{amount} cactus") =~ "Applied"
  end

  defp passes?(ctx, condition), do: command(ctx, "execute if #{condition}") == "Test passed"

  @tag :capture_log
  test "a pack's tags come and go with /reload", ctx do
    on_exit(&Datapacks.reload/0)
    File.mkdir_p!(Path.join(ctx.base, "datapacks/own"))

    File.write!(
      Path.join(ctx.base, "datapacks/own/pack.mcmeta"),
      ~s({"pack":{"description":"","min_format":121,"max_format":121}})
    )

    {client, _pid} = TestPlayer.login(ctx)
    client = Client.sync(client)
    vanilla = Data.tags_payload()
    assert command(ctx, "summon blaze ~ ~2 ~2 {NoAI:1b}") =~ "Summoned"
    refute joined?(ctx)
    assert hurt?(ctx, 1)

    tag!(ctx, "minecraft/tags/block/wooden_fences", ["nether_brick_fence"])
    tag!(ctx, "minecraft/tags/damage_type/is_fire", ["cactus"])
    tag!(ctx, "minecraft/tags/entity_type/powder_snow_walkable_mobs", ["blaze"])
    tag!(ctx, "t/tags/entity_type/hot", ["blaze"])
    tag!(ctx, "t/tags/block/hot", ["#wooden_fences"])
    start_supervised!({Datapacks, dir: ctx.base, name: :own_packs})

    {body, client} = Client.await(client, :play, "update_tags")
    assert body == Data.tags_payload() and body != vanilla and body =~ "t:hot"
    {_, client} = Client.await(client, :play, "update_recipes")

    assert joined?(ctx)
    assert passes?(ctx, "block ~3 ~4 ~ #t:hot")
    assert command(ctx, "execute if entity @e[type=#t:hot,distance=..9]") =~ "Test passed"
    refute hurt?(ctx, 2)
    assert EntityTypes.tag?("minecraft:blaze", "powder_snow_walkable_mobs")

    File.rm_rf!(Path.join(ctx.base, "datapacks/own/data"))
    :ok = Datapacks.reload(:own_packs)
    {body, _client} = Client.await(client, :play, "update_tags")
    assert body == vanilla
    refute joined?(ctx)
    assert hurt?(ctx, 3)
    refute EntityTypes.tag?("minecraft:blaze", "powder_snow_walkable_mobs")
    # Vanilla's are not kept a second time.
    assert :persistent_term.get(Tags, nil) == nil
  end
end
