defmodule Valimc.World.Hold do
  @moduledoc """
  Chunks held for a while by what is in the world itself (VMC-097h), with no
  process behind it: the timed tickets (`Valimc.World.Tickets`) of a pearl in
  flight and of a portal something came out of. A section that does not run yet
  is started by a worker, not by the group that asks.
  """
  alias Valimc.Data.Grid
  alias Valimc.World.{Directory, Region}

  @doc """
  What travelled through a portal arrives at `target`: vanilla's `PORTAL`
  ticket of radius 3 (`Entity.placePortalTicket`), 300 ticks. Entities tick in
  the chunk it is in and those around it, the two rings outside are loaded.
  """
  def portal(%{dimension: dimension, x: x, z: z}) do
    chunk = Grid.chunk_key(x, z)
    ticket(dimension, {:portal, chunk}, :portal, around(chunk, 1))
    ticket(dimension, {:portal, chunk}, :portal_area, around(chunk, 3))
  end

  @doc """
  Pearl `uuid` flies in `chunk`: vanilla's `ENDER_PEARL` ticket of radius 2,
  40 ticks. Only its own chunk ticks entities.
  """
  def pearl(dimension, uuid, chunk) do
    ticket(dimension, {:pearl, uuid}, :ender_pearl, around(chunk, 2))
    ticket(dimension, {:pearl, uuid}, :pearl_flight, [chunk])
  end

  defp around({cx, cz}, reach),
    do: for(x <- (cx - reach)..(cx + reach), z <- (cz - reach)..(cz + reach), do: {x, z})

  defp ticket(dimension, holder, type, chunks) do
    for {key, chunks} <- Enum.group_by(chunks, &Grid.region_key/1) do
      section = Grid.section(dimension, key, :section)

      case Directory.lookup(section) do
        {pid, _, _} ->
          Region.ticket(pid, key, type, chunks, holder)

        nil ->
          Task.Supervisor.start_child(Valimc.TransferWorkers, fn ->
            with {:ok, pid} <- Valimc.World.region(section),
                 do: Region.ticket(pid, key, type, chunks, holder)
          end)
      end
    end

    :ok
  catch
    # The worker pool is full or gone: a pearl asks again, a portal's
    # arrival goes without.
    :exit, _ -> :ok
  end
end
