# Replays AdvancementsPlayOracle on Valimc.Player.Advancements and
# `/advancement` (VMC-052c): two players' sequences of awards, revokes,
# flushes and commands, vanilla's reading of files, and every trigger's
# conditions on made events.
#
#   mix run --no-start scripts/check_advancements.exs PLAY.json
alias Valimc.Commands.Source
alias Valimc.Data.NBT
alias Valimc.Menus.Inventory
alias Valimc.Player.{Advancements, CommandOps, PlayerList, RecipeBook}
alias Valimc.Player.Advancements.{Checks, Facts, Progress}
alias Valimc.Protocol.{Codec, Data, ItemStack, Packets, Wire}
alias Valimc.Text.Error

defmodule Check do
  def same!(label, actual, expected) do
    unless actual == expected,
      do:
        raise(
          "#{label} differs:\n  valimc  #{inspect(actual, limit: 200)}\n" <>
            "  vanilla #{inspect(expected, limit: 200)}"
        )
  end

  def bytes(hex), do: Base.decode16!(hex, case: :lower)

  ## Packets as terms, sets where vanilla's order is a hash's

  def packet(bytes) do
    {:ok, id, rest} = Wire.read_varint(bytes)

    name =
      Enum.find(
        ~w(system_chat update_advancements select_advancements_tab recipe_book_add set_experience),
        id,
        &(Data.id(:play, :clientbound, &1) == id)
      )

    {name, fields(name, rest)}
  end

  defp fields("system_chat", rest) do
    {component, <<0>>} = component(rest)
    component
  end

  defp fields("update_advancements", <<reset, rest::binary>>) do
    {:ok, count, rest} = Wire.read_varint(rest)

    {added, rest} =
      times(count, rest, fn rest ->
        {id, _} = string(rest)
        entry = Facts.fetch!(id).entry
        size = byte_size(entry)
        # The bytes of an entry are vanilla's exactly.
        <<^entry::binary-size(^size), rest::binary>> = rest
        {id, rest}
      end)

    {:ok, count, rest} = Wire.read_varint(rest)
    {removed, rest} = times(count, rest, &string/1)
    {:ok, count, rest} = Wire.read_varint(rest)

    {told, <<toasts>>} =
      times(count, rest, fn rest ->
        {id, rest} = string(rest)
        {:ok, count, rest} = Wire.read_varint(rest)

        {criteria, rest} =
          times(count, rest, fn rest ->
            case string(rest) do
              {name, <<0, rest::binary>>} ->
                {{name, false}, rest}

              {name, <<1, at::signed-64, rest::binary>>} ->
                # Now, give or take the time a run and its check are apart.
                true = at > 1_700_000_000_000 and at < 4_000_000_000_000
                {{name, true}, rest}
            end
          end)

        {{id, Enum.sort(criteria)}, rest}
      end)

    {reset, Enum.sort(added), Enum.sort(removed), Enum.sort(told), toasts}
  end

  defp fields(_name, rest), do: rest

  defp times(0, rest, _take), do: {[], rest}

  defp times(n, rest, take) do
    Enum.map_reduce(1..n, rest, fn _, rest -> take.(rest) end)
  end

  def tag({:compound, %{"text" => text} = map}) when map_size(map) == 1, do: tag(text)
  def tag({:compound, %{"" => value} = map}) when map_size(map) == 1, do: tag(value)
  def tag({:compound, map}), do: Map.new(map, fn {key, value} -> {key, tag(value)} end)
  def tag({:list, {type, values}}), do: Enum.map(values, &tag({type, &1}))
  def tag({_type, value}), do: value

  def component(bytes) do
    {:ok, tag, rest} = NBT.take(bytes)
    {tag(tag), rest}
  end

  def chat(text), do: text |> Packets.chat() |> wire() |> packet()
  def wire({id, body}), do: IO.iodata_to_binary([Wire.varint(id), body])

  defp string(bytes) do
    {:ok, size, rest} = Wire.read_varint(bytes)
    <<string::binary-size(^size), rest::binary>> = rest
    {string, rest}
  end

  ## A player's session, as its group would run it

  def session(player, checker) do
    spawn_link(fn ->
      state = %{
        player: Map.put(player, :pid, self()),
        inventory: Inventory.new(),
        advancements: %{},
        connection: self(),
        socket: nil,
        simulation_clock: %{tick: 0},
        threshold: nil
      }

      serve(state, player.name, checker)
    end)
  end

  defp serve(state, name, checker) do
    receive do
      {:event, event} ->
        send(checker, {:got, name, event})
        serve(state, name, checker)

      {:run, ref, change} ->
        {reply, state} = change(state, name, checker, change)
        send(checker, {ref, reply})
        serve(state, name, checker)

      {:"$gen_call", from, {:command_op, op, _deadline}} ->
        {reply, state} = change(state, name, checker, &CommandOps.apply(&1, op))
        :gen_server.reply(from, {:ok, reply})
        serve(state, name, checker)
    end
  end

  defp change(state, name, checker, change) do
    Codec.open_outbox()
    {reply, state} = change.(state)

    for {:frames, frames} <- Enum.reverse(Codec.take_outbox()), frame <- frames do
      {:ok, _size, bytes} = Wire.read_varint(frame)
      send(checker, {:got, name, {:wire, bytes}})
    end

    # What the rewards unlocked is another test's.
    Process.delete(Advancements)
    {reply, state}
  end

  def run(pid, change) do
    ref = make_ref()
    send(pid, {:run, ref, change})

    receive do
      {^ref, reply} -> reply
    end
  end

  def got(pids) do
    for pid <- pids, do: run(pid, &{:ok, &1})
    collect([])
  end

  defp collect(got) do
    receive do
      {:got, name, event} -> collect([{name, event} | got])
    after
      0 -> Enum.reverse(got)
    end
  end

  def viewed(state), do: Map.put(state, :advancements_view, Advancements.view(state))

  ## A file's rows, its times as seconds

  def rows(text) do
    text
    |> JSON.decode!()
    |> Map.delete("DataVersion")
    |> Map.new(fn {id, row} ->
      {id, {row["done"], row["criteria"] |> Map.keys() |> Enum.sort()}}
    end)
  end

  ## The events' subjects

  def stack(nil), do: nil

  def stack(hex) do
    {:ok, stack, ""} = ItemStack.take(bytes(hex))
    stack
  end

  def point([x, y, z]), do: {x, y, z}

  def entity(nil), do: nil

  def entity(row) do
    %{
      type: row["type"],
      position: point(row["position"]),
      baby: row["baby"],
      equipment: equipment(row["equipment"]),
      components: row["components"],
      passengers: Enum.map(row["passengers"] || [], &entity/1),
      vehicle: entity(row["vehicle"])
    }
    |> Map.merge(
      if row["blocks_on_fire"], do: %{blocks_on_fire: row["blocks_on_fire"]}, else: %{}
    )
  end

  def equipment(worn), do: Map.new(worn, fn {slot, hex} -> {String.to_atom(slot), stack(hex)} end)
  def plain("minecraft:" <> name), do: String.to_atom(name)

  def event(row) do
    {px, py, pz} = point(row["player"]["position"])

    distance =
      with [x, y, z] <- row["start"], do: {x - px, y - py, z - pz}

    source =
      with %{"type" => "minecraft:" <> type} = source <- row["source"],
           do: %{type: String.to_atom(type), direct: entity(source["direct"])}

    entity = entity(row["entity"])
    victims = Enum.map(row["victims"] || [], &entity/1)

    %{
      vehicle: entity(row["player"]["vehicle"]),
      distance: distance,
      start_position: row["start"] && point(row["start"]),
      entity: entity,
      source: if(row["trigger"] == "effects_changed", do: entity, else: source),
      killing_blow: source,
      cause: entity,
      projectile: entity,
      lightning: entity,
      bystander: victims,
      victims: victims,
      unique_entity_types: victims |> Enum.uniq_by(& &1.type) |> length(),
      damage: %{
        source: source,
        dealt: row["dealt"],
        taken: row["taken"],
        blocked: row["blocked"]
      },
      blocks: row["blocks"],
      item: if(row["items"], do: Enum.map(row["items"], &stack/1), else: stack(row["item"])),
      fired_from_weapon: stack(row["item"]),
      recipes: row["recipes"],
      ingredients: Enum.map(row["ingredients"] || [], &stack/1),
      loot_tables: row["name"],
      level: row["number"],
      count: row["number"],
      num_bees_inside: row["number"],
      signal_strength: row["number"],
      from: row["from"] && plain(row["from"]),
      to: row["to"] && plain(row["to"]),
      parent: entity(row["parent"]),
      partner: entity(row["partner"]),
      child: entity(row["child"]),
      effects:
        Map.new(row["effects"] || [], fn "minecraft:" <> name ->
          {Valimc.Data.EffectTypes.id(name), %{}}
        end),
      location:
        row["position"] &&
          %{
            position: point(row["position"]),
            tool: stack(row["tool"]),
            smokey: row["smokey"]
          }
    }
  end

  @slots %{"head" => 5, "chest" => 6, "legs" => 7, "feet" => 8, "mainhand" => 36, "offhand" => 45}

  def state(row) do
    player = row["player"]
    {x, y, z} = point(player["position"])

    slots =
      for {slot, hex} <- player["equipment"], into: %{}, do: {@slots[slot], stack(hex)}

    # Vanilla's main slots are the hotbar and then the rest.
    slots =
      for {slot, hex} <- row["slots"] || %{}, into: slots do
        slot = String.to_integer(slot)
        {if(slot < 9, do: 36 + slot, else: slot), stack(hex)}
      end

    %{
      player: %{
        uuid: <<1::128>>,
        entity_id: 1,
        name: "Alice",
        x: x,
        y: y,
        z: z,
        dimension: plain(row["dimension"]),
        progression: %Valimc.Player.Progression{},
        motion: %{on_ground: player["on_ground"]}
      },
      inventory: %{Inventory.new() | slots: slots},
      advancements: %{},
      connection: self(),
      simulation_clock: %{tick: 0},
      socket: nil,
      threshold: nil
    }
    |> viewed()
  end

  def world(row, state, event) do
    blocks = Map.new(row["world"], fn [x, y, z, state] -> {{x, y, z}, state} end)
    biome = Data.registry_id("minecraft:worldgen/biome", row["biome"])

    %{
      Advancements.world(state, event)
      | block: &Map.get(blocks, &1, 0),
        biome: fn _ -> biome end,
        structure: fn _, names -> row["structure"] in names end,
        looking_at: fn -> entity(row["looking_at"]) end
    }
  end

  def listeners("recipe_unlocked", row), do: Facts.recipe_listeners(row["recipes"])

  def listeners("location", row) do
    biome = Data.registry_id("minecraft:worldgen/biome", row["biome"])
    Facts.biome_listeners(biome) ++ Facts.location_listeners()
  end

  def listeners(trigger, _row), do: Facts.listeners(String.to_atom(trigger))

  @doc "What `row`'s event awards."
  def awarded(row) do
    state = state(row)

    if row["trigger"] == "inventory_changed" do
      held = Map.values(state.inventory.slots)
      items = Enum.flat_map(held, &Facts.item_listeners(&1.item_id))
      listeners = Facts.inventory_listeners() ++ Enum.uniq(items)
      Advancements.passing(state, listeners, %{items: held, slots: length(held)})
    else
      event = event(row)
      listeners = listeners(row["trigger"], row)
      Advancements.passing(state, listeners, event, world(row, state, event))
    end
    |> Enum.map(fn {id, name} -> "#{id} #{name}" end)
    |> Enum.sort()
  end
end

[path] = System.argv()
data = path |> File.read!() |> JSON.decode!()
Application.put_env(:valimc, :operators, :all)
rule = &:persistent_term.put({Valimc.World.GameRules, &1}, &2)
rule.(:send_command_feedback, true)
rule.(:log_admin_commands, false)
rule.(:show_advancement_messages, false)
Logger.configure(level: :warning)
:ets.new(PlayerList, [:named_table, :public, :set])
:ets.new(Valimc.SpatialIndex, [:named_table, :public, :ordered_set])
checker = self()

## Events

Codec.open_outbox()

for row <- data["events"] do
  Check.same!(
    "#{row["trigger"]} on #{inspect(Map.drop(row, ["awarded"]), limit: 60, printable_limit: 200)}",
    Check.awarded(row),
    Enum.sort(row["awarded"])
  )
end

Process.delete(Advancements)
triggers = data["events"] |> Enum.uniq_by(& &1["trigger"]) |> length()
awards = Enum.count(data["events"], &(&1["awarded"] != []))

# The inventory's check finds the same through its slots.
:ets.insert(PlayerList, {self(), %{ready: false, dimension: :overworld, x: 0.0, z: 0.0}})

for %{"trigger" => "inventory_changed"} = row <- data["events"] do
  state = row |> Check.state() |> Checks.inventory()
  done = row["awarded"] |> Enum.map(&(String.split(&1, " ") |> hd())) |> Enum.uniq()

  Check.same!(
    "the inventory's check",
    state.advancements |> Progress.started() |> Enum.sort(),
    Enum.sort(done)
  )
end

Process.delete(Advancements)
Codec.take_outbox()

## Files

for %{"text" => text, "read" => read} <- data["files"] do
  progress = Progress.decode(text)
  Check.same!("reading #{text}", progress, Progress.decode(read))
  Check.same!("the rows of #{text}", Check.rows(Progress.encode(progress)), Check.rows(read))
  Check.same!("reading back #{text}", Progress.decode(Progress.encode(progress)), progress)
end

## Sequences

base = %Source{
  Source.parse_only(4)
  | position: {10.5, 64.0, -3.25},
    sink: {:player, Check.session(%{name: :source}, checker)}
}

ops =
  for sequence <- data["sequences"], reduce: 0 do
    count ->
      :ets.delete_all_objects(PlayerList)

      players =
        for {name, id} <- [{"Alice", 1}, {"Bob", 2}], into: %{} do
          player = %{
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
            progression: %Valimc.Player.Progression{},
            living: %{health: %{value: 20.0}},
            ready: true
          }

          pid = Check.session(player, checker)
          player = Map.put(player, :pid, pid)
          :ets.insert(PlayerList, {pid, player})
          {name, player}
        end

      rule.(:show_advancement_messages, true)
      pids = [elem(base.sink, 1) | Enum.map(players, fn {_, player} -> player.pid end)]

      learned = fn ->
        Map.new(players, fn {name, p} -> {name, Check.run(p.pid, &{RecipeBook.known(&1), &1})} end)
      end

      points = fn ->
        Map.new(players, fn {name, p} ->
          {name, Check.run(p.pid, &{&1.player.progression.experience.total, &1})}
        end)
      end

      for {row, index} <- Enum.with_index(sequence["rows"]) do
        label = "sequence op #{index} #{inspect(row["op"])}"
        known = learned.()
        had = points.()

        result =
          case row["op"] do
            [change, name, id, criterion] when change in ["award", "revoke"] ->
              Check.run(
                players[name].pid,
                &apply(Advancements, String.to_existing_atom(change), [
                  Check.viewed(&1),
                  id,
                  criterion
                ])
              )

            ["flush", name] ->
              Check.run(players[name].pid, &{nil, &1 |> Check.viewed() |> Advancements.flush()})

            ["tab", name, id] ->
              Check.run(players[name].pid, &{nil, Advancements.seen(&1, id)})

            ["rejoin", name] ->
              Check.run(players[name].pid, fn state ->
                saved = Progress.encode(state.advancements)
                state = Map.delete(state, :advancements_view)
                {nil, %{state | advancements: Progress.decode(saved)}}
              end)

            ["rule", on] ->
              rule.(:show_advancement_messages, on)
              nil

            ["command", input] ->
              source = %{base | player: players["Alice"], name: "Alice"}

              try do
                {:ok, {module, function}, arguments, _} = Valimc.Commands.parse(input, source)
                apply(module, function, [arguments, source])
              catch
                {:command_syntax, %Error{message: message}} ->
                  Valimc.Commands.Feedback.failure(source, message)
                  nil
              end
          end

        got = Check.got(pids)

        messages = for {:source, {:chat, text}} <- got, do: Check.chat(text)

        expected =
          for message <- row["messages"] || [], do: Check.packet(Check.bytes(message["packet"]))

        Check.same!("#{label}: the feedback", messages, expected)
        Check.same!("#{label}: the result", result, row["result"])

        packets =
          for {name, {:wire, bytes}} <- got,
              {kind, _} = packet <- [Check.packet(bytes)],
              kind in ["update_advancements", "select_advancements_tab"],
              do: {name, packet}

        expected =
          for ["packet", name, bytes] <- row["events"],
              do: {name, Check.packet(Check.bytes(bytes))}

        Check.same!("#{label}: the packets", Enum.sort(packets), Enum.sort(expected))

        # Everyone reads each announcement; `/advancement` awards in hash order.
        admin? = &match?({_, %{"translate" => "chat.type.admin"}}, &1)

        chats =
          for {"Alice", {:chat, text}} <- got,
              chat = Check.chat(text),
              not admin?.(chat),
              do: chat

        expected = for ["chat", bytes] <- row["events"], do: Check.packet(Check.bytes(bytes))
        Check.same!("#{label}: the announcements", Enum.sort(chats), Enum.sort(expected))

        gained = fn kind -> for [^kind, name, value] <- row["events"], do: {name, value} end

        for {name, recipes} <- learned.() do
          expected = for {^name, names} <- gained.("recipes"), recipe <- names, do: recipe

          Check.same!(
            "#{label}: #{name}'s recipes",
            recipes,
            MapSet.union(known[name], MapSet.new(expected))
          )
        end

        for {name, total} <- points.() do
          expected = for {^name, n} <- gained.("experience"), do: n
          Check.same!("#{label}: #{name}'s experience", total - had[name], Enum.sum(expected))
        end
      end

      for {name, text} <- sequence["saved"] do
        progress = Check.run(players[name].pid, &{&1.advancements, &1})
        Check.same!("#{name}'s file", Check.rows(Progress.encode(progress)), Check.rows(text))
        true = Progress.valid?(progress)

        Check.same!(
          "reading #{name}'s file",
          Progress.started(Progress.decode(text)) |> Enum.sort(),
          Progress.started(progress) |> Enum.sort()
        )
      end

      count + length(sequence["rows"])
  end

IO.puts(
  "PASS: #{length(data["events"])} events of #{triggers} triggers (#{awards} award), " <>
    "#{length(data["files"])} files and #{ops} steps of two players and /advancement match " <>
    "vanilla's packets, messages, rewards and files."
)
