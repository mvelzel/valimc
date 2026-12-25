defmodule Valimc.Commands.CommandBlocks do
  @moduledoc """
  A command block minecart's command (`BaseCommandBlock.performCommand`,
  VMC-046b3), run in the calling worker for `World.Section.CommandCarts`: as
  the minecart, with a game master's permissions. What it says is kept as the
  minecart's last output, stamped with the time, and shown to operators while
  the `command_block_output` rule is on.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  @behaviour Valimc.World.Section.CommandCarts
  alias Valimc.Commands
  alias Valimc.Commands.{Source, Targets}
  alias Valimc.Text

  @impl true
  def run(%{section: section, uuid: uuid, command: command} = request) do
    case Targets.live(%{kind: :body, section: section, uuid: uuid}) do
      nil ->
        {0, nil}

      body ->
        ref = make_ref()

        source = %Source{
          level: 2,
          kind: :command_block,
          entity: body,
          name: body.name,
          position: request.position,
          rotation: request.rotation,
          dimension: elem(section, 0),
          sink: {:components, self(), ref},
          silent: not request.track
        }

        source =
          Source.with_callback(source, fn success, _ ->
            if success, do: send(self(), {ref, :ok})
          end)

        Commands.run(source, String.replace_prefix(command, "/", ""))
        collected(ref, 0, nil)
    end
  end

  defp collected(ref, successes, output) do
    receive do
      {^ref, :ok} -> collected(ref, successes + 1, output)
      {^ref, message} -> collected(ref, successes, stamped(message))
    after
      0 -> {successes, output}
    end
  end

  defp stamped(message) do
    time = Calendar.strftime(NaiveDateTime.local_now(), "%H:%M:%S")
    Text.append(Text.literal("[" <> time <> "] "), message)
  end
end
