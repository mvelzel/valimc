defmodule Valimc.Commands.EntityData do
  @moduledoc """
  The compounds and scoreboard tags of the entities commands select
  (VMC-053q1). Every read and write is a call to the group that owns the
  entity, or to its session for a player; `read/1` asks each owner once.
  """
  alias Valimc.Commands.{DisplayText, Remote}
  alias Valimc.Data.Grid
  alias Valimc.Text.Error
  alias Valimc.World
  alias Valimc.World.Region

  # A group plans its entities' moves for a few milliseconds at a time.
  @tries 100

  @doc """
  What `fun` answers for the owner of `section`, asked again while the group
  is busy or changes hands.
  """
  def owned(section, fun, tries \\ @tries) do
    with {:ok, owner} <- World.existing_owner(section) do
      case fun.(owner) do
        {:error, {:retry, _}} when tries > 0 -> wait(section, fun, tries)
        {:retry, _} when tries > 0 -> wait(section, fun, tries)
        answer -> answer
      end
    end
  end

  defp wait(section, fun, tries) do
    Process.sleep(5)
    owned(section, fun, tries - 1)
  end

  @doc "Takes the bodies among `entities` out of the world, without a death (`Entity.discard`)."
  def discard(entities) do
    entities
    |> Enum.filter(&body?/1)
    |> Enum.group_by(& &1.section, & &1.uuid)
    |> Enum.each(fn {section, uuids} ->
      owned(section, &Region.discard_entities(&1, uuids))
    end)
  end

  @doc "`{entity, compound}` of each of `entities` still there, in order."
  def read(entities) do
    bodies =
      entities
      |> Enum.filter(&body?/1)
      |> Enum.group_by(& &1.section, & &1.uuid)
      |> Enum.reduce(%{}, fn {section, uuids}, found ->
        with {:ok, data} <- owned(section, &Region.entity_data(&1, uuids)),
             do: Map.merge(found, data),
             else: (_ -> found)
      end)

    players =
      entities
      |> Enum.reject(&body?/1)
      |> Remote.run_all(fn _ -> :read_data end)
      |> Map.new(fn {player, reply} -> {player.uuid, reply} end)

    for entity <- entities,
        %{} = fields <- [Map.get(if(body?(entity), do: bodies, else: players), entity.uuid)],
        do: {entity, {:compound, fields}}
  end

  @doc "What the lightning bolt `entity` did so far (`Region.lightning/2`), or nil."
  def lightning(%{kind: :body} = entity) do
    with {:ok, did} <- owned(entity.section, &Region.lightning(&1, entity.uuid)),
         do: did,
         else: (_ -> nil)
  end

  def lightning(_entity), do: nil

  @doc "The compound of `entity`."
  def read!(entity) do
    case read([entity]) do
      [{_, tag}] -> tag
      [] -> Error.fail!("argument.entity.notfound.entity")
    end
  end

  @doc """
  Loads the changed compound `tag` of `entity` (`EntityDataAccessor.setData`),
  which read as `old`: its team is joined, its place moved to; a player
  refuses.
  """
  def write!(%{kind: :body} = entity, {:compound, old}, {:compound, fields}) do
    fields = DisplayText.loaded(entity, old, fields)

    with {:ok, position} <-
           owned(entity.section, &Region.put_entity_data(&1, entity.uuid, old, fields)) do
      join(entity.uuid, fields["Team"])
      if position, do: move(entity, position, fields["Rotation"])
      :ok
    else
      _ -> Error.fail!("argument.entity.notfound.entity")
    end
  end

  def write!(_player, _old, _tag), do: Error.fail!("commands.data.entity.invalid")

  defp move(entity, position, rotation) do
    turned =
      case rotation do
        {:list, {:float, [<<yaw::float-32>>, <<pitch::float-32>>]}} -> {yaw, pitch}
        _ -> {0.0, 0.0}
      end

    relocate(entity, position, turned)
  end

  @doc """
  Moves the body `entity` to `position`, facing `rotation` or as it did (nil).
  In another section it is there, and gone from its own, when this returns, so
  that the next command finds it once: `:ok` or an error. `kept` is as in
  `Store.teleport_step/6`.
  """
  def relocate(entity, {x, _, z} = position, rotation, kept \\ nil) do
    move = &Region.move_entity(&1, entity.uuid, position, rotation, kept)

    with :ok <- owned(entity.section, move) do
      to = Grid.section(entity.dimension, Grid.chunk_key(x, z))
      if to != entity.section, do: arrived(entity, to, @tries)
      :ok
    end
  end

  @doc "Turns an entity that is at `{x, y, z}`; a mob keeps that look for its next tick."
  def turn(entity, {x, _, z}, rotation) do
    Grid.section(entity.dimension, Grid.chunk_key(x, z))
    |> owned(&Region.move_entity(&1, entity.uuid, nil, rotation))
  end

  defp arrived(_entity, _to, 0), do: :ok

  defp arrived(entity, to, tries) do
    there? = fn section ->
      Enum.any?(World.section_entities(section), &(&1.uuid == entity.uuid))
    end

    if not there?.(to) or there?.(entity.section) do
      Process.sleep(5)
      arrived(entity, to, tries - 1)
    end
  end

  @doc "A team an entity's data names (`Entity.load`); one that is not there takes nobody."
  def join(uuid, {:string, team}),
    do: World.Scoreboard.run(:join_team, [team, [Valimc.Data.UUID.to_string(uuid)]])

  def join(_uuid, _none), do: :ok

  @doc "`{:add, tag}` or `{:remove, tag}` on `entities`: those it changed."
  def tag(entities, action) do
    changed =
      entities
      |> Enum.filter(&body?/1)
      |> Enum.group_by(& &1.section, & &1.uuid)
      |> Enum.flat_map(fn {section, uuids} ->
        with {:ok, changed} <- owned(section, &Region.tag_entities(&1, uuids, action)),
             do: changed,
             else: (_ -> [])
      end)

    players =
      for {player, true} <-
            entities |> Enum.reject(&body?/1) |> Remote.run_all(fn _ -> {:tag, action} end),
          do: player.uuid

    changed = MapSet.new(changed ++ players)
    Enum.filter(entities, &(&1.uuid in changed))
  end

  defp body?(entity), do: match?(%{kind: :body}, entity)
end
