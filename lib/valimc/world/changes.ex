defmodule Valimc.World.Changes do
  @moduledoc """
  Where a group's blocks changed since its players last ticked, for the
  players it hosts (VMC-057b): the pose of one who stands there is sampled
  again. Groups keep nine chunks apart, so what changes beside a player changes
  in its own.
  """
  import Bitwise

  @key {__MODULE__, :columns}
  # A block this near a player may touch it, or keep the rain off it.
  @near 4

  @doc "Blocks changed at `positions`."
  def note(positions) do
    Process.put(
      @key,
      Enum.reduce(positions, Process.get(@key, %{}), fn {x, _, z}, columns ->
        Map.put(columns, {x >>> 3, z >>> 3}, true)
      end)
    )
  end

  @doc "Whether blocks changed around `{x, z}`."
  def beside?(x, z) do
    case Process.get(@key, %{}) do
      columns when columns == %{} ->
        false

      columns ->
        xs = uniq(floor(x - @near) >>> 3, floor(x + @near) >>> 3)
        zs = uniq(floor(z - @near) >>> 3, floor(z + @near) >>> 3)
        Enum.any?(xs, fn cx -> Enum.any?(zs, &is_map_key(columns, {cx, &1})) end)
    end
  end

  @doc "Every player has looked."
  def seen, do: Process.delete(@key)

  defp uniq(same, same), do: [same]
  defp uniq(a, b), do: [a, b]
end
