defmodule Valimc.GameRulesPlayerTest do
  @moduledoc "Player game rules in their pure parts (VMC-006d)."
  use ExUnit.Case, async: true
  alias Valimc.Living.DamageSource
  alias Valimc.Player.Hurt

  @defender %{
    position: {0.0, 64.0, 0.0},
    yaw: 0.0,
    invulnerable: false,
    difficulty: 2,
    blocking: nil
  }

  test "pvp off ignores a player's hit, not a mob's" do
    hit = fn player? ->
      %{
        source: DamageSource.new(:player_attack),
        amount: 4.0,
        attacker: %{player: player?, entity_id: 7},
        position: {1.0, 64.0, 0.0}
      }
    end

    assert Hurt.plan(hit.(true), Map.put(@defender, :pvp, false)) == :ignored
    assert %{damage: 4.0} = Hurt.plan(hit.(true), Map.put(@defender, :pvp, true))
    assert %{damage: 4.0} = Hurt.plan(hit.(true), @defender)
    assert %{} = Hurt.plan(hit.(false), Map.put(@defender, :pvp, false))
  end
end

defmodule Valimc.GameRulesWorldTest do
  @moduledoc "World game rules (VMC-006d3)."
  # `global_sound_events` is set through the global test override.
  use ExUnit.Case, async: false
  alias Valimc.Session.Events

  test "a global level event is heard from within 32 blocks, or toward it, or where one stands" do
    player = %{x: 0.0, y: 64.0, z: 0.0, dimension: :overworld}
    assert Events.global_position(player, {10, 64, 0}, :overworld) == {10, 64, 0}
    # 32 blocks toward the block centre (100.5, 64.5, 0.5).
    assert Events.global_position(player, {100, 64, 0}, :overworld) == {31, 64, 0}
    assert Events.global_position(player, {100, 64, 0}, :the_end) == {0, 64, 0}
  end

  test "without global_sound_events a global level event reaches only the players near it" do
    key = {:overworld, -40_001, 7}
    {:ok, _} = Registry.register(Valimc.VisibilityRegistry, key, nil)
    :persistent_term.put({Valimc.World.GameRules, :global_sound_events}, false)
    on_exit(fn -> :persistent_term.erase({Valimc.World.GameRules, :global_sound_events}) end)

    Valimc.World.global_level_event(key, 1038, {1, 2, 3}, 0)
    assert_receive {:event, {:level_events, [{{1, 2, 3}, 1038, 0}]}}
  end
end
