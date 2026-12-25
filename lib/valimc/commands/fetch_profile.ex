defmodule Valimc.Commands.FetchProfile do
  @moduledoc """
  `/fetchprofile` (`FetchProfileCommand`, VMC-053r5): a player's profile with its skin, as
  text to copy, a head to give, a mannequin to summon and a line of chat. A name or an id
  is looked up beside the command (`:profile_service`), whose answer comes when it is there.
  """
  alias Valimc.Commands.{Feedback, LootData, Source, Targets}
  alias Valimc.Data.NBT
  alias Valimc.Data.UUID
  alias Valimc.Text
  alias Valimc.Text.{Error, Snbt}

  def fetchprofile(%{:literals => ["name"], "name" => name}, source),
    do: look_up(source, {:name, name}, "name", name)

  def fetchprofile(%{:literals => ["id"], "id" => uuid}, source),
    do: look_up(source, {:id, uuid}, "id", UUID.to_string(uuid))

  def fetchprofile(%{:literals => ["entity"], "entity" => selector}, source) do
    entity = Targets.single_any(source, selector)
    name = Source.display_name(entity)
    if match?(%{kind: :body}, entity), do: Error.fail!("commands.fetchprofile.no_profile", [name])

    profile = %{
      uuid: entity.uuid,
      name: entity.name,
      properties: LootData.profile_properties(entity.uuid)
    }

    report(source, profile, "entity", name)
    1
  end

  defp look_up(source, asked, kind, shown) do
    shown = Text.literal(shown)
    service = Valimc.config(:profile_service)

    started =
      Task.Supervisor.start_child(Valimc.ProfileWorkers, fn ->
        case service.fetch(asked) do
          {:ok, profile} -> report(source, profile, kind, shown)
          _ -> failure(source, kind, shown)
        end
      end)

    # Too many are asked for already.
    if not match?({:ok, _}, started), do: failure(source, kind, shown)
    1
  end

  defp failure(source, kind, shown),
    do:
      Feedback.failure(
        source,
        Text.translatable("commands.fetchprofile.#{kind}.failure", [shown])
      )

  defp report(source, profile, kind, shown) do
    tag = tag(profile)
    text = Snbt.to_string(tag)
    # `Component.object(new PlayerSprite(profile, true))`
    head = {:compound, %{"player" => tag}}

    choices =
      for {name, arguments, action, value} <- [
            {"copy_component", [], :copy, text},
            {"give_item", [], :run, "give @s minecraft:player_head[profile=#{text}]"},
            {"summon_mannequin", [], :run, "summon minecraft:mannequin ~ ~ ~ {profile:#{text}}"},
            {"copy_text", [Text.color(head, "white")], :copy, Snbt.to_string(head)}
          ] do
        choice =
          "commands.fetchprofile.#{name}"
          |> Text.translatable(arguments)
          |> Text.style([{"click_event", click(action, value)}, {"color", "green"}])

        Text.translatable("chat.square_brackets", [choice])
      end

    message =
      Text.translatable("commands.fetchprofile.#{kind}.success", [
        shown,
        Text.join(choices, Text.literal(" "))
      ])

    Feedback.success(source, message, false)
  end

  defp click(:copy, value),
    do: {:compound, %{"action" => {:string, "copy_to_clipboard"}, "value" => {:string, value}}}

  defp click(:run, command),
    do: {:compound, %{"action" => {:string, "run_command"}, "command" => {:string, command}}}

  # `ResolvableProfile.CODEC` of a full profile.
  defp tag(%{uuid: uuid, name: name, properties: properties}) do
    fields = %{"id" => {:int_array, uuid}, "name" => {:string, name}}

    properties =
      for %{name: name, value: value} = property <- properties do
        field = %{"name" => {:string, name}, "value" => {:string, value}}
        signature = Map.get(property, :signature)

        {:compound,
         if(signature, do: Map.put(field, "signature", {:string, signature}), else: field)}
      end

    {:compound,
     if(properties == [], do: fields, else: Map.put(fields, "properties", NBT.list(properties)))}
  end
end
