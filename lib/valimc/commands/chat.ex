defmodule Valimc.Commands.Chat do
  @moduledoc """
  Chat and information commands (VMC-053d): `help`, `say`, `me`, `msg`/`tell`/`w`
  and `list`. What a player signed (`Source.signed`, VMC-009) goes out as that
  player's message; any other text (the console's, a command block's, one behind
  `/execute`) as disguised chat, both bound to the command's chat type and the
  sender's display name.
  """
  require Logger
  alias Valimc.Commands.Parser.Dispatcher
  alias Valimc.Text.{Error, Reader}
  alias Valimc.Commands.{Feedback, Source, Targets}
  alias Valimc.Text
  alias Valimc.Protocol.{Packets, SignedChat}

  @doc """
  `/help`: vanilla's smart usage of every command the source may use;
  `/help <command>`: below the deepest node the text parses to.
  """
  def help(%{"command" => command}, source), do: help_command(command, source)

  def help(_arguments, source) do
    usage = smart_usage(Valimc.Commands.root(), source)
    for line <- usage, do: Feedback.success(source, Text.literal("/" <> line), false)
    length(usage)
  end

  defp help_command(command, source) do
    parse = Dispatcher.parse(Valimc.Commands.root(), command, source)

    case parse.context.nodes do
      [] ->
        Error.fail!("commands.help.failed")

      nodes ->
        {node, _} = List.last(nodes)
        usage = smart_usage(node, source)

        for line <- usage,
            do: Feedback.success(source, Text.literal("/#{command} #{line}"), false)

        length(usage)
    end
  end

  # Brigadier's `getSmartUsage`.
  defp smart_usage(node, source) do
    optional = node.command != nil

    for child <- node.children,
        line = usage(child, source, optional, false),
        line != nil,
        do: line
  end

  defp usage(node, source, optional, deep) do
    if Dispatcher.usable?(node, source) do
      self = if optional, do: "[#{text(node)}]", else: text(node)
      child_optional = node.command != nil
      {open, close} = if child_optional, do: {"[", "]"}, else: {"(", ")"}

      cond do
        deep ->
          self

        node.redirect != nil ->
          target = if node.redirect == [], do: "...", else: "-> " <> List.last(node.redirect)
          self <> " " <> target

        true ->
          children = Enum.filter(node.children, &Dispatcher.usable?(&1, source))

          case children do
            [] ->
              self

            [child] ->
              case usage(child, source, child_optional, child_optional) do
                nil -> self
                line -> self <> " " <> line
              end

            _ ->
              lines =
                children
                |> Enum.map(&usage(&1, source, child_optional, true))
                |> Enum.reject(&is_nil/1)
                |> Enum.uniq()

              case lines do
                [line] -> self <> " " <> if(child_optional, do: "[#{line}]", else: line)
                [] -> self
                _ -> self <> " " <> open <> Enum.map_join(children, "|", &text/1) <> close
              end
          end
      end
    end
  end

  defp text(%{type: :argument, name: name}), do: "<#{name}>"
  defp text(%{name: name}), do: name

  # ---- chat ----

  @doc "`/say <message>`: an announcement to every player."
  def say(%{"message" => message}, source),
    do: broadcast(source, "message", message, "minecraft:say_command")

  @doc "`/me <action>`: an emote to every player."
  def me(%{"action" => message}, source),
    do: broadcast(source, "action", message, "minecraft:emote_command")

  defp broadcast(source, argument, message, chat_type) do
    spoken = spoken(source, argument, message)
    name = Source.display_name(source)
    Valimc.Player.PlayerList.broadcast(event(spoken, chat_type, name))

    decoration =
      if chat_type == "minecraft:emote_command",
        do: "chat.type.emote",
        else: "chat.type.announcement"

    log(spoken, decoration, name)
    1
  end

  @doc """
  The text of `argument` as the source says it (`MessageArgument.resolveChatMessage`):
  `{the message its player signed or nil, the component shown}`.
  """
  def spoken(source, argument, message) do
    content = resolve(source, message)
    signed = source.signed[argument]
    {signed && SignedChat.with_component(signed, content), content}
  end

  @doc "The event that shows `spoken` to a player, from `name` to `target` (nil: none)."
  def event(spoken, chat_type, name, target \\ nil)

  def event({nil, content}, chat_type, name, target),
    do: {:disguised_chat, disguised(content, chat_type, name, target)}

  def event({message, _content}, chat_type, name, target),
    do: {:player_chat, SignedChat.outgoing(message, SignedChat.bound(chat_type, name, target))}

  @doc "The line of `spoken` in the server's log (`logChatMessage`)."
  def log({message, content}, decoration, name) do
    line = Text.Render.string(Text.translatable(decoration, [name, content]))
    trusted = message != nil and SignedChat.trusted?(message)
    Logger.info(if(trusted, do: line, else: "[Not Secure] " <> line))
  end

  @doc "`/msg <targets> <message>`: whispers, echoed to the sender."
  def msg(%{"targets" => selector, "message" => message}, source) do
    targets = Targets.required_players(source, selector)
    spoken = spoken(source, "message", message)
    sender = Source.display_name(source)

    for target <- targets do
      name = Source.display_name(target)

      cond do
        source.silent ->
          :ok

        source.player != nil ->
          Valimc.Player.PlayerList.deliver(
            source.player.pid,
            event(spoken, "minecraft:msg_command_outgoing", sender, name)
          )

        true ->
          Feedback.success(
            source,
            Text.translatable("commands.message.display.outgoing", [name, elem(spoken, 1)]),
            false
          )
      end

      incoming = event(spoken, "minecraft:msg_command_incoming", sender)
      Valimc.Player.PlayerList.deliver(target.pid, incoming)
    end

    length(targets)
  end

  defp disguised(content, chat_type, name, target) do
    Packets.packet("disguised_chat", [
      Valimc.Protocol.Wire.text_component(Text.encode(content)),
      SignedChat.bound(chat_type, name, target)
    ])
  end

  @doc "`MessageArgument.Message.toComponent`: selectors become the names they match."
  def resolve(source, {:message, text, parts}) do
    if parts != [] and source.level >= 2 do
      reader = Reader.new(text)
      [{first, _, _} | _] = parts

      {component, read_to} =
        Enum.reduce(parts, {Text.literal(Reader.slice(reader, 0, first)), first}, fn {from, to,
                                                                                      selector},
                                                                                     {acc,
                                                                                      read_to} ->
          names = join_names(Targets.players(source, selector))

          acc =
            if read_to < from,
              do: Text.append(acc, Text.literal(Reader.slice(reader, read_to, from))),
              else: acc

          {Text.append(acc, names), to}
        end)

      if read_to < reader.size,
        do: Text.append(component, Text.literal(Reader.slice(reader, read_to, reader.size))),
        else: component
    else
      Text.literal(text)
    end
  end

  @doc "`EntitySelector.joinNames`."
  def join_names(players), do: Text.join(Enum.map(players, &Source.display_name/1))

  # ---- list ----

  def list(%{literals: ["uuids"]}, source), do: list_uuids(source)
  def list(_arguments, source), do: list_players(source, &Source.display_name/1)

  defp list_uuids(source) do
    list_players(source, fn player ->
      Text.translatable("commands.list.nameAndId", [
        Text.literal(player.name),
        Text.literal(Valimc.Data.UUID.to_string(player.uuid))
      ])
    end)
  end

  defp list_players(source, format) do
    players = Valimc.Commands.Targets.online() |> Enum.sort_by(& &1.entity_id)

    names = Text.join(Enum.map(players, format))

    message =
      Text.translatable("commands.list.players", [
        length(players),
        Valimc.config(:max_players),
        names
      ])

    Feedback.success(source, message, false)
    length(players)
  end
end
