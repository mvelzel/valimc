defmodule Valimc.EntityMembershipTest do
  use ExUnit.Case, async: true
  alias Valimc.Entity.Observer
  alias Valimc.Session.EntityMembership
  alias Valimc.World.EntityViews

  # A view as rows publish it: in range when its x is below 40.
  defp view(id, chunk, x, generation \\ 0, tracker \\ 1) do
    %{
      entity_id: id,
      kind: :mob,
      chunk: chunk,
      at: {x, 64.0, 0.5},
      base: {x, 64.0, 0.5},
      velocity: {0.0, 0.0, 0.0},
      on_ground: true,
      ownership_generation: generation,
      epoch: :epoch,
      tracker: tracker,
      tick: 1,
      spawn: {1, <<id::32>>},
      metadata: nil
    }
  end

  defp visible(view), do: elem(view.at, 0) < 40.0

  defp rows(views, _stamp) do
    views
    |> Enum.group_by(& &1.chunk)
    |> Map.new(fn {chunk, list} ->
      {chunk, {:erlang.phash2(list), list |> Enum.map(&{&1.entity_id, &1}) |> Enum.sort()}}
    end)
  end

  defp expected(rows) do
    rows
    |> Map.new(fn {chunk, {stamp, views}} ->
      {chunk, {stamp, Enum.filter(views, fn {_, v} -> visible(v) end)}}
    end)
    |> EntityViews.select()
  end

  defp frames, do: fn _, last -> {:ok, last || 0, []} end

  test "changed rows keep the desired views and the observer as a full pass does" do
    :rand.seed(:exsss, {3, 5, 8})

    population =
      Map.new(1..60, fn id -> {id, view(id, {rem(id, 6), 0}, :rand.uniform() * 60.0)} end)

    Enum.reduce(1..300, {population, %EntityMembership{}, Observer.new(), Observer.new()}, fn
      step, {population, m, inc, full} ->
        population =
          Enum.reduce(1..:rand.uniform(6), population, fn _, acc ->
            id = :rand.uniform(80)

            case :rand.uniform(10) do
              1 -> Map.delete(acc, id)
              2 -> Map.put(acc, id, view(id, {:rand.uniform(8), 0}, 30.0, 0, step))
              # A handoff: the same entity in a second section's row.
              3 -> Map.put(acc, {:dup, id}, view(id, {9, 0}, 10.0, 1))
              _ -> Map.put(acc, id, view(id, {rem(id, 6), 0}, :rand.uniform() * 60.0))
            end
          end)

        rows = rows(Map.values(population), step)
        {m, desired, touched} = EntityMembership.update(m, rows, :key, &visible/1)
        assert desired == expected(rows), "step #{step}"
        {inc, _} = Observer.reconcile(inc, desired, touched, frames())
        {full, _} = Observer.reconcile(full, desired, :all, frames())
        assert inc.tracked == full.tracked and inc.waiting == full.waiting, "step #{step}"
        {population, m, inc, full}
    end)
  end

  test "an unchanged row set touches nothing; a new key touches every id" do
    rows = rows([view(1, {0, 0}, 1.0), view(2, {1, 0}, 50.0)], 1)
    {m, desired, :all} = EntityMembership.update(%EntityMembership{}, rows, :a, &visible/1)
    assert Map.keys(desired) == [1]
    assert {^m, ^desired, []} = EntityMembership.update(m, rows, :a, &visible/1)
    assert {_, _, :all} = EntityMembership.update(m, rows, :b, &visible/1)
  end

  # A player who steps over a section's border is in no row until the section
  # it enters publishes (VMC-097l).
  describe "a player no row holds" do
    setup do
      player = %{view(1, {0, 0}, 1.0) | kind: :player}
      others = [view(2, {0, 0}, 2.0)]
      {m, _, :all} = update(%EntityMembership{}, [player | others], &visible/1)
      %{m: m, player: player, others: others}
    end

    test "stays as last seen, and is back without a gap", %{m: m, player: player} = c do
      {m, desired, _} = update(m, c.others, &visible/1)
      assert desired[1] == player
      there = %{player | chunk: {1, 0}, at: {3.0, 64.0, 0.5}}
      {m, desired, touched} = update(m, [there | c.others], &visible/1)
      assert desired[1] == there and 1 in touched
      assert m.held == %{}
    end

    test "is gone after three updates though no row changes", c do
      {_, seen} =
        Enum.reduce(1..5, {c.m, []}, fn _, {m, seen} ->
          {m, desired, touched} = update(m, c.others, &visible/1)
          {m, seen ++ [{is_map_key(desired, 1), 1 in touched}]}
        end)

      assert [{true, _}, {true, _}, {true, _}, {false, true}, {false, false}] = seen
    end

    test "is gone at once when it left or went out of sight; a mob always is", c do
      offline = &(visible(&1) and &1.entity_id != 1)
      assert {_, desired, touched} = update(c.m, c.others, offline)
      refute is_map_key(desired, 1)
      assert 1 in touched

      far = %{c.player | at: {50.0, 64.0, 0.5}}
      assert {%{held: held}, desired, _} = update(c.m, [far | c.others], &visible/1)
      assert held == %{} and not is_map_key(desired, 1)

      assert {_, desired, _} = update(c.m, [c.player], &visible/1)
      refute is_map_key(desired, 2)
    end
  end

  defp update(m, views, visible), do: EntityMembership.update(m, rows(views, 1), :key, visible)
end
