defmodule Valimc.Net.Auth.Profiles do
  @moduledoc """
  Players' profiles by name or id, asked of Mojang (`ProfileResolver.Cached`, VMC-053r5).
  `fetch/1` blocks its caller for at most five seconds. What it was told, a profile or that
  there is none, it keeps for ten minutes. This process only owns the table of these.
  A server in offline mode has no routes to Mojang and asks nobody.
  """
  use GenServer
  alias Valimc.Admin.Lists
  alias Valimc.Net.Auth.{Profile, SessionService}

  @kept_ms 600_000
  @most 256
  @timeout_ms 5000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "`{:ok, %{uuid, name, properties}}`, `:unknown` or `{:error, reason}` of `{:name, name}` or `{:id, uuid}`."
  def fetch({:id, <<_::128>>} = asked), do: cached(asked, &SessionService.profile(asked, &1))

  def fetch({:name, name}) do
    if Profile.valid_name?(name),
      do: cached({:name, String.downcase(name)}, &by_name(name, &1)),
      else: :unknown
  end

  # The names of those who were here are known already.
  defp by_name(name, deadline) do
    known =
      with :unknown <- Lists.resolve(name), do: SessionService.profile({:name, name}, deadline)

    with {:ok, %{uuid: uuid}} <- known, do: fetch({:id, uuid})
  end

  defp cached(asked, ask) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(__MODULE__, asked) do
      [{_, answer, until}] when until > now ->
        answer

      _ ->
        answer = ask.(now + @timeout_ms)
        if not match?({:error, _}, answer), do: keep(asked, answer, now)
        answer
    end
  end

  defp keep(asked, answer, now) do
    if :ets.info(__MODULE__, :size) >= @most do
      :ets.select_delete(__MODULE__, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
      if :ets.info(__MODULE__, :size) >= @most, do: :ets.delete_all_objects(__MODULE__)
    end

    :ets.insert(__MODULE__, {asked, answer, now + @kept_ms})
  end

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end
end
