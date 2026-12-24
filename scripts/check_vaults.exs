# Vanilla's vaults (VaultOracle, VMC-034v) against `Valimc.World.Vault`: every
# vault from the same compound and random, tick by tick over the same players. What a
# use of an item did (its answer, how many are left, the statistic, the sounds) and what
# the vault does, in order, the random after the tick and the block entity as saved and
# as sent are vanilla's.
alias Valimc.Blocks.Loot
alias Valimc.Data.NBT
alias Valimc.Protocol.{ItemData, ItemTypes}
alias Valimc.Storage.Anvil.BlockEntity
alias Valimc.Text.{Reader, Snbt}
alias Valimc.World.Vault

defmodule CheckVaults do
  def snbt(text) do
    {{:compound, fields}, _} = Snbt.parse_compound(Reader.new(text))
    fields
  end

  def uuid(text), do: Base.decode16!(String.replace(text, "-", ""), case: :lower)
  def bits(value), do: Base.encode16(<<value * 1.0::float-64>>, case: :lower)

  # Whom it is connected with is a set; numbers and names by what they say.
  def saved(fields) do
    fields = Map.drop(fields, ["id", "components"])

    case plain({:compound, fields}) do
      %{"shared_data" => %{"connected_players" => players}} = saved ->
        put_in(saved["shared_data"]["connected_players"], Enum.sort(players))

      saved ->
        saved
    end
  end

  def plain({:compound, fields}), do: Map.new(fields, fn {k, v} -> {k, plain(v)} end)
  def plain({:list, _} = list), do: Enum.map(NBT.items(list), &plain/1)
  def plain({:float, <<v::float-32>>}), do: v
  def plain({:double, <<v::float-64>>}), do: v
  def plain({_, v}), do: v

  # A stack as its codec writes it, by way of ours.
  def item(nil), do: nil
  def item(%{} = json) when not is_struct(json), do: item(stack(json))
  def item(stack), do: plain(ItemData.tag(stack))

  def stack(%{"id" => id, "count" => count} = json) do
    components = Map.new(json["components"] || %{}, fn {k, v} -> {k, tag(v)} end)

    {:ok, stack} =
      ItemData.stack(
        {:compound,
         %{
           "id" => {:string, id},
           "count" => {:int, count},
           "components" => {:compound, components}
         }}
      )

    stack
  end

  defp tag(v) when is_binary(v), do: {:string, v}
  defp tag(v) when is_integer(v), do: {:int, v}
  defp tag(v) when is_float(v), do: NBT.double(v)
  defp tag(v) when is_boolean(v), do: {:byte, if(v, do: 1, else: 0)}
  defp tag(v) when is_list(v), do: NBT.list(Enum.map(v, &tag/1))
  defp tag(%{} = v), do: {:compound, Map.new(v, fn {k, v} -> {k, tag(v)} end)}

  def act(world, action) do
    said =
      case action do
        :updated ->
          ["updated"]

        {:block, state, ominous} ->
          ["block", state, ominous]

        {:event, id, {x, y, z}, data} ->
          ["event", id, x, y, z, data]

        {:sound, name, {x, y, z}, pitch} ->
          ["sound", name, "block", x, y, z, bits(1.0), bits(pitch)]

        {:throw, stack, {x, y, z}, {vx, vy, vz}} ->
          ["item" | Enum.map([x, y, z, vx, vy, vz], &bits/1)] ++ [item(stack)]
      end

    %{world | actions: [said | world.actions]}
  end

  # Vanilla's actions, its stacks by way of ours.
  def wanted(nil), do: []

  def wanted(actions) do
    for action <- actions,
        do: if(hd(action) == "item", do: List.update_at(action, -1, &item/1), else: action)
  end
end

[path] = System.argv()
cases = JSON.decode!(File.read!(path))["cases"]

compare = fn where, got, want ->
  if got != want do
    {a, b} =
      if is_list(got) and is_list(want),
        do: Enum.zip(got ++ [nil], want ++ [nil]) |> Enum.find(fn {a, b} -> a != b end),
        else: {got, want}

    raise "#{where}: ours\n  #{inspect(a, limit: :infinity)}\nvanilla\n  #{inspect(b, limit: :infinity)}"
  end
end

run = fn row ->
  at = {0, 65, 0}
  fields = CheckVaults.snbt(row["nbt"])

  start = %{
    machine: Vault.read(fields),
    face: {row["state"], row["ominous"]},
    random: String.to_integer(row["random"]),
    players: [],
    saved: nil,
    sequences:
      Map.new(row["sequences"], fn {id, pair} ->
        {id, List.to_tuple(Enum.map(pair, &String.to_integer/1))}
      end)
  }

  row["ticks"]
  |> Enum.with_index()
  |> Enum.reduce(start, fn {tick, index}, state ->
    where = "#{row["name"]}, tick #{index}"
    time = row["clock"] + index + 1

    rows =
      if tick["players"],
        do:
          for(
            [uuid, x, y, z, creative, spectator] <- tick["players"],
            do: %{
              uuid: CheckVaults.uuid(uuid),
              position: {x * 1.0, y * 1.0, z * 1.0},
              creative: creative,
              spectator: spectator
            }
          ),
        else: state.players

    # A player who left has used it before.
    known = Map.new(state.players ++ rows, &{&1.uuid, &1})

    state =
      Enum.reduce(tick["uses"] || [], state, fn use, state ->
        uuid = CheckVaults.uuid(use["hero"])
        held = use["item"] && CheckVaults.stack(use["item"])
        creative = known[uuid].creative

        level = %{
          time: time,
          act: &CheckVaults.act/2,
          loot: fn world, table ->
            case Loot.items(table, world.sequences[table] || {1, 2}, at, luck: use["luck"]) do
              {:ok, stacks, sequence} -> {stacks, put_in(world.sequences[table], sequence)}
              _ -> {[], world}
            end
          end
        }

        world = %{actions: [], sequences: state.sequences}
        answer = held && Vault.insert(state.machine, at, state.face, level, {uuid, held}, world)

        case answer do
          answer when answer in [nil, :pass] ->
            compare.("#{where}, a use", false, use["answer"])
            state

          {taken, machine, face, world} ->
            compare.("#{where}, a use", true, use["answer"])
            left = if creative, do: held.count, else: held.count - taken
            compare.("#{where}, what is left", left, use["left"])

            {stats, actions} =
              Enum.split_with(CheckVaults.wanted(use["actions"]), &(hd(&1) == "stat"))

            compare.("#{where}, a use", Enum.reverse(world.actions), actions)
            name = String.replace(ItemTypes.item(held.item_id)["name"], ":", ".")
            stat = if taken > 0, do: [["stat", "minecraft.used:#{name}", 1]], else: []
            compare.("#{where}, statistics", stat, stats)
            %{state | machine: machine, face: face, sequences: world.sequences}
        end
      end)

    level = %{
      time: time,
      players: fn -> rows end,
      act: &CheckVaults.act/2,
      show: fn world, table, random ->
        case Loot.items(table, {:legacy, random}, at) do
          {:ok, stacks, random} -> {stacks, random, world}
          _ -> {[], random, world}
        end
      end
    }

    {machine, face, random, world} =
      Vault.tick(state.machine, at, state.face, level, {state.random, %{actions: []}})

    compare.(where, Enum.reverse(world.actions), CheckVaults.wanted(tick["actions"]))
    compare.("#{where}, the random", Integer.to_string(random), tick["random"])

    fields = Vault.write(%{}, machine)
    saved = tick["saved"] || state.saved

    compare.(
      "#{where}, saved",
      CheckVaults.saved(fields),
      CheckVaults.saved(CheckVaults.snbt(saved))
    )

    if sent = tick["sent"] do
      {:compound, ours} = BlockEntity.update_tag("minecraft:vault", {:compound, fields})

      compare.(
        "#{where}, sent",
        CheckVaults.saved(ours),
        CheckVaults.saved(CheckVaults.snbt(sent))
      )
    end

    %{state | machine: machine, face: face, random: random, players: rows, saved: saved}
  end)

  length(row["ticks"])
end

ticks =
  cases
  |> Task.async_stream(run, timeout: :infinity)
  |> Enum.sum_by(fn {:ok, n} -> n end)

IO.puts("PASS: #{length(cases)} vaults, #{ticks} ticks as vanilla's")
