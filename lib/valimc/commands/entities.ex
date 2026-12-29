defmodule Valimc.Commands.Entities do
  @moduledoc """
  Commands over bodies, the entities beyond players (VMC-043a; dropped items
  and experience orbs too, VMC-043a1): `/summon` of a modelled type, and what
  `/kill` and `/teleport` do to the bodies they select. Each body changes
  through the group owning its section; selection reads published views
  (`Commands.Targets`).
  """
  alias Valimc.Commands.{DisplayText, EntityData, Feedback, Players, Source, Targets}
  alias Valimc.Data.{EntityTypes, Grid}
  alias Valimc.Entity.{Creation, Tags}
  alias Valimc.Protocol.{ItemData, ItemStack}
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World
  alias Valimc.World.Region

  @doc "`/summon <entity> [<pos>] [<nbt>]` (`SummonCommand`) for modelled types."
  def summon(%{"entity" => type} = arguments, source) do
    entity = create!(source, type, position(arguments, source), fields(arguments["nbt"]))
    name = Source.display_name(entity)
    Feedback.success(source, Text.translatable("commands.summon.success", [name]))
    1
  end

  @doc """
  Makes an entity of `type` at `position` in the source's dimension
  (`SummonCommand.createEntity`), with the entity data `fields`, or finishing
  its spawn without (nil): the entity, as `Commands.Targets` gives it.
  """
  def create!(source, type, {x, _, z} = position, fields) do
    unless EntityTypes.fetch(type).summonable, do: Error.fail!("entity.not_summonable", [type])
    unless Players.spawnable?(position), do: Error.fail!("commands.summon.invalidPosition")

    {difficulty, _} = World.Clock.difficulty()

    unless Creation.allowed?(type, difficulty.level),
      do: Error.fail!("commands.summon.failed.peaceful")

    fields = DisplayText.summoned(fields, type, source.dimension, position)

    made =
      case Creation.summoned(type, fields, position) do
        {:ok, made} ->
          made

        {:error, {:unmodelled_type, type}} ->
          Error.refuse!("Summoning #{type} is not supported yet")
      end

    # An identity its data gave may be somebody's.
    if fields && Enum.any?(made, &there?(source, elem(&1, 0).uuid)),
      do: Error.fail!("commands.summon.failed.uuid")

    section = Grid.section(source.dimension, Grid.chunk_key(x, z))

    with {:ok, _} <- World.owner(section),
         :ok <-
           EntityData.owned(section, &Region.add_entities(&1, for({r, _} <- made, do: r))) do
      # A team that does not exist takes nobody.
      for {record, team} <- made, do: EntityData.join(record.uuid, team)
      entity(made, type, section, position)
    else
      _ -> Error.fail!("commands.summon.failed")
    end
  end

  # What was made; an item of nothing is gone already.
  defp entity(made, type, section, {x, y, z}) do
    {uuid, record} =
      case made do
        [{record, _} | _] -> {record.uuid, record}
        [] -> {:crypto.strong_rand_bytes(16), %{stack: %ItemStack{item_id: 0, count: 0}}}
      end

    here = %{kind: :body, section: section, uuid: uuid}

    with nil <- if(made != [], do: Targets.live(here)) do
      facts = EntityTypes.fetch(type)
      display = title(record, type)

      Map.merge(here, %{
        type: type,
        entity_id: nil,
        dimension: elem(section, 0),
        x: x,
        y: y,
        z: z,
        yaw: 0.0,
        pitch: 0.0,
        alive: made != [],
        tags: [],
        width: facts.width,
        height: facts.height,
        eye_height: facts.eye_height,
        display: display,
        name: Text.Render.string(display)
      })
    end
  end

  defp fields({:compound, fields}), do: fields
  defp fields(nil), do: nil

  defp there?(source, uuid) do
    case Targets.by_id(source, uuid) do
      nil -> false
      entity -> entity.dimension == source.dimension
    end
  end

  defp title(%{custom_name: name}, _type) when name != nil, do: Text.compound(name)

  defp title(%{data: data}, "minecraft:falling_block"), do: Targets.falling(data.block_state)

  defp title(record, type) do
    case Tags.fields(record[:preserved]) do
      %{"CustomName" => name} -> Text.compound(name)
      _ -> if record[:stack], do: ItemData.item_name(record.stack), else: named(type)
    end
  end

  defp named(type), do: Text.translatable(EntityTypes.fetch(type).description)

  defp position(%{"pos" => coordinates}, source), do: Source.position(source, coordinates)
  defp position(_arguments, source), do: source.position

  @doc "Whether a selected target is a body."
  def body?(target), do: match?(%{kind: :body}, target)

  @doc """
  `/kill` of `bodies`: `[{body, 1}]` for each its section's owner killed (a
  mob starts dying, any other body is removed); one whose owner is gone
  counts nothing.
  """
  def kill(bodies) do
    bodies
    |> Enum.group_by(& &1.section)
    |> Enum.flat_map(fn {section, targets} ->
      with {:ok, owner} <- World.existing_owner(section),
           {:ok, _} <- Region.kill_entities(owner, Enum.map(targets, & &1.uuid)) do
        Enum.map(targets, &{&1, 1})
      else
        _ -> []
      end
    end)
  end

  @doc """
  `/effect` on `bodies` (`{:add, id, [rung]}`, `{:remove, id}` or
  `:clear`): `[{body, true | false}]`, whether each changed.
  """
  def effect(bodies, action) do
    action =
      case action do
        {:add, id, [rung]} -> {:add, id, rung}
        :clear -> {:clear}
        other -> other
      end

    bodies
    |> Enum.group_by(& &1.section)
    |> Enum.flat_map(fn {section, targets} ->
      with {:ok, owner} <- World.existing_owner(section),
           {:ok, changed} <- Region.effect_entities(owner, Enum.map(targets, & &1.uuid), action) do
        Enum.map(targets, &{&1, &1.uuid in changed})
      else
        _ -> []
      end
    end)
  end

  @doc """
  `/teleport` of `bodies` to `pose_of.(body)` (`%{x, y, z, yaw, pitch,
  dimension}`) within their dimension: `[{body, 1}]` for each moved.
  Bodies do not change dimension yet.
  """
  def teleport(bodies, pose_of) do
    Enum.flat_map(bodies, fn body ->
      pose = pose_of.(body)

      at = {pose.x * 1.0, pose.y * 1.0, pose.z * 1.0}

      with true <- pose.dimension == body.dimension,
           :ok <- EntityData.relocate(body, at, facing(pose), axes(pose)) do
        if is_map_key(pose, :look), do: EntityData.turn(body, at, facing(pose))
        [{body, 1}]
      else
        _ -> []
      end
    end)
  end

  defp facing(%{look: %{rotation: {yaw, pitch}}}), do: {yaw * 1.0, pitch * 1.0}
  defp facing(%{yaw: yaw, pitch: pitch}), do: {yaw * 1.0, pitch * 1.0}

  # The axes along which it moves on.
  defp axes(%{relative: %{axes: axes}}), do: axes
  defp axes(_pose), do: {false, false, false}
end
