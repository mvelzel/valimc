defmodule Valimc.Net.Welcome do
  @moduledoc """
  What a client is told and asked before it plays (VMC-054a, vanilla's configuration
  tasks): the server's name and the links of its pause screen, then the code of conduct
  in its language (`enable-code-of-conduct`, the folder `codeofconduct`) and the server's
  resource pack (`resource-pack`). All of it is read once, at the start.

  Someone reads and a pack downloads, so a client that is asked has half an hour instead
  of the login's seconds, while keepalives tell whether it is still there.
  """
  require Logger
  alias Valimc.Data.UUID
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.Text
  import Valimc.Protocol.Codec, only: [send_packets: 2, reject: 2]

  @key __MODULE__
  @patience_ms 30 * 60_000
  @steps [:code_of_conduct, :resource_pack]

  # `ServerboundResourcePackPacket.Action`; after these two more follows.
  @declined 1
  @under_way [3, 4]
  @actions 0..7

  @doc "Read what the settings say; what cannot be asked as they say it stops the start."
  def init!, do: :persistent_term.put(@key, read())

  @doc "What the settings ask: `%{links, conduct, pack, required}`."
  def read do
    pack = pack(Valimc.config(:resource_pack))

    %{
      links: links(Valimc.config(:bug_report_link)),
      conduct: if(Valimc.config(:code_of_conduct), do: conduct!(), else: %{}),
      pack: pack,
      required: pack != nil and Valimc.config(:require_resource_pack)
    }
  end

  defp asked, do: :persistent_term.get(@key)

  @doc "The first packets of the configuration (`startConfiguration`)."
  def greet(state) do
    brand = packet("custom_payload", [Wire.string("minecraft:brand"), Wire.string("ValiMC")])

    send_packets(
      state,
      [brand | List.wrap(asked().links)] ++ [Packets.features(), Packets.known_packs()]
    )

    %{state | phase: :configuration, step: :known_packs}
  end

  @doc "Once a client has the registries, or has answered: the next question, or its end."
  def next(state, after_step \\ nil) do
    asked = asked()
    left = if after_step, do: tl(Enum.drop_while(@steps, &(&1 != after_step))), else: @steps

    step =
      Enum.find(left, :finish, fn
        :code_of_conduct -> asked.conduct != %{}
        :resource_pack -> asked.pack != nil
      end)

    case step do
      :code_of_conduct ->
        text = in_language(asked.conduct, state.language)
        wait(state, step, packet("code_of_conduct", Wire.string(text)), @patience_ms)

      :resource_pack ->
        wait(state, step, asked.pack, @patience_ms)

      :finish ->
        wait(state, step, packet("finish_configuration", <<>>), Valimc.config(:login_timeout_ms))
    end
  end

  defp wait(state, step, packet, time) do
    send_packets(state, [packet])
    until = System.monotonic_time(:millisecond) + time
    Process.send_after(self(), :login_deadline, until, abs: true)
    %{state | step: step, login_until: until}
  end

  @doc "Whether the client is asked something, so that keepalives go to it."
  def waits?(%{phase: :configuration, step: step}), do: step in @steps
  def waits?(_state), do: false

  @doc "The client's `resource_pack` packet, while it is asked or later."
  def pack_answer(state, <<_id::binary-size(16), action>>) when action in @actions do
    cond do
      action == @declined and asked().required ->
        Logger.info("Disconnecting #{state.player.name}, who rejected the resource pack")
        reject(state, Text.message("multiplayer.requiredTexturePrompt.disconnect"))

      state.phase == :play or action in @under_way ->
        state

      state.step == :resource_pack ->
        next(state, :resource_pack)

      true ->
        reject(state, "Unexpected configuration packet")
    end
  end

  def pack_answer(state, _payload), do: reject(state, "Invalid resource pack answer")

  @doc "The text for a client that speaks `language`, else the English one, else the first."
  def in_language(texts, language) do
    texts[String.downcase(language)] || texts["en_us"] || texts |> Enum.min() |> elem(1)
  end

  # `DedicatedServer.readCodeOfConducts`: a text file for each language.
  defp conduct! do
    folder = Path.join(Valimc.config(:server_folder), "codeofconduct")

    if not match?({:ok, %{type: :directory}}, File.lstat(folder)),
      do: raise("Code of Conduct folder does not exist: #{folder}")

    for file <- File.ls!(folder), String.ends_with?(file, ".txt"), into: %{} do
      path = Path.join(folder, file)

      if not match?({:ok, %{type: :regular}}, File.lstat(path)),
        do: raise("#{path} is no file of its own")

      text = File.read!(path)
      if not String.valid?(text), do: raise("#{path} is not written in UTF-8")
      {file |> String.replace_suffix(".txt", "") |> String.downcase(), plain(text)}
    end
  end

  @doc "A file's text without its last line's end and without colours (`StringUtil.stripColor`)."
  def plain(text) do
    text
    |> String.replace(["\r\n", "\r"], "\n")
    |> String.replace_suffix("\n", "")
    |> String.replace(~r/§[0-9A-FK-OR]/iu, "")
  end

  @doc "The `server_links` packet of `bug-report-link`, or nil."
  def links(""), do: nil

  def links(link) do
    with {:ok, %{scheme: scheme}} when is_binary(scheme) <- URI.new(link),
         true <- String.downcase(scheme) in ["http", "https"] do
      # One link, of a known kind: 0, where bugs are reported.
      packet("server_links", [<<1, 1, 0>>, Wire.string(link)])
    else
      _ ->
        Logger.warning("Failed to parse bug link #{link}")
        nil
    end
  end

  @doc "The packet that offers the resource pack at `url` as the settings say, or nil."
  def pack(""), do: nil

  def pack(url) do
    with {:ok, id} <- pack_id(Valimc.config(:resource_pack_id), url) do
      prompt = prompt(Valimc.config(:resource_pack_prompt))

      packet("resource_pack_push", [
        id,
        Wire.string(url),
        Wire.string(pack_hash()),
        Wire.bool(Valimc.config(:require_resource_pack)),
        if(prompt, do: [1, Wire.text_component(prompt)], else: 0)
      ])
    else
      :error -> nil
    end
  end

  defp pack_id("", url), do: {:ok, UUID.named(url)}

  defp pack_id(text, _url) do
    with :error <- UUID.parse(text) do
      Logger.warning("Failed to parse '#{text}' into UUID")
      :error
    end
  end

  # `resource-pack-hash` is the older name.
  defp pack_hash do
    hash =
      case Valimc.config(:resource_pack_sha1) do
        "" -> Valimc.config(:resource_pack_hash)
        hash -> hash
      end

    cond do
      hash == "" ->
        Logger.warning("The resource pack has no SHA-1: clients keep an old one of its address")

      not (hash =~ ~r/\A[a-fA-F0-9]{40}\z/) ->
        Logger.warning("Invalid sha1 for resource-pack-sha1")

      true ->
        :ok
    end

    # Vanilla lets nobody join with a longer one.
    if String.length(hash) > 40,
      do: raise("resource-pack-sha1 is longer than 40 characters"),
      else: hash
  end

  defp prompt(""), do: nil

  defp prompt(text) do
    with {:ok, json} <- JSON.decode(text),
         {:ok, component} <- Text.Codec.decode(Text.from_json(json)) do
      component
    else
      reason ->
        Logger.warning("Failed to parse resource pack prompt '#{text}': #{inspect(reason)}")
        nil
    end
  end

  defp packet(name, payload), do: Packets.packet(name, payload, :configuration)
end
