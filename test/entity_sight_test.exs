defmodule Valimc.EntitySightTest do
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Observer, Publication}
  alias Valimc.Session.EntitySight

  @west {:overworld, 0, 0}
  @east {:overworld, 1, 0}
  @size Valimc.Data.Grid.region_size()

  setup do
    sections = for key <- [@west, @east], into: %{}, do: {key, table()}
    %{sections: sections}
  end

  defp table do
    table = :ets.new(:sight, [:set, :public])
    :ok = Publication.init(table, make_ref())
    table
  end

  # A mob a type of which is seen two chunks away, its place its `x`.
  defp view(id, x, generation \\ 0, tracker \\ 1) do
    %{
      entity_id: id,
      kind: :mob,
      chunk: {Integer.floor_div(floor(x), 16), 0},
      at: {x, 64.0, 0.5},
      base: {x, 64.0, 0.5},
      velocity: {0.0, 0.0, 0.0},
      on_ground: true,
      ownership_generation: generation,
      tracker: tracker,
      range: 2,
      spawn: {1, <<id::32>>},
      metadata: nil
    }
  end

  defp player(id, x) do
    Map.merge(view(id, x), %{kind: :player, spectator: false, away: false, pid: self()})
  end

  defp me(x),
    do: %{id: 0, x: x, z: 0.5, view: {{0, 0}, 8}, spectator: false, reach: 128, scale: 100}

  # Publishes `views` as all that the section holds, writing the chunks that
  # changed.
  defp publish(table, views, tick \\ 1) do
    {epoch, _} = Publication.revision(table)
    chunks = Map.keys(Publication.index(table)) ++ Enum.map(views, & &1.chunk)

    rows =
      for chunk <- Enum.uniq(chunks),
          row =
            for(%{chunk: ^chunk} = v <- views, into: %{}, do: {v.entity_id, stamped(v, epoch)}),
          strip(row) != strip(Publication.views(table, chunk)),
          into: %{},
          do: {chunk, row}

    held = Map.new(views, &{&1.entity_id, stamped(&1, epoch)})
    before = for chunk <- chunks, {id, _} <- Publication.views(table, chunk), do: id
    seen = Map.merge(Map.new(before, &{&1, nil}), held)
    pass = %{views: seen, rows: rows, sources: [], sheets: [], frame: <<>>}
    :ok = Publication.publish(table, epoch, tick, pass)
  end

  defp stamped(view, epoch), do: Map.put(view, :epoch, epoch)
  defp strip(row), do: Map.new(row, fn {id, view} -> {id, Map.delete(view, :tick)} end)

  @chunks MapSet.new(-2..40, &{&1, 0})

  defp look(sight, c, me) do
    lookup = fn key -> {self(), nil, %{publication: c.sections[key]}} end
    EntitySight.look(sight, Map.keys(c.sections), @chunks, me, lookup)
  end

  defp seen(desired), do: desired |> Map.keys() |> Enum.sort()

  # What a look at everything anew sees.
  defp anew(c, me) do
    {_, desired, _} = look(%EntitySight{}, c, me)
    desired
  end

  defp frames, do: fn _, last -> {:ok, last || 0, []} end

  test "what changed keeps the sights and the observer as a look at everything does", c do
    :rand.seed(:exsss, {3, 5, 8})
    start = {%{}, me(0.5), %EntitySight{}, Observer.new(), Observer.new()}

    Enum.reduce(1..300, start, fn step, {population, me, sight, inc, full} ->
      population =
        Enum.reduce(1..:rand.uniform(6), population, fn _, acc ->
          id = :rand.uniform(80)
          x = :rand.uniform() * 60.0

          case :rand.uniform(10) do
            1 -> Map.delete(acc, id)
            2 -> Map.put(acc, id, {@west, view(id, x, 0, step)})
            # A handoff: the same entity in a second section.
            3 -> Map.put(acc, {:dup, id}, {@east, view(id, @size * 16 + 1.0, 1)})
            _ -> Map.put(acc, id, {@west, view(id, x)})
          end
        end)

      for {key, table} <- c.sections,
          do: publish(table, for({_, {^key, view}} <- population, do: view), step)

      me = if rem(step, 7) == 0, do: me(:rand.uniform() * 60.0), else: me
      {sight, desired, touched} = look(sight, c, me)
      assert desired == anew(c, me), "step #{step}"
      views = &EntitySight.views(sight, desired, &1)
      {inc, _} = Observer.reconcile(inc, desired, touched, frames(), views)
      {full, _} = Observer.reconcile(full, desired, :all, frames(), views)
      assert inc.tracked == full.tracked and inc.waiting == full.waiting, "step #{step}"
      {population, me, sight, inc, full}
    end)
  end

  test "who only moves touches nothing", c do
    publish(c.sections[@west], [view(1, 1.0), view(2, 50.0)])
    {sight, desired, _} = look(%EntitySight{}, c, me(0.5))
    assert seen(desired) == [1]
    assert {^sight, ^desired, []} = look(sight, c, me(0.5))
    publish(c.sections[@west], [view(1, 2.0), view(2, 50.0)])
    assert {sight, ^desired, []} = look(sight, c, me(0.5))
    assert {_, ^desired, []} = look(sight, c, me(3.5))
    # The observer comes near the other.
    assert {_, desired, [2]} = look(sight, c, me(30.5))
    assert seen(desired) == [1, 2]
  end

  test "another tracker, and another map in an item frame, is another sight", c do
    publish(c.sections[@west], [view(1, 1.0)])
    {sight, _, _} = look(%EntitySight{}, c, me(0.5))
    publish(c.sections[@west], [view(1, 1.0, 0, 2)])
    assert {sight, _, [1]} = look(sight, c, me(0.5))
    publish(c.sections[@west], [Map.put(view(1, 1.0, 0, 2), :framed, {7, []})])
    assert {sight, _, [1]} = look(sight, c, me(0.5))
    publish(c.sections[@west], [Map.put(view(1, 1.0, 0, 2), :framed, {8, []})])
    assert {_, _, [1]} = look(sight, c, me(0.5))
  end

  test "a spectator is shown to spectators, and to nobody through another's eyes", c do
    ghost = %{player(1, 1.0) | spectator: true}
    publish(c.sections[@west], [ghost])
    assert anew(c, me(0.5)) == %{}
    assert seen(anew(c, %{me(0.5) | spectator: true})) == [1]
    publish(c.sections[@west], [%{ghost | away: true}])
    assert anew(c, %{me(0.5) | spectator: true}) == %{}
    # Nobody sees itself.
    publish(c.sections[@west], [player(1, 1.0)])
    assert anew(c, %{me(0.5) | id: 1}) == %{}
  end

  test "a section whose table went holds nothing", c do
    publish(c.sections[@west], [view(1, 1.0)])
    {sight, _, _} = look(%EntitySight{}, c, me(0.5))
    :ets.delete(c.sections[@west])
    assert {sight, %{}, [1]} = look(sight, c, me(0.5))
    assert {_, %{}, []} = look(sight, c, me(0.5))
  end

  # A player who steps over a section's border is in no row until the section
  # it enters publishes (VMC-097l).
  describe "a player no row holds" do
    setup c do
      publish(c.sections[@west], [player(1, 1.0), view(2, 2.0)])
      {sight, desired, _} = look(%EntitySight{}, c, me(0.5))
      %{sight: sight, desired: desired}
    end

    test "stays as last seen, and is back without a gap", %{sight: sight} = c do
      publish(c.sections[@west], [view(2, 2.0)])
      {sight, desired, _} = look(sight, c, me(0.5))
      assert desired == c.desired
      publish(c.sections[@west], [player(1, 17.0), view(2, 2.0)])
      {sight, desired, touched} = look(sight, c, me(0.5))
      assert seen(desired) == [1, 2] and touched == [1]
      assert sight.held == %{}
    end

    test "is gone after three updates though no row changes", c do
      publish(c.sections[@west], [view(2, 2.0)])

      {_, seen} =
        Enum.reduce(1..5, {c.sight, []}, fn _, {sight, seen} ->
          {sight, desired, touched} = look(sight, c, me(0.5))
          {sight, seen ++ [{is_map_key(desired, 1), 1 in touched}]}
        end)

      assert [{true, _}, {true, _}, {true, _}, {false, true}, {false, false}] = seen
    end

    test "is gone at once when it left or went out of sight; a mob always is", c do
      publish(c.sections[@west], [view(2, 2.0)])
      {held, _, _} = look(c.sight, c, me(0.5))
      assert {_, desired, _} = look(EntitySight.forget(held, 1), c, me(0.5))
      refute is_map_key(desired, 1)

      publish(c.sections[@west], [player(1, 50.0), view(2, 2.0)])
      assert {%{held: held}, desired, [1]} = look(c.sight, c, me(0.5))
      assert held == %{} and not is_map_key(desired, 1)

      publish(c.sections[@west], [player(1, 1.0)])
      assert {_, desired, [2]} = look(c.sight, c, me(0.5))
      refute is_map_key(desired, 2)
    end
  end

  test "native code sees what the rules of an entity's place and of a player's say" do
    :rand.seed(:exsss, {7, 7, 7})

    for _ <- 1..200 do
      me = %{
        id: 3,
        x: :rand.uniform() * 400 - 200,
        z: :rand.uniform() * 400 - 200,
        view: {{:rand.uniform(20) - 10, :rand.uniform(20) - 10}, :rand.uniform(12)},
        spectator: :rand.uniform(2) == 1,
        scale: Enum.random([10, 100, 250])
      }

      me = Map.put(me, :reach, 16 * elem(me.view, 1))

      sights =
        for id <- 1..30 do
          {id, Enum.random([0, 1, 3, 5, 7]), Enum.random([0, 2, 5, 10, 32]),
           :rand.uniform() * 400 - 200, :rand.uniform() * 400 - 200}
        end

      packed =
        for {id, flags, range, x, z} <- sights, into: <<>> do
          <<id::32, flags, range::16, 9::64, x::float-64, z::float-64, -id::64, 5::32>>
        end

      expected =
        for {id, flags, range, x, z} <- sights,
            EntitySight.near?(me, x, z, range) and EntitySight.shown?(me, id, flags),
            into: <<>>,
            do: <<id::32, Bitwise.band(flags, 1), 9::64, -id::64, 5::32>>

      eyes = {me.id, me.x, me.z, me.spectator, elem(me.view, 0), elem(me.view, 1), me.scale}
      assert Valimc.Native.observer_seen(packed, eyes) == expected
    end
  end

  test "what native code finds gone and come of a chunk is what `--` does" do
    pack = fn records ->
      for {id, tracker} <- records,
          into: <<>>,
          do: <<id::32-signed, 1, 7::64, tracker::64-signed, 0::32>>
    end

    for _ <- 1..200 do
      draw = fn -> for id <- Enum.take_random(1..40, 25), do: {id, :rand.uniform(3)} end
      {old, new} = {draw.(), draw.()}

      assert Valimc.Native.observer_changed(pack.(old), pack.(new)) ==
               {pack.(old -- new), pack.(new -- old)}
    end
  end
end
