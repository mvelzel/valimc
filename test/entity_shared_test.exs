defmodule Valimc.EntitySharedTest do
  @moduledoc """
  What many mobs have alike is one term of their group (VMC-100), also after a
  message wrote it out for each.
  """
  use ExUnit.Case, async: true
  alias Valimc.Entity.{NativeBody, Shared, Tracking}

  defp row(health),
    do: %NativeBody{
      type: "minecraft:cow",
      dimensions: {0.9, 1.4, 1.3},
      data: %{age: 0, variant: "temperate"},
      shown: {[{:health, health, 1.0}], [{0, 1.0, []}], %{}, nil, [], nil}
    }

  # As a message leaves it: equal, but terms of its own.
  defp sent(term), do: term |> :erlang.term_to_binary() |> :erlang.binary_to_term()
  defp same?(a, b), do: :erts_debug.same(a, b)

  test "equal rows share their terms and stay equal" do
    entries = sent(%{1 => %{body: row(10.0)}, 2 => %{body: row(10.0)}, 3 => %{body: row(4.0)}})
    refute same?(entries[1].body.shown, entries[2].body.shown)
    shared = Shared.bodies(entries)
    assert shared == entries

    for field <- [:shown, :data, :dimensions, :type],
        do: assert(same?(Map.get(shared[1].body, field), Map.get(shared[2].body, field)))

    assert shared[3].body.shown == row(4.0).shown

    # A row whose shown values changed takes the ones others have.
    changed = NativeBody.merge(sent(row(10.0)), shared[3].body)
    assert same?(changed.shown, shared[1].body.shown)
    assert NativeBody.merge(%{row(1.0) | shown: nil}, changed).shown == changed.shown
  end

  test "a tracking shares its store's views and what it last showed" do
    views = %{1 => %{body: row(10.0)}}
    tracking = %Tracking{last: views, natives: %{1 => %{shown: row(10.0).shown}}}
    {views, tracking} = sent({views, tracking})
    shared = Shared.bodies(views)
    after_all = Tracking.shared(tracking, views, shared)
    assert after_all == tracking
    assert same?(after_all.last, shared)
    assert same?(after_all.natives[1].shown, shared[1].body.shown)
  end
end
