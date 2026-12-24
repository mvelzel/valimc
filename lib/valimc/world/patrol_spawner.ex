defmodule Valimc.World.PatrolSpawner do
  @moduledoc """
  `PatrolSpawner` (VMC-044d6), the overworld's, run by a group after its
  phantoms and before its cats while monsters and patrols spawn: every ten
  to eleven minutes, from the group's level random, while the sky is bright
  one time in five a random player of the group (`getRandomPlayer`) that is
  not spectating and stands more than two sections from a village gets a
  patrol 24 to 47 blocks off on both axes at its height. Where the chunks
  within ten blocks are loaded, the early-game timeline has passed (the
  overworld clock's 120000th tick) and the noise biome allows patrols (not
  mushroom fields), `ceil(local difficulty) + 1` pillagers stand on the
  surface (`Valimc.Native.spawn_patrol/8`): the first leads, the rest follow
  a few blocks apart. They finalize as patrol spawns; the leader draws its
  patrol target there.

  Vanilla's countdown and player are the level's; here each group with
  players counts down on its own, as the cat and phantom spawners do. The
  local difficulty reads no time inhabited (as the phantoms').
  """
  alias Valimc.Data.{EntityTypes, Grid, JavaRandom, SpawnFacts}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.World.{GameRules, Pois}

  @pillager "minecraft:pillager"

  @doc """
  One tick of the spawner for `group` (`Valimc.World.Spawning.plan/1`'s)
  with the level `random`: `{countdown, random, [{section key, record}]}`.
  """
  def tick(group, random) do
    countdown = Map.get(group.spawning, :patrols, 0)
    env = group.environment

    if group.dimension != :overworld or not GameRules.get(:spawn_mobs) do
      {countdown, random, []}
    else
      context = %{
        enemies: env.difficulty != 0 and GameRules.get(:spawn_monsters),
        rule: GameRules.get(:spawn_patrols),
        players: group.players,
        darken: env.darken,
        ticks: Valimc.World.Clock.day_ticks(),
        difficulty: &local_difficulty(group, &1),
        village?: &(Pois.sections_to_village(world(group), Pois.section(&1)) <= 2),
        place: &place(group, &1, &2, &3)
      }

      {countdown, random, members} = decide(countdown, random, context)
      {countdown, random, records(members)}
    end
  end

  @doc """
  The spawner's tick: `countdown` and `random` as kept, and `context` what
  it reads (whether monsters spawn, `enemies`, and the `rule`; `players` as
  `{x, y, z, spectator, _}`, the sky's `darken`, the overworld clock's
  `ticks`, the `difficulty` at a block, `village?.(block)` and `place.(spot, size,
  random)` giving `{members, random}`): `{countdown, random, members}`, the
  leader first.
  """
  def decide(countdown, random, %{enemies: enemies, rule: rule})
      when not enemies or not rule,
      do: {countdown, random, []}

  def decide(countdown, random, context) do
    countdown = countdown - 1

    if countdown > 0 do
      {countdown, random, []}
    else
      {n, random} = JavaRandom.next_int(random, 1200)
      countdown = countdown + 12_000 + n

      # `isBrightOutside`: the overworld's time is never fixed.
      if context.darken < 4 do
        {random, members} = chance(random, context)
        {countdown, random, members}
      else
        {countdown, random, []}
      end
    end
  end

  defp chance(random, context) do
    case JavaRandom.next_int(random, 5) do
      {0, random} when context.players != [] -> player(random, context)
      {_, random} -> {random, []}
    end
  end

  defp player(random, context) do
    {n, random} = JavaRandom.next_int(random, length(context.players))

    case Enum.at(context.players, n) do
      {_, _, _, true, _} ->
        {random, []}

      {x, y, z, _, _} ->
        block = {floor(x), floor(y), floor(z)}
        if context.village?.(block), do: {random, []}, else: spot(random, block, context)
    end
  end

  defp spot(random, {x, y, z}, context) do
    {dx, random} = offset(random)
    {dz, random} = offset(random)
    spot = {x + dx, y, z + dz}

    if early_game_over?(context.ticks) do
      local = context.difficulty.(spot)
      size = ceil(Valimc.Living.LocalDifficulty.effective(local)) + 1
      {members, random} = context.place.(spot, size, random)
      {random, members}
    else
      {random, []}
    end
  end

  defp offset(random) do
    {n, random} = JavaRandom.next_int(random, 24)
    {negative, random} = JavaRandom.next_boolean(random)
    {(24 + n) * if(negative, do: -1, else: 1), random}
  end

  @doc """
  The `EARLY_GAME` timeline's `can_pillager_patrol_spawn` at overworld
  clock `ticks`: its keyframes as steps (false until the 120000th tick).
  """
  def early_game_over?(ticks) do
    %{"keyframes" => frames} =
      SpawnFacts.dimension("minecraft:overworld")["tracks"]["can_pillager_patrol_spawn"]

    [[_, first] | _] = frames

    value =
      Enum.reduce(frames, first, fn [t, v], acc -> if ticks >= t, do: v, else: acc end)

    value != 0
  end

  defp local_difficulty(group, {x, _, z} = pos) do
    section = group.sections[Grid.region_key(Grid.chunk_key(x, z))]
    Valimc.World.NearDifficulty.at(group.dimension, section && section.blocks, pos)
  end

  defp place(group, {x, y, z}, size, random) do
    {region, siblings, absent} = Valimc.World.Spawning.stores(group)

    {:ok, {members, random}} =
      Valimc.Native.spawn_patrol(
        region,
        siblings,
        absent,
        group.environment,
        EntityTypes.id(@pillager),
        {x, y, z},
        size,
        random
      )

    {members, random}
  end

  # The pillagers at their blocks (`setPos` of the block's corner), the
  # first leading; each finalizes as a patrol's.
  defp records(members) do
    members
    |> Enum.with_index()
    |> Enum.map(fn {{x, y, z}, i} ->
      {:ok, body} = Body.spawned(@pillager, :patrol)
      body = if i == 0, do: put_in(body.data.patrol_leader, true), else: body
      record = Store.body_record(body, :crypto.strong_rand_bytes(16), {x * 1.0, y * 1.0, z * 1.0})
      {Grid.region_key(Grid.chunk_key(x, z)), record}
    end)
  end

  # What the village test reads of the group: its sections' POI tickets and
  # the published blocks.
  defp world(group) do
    view = Valimc.World.View.new(group.dimension)

    %{
      read: &Valimc.World.View.block(view, &1),
      pois: Pois.merge(for r <- Map.values(group.sections), do: r.poi_claims)
    }
  end
end
