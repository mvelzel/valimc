defmodule Valimc.Net.Status do
  @moduledoc """
  What the server list shows (VMC-010h): the message of the day, the icon, how many
  play and a few of their names, built at most every five seconds (vanilla's
  `MinecraftServer.buildServerStatus`), and the answers to lists of old versions
  (`LegacyQueryHandler`).
  """
  require Logger
  alias Valimc.Player.PlayerList
  alias Valimc.Protocol.SignedChat

  @fresh_ms 5_000
  @sample 12
  @icon {__MODULE__, :icon}

  @doc "Read the icon and make the table of the last answer, at the start."
  def init! do
    :ets.new(__MODULE__, [:named_table, :public, :set, read_concurrency: true])
    :persistent_term.put(@icon, icon())
    :ok
  end

  @doc "The icon's PNG, or nil."
  def favicon, do: :persistent_term.get(@icon, nil)

  # `server-icon.png` beside the settings, else the world's own `icon.png`.
  defp icon do
    [
      Path.join(Valimc.config(:server_folder), "server-icon.png"),
      Valimc.config(:world_path) && Path.join(Valimc.config(:world_path), "icon.png")
    ]
    |> Enum.find_value(fn path ->
      with true <- is_binary(path),
           {:ok, bytes} <- File.read(path),
           do: {path, bytes},
           else: (_ -> nil)
    end)
    |> case do
      {_path, <<137, "PNG\r\n", 26, "\n", 13::32, "IHDR", 64::32, 64::32, _::binary>> = png} ->
        png

      {path, _} ->
        Logger.error("Couldn't load server icon: #{path} is not a PNG of 64 by 64 pixels")
        nil

      nil ->
        nil
    end
  end

  @doc "The status as JSON."
  def response do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(__MODULE__, :response) do
      [{_, made, response}] when now - made < @fresh_ms ->
        response

      _ ->
        response = build()
        :ets.insert(__MODULE__, {:response, now, response})
        response
    end
  end

  @doc "Forget the last answer, for the next one to be made anew (someone joined)."
  def changed do
    :ets.delete(__MODULE__, :response)
    :ok
  end

  defp build do
    facts()
    |> Map.merge(%{
      sample: if(Valimc.config(:hide_online_players), do: [], else: PlayerList.sample(@sample)),
      icon: favicon(),
      contact: with("" <- Valimc.config(:status_contact), do: nil),
      signed: SignedChat.enforced?()
    })
    |> encode("ValiMC " <> Valimc.version())
  end

  defp facts do
    %{
      motd: Valimc.config(:motd),
      online: PlayerList.count(),
      max: Valimc.config(:max_players)
    }
  end

  @doc "The status of a server of which `facts` hold, as JSON; `name` is its version's."
  def encode(facts, name) do
    status = %{
      version: %{name: name, protocol: Valimc.protocol_version()},
      players: %{max: facts.max, online: facts.online, sample: Enum.map(facts.sample, &listed/1)},
      description: facts.motd,
      enforcesSecureChat: facts.signed
    }

    icon = facts.icon && "data:image/png;base64," <> Base.encode64(facts.icon)

    shown =
      for {key, value} <- [favicon: icon, contact: facts.contact], value != nil, do: {key, value}

    status |> Map.merge(Map.new(shown)) |> :json.encode() |> IO.iodata_to_binary()
  end

  # Who does not want to be listed is counted under no name.
  defp listed({uuid, name, true}), do: %{id: Valimc.Data.UUID.to_string(uuid), name: name}

  defp listed({_uuid, _name, false}),
    do: %{id: Valimc.Data.UUID.to_string(<<0::128>>), name: "Anonymous Player"}

  @doc """
  The answer to a server list from before Minecraft 1.7, which opens with 254 where a
  handshake has its length: `{:ok, bytes, host}`, `host` being the address it says it
  asks, or `:no` for anything else.
  """
  def legacy(bytes), do: legacy(bytes, &facts/0)

  @doc "The same for a server of which `facts` tells."
  def legacy(<<254>>, facts) do
    facts = facts.()
    {:ok, legacy_text("#{facts.motd}§#{facts.online}§#{facts.max}"), ""}
  end

  def legacy(<<254, 1>>, facts), do: {:ok, version_1(facts.()), ""}

  def legacy(<<254, 1, 250, size::16, channel::binary-size(size)-unit(16), rest::binary>>, facts) do
    with "MC|PingHost" <- :unicode.characters_to_binary(channel, {:utf16, :big}),
         <<length::16, body::binary>> when byte_size(body) == length <- rest,
         <<version, size::16, host::binary-size(size)-unit(16), port::signed-32, _::binary>>
         when version >= 73 and port <= 65_535 <- body do
      {:ok, version_1(facts.()), :unicode.characters_to_binary(host, {:utf16, :big})}
    else
      _ -> :no
    end
  end

  def legacy(_, _facts), do: :no

  defp version_1(facts) do
    ["§1", "127", Valimc.version(), facts.motd, facts.online, facts.max]
    |> Enum.join(<<0>>)
    |> legacy_text()
  end

  # Their disconnect packet: 255 and the text.
  defp legacy_text(text) do
    units = :unicode.characters_to_binary(text, :utf8, {:utf16, :big})
    <<255, div(byte_size(units), 2)::16, units::binary>>
  end
end
