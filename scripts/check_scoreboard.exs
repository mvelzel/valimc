# Replays ScoreboardOracle's sequences on Valimc.World.Scoreboard and the
# command modules (VMC-052b), with the same two players online.
#
#   mix run --no-start scripts/check_scoreboard.exs SCOREBOARD.json
alias Valimc.Commands.{Engine, Source}
alias Valimc.Protocol.Data
alias Valimc.Data.NBT
alias Valimc.Player.PlayerList
alias Valimc.Protocol.{Packets, Wire}
alias Valimc.Text.Error
alias Valimc.World.Scoreboard
alias Valimc.World.Scoreboard.{Board, Feed, Names, Saved}

defmodule Check do
  def results(heard) do
    receive do
      {:result, result} -> results([result | heard])
    after
      0 -> heard
    end
  end

  def same!(label, actual, expected) do
    unless actual == expected,
      do:
        raise(
          "#{label} differs:\n  valimc  #{inspect(actual, limit: :infinity)}\n" <>
            "  vanilla #{inspect(expected, limit: :infinity)}"
        )
  end

  def bytes(hex), do: Base.decode16!(hex, case: :lower)

  # Key order in a component is free, and `{text: "x"}` is the string "x".
  def tag({:compound, %{"text" => text} = map}) when map_size(map) == 1, do: tag(text)
  # An element of a list of mixed types.
  def tag({:compound, %{"" => value} = map}) when map_size(map) == 1, do: tag(value)
  def tag({:compound, map}), do: Map.new(map, fn {key, value} -> {key, tag(value)} end)

  def tag({:list, {type, values}}), do: Enum.map(values, &tag({type, &1}))
  def tag({_type, value}), do: value

  def component(bytes) do
    {:ok, tag, rest} = NBT.take(bytes)
    {tag(tag), rest}
  end

  def chat(text) do
    {"system_chat", component} = packet(wire(Packets.chat(text)))
    component
  end

  def wire({id, body}), do: IO.iodata_to_binary([Wire.varint(id), body])

  # A packet as terms that compare without regard to the encoding's freedoms.
  def packet(bytes) do
    {:ok, id, rest} = Wire.read_varint(bytes)

    {name, _} =
      Enum.find(
        for(
          name <- ~w(system_chat set_objective set_score set_player_team),
          do: {name, Data.id(:play, :clientbound, name)}
        ),
        {id, id},
        &(elem(&1, 1) == id)
      )

    {name, fields(name, rest)}
  end

  defp fields("system_chat", rest) do
    {component, <<0>>} = component(rest)
    component
  end

  defp fields("set_objective", rest) do
    {name, <<method, rest::binary>>} = string(rest)

    if method == 1 do
      {name, :remove, rest}
    else
      {display, <<render, rest::binary>>} = component(rest)
      {name, method, display, render, format(rest)}
    end
  end

  defp fields("set_score", rest) do
    {holder, rest} = string(rest)
    {objective, rest} = string(rest)
    {:ok, value, rest} = Wire.read_varint(rest)

    {display, rest} =
      case rest do
        <<1, rest::binary>> -> component(rest)
        <<0, rest::binary>> -> {nil, rest}
      end

    {holder, objective, value, display, format(rest)}
  end

  defp fields("set_player_team", rest) do
    {name, <<method, rest::binary>>} = string(rest)

    if method in [0, 2] do
      {display, rest} = component(rest)
      {prefix, rest} = component(rest)
      {suffix, rest} = component(rest)
      {name, method, display, prefix, suffix, rest}
    else
      {name, method, rest}
    end
  end

  defp fields(_id, rest), do: rest

  defp format(<<1, type, rest::binary>>) when type > 0, do: {type, component(rest)}
  defp format(rest), do: rest

  defp string(bytes) do
    {:ok, size, rest} = Wire.read_varint(bytes)
    <<string::binary-size(^size), rest::binary>> = rest
    {string, rest}
  end

  # Runs of the same kind of packet follow vanilla's hash order: sorted.
  def packets(packets),
    do:
      packets
      |> Enum.map(&packet/1)
      |> Enum.chunk_by(&elem(&1, 0))
      |> Enum.map(fn
        [{name, _} | _] = run when name in ["set_score", "set_player_team"] -> Enum.sort(run)
        run -> run
      end)

  # A joining player's packets, in any order within a kind.
  def join(packets), do: packets |> Enum.map(&packet/1) |> Enum.sort()

  # Lists of names, holders, teams and objectives follow hash order too.
  def message(component) when is_map(component) do
    key = component["translate"] || ""

    if String.contains?(key, ".list") and String.contains?(key, "success"),
      do: Map.update(component, "with", [], &Enum.map(&1, fn part -> list(part) end)),
      else: component
  end

  def message(component), do: component

  # A holder's scores, one message each.
  def messages(components) do
    {entries, others} =
      Enum.split_with(
        components,
        &match?(%{"translate" => "commands.scoreboard.players.list.entity.entry"}, &1)
      )

    others ++ Enum.sort(entries)
  end

  defp list(%{"extra" => extra} = part),
    do:
      %{part | "extra" => Enum.sort(extra)}
      |> Map.update!("extra", &[part["text"] | &1])
      |> Map.delete("text")
      |> Map.update!("extra", &Enum.sort/1)

  defp list(part), do: part

  # Vanilla leaves out what is empty.
  def saved({:compound, %{"data" => data}}) do
    for {key, value} <- tag(data), value != [], value != %{}, into: %{} do
      case key do
        "Teams" ->
          {key,
           Enum.sort(Enum.map(value, &Map.update(&1, "Players", [], fn p -> Enum.sort(p) end)))}

        "DisplaySlots" ->
          {key, value}

        _ ->
          {key, Enum.sort(value)}
      end
    end
  end

  # A connection: tells the checker what reaches it.
  def connection(name, checker) do
    spawn_link(fn -> forward(name, checker) end)
  end

  defp forward(name, checker) do
    receive do
      {:event, event} -> send(checker, {:got, name, event})
      {:sync, ref} -> send(checker, ref)
    end

    forward(name, checker)
  end

  def drain(pids) do
    for pid <- pids do
      ref = make_ref()
      send(pid, {:sync, ref})

      receive do
        ^ref -> :ok
      end
    end

    collect([])
  end

  defp collect(got) do
    receive do
      {:got, name, event} -> collect([{name, event} | got])
    after
      0 -> Enum.reverse(got)
    end
  end
end

[path] = System.argv()
sequences = path |> File.read!() |> JSON.decode!()
Application.put_env(:valimc, :operators, :all)
:persistent_term.put({Valimc.World.GameRules, :send_command_feedback}, true)
:persistent_term.put({Valimc.World.GameRules, :log_admin_commands}, false)
checker = self()

:ets.new(PlayerList, [:named_table, :public, :set])
connections = for name <- ["Alice", "Bob"], into: %{}, do: {name, Check.connection(name, checker)}
shown = Check.connection(:source, checker)

players =
  for {{name, pid}, id} <- Enum.with_index(connections, 1), into: %{} do
    player = %{
      pid: pid,
      name: name,
      uuid: <<id::128>>,
      entity_id: id,
      address: {127, 0, 0, 1},
      dimension: :overworld,
      x: 10.5,
      y: 64.0,
      z: -3.25,
      yaw: 0.0,
      pitch: 0.0,
      game_mode: %{current: :survival, previous: nil},
      progression: nil,
      living: %{health: %{value: 20.0}},
      ready: true
    }

    :ets.insert(PlayerList, {pid, player})
    {name, player}
  end

base = %Source{Source.parse_only(4) | position: {10.5, 64.0, -3.25}, sink: {:player, shown}}
pids = [shown | Map.values(connections)]

inputs =
  for sequence <- sequences, reduce: 0 do
    count ->
      {:ok, owner} =
        Scoreboard.start_link(
          dir: nil,
          broadcast: fn {:scoreboard, _, packets} ->
            for packet <- packets, do: send(checker, {:got, :all, packet})
          end
        )

      for row <- sequence["rows"] do
        input = row["input"]

        result =
          case input do
            "#" <> play ->
              case String.split(play, " ") do
                ["removed", uuid] ->
                  Feed.removed(uuid |> String.replace("-", "") |> Base.decode16!(case: :lower))

                [op, criterion, name, amount] ->
                  holder = Names.player_holder(name, players[name].uuid)
                  op = if op == "add", do: :add, else: :set
                  apply(Feed, op, [criterion, holder, String.to_integer(amount)])
              end

              Feed.flush()
              _ = :sys.get_state(owner)
              nil

            _ ->
              {command, source} =
                case input do
                  "@Server " <> command ->
                    {command, %{base | name: "Server", kind: :player}}

                  _ ->
                    {input, %{base | player: players["Alice"], name: "Alice"}}
                end

              told = self()

              heard = fn success, result ->
                send(told, {:result, if(success, do: result)})
              end

              forks =
                case Valimc.Commands.compile(command, source) do
                  {:ok, command} ->
                    Engine.run(command, Source.with_callback(source, heard))
                    Enum.any?(command.steps, &match?({:modify, _, _, _, true}, &1))

                  {:error, error} ->
                    raise "#{input} does not parse: #{inspect(error)}"
                end

              # Brigadier's result: how many ran of a line that forks.
              case Check.results([]) do
                [result] when is_integer(result) and not forks -> result
                results -> Enum.count(results, &(&1 != nil))
              end
          end

        got =
          for {name, event} <- Check.drain(pids) do
            case event do
              {:chat, text} ->
                {name, {:chat, Check.chat(text)}}

              {:packet, packet} ->
                case Check.packet(Check.wire(packet)) do
                  {"system_chat", component} -> {name, {:chat, component}}
                  _ -> {name, event}
                end

              event ->
                {name, event}
            end
          end

        messages = for {:source, {:chat, component}} <- got, do: Check.message(component)

        expected =
          for m <- row["messages"] do
            {"system_chat", component} = Check.packet(Check.bytes(m["packet"]))
            {Check.message(component), m["broadcast"]}
          end

        Check.same!(
          "/#{input} feedback",
          Check.messages(messages),
          Check.messages(Enum.map(expected, &elem(&1, 0)))
        )

        # The other operator sees what vanilla broadcasts.
        admin? = &match?({:chat, %{"translate" => "chat.type.admin"}}, &1)
        told = for {"Bob", event} <- got, admin?.(event), do: event

        Check.same!(
          "/#{input} broadcasts",
          length(told),
          Enum.count(expected, &elem(&1, 1))
        )

        # Vanilla has none for a line that failed.
        Check.same!("/#{input} result", result || 0, row["result"] || 0)

        Check.same!(
          "/#{input} packets",
          Check.packets(for {:all, packet} <- got, do: Check.wire(packet)),
          Check.packets(Enum.map(row["events"], &Check.bytes/1))
        )

        chats =
          for {name, event} <- got, name in ["Alice", "Bob"], not admin?.(event) do
            case event do
              {:chat, component} ->
                {name, component}

              {:disguised_chat, {_id, body}} ->
                {content, rest} = Check.component(IO.iodata_to_binary(body))
                {:ok, type, rest} = Wire.read_varint(rest)
                {sender, rest} = Check.component(rest)

                target =
                  case rest do
                    <<0>> -> nil
                    <<1, rest::binary>> -> elem(Check.component(rest), 0)
                  end

                {name, content, type, sender, target}
            end
          end

        expected =
          for chat <- row["chats"] do
            component = fn hex -> if hex, do: elem(Check.component(Check.bytes(hex)), 0) end

            case chat do
              %{"packet" => packet} ->
                {"system_chat", component} = Check.packet(Check.bytes(packet))
                {chat["to"], component}

              _ ->
                {chat["to"], component.(chat["content"]),
                 Data.registry_id("minecraft:chat_type", chat["type"]) + 1,
                 component.(chat["name"]), component.(chat["target"])}
            end
          end

        Check.same!("/#{input} chat", Enum.sort(chats), Enum.sort(expected))
      end

      {_, board} = Scoreboard.join()

      Check.same!(
        "join packets",
        Check.join(Enum.map(Board.join_packets(board), &Check.wire/1)),
        Check.join(Enum.map(sequence["join"], &Check.bytes/1))
      )

      {:ok, vanilla} = NBT.read(Check.bytes(sequence["saved"]))
      vanilla = {:compound, %{"data" => vanilla}}
      Check.same!("saved board", Check.saved(Saved.to_nbt(board)), Check.saved(vanilla))
      {:ok, loaded} = Saved.from_nbt(vanilla)
      Check.same!("loaded board", Check.saved(Saved.to_nbt(loaded)), Check.saved(vanilla))

      GenServer.stop(owner)
      :ets.delete(Scoreboard)
      count + length(sequence["rows"])
  end

IO.puts(
  "PASS: #{length(sequences)} scoreboard sequences / #{inputs} inputs match feedback, results, " <>
    "packets, chat, a join's packets and the saved data."
)
