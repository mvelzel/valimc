defmodule Valimc.World.CommandRuns do
  @moduledoc """
  Commands the world itself runs: command blocks' (VMC-053r2) and command
  block minecarts'. A group never runs one. It hands a run to its runner, a
  process of the command context (`Valimc.Commands.BlockRuns`) that this module
  only knows as the function that gives a group's runner (`runner/1`).

  A run is `%{key, repeat, next}`: who runs, whether it is one of a repeating
  block (which waits for its last run), and the first thing to do, `t:next/0`.
  """
  alias Valimc.Data.Grid
  alias Valimc.World.Region

  @typedoc """
  What a run does next: `{:run, job}`, a command with what follows it, or
  `{:step, dimension, position, request}`, a question to the section there
  (`step/3`), whose answer is the next thing, or `{:structure, dimension,
  position}`, what a structure block with power does; `:done` ends it.

  A job is `%{command, time, track, name, dimension, position, rotation,
  then}`: `name` a component, `track` whether what it says is kept, `then` the
  function of `{successes, output}` that gives what is next.
  """
  @type next ::
          {:run, map()}
          | {:step, atom(), tuple(), term()}
          | {:structure, atom(), tuple()}
          | :done

  # A group is busy or changes hands for a few milliseconds at a time.
  @tries 100

  @doc "Names the function that gives the runner of the calling group."
  def runner(fun) when is_function(fun, 0), do: :persistent_term.put(__MODULE__, fun)

  @doc "Hands a run to the calling group's runner, which runs a group's in order."
  def run(run) do
    with fun when fun != nil <- :persistent_term.get(__MODULE__, nil),
         pid when is_pid(pid) <- fun.(),
         do: send(pid, {:run, run})

    :ok
  end

  @doc "What the section at `position` answers to `request`; `:done` where none is loaded."
  def step(dimension, position, request), do: step(dimension, position, request, @tries)

  defp step(dimension, {x, _, z} = position, request, tries) do
    section = Grid.section(dimension, Grid.chunk_key(x, z))

    with {:ok, {pid, epoch}} <- Valimc.World.existing_owner(section),
         {:ok, next} <- Region.call(pid, {:command_block, epoch, position, request}, 5_000) do
      next
    else
      {:error, {:retry, _}} when tries > 0 ->
        Process.sleep(5)
        step(dimension, position, request, tries - 1)

      {:error, _} ->
        :done
    end
  end
end
