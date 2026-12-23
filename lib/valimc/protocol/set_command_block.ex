defmodule Valimc.Protocol.SetCommandBlock do
  @moduledoc """
  What a command block's screen sends (`set_command_block`, VMC-053r2): the
  block, its command of at most 32,767 characters, its mode and three flags.
  """
  alias Valimc.Protocol.Wire

  @command 32_767
  @max_bytes 8 + 3 + 3 * @command + 5 + 1
  @modes {:sequence, :auto, :redstone}

  def decode(<<x::signed-26, z::signed-26, y::signed-12, rest::binary>> = bytes)
      when byte_size(bytes) <= @max_bytes do
    {command, rest} = Wire.take_text(rest, @command)

    case Wire.take_varint(rest) do
      {mode, <<_::5, auto::1, conditional::1, track::1>>} when mode in 0..2 ->
        {:ok,
         %{
           position: {x, y, z},
           command: command,
           mode: elem(@modes, mode),
           track: track == 1,
           conditional: conditional == 1,
           auto: auto == 1
         }}

      _ ->
        {:error, :invalid_command_block}
    end
  rescue
    ArgumentError -> {:error, :invalid_command_block}
  end

  def decode(_), do: {:error, :invalid_command_block}
end
