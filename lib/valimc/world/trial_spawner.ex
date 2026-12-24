defmodule Valimc.World.TrialSpawner do
  @moduledoc """
  What a trial spawner does in a tick (VMC-034u, `TrialSpawner.tickServer`,
  `TrialSpawnerState`, `TrialSpawnerStateData`), apart from the world it does it
  in.

  A machine is `read/1` of the block entity's compound: its configurations
  (`Valimc.Blocks.TrialConfig`), the players it `found`, its living `mobs`,
  its times (in game time), the spawn data of its `next` mob and the table it is
  `ejecting`, with what vanilla keeps in memory only: `shown` (it made its
  spinning mob) and `falling` (what an ominous trial drops).

  `tick/5` runs one over a `level`, a map of functions over the caller's own
  `world`: what it reads and draws is as vanilla has it, in vanilla's order, from
  one random (`Valimc.Data.JavaRandom`), so an oracle replays it. What it does to
  the world it hands over one by one (`act`):

    * `{:block, state, ominous}`, `:updated` (its block entity to the clients);
    * `{:event, id, cell, data}` (a level event), `{:sound, name, cell, pitch}`;
    * `{:omen, player, amplifier}`: Bad Omen becomes Trial Omen;
    * `{:discard, mob}`, and before it `{:event, 3012, ...}` where it stood;
    * `{:throw, stack, position, velocity}` (a reward), `{:item_spawner,
      position, stack, delay}` (`Valimc.Entity.OminousItemSpawner`).
  """
  import Bitwise, only: [bxor: 2, >>>: 2, &&&: 2]
  alias Valimc.Blocks.{Loot, TrialConfig}
  alias Valimc.Data.{Float32, JavaRandom, NBT}
  alias Valimc.Physics.Clip
  alias Valimc.Protocol.ItemStack

  # A mob further than this from the spawner's block is none of its.
  @leash 47 * 47
  # `DefaultDispenseItemBehavior.spawnItem` with accuracy 2.
  @spread 0.0172275 * 2

  @type level :: %{
          time: integer,
          seed: integer,
          can: boolean,
          block: (tuple -> integer | nil),
          players: (-> [map]),
          mob: (term, binary -> map | nil),
          spawn: (term, map, integer -> {binary | nil, integer, term}),
          loot: (term, String.t() -> {[ItemStack.t()], term}),
          act: (term, term -> term)
        }

  ## The compound

  @doc "The machine a block entity's compound (its fields) says."
  def read(fields) do
    long = fn name -> NBT.to_integer(fields[name], 64) || 0 end

    fields
    |> TrialConfig.read()
    |> Map.merge(%{
      found: uuids(fields["registered_players"]),
      mobs: uuids(fields["current_mobs"]),
      rests_until: long.("cooldown_ends_at"),
      spawns_at: long.("next_mob_spawns_at"),
      total: max(NBT.to_integer(fields["total_mobs_spawned"], 32) || 0, 0),
      next: spawn_data(fields["spawn_data"]),
      ejecting: with({:string, table} <- fields["ejecting_loot_table"], do: table),
      shown: false,
      falling: nil
    })
  end

  defp uuids({:list, {:int_array, list}}),
    do: Enum.uniq(for <<_::128>> = uuid <- list, do: uuid)

  defp uuids(_), do: []

  defp spawn_data({:compound, %{"entity" => {:compound, _}} = fields}), do: fields
  defp spawn_data(_), do: nil

  @doc "The block entity's `fields` with the state of `machine`, as vanilla saves it."
  def write(fields, machine) do
    list = fn uuids -> NBT.list(Enum.map(uuids, &{:int_array, &1})) end

    for {name, tag, none?} <- [
          {"registered_players", list.(machine.found), machine.found == []},
          {"current_mobs", list.(machine.mobs), machine.mobs == []},
          {"cooldown_ends_at", {:long, machine.rests_until}, machine.rests_until == 0},
          {"next_mob_spawns_at", {:long, machine.spawns_at}, machine.spawns_at == 0},
          {"total_mobs_spawned", {:int, machine.total}, machine.total == 0},
          {"spawn_data", {:compound, machine.next}, machine.next == nil},
          {"ejecting_loot_table", {:string, machine.ejecting}, machine.ejecting == nil}
        ],
        reduce: fields do
      fields -> if none?, do: Map.delete(fields, name), else: Map.put(fields, name, tag)
    end
  end

  @doc "Whether two machines are saved alike."
  def same?(a, b), do: %{a | shown: nil, falling: nil} == %{b | shown: nil, falling: nil}

  ## The tick

  @doc """
  A tick of `machine` at `position`, its block `{state, ominous}`:
  `{machine, block, random, world}`.
  """
  def tick(machine, position, block, level, {random, world}) do
    run = %{
      m: machine,
      at: position,
      state: elem(block, 0),
      ominous: elem(block, 1),
      level: level,
      random: random,
      world: world
    }

    run = run |> lose_mobs() |> step()
    {run.m, {run.state, run.ominous}, run.random, run.world}
  end

  defp lose_mobs(%{m: %{mobs: []}} = run), do: run

  defp lose_mobs(%{m: m, at: at} = run) do
    left =
      Enum.filter(m.mobs, fn uuid ->
        case run.level.mob.(run.world, uuid) do
          nil -> false
          %{position: position} -> square(cell(position), at) <= @leash
        end
      end)

    if left == m.mobs,
      do: run,
      else: put(run, mobs: left, spawns_at: run.level.time + active(run).ticks)
  end

  defp active(%{ominous: true, m: m}), do: m.ominous
  defp active(%{m: m}), do: m.normal

  defp put(run, fields), do: %{run | m: Map.merge(run.m, Map.new(fields))}

  defp act(run, action), do: %{run | world: run.level.act.(run.world, action)}

  defp enter(run, state),
    do: act(%{run | state: state}, {:block, state, run.ominous})

  defp ominous(run, ominous),
    do: act(%{run | ominous: ominous}, {:block, run.state, ominous})

  defp draw(run, fun, args) do
    {value, random} = apply(JavaRandom, fun, [run.random | args])
    {value, %{run | random: random}}
  end

  # `TrialSpawnerState.tickAndGetNext`.
  defp step(%{state: "inactive"} = run) do
    if run.m.shown do
      enter(run, "waiting_for_players")
    else
      run = next(run)

      if type(run.m.next),
        do: run |> put(shown: true) |> enter("waiting_for_players"),
        else: run
    end
  end

  defp step(%{state: "waiting_for_players"} = run) do
    with_mobs(run, fn run ->
      run = find_players(run)
      if run.m.found == [], do: run, else: enter(run, "active")
    end)
  end

  defp step(%{state: "active"} = run) do
    config = active(run)

    with_mobs(run, fn run ->
      more = max(length(run.m.found) - 1, 0)
      run = find_players(run)
      run = if run.ominous, do: drop_from_above(run), else: run
      %{level: %{time: time}, m: m} = run

      cond do
        m.total >= target(config.total_mobs, config.total_added, more) ->
          if m.mobs == [],
            do:
              run
              |> put(rests_until: time + m.cooldown, total: 0, spawns_at: 0)
              |> enter("waiting_for_reward_ejection"),
            else: run

        time >= m.spawns_at and
            length(m.mobs) < target(config.simultaneous_mobs, config.simultaneous_added, more) ->
          spawn_mob(run, config)

        true ->
          run
      end
    end)
  end

  defp step(%{state: "waiting_for_reward_ejection", m: m} = run) do
    if run.level.time >= m.rests_until - m.cooldown + 40,
      do: run |> sound("open_shutter", run.at) |> enter("ejecting_reward"),
      else: run
  end

  defp step(%{state: "ejecting_reward", m: m} = run) do
    cond do
      rem(run.level.time - (m.rests_until - m.cooldown), 30) != 0 ->
        run

      m.found == [] ->
        run |> sound("close_shutter", run.at) |> put(ejecting: nil) |> enter("cooldown")

      true ->
        run = if m.ejecting, do: run, else: choose_table(run)
        run = if run.m.ejecting, do: eject(run), else: run
        [paid | _] = in_order(m.found)
        put(run, found: List.delete(m.found, paid))
    end
  end

  defp step(%{state: "cooldown"} = run) do
    run = find_players(run)

    cond do
      run.m.found != [] ->
        run |> put(total: 0, spawns_at: 0) |> enter("active")

      run.level.time >= run.m.rests_until ->
        run = if run.ominous, do: ominous(run, false), else: run
        run |> forget() |> put(mobs: [], next: nil) |> enter("waiting_for_players")

      true ->
        run
    end
  end

  # Waiting or active, it starts over while the world lets nothing spawn, and
  # goes out when it has nothing to spawn.
  defp with_mobs(run, fun) do
    if run.level.can do
      run = next(run)

      if type(run.m.next) != nil or active(run).potentials != [],
        do: fun.(run),
        else: enter(run, "inactive")
    else
      run = forget(run)
      if run.state == "active", do: enter(run, "waiting_for_players"), else: run
    end
  end

  # `resetStatistics`.
  defp forget(run), do: put(run, found: [], total: 0, spawns_at: 0, rests_until: 0)

  defp target(base, added, more), do: floor(Float32.round(base + Float32.round(added * more)))

  ## The next mob

  # `getOrCreateNextSpawnData`.
  defp next(%{m: %{next: nil}} = run) do
    {data, run} = pick(run, active(run).potentials)
    run |> put(next: data || %{"entity" => {:compound, %{}}}) |> act(:updated)
  end

  defp next(run), do: run

  # `WeightedList.getRandom`: nothing drawn from an empty one.
  defp pick(run, []), do: {nil, run}

  defp pick(run, weighted) do
    {index, run} = draw(run, :next_int, [Enum.sum_by(weighted, &elem(&1, 1))])

    value =
      Enum.reduce_while(weighted, index, fn {value, weight}, index ->
        if index < weight, do: {:halt, {value}}, else: {:cont, index - weight}
      end)

    {elem(value, 0), run}
  end

  @doc "The entity type spawn data names, or nil."
  def type(%{"entity" => {:compound, %{"id" => {:string, id}}}}), do: id
  def type(_), do: nil

  # `spawnMob`: a try a tick until its next mob fits somewhere.
  defp spawn_mob(%{m: %{next: data}} = run, config) do
    case type(data) do
      nil ->
        run

      type ->
        {position, run} = spot(run, data, active(run).spawn_range)

        if seen?(run.level, run.at, position) do
          mob = %{type: type, data: data, position: position}
          {uuid, random, world} = run.level.spawn.(run.world, mob, run.random)
          run = %{run | random: random, world: world}
          if uuid, do: spawned(run, config, uuid, position), else: run
        else
          run
        end
    end
  end

  defp spot(%{at: {x, y, z}} = run, data, range) do
    {:compound, entity} = data["entity"]

    case position(entity["Pos"]) do
      nil ->
        {x1, run} = draw(run, :next_double, [])
        {x2, run} = draw(run, :next_double, [])
        {up, run} = draw(run, :next_int, [3])
        {z1, run} = draw(run, :next_double, [])
        {z2, run} = draw(run, :next_double, [])
        {{x + (x1 - x2) * range + 0.5, (y + up - 1) * 1.0, z + (z1 - z2) * range + 0.5}, run}

      position ->
        {position, run}
    end
  end

  defp position({:list, _} = list) do
    case Enum.map(NBT.items(list), &NBT.to_double/1) do
      [x, y, z] when is_float(x) and is_float(y) and is_float(z) -> {x, y, z}
      _ -> nil
    end
  end

  defp position(_), do: nil

  defp spawned(run, config, uuid, position) do
    flame = if run.ominous, do: 1, else: 0

    run =
      run
      |> act({:event, 3011, run.at, flame})
      |> act({:event, 3012, cell(position), flame})
      |> put(
        mobs: run.m.mobs ++ [uuid],
        total: run.m.total + 1,
        spawns_at: run.level.time + config.ticks
      )

    case pick(run, config.potentials) do
      {nil, run} -> run
      {data, run} -> run |> put(next: data) |> act(:updated)
    end
  end

  ## Players

  # `tryDetectPlayers`, once a second.
  defp find_players(%{level: level, at: at, state: state} = run) do
    if rem(JavaRandom.block_long(at) + level.time, 20) != 0 or
         (state == "cooldown" and run.ominous) do
      run
    else
      near =
        for player <- level.players.(),
            not player.barred,
            square(cell(player.position), at) < run.m.range * run.m.range,
            do: player

      sighted = Enum.filter(near, &seen?(level, at, &1.eye))
      omened = if run.ominous, do: nil, else: omened(sighted)
      run = if omened, do: become_ominous(run, omened), else: run

      if state != "cooldown" or omened != nil,
        do: register(run, if(run.m.found == [], do: sighted, else: near), omened != nil),
        else: run
    end
  end

  # `findPlayerWithOminousEffect`: the first with Trial Omen, else the last
  # with Bad Omen.
  defp omened(players) do
    Enum.find(players, &(&1.omen == :trial)) ||
      Enum.find(Enum.reverse(players), &match?({:bad, _}, &1.omen))
  end

  defp register(run, players, became_ominous) do
    case Enum.map(players, & &1.uuid) -- run.m.found do
      [] ->
        run

      new ->
        found = run.m.found ++ new
        run = put(run, found: found, spawns_at: max(run.level.time + 40, run.m.spawns_at))
        event = if run.ominous, do: 3019, else: 3013
        if became_ominous, do: run, else: act(run, {:event, event, run.at, length(found)})
    end
  end

  @doc "Whether a spawner at `at` sees the point `to` (`inLineOfSight`)."
  def seen?(level, {x, y, z} = at, to) do
    hit = Clip.clip(to, {x + 0.5, y + 0.5, z + 0.5}, :none, level.block, :visual)
    hit.miss or hit.position == at
  end

  ## Ominous trials

  defp become_ominous(run, player) do
    run =
      case player.omen do
        {:bad, amplifier} -> act(run, {:omen, player.uuid, amplifier})
        :trial -> run
      end

    run =
      run
      |> act({:event, 3020, cell(player.eye), 0})
      |> ominous(true)
      |> act({:event, 3020, run.at, 1})

    # `resetAfterBecomingOminous`.
    run =
      for uuid <- in_order(run.m.mobs),
          mob = run.level.mob.(run.world, uuid),
          reduce: run do
        run -> run |> act({:event, 3012, cell(mob.position), 0}) |> act({:discard, uuid})
      end

    %{ominous: config} = run.m
    time = run.level.time
    next = if config.potentials == [], do: run.m.next

    run
    |> put(next: next, total: 0, mobs: [], spawns_at: time + config.ticks)
    |> act(:updated)
    |> put(rests_until: time + config.item_ticks)
  end

  # `spawnOminousOminousItemSpawner`: what falls is drawn every tick.
  defp drop_from_above(run) do
    run = with %{m: %{falling: nil}} <- run, do: put(run, falling: falling(run))
    {stack, run} = pick(run, run.m.falling)

    if stack != nil and run.level.time >= run.m.rests_until do
      {position, run} = above(run)
      if position, do: item_spawner(run, stack, position), else: run
    else
      run
    end
  end

  # `getDispensingItems`: the same for the spawners around, by the world's seed.
  defp falling(%{at: {x, y, z}} = run) do
    around = {floor(x / 30), floor(y / 20), floor(z / 30)}
    <<seed::signed-64>> = <<run.level.seed + JavaRandom.block_long(around)::64>>
    {:ok, stacks, _} = Loot.items(active(run).items, seed, {0, 0, 0})
    for stack <- stacks, do: {%{stack | count: 1}, stack.count}
  end

  # `calculatePositionToSpawnSpawner`: above a player of the trial or a mob.
  defp above(%{m: m, at: at} = run) do
    players = Map.new(run.level.players.(), &{&1.uuid, &1})

    near =
      for uuid <- in_order(m.found),
          player = players[uuid],
          not player.barred and player.alive and near?(player, at, m.range),
          do: player

    if near == [] do
      {nil, run}
    else
      {mob?, run} = draw(run, :next_boolean, [])

      targets =
        if mob?,
          do:
            for(
              uuid <- in_order(m.mobs),
              mob = run.level.mob.(run.world, uuid),
              near?(mob, at, m.range),
              do: mob
            ),
          else: near

      {target, run} = one_of(run, targets)
      if target, do: over(run, target), else: {nil, run}
    end
  end

  defp near?(%{position: {px, py, pz}}, {x, y, z}, range) do
    {dx, dy, dz} = {px - (x + 0.5), py - (y + 0.5), pz - (z + 0.5)}
    dx * dx + dy * dy + dz * dz <= range * range
  end

  defp one_of(run, []), do: {nil, run}
  defp one_of(run, [one]), do: {one, run}

  defp one_of(run, list) do
    {index, run} = draw(run, :next_int, [length(list)])
    {Enum.at(list, index), run}
  end

  # `calculatePositionAbove`: under what is over it, if it is open there.
  defp over(run, %{position: {x, y, z} = from, height: height}) do
    {up, run} = draw(run, :next_int, [4])
    rise = Float32.round(Float32.round(height + 2.0) + up)
    {hx, hy, hz} = Clip.clip(from, {x, y + rise, z}, :none, run.level.block, :visual).position
    below = {hx, hy - 1, hz}
    {shape, _} = Clip.collider(run.level.block.(below) || 0, below)
    {if(shape.boxes == [], do: {hx + 0.5, hy - 0.5, hz + 0.5}), run}
  end

  defp item_spawner(run, stack, position) do
    {delay, run} = draw(run, :between, [60, 120])
    run = act(run, {:item_spawner, position, stack, delay})
    {a, run} = draw(run, :next_float, [])
    {b, run} = draw(run, :next_float, [])
    pitch = Float32.round(Float32.round(Float32.round(a - b) * Float32.round(0.2)) + 1.0)

    run
    |> sound("spawn_item_begin", cell(position), pitch)
    |> put(rests_until: run.level.time + run.m.ominous.item_ticks)
  end

  ## The reward

  defp choose_table(run) do
    {table, run} = pick(run, active(run).tables)
    put(run, ejecting: table)
  end

  defp eject(run) do
    case run.level.loot.(run.world, run.m.ejecting) do
      {[], world} ->
        %{run | world: world}

      {stacks, world} ->
        stacks
        |> Enum.reduce(%{run | world: world}, fn stack, run ->
          {position, velocity, random} = throw_up(run.at, run.random)
          act(%{run | random: random}, {:throw, stack, position, velocity})
        end)
        |> act({:event, 3014, run.at, 0})
    end
  end

  @doc """
  How an item flies out of the top of the block at `at`
  (`DefaultDispenseItemBehavior.spawnItem` upwards, as spawners and vaults throw):
  `{position, velocity, random}`.
  """
  def throw_up({x, y, z}, random) do
    # The push only counts sideways, but it is drawn.
    {_, random} = JavaRandom.next_double(random)

    {[vx, vy, vz], random} =
      Enum.map_reduce([0.0, 0.2, 0.0], random, fn mean, random ->
        {a, random} = JavaRandom.next_double(random)
        {b, random} = JavaRandom.next_double(random)
        {mean + @spread * (a - b), random}
      end)

    {{x + 0.5, y + 1.2 - 0.125, z + 0.5}, {vx, vy, vz}, random}
  end

  ## Places and sounds

  defp sound(run, name, cell, pitch \\ 1.0),
    do: act(run, {:sound, "minecraft:block.trial_spawner." <> name, cell, pitch})

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  defp square({ax, ay, az}, {bx, by, bz}) do
    {dx, dy, dz} = {ax - bx, ay - by, az - bz}
    dx * dx + dy * dy + dz * dz
  end

  # The order a `HashSet` of these uuids gives them in, which decides who is
  # paid first and who an item falls on.
  defp in_order(uuids) do
    size = Enum.find(Stream.iterate(16, &(&1 * 2)), &(length(uuids) <= &1 * 0.75))

    Enum.sort_by(uuids, fn <<a::32, b::32, c::32, d::32>> ->
      hash = a |> bxor(b) |> bxor(c) |> bxor(d)
      bxor(hash, hash >>> 16) &&& size - 1
    end)
  end
end
