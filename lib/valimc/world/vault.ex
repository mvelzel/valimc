defmodule Valimc.World.Vault do
  @moduledoc """
  What a vault does (VMC-034v, `VaultBlockEntity.Server`, `VaultState`), apart
  from the world it does it in; its facts are VaultOracle's.

  A machine is `read/1` of the block entity's compound: its configuration (the
  `table` it pays from, one it shows of instead (`override`), its `key`, when it
  `wakes` and how far it stays `awake`), the players `rewarded`, oldest first,
  the `items` it still throws, last first, of a `total`, when it moves on
  (`resumes_at`, in game time), the item `shown` and the players `connected`; and
  what vanilla keeps in memory only: when it last refused (`refused_at`). `look`
  asks the next tick for the players again, after a key.

  `tick/5` and `insert/6` run it over the caller's own `world` as
  `Valimc.World.TrialSpawner` does, `act` being handed `{:block, state,
  ominous}`, `:updated`, `{:event, id, cell, data}`, `{:sound, name, cell,
  pitch}` and `{:throw, stack, position, velocity}`.
  """
  use Valimc.Data.Facts, "registry/vaults.json"
  alias Valimc.Data.{Float32, JavaRandom, NBT}
  alias Valimc.Protocol.{ItemData, ItemStack}
  alias Valimc.World.TrialSpawner

  key = ItemStack.new(@facts["key_item"]["id"], @facts["key_item"]["count"])

  @default %{
    table: @facts["loot_table"],
    override: nil,
    wakes: @facts["activation_range"],
    awake: @facts["deactivation_range"],
    key: key
  }
  @range @facts["deactivation_range"]
  @most @facts["rewarded_players"]

  # Ticks between two looks for players, and between two items thrown.
  @pace 20
  @unlocking 14
  # At most one refusal is heard in so many.
  @refusals 15

  ## The compound

  @doc "The machine a block entity's compound (its fields) says."
  def read(fields) do
    server = compound(fields["server_data"])
    shared = compound(fields["shared_data"])
    items = stacks(server["items_to_eject"])

    Map.merge(config(fields["config"]), %{
      rewarded: uuids(server["rewarded_players"]),
      items: Enum.reverse(items),
      total: NBT.to_integer(server["total_ejections_needed"], 32) || 0,
      resumes_at: NBT.to_integer(server["state_updating_resumes_at"], 64) || 0,
      shown: stack(shared["display_item"]),
      connected: Enum.sort(uuids(shared["connected_players"])),
      range: number(shared["connected_particles_range"], @range),
      refused_at: 0,
      look: false
    })
  end

  defp compound({:compound, fields}), do: fields
  defp compound(_), do: %{}

  # `VaultConfig.CODEC`: each field with its default but the key; one that wakes
  # further than it stays awake is none.
  defp config({:compound, fields}) do
    config = %{
      table: id(fields["loot_table"]) || @default.table,
      override: id(fields["override_loot_table_to_display"]),
      wakes: number(fields["activation_range"], @default.wakes),
      awake: number(fields["deactivation_range"], @default.awake),
      key: stack(fields["key_item"])
    }

    if config.wakes > config.awake, do: @default, else: config
  end

  defp config(_), do: @default

  defp number(tag, default) do
    case NBT.to_double(tag) do
      value when is_float(value) -> value
      _ -> default
    end
  end

  defp id({:string, id}), do: if(String.contains?(id, ":"), do: id, else: "minecraft:" <> id)
  defp id(_), do: nil

  defp uuids({:list, {:int_array, list}}),
    do: Enum.uniq(for <<_::128>> = uuid <- list, do: uuid)

  defp uuids(_), do: []

  # `ItemStack.CODEC.listOf`: one that does not read spoils them all.
  defp stacks({:list, _} = list) do
    stacks = Enum.map(NBT.items(list), &stack/1)
    if nil in stacks, do: [], else: stacks
  end

  defp stacks(_), do: []

  defp stack({:compound, _} = tag) do
    case ItemData.stack(tag) do
      {:ok, stack} -> stack
      _ -> nil
    end
  end

  defp stack(_), do: nil

  @doc "The block entity's `fields` with the state of `machine`, as vanilla saves it."
  def write(fields, machine) do
    list = fn uuids -> NBT.list(Enum.map(uuids, &{:int_array, &1})) end
    tags = fn stacks -> NBT.list(Enum.map(stacks, &ItemData.tag/1)) end

    server =
      said([
        {"rewarded_players", list.(machine.rewarded), machine.rewarded == []},
        {"state_updating_resumes_at", {:long, machine.resumes_at}, machine.resumes_at == 0},
        {"items_to_eject", tags.(Enum.reverse(machine.items)), machine.items == []},
        {"total_ejections_needed", {:int, machine.total}, machine.total == 0}
      ])

    shared =
      said([
        {"display_item", machine.shown && ItemData.tag(machine.shown), machine.shown == nil},
        {"connected_players", list.(machine.connected), machine.connected == []},
        {"connected_particles_range", NBT.double(machine.range), machine.range == @range}
      ])

    config =
      said([
        {"loot_table", {:string, machine.table}, machine.table == @default.table},
        {"override_loot_table_to_display", {:string, machine.override}, machine.override == nil},
        {"activation_range", NBT.double(machine.wakes), machine.wakes == @default.wakes},
        {"deactivation_range", NBT.double(machine.awake), machine.awake == @default.awake},
        {"key_item", machine.key && ItemData.tag(machine.key), machine.key == nil}
      ])

    Map.merge(fields, %{"config" => config, "server_data" => server, "shared_data" => shared})
  end

  defp said(fields),
    do: {:compound, for({name, tag, false} <- fields, into: %{}, do: {name, tag})}

  @doc """
  Whether two machines have to be saved apart: when one looks for players again
  is not worth it.
  """
  def same?(a, b), do: settled(a) == settled(b)

  defp settled(machine) do
    resumes = if machine.items == [] and machine.total == 0, do: nil, else: machine.resumes_at
    %{machine | resumes_at: resumes, refused_at: nil, look: nil}
  end

  @doc "What clients are sent of `a` and `b` is the same."
  def alike?(a, b),
    do: a.shown == b.shown and a.connected == b.connected

  ## The tick

  @doc """
  A tick of `machine` at `position`, its block `{state, ominous}`:
  `{machine, block, random, world}`. `level` holds the `time`, `players` (as
  `TrialSpawner`'s), `show` (`{stacks, random, world}` a table gives from the
  caller's world and the random) and `act`.
  """
  def tick(machine, position, {state, ominous}, level, {random, world}) do
    run = %{
      m: machine,
      at: position,
      state: state,
      ominous: ominous,
      level: level,
      random: random,
      world: world
    }

    run = if machine.look, do: run |> put(look: false) |> connect(machine.awake), else: run
    run = if state == "active" and rem(level.time, 20) == 0, do: turn(run), else: run
    run = if level.time >= run.m.resumes_at, do: step(run), else: run
    # What a key changed since the last tick is told now too.
    told? = machine.look or not alike?(run.m, machine)
    run = if told?, do: act(run, :updated), else: run
    {run.m, {run.state, run.ominous}, run.random, run.world}
  end

  # `VaultState.tickAndGetNext`.
  defp step(%{state: "inactive"} = run), do: look(run, run.m.wakes)
  defp step(%{state: "active"} = run), do: look(run, run.m.awake)
  defp step(%{state: "unlocking"} = run), do: run |> pause(@pace) |> enter("ejecting")

  defp step(%{state: "ejecting", m: %{items: []}} = run),
    do: run |> put(total: 0) |> look(run.m.awake)

  defp step(%{state: "ejecting", m: %{items: [stack | rest]} = m} = run) do
    {position, velocity, random} = TrialSpawner.throw_up(run.at, run.random)

    %{run | random: random}
    |> put(items: rest, shown: List.first(rest))
    |> act({:throw, stack, position, velocity})
    |> act({:event, 3017, run.at, 0})
    |> sound("eject_item", pitch(m))
    |> pause(@pace)
  end

  defp pitch(machine) do
    rise = Float32.round(Float32.round(0.4) * progress(machine))
    Float32.round(Float32.round(0.8) + rise)
  end

  # `ejectionProgress`.
  defp progress(%{total: 1}), do: 1.0

  defp progress(%{total: total, items: items}),
    do: Float32.round(1.0 - Float32.round(Float32.round(length(items) - 1.0) / (total - 1.0)))

  defp look(run, range) do
    run = run |> connect(range) |> pause(@pace)
    next = if run.m.connected == [], do: "inactive", else: "active"
    if next == run.state, do: run, else: enter(run, next)
  end

  # `updateConnectedPlayersWithinRange`: creative ones too, those it paid not.
  defp connect(run, range) do
    near =
      for player <- run.level.players.(),
          not player.spectator,
          square(cell(player.position), run.at) < range * range,
          player.uuid not in run.m.rewarded,
          do: player.uuid

    put(run, connected: Enum.sort(near))
  end

  defp pause(run, ticks), do: put(run, resumes_at: run.level.time + ticks)

  # `VaultState.onTransition`.
  defp enter(run, to) do
    from = run.state
    run = act(%{run | state: to}, {:block, to, run.ominous})
    run = if from == "ejecting", do: sound(run, "close_shutter"), else: run
    kind = if run.ominous, do: 1, else: 0

    case to do
      "inactive" ->
        run |> put(shown: nil) |> act({:event, 3016, run.at, kind})

      "active" ->
        run = if run.m.shown, do: run, else: turn(run)
        act(run, {:event, 3015, run.at, kind})

      "unlocking" ->
        sound(run, "insert_item")

      "ejecting" ->
        sound(run, "open_shutter")
    end
  end

  # `cycleDisplayItemFromLootTable`.
  defp turn(%{m: %{key: nil}} = run), do: put(run, shown: nil)

  defp turn(run) do
    case run.level.show.(run.world, run.m.override || run.m.table, run.random) do
      {[], random, world} ->
        put(%{run | random: random, world: world}, shown: nil)

      {stacks, random, world} ->
        {index, random} = JavaRandom.next_int(random, length(stacks))
        put(%{run | random: random, world: world}, shown: Enum.at(stacks, index))
    end
  end

  ## The key

  @doc """
  `player` (its uuid) uses `stack` on the vault (`tryInsertKey`): `{taken,
  machine, block, world}`, `taken` how many of the stack it keeps, or `:pass` when
  it takes no notice. `level` holds the `time`, `act` and `loot` (`{stacks,
  world}` its table gives that player).
  """
  def insert(%{key: key} = machine, position, {"active", ominous}, level, {player, stack}, world) do
    run = %{
      m: machine,
      at: position,
      state: "active",
      ominous: ominous,
      level: level,
      random: 0,
      world: world
    }

    cond do
      key == nil -> done(run, 0)
      not fits?(stack, key) -> run |> refuse("insert_item_fail") |> done(0)
      player in machine.rewarded -> run |> refuse("reject_rewarded_player") |> done(0)
      true -> pay(run, player)
    end
  end

  def insert(_machine, _position, _block, _level, _use, _world), do: :pass

  defp done(run, taken), do: {taken, run.m, {run.state, run.ominous}, run.world}

  defp fits?(stack, key), do: stack.count >= key.count and ItemStack.same_item?(stack, key)

  defp refuse(run, sound) do
    if run.level.time >= run.m.refused_at + @refusals,
      do: run |> sound(sound) |> put(refused_at: run.level.time),
      else: run
  end

  defp pay(run, player) do
    case run.level.loot.(run.world, run.m.table) do
      {[], world} ->
        done(%{run | world: world}, 0)

      {stacks, world} ->
        %{run | world: world}
        |> put(
          items: Enum.reverse(stacks),
          total: length(stacks),
          shown: List.last(stacks),
          rewarded: Enum.take(run.m.rewarded ++ [player], -@most),
          look: true
        )
        |> pause(@unlocking)
        |> enter("unlocking")
        |> done(run.m.key.count)
    end
  end

  ## Small things

  defp put(run, fields), do: %{run | m: Map.merge(run.m, Map.new(fields))}
  defp act(run, action), do: %{run | world: run.level.act.(run.world, action)}

  defp sound(run, name, pitch \\ 1.0),
    do: act(run, {:sound, "minecraft:block.vault." <> name, run.at, pitch})

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  defp square({ax, ay, az}, {bx, by, bz}) do
    {dx, dy, dz} = {ax - bx, ay - by, az - bz}
    dx * dx + dy * dy + dz * dz
  end
end
