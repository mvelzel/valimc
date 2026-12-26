defmodule Valimc.Entity.Sheet do
  @moduledoc """
  Where a chunk's native mobs are and what an observer spawns each with
  (`valimc_core::tracker::Followed`): one binary a chunk, which their section
  writes each time something in it changed. The views and rows of a native
  mob (`Valimc.Entity.Tracking`) are written again only when something other
  than its motion changed, and are read over its entry here.
  """
  alias Valimc.Data.Grid
  alias Valimc.Entity.NativeBody
  alias Valimc.Protocol.Packets

  @add_entity elem(Packets.packet("add_entity", <<>>), 0)

  @doc "Mob `id`'s entry in the binary `sheet`, or nil."
  def find(<<id::32-signed, size::16, entry::binary-size(size), _::binary>>, id), do: entry

  def find(<<_::32, size::16, _::binary-size(size), rest::binary>>, id), do: find(rest, id)
  def find(<<>>, _id), do: nil

  @doc """
  What observers read of a mob (its row view) as of its `entry`. A row whose
  box is not its size around its place (`size` nil) is written as it moves.
  """
  def row(
        row,
        <<x::float, y::float, z::float, vx::float, vy::float, vz::float, yaw::float, pitch::float,
          _head::float, bx::float, by::float, bz::float, ground, tracker::64-signed,
          spawn::binary>>
      ) do
    box =
      case row.size do
        {w, h} -> {x - w / 2, y, z - w / 2, x + w / 2, y + h, z + w / 2}
        nil -> row.box
      end

    %{
      row
      | at: {x, y, z},
        velocity: {vx, vy, vz},
        on_ground: ground == 1,
        yaw: yaw,
        pitch: pitch,
        box: box,
        base: {bx, by, bz},
        tracker: tracker,
        spawn: {@add_entity, :binary.copy(spawn)}
    }
  end

  @doc "A mob's view in its owner's store as of its `entry`."
  def view(
        %{body: %NativeBody{} = body} = view,
        <<x::float, y::float, z::float, vx::float, vy::float, vz::float, yaw::float, pitch::float,
          head::float, _base::binary-size(24), ground, _::binary>>
      ) do
    turned = %{
      velocity: {vx, vy, vz},
      on_ground: ground == 1,
      yaw: yaw,
      pitch: pitch,
      head_yaw: head
    }

    view
    |> Map.merge(turned)
    |> Map.merge(%{at: {x, y, z}, chunk: Grid.chunk_key(x, z), body: Map.merge(body, turned)})
  end
end
