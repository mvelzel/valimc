defmodule Valimc.Protocol.EditBook do
  @moduledoc """
  What a player writes in a book (`edit_book`, VMC-051b): the inventory slot
  it lies in, its pages and, when it signs the book, a title. At most 100 pages
  of 1,024 characters and a title of 32, in UTF-16 units; malformed text reads
  as Java reads it.
  """
  alias Valimc.Protocol.Wire

  @pages 100
  @page 1024
  @title 32
  # A slot, a count and the longest pages and title with their lengths.
  @max_bytes 5 + 5 + @pages * (5 + 3 * @page) + 1 + 5 + 3 * @title

  def decode(bytes) when byte_size(bytes) <= @max_bytes do
    {slot, rest} = Wire.take_varint(bytes)
    {count, rest} = Wire.take_varint(rest)

    if count <= @pages do
      {pages, rest} =
        Enum.map_reduce(1..count//1, rest, fn _, rest -> Wire.take_text(rest, @page) end)

      case title(rest) do
        {title, <<>>} -> {:ok, %{slot: slot, pages: pages, title: title}}
        _ -> {:error, :invalid_edit_book}
      end
    else
      {:error, :invalid_edit_book}
    end
  rescue
    ArgumentError -> {:error, :invalid_edit_book}
  end

  def decode(_), do: {:error, :invalid_edit_book}

  defp title(<<0, rest::binary>>), do: {nil, rest}
  defp title(<<_, rest::binary>>), do: Wire.take_text(rest, @title)
  defp title(<<>>), do: :error
end
