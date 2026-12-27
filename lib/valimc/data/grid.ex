defmodule Valimc.Data.Grid do
  @moduledoc """
  The world's grid (VMC-077r): chunks of 16 × 16 columns, sections of
  `region_size/0` × `region_size/0` chunks that one group process owns
  (VMC-077j), and the build height every level fits in. Pure coordinate
  arithmetic shared by every layer; `Valimc.World` routes on it.

  A section's routing key is dimension-explicit, `{dimension, sx, sz}`: equal
  coordinates of two dimensions never meet, and a plain `{sx, sz}` is refused
  rather than taken for the overworld (finding C8).
  """
  import Bitwise, only: [>>>: 2]

  @levels [:overworld, :the_nether, :the_end]
  @region_shift 3
  @region_size Bitwise.bsl(1, @region_shift)
  @min_y -64
  @max_y 319

  @doc "The normal world preset's levels, in the order of their stored codes."
  def levels, do: @levels

  @doc "Chunks per section side."
  def region_size, do: @region_size

  @doc "The lowest and highest block of any level."
  def min_y, do: @min_y
  def max_y, do: @max_y

  @doc "The chunk `{cx, cz}` holding the block column at `x`, `z`."
  # (Shifts, which are single instructions: these run some ten thousand times a tick.)
  def chunk_key(x, z), do: {floor(x) >>> 4, floor(z) >>> 4}

  @doc "The chunks that hold a column from `{x0, z0}` to `{x1, z1}`, x outer: nearly always one."
  def chunk_keys(x0, z0, x1, z1) do
    {cx0, cz0} = first = chunk_key(x0, z0)
    {cx1, cz1} = last = chunk_key(x1, z1)
    if first == last, do: [first], else: columns(cx0, cz0, cx1, cz1, cz0)
  end

  defp columns(cx, _cz, cx1, _cz1, _cz0) when cx > cx1, do: []
  defp columns(cx, cz, cx1, cz1, cz0) when cz > cz1, do: columns(cx + 1, cz0, cx1, cz1, cz0)
  defp columns(cx, cz, cx1, cz1, cz0), do: [{cx, cz} | columns(cx, cz + 1, cx1, cz1, cz0)]

  @doc "The section coordinates `{sx, sz}` of a chunk (geometry, no dimension)."
  def region_key({cx, cz}), do: {cx >>> @region_shift, cz >>> @region_shift}

  @doc """
  The routing key of the section of `dimension` that holds chunk `chunk`, or
  whose coordinates are `{sx, sz}` (`at: :section`).
  """
  def section(dimension, chunk, at \\ :chunk)
  def section(dimension, chunk, :chunk), do: section(dimension, region_key(chunk), :section)

  def section(dimension, {sx, sz}, :section) when is_atom(dimension),
    do: {dimension, sx, sz}

  @doc "Whether `key` is a section's routing key."
  def section?({dimension, sx, sz}),
    do: dimension in @levels and is_integer(sx) and is_integer(sz)

  def section?(_), do: false

  @doc "A section key's dimension and coordinates: `{dimension, {sx, sz}}`."
  def split_section({dimension, sx, sz}), do: {dimension, {sx, sz}}
end
