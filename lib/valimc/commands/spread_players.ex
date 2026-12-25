defmodule Valimc.Commands.SpreadPlayers do
  @moduledoc """
  `/spreadplayers` (`SpreadPlayersCommand`, VMC-053q4): the targets, or their
  teams, at places at least a distance apart around a centre. The places push
  each other away and are drawn again where nobody can stand, in at most
  10,000 rounds, as vanilla does. The command's process reads each column it
  tries once, from published chunks, waiting for those not generated yet.
  """
  alias Valimc.Commands.{Entities, Feedback, Remote, Source, Targets}
  alias Valimc.Data.{BlockFacts, Float32, Grid}
  alias Valimc.Protocol.Registries
  alias Valimc.Text
  alias Valimc.Text.{Error, Number}
  alias Valimc.World.{Dimension, Scoreboard, View}

  @rounds 10_000
  # Chunks may have to generate; vanilla waits for each without an end.
  @wait_ms 30_000
  @far Float32.round(3.4028234663852886e38)
  @footing "minecraft:entities_can_teleport_to"

  def spreadplayers(%{"center" => center, "targets" => selector} = arguments, source) do
    {x, z} = Source.vec2(source, center)
    {min_y, height} = Dimension.bounds(source.dimension)
    max_height = Map.get(arguments, "maxHeight", min_y + height)
    targets = Targets.required_any(source, selector)

    if max_height < min_y,
      do: Error.fail!("commands.spreadplayers.failed.invalid.height", [max_height, min_y])

    range = arguments["maxRange"]

    area = %{
      x: {x - range, x + range},
      z: {z - range, z + range},
      top: max_height,
      bounds: {min_y, min_y + height},
      deadline: System.monotonic_time(:millisecond) + @wait_ms
    }

    teams = arguments["respectTeams"]
    group = if teams, do: &team/1, else: & &1.uuid
    groups = targets |> Enum.map(group) |> Enum.uniq()
    places = Enum.map(groups, fn _ -> anywhere(area) end)
    kind = if teams, do: "teams", else: "entities"
    count = length(places)

    {places, ground} =
      case spread(places, arguments["spreadDistance"], area, {View.new(source.dimension), %{}}) do
        {:ok, places, ground} ->
          {places, ground}

        {:error, closest} ->
          text = [count, {:float, x}, {:float, z}, Number.fixed(closest, 2)]
          Error.fail!("commands.spreadplayers.failed." <> kind, text)
      end

    # Everybody's own place, or its team's.
    placed = Map.new(Enum.zip(groups, places))
    chosen = for target <- targets, do: {target, placed[group.(target)]}
    move(chosen, source.dimension, area, ground)

    text = [count, {:float, x}, {:float, z}, average(chosen, places)]
    Feedback.success(source, Text.translatable("commands.spreadplayers.success." <> kind, text))
    count
  end

  # A player's team; any other entity is in none here, as in vanilla.
  defp team(%{kind: :body}), do: nil
  defp team(player), do: with(%{name: name} <- Scoreboard.team_of(player.name), do: name)

  defp move(chosen, dimension, area, {_, columns}) do
    poses =
      Map.new(chosen, fn {target, {x, z}} ->
        {fx, fz} = {floor(x), floor(z)}
        y = spawn_y(Map.fetch!(columns, {fx, fz}), area)

        {target.uuid,
         %{
           x: fx + 0.5,
           y: y * 1.0,
           z: fz + 0.5,
           yaw: target.yaw,
           pitch: target.pitch,
           dimension: dimension
         }}
      end)

    {bodies, players} = Enum.split_with(Enum.map(chosen, &elem(&1, 0)), &Entities.body?/1)
    Remote.run_all(players, &{:teleport, poses[&1.uuid]})
    Entities.teleport(bodies, &poses[&1.uuid])
  end

  # `spreadPositions`: rounds until nobody is too close and everybody stands,
  # or the closest two after the last round.
  defp spread(places, distance, area, ground, round \\ 0, closest \\ 0.0)
  defp spread(_, _, _, _, @rounds, closest), do: {:error, closest}

  defp spread(places, distance, area, ground, round, _closest) do
    {places, closest, crowded} = push(places, distance, area)

    {places, ground, unsafe} =
      if crowded do
        {places, ground, false}
      else
        Enum.reduce(places, {[], ground, false}, fn place, {done, ground, unsafe} ->
          {column, ground} = column(ground, place, area)

          if safe?(column, area),
            do: {[place | done], ground, unsafe},
            else: {[anywhere(area) | done], ground, true}
        end)
        |> then(fn {places, ground, unsafe} -> {Enum.reverse(places), ground, unsafe} end)
      end

    if crowded or unsafe,
      do: spread(places, distance, area, ground, round + 1, closest),
      else: {:ok, places, ground}
  end

  # One round of pushing, each place seeing those before it already moved.
  defp push(places, distance, area) do
    places = places |> Enum.with_index(&{&2, &1}) |> Map.new()
    count = map_size(places)

    {places, closest, crowded} =
      Enum.reduce(0..(count - 1), {places, @far, false}, fn i, {places, closest, crowded} ->
        {x, z} = here = places[i]

        {closest, near, dx, dz} =
          Enum.reduce(0..(count - 1), {closest, 0, 0.0, 0.0}, fn
            ^i, acc ->
              acc

            j, {closest, near, dx, dz} ->
              {ox, oz} = there = places[j]
              apart = distance(here, there)
              closest = min(apart, closest)

              if apart < distance,
                do: {closest, near + 1, dx + (ox - x), dz + (oz - z)},
                else: {closest, near, dx, dz}
          end)

        moved = if near > 0, do: away(here, dx / near, dz / near, area), else: here
        kept = clamp(moved, area)
        {Map.put(places, i, kept), closest, crowded or near > 0 or kept != moved}
      end)

    closest = if closest == @far, do: 0.0, else: closest
    {for(i <- 0..(count - 1), do: places[i]), closest, crowded}
  end

  defp away({x, z}, dx, dz, area) do
    length = :math.sqrt(dx * dx + dz * dz)
    if length > 0.0, do: {x - dx / length, z - dz / length}, else: anywhere(area)
  end

  defp clamp({x, z}, area), do: {within(x, area.x), within(z, area.z)}
  defp within(value, {low, high}), do: value |> max(low) |> min(high)

  defp anywhere(area), do: {between(area.x), between(area.z)}
  defp between({low, high}) when low >= high, do: low
  defp between({low, high}), do: :rand.uniform() * (high - low) + low

  defp distance({ax, az}, {bx, bz}),
    do: :math.sqrt((ax - bx) * (ax - bx) + (az - bz) * (az - bz))

  # The mean distance to the nearest other place. Vanilla sums its largest
  # double for everybody on the only place.
  defp average([_], _places), do: "0.00"
  defp average(_chosen, [_]), do: "Infinity"

  defp average(chosen, places) do
    nearest =
      for {_, place} <- chosen,
          do: places |> List.delete(place) |> Enum.map(&distance(place, &1)) |> Enum.min()

    Number.fixed(Enum.sum(nearest) / length(nearest), 2)
  end

  # The column's states from its highest place anybody could stand in down.
  defp column({view, columns}, {x, z}, area) do
    {x, z} = at = {floor(x), floor(z)}

    case columns do
      %{^at => column} ->
        {column, {view, columns}}

      _ ->
        case View.await(view, [Grid.chunk_key(x, z)], :spawn_search, area.deadline) do
          {:ok, view} ->
            {min_y, _} = area.bounds
            column = View.blocks(view, for(y <- top(area)..min_y//-1, do: {x, y, z}))
            {column, {view, Map.put(columns, at, column)}}

          {:error, _} ->
            Error.refuse!("The ground there took too long to load")
        end
    end
  end

  # Everything above the build height is air.
  defp top(%{top: top, bounds: {_, max_y}}), do: min(top, max_y) + 1

  # `Position.getSpawnY`: above the first block with two of air over it.
  defp spawn_y([first, second | rest], area),
    do: spawn_y(rest, top(area) - 2, BlockFacts.air?(first), BlockFacts.air?(second), area)

  defp spawn_y([], _y, _, _, area), do: area.top + 1

  defp spawn_y([state | rest], y, two, one, area) do
    air = BlockFacts.air?(state)
    if not air and one and two, do: y + 1, else: spawn_y(rest, y - 1, one, air, area)
  end

  defp safe?(column, area) do
    y = spawn_y(column, area) - 1
    y < area.top and footing?(Enum.at(column, top(area) - y))
  end

  # Water and lava are not in the tag.
  defp footing?(nil), do: false

  defp footing?(state),
    do: Valimc.Data.Blocks.block_id(state) in Registries.members("minecraft:block", @footing)
end
