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
