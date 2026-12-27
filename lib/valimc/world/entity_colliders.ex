defmodule Valimc.World.EntityColliders do
  @moduledoc "Bounded solid-entity observations for player physics, read from owner publications."
  alias Valimc.Data.{Box, Grid}
  alias Valimc.Entity.Publication
  alias Valimc.Physics.EntityCollisions
  alias Valimc.World.View

  @doc "Complete nearby solid boxes, including lids whose centres lie in the next chunk."
  def collect(%View{supplied: supplied}, _query, _subject) when supplied != nil, do: {:ok, []}

  def collect(%View{} = view, query, subject) do
    # A solid entity reaches at most two blocks from its centre (a happy
    # ghast): these include every chunk containing such a centre.
    with {:ok, _} <- EntityCollisions.collect(query, subject, []),
         {:ok, candidates} when candidates != %{} <- candidates(view, query),
         candidates =
           for(
             {id, {_, box}} <- Enum.sort(candidates),
             do: %{id: id, box: box, collidable: true, spectator: false, same_vehicle: false}
           ),
         {:ok, %{colliders: boxes}} <- EntityCollisions.collect(query, subject, candidates) do
      {:ok, Enum.map(boxes, & &1.box)}
    else
      {:ok, _none} -> {:ok, []}
      error -> error
    end
  end

  defp candidates(view, query) do
    rows =
      for chunk <- chunks(query),
          {{_, _, table}, _} <- [View.published(view, Grid.region_key(chunk))],
          {_, boxes} = Publication.colliders(table, chunk),
          boxes != %{},
          do: boxes

    Enum.reduce_while(rows, {:ok, %{}}, fn boxes, {:ok, found} ->
      result =
        Enum.reduce_while(boxes, {:ok, found}, fn {id, {hops, box}}, {:ok, found} ->
          found =
            if Box.intersects?(inflate(query, 1.0e-7), box) do
              Map.update(found, id, {hops, box}, fn {old_hops, _} = old ->
                if hops > old_hops, do: {hops, box}, else: old
              end)
            else
              found
            end

          if map_size(found) > 256,
            do: {:halt, {:error, :entity_query_limit}},
            else: {:cont, {:ok, found}}
        end)

      case result do
        {:ok, _} -> {:cont, result}
        {:error, _} -> {:halt, result}
      end
    end)
  end

  @doc "Nearby solid-box stamps invalidate a resting player's cached pose when a lid moves."
  def signature(player) do
    dimension = Map.get(player, :dimension, Valimc.World.Dimension.current())
    query = {player.x, player.y, player.z, player.x, player.y, player.z}

    stamps(chunks(query), dimension, nil, nil)
  end

  # Every player asks this several times a tick: neighbours share the look-up
  # of their section.
  defp stamps([], _dimension, _section, _table), do: []

  defp stamps([chunk | rest], dimension, section, table) do
    {section, table} =
      case Grid.region_key(chunk) do
        ^section -> {section, table}
        other -> {other, View.table(dimension, other)}
      end

    stamp = if table, do: Publication.collider_stamp(table, chunk)
    [{chunk, stamp} | stamps(rest, dimension, section, table)]
  end

  defp chunks({x0, _, z0, x1, _, z1}) do
    {cx0, cz0} = Grid.chunk_key(x0 - 2, z0 - 2)
    {cx1, cz1} = Grid.chunk_key(x1 + 2, z1 + 2)

    if cx0 == cx1 and cz0 == cz1,
      do: [{cx0, cz0}],
      else: for(cx <- cx0..cx1, cz <- cz0..cz1, do: {cx, cz})
  end

  defp inflate({x0, y0, z0, x1, y1, z1}, e), do: {x0 - e, y0 - e, z0 - e, x1 + e, y1 + e, z1 + e}
end
