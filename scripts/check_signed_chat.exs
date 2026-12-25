# Signed chat (VMC-009) against vanilla's conversations (`SignedChatOracle`).
alias Valimc.Protocol.SignedChat
alias Valimc.Session.{ChatChain, ChatWindow}
alias Valimc.Text

[path] = System.argv()
oracle = path |> File.read!() |> :json.decode()
hex = &Base.decode16!(&1, case: :lower)
SignedChat.put_services_keys([SignedChat.rsa_key!(hex.(oracle["services"]))])

expect = fn actual, expected, step ->
  if actual != expected,
    do:
      raise(
        "#{inspect(Map.delete(step, "packets"))}: #{inspect(actual)}, vanilla #{inspect(expected)}"
      )
end

chat = fn state, uuids, step ->
  who = step["who"]
  uuid = Enum.at(uuids, who)
  {message, update} = SignedChat.take_chat(hex.(step["packet"]))

  case ChatWindow.update(state.windows[who], update) do
    :error ->
      expect.("invalid", step["result"], step)
      state

    {:ok, seen, window} ->
      state = put_in(state.windows[who], window)

      names =
        for <<name::binary-size(8), _::binary>> <- seen, do: Base.encode16(name, case: :lower)

      expect.(names, step["seen"], step)
      body = Map.put(message, :seen, seen)

      {result, said, chain} =
        case ChatChain.unpack(state.chains[who], uuid, message.signature, body) do
          {:ok, said, chain} -> {"ok", said, chain}
          {:error, key, chain} -> {key, nil, chain}
        end

      expect.(result, step["result"], step)
      state = put_in(state.chains[who], chain)

      if step["packets"] == nil do
        state
      else
        said =
          if step["unsigned"],
            do: %{SignedChat.unsigned(uuid, message.content) | time: message.time},
            else: said

        said =
          if step["shown"],
            do: SignedChat.with_component(said, Text.literal(step["shown"])),
            else: said

        target = if step["target"], do: Text.literal("to")
        bound = SignedChat.bound(step["type"], Text.literal("P#{who}"), target)
        outgoing = SignedChat.outgoing(said, bound)

        step["packets"]
        |> Enum.with_index()
        |> Enum.reduce(state, fn {expected, receiver}, state ->
          {{_id, packet}, window} = ChatWindow.deliver(state.windows[receiver], outgoing)
          expect.(IO.iodata_to_binary(packet), hex.(expected), step)
          put_in(state.windows[receiver], window)
        end)
      end
  end
end

results =
  for run <- oracle["runs"], reduce: %{} do
    results ->
      uuids = Enum.map(run["uuids"], hex)

      state = %{
        windows: Map.new(0..2, &{&1, %ChatWindow{}}),
        chains: Map.new(0..2, &{&1, %ChatChain{}})
      }

      Enum.reduce(run["steps"], state, fn step, state ->
        who = step["who"]

        case step["do"] do
          "session" ->
            session = SignedChat.take_session(hex.(step["packet"]))
            # The player list has it in the same form.
            info = IO.iodata_to_binary(SignedChat.session_info(session))
            expect.(info, <<1>> <> hex.(step["packet"]), step)

            case ChatChain.open(state.chains[who], session, Enum.at(uuids, who)) do
              {:ok, chain} ->
                expect.("ok", step["result"], step)
                put_in(state.chains[who], chain)

              {:error, key} ->
                expect.(key, step["result"], step)
                state
            end

          "ack" ->
            case ChatWindow.advance(state.windows[who], SignedChat.take_ack(hex.(step["packet"]))) do
              {:ok, window} ->
                expect.("ok", step["result"], step)
                put_in(state.windows[who], window)

              :error ->
                expect.("invalid", step["result"], step)
                state
            end

          "chat" ->
            chat.(state, uuids, step)
        end
      end)

      Enum.reduce(run["steps"], results, fn step, results ->
        Map.update(results, step["result"], 1, &(&1 + 1))
      end)
  end

# Every refusal has happened.
for key <- ~w(ok invalid chat.disabled.missingProfileKey chat.disabled.chain_broken
      chat.disabled.expiredProfileKey chat.disabled.invalid_signature
      chat.disabled.out_of_order_chat multiplayer.disconnect.invalid_public_key_signature),
    results[key] == nil,
    do: raise("vanilla never answered #{key}: #{inspect(results)}")

IO.puts(
  "PASS: #{results |> Map.values() |> Enum.sum()} packets of signed chat as vanilla, #{inspect(results)}"
)
