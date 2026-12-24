defmodule Valimc.Protocol.WaypointPackets do
  @moduledoc """
  The locator bar's packet (`ClientboundTrackedWaypointPacket`, VMC-097g): a
  waypoint named by an entity's UUID is tracked, updated or untracked. Where
  it is comes as `{:block, {x, y, z}}`, `{:chunk, {x, z}}` or `{:azimuth,
  radians}`, by how much the client may know.
  """
  alias Valimc.Protocol.{Packets, Wire}

  @default "minecraft:default"

  @doc "Show `uuid` with `icon` (`{style, colour}`, the colour RGB or nil) at `place`."
  def track(uuid, icon, place), do: packet(0, uuid, icon, place)
  def update(uuid, icon, place), do: packet(2, uuid, icon, place)
  def untrack(uuid), do: packet(1, uuid, {@default, nil}, :empty)

  # The UUID is the left of vanilla's either of a UUID and a name.
  defp packet(operation, <<_::128>> = uuid, {style, color}, place) do
    Packets.packet("waypoint", [
      <<operation, 1>>,
      uuid,
      Wire.string(style),
      if(color, do: <<1, color::24>>, else: <<0>>),
      place(place)
    ])
  end

  defp place(:empty), do: <<0>>
  defp place({:block, {x, y, z}}), do: [<<1>>, Wire.varint(x), Wire.varint(y), Wire.varint(z)]
  defp place({:chunk, {x, z}}), do: [<<2>>, Wire.varint(x), Wire.varint(z)]
  defp place({:azimuth, angle}), do: <<3, angle::float-32>>
end
