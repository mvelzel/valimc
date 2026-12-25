defmodule Valimc.Net.Listener do
  @moduledoc """
  The game port: one listen socket and `:acceptors` acceptor processes. An
  accept error other than a closed socket (out of descriptors, `system_limit`,
  an aborted connection) backs off and accepts again, so a burst of
  connections never stops the listener or the application (VMC-077a).
  """
  use GenServer
  require Logger

  # Back-off after a failed accept: doubles from 10 ms up to 1 s; a success resets it.
  @first_backoff 10
  @max_backoff 1000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def port, do: GenServer.call(__MODULE__, :port)
  @impl true
  def init(_) do
    {:ok, socket} =
      :gen_tcp.listen(Valimc.config(:port), [
        :binary,
        packet: :raw,
        active: false,
        ip: Valimc.config(:ip),
        reuseaddr: true,
        nodelay: true,
        backlog: 1024,
        # A network that stalls for seconds is no reason to end a game: vanilla
        # waits fifteen for a sign of life (VMC-057b).
        send_timeout: 15_000,
        send_timeout_close: true
      ])

    {:ok, {_, port}} = :inet.sockname(socket)

    for _ <- 1..Valimc.config(:acceptors),
        do: spawn_link(fn -> accept_loop(fn -> :gen_tcp.accept(socket) end, &start/1) end)

    Logger.info(
      "ValiMC #{Valimc.version()} listening on #{:inet.ntoa(Valimc.config(:ip))}:#{port}"
    )

    {:ok, %{socket: socket, port: port}}
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  @doc """
  Accept with `accept` and hand each socket to `start` until the listen socket
  closes; errors back off and retry. Shared by RCON.
  """
  def accept_loop(accept, start, backoff \\ nil) do
    case accept.() do
      {:ok, socket} ->
        start.(socket)
        accept_loop(accept, start, nil)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        backoff = if backoff, do: min(backoff * 2, @max_backoff), else: @first_backoff
        if backoff == @first_backoff, do: Logger.warning("Accept failed: #{inspect(reason)}")
        Valimc.Data.Metrics.add(:accept_errors)
        Process.sleep(backoff)
        accept_loop(accept, start, backoff)
    end
  end

  @doc """
  Whether a connection from `address` may start: at most
  `:max_logins_per_address` of one public address are open before play
  (VMC-057a), so one host cannot hold every place. Private and local addresses
  are proxies, port forwarders and tests, which carry everyone's connections.
  """
  def admits?(address) do
    limit = Valimc.config(:max_logins_per_address)

    limit == 0 or not public?(address) or
      length(Registry.lookup(Valimc.PendingLogins, address)) < limit
  end

  @doc "The calling connection counts for its address until it plays (`playing/1`) or ends."
  def pending(socket) do
    with {:ok, address} <- address(socket), true <- public?(address) do
      {:ok, _} = Registry.register(Valimc.PendingLogins, address, nil)
    end

    :ok
  end

  def playing(socket) do
    with {:ok, address} <- address(socket),
         do: Registry.unregister(Valimc.PendingLogins, address)

    :ok
  end

  defp address(socket) do
    with {:ok, {address, _port}} <- :inet.peername(socket), do: {:ok, address}
  end

  defp public?({127, _, _, _}), do: false
  defp public?({10, _, _, _}), do: false
  defp public?({192, 168, _, _}), do: false
  defp public?({172, b, _, _}) when b in 16..31, do: false

  defp public?({0, 0, 0, 0, 0, 0xFFFF, _, _} = mapped),
    do: public?(:inet.ipv4_mapped_ipv6_address(mapped))

  defp public?({0, 0, 0, 0, 0, 0, 0, 1}), do: false

  defp public?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF or a in 0xFE80..0xFEBF,
    do: false

  defp public?(_), do: true

  defp start(socket) do
    with {:ok, address} <- address(socket), true <- admits?(address) do
      connect(socket)
    else
      _ ->
        Valimc.Data.Metrics.add(:connections_refused)
        :gen_tcp.close(socket)
    end
  end

  defp connect(socket) do
    case DynamicSupervisor.start_child(
           Valimc.ConnectionSupervisor,
           {Valimc.Net.Connection, socket}
         ) do
      {:ok, pid} ->
        case :gen_tcp.controlling_process(socket, pid) do
          :ok ->
            send(pid, :activate)

          _ ->
            :gen_tcp.close(socket)
            Process.exit(pid, :shutdown)
        end

      _ ->
        :gen_tcp.close(socket)
    end
  end
end
