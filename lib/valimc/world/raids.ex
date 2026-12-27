defmodule Valimc.World.Raids do
  @moduledoc """
  Raids (VMC-044e1): vanilla's `Raid` and what of `Raids` a group runs.

  A raid is a record (`valimc_core::mobs::raids`'s) its centre's section
  keeps in its `raids` part (`%{id => record}`), so it is saved, handed over
  and split with that section. The group ticks its raids once a tick, after
  its native mob world takes the tick's level and before natural spawning
  (`tick/2`), in one call over its `MobWorld`
  (`Valimc.Native.mob_world_raids_tick/3`): the call reads the group's
  blocks, POI claims, players and raiders and returns the records after the
  tick with what leaves them, which this module turns into the group's
  effects: the raiders a wave spawns (adopted by their sections as natural
  spawns are, finalized with reason `EVENT`), the bar's packets and the
  horn's per player, and Hero of the Village for the heroes at victory,
  sent once the victory's frame is durable (VMC-044e2).

  A player's Raid Omen (VMC-044e2, `Valimc.Player.Omens`) acts here through
  `create_or_extend/5`; one delivered from another group is classified
  against the omen receipts of the section it lands in (`classify_omen/3`,
  `Valimc.Txn.Receipts`), so a raid's level rises once per omen.

  A raid's id is a UUID; the bar's UUID is the raid's id, so a raid keeps
  its bar wherever it goes. The bar's players travel with the record; a
  loaded record starts without them, as a restart's reconnect starts the
  client without bars.
  """
  alias Valimc.Data.{EffectTypes, Grid}
  alias Valimc.Entity.{Body, Raiders, Store}
  alias Valimc.Native
  alias Valimc.Player.Statistics
  alias Valimc.Protocol.{BossPackets, CombatPackets}
  alias Valimc.Text
  alias Valimc.World.{Attributes, GameRules, Pois, Spawning, Tickets}

  @title Text.translatable("event.minecraft.raid")
  @victory Text.translatable("event.minecraft.raid.victory.full")
  @defeat Text.translatable("event.minecraft.raid.defeat.full")
  # `Raid`'s `ServerBossEvent`: red, ten notches, no flags.
  @color 2
  @overlay 2
  @flags 0
  @hero_ticks 48_000
  # `getRaidAt`'s reach (`VALID_RAID_RADIUS_SQR`).
  @reach_sqr 9216
  # The raid's counters: a change to only these waits for a checkpoint
  # (`Valimc.World.RegionStorage`), as the other counters do.
  @counters [
    :ticks_active,
    :cooldown,
    :post_raid,
    :total_health,
    :random,
    :celebration,
    :spawn_pos
  ]
  # Notes from the group's raiders are taken at least this often when it
  # has no raid (`Raids` ticks every tick; a group without one has nothing
  # to tick).
  @drain_ticks 20

  @doc """
  One tick of a group's raids: `sections` (`%{key => resource}`) and its
  `mob_world`, `dimension`, what gives its raid `players` (`{uuid, x, y, z,
  alive, spectator}`; without a raid nobody asks), what its spawning inputs last pushed (`seen`,
  `Valimc.World.SpawnInputs`) and game `tick`. Returns nil when there is
  nothing to run, else `%{raids: %{key => %{id => record}}, spawns: %{key
  => [record]}, sends: [{player, message}], heroes: {key, [{player,
  message}]} | nil, seen: seen}`: every section's raids after the tick (the
  sections that hold none left out), the raiders a wave spawned by section,
  the messages to players, the heroes' grants with the section of a raid
  won this tick (they wait for its frame) and what the inputs' sync pushed
  (a raid reads the group's blocks and chunks through them).
  """
  def tick(%{sections: sections} = group, tick) do
    held = for {key, r} <- sections, {_, record} <- r.raids, do: {key, record}

    if held == [] and rem(tick, @drain_ticks) != 0 do
      nil
    else
      request = %{
        environment: Spawning.environment(group.dimension),
        players: group.players.(),
        raids: GameRules.get(:raids),
        held: for({_, %{center: center}} <- held, chunk = held(sections, center), do: chunk)
      }

      # The blocks and chunks a raid reads are natural spawning's resident
      # inputs; a group without players has not pushed them this tick.
      seen =
        if held == [],
          do: group.seen,
          else: elem(Valimc.World.SpawnInputs.sync(group.mob_world, sections, group.seen), 0)

      {:ok, {records, spawns, bar, horns, heroes}} =
        Native.mob_world_raids_tick(group.mob_world, Enum.map(held, &elem(&1, 1)), request)

      old = Map.new(held, fn {key, record} -> {record.id, key} end)
      before = Map.new(held, fn {_, record} -> {record.id, record.status} end)
      keys = Map.keys(sections)

      raids =
        Enum.reduce(records, %{}, fn record, acc ->
          key = home(record, Map.fetch!(old, record.id), keys)
          Map.update(acc, key, %{record.id => record}, &Map.put(&1, record.id, record))
        end)

      won =
        Enum.find_value(records, fn record ->
          if record.status == :victory and before[record.id] != :victory,
            do: home(record, Map.fetch!(old, record.id), keys)
        end)

      %{
        raids: raids,
        spawns: spawned(spawns),
        sends: bar_sends(bar) ++ horn_sends(horns),
        heroes: if(heroes != [], do: {won, hero_sends(heroes, group.dimension)}),
        seen: seen
      }
    end
  end

  # The chunk of a raid's centre, if a ticket holds it (VMC-091).
  defp held(sections, {x, _, z}) do
    chunk = Grid.chunk_key(x, z)
    key = Grid.region_key(chunk)

    case sections do
      %{^key => %{tickets: tickets}} -> if Tickets.holds?(tickets, chunk), do: chunk
      _ -> nil
    end
  end

  # The section that keeps a raid: its centre's, if the group holds it,
  # else the one it was in.
  defp home(%{center: {x, _, z}}, was, keys) do
    key = Grid.region_key(Grid.chunk_key(x, z))
    if key in keys, do: key, else: was
  end

  # A wave's raiders as their sections adopt them. A ravager's rider names
  # the ravager it rides (VMC-044e4); its section links the two.
  defp spawned(spawns) do
    Enum.reduce(spawns, %{}, fn {type, uuid, {x, y, z}, wave, leader, raid, vehicle}, acc ->
      record = raider(type, uuid, {x * 1.0, y * 1.0, z * 1.0}, raid, wave, leader, vehicle)
      key = Grid.region_key(Grid.chunk_key(floor(x), floor(z)))
      Map.update(acc, key, [record], &[record | &1])
    end)
    |> Map.new(fn {key, list} -> {key, Enum.reverse(list)} end)
  end

  @doc """
  A wave's raider as its section adopts it (`spawnGroup` and `joinRaid`):
  of `type`, with `uuid` at `position`, in `raid`'s wave `wave`; a captain
  (`leader`) leads its patrol and wears the ominous banner, always dropped,
  before its spawn finishes (`setLeader`), so its `finalizeSpawn` sees it.
  Its spawn finishes with reason `EVENT` on its first turn. A rider names
  the uuid of the ravager it rides (`vehicle`).
  """
  def raider(type, uuid, position, raid, wave, leader, vehicle \\ nil) do
    {:ok, body} = Body.spawned(type, :event)
    body = %{body | mob: %{body.mob | vehicle: vehicle}}

    data =
      Map.merge(body.data, %{
        raid: raid,
        wave: wave,
        can_join_raid: true,
        ticks_outside_raid: 0,
        patrol_leader: leader,
        # `setPatrolLeader(true)` sets it patrolling too.
        patrolling: leader or Map.get(body.data, :patrolling, false)
      })

    body =
      if leader,
        do: %{
          body
          | mob: %{
              body.mob
              | equipment: Map.put(body.mob.equipment, :head, Raiders.ominous_banner()),
                drop_chances: Map.put(body.mob.drop_chances, :head, 2.0)
            }
        },
        else: body

    Store.body_record(%{body | data: data}, uuid, position)
  end

  defp bar_sends(ops) do
    for {raid, player, op} <- ops,
        do: {player, {:boss_packet, bar_packet(raid, op)}}
  end

  defp bar_packet(raid, {:add, name, progress}),
    do: BossPackets.add(raid, title(name), progress, @color, @overlay, @flags)

  defp bar_packet(raid, :remove), do: BossPackets.remove(raid)
  defp bar_packet(raid, {:name, name}), do: BossPackets.name(raid, title(name))
  defp bar_packet(raid, {:progress, p}), do: BossPackets.progress(raid, p)

  @doc "A bar name of the raid tick (`:raid`, `{:remaining, n}`, `:victory`, `:defeat`) as text."
  def title(:raid), do: @title
  def title(:victory), do: @victory
  def title(:defeat), do: @defeat

  def title({:remaining, n}) do
    @title
    |> Text.append(Text.literal(" - "))
    |> Text.append(Text.translatable("event.minecraft.raid.raiders_remaining", [n]))
  end

  # `playSound`: the horn, neutral, volume 64, one seed for every player.
  defp horn_sends(horns) do
    for {player, position, seed} <- horns,
        do:
          {player,
           {:boss_packet,
            CombatPackets.sound("minecraft:event.raid.horn", "neutral", position, 64.0, 1.0, seed)}}
  end

  # A hero gets the effect only in the raid's dimension (`level.getEntity`).
  defp hero_sends(heroes, dimension),
    do: for({player, amplifier} <- heroes, do: {player, {:raid_hero, dimension, amplifier}})

  @doc """
  What a section's raids send as it unloads (VMC-044e2): each bar's removal
  to the players it shows, as `[{player, message}]` (vanilla hides an
  inactive raid's bar).
  """
  def unloaded(raids) do
    for {id, %{bar: %{players: players}}} <- raids,
        player <- players,
        do: {player, {:boss_packet, BossPackets.remove(id)}}
  end

  @doc """
  Hero of the Village as victory grants it: 48000 ticks at `amplifier`, not
  ambient, without particles, with its icon (`{id, rung}` for
  `Valimc.Player.Vitals.apply_effect/3`).
  """
  def hero_effect(amplifier),
    do: {EffectTypes.id("hero_of_the_village"), [{@hero_ticks, amplifier, false, false, true}]}

  ## Records

  @doc """
  A loaded section's raids (`RegionStorage`'s part): as vanilla's load
  makes a raid, without the bar's players, the celebration's count or a
  cached spawn position, and with its bar shown.
  """
  def loaded(raids) do
    Map.new(raids, fn {id, record} ->
      {id,
       %{record | celebration: 0, spawn_pos: nil, bar: %{record.bar | players: [], visible: true}}}
    end)
  end

  @doc """
  Whether a changed raid record may wait for a checkpoint: only its
  counters (ticks, cooldown, post-raid ticks, total health, random, the
  celebration and the cached spawn position) and the bar's progress moved.
  """
  def counters_only?(old, new), do: settled(old) == settled(new)

  defp settled(record) do
    record
    |> Map.drop(@counters)
    |> Map.update!(:bar, &Map.delete(&1, :progress))
  end

  @doc """
  The raid of `raids` (records) at block `pos` (`getRaidAt`): the nearest
  active one whose centre is closer than 96 blocks, or nil.
  """
  def raid_at(raids, {x, y, z}) do
    raids
    |> Enum.filter(& &1.active)
    |> Enum.map(fn %{center: {cx, cy, cz}} = r ->
      {(cx - x) * (cx - x) + (cy - y) * (cy - y) + (cz - z) * (cz - z), r}
    end)
    |> Enum.filter(fn {d, _} -> d < @reach_sqr end)
    |> Enum.min_by(&elem(&1, 0), fn -> nil end)
    |> case do
      nil -> nil
      {_, raid} -> raid
    end
  end

  @doc """
  `Raids.createOrExtendRaid` without the player's part (VMC-044e2 adds the
  omen and the spectator check): over a group's `world` (`world/2`'s) and
  its `raids` (records), the raid at the mean of the occupied
  village POIs within 64 of block `pos` (else `pos`), or a new one there
  with a fresh id at `difficulty` (0..3), after it absorbs an omen of
  `amplifier` unless it started at the top level. `{:ok, record}`, or
  `:none` with the `raids` rule off (`rule`, the game rule's value unless
  given) or where the attribute `can_start_raid` is false (the Nether).
  """
  def create_or_extend(world, raids, pos, amplifier, difficulty, rule \\ GameRules.get(:raids)) do
    if rule and Map.get(world, :can_start_raid?, fn _ -> true end).(pos) do
      center = center(world, pos)

      record =
        raid_at(raids, center) ||
          Native.raid_new(:crypto.strong_rand_bytes(16), center, difficulty)

      record =
        if not record.started or record.omen_level < 5,
          do: Native.raid_absorb_omen(record, amplifier),
          else: record

      {:ok, record}
    else
      :none
    end
  end

  @doc "Player `uuid`'s omen made or raised the raid `record` before its first wave came."
  def triggered(%{groups_spawned: 0}, uuid), do: Statistics.award(uuid, :raid_trigger)
  def triggered(_record, _uuid), do: :ok

  ## Omens from other groups

  @omen_scheme {:prefix, "VMCRAIDOMEN"}

  @doc """
  The digest of a delivered omen `request` (`%{source, sequence, dimension,
  position, amplifier, spectator}`) for the section `route` (`{dimension,
  sx, sz}`) that holds its position: `{:ok, digest}`, or `{:error,
  :invalid_raid_omen}`.
  """
  def omen_digest(
        %{
          source: <<_::128>>,
          sequence: sequence,
          dimension: dimension,
          position: {x, y, z} = position,
          amplifier: amplifier,
          spectator: spectator
        },
        route
      )
      when is_integer(sequence) and sequence > 0 and is_integer(x) and is_integer(y) and
             is_integer(z) and is_integer(amplifier) and amplifier in 0..255 and
             is_boolean(spectator) do
    if Grid.section(dimension, Grid.chunk_key(x, z)) == route do
      body = {dimension, position, amplifier, spectator}
      {:ok, :crypto.hash(:sha256, :erlang.term_to_binary(body, [:deterministic]))}
    else
      {:error, :invalid_raid_omen}
    end
  end

  def omen_digest(_, _), do: {:error, :invalid_raid_omen}

  @doc """
  A delivered omen against a section's omen `receipts` (by player uuid):
  `:new`, `{:duplicate, :applied | :rejected}`, or `{:error, reason}` for a
  stale or conflicting one (`Valimc.Txn.Receipts.classify/5`).
  """
  def classify_omen(receipts, %{source: source, sequence: sequence}, digest) do
    case Valimc.Txn.Receipts.classify(receipts, source, sequence, digest, @omen_scheme) do
      {:duplicate, :already_applied} -> {:duplicate, :applied}
      {:duplicate, :already_rejected} -> {:duplicate, :rejected}
      {:error, :stale_transfer} -> {:error, :stale_raid_omen}
      {:error, :transfer_conflict} -> {:error, :raid_omen_conflict}
      :new -> :new
    end
  end

  @doc "The omen `receipts` with a new request's outcome (`:applied` or `:rejected`)."
  def record_omen(receipts, %{source: source, sequence: sequence}, digest, result),
    do: Valimc.Txn.Receipts.record(receipts, source, sequence, digest, @omen_scheme, result)

  @doc """
  What `create_or_extend/5` reads of a group in `dimension` with section
  `resources`: the published blocks, the POI tickets its villagers hold and
  whether a raid may start there (`Pois`' reader with `can_start_raid?`).
  """
  def world(dimension, resources) do
    view = Valimc.World.View.new(dimension)

    %{
      can_start_raid?: &Attributes.at(dimension, "minecraft:gameplay/can_start_raid", &1),
      read: &Valimc.World.View.block(view, &1),
      find: &find(view, &1, &2),
      pois: Pois.merge(for r <- resources, do: r.poi_claims)
    }
  end

  defp find(view, {x0, y0, z0, x1, y1, z1}, states) do
    list = MapSet.to_list(states)

    for cx <- Integer.floor_div(x0, 16)..Integer.floor_div(x1, 16),
        cz <- Integer.floor_div(z0, 16)..Integer.floor_div(z1, 16),
        {{x, y, z}, state} <- Valimc.World.View.find(view, {cx, cz}, list),
        x in x0..x1 and y in y0..y1 and z in z0..z1,
        do: {{x, y, z}, state}
  end

  # `BlockPos.containing` of the occupied village POIs' mean, in POI order.
  defp center(world, pos) do
    case Pois.in_range(world, Pois.village_types(), pos, 64, :occupied) do
      [] ->
        pos

      pois ->
        n = length(pois)

        {sx, sy, sz} =
          Enum.reduce(pois, {0.0, 0.0, 0.0}, fn {_, {x, y, z}}, {ax, ay, az} ->
            {ax + x, ay + y, az + z}
          end)

        scale = 1.0 / n
        {floor(sx * scale), floor(sy * scale), floor(sz * scale)}
    end
  end
end
