defmodule Valimc.Blocks.SlotHit do
  @moduledoc """
  Which slot of a block a click hits (`SelectableSlotContainer.getHitSlot`,
  VMC-032c6b): only a click on the block's front face counts; the face is
  cut into `rows` × `columns` sections, counted left to right and top to
  bottom as the front faces the player. Chiseled bookshelves have two rows
  of three, shelves one row of three.
  """
  alias Valimc.Data.Float32

  # `Direction` ordinals, as a click's face carries them.
  @faces %{"north" => 2, "south" => 3, "west" => 4, "east" => 5}

  @doc """
  The slot a click on `face` (0..5) at `cursor` (the click's position in
  the block, floats) hits on a block facing `facing` ("north" ...), or nil.
  """
  def slot(face, {cx, cy, cz}, facing, rows, columns)
      when is_integer(face) and is_number(cx) and is_number(cy) and is_number(cz) do
    if Map.get(@faces, facing) == face do
      u =
        case face do
          2 -> Float32.round(1.0 - cx)
          3 -> Float32.round(cx)
          4 -> Float32.round(cz)
          5 -> Float32.round(1.0 - cz)
        end

      row = section(Float32.round(1.0 - Float32.round(cy)), rows)
      column = section(u, columns)
      column + row * columns
    end
  end

  def slot(_face, _cursor, _facing, _rows, _columns), do: nil

  # `getSection`: the pixel the coordinate falls on, in float arithmetic.
  defp section(coordinate, sections) do
    pixel = Float32.round(coordinate * 16.0)
    size = Float32.round(16.0 / sections)
    pixel |> Kernel./(size) |> Float32.round() |> floor() |> max(0) |> min(sections - 1)
  end
end
