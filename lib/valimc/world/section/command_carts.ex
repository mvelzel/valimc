defmodule Valimc.World.Section.CommandCarts do
  @moduledoc """
  What a section's command block minecarts do (`MinecartCommandBlock`,
  `BaseCommandBlock`, VMC-046b3): on an activator rail with power they run
  their command, at most every fourth tick.

  A command reaches other owners, so it never runs in the group: a worker of
  `Valimc.CommandWorkers` runs it through the module the `:block_commands`
  setting names (`c:run/1`) and reports its successes and last message back
  to the minecart, wherever it is by then. Vanilla runs it within the tick.
  """
  import Valimc.World.Section
  alias Valimc.Entity.Store
  alias Valimc.World
  alias Valimc.World.{GameRules, Region}

  @doc """
  Run a request's `command` as the minecart `uuid` of `section` at `position`
  with `rotation`: how many of its commands succeeded and its last message, a
  text component or nil; without `track` it says nothing.
  """
  @callback run(%{
              section: tuple(),
              uuid: binary(),
              position: {float(), float(), float()},
              rotation: {float(), float()},
              command: String.t(),
              track: boolean()
            }) :: {non_neg_integer(), term() | nil}

  # `MinecartCommandBlock.ACTIVATION_DELAY`.
  @delay 4

  @doc "Minecart `id` ran on an activator rail with `power` (nil: on none)."
  def activated(state, id, true) do
    case state.entities.store.entries[id] do
      %{body: %{data: %{command: _, idle: idle}}} = entry when idle >= @delay ->
        perform(state, id, entry)

      _ ->
        state
    end
  end

  def activated(state, _id, _power), do: state

  # `performCommand`.
  defp perform(state, id, %{entity: e, body: %{data: data} = body}) do
    now = state.game_tick
    works = GameRules.get(:command_blocks_work) and data.command != ""

    data =
      cond do
        now == data.ran ->
          data

        String.downcase(data.command) == "searge" ->
          %{data | output: Valimc.Text.literal("#itzlipofutzli"), successes: 1}

        true ->
          if works, do: start(state, e, body)
          output = if works, do: nil, else: data.output
          ran = if data.updates, do: now, else: nil
          %{data | successes: 0, output: output, ran: ran}
      end

    put(state, id, %{body | data: %{data | idle: 0}})
  end

  # Past the workers' limit it does nothing, as a command that failed.
  defp start(state, e, %{data: data} = body) do
    runner = Valimc.config(:block_commands)
    section = route_key(state)

    request = %{
      section: section,
      uuid: e.uuid,
      position: {e.x * 1.0, e.y * 1.0, e.z * 1.0},
      rotation: {body.yaw, body.pitch},
      command: data.command,
      track: data.track
    }

    Task.Supervisor.start_child(Valimc.CommandWorkers, fn ->
      report(section, e.uuid, {:command_ran, data.command, runner.run(request)})
    end)
  end

  # To the minecart where it was, else to the section it went to.
  defp report(section, uuid, action) do
    with :gone <- tell(section, uuid, action) do
      Enum.find_value(World.entities(elem(section, 0)), fn {section, view} ->
        if view.uuid == uuid, do: tell(section, uuid, action)
      end)
    end
  end

  defp tell(section, uuid, action) do
    case World.existing_owner(section) do
      {:ok, owner} -> Region.ride(owner, uuid, action)
      _ -> :gone
    end
  end

  @doc """
  What minecart `id`'s command did (`{:command_ran, command, {successes,
  output}}`), unless it has another by now, or what a player set
  (`{:command, command, track}`, `handleSetCommandMinecart`).
  """
  def put(state, id, %{body: %{data: data} = body}, {:command_ran, command, {successes, output}}) do
    if data.command == command do
      output = if data.track, do: output, else: data.output
      put(state, id, %{body | data: %{data | successes: successes, output: output}})
    else
      state
    end
  end

  def put(state, id, %{body: %{data: data} = body}, {:command, command, track}) do
    data = %{data | command: command, track: track, successes: 0}
    put(state, id, %{body | data: if(track, do: data, else: %{data | output: nil})})
  end

  defp put(state, id, body),
    do: put_entities(state, Store.change_body(state.entities.store, id, body))
end
