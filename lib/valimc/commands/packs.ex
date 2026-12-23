defmodule Valimc.Commands.Packs do
  @moduledoc """
  `/datapack` and `/reload` (`DataPackCommand`, `ReloadCommand`, VMC-053r1)
  over `Valimc.Commands.Datapacks`.
  """
  alias Valimc.Commands.{ComponentResolver, Datapacks, Feedback}
  alias Valimc.Storage.DataPack
  alias Valimc.Text
  alias Valimc.Text.{Error, Reader}

  @doc "The packs that are chosen, or for `enable` those that can be."
  def suggest(["datapack", "enable", "name"], _arguments, _source) do
    {available, selected} = Datapacks.packs()

    {:names,
     for({id, pack} <- available, id not in selected, pack.features == [], do: quoted(id))}
  end

  def suggest(_path, _arguments, _source) do
    {_available, selected} = Datapacks.packs()
    {:names, Enum.map(selected, &quoted/1)}
  end

  @doc "Lists, enables, disables or creates packs; the result is how many there are."
  def datapack(%{literals: ["list" | which]}, source) do
    Enum.sum_by(if(which == [], do: ["enabled", "available"], else: which), fn which ->
      {available, selected} = Datapacks.rescan()

      packs =
        case which do
          "enabled" ->
            Enum.map(selected, &available[&1])

          "available" ->
            for {id, pack} <- Enum.sort(available), id not in selected, usable?(pack), do: pack
        end

      message =
        if packs == [] do
          Text.translatable("commands.datapack.list.#{which}.none")
        else
          names = Text.join(Enum.map(packs, &link(&1, which == "enabled")))
          Text.translatable("commands.datapack.list.#{which}.success", [length(packs), names])
        end

      Feedback.success(source, message, false)
      length(packs)
    end)
  end

  def datapack(%{"name" => id, literals: ["disable"]}, source) do
    {pack, selected} = pack!(id, false)
    # The game's own data is part of the server.
    if Datapacks.built_in?(pack),
      do: Error.refuse!("ValiMC always runs with the vanilla data pack")

    choose(source, pack, "disable", List.delete(selected, id))
  end

  def datapack(%{"name" => id, literals: ["enable" | where]} = arguments, source) do
    {pack, selected} = pack!(id, true)

    selected =
      case where do
        ["first"] ->
          [id | selected]

        [side] when side in ["before", "after"] ->
          {_, _} = pack!(arguments["existing"], false)
          at = Enum.find_index(selected, &(&1 == arguments["existing"]))
          List.insert_at(selected, if(side == "after", do: at + 1, else: at), id)

        _ ->
          selected ++ [id]
      end

    choose(source, pack, "enable", selected)
  end

  def datapack(%{"id" => name, "description" => description, literals: ["create"]}, source) do
    description = ComponentResolver.resolve(description, source)

    if not DataPack.valid_name?(name),
      do: Error.fail!("commands.datapack.create.invalid_name", [name])

    if not DataPack.portable_name?(name),
      do: Error.fail!("commands.datapack.create.invalid_full_name", [name])

    case DataPack.create(Datapacks.base(), name, description) do
      :ok -> :ok
      :exists -> Error.fail!("commands.datapack.create.already_exists", [name])
      {:error, _reason} -> Error.fail!("commands.datapack.create.io_failure", [name])
    end

    Feedback.success(source, Text.translatable("commands.datapack.create.success", [name]))
    1
  end

  defp choose(source, pack, change, selected) do
    Feedback.success(
      source,
      Text.translatable("commands.datapack.modify.#{change}", [link(pack, true)])
    )

    Datapacks.select(selected)
    length(selected)
  end

  # `getPack`.
  defp pack!(id, enabling) do
    {available, selected} = Datapacks.packs()
    pack = available[id] || Error.fail!("commands.datapack.unknown", [id])

    cond do
      enabling and id in selected ->
        Error.fail!("commands.datapack.enable.failed", [id])

      not enabling and id not in selected ->
        Error.fail!("commands.datapack.disable.failed", [id])

      not usable?(pack) ->
        Error.fail!("commands.datapack.enable.failed.no_flags", [
          id,
          Enum.join(pack.features, ", ")
        ])

      true ->
        {pack, selected}
    end
  end

  defp usable?(pack), do: pack.features == []

  # `Pack.getChatLink`.
  defp link(pack, enabled) do
    place = if Datapacks.built_in?(pack), do: "builtin", else: "world"

    name =
      Text.translatable("pack.nameAndSource", [
        Text.literal(pack.id),
        Text.translatable("pack.source." <> place)
      ])
      |> Text.color("gray")

    about =
      Text.empty()
      |> Text.append(Datapacks.title(pack))
      |> Text.append(Text.literal("\n"))
      |> Text.append(Datapacks.description(pack))

    Text.translatable("chat.square_brackets", [name])
    |> Text.style([
      {"color", if(enabled, do: "green", else: "red")},
      {"insertion", quoted(pack.id)},
      {"hover_event", Text.show_text(about)}
    ])
  end

  # `StringArgumentType.escapeIfRequired`.
  defp quoted(id) do
    if id |> String.to_charlist() |> Enum.all?(&Reader.unquoted_char?/1),
      do: id,
      else: "\"" <> String.replace(id, ["\\", "\""], &("\\" <> &1)) <> "\""
  end

  @doc "Reads the packs again, new ones too. Vanilla's result is 0."
  def reload(_arguments, source) do
    Feedback.success(source, Text.translatable("commands.reload.success"))
    Datapacks.reload()
    0
  end
end
