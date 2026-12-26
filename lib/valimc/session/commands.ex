defmodule Valimc.Session.Commands do
  @moduledoc """
  Chat throttling and chat commands (VMC-069, VMC-053, VMC-077a).

  A command runs as the connection's `:command` job (`Valimc.Player.Jobs`): a
  task of `Valimc.CommandWorkers` with a snapshot of the player as its source
  (`Valimc.Commands.run/2`), so an owner that is slow or gone never blocks or
  kills the connection. The connection keeps handling packets meanwhile; the
  command changes its player through `{:command_op, …}` calls like any other
  target's and sends feedback through the mailbox. Commands run one at a time
  in the order they arrived; up to eight wait behind the running one. A command
  that crashes, exits or outlives its deadline ends as `command.failed`.

  Suggestions (`command_suggestion`) run the same way as a `:suggestion` job,
  since providers read owners (admin lists, stopwatches). While one runs, only
  the latest request waits: the client keeps only the answer to its latest id.
  """

  import Valimc.Protocol.Codec, only: [reject: 2]
  alias Valimc.Session.ChatThrottle
  alias Valimc.Commands.{Feedback, Source, Structures, Tests}
  alias Valimc.Text
  alias Valimc.Player.Jobs

  @queue 8
  @deadline 60_000

  @doc """
  Counts a chat message (`:chat_throttle`) or a command (`:command_throttle`): too many
  at once disconnect a player who is no operator.
  """
  def throttle(state, kind) do
    seconds =
      Valimc.config(
        if kind == :chat_throttle, do: :chat_spam_seconds, else: :command_spam_seconds
      )

    {verdict, throttle} = ChatThrottle.record(Map.fetch!(state, kind), seconds)

    if verdict == :spam and not Valimc.Admin.Permissions.operator?(state.player),
      do: reject(state, Text.message("disconnect.spam")),
      else: Map.put(state, kind, throttle)
  end

  @doc """
  Run `input` (a command without `/`, one with the messages its player signed as
  `{:signed, command, messages}`, a game rule screen request, a question for
  data (F3+I), a picked player's profile, a structure or jigsaw block's button or a clicked sign's command) now, or after the commands before it.
  """
  def command(state, input) do
    case Jobs.get(state.jobs, :command) do
      nil ->
        start(state, input, [])

      %{queue: queue} when length(queue) >= @queue ->
        Feedback.failure(Source.player(state), Text.literal("Too many commands at once"))
        state

      %{queue: queue} ->
        %{state | jobs: Jobs.update(state.jobs, :command, %{queue: queue ++ [input]})}
    end
  end

  defp start(state, input, queue) do
    source = source(state, input)

    task = Task.Supervisor.async_nolink(Valimc.CommandWorkers, fn -> run(source, input) end)

    {jobs, _job} =
      Jobs.track(state.jobs, :command, task,
        timeout: @deadline,
        data: %{queue: queue, input: input}
      )

    %{state | jobs: jobs}
  end

  # A clicked sign's command runs as the player from the sign, silently, with a
  # game master's permissions (`SignBlockEntity.createCommandSourceStack`).
  defp source(state, {:sign, {x, y, z}, _command}),
    do: %{
      Source.player(state)
      | level: 2,
        position: {x + 0.5, y + 0.5, z + 0.5},
        rotation: {0.0, 0.0},
        silent: true
    }

  defp source(state, {:signed, _command, messages}),
    do: %{Source.player(state) | signed: messages}

  defp source(state, _input), do: Source.player(state)

  # A chat command, or a request of the client's game rule screen (VMC-006d),
  # which runs in the same queue: it reads and writes the world's settings.
  defp run(source, :game_rule_values), do: Valimc.Commands.World.game_rule_values(source)

  defp run(source, {:set_game_rules, entries}),
    do: Valimc.Commands.World.set_game_rules(source, entries)

  defp run(source, {:tag_query, id, target}),
    do: Valimc.Commands.TagQuery.answer(source, id, target)

  defp run(source, {:profile, id}), do: Valimc.Commands.FetchProfile.picked(source, id)

  defp run(source, {kind, _, _} = action) when kind == :structure_block,
    do: Structures.run(source, action)

  defp run(source, {:jigsaw_generate, _, _, _} = action), do: Structures.run(source, action)
  defp run(source, {:test_instance, action, at}), do: Tests.press(source, action, at)

  defp run(source, {:sign, _position, command}),
    do: Valimc.Commands.run(source, String.replace_prefix(command, "/", ""))

  defp run(source, {:signed, command, _messages}), do: Valimc.Commands.run(source, command)
  defp run(source, input), do: Valimc.Commands.run(source, input)

  defp label(input) when is_binary(input), do: "/" <> input
  defp label({:signed, command, _messages}), do: "/" <> command
  defp label({:sign, position, command}), do: "sign at #{inspect(position)}: #{command}"
  defp label({:structure_block, action, at}), do: "structure block #{action} at #{inspect(at)}"
  defp label({:jigsaw_generate, at, _, _}), do: "jigsaw block at #{inspect(at)}"
  defp label({:test_instance, _, at}), do: "test instance block at #{inspect(at)}"
  defp label(:game_rule_values), do: "game rule values"
  defp label({:tag_query, _id, target}), do: "data of #{inspect(target)}"
  defp label({:profile, id}), do: "profile of #{id}"
  defp label({:set_game_rules, _entries}), do: "set game rules"

  @doc "Answer the suggestion request `id` for `text`, now or after the one running."
  def suggest(state, id, text) do
    case Jobs.get(state.jobs, :suggestion) do
      nil ->
        source = Source.player(state)

        task =
          Task.Supervisor.async_nolink(Valimc.CommandWorkers, fn ->
            Valimc.Commands.Suggestions.packet(
              id,
              Valimc.Commands.Suggestions.suggest(text, source)
            )
          end)

        {jobs, _job} =
          Jobs.track(state.jobs, :suggestion, task, timeout: 5000, data: %{next: nil})

        %{state | jobs: jobs}

      _running ->
        %{state | jobs: Jobs.update(state.jobs, :suggestion, %{next: {id, text}})}
    end
  end

  @doc "The suggestion `job` ended with `packet` (nil when it failed); the latest waiting one starts."
  def suggested(state, job, packet) do
    if packet, do: Valimc.Protocol.Codec.send_packets(state, [packet])

    case job.next do
      nil -> state
      {id, text} -> suggest(state, id, text)
    end
  end

  @doc "The command `job` ended (`outcome`: `:ok`, or why it failed); the next one starts."
  def finished(state, job, outcome) do
    if outcome != :ok do
      reason = if outcome == :timeout, do: "timed out", else: Exception.format_exit(outcome)
      Valimc.Commands.failed(source(state, job.input), reason, "#{label(job.input)}: #{reason}")
    end

    case job.queue do
      [] -> state
      [next | rest] -> start(state, next, rest)
    end
  end
end
