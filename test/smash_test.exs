defmodule Valimc.SmashTest do
  @moduledoc """
  A mace smash's knockback (VMC-037q, `MaceItem.knockback`): the push on the
  bodies around the target by distance, fall and resistance, and which of an
  owner's bodies it reaches.
  """
  use ExUnit.Case, async: true

  alias Valimc.Data.Float32
  alias Valimc.Entity.Body
  alias Valimc.World.Smash

  @up Float32.round(0.7)

  defp smash(heavy \\ false) do
    %Smash{
      center: {0.5, 64.0, 0.5},
      box: {0.2, 64.0, 0.2, 0.8, 65.95, 0.8},
      attacker: <<1::128>>,
      target: <<2::128>>,
      heavy: heavy
    }
  end

  test "the push falls off with distance, doubles after a long fall and yields to resistance" do
    # 1.5 east: (3.5 - 1.5) × 0.7F, and 0.7F up whatever the distance.
    assert Smash.impulse(smash(), {2.0, 64.0, 0.5}, 0.0) == {2.0 * @up, @up, 0.0}
    assert Smash.impulse(smash(true), {2.0, 64.0, 0.5}, 0.0) == {4.0 * @up, @up, 0.0}
    assert Smash.impulse(smash(), {2.0, 64.0, 0.5}, 0.5) == {1.0 * @up, @up, 0.0}
    # Diagonal: along the direction, by the full distance.
    {x, @up, z} = Smash.impulse(smash(), {2.5, 64.0, 2.5}, 0.0)
    power = (3.5 - :math.sqrt(8.0)) * @up
    assert_in_delta x, power / :math.sqrt(2.0), 1.0e-12
    assert_in_delta z, power / :math.sqrt(2.0), 1.0e-12
    # Straight above the target: only the lift.
    assert Smash.impulse(smash(), {0.5, 66.0, 0.5}, 0.0) == {0.0, @up, 0.0}
    assert Smash.impulse(smash(), {0.5, 64.0, 0.5}, 0.0) == {0.0, @up, 0.0}
    # Past 3.5, or with full resistance: none.
    assert Smash.impulse(smash(), {4.01, 64.0, 0.5}, 0.0) == nil
    assert Smash.impulse(smash(), {2.0, 64.0, 0.5}, 1.0) == nil
  end

  test "it reaches living bodies near the target, never the attacker or the target" do
    entry = fn uuid, {x, y, z} ->
      {:ok, body} = Body.new("minecraft:zombie")
      %{kind: :mob, entity: %{x: x, y: y, z: z, uuid: uuid}, body: body}
    end

    entries = %{
      1 => entry.(<<1::128>>, {1.5, 64.0, 0.5}),
      2 => entry.(<<2::128>>, {0.5, 64.0, 0.5}),
      3 => entry.(<<3::128>>, {2.0, 64.0, 0.5}),
      4 => entry.(<<4::128>>, {4.5, 64.0, 0.5}),
      5 => %{entry.(<<5::128>>, {-1.0, 64.0, 0.5}) | kind: :item}
    }

    assert Smash.hits(smash(), entries) == [{3, {:push, {2.0 * @up, @up, 0.0}}}]
  end
end
