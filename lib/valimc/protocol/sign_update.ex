defmodule Valimc.Protocol.SignUpdate do
  @moduledoc """
  The sign editor's text (`sign_update`, VMC-051a): the sign, the side and its
  four lines of at most 384 characters, without formatting codes
  (`ChatFormatting.stripFormatting`), as the server reads them.
  """
  alias Valimc.Protocol.Wire

  @line 384
  # A position, four full lines with their lengths and a side.
  @max_bytes 8 + 4 * (2 + 3 * @line) + 5

  def decode(<<x::signed-26, z::signed-26, y::signed-12, rest::binary>> = bytes)
      when byte_size(bytes) <= @max_bytes do
    {lines, rest} = Enum.map_reduce(1..4, rest, fn _, rest -> Wire.take_text(rest, @line) end)

    case Wire.take_varint(rest) do
      {side, <<>>} ->
        {:ok,
         %{
           position: {x, y, z},
           # An unknown side reads as the first one.
           side: if(side == 1, do: :front, else: :back),
           lines: Enum.map(lines, &strip/1)
         }}

      _ ->
        {:error, :invalid_sign_update}
    end
  rescue
    ArgumentError -> {:error, :invalid_sign_update}
  end

  def decode(_), do: {:error, :invalid_sign_update}

  defp strip(line), do: String.replace(line, ~r/§[0-9A-FK-ORa-fk-or]/u, "")
end
