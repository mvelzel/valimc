defmodule Valimc.Text.Dialog do
  @moduledoc """
  Dialogs written as data (`Dialog.DIRECT_CODEC`, VMC-054b): in `/dialog show`, in a
  text's click event and in a data pack's file.

  `canonical/1` reads one and gives it as vanilla sends it: names whole, defaults left
  out, one body or dialog alone without its list. A client that cannot read a dialog
  leaves the server, so all of it is checked here. What its buttons do is the
  client's: it runs the command, opens the link or sends `custom_click_action`, which
  vanilla only logs.
  """
  alias Valimc.Data.NBT
  alias Valimc.Protocol.{Data, ItemData, Packets, Registries, Wire}
  alias Valimc.Text.{Codec, Identifier}

  @widths 1..1024
  @most 2_147_483_647
  @actions ~w(open_url run_command suggest_command change_page copy_to_clipboard show_dialog custom)

  @doc "`{:ok, dialog}` as vanilla writes it, or `{:error, reason}`."
  def canonical(tag) do
    {:ok, dialog(tag)}
  catch
    {:dialog, reason} -> {:error, reason}
  end

  @doc "The packet that opens a dialog: `{:ref, id}` or a `canonical/1` one."
  def show({:ref, id}),
    do:
      Packets.packet(
        "show_dialog",
        Wire.varint(Data.find_registry_id("minecraft:dialog", id) + 1)
      )

  def show(dialog),
    do: Packets.packet("show_dialog", [Wire.varint(0), NBT.encode_server_component(dialog)])

  @doc "`Dialog.CODEC`: `{:ok, {:ref, id}}` of a known dialog, or `canonical/1`."
  def holder({:string, _} = tag) do
    {:ok, {:ref, known(tag)}}
  catch
    {:dialog, reason} -> {:error, reason}
  end

  def holder(tag), do: canonical(tag)

  # ## Dialogs

  defp dialog(tag) do
    fields = fields(tag)
    type = type(fields)

    {:compound,
     fields
     |> common()
     |> Map.merge(own(type, fields))
     |> Map.put("type", {:string, "minecraft:" <> type})}
  end

  defp own("notice", fields),
    do: take(fields, [{"action", {:default, button_default()}, &button/1}])

  defp own("confirmation", fields),
    do: take(fields, [{"yes", :required, &button/1}, {"no", :required, &button/1}])

  defp own("multi_action", fields) do
    take(fields, [
      {"actions", :required, &some(&1, fn tag -> button(tag) end)},
      {"exit_action", :optional, &button/1},
      {"columns", {:default, {:int, 2}}, &int(&1, 1..@most)}
    ])
  end

  defp own("dialog_list", fields) do
    Map.merge(
      take(fields, [{"dialogs", :required, &dialogs/1}]),
      own("server_links", fields)
    )
  end

  defp own("server_links", fields) do
    take(fields, [
      {"exit_action", :optional, &button/1},
      {"columns", {:default, {:int, 2}}, &int(&1, 1..@most)},
      {"button_width", {:default, {:int, 150}}, &int(&1, @widths)}
    ])
  end

  defp own(type, _fields), do: refuse("Unknown registry key in minecraft:dialog_type: #{type}")

  defp common(fields) do
    common =
      take(fields, [
        {"title", :required, &text/1},
        {"external_title", :optional, &text/1},
        {"can_close_with_escape", {:default, {:byte, 1}}, &flag/1},
        {"pause", {:default, {:byte, 1}}, &flag/1},
        {"after_action", {:default, {:string, "close"}},
         &one_of(&1, ~w(close none wait_for_response))},
        {"body", {:default, {:list, {:end, []}}}, &compact(&1, fn tag -> body(tag) end)},
        {"inputs", {:default, {:list, {:end, []}}}, &list(&1, fn tag -> input(tag) end)}
      ])

    if common["after_action"] == {:string, "none"} and common["pause"] == nil,
      do:
        refuse(
          "Dialogs that pause the game must use after_action values that unpause it after user action!"
        )

    common
  end

  # A tag of dialogs, one, or some.
  defp dialogs({:string, "#" <> tag}) do
    {:string, id} = id({:string, tag})

    if Registries.tag("minecraft:dialog", id),
      do: {:string, "#" <> id},
      else: refuse("Missing tag: '#{id}' in 'minecraft:dialog'")
  end

  defp dialogs(tag), do: compact(tag, &held/1)

  defp held({:string, _} = tag), do: {:string, known(tag)}
  defp held(tag), do: dialog(tag)

  # ## Parts

  defp body(tag) do
    fields = fields(tag)

    case type(fields) do
      "plain_message" ->
        typed("plain_message", message(fields))

      "item" ->
        typed(
          "item",
          take(fields, [
            {"item", :required, &item/1},
            {"description", :optional, &description/1},
            {"show_decorations", {:default, {:byte, 1}}, &flag/1},
            {"show_tooltip", {:default, {:byte, 1}}, &flag/1},
            {"width", {:default, {:int, 16}}, &int(&1, 1..256)},
            {"height", {:default, {:int, 16}}, &int(&1, 1..256)}
          ])
        )

      type ->
        refuse("Unknown registry key in minecraft:dialog_body_type: #{type}")
    end
  end

  defp message(fields),
    do:
      take(fields, [
        {"contents", :required, &text/1},
        {"width", {:default, {:int, 200}}, &int(&1, @widths)}
      ])

  # `Codec.withAlternative`: a message, or its text alone.
  defp description(tag) do
    {:compound, message(fields(tag))}
  catch
    {:dialog, _} -> {:compound, %{"contents" => text(tag)}}
  end

  defp item(tag) do
    tag |> ItemData.template() |> ItemData.template_tag()
  catch
    {:component_error, reason} -> refuse("item: #{inspect(reason)}")
  end

  defp input(tag) do
    fields = fields(tag)
    {:string, key} = tag = required(fields, "key", &string/1)

    if not name?(key), do: refuse("#{key} is not a valid input name")

    type = type(fields)
    typed(type, type |> control(fields) |> Map.put("key", tag))
  end

  defp control("boolean", fields) do
    take(fields, [
      {"label", :required, &text/1},
      {"initial", {:default, {:byte, 0}}, &flag/1},
      {"on_true", {:default, {:string, "true"}}, &string/1},
      {"on_false", {:default, {:string, "false"}}, &string/1}
    ])
  end

  defp control("number_range", fields) do
    range =
      take(fields, [
        {"width", {:default, {:int, 200}}, &int(&1, @widths)},
        {"label", :required, &text/1},
        {"label_format", {:default, {:string, "options.generic_value"}}, &string/1},
        {"start", :required, &float/1},
        {"end", :required, &float/1},
        {"initial", :optional, &float/1},
        {"step", :optional, &positive/1}
      ])

    with {:float, _} = initial <- range["initial"] do
      [initial, from, to] = Enum.map([initial, range["start"], range["end"]], &NBT.to_double/1)

      if outside?(initial, from, to),
        do: refuse("Initial value #{initial} is outside of range [#{from}, #{to}]")
    end

    range
  end

  defp control("single_option", fields) do
    choice =
      take(fields, [
        {"width", {:default, {:int, 200}}, &int(&1, @widths)},
        {"options", :required, &some(&1, fn tag -> option(tag) end)},
        {"label", :required, &text/1},
        {"label_visible", {:default, {:byte, 1}}, &flag/1}
      ])

    initial = for {:compound, %{"initial" => _}} <- NBT.items(choice["options"]), do: 1
    if length(initial) > 1, do: refuse("Multiple initial values")
    choice
  end

  defp control("text", fields) do
    input =
      take(fields, [
        {"width", {:default, {:int, 200}}, &int(&1, @widths)},
        {"label", :required, &text/1},
        {"label_visible", {:default, {:byte, 1}}, &flag/1},
        {"initial", {:default, {:string, ""}}, &string/1},
        {"max_length", {:default, {:int, 32}}, &int(&1, 1..@most)},
        {"multiline", :optional, &multiline/1}
      ])

    {:string, initial} = input["initial"] || {:string, ""}
    {:int, most} = input["max_length"] || {:int, 32}

    # A Java string's length.
    if div(byte_size(:unicode.characters_to_binary(initial, :utf8, :utf16)), 2) > most,
      do: refuse("Default text length exceeds allowed size")

    input
  end

  defp control(type, _fields),
    do: refuse("Unknown registry key in minecraft:input_control_type: #{type}")

  defp multiline(tag) do
    {:compound,
     take(fields(tag), [
       {"max_lines", :optional, &int(&1, 1..@most)},
       {"height", :optional, &int(&1, 1..512)}
     ])}
  end

  defp option({:string, _} = id), do: {:compound, %{"id" => id}}

  defp option(tag) do
    {:compound,
     take(fields(tag), [
       {"id", :required, &string/1},
       {"display", :optional, &text/1},
       {"initial", {:default, {:byte, 0}}, &flag/1}
     ])}
  end

  # `ActionButton`; the one of a notice without its own says OK.
  defp button_default,
    do: {:compound, %{"label" => {:compound, %{"translate" => {:string, "gui.ok"}}}}}

  defp button(tag) do
    {:compound,
     take(fields(tag), [
       {"label", :required, &text/1},
       {"tooltip", :optional, &text/1},
       {"width", {:default, {:int, 150}}, &int(&1, @widths)},
       {"action", :optional, &action/1}
     ])}
  end

  # A click event under the name `type`, a command filled in from the inputs, or all
  # inputs together.
  defp action(tag) do
    fields = fields(tag)

    case type(fields) do
      "dynamic/run_command" ->
        typed("dynamic/run_command", %{"template" => required(fields, "template", &template/1)})

      "dynamic/custom" ->
        typed(
          "dynamic/custom",
          take(fields, [
            {"id", :required, &id/1},
            {"additions", :optional, &{:compound, fields(&1)}}
          ])
        )

      type when type in @actions ->
        event = {:compound, Map.put(fields, "action", {:string, type})}

        case Codec.click(event) do
          {:ok, {:compound, event}} -> typed(type, Map.delete(event, "action"))
          {:error, reason} -> refuse(reason)
        end

      type ->
        refuse("Unknown registry key in minecraft:dialog_action_type: #{type}")
    end
  end

  # `StringTemplate.fromString`: at least one `$(name)`.
  defp template({:string, text} = tag) do
    names = Regex.scan(~r/\$\(([^)]*)(\)?)/u, text)

    cond do
      names == [] ->
        refuse("Failed to parse template #{text}: No variables in macro")

      Enum.any?(names, fn [_, name, close] ->
        close == "" or not name?(name)
      end) ->
        refuse("Failed to parse template #{text}")

      true ->
        tag
    end
  end

  defp template(_tag), do: refuse("Not a string")

  # `StringTemplate.isValidVariableName`, which looks at UTF-16 units.
  defp name?(name), do: Regex.match?(~r/\A(?:(?![\x{10000}-\x{10FFFF}])[\p{L}\p{Nd}_])*\z/u, name)

  # ## Fields

  defp typed(type, fields),
    do: {:compound, Map.put(fields, "type", {:string, "minecraft:" <> type})}

  defp type(fields), do: fields |> required("type", &id/1) |> elem(1) |> plain()
  defp plain("minecraft:" <> name), do: name
  defp plain(name), do: name

  defp fields({:compound, fields}), do: fields
  defp fields(_tag), do: refuse("Not a map")

  defp take(fields, kinds) do
    for {key, need, read} <- kinds, value = field(fields, key, need, read), into: %{} do
      {key, value}
    end
  end

  defp field(fields, key, :required, read), do: required(fields, key, read)

  defp field(fields, key, need, read) do
    case {fields[key], need} do
      {nil, _} ->
        nil

      {tag, {:default, default}} ->
        value = read(key, read, tag)
        if value != default, do: value

      {tag, :optional} ->
        read(key, read, tag)
    end
  end

  defp required(fields, key, read) do
    if tag = fields[key], do: read(key, read, tag), else: refuse("No key #{key}")
  end

  defp read(key, read, tag) do
    read.(tag)
  catch
    {:dialog, reason} -> refuse("#{key}: #{reason}")
  end

  defp text(tag) do
    case Codec.canonical(tag) do
      {:ok, text} -> text
      {:error, reason} -> refuse(reason)
    end
  end

  defp string({:string, _} = tag), do: tag
  defp string(_tag), do: refuse("Not a string")

  defp one_of(tag, names) do
    {:string, name} = string(tag)
    if name in names, do: tag, else: refuse("Unknown element name: #{name}")
  end

  defp id(tag) do
    {:string, text} = string(tag)

    case Identifier.parse(text) do
      {:ok, id} -> {:string, id}
      _ -> refuse("Not a valid resource location: #{text}")
    end
  end

  defp known(tag) do
    {:string, id} = id(tag)

    if Data.find_registry_id("minecraft:dialog", id),
      do: id,
      else: refuse("Unknown dialog: #{id}")
  end

  defp flag(tag) do
    case NBT.to_double(tag) do
      nil -> refuse("Not a number")
      value -> {:byte, if(value == 0, do: 0, else: 1)}
    end
  end

  defp int(tag, range) do
    value = NBT.to_integer(tag, 32) || refuse("Not a number")

    if value in range,
      do: {:int, value},
      else: refuse("Value must be within #{inspect(range)}: #{value}")
  end

  defp float({:float, _} = tag), do: tag

  defp float(tag) do
    value = NBT.to_double(tag) || refuse("Not a number")
    NBT.float(value)
  end

  defp positive(tag) do
    tag = float(tag)
    value = NBT.to_double(tag)
    if is_number(value) and value <= 0, do: refuse("Value must be positive: #{value}")
    tag
  end

  defp outside?(value, from, to) when is_number(value) and is_number(from) and is_number(to),
    do: value < min(from, to) or value > max(from, to)

  defp outside?(_value, _from, _to), do: false

  defp list({:list, _} = tag, read), do: tag |> NBT.items() |> Enum.map(read) |> NBT.list()

  defp list({type, <<>>}, _read) when type in [:byte_array, :int_array, :long_array],
    do: NBT.list([])

  defp list(_tag, _read), do: refuse("Not a list")

  defp some(tag, read) do
    list = list(tag, read)
    if NBT.items(list) == [], do: refuse("List must have contents"), else: list
  end

  # `ExtraCodecs.compactListCodec`: one stands for a list of one.
  defp compact({type, _} = tag, read) when type not in [:compound, :string] do
    list = list(tag, read)
    with [one] <- NBT.items(list), do: one, else: (_ -> list)
  end

  defp compact(tag, read), do: read.(tag)

  defp refuse(reason), do: throw({:dialog, reason})
end
