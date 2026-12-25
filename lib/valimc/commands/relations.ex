defmodule Valimc.Commands.Relations do
  @moduledoc """
  `/execute on` (VMC-053q3): the entities another one names, within its
  dimension. Who rides, leads, hunts or hurt an entity is in the published
  views and player rows, read once for all sources of a step; whom it belongs
  to (`owner`) or came from (`origin`) is in its compound, asked of its owner.
  """
  alias Valimc.Commands.{EntityData, Source, Targets}
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.Boat
  alias Valimc.Protocol.Registries
  alias Valimc.World

  # `OwnableEntity`s, and the names of a `TraceableEntity`'s owner.
  @ownable ~w(minecraft:cat minecraft:wolf)
  @origins ~w(Owner owner Thrower)

  @doc "`sources` running on as the `relation` of the entity each runs as; one without is dropped."
  def follow(relation, sources) do
    sources = Enum.filter(sources, &Source.entity/1)
    index = index(sources |> Enum.map(&dimension(Source.entity(&1))) |> Enum.uniq())
    fields = Map.merge(fields(relation, sources), touched(relation, sources))
    index = Map.put(index, :fields, fields)

    for source <- sources,
        entity = Source.entity(source),
        uuid <- related(relation, index.entities[entity.uuid], index),
        found = index.entities[uuid],
        dimension(found) == dimension(entity),
        do: Source.with_entity(source, found.row)
  end

  @doc "The entity that `entity` rides, or nil."
  def vehicle(source, entity) do
    case follow("vehicle", [Source.with_entity(source, entity)]) do
      [riding] -> Source.entity(riding)
      [] -> nil
    end
  end

  # Every entity of `dimensions` by uuid, and uuids by network id.
  defp index(dimensions) do
    bodies =
      for dimension <- dimensions, {section, view} <- World.entities(dimension) do
        {view.uuid, %{row: Targets.body(section, view), view: view}}
      end

    players = for row <- Targets.online(), do: {row.uuid, %{row: row, view: nil}}
    entities = Map.new(bodies ++ players)
    %{entities: entities, ids: Map.new(entities, fn {uuid, e} -> {e.row.entity_id, uuid} end)}
  end

  defp dimension(%{row: row}), do: dimension(row)
  defp dimension(row), do: Map.get(row, :dimension, :overworld)

  # The compounds the relation is read from, by uuid.
  defp fields(relation, sources) when relation in ["owner", "origin"] do
    for {entity, {:compound, fields}} <-
          sources |> Enum.map(&Source.entity/1) |> Enum.uniq_by(& &1.uuid) |> EntityData.read(),
        into: %{},
        do: {entity.uuid, fields}
  end

  defp fields("attacker", sources) do
    players = for s <- sources, s.player, uniq: true, do: s.player

    for {player, {:compound, fields}} <- EntityData.read(players),
        into: %{},
        do: {player.uuid, fields}
  end

  defp fields(_relation, _sources), do: %{}

  # Who attacked or used an interaction last (`Interaction.getLastAttacker`,
  # `getTarget`, VMC-051c3).
  defp touched(relation, sources) when relation in ["attacker", "target"] do
    for(s <- sources, %{type: "minecraft:interaction"} = entity <- [s.entity], do: entity)
    |> Enum.uniq_by(& &1.uuid)
    |> EntityData.read()
    |> Map.new(fn {entity, {:compound, fields}} -> {entity.uuid, fields} end)
  end

  defp touched(_relation, _sources), do: %{}

  defp related(_relation, nil, _index), do: []

  defp related("passengers", entity, index), do: riders(entity, index)

  defp related("vehicle", %{row: %{pid: pid}}, _index), do: List.wrap(Targets.vehicle(pid))
  # A boat's minecart.
  defp related("vehicle", %{view: %{body: %{mount: {uuid, _}}}}, _index), do: [uuid]
  defp related("vehicle", %{view: view}, index), do: by_id(shown(view, 5), index)

  defp related("controller", entity, index) do
    with [first | _] <- riders(entity, index),
         %{row: rider} <- index.entities[first],
         true <- controls?(entity, rider),
         do: [first],
         else: (_ -> [])
  end

  defp related("leasher", %{view: view}, index), do: by_id(shown(view, 3), index)

  defp related("target", %{row: %{type: "minecraft:interaction", uuid: uuid}}, index),
    do: touch(index, uuid, "interaction")

  defp related("attacker", %{row: %{type: "minecraft:interaction", uuid: uuid}}, index),
    do: touch(index, uuid, "attack")

  defp related("target", %{view: %{body: %{target: {_, uuid}}}}, _index), do: [uuid]
  defp related("attacker", %{view: %{body: %{attacker: <<_::128>> = uuid}}}, _index), do: [uuid]

  defp related("attacker", %{row: %{pid: _} = row}, index),
    do: named(index.fields[row.uuid], ["last_hurt_by_mob"])

  defp related("owner", %{row: %{type: type, uuid: uuid}}, index) when type in @ownable,
    do: named(index.fields[uuid], ["Owner"])

  defp related("origin", %{row: %{kind: :body, type: type, uuid: uuid}}, index)
       when type not in @ownable,
       do: named(index.fields[uuid], @origins)

  defp related(_relation, _entity, _index), do: []

  # Only a player of its world is one still.
  defp touch(index, uuid, name) do
    with {:compound, touch} <- index.fields[uuid][name],
         [player] <- named(touch, ["player"]),
         %{row: %{pid: _}} <- index.entities[player],
         do: [player],
         else: (_ -> [])
  end

  defp named(nil, _names), do: []

  defp named(fields, names) do
    Enum.find_value(names, [], fn name ->
      with {:int_array, <<uuid::binary-16>>} <- fields[name], do: [uuid], else: (_ -> nil)
    end)
  end

  defp riders(%{view: %{body: %{passengers: riders}}}, _index) when is_list(riders),
    do: Enum.map(riders, &elem(&1, 0))

  defp riders(%{view: view}, index), do: Enum.flat_map(shown(view, 4) || [], &by_id(&1, index))

  # A field of what observers are shown of a native mob (`NativeBody.shown`).
  defp shown(%{body: %{shown: shown}}, field) when is_tuple(shown) and tuple_size(shown) == 6,
    do: elem(shown, field)

  defp shown(_view, _field), do: nil

  defp by_id(nil, _index), do: []
  defp by_id(id, index), do: List.wrap(index.ids[id])

  # `getControllingPassenger`: a boat's any living one, a mob's a mob that
  # steers (`canControlVehicle`) unless the vehicle has no mind.
  defp controls?(%{row: %{type: vehicle}, view: view}, rider) do
    type = Map.get(rider, :type)

    cond do
      Boat.boat?(vehicle) -> type == nil or EntityTypes.living?(type)
      # A minecart and a cushion have no controller.
      not is_map_key(view.body, :no_ai) -> false
      type == nil or view.body.no_ai -> false
      true -> EntityTypes.id(type) not in non_controlling()
    end
  end

  defp non_controlling,
    do: Registries.tag("minecraft:entity_type", "minecraft:non_controlling_rider") || []
end
