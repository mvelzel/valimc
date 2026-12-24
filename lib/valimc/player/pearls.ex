defmodule Valimc.Player.Pearls do
  @moduledoc """
  The ender pearls a player has in flight (VMC-097h, `ServerPlayer.enderPearls`),
  kept in its session so that they leave and come back with it.

  A pearl flies in its section, which reports it here
  (`Valimc.World.Section.Pearls`): `player.pearls` is `%{uuid => %{dimension,
  record, age}}`, `age` the ticks since the last report. The player's file has
  them (`ender_pearls`), and one that joins puts its pearls back where they
  were, with their tickets, from a worker: their sections may have to load.
  One that is no longer reported is gone.
  """
  alias Valimc.Data.Grid
  alias Valimc.World.{Hold, Region, View}

  # Ticks without a report until a pearl counts as gone; a pearl put back may
  # wait for its chunk to load.
  @silence 200
  @deadline 30_000

  @doc "What the player's file has of its `player.pearls`."
  def saved(pearls),
    do: Map.new(pearls, fn {uuid, pearl} -> {uuid, {pearl.dimension, pearl.record}} end)

  @doc "`player.pearls` of a file's: they fly again from the first tick."
  def loaded(saved) do
    Map.new(saved, fn {uuid, {dimension, record}} ->
      {uuid, %{dimension: dimension, record: record, age: :saved}}
    end)
  end

  @doc "A section's report of pearl `uuid`."
  def report(state, uuid, nil), do: update(state, &Map.delete(&1, uuid))

  def report(state, uuid, {dimension, record}),
    do: update(state, &Map.put(&1, uuid, %{dimension: dimension, record: record, age: 0}))

  @doc "One player tick."
  def tick(%{player: %{pearls: pearls}} = state) when pearls != %{} do
    back = for {uuid, %{age: :saved} = pearl} <- pearls, do: {uuid, pearl}
    if back != [], do: fly(back, state.player.entity_id)

    update(state, fn pearls ->
      for {uuid, pearl} <- pearls,
          age = if(pearl.age == :saved, do: 0, else: pearl.age + 1),
          age <= @silence,
          into: %{},
          do: {uuid, %{pearl | age: age}}
    end)
  end

  def tick(state), do: state

  defp update(state, fun),
    do: %{state | player: Map.update(state.player, :pearls, fun.(%{}), fun)}

  # `ServerPlayer.loadAndSpawnEnderPearl`.
  defp fly(pearls, id) do
    for {uuid, %{dimension: dimension, record: record}} <- pearls do
      record = put_in(record.data.owner.id, id)

      Task.Supervisor.start_child(Valimc.TransferWorkers, fn ->
        Valimc.World.Dimension.within(dimension, fn ->
          chunk = Grid.chunk_key(record.x, record.z)
          Hold.pearl(dimension, uuid, chunk)
          deadline = System.monotonic_time(:millisecond) + @deadline

          with {:ok, _} <- View.await(View.new(dimension), [chunk], :ender_pearl, deadline),
               :ok <- place(Grid.section(dimension, chunk), record, deadline) do
            Hold.pearl(dimension, uuid, chunk)
          else
            error ->
              require Logger
              Logger.warning("A returning player's ender pearl is lost: #{inspect(error)}")
          end
        end)
      end)
    end
  end

  defp place(section, record, deadline) do
    with {:ok, owner} <- Valimc.World.owner(section),
         :ok <- Region.drop_items(owner, [record]) do
      :ok
    else
      {:error, {:retry, _}} = error ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(20)
          place(section, record, deadline)
        else
          error
        end

      error ->
        error
    end
  end
end
