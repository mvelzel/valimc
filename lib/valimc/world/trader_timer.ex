defmodule Valimc.World.TraderTimer do
  @moduledoc """
  When a wandering trader is tried for (VMC-097d), the server's one timer as
  vanilla's `WanderingTraderData`: every 1200 ticks its delay (24000 at first)
  runs down by 1200; when it is up it starts again and, with its chance in a
  hundred (25, rising by 25 to 75 each time, back to 25 when a trader comes),
  one player of the overworld is drawn and a trader tried for near them one
  time in ten.

  Every overworld group with players tells of each 1200 ticks as it reaches
  them, with where its players are (`due/2`); the first starts the count. When
  a try is due the timer waits a second for the other groups, draws among all
  their players, and sends the group of the one drawn `{:trader_try,
  position}`; that group's `Valimc.World.TraderSpawner` does it and says with
  `came/0` that a trader came. While nobody is there, nothing counts.

  The delay and the chance are saved to the world's `wandering_trader.json`
  as they change, once a minute.
  """
  use GenServer
  alias Valimc.Storage.DurableFile

  @every 1200
  @delay 24_000
  @chance 25
  @gather_ms 1000

  @doc "A new world's: `spawn_delay` ticks to go and a `spawn_chance` in a hundred."
  def new, do: %{spawn_delay: @delay, spawn_chance: @chance}

  @doc "The timer saved in the world at `base`."
  def read(base) do
    with base when is_binary(base) <- base,
         {:ok, text} <- File.read(path(base)),
         {:ok, %{"spawn_delay" => delay, "spawn_chance" => chance}}
         when is_integer(delay) and is_integer(chance) <- JSON.decode(text) do
      %{spawn_delay: delay, spawn_chance: chance}
    else
      _ -> new()
    end
  end

  @doc "Saves the timer in the world at `base`."
  def write(base, timer), do: DurableFile.write(path(base), JSON.encode!(timer))

  @doc """
  The calling group's players stand at `positions` at game tick `tick`; `told`
  is what this returned for its last tick (nil at first).
  """
  def due(told, tick, positions) do
    period = div(tick, @every)
    if period != told, do: GenServer.cast(__MODULE__, {:due, period, self(), positions})
    period
  end

  @doc "A trader came of the last try."
  def came, do: GenServer.cast(__MODULE__, :came)

  @doc """
  The `timer` 1200 ticks on, with a `roll` of 0 to 99: `{whether to try,
  timer}`.
  """
  def count(%{spawn_delay: delay} = timer, _roll) when delay > @every,
    do: {false, %{timer | spawn_delay: delay - @every}}

  def count(%{spawn_chance: chance} = timer, roll) do
    {roll <= chance,
     %{timer | spawn_delay: @delay, spawn_chance: (chance + @chance) |> max(@chance) |> min(75)}}
  end

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts),
    do: {:ok, %{timer: read(Valimc.config(:world_path)), period: nil, players: nil}}

  @impl true
  def handle_cast({:due, period, group, positions}, %{period: period, players: players} = state) do
    # Another group's players while a try waits for them.
    here = for at <- positions, do: {group, at}
    {:noreply, %{state | players: players && here ++ players}}
  end

  # The first told of after a start only says where the count stands.
  def handle_cast({:due, period, _, _}, %{period: nil} = state),
    do: {:noreply, %{state | period: period}}

  def handle_cast({:due, period, _, _}, %{period: last} = state) when period < last,
    do: {:noreply, state}

  def handle_cast({:due, period, group, positions}, state) do
    {try?, timer} = count(state.timer, :rand.uniform(100) - 1)
    save(timer)
    if try?, do: Process.send_after(self(), :draw, @gather_ms)
    players = if try?, do: for(at <- positions, do: {group, at})
    {:noreply, %{state | timer: timer, period: period, players: players}}
  end

  def handle_cast(:came, state) do
    timer = %{state.timer | spawn_chance: @chance}
    save(timer)
    {:noreply, %{state | timer: timer}}
  end

  @impl true
  def handle_info(:draw, %{players: players} = state) do
    if players not in [nil, []] and :rand.uniform(10) == 1 do
      {group, at} = Enum.random(players)
      send(group, {:trader_try, at})
    end

    {:noreply, %{state | players: nil}}
  end

  defp save(timer) do
    with base when is_binary(base) <- Valimc.config(:world_path), do: write(base, timer)
    :ok
  end

  defp path(base), do: Path.join(base, "wandering_trader.json")
end
