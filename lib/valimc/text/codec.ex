defmodule Valimc.Text.Codec do
  @moduledoc """
  Vanilla's text component codec (`ComponentSerialization.CODEC`) over NBT
  tags, one module for every reader of text (VMC-077o).

  - `decode/1` reads a component as the command `component` argument does
    (VMC-053i), with DFU's error messages, into a normalised compound ready to
    resolve and send. A component is a string, a non-empty list (first element
    plus siblings) or a compound whose contents are chosen by `type` or,
    without it, by the first of text, translatable, keybind, score, selector,
    nbt and object that decodes, with optional `extra` and the style fields.
    Errors follow DFU: `either` reports a partial branch's error alone, else
    `Failed to parse either. First: ...; Second: ...`; records and lists list
    failures last first.
  - `canonical/1` decodes a component into the form vanilla saves.
  - `check/1`, `identity_key/1` and the lore variants bound and validate item
    text (names, lore, books, signs). Texts are the same when their canonical
    forms are, so stacks whose text means the same compare equal. NBT contents
    are `:unsupported` on items. `take/1` and `encode/1` read and write it on
    the wire.

  A client that cannot decode a text leaves the server, so everything a text
  holds is checked: addresses, commands, registry names, hovered items.
  """
  import Bitwise
  alias Valimc.Text.{Dialog, Snbt}
  alias Valimc.Data.{EntityTypes, NBT, UUID}
  alias Valimc.Protocol.{ComponentSchema, Data, ItemData, Wire}

  @booleans ~w(bold italic underlined strikethrough obfuscated)
  @colors Map.new(
            Enum.zip(
              ~w(black dark_blue dark_green dark_aqua dark_red dark_purple gold gray dark_gray blue green aqua red light_purple yellow white),
              [
                0x000000,
                0x0000AA,
                0x00AA00,
                0x00AAAA,
                0xAA0000,
                0xAA00AA,
                0xFFAA00,
                0xAAAAAA,
                0x555555,
                0x5555FF,
                0x55FF55,
                0x55FFFF,
                0xFF5555,
                0xFF55FF,
                0xFFFF55,
                0xFFFFFF
              ]
            )
          )
  @numbers [:byte, :short, :int, :long, :float, :double]

  @clicks %{
    "open_url" => "url",
    "open_file" => "path",
    "run_command" => "command",
    "suggest_command" => "command",
    "change_page" => "page",
    "copy_to_clipboard" => "value",
    "show_dialog" => "dialog",
    "custom" => "id"
  }

  @lists [:list, :byte_array, :int_array, :long_array]
  # In `Style.Serializer` order.
  @style ["color", "shadow_color"] ++
           @booleans ++ ["click_event", "hover_event", "insertion", "font"]

  # What a text on an item may take on the wire: a book's page of 32,767 characters.
  @limits %{NBT.network_limits() | bytes: 131_072, nodes: 8192}
  # Items hovered over in the text of items hovered over.
  @hovered 2

  # ---- decode (command arguments) ----

  @doc "`{:ok, component}` or `{:error, message}`."
  def decode(tag) do
    case component(tag) do
      {:ok, value} -> {:ok, value}
      {:error, message, _partial} -> {:error, message}
    end
  end

  @doc "A style alone (`Style.Serializer.CODEC`): `{:ok, fields}` or `{:error, message}`."
  def decode_style({:compound, fields}) do
    case styles(fields) do
      {style, []} -> {:ok, style}
      {_, errors} -> {:error, Enum.join(errors, "; ")}
    end
  end

  def decode_style(tag), do: {:error, "Not a map: #{Snbt.to_string(tag)}"}

  @doc "A click event alone (`ClickEvent.CODEC`) as vanilla saves it: `{:ok, event}` or `{:error, message}`."
  def click(tag) do
    with nil <- click_event(tag), {:compound, event} = tag do
      {:ok, {:compound, saved_click(event)}}
    else
      message -> {:error, message}
    end
  end

  @doc """
  A component as vanilla saves it (`decode/1`, then `CODEC`'s encoding): plain
  text alone is a string, colours are names or upper-case hex, shadows an integer.
  """
  def canonical(tag) do
    with {:ok, component} <- decode(tag), do: {:ok, saved(component)}
  end

  @doc "A style alone as vanilla saves it: `{:ok, fields}` or `{:error, message}`."
  def canonical_style(tag) do
    with {:ok, style} <- decode_style(tag) do
      {:compound, style} = saved({:compound, style})
      {:ok, style}
    end
  end

  @doc """
  `canonical/1` as a block entity loads its text: style fields and siblings
  that do not decode are left out (DFU's partial result) and the rest is kept;
  `:error` when the contents do not decode.
  """
  def loaded(tag) do
    case {canonical(tag), tag} do
      {{:ok, component}, _} ->
        {:ok, component}

      {_, {:compound, fields}} ->
        sound =
          Map.reject(fields, fn {key, value} ->
            key in @style and match?({:error, _}, style(key, value))
          end)

        sound =
          with {:list, _} = extra <- fields["extra"],
               [_ | _] = siblings <- loaded_items(extra),
               do: Map.put(sound, "extra", NBT.list(siblings)),
               else: (_ -> Map.delete(sound, "extra"))

        with {:error, _} <- canonical({:compound, sound}), do: :error

      {_, {:list, _}} ->
        case loaded_items(tag) do
          [] -> :error
          items -> canonical(NBT.list(items))
        end

      _ ->
        :error
    end
  end

  defp loaded_items(list),
    do: for(item <- NBT.items(list), {:ok, component} <- [loaded(item)], do: component)

  defp saved({:compound, %{"text" => text} = fields}) when map_size(fields) == 1, do: text

  defp saved({:compound, fields}) do
    {:compound,
     Map.new(fields, fn
       {key, list} when key in ["extra", "with"] ->
         {key, list |> NBT.items() |> Enum.map(&saved/1) |> NBT.list()}

       {key, {type, _} = part} when key in ["separator", "fallback"] and type != :string ->
         {key, saved(part)}

       {"color", {:string, "#" <> _ = color}} ->
         {"color", {:string, "#" <> (color |> color_value() |> hex())}}

       {"shadow_color", shadow} ->
         {"shadow_color", {:int, shadow(shadow)}}

       {"font", {:string, font}} ->
         {"font", {:string, font(font)}}

       {"click_event", {:compound, event}} ->
         {"click_event", {:compound, saved_click(event)}}

       {"hover_event", {:compound, hover}} ->
         {"hover_event", {:compound, saved_hover(hover)}}

       pair ->
         pair
     end)}
  end

  defp saved(tag), do: tag

  defp saved_click(%{"action" => {:string, action}} = event) do
    event
    |> Map.take(["action", @clicks[action] | if(action == "custom", do: ["payload"], else: [])])
    |> Map.new(fn
      {key, {:string, id}} when key in ["id", "dialog"] -> {key, {:string, font(id)}}
      {"dialog", dialog} -> {"dialog", dialog |> Dialog.canonical() |> elem(1)}
      {"page", {_type, page}} -> {"page", {:int, page}}
      pair -> pair
    end)
  end

  defp saved_hover(%{"action" => {:string, "show_text"} = action, "value" => value}),
    do: %{"action" => action, "value" => saved(value)}

  defp saved_hover(%{"action" => {:string, "show_item"} = action} = hover) do
    {:compound, item} = hover |> hovered_item() |> ItemData.template_tag()
    Map.put(item, "action", action)
  end

  defp saved_hover(hover) do
    {:string, id} = hover["id"]
    {:ok, uuid} = uuid(hover["uuid"])

    entity = %{
      "action" => hover["action"],
      "id" => {:string, font(id)},
      "uuid" => {:int_array, uuid}
    }

    if name = hover["name"], do: Map.put(entity, "name", saved(name)), else: entity
  end

  defp hex(color), do: color |> Integer.to_string(16) |> String.pad_leading(6, "0")

  # Component := either(either(STRING, nonEmptyList(Component)), FULL)
  # A map is only ever the last, and what the others say of it holds all of it.
  defp component({:compound, _} = tag) do
    with {:error, _, _} = error <- full(tag),
         do: either(fn -> either(fn -> string(tag) end, fn -> list(tag) end) end, fn -> error end)
  end

  defp component(tag) do
    either(fn -> either(fn -> string(tag) end, fn -> list(tag) end) end, fn -> full(tag) end)
  end

  defp either(first, second) do
    case first.() do
      {:ok, value} ->
        {:ok, value}

      {:error, a, a_partial} ->
        case second.() do
          {:ok, value} ->
            {:ok, value}

          {:error, _b, _} when a_partial ->
            {:error, a, true}

          {:error, b, true} ->
            {:error, b, true}

          {:error, b, false} ->
            {:error, "Failed to parse either. First: #{a}; Second: #{b}", false}
        end
    end
  end

  defp string({:string, text}), do: {:ok, {:compound, %{"text" => {:string, text}}}}
  defp string(_), do: {:error, "Not a string", false}

  defp list({:list, _} = list) do
    with {:ok, [first | rest]} <- elements(list),
         do: {:ok, Enum.reduce(rest, first, &add_extra(&2, &1))}
  end

  defp list(tag), do: {:error, "Not a list: #{Snbt.to_string(tag)}", false}

  # `ExtraCodecs.nonEmptyList`: every element decoded.
  defp elements(list) do
    results = Enum.map(NBT.items(list), &component/1)
    errors = for {:error, message, _} <- Enum.reverse(results), do: message
    # `nonEmptyList` validates the decoded (successful) elements.
    successes = Enum.count(results, &match?({:ok, _}, &1))
    errors = if successes == 0, do: errors ++ ["List must have contents"], else: errors

    if errors == [],
      do: {:ok, Enum.map(results, &elem(&1, 1))},
      # A list with some decoded elements is a partial result.
      else: {:error, Enum.join(errors, "; "), successes > 0}
  end

  defp add_extra({:compound, fields}, child) do
    extra =
      case fields["extra"] do
        nil -> [child]
        list -> NBT.items(list) ++ [child]
      end

    {:compound, Map.put(fields, "extra", NBT.list(extra))}
  end

  # FULL := record{contents, extra, style}; partial once the contents decode.
  defp full({:compound, fields} = tag) do
    case contents(fields, tag) do
      {:ok, contents} ->
        # Each part is decoded once: a text nests in its parts.
        {style, errors} = styles(fields)
        extra = extra(fields["extra"])
        errors = errors ++ for({:error, message} <- [extra], do: message)

        if errors == [] do
          contents = Map.merge(contents, style)

          case extra do
            {:ok, nil} -> {:ok, {:compound, contents}}
            {:ok, siblings} -> {:ok, {:compound, Map.put(contents, "extra", siblings)}}
          end
        else
          {:error, Enum.join(errors, "; "), true}
        end

      {:error, message} ->
        {:error, message, false}
    end
  end

  defp full(tag), do: {:error, "Not a map: #{Snbt.to_string(tag)}", false}

  defp extra(nil), do: {:ok, nil}

  defp extra({:list, _} = list) do
    case elements(list) do
      {:ok, siblings} -> {:ok, NBT.list(siblings)}
      {:error, message, _} -> {:error, message}
    end
  end

  defp extra(tag), do: {:error, "Not a list: #{Snbt.to_string(tag)}"}

  # ---- decode: contents ----

  @types ~w(text translatable keybind score selector nbt object)

  defp contents(fields, tag) do
    case fields["type"] do
      nil ->
        Enum.find_value(@types, {:error, "No matching codec found"}, fn type ->
          case content(type, fields, tag) do
            {:ok, value} -> {:ok, value}
            _ -> nil
          end
        end)

      {:string, type} when type in @types ->
        content(type, fields, tag)

      {:string, type} ->
        {:error, "Unknown element id: #{type}"}

      _ ->
        {:error, "Not a string"}
    end
  end

  defp content("text", fields, tag),
    do: required(fields, tag, "text", &string_field/1, &%{"text" => &1})

  defp content("keybind", fields, tag),
    do: required(fields, tag, "keybind", &string_field/1, &%{"keybind" => &1})

  defp content("translatable", fields, tag) do
    with {:ok, key} <- required(fields, tag, "translate", &string_field/1, & &1),
         {:ok, args} <- with_args(fields["with"]) do
      base = %{"translate" => key}

      base =
        if match?({:string, _}, fields["fallback"]),
          do: Map.put(base, "fallback", fields["fallback"]),
          else: base

      {:ok, if(args, do: Map.put(base, "with", args), else: base)}
    end
  end

  defp content("score", fields, tag) do
    with {:ok, {:compound, score}} <- required(fields, tag, "score", &map_field/1, & &1),
         {:ok, name} <- required(score, {:compound, score}, "name", &string_field/1, & &1),
         {:ok, objective} <-
           required(score, {:compound, score}, "objective", &string_field/1, & &1) do
      {:ok, %{"score" => {:compound, %{"name" => name, "objective" => objective}}}}
    end
  end

  defp content("selector", fields, tag) do
    with {:ok, {:string, text} = selector} <-
           required(fields, tag, "selector", &string_field/1, & &1),
         {:ok, _} <- parse_selector(text),
         {:ok, separator} <- optional_component(fields["separator"]) do
      base = %{"selector" => selector}
      {:ok, if(separator, do: Map.put(base, "separator", separator), else: base)}
    end
  end

  defp content("nbt", fields, tag) do
    with {:ok, {:string, text} = path} <- required(fields, tag, "nbt", &string_field/1, & &1),
         {:ok, _} <- nbt_path(text),
         {:ok, source} <- data_source(fields),
         {:ok, separator} <- optional_component(fields["separator"]) do
      flags =
        for flag <- ["interpret", "plain"],
            {:ok, {:byte, 1}} <- [style("bold", fields[flag] || {:byte, 0})],
            into: %{},
            do: {flag, {:byte, 1}}

      cond do
        map_size(flags) == 2 ->
          {:error, "'interpret' and 'plain' flags can't be both on"}

        separator ->
          {:ok,
           source |> Map.merge(flags) |> Map.merge(%{"nbt" => path, "separator" => separator})}

        true ->
          {:ok, source |> Map.merge(flags) |> Map.put("nbt", path)}
      end
    end
  end

  # `ObjectInfos`: an atlas's sprite or a player's head, by `object` or else by fields.
  defp content("object", fields, tag) do
    kinds =
      case fields["object"] do
        nil -> ["atlas", "player"]
        {:string, kind} when kind in ["atlas", "player"] -> [kind]
        _ -> []
      end

    info =
      Enum.find_value(kinds, {:error, "No matching codec found"}, fn kind ->
        with {:error, _} <- object(kind, fields, tag), do: nil
      end)

    with {:ok, info} <- info,
         {:ok, fallback} <- optional_component(fields["fallback"]),
         do: {:ok, if(fallback, do: Map.put(info, "fallback", fallback), else: info)}
  end

  defp object("atlas", fields, tag) do
    with {:ok, sprite} <- required(fields, tag, "sprite", &identifier/1, & &1),
         {:ok, atlas} <- identifier(fields["atlas"] || {:string, "blocks"}) do
      if atlas == {:string, "minecraft:blocks"},
        do: {:ok, %{"sprite" => sprite}},
        else: {:ok, %{"sprite" => sprite, "atlas" => atlas}}
    end
  end

  defp object("player", fields, tag) do
    with {:ok, player} <- required(fields, tag, "player", &profile/1, & &1),
         {:ok, hat} <- style("bold", fields["hat"] || {:byte, 1}) do
      if hat == {:byte, 0},
        do: {:ok, %{"player" => player, "hat" => hat}},
        else: {:ok, %{"player" => player}}
    end
  end

  defp profile(tag) do
    {:ok, ComponentSchema.to_tag(:profile, ComponentSchema.from_tag(:profile, tag))}
  rescue
    _ -> {:error, "Invalid player profile"}
  catch
    _, _ -> {:error, "Invalid player profile"}
  end

  defp nbt_path(text) do
    case Valimc.Text.NbtPath.of(text) do
      {:ok, _} = ok ->
        ok

      {:error, error} ->
        {:error, "Invalid NBT path: #{text}: #{Valimc.Text.Render.string(error.message)}"}
    end
  end

  # `DataSources`: by `source`, else the first of its kinds that reads.
  defp data_source(fields) do
    kinds =
      case fields["source"] do
        nil -> ["entity", "block", "storage"]
        {:string, kind} when kind in ["entity", "block", "storage"] -> [kind]
        _ -> []
      end

    Enum.find_value(kinds, {:error, "No matching codec found"}, fn kind ->
      with {:string, text} = value <- fields[kind],
           {:ok, value} <- data_source(kind, text, value),
           do: {:ok, %{kind => value}},
           else: (_ -> nil)
    end)
  end

  defp data_source("entity", text, value),
    do: with({:ok, _} <- parse_selector(text), do: {:ok, value})

  defp data_source("storage", _text, value), do: identifier(value)
  defp data_source("block", _text, value), do: {:ok, value}

  defp identifier({:string, text}) do
    {:ok, {:string, font(text)}}
  catch
    {:text_error, _} -> {:error, "Not a valid resource location: #{text}"}
  end

  defp identifier(_), do: {:error, "Not a string"}

  defp parse_selector(text) do
    reader = Valimc.Text.Reader.new(text)

    case Valimc.Text.Error.catching(fn -> Valimc.Text.Selector.parse(reader, true) end) do
      {:ok, {_selector, after_selector}} ->
        if Valimc.Text.Reader.can_read?(after_selector),
          do: {:error, "Invalid selector component: #{text}"},
          else: {:ok, text}

      {:error, _} ->
        {:error, "Invalid selector component: #{text}"}
    end
  end

  defp required(fields, tag, key, decode, wrap) do
    case fields[key] do
      nil ->
        {:error, "No key #{key} in MapLike[#{Snbt.to_string(tag)}]"}

      value ->
        case decode.(value) do
          {:ok, value} -> {:ok, wrap.(value)}
          error -> error
        end
    end
  end

  defp string_field({:string, _} = value), do: {:ok, value}
  defp string_field(_), do: {:error, "Not a string"}

  defp map_field({:compound, _} = value), do: {:ok, value}
  defp map_field(tag), do: {:error, "Not a map: #{Snbt.to_string(tag)}"}

  defp optional_component(nil), do: {:ok, nil}

  defp optional_component(tag) do
    case component(tag) do
      {:ok, value} -> {:ok, value}
      {:error, message, _} -> {:error, message}
    end
  end

  # `with`: primitives (strings, numbers, booleans) stay as they are; the rest are components.
  defp with_args(nil), do: {:ok, nil}

  defp with_args({type, _} = list) when type in @lists do
    list
    |> sequence()
    |> Enum.reduce_while({:ok, []}, fn
      {type, _} = primitive, {:ok, acc}
      when type in [:string, :byte, :short, :int, :long, :float, :double] ->
        {:cont, {:ok, [primitive | acc]}}

      tag, {:ok, acc} ->
        case component(tag) do
          {:ok, value} -> {:cont, {:ok, [value | acc]}}
          {:error, message, _} -> {:halt, {:error, message}}
        end
    end)
    |> case do
      # `TranslatableContents.adjustArgs`: no arguments are none.
      {:ok, []} -> {:ok, nil}
      {:ok, args} -> {:ok, NBT.list(Enum.reverse(args))}
      error -> error
    end
  end

  defp with_args(tag), do: {:error, "Not a list: #{Snbt.to_string(tag)}"}

  # ---- decode: style ----

  # The style fields that decode, and the errors of the others, last first.
  defp styles(fields) do
    Enum.reduce(@style, {%{}, []}, fn key, {style, errors} ->
      case fields[key] && style(key, fields[key]) do
        nil -> {style, errors}
        {:ok, value} -> {Map.put(style, key, value), errors}
        {:error, message} -> {style, [message | errors]}
      end
    end)
  end

  # A style field's value as decoded, or its error.
  # `TextColor.parseColor`: `#` and Java `Integer.parseInt(hex, 16)` within RGB, or a name.
  # `serialize` writes it back as `#%06X`.
  defp style("color", {:string, "#" <> hex = color}) do
    case java_hex(hex) do
      {:ok, value} when value in 0..0xFFFFFF ->
        {:ok, {:string, "#" <> Base.encode16(<<value::24>>)}}

      {:ok, _} ->
        {:error, "Color value out of range: #{color}"}

      :error ->
        {:error, "Invalid color value: #{color}"}
    end
  end

  defp style("color", {:string, color} = tag),
    do:
      if(Map.has_key?(@colors, color),
        do: {:ok, tag},
        else: {:error, "Invalid color name: #{color}"}
      )

  defp style("shadow_color", {type, _} = tag) when type in @numbers, do: {:ok, tag}

  # Four numbers of any kind, as mixed lists and arrays hold them too.
  defp style("shadow_color", {type, _} = tag) when type in @lists do
    with [_, _, _, _] = channels <- sequence(tag),
         true <- Enum.all?(channels, &(elem(&1, 0) in @numbers)) do
      {:ok, tag}
    else
      _ -> {:error, "Not a number"}
    end
  end

  defp style("shadow_color", _), do: {:error, "Not a number"}

  defp style(key, {type, value}) when key in @booleans and type in [:float, :double],
    do: {:ok, {:byte, if(value == <<0::size(byte_size(value) * 8)>>, do: 0, else: 1)}}

  defp style(key, {type, value}) when key in @booleans and type in @numbers,
    do: {:ok, {:byte, if(value != 0, do: 1, else: 0)}}

  defp style(key, _) when key in @booleans, do: {:error, "Not a number"}
  defp style("font", {:string, _} = tag), do: with({:ok, _} <- identifier(tag), do: {:ok, tag})
  defp style("insertion", {:string, _} = tag), do: {:ok, tag}

  defp style("click_event", tag),
    do: if(error = click_event(tag), do: {:error, error}, else: {:ok, tag})

  defp style("hover_event", tag), do: hover_event(tag)
  defp style(_, _), do: {:error, "Not a string"}

  defp java_hex(text) do
    with true <- Regex.match?(~r/\A[+-]?[0-9A-Fa-f]+\z/, text),
         value = String.to_integer(String.replace_prefix(text, "+", ""), 16),
         true <- value in -0x80000000..0x7FFFFFFF do
      {:ok, value}
    else
      _ -> :error
    end
  end

  defp click_event({:compound, fields} = tag) do
    case fields["action"] do
      nil ->
        "No key action in MapLike[#{Snbt.to_string(tag)}]"

      {:string, "open_file"} ->
        "Click event type not allowed: open_file"

      {:string, action} when is_map_key(@clicks, action) ->
        key = @clicks[action]

        case fields[key] do
          nil ->
            "No key #{key} in MapLike[#{Snbt.to_string(tag)}]"

          # `CHAT_STRING`
          {:string, command} when key == "command" ->
            Enum.find_value(String.to_charlist(command), fn char ->
              if char < 0x20 or char in [0x7F, 0xA7],
                do: "Disallowed chat character: '#{<<char::utf8>>}'"
            end)

          {:compound, _} = dialog when key == "dialog" ->
            with {:ok, _} <- Dialog.canonical(dialog),
                 do: nil,
                 else: ({:error, message} -> message)

          {:string, dialog} when key == "dialog" ->
            with {:ok, {:string, id}} <- identifier({:string, dialog}),
                 true <- Data.find_registry_id("minecraft:dialog", id) == nil,
                 do: "Unknown dialog: #{id}",
                 else: (
                   {:error, message} -> message
                   false -> nil
                 )

          {:string, id} when key == "id" ->
            with {:error, message} <- identifier({:string, id}), do: message, else: (_ -> nil)

          {:string, url} when key == "url" ->
            if not address?(url), do: "Unsupported or malformed URI: #{url}"

          {:string, _} when key != "page" ->
            nil

          {type, page} when key == "page" and type in [:byte, :short, :int, :long] and page > 0 ->
            nil

          {type, page} when key == "page" and type in [:byte, :short, :int, :long] ->
            "Value must be positive: #{page}"

          _ when key == "page" ->
            "Not a number"

          _ ->
            "Not a string"
        end

      {:string, action} ->
        "Unknown element name: #{action}"

      _ ->
        "Not a string"
    end
  end

  defp click_event(tag), do: "Not a map: #{Snbt.to_string(tag)}"

  # `Util.parseAndValidateUntrustedUri`: an `http` or `https` address by
  # `java.net.URI`'s grammar, whose characters past ASCII are free but for
  # controls and spaces.
  @free "A-Za-z0-9_.!~'()*\\-"
  @other "[^\\x00-\\x7F\\x{80}-\\x{9F}\\p{Z}]|%[0-9A-Fa-f]{2}"
  @any "(?:[#{@free};\\/?:@&=+$,\\[\\]]|#{@other})"
  @path "(?:[#{@free}:@&=+$,;\\/]|#{@other})*"
  @named "(?:[#{@free}$,;:@&=+]|#{@other})+"
  @numbered "(?:(?:[#{@free};:&=+$,]|#{@other})*@)?\\[[0-9A-Fa-f:.]+(?:%[A-Za-z0-9_]+)?\\](?::[0-9]*)?"
  @address ~r"\Ahttps?:(?:\/\/(?:(?:#{@named}|#{@numbered})(?:\/#{@path})?|\/#{@path})(?:\?#{@any}*)?|\/(?!\/)#{@path}(?:\?#{@any}*)?|(?!\/)#{@any}+)(?:##{@any}*)?\z"iu

  defp address?(url), do: Regex.match?(@address, url)

  defp hover_event({:compound, fields} = tag) do
    case fields["action"] do
      nil ->
        {:error, "No key action in MapLike[#{Snbt.to_string(tag)}]"}

      {:string, "show_text"} ->
        with {:ok, value} <- required(fields, tag, "value", &optional_component/1, & &1),
             do: {:ok, {:compound, Map.put(fields, "value", value)}}

      {:string, "show_item"} ->
        with {:ok, _} <- required(fields, tag, "id", &string_field/1, & &1),
             {:ok, _} <- item(fields),
             do: {:ok, tag}

      {:string, "show_entity"} ->
        with {:ok, id} <- required(fields, tag, "id", &identifier/1, & &1),
             true <-
               EntityTypes.fetch(elem(id, 1)) != nil or
                 {:error, "Unknown entity type: #{elem(id, 1)}"},
             {:ok, _} <- required(fields, tag, "uuid", &uuid/1, & &1),
             {:ok, name} <- optional_component(fields["name"]),
             do: {:ok, {:compound, if(name, do: Map.put(fields, "name", name), else: fields)}}

      {:string, action} ->
        {:error, "Unknown element name: #{action}"}

      _ ->
        {:error, "Not a string"}
    end
  end

  defp hover_event(tag), do: {:error, "Not a map: #{Snbt.to_string(tag)}"}

  # The item of a `show_item` hover (`ItemStackTemplate.MAP_CODEC`). Its own
  # texts may hover over items again, so its depth is counted.
  defp item(fields) do
    {:ok, hovered_item(fields)}
  rescue
    _ -> {:error, "Invalid item"}
  catch
    _, _ -> {:error, "Invalid item"}
  end

  defp hovered_item(fields) do
    depth = Process.get({__MODULE__, :hovered}, 0)
    require!(depth < @hovered, :text_depth_limit)
    Process.put({__MODULE__, :hovered}, depth + 1)

    try do
      ItemData.template({:compound, Map.take(fields, ["id", "count", "components"])})
    after
      Process.put({__MODULE__, :hovered}, depth)
    end
  end

  # `UUIDUtil.LENIENT_CODEC`: four integers or a string.
  defp uuid({:int_array, <<uuid::binary-16>>}), do: {:ok, uuid}

  defp uuid({:string, text}) do
    case UUID.parse(text) do
      {:ok, uuid} -> {:ok, uuid}
      _ -> {:error, "Invalid UUID #{text}"}
    end
  end

  defp uuid(_), do: {:error, "Not an int array"}

  # ---- items: bounds, validity and identity ----

  @doc "The identity of an item's text: `{:ok, key}`, `:unsupported` or `{:error, reason}`."
  def check(tag),
    do:
      protect(fn ->
        bounded([tag])
        key(tag)
      end)

  def check_lore(lines),
    do:
      protect(fn ->
        bounded_lore(lines)
        Enum.map(lines, &key/1)
      end)

  def identity_key(tag), do: key!(check(tag))
  def lore_key(lines), do: key!(check_lore(lines))
  def valid?(tag), do: match?({:ok, _}, check(tag))
  def valid_lore?(lines), do: match?({:ok, _}, check_lore(lines))

  def take(bytes) do
    with {:ok, tag, rest} <- NBT.take(bytes, @limits) do
      {checked_value(check(tag), tag), rest}
    else
      {:error, reason} -> fail({:nbt, reason})
    end
  end

  def take_lore(bytes) do
    {count, rest} = Wire.take_varint(bytes)
    require!(count in 0..256, :lore_line_limit)
    {lines, rest, _} = read_lines(rest, count, [], byte_size(bytes), @limits.nodes)
    {checked_value(check_lore(lines), lines), rest}
  end

  def encode(tag) do
    identity_key(tag)
    NBT.encode(tag, @limits)
  end

  def encode_lore(lines) do
    lore_key(lines)
    [Wire.varint(length(lines)), Enum.map(lines, &NBT.encode(&1, @limits))]
  end

  defp key!({:ok, key}), do: key
  defp key!(:unsupported), do: fail(:unsupported_text)
  defp key!({:error, reason}), do: fail(reason)
  defp checked_value({:ok, _}, value), do: value
  defp checked_value(:unsupported, _), do: :unsupported
  defp checked_value({:error, reason}, _), do: fail(reason)

  defp protect(fun) do
    {:ok, fun.()}
  rescue
    _ in [ArgumentError, MatchError, FunctionClauseError] -> {:error, :invalid_text}
  catch
    {:text_error, :unsupported_text} -> :unsupported
    {:text_error, reason} -> {:error, reason}
    {:nbt_error, reason} -> {:error, {:nbt, reason}}
  end

  defp bounded_lore(lines) do
    require!(is_list(lines) and length(lines) <= 256, :lore_line_limit)
    bounded(lines)
  end

  defp bounded(tags) do
    Enum.reduce(tags, {@limits.bytes, @limits.nodes}, fn tag, {bytes, nodes} ->
      size = IO.iodata_length(NBT.encode(tag, @limits))
      require!(size <= bytes, :text_byte_limit)
      {bytes - size, count_nodes(tag, nodes)}
    end)
  end

  defp count_nodes(tag, nodes) do
    require!(nodes > 0, :text_node_limit)
    nodes = nodes - 1

    case tag do
      {:compound, values} ->
        Enum.reduce(values, nodes, fn {_, child}, n -> count_nodes(child, n) end)

      {:list, {type, values}} ->
        Enum.reduce(values, nodes, &count_nodes({type, &1}, &2))

      {type, bytes} when type in [:byte_array, :int_array, :long_array] ->
        width = %{byte_array: 1, int_array: 4, long_array: 8}[type]
        remaining = nodes - div(byte_size(bytes), width)
        require!(remaining >= 0, :text_node_limit)
        remaining

      _ ->
        nodes
    end
  end

  defp read_lines(bytes, 0, lines, _, _), do: {Enum.reverse(lines), bytes, :ok}

  defp read_lines(bytes, count, lines, size, nodes) do
    require!(size - byte_size(bytes) <= @limits.bytes, :text_byte_limit)

    case NBT.take(bytes, @limits) do
      {:ok, tag, rest} ->
        require!(size - byte_size(rest) <= @limits.bytes, :text_byte_limit)
        read_lines(rest, count - 1, [tag | lines], size, count_nodes(tag, nodes))

      {:error, reason} ->
        fail({:nbt, reason})
    end
  end

  # ---- identity ----

  defp key(tag) do
    case canonical(tag) do
      {:ok, text} -> text |> meaning() |> NBT.identity_key()
      {:error, _} -> fail(:invalid_text)
    end
  end

  # A canonical text with its colours by value, as they compare. Refuses the
  # contents ValiMC does not hold on items.
  defp meaning({:compound, fields}) do
    require!(not is_map_key(fields, "nbt"), :unsupported_text)

    {:compound,
     Map.new(fields, fn
       {"color", {:string, "#" <> _ = color}} -> {"color", {:int, color_value(color)}}
       {"color", {:string, name}} -> {"color", {:int, @colors[name]}}
       {key, part} when key in ["separator", "fallback"] -> {key, meaning(part)}
       {key, list} when key in ["extra", "with"] -> {key, meanings(list)}
       {"hover_event", {:compound, hover}} -> {"hover_event", {:compound, hover_meaning(hover)}}
       pair -> pair
     end)}
  end

  defp meaning(tag), do: tag

  defp meanings(list), do: list |> NBT.items() |> Enum.map(&meaning/1) |> NBT.list()

  defp hover_meaning(hover) do
    Map.new(hover, fn
      {key, text} when key in ["value", "name"] -> {key, meaning(text)}
      pair -> pair
    end)
  end

  @doc "The length of a canonical text as JSON (`GsonHelper.encodesLongerThan`)."
  def json_length({:compound, fields}),
    do:
      1 + max(map_size(fields), 1) +
        sum(fields, fn {k, v} -> string_length(k) + 1 + field_length(k, v) end)

  def json_length({:string, text}), do: string_length(text)
  def json_length({:float, <<value::float-32>>}), do: number_length(value)
  def json_length({:double, <<value::float-64>>}), do: number_length(value)
  def json_length({_, number}) when is_integer(number), do: byte_size(Integer.to_string(number))

  def json_length(list) do
    items = sequence(list)
    1 + max(length(items), 1) + sum(items, &json_length/1)
  end

  defp field_length(key, {:byte, value}) when key in @booleans or key == "hat",
    do: if(value == 0, do: 5, else: 4)

  defp field_length(_, value), do: json_length(value)
  defp sum(values, fun), do: Enum.reduce(values, 0, &(fun.(&1) + &2))

  # Doubles print as Java's do; the shortest digits are the same length but
  # for exponents, which no text needs.
  defp number_length(value), do: value |> Float.to_string() |> byte_size()

  # UTF-16 units and what `JsonWriter` escapes.
  defp string_length(text) do
    for <<char::utf8 <- text>>, reduce: 2 do
      n ->
        n +
          cond do
            char in [?", ?\\, ?\t, ?\b, ?\n, ?\r, ?\f] -> 2
            char < 0x20 or char in [0x2028, 0x2029] -> 6
            char > 0xFFFF -> 2
            true -> 1
          end
    end
  end

  @doc "The RGB value of the colour `name` (`ChatFormatting`)."
  def rgb(name), do: Map.fetch!(@colors, name)

  defp color_value("#" <> hex) do
    case Integer.parse(hex, 16) do
      {value, ""} when value in 0..0xFFFFFF -> value
      _ -> fail(:invalid_text_color)
    end
  end

  defp color_value(name), do: Map.get(@colors, name) || fail(:invalid_text_color)

  defp font(value) do
    {namespace, path} =
      case String.split(value, ":", parts: 2) do
        [path] -> {"minecraft", path}
        ["", path] -> {"minecraft", path}
        [ns, path] -> {ns, path}
      end

    require!(
      Regex.match?(~r/\A[a-z0-9_.-]+\z/, namespace) and
        Regex.match?(~r/\A[a-z0-9_\/.\-]*\z/, path),
      :invalid_text_font
    )

    namespace <> ":" <> path
  end

  defp shadow({type, _} = tag) when type in @numbers, do: int32(number!(tag), type)

  defp shadow(tag) do
    [r, g, b, a] = Enum.map(sequence(tag), &channel/1)
    signed32(a <<< 24 ||| r <<< 16 ||| g <<< 8 ||| b)
  end

  defp channel(tag) do
    value = float32(number!(tag))
    product = if is_number(value), do: float32(value * 255.0), else: value
    integer = int32(product, :float)
    # Mth.floor subtracts one from the Java float-to-int cast for negative fractions.
    integer =
      if product == :negative_infinity or (is_number(product) and product < integer),
        do: signed32(integer - 1),
        else: integer

    integer &&& 255
  end

  defp float32(value) when is_number(value) do
    {:float, raw} = NBT.float(value)
    number!({:float, raw})
  end

  defp float32(value), do: value

  defp int32(value, type) when type in [:byte, :short, :int, :long], do: signed32(value)
  defp int32(:nan, _), do: 0
  defp int32(:positive_infinity, _), do: 2_147_483_647
  defp int32(:negative_infinity, _), do: -2_147_483_648
  defp int32(value, _), do: min(2_147_483_647, max(-2_147_483_648, trunc(value)))

  defp signed32(value) do
    <<number::signed-32>> = <<value &&& 0xFFFFFFFF::32>>
    number
  end

  defp number!({type, value}) when type in [:byte, :short, :int, :long], do: value
  defp number!({:float, <<sign::1, 255::8, mantissa::23>>}), do: special(sign, mantissa)
  defp number!({:double, <<sign::1, 2047::11, mantissa::52>>}), do: special(sign, mantissa)
  defp number!({:float, <<value::float-32>>}), do: value
  defp number!({:double, <<value::float-64>>}), do: value
  defp number!(_), do: fail(:invalid_text_number)
  defp special(_, mantissa) when mantissa != 0, do: :nan
  defp special(0, 0), do: :positive_infinity
  defp special(1, 0), do: :negative_infinity

  # ListTag's mixed-type network representation wraps primitive entries in "".
  defp sequence({:list, _} = list), do: NBT.items(list)
  defp sequence({:byte_array, bytes}), do: for(<<value::signed-8 <- bytes>>, do: {:byte, value})
  defp sequence({:int_array, bytes}), do: for(<<value::signed-32 <- bytes>>, do: {:int, value})
  defp sequence({:long_array, bytes}), do: for(<<value::signed-64 <- bytes>>, do: {:long, value})
  defp sequence(_), do: fail(:invalid_text_list)
  defp require!(true, _), do: :ok
  defp require!(false, reason), do: fail(reason)
  defp fail(reason), do: throw({:text_error, reason})
end
