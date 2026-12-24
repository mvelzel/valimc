defmodule Valimc.World.TraderSpawner do
  @moduledoc """
  `WanderingTraderSpawner.spawn` (VMC-044a4), the overworld's: when
  `Valimc.World.TraderTimer` has a trader tried for near one of a group's
  players, the group does it after its natural spawns. The trader spawns by the
  meeting point within 48 blocks of the player (else the player), at one of ten
  random spots within 48 blocks on the ground, where it has room and the biome
  allows it. It wanders toward that point, keeps within 16 blocks of it and
  goes after 48000 ticks. Its facing draws on the group's level random.

  Up to two trader llamas come with it, each at one of ten random spots
  within 4 blocks of it, on its leads (VMC-046c4).
  """
  alias Valimc.World.{Pois, TraderTimer}
  alias Valimc.Data.{BlockFacts, EntityTypes, Float32, Grid, JavaRandom}
  alias Valimc.Entity.{Body, Store}

  @trader "minecraft:wandering_trader"
  @llama "minecraft:trader_llama"
  @meeting "minecraft:meeting"
  @without Valimc.Protocol.Data.tags()["minecraft:worldgen/biome"][
             "minecraft:without_wandering_trader_spawns"
           ]
           |> MapSet.new()

  @doc """
  One tick of the spawner for `group` with the level `random`: `{state,
  random, [{section key, record}]}`. `group.spawning.traders` is `%{told,
  try}`: what the timer was told of last, and where a player waits for a
  trader (nil: nowhere).
  """
  def tick(group, random) do
    state = Map.get(group.spawning, :traders) || new()

    if group.dimension != :overworld or not Valimc.World.GameRules.get(:spawn_wandering_traders) do
      {%{state | try: nil}, random, []}
    else
      at = for {x, y, z, _, _} <- group.players, do: {x, y, z}
      {made, random} = if state.try, do: arrive(group, state.try, random), else: {[], random}
      if made != [], do: TraderTimer.came()
      {%{told: TraderTimer.due(state.told, group.game_time, at), try: nil}, random, made}
    end
  end

  @doc "A group's fresh spawner state."
  def new, do: %{told: nil, try: nil}

  # `{records, level random}`, no record where none came. Where it looks draws
  # on a random of the try's own, as vanilla's spawner has.
  defp arrive(group, {px, py, pz}, random) do
    player = {floor(px), floor(py), floor(pz)}
    world = world(group)

    reference =
      case Pois.in_range(world, [@meeting], player, 48, :any) do
        [{_, pos} | _] -> pos
        [] -> player
      end

    {spot, own} = spot(group, JavaRandom.create(), reference, 48, 10)

    if spot == nil or not room?(world, spot) or biome_without?(group, spot) do
      {[], random}
    else
      {yaw, random} = yaw(random)
      trader = trader(spot, yaw, reference)
      {first, own, random} = llama(group, own, random, spot, trader.uuid)
      {second, _own, random} = llama(group, own, random, spot, trader.uuid)
      {[located(spot, trader) | first ++ second], random}
    end
  end

  # `tryToSpawnLlamaFor`.
  defp llama(group, own, random, by, trader) do
    case spot(group, own, by, 4, 10) do
      {nil, own} ->
        {[], own, random}

      {{x, y, z} = spot, own} ->
        {yaw, random} = yaw(random)
        {:ok, body} = Body.spawned(@llama, :event)
        leash = %{holder: {:mob, trader}}
        body = %{body | yaw: yaw, head_yaw: yaw, mob: %{body.mob | leash: leash}}
        at = {x + 0.5, y * 1.0, z + 0.5}
        record = Store.body_record(body, :crypto.strong_rand_bytes(16), at)
        {[located(spot, record)], own, random}
    end
  end

  defp located({x, _, z}, record), do: {Grid.region_key(Grid.chunk_key(x, z)), record}

  defp yaw(random) do
    {f, random} = JavaRandom.next_float(random)
    {wrap(Float32.round(f * 360.0)), random}
  end

  # `findSpawnPositionNear`: ten tries within `radius`, each on the spawn
  # heightmap where a trader may stand.
  defp spot(_group, own, _reference, _radius, 0), do: {nil, own}

  defp spot(group, own, {rx, _, rz} = reference, radius, tries) do
    {a, own} = JavaRandom.next_int(own, radius * 2)
    {b, own} = JavaRandom.next_int(own, radius * 2)
    {x, z} = {rx + a - radius, rz + b - radius}
    {region, siblings, absent} = Valimc.World.Spawning.stores(group)
    kind = EntityTypes.id(@trader)
    environment = group.environment

    case Valimc.Native.spawn_position_ok(
           region,
           siblings,
           absent,
           environment,
           kind,
           {x, nil, z},
           0
         ) do
      {:ok, {true, true, y}} -> {{x, y, z}, own}
      _ -> spot(group, own, reference, radius, tries - 1)
    end
  end

  # `hasEnoughSpace`: no block from the spot to one across, two up has a
  # collision shape.
  defp room?(world, {x, y, z}) do
    for dx <- 0..1, dy <- 0..2, dz <- 0..1, reduce: true do
      acc ->
        acc and
          case world.read.({x + dx, y + dy, z + dz}) do
            nil -> false
            state -> empty?(BlockFacts.collision(state))
          end
    end
  end

  defp empty?({:fixed, %{boxes: []}}), do: true
  defp empty?({:context, "minecraft:powder_snow"}), do: true
  defp empty?(_shape), do: false

  defp biome_without?(group, pos) do
    case Valimc.World.View.biome(Valimc.World.View.new(group.dimension), pos) do
      {:ok, id} ->
        MapSet.member?(@without, id)

      :error ->
        true
    end
  end

  defp world(group) do
    view = Valimc.World.View.new(group.dimension)

    %{
      read: &Valimc.World.View.block(view, &1),
      find: &find(view, &1, &2),
      pois: Pois.merge(for {_, r} <- group.sections, do: r.poi_claims),
      structures: %{}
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

  # `Mth.wrapDegrees`.
  defp wrap(degrees) do
    d = :math.fmod(degrees, 360.0)
    d = if d >= 180.0, do: d - 360.0, else: d
    Float32.round(if d < -180.0, do: d + 360.0, else: d)
  end

  # `EntityType.spawn(level, pos, EVENT)`: at the spot's bottom centre,
  # facing its drawn way, with its despawn delay, wander target and home.
  defp trader({x, y, z}, yaw, reference) do
    {:ok, body} = Body.spawned(@trader, :event)

    body = %{
      body
      | yaw: yaw,
        head_yaw: yaw,
        data: %{body.data | despawn_delay: 48_000, wander_target: reference},
        mob: %{body.mob | home: {reference, 16}}
    }

    Store.body_record(body, :crypto.strong_rand_bytes(16), {x + 0.5, y * 1.0, z + 0.5})
  end
end
