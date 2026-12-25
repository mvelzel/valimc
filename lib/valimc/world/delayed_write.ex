defmodule Valimc.World.DelayedWrite do
  @moduledoc """
  The files of what one owner publishes (VMC-053q3): a task writes the parts
  that changed a second (or `delay`) after the change, so that no command waits for a disk,
  and the owner itself writes the rest as it stops (`flush/1`).

  The owner keeps the struct and gives it its unknown messages (`handle/2`).
  `write` gets the changed parts, whatever the owner calls them; nil writes
  nothing (a world without a directory).
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  @write_after 1_000

  defstruct write: nil, delay: @write_after, dirty: MapSet.new(), timer: nil, writer: nil

  def new(write, delay \\ @write_after), do: %__MODULE__{write: write, delay: delay}

  @doc "`parts` have changed."
  def changed(%{write: nil} = writes, _parts), do: writes

  def changed(writes, parts),
    do: schedule(%{writes | dirty: Enum.into(parts, writes.dirty)})

  @doc "The struct after a message of the owner's mailbox, its own or not."
  def handle(%{writer: nil} = writes, :delayed_write) do
    %{write: write, dirty: dirty} = writes
    task = Task.Supervisor.async_nolink(Valimc.TransferWorkers, fn -> write.(dirty) end)
    %{writes | timer: nil, dirty: MapSet.new(), writer: {task.ref, dirty}}
  end

  def handle(writes, :delayed_write), do: %{writes | timer: nil}

  def handle(%{writer: {ref, _}} = writes, {ref, :ok}) do
    Process.demonitor(ref, [:flush])
    schedule(%{writes | writer: nil})
  end

  # A write that failed is tried again with the next.
  def handle(%{writer: {ref, parts}} = writes, {:DOWN, ref, :process, _, _}),
    do: schedule(%{writes | writer: nil, dirty: MapSet.union(writes.dirty, parts)})

  def handle(writes, _message), do: writes

  @doc "Writes what is left, after the task's own write, whose file must not replace it."
  def flush(%{write: nil}), do: :ok

  def flush(%{write: write, dirty: dirty, writer: writer}) do
    unwritten =
      with {ref, parts} <- writer do
        receive do
          {^ref, :ok} -> MapSet.new()
          {:DOWN, ^ref, :process, _, _} -> parts
        after
          5_000 -> parts
        end
      else
        nil -> MapSet.new()
      end

    parts = MapSet.union(dirty, unwritten)
    if MapSet.size(parts) > 0, do: write.(parts), else: :ok
  end

  defp schedule(%{timer: nil, writer: nil} = writes) do
    if MapSet.size(writes.dirty) == 0,
      do: writes,
      else: %{writes | timer: Process.send_after(self(), :delayed_write, writes.delay)}
  end

  defp schedule(writes), do: writes
end
