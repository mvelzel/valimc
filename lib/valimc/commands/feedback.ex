defmodule Valimc.Commands.Feedback do
  @moduledoc """
  Command feedback (VMC-053, VMC-077o), vanilla's `CommandSourceStack.sendSuccess`,
  `sendFailure` and `broadcastToAdmins`: the source's sink renders the message
  (a player's connection, the console log, RCON's collected reply) in the
  order the command sends it; with broadcast, other online operators see
  `[Name: message]` in gray italics. A silent source shows nothing.
  """
  require Logger
  alias Valimc.Text.Error
  alias Valimc.Commands.{Source, Targets}
  alias Valimc.World.GameRules
  alias Valimc.Text
  alias Valimc.Text.Render

  def success(%Source{} = source, component, broadcast \\ true) do
    if accepts_success?(source), do: show(source, component)
    if broadcast, do: admins(source, component)
    :ok
  end

  @doc "Tells whoever asked, whatever they want to hear (`sendSystemMessage`)."
  def system(%Source{} = source, component) do
    show(source, component)
    :ok
  end

  def failure(%Source{} = source, component) do
    show(source, Error.failure(component))
    :ok
  end

  @doc "A failure's lines, styled as they are (a command that does not parse)."
  def failure_lines(%Source{} = source, lines), do: Enum.each(lines, &show(source, &1))

  # `CommandSource.acceptsSuccess`: a command block keeps none without the rule.
  defp accepts_success?(%Source{kind: :command_block}), do: GameRules.get(:send_command_feedback)
  defp accepts_success?(_source), do: true

  @doc """
  Vanilla's single/multiple feedback over `targets`: `key.single` with
  `args ++ [name]` for one target, `key.multiple` with `args ++ [count]` for
  more, nothing for none.
  """
  def targets(source, targets, key, args \\ [], broadcast \\ true)
  def targets(_source, [], _key, _args, _broadcast), do: :ok

  def targets(source, [one], key, args, broadcast),
    do:
      success(
        source,
        Text.translatable(key <> ".single", args ++ [Source.display_name(one)]),
        broadcast
      )

  def targets(source, many, key, args, broadcast),
    do: success(source, Text.translatable(key <> ".multiple", args ++ [length(many)]), broadcast)

  @doc """
  `CommandResponseTracker.sendFeedback` over `tracked`, `[{element, value}]`:
  `key.single` for one element, `key.multiple` otherwise, broadcast; returns
  the sum of the values. Only elements of a value other than 0 count, all of
  them with `count: :any`.

  `single` makes the arguments of the element and the sum, `multiple` those
  of the count; `zero` is the error when nothing counts, `suffix` ends the key,
  and `broadcast: false` keeps it from the other operators.
  """
  def tracked(source, tracked, key, opts) do
    counted =
      if opts[:count] == :any, do: tracked, else: Enum.reject(tracked, &(elem(&1, 1) == 0))

    if counted == [] and opts[:zero], do: Error.fail!(opts[:zero])
    <<total::signed-32>> = <<Enum.sum(Enum.map(tracked, &elem(&1, 1)))::32>>

    message =
      case counted do
        [{element, _}] ->
          Text.translatable("#{key}.single#{opts[:suffix]}", opts[:single].(element, total))

        _ ->
          Text.translatable("#{key}.multiple#{opts[:suffix]}", opts[:multiple].(length(counted)))
      end

    success(source, message, Keyword.get(opts, :broadcast, true))
    total
  end

  defp show(%Source{silent: true}, _component), do: :ok

  # The console prints the English text (`sendSystemMessage` logs `getString`).
  defp show(%Source{sink: :log}, component), do: Logger.info(Render.string(component))

  defp show(%Source{kind: :console, sink: {:collect, pid, ref}}, component),
    do: send(pid, {ref, Render.string(component) <> "\n"})

  # RCON collects the text for its reply (`RconConsoleSource` appends each
  # message's string, without separators).
  defp show(%Source{sink: {:collect, pid, ref}}, component),
    do: send(pid, {ref, Render.string(component)})

  defp show(%Source{sink: {:components, pid, ref}}, component), do: send(pid, {ref, component})

  defp show(%Source{sink: {:player, pid}}, component), do: tell(%{pid: pid}, component)

  @doc "A system message to an online player."
  def tell(%{pid: pid}, component) do
    Valimc.Player.PlayerList.deliver(pid, {:chat, Text.encode(component)})
    :ok
  end

  # `broadcastToAdmins`: other operators see `[Name: message]`, and a player's
  # broadcast is also logged to the console (`log_admin_commands`).
  # `shouldInformAdmins`: the settings of RCON and the console, else the game rule.
  defp inform_admins?(%Source{kind: :rcon}), do: Valimc.config(:broadcast_rcon_to_ops) != false
  defp inform_admins?(%Source{kind: :console}), do: Valimc.config(:broadcast_console_to_ops)
  defp inform_admins?(_source), do: GameRules.get(:send_command_feedback)

  defp admins(%Source{silent: true}, _component), do: :ok

  defp admins(%Source{kind: :command_block} = source, component),
    do: if(GameRules.get(:command_block_output), do: broadcast(source, component))

  defp admins(source, component), do: broadcast(source, component)

  defp broadcast(source, component) do
    message =
      Text.translatable("chat.type.admin", [Source.display_name(source), component])
      |> Text.style([{"color", "gray"}, {"italic", true}])

    if not Source.console?(source) and GameRules.get(:log_admin_commands),
      do: Logger.info(Render.string(message))

    if inform_admins?(source) do
      for player <- Targets.online(source),
          source.sink != {:player, player.pid},
          Valimc.Admin.Permissions.operator?(player),
          do: tell(player, message)
    end
  end
end
