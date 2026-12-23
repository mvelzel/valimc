defmodule Valimc.Entity.View do
  @moduledoc """
  The view every entity kind publishes (VMC-067, VMC-077h): identity, chunk,
  position and motion as values, and the encoded metadata packet. Kinds add
  their own fields (an item's stack hints, an orb's value). The owner's tracker
  (`Valimc.Entity.Tracking`) adds what observers send at publication: the
  spawn packet at the position clients were last sent, and that position.
  """
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Body, Hanging}
  alias Valimc.Protocol.{EntityPackets, Wire}

  defdelegate id, to: Valimc.Entity.Ids, as: :next
  defdelegate valid_id?(id), to: Valimc.Entity.Ids, as: :valid?

  @doc """
  A new view of `kind` (`:item`, `:orb`, `:mob` or `:object`). `entity` holds `entity_id`, `uuid`,
  `x`, `y`, `z` and optionally `velocity`/`on_ground`; `metadata` is the kind's
  encoded metadata packet.
  """
  def new(kind, entity, metadata, epoch, ownership_generation \\ 0) do
    %{entity_id: id, uuid: uuid, x: x, y: y, z: z} = entity

    %{
      kind: kind,
      entity_id: id,
      uuid: uuid,
      epoch: epoch,
      ownership_generation: ownership_generation,
      metadata_revision: 1,
      chunk: Grid.chunk_key(x, z),
      at: {x, y, z},
      velocity: Map.get(entity, :velocity, {0.0, 0.0, 0.0}),
      on_ground: Map.get(entity, :on_ground, false),
      metadata: metadata
    }
  end

  @hangings Hanging.types()

  @doc """
  The spawn packet of `view` at `at` moving at `velocity`; what hangs is
  spawned at its cell, and a client puts it on the wall from there.
  """
  def spawn(%{body: %Body{type: type} = body} = view, _at, velocity) when type in @hangings,
    do: spawn_at(view, Hanging.spawn_position(body), velocity)

  def spawn(view, at, velocity), do: spawn_at(view, at, velocity)

  defp spawn_at(view, {x, y, z}, velocity) do
    entity = %{entity_id: view.entity_id, uuid: view.uuid, x: x, y: y, z: z, velocity: velocity}

    packet(
      case view.kind do
        :item ->
          EntityPackets.spawn_item(entity)

        :orb ->
          EntityPackets.spawn_experience_orb(entity)

        # A body (VMC-043a) faces its rotation.
        _ ->
          entity
          |> Map.merge(Map.take(view, [:yaw, :pitch, :head_yaw]))
          |> Map.put(:data, Valimc.Entity.Body.spawn_data(view.body))
          |> EntityPackets.spawn(view.type)
      end
    )
  end

  def packet_bytes({id, payload}), do: byte_size(Wire.varint(id)) + byte_size(payload)

  def packet({id, body}), do: {id, IO.iodata_to_binary(body)}
end
