defmodule Valimc.Net.Auth.ServiceKeys do
  @moduledoc """
  Mojang's public keys for players' chat keys (`ServicesKeySet`, VMC-009): fetched at
  the start of a server in online mode and once a day after, sooner while that fails.
  They go to `Valimc.Protocol.SignedChat.put_services_keys/1`, where sessions read them;
  until they are there no chat session counts and signed chat is not required.
  """
  use GenServer
  require Logger
  alias Valimc.Net.Auth.{Discovery, DiscoveryDocument, HTTP, JSON}
  alias Valimc.Protocol.SignedChat

  @timeout 10_000
  @max_keys 16

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    if Valimc.config(:online_mode), do: send(self(), :fetch)
    {:ok, %{loaded: false, failures: 0, job: nil}}
  end

  @impl true
  def handle_info(:fetch, %{job: nil} = state) do
    {_pid, ref} = spawn_monitor(fn -> exit({:fetched, fetch()}) end)
    {:noreply, %{state | job: ref}}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{job: ref} = state) do
    state =
      case reason do
        {:fetched, {:ok, keys}} ->
          SignedChat.put_services_keys(keys)
          %{state | loaded: true, failures: 0}

        _ ->
          Logger.warning("Mojang's keys for signed chat are unavailable; trying again later")
          %{state | failures: min(state.failures + 1, 6)}
      end

    delay = DiscoveryDocument.retry_delay(state.failures == 0, max(state.failures - 1, 0))
    Process.send_after(self(), :fetch, delay)
    {:noreply, %{state | job: nil}}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp fetch do
    deadline = System.monotonic_time(:millisecond) + @timeout

    with {:ok, url} <- Discovery.endpoint(deadline, :public_keys),
         {:ok, 200, body} <- HTTP.get(url, deadline),
         do: decode(body)
  end

  @doc "The keys for players' chat keys in a `publickeys` answer."
  def decode(body) do
    with {:ok, %{"playerCertificateKeys" => entries}} when length(entries) in 1..@max_keys <-
           JSON.decode(body) do
      {:ok, for(%{"publicKey" => key} <- entries, do: SignedChat.rsa_key!(Base.decode64!(key)))}
    else
      _ -> {:error, :invalid_keys}
    end
  rescue
    _ -> {:error, :invalid_keys}
  end
end
