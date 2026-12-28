defmodule Valimc.World.Section.Fleet do
  @moduledoc """
  The sections of a group that hold a vehicle or a body others stand against,
  and for each section those of them around it: every section asks for its own
  several times a tick, and few come or go.
  """

  defstruct held: MapSet.new(), near: %{}

  @doc "The fleet with section `key` in it, or not."
  def mark(%__MODULE__{held: held, near: near} = fleet, {x, z} = key, in?) do
    if MapSet.member?(held, key) == in? do
      fleet
    else
      around = for dx <- -1..1, dz <- -1..1, {dx, dz} != {0, 0}, do: {x + dx, z + dz}

      if in? do
        %__MODULE__{
          held: MapSet.put(held, key),
          near:
            Enum.reduce(around, near, &Map.update(&2, &1, [key], fn keys -> add(keys, key) end))
        }
      else
        %__MODULE__{
          held: MapSet.delete(held, key),
          near: Enum.reduce(around, near, &drop(&2, &1, key))
        }
      end
    end
  end

  @doc "Those of the eight sections around `key` that are in it, in order."
  def around(%__MODULE__{near: near}, key), do: Map.get(near, key, [])

  defp add(keys, key), do: :lists.umerge([key], keys)

  defp drop(near, at, key) do
    case List.delete(Map.fetch!(near, at), key) do
      [] -> Map.delete(near, at)
      keys -> Map.put(near, at, keys)
    end
  end
end
