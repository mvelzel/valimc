defmodule Valimc.Commands.DisplayText do
  @moduledoc """
  A text display's text (VMC-051c3): resolved as the display itself reads it,
  at a game master's level, whenever a command loads its data
  (`TextDisplay.readAdditionalSaveData`). A text that fails to resolve leaves
  the one it had. One loaded from the disk is resolved already.
  """
  alias Valimc.Commands.{ComponentResolver, Source}
  alias Valimc.Data.{EntityTypes, NBT}
  alias Valimc.Text

  @type_name "minecraft:text_display"

  @doc "The `fields` `/summon` makes `type` of at `position`, its riders' texts resolved too."
  def summoned(nil, _type, _dimension, _position), do: nil

  def summoned(fields, type, dimension, position) do
    fields =
      if type == @type_name and is_map_key(fields, "text"),
        do: resolved(fields, fields, fresh(fields, dimension, position), nil),
        else: fields

    case fields["Passengers"] do
      {:list, {:compound, _}} = riders ->
        riders =
          for {:compound, rider} <- NBT.items(riders) do
            type = rider["id"] in [{:string, @type_name}, {:string, "text_display"}]
            type = if type, do: @type_name
            {:compound, summoned(rider, type, dimension, position)}
          end

        Map.put(fields, "Passengers", NBT.list(riders))

      _ ->
        fields
    end
  end

  @doc "The changed `fields` of `entity`, which read as `old`."
  def loaded(%{type: @type_name} = entity, old, %{"text" => text} = fields) do
    if text == old["text"], do: fields, else: resolved(fields, fields, entity, old["text"])
  end

  def loaded(_entity, _old, fields), do: fields

  defp resolved(fields, %{"text" => text}, entity, before) do
    source = %Source{
      level: 2,
      entity: entity,
      name: entity.name,
      position: {entity.x, entity.y, entity.z},
      rotation: {entity.yaw, entity.pitch},
      dimension: entity.dimension,
      sink: :log,
      silent: true
    }

    with {:ok, component} <- Text.Codec.decode(text) do
      Map.put(fields, "text", component |> ComponentResolver.resolve(source) |> plain())
    else
      _ -> unread(fields, before)
    end
  catch
    {:command_syntax, _} -> unread(fields, before)
  end

  defp unread(fields, nil), do: Map.delete(fields, "text")
  defp unread(fields, before), do: Map.put(fields, "text", before)

  # Nothing but a text is saved as a string.
  defp plain({:compound, %{"text" => {:string, _} = text} = fields}) when map_size(fields) == 1,
    do: text

  defp plain(component), do: component

  # One about to be, as `Commands.Targets` gives those that are.
  defp fresh(fields, dimension, {x, y, z}) do
    facts = EntityTypes.fetch(@type_name)

    name =
      with tag when tag != nil <- fields["CustomName"],
           {:ok, name} <- Text.Codec.decode(tag),
           do: Text.compound(name),
           else: (_ -> Text.translatable(facts.description))

    uuid =
      with {:int_array, <<uuid::binary-16>>} <- fields["UUID"],
           do: uuid,
           else: (_ -> :crypto.strong_rand_bytes(16))

    %{
      kind: :body,
      section: nil,
      type: @type_name,
      uuid: uuid,
      entity_id: nil,
      dimension: dimension,
      x: x,
      y: y,
      z: z,
      yaw: 0.0,
      pitch: 0.0,
      alive: true,
      tags: [],
      width: facts.width,
      height: facts.height,
      eye_height: facts.eye_height,
      display: name,
      name: Text.Render.string(name)
    }
  end
end
