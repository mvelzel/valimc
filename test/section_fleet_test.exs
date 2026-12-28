defmodule Valimc.World.Section.FleetTest do
  use ExUnit.Case, async: true

  alias Valimc.World.Section.Fleet

  test "what is around a section follows those that come and go" do
    :rand.seed(:exsss, {1, 2, 3})
    keys = for x <- 0..4, z <- -2..2, do: {x, z}

    Enum.reduce(1..400, {%Fleet{}, MapSet.new()}, fn _, {fleet, held} ->
      key = Enum.random(keys)
      in? = :rand.uniform() < 0.5
      fleet = Fleet.mark(fleet, key, in?)
      held = if in?, do: MapSet.put(held, key), else: MapSet.delete(held, key)
      assert fleet.held == held

      for {x, z} = at <- keys do
        beside = for dx <- -1..1, dz <- -1..1, {dx, dz} != {0, 0}, do: {x + dx, z + dz}
        assert Fleet.around(fleet, at) == Enum.filter(beside, &(&1 in held))
      end

      {fleet, held}
    end)
  end
end
