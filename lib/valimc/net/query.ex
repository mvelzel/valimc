defmodule Valimc.Net.Query do
  @moduledoc """
  The query protocol for server lists and monitors (VMC-010h), vanilla's
  `QueryThreadGs4`: off unless `enable-query`, over UDP on `query.port` (25565).

  A client asks for a challenge (type 9) and sends it back with each request (type 0): a
  short one for the numbers, a longer one for everything with the players' names, built
  at most every five seconds. A challenge lasts thirty seconds; at most `@challenges`
  addresses hold one, so forged senders fill nothing.
  """
  use GenServer
  require Logger
  alias Valimc.Player.PlayerList

  @challenge_ms 30_000
  @fresh_ms 5_000
  @challenges 4096
  @active 100

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The port it listens on (tests listen on port 0)."
  def port, do: GenServer.call(__MODULE__, :port)

  @doc "A server without any challenge."
  def new, do: %{challenges: %{}, pruned: 0, everything: {nil, nil}}

  @impl true
  def init(opts) do
    port = Keyword.get(opts, :port, Valimc.config(:query_port))
    ip = Valimc.config(:ip)

    case port in 0..65_535 && :gen_udp.open(port, [:binary, ip: ip, active: @active]) do
      {:ok, socket} ->
        {:ok, port} = :inet.port(socket)
        Logger.info("Query running on #{:inet.ntoa(ip)}:#{port}")
        {:ok, Map.merge(new(), %{socket: socket, port: port})}

      reason ->
        Logger.warning("Unable to initialise query system on port #{port}: #{inspect(reason)}")
        :ignore
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  @impl true
  def handle_info({:udp, socket, address, port, packet}, %{socket: socket} = state) do
    now = System.monotonic_time(:millisecond)
    {reply, state} = answer(state, {address, port}, packet, now, &facts/0, &challenge/0)
    if reply, do: :gen_udp.send(socket, address, port, reply)
    {:noreply, state}
  end

  def handle_info({:udp_passive, socket}, %{socket: socket} = state) do
    :inet.setopts(socket, active: @active)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp challenge, do: :rand.uniform(0x1000000) - 1

  defp facts do
    ip = Valimc.config(:ip)

    %{
      name: Valimc.config(:motd),
      version: Valimc.version(),
      world: Path.basename(Valimc.config(:world_path) || ""),
      players: PlayerList.names(),
      max: Valimc.config(:max_players),
      port: Valimc.config(:port),
      ip: to_string(:inet.ntoa(if(ip == {0, 0, 0, 0}, do: own_address(), else: ip)))
    }
  end

  defp own_address do
    {:ok, name} = :inet.gethostname()
    with {:ok, address} <- :inet.getaddr(name, :inet), do: address, else: (_ -> {0, 0, 0, 0})
  end

  @doc """
  The answer to `packet` of `from` at `now` (milliseconds), `{reply or nil, state}`;
  `facts` and `challenge` make what the server tells and a new challenge.
  """
  def answer(state, from, <<0xFE, 0xFD, type, rest::binary>> = packet, now, facts, challenge) do
    state = prune(state, now)

    case {type, state.challenges[from]} do
      {9, _} ->
        ident = binary_part(rest <> <<0::32>>, 0, 4)
        number = challenge.()
        known = is_map_key(state.challenges, from)

        if known or map_size(state.challenges) < @challenges,
          do:
            {[9, ident, Integer.to_string(number), 0],
             put_in(state.challenges[from], {ident, number, now})},
          else: {nil, state}

      {0, {ident, number, _}} ->
        case packet do
          <<_::binary-size(7), ^number::signed-32, more::binary>> ->
            if byte_size(more) == 4,
              do: everything(state, ident, now, facts),
              else: {[0, ident, basics(facts.())], state}

          _ ->
            {nil, state}
        end

      _ ->
        {nil, state}
    end
  end

  def answer(state, _from, _packet, _now, _facts, _challenge), do: {nil, state}

  defp prune(state, now) do
    if now < state.pruned + @challenge_ms do
      state
    else
      challenges =
        Map.filter(state.challenges, fn {_, {_, _, at}} -> now - at < @challenge_ms end)

      %{state | challenges: challenges, pruned: now}
    end
  end

  defp basics(facts) do
    [
      texts([facts.name, "SMP", facts.world, length(facts.players), facts.max]),
      <<facts.port::little-16>>,
      texts([facts.ip])
    ]
  end

  defp everything(state, ident, now, facts) do
    {body, state} =
      case state.everything do
        {at, body} when at != nil and now < at + @fresh_ms ->
          {body, state}

        _ ->
          body = facts.() |> all() |> IO.iodata_to_binary()
          {body, %{state | everything: {now, body}}}
      end

    {[0, ident, body], state}
  end

  defp all(facts) do
    [
      texts(["splitnum"]),
      <<128, 0>>,
      texts(["hostname", facts.name, "gametype", "SMP", "game_id", "MINECRAFT"]),
      texts(["version", facts.version, "plugins", "", "map", facts.world]),
      texts(["numplayers", length(facts.players), "maxplayers", facts.max]),
      texts(["hostport", facts.port, "hostip", facts.ip]),
      <<0, 1>>,
      texts(["player_"]),
      <<0>>,
      texts(facts.players),
      <<0>>
    ]
  end

  defp texts(texts), do: Enum.map(texts, &[to_string(&1), 0])
end
