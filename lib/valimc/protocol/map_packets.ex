defmodule Valimc.Protocol.MapPackets do
  @moduledoc """
  What a map shows a client (`ClientboundMapItemDataPacket`, VMC-051d1): its
  scale and lock, its marks when they changed, and a rectangle of its colours.
  """
  alias Valimc.Data.BuiltinRegistries
  alias Valimc.Protocol.{Packets, Wire}

  @doc """
  `marks` is a list of `{type, x, y, rotation, name}` (`name` an encoded text
  or nil) or nil for no news; `patch` is `{x, y, width, height, colours}`, row
  by row, or nil.
  """
  def update(id, scale, locked, marks, patch) do
    Packets.packet("map_item_data", [
      Wire.varint(id),
      <<scale, if(locked, do: 1, else: 0)>>,
      marks(marks),
      patch(patch)
    ])
  end

  defp marks(nil), do: <<0>>

  defp marks(marks) do
    [<<1>>, Wire.varint(length(marks)) | Enum.map(marks, &mark/1)]
  end

  defp mark({type, x, y, rotation, name}) do
    [
      Wire.varint(BuiltinRegistries.id("minecraft:map_decoration_type", type)),
      <<x::8, y::8, rotation::8>>,
      if(name, do: [<<1>>, name], else: <<0>>)
    ]
  end

  defp patch(nil), do: <<0>>

  defp patch({x, y, width, height, colours}),
    do: [<<width, height, x, y>>, Wire.varint(byte_size(colours)), colours]
end
