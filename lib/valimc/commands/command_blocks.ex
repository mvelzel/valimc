defmodule Valimc.Commands.CommandBlocks do
  @moduledoc """
  A command block minecart's command (`BaseCommandBlock.performCommand`,
  VMC-046b3), run in the calling worker for `World.Section.CommandCarts`: as
  the minecart, with a game master's permissions. What it says is kept as the
  minecart's last output, stamped with the time, and shown to operators while
  the `command_block_output` rule is on. Enchantments' functions (`RunFunction`,
  VMC-008c4) run here too.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  @behaviour Valimc.World.Section.CommandCarts
  @behaviour Valimc.World.Section.Enchanted
  alias Valimc.Commands
  alias Valimc.Commands.{Functions, Source, Targets}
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

  @impl true
  def function(%{name: name, uuid: uuid, dimension: dimension} = request) do
    source = %{Source.console() | level: 2, silent: true}

    with {:function, %{} = function} <- {:function, Functions.get(name)},
         %{} = entity <- Targets.by_id(%{source | dimension: dimension}, uuid) do
      source = %{
        Source.with_entity(source, entity)
        | dimension: dimension,
          position: request.position,
          rotation: request.rotation
      }

      Functions.run(function, source)
    else
      {:function, nil} ->
        require Logger
        Logger.error("An enchantment runs the function #{name}, which does not exist")

      _ ->
        :ok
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
