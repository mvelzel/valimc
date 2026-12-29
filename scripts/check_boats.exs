# VMC-046a1: the physics kernel's boat tick against vanilla's (`BoatOracle`),
# each tick from vanilla's own state before it.
# Its fire and damage (`Valimc.Entity.Boat.tick/4`) are checked the same way.
alias Valimc.Entity.Boat
alias Valimc.Physics.Kernel
Valimc.Data.BlockFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()

true =
  raw["version"] == Valimc.Data.Version.minecraft() and
    raw["server_sha1"] == Valimc.Data.Version.server_sha1()

vec = &List.to_tuple/1

status = fn
  nil -> nil
  name -> String.to_existing_atom(name)
end

[:in_water, :under_water, :under_flowing_water, :on_land, :in_air]

boat = fn b, size ->
  %{
    position: vec.(b["position"]),
    velocity: vec.(b["velocity"]),
    yaw: b["yaw"],
    on_ground: b["on_ground"],
    no_gravity: b["no_gravity"],
    size: size,
    status: status.(b["status"]),
    sunk: b["sunk"],
    spin: b["spin"],
    land_friction: b["land_friction"],
    last_yd: b["last_yd"],
    bubble_time: b["bubble_time"],
    above_bubbles: b["above_bubbles"],
    bubbles_drag: b["bubbles_drag"],
    stuck: vec.(b["stuck"]),
    fall: b["fall"] * 1.0,
    wet: b["wet"],
    occupied: false,
    driven: false,
    moves: [],
    seats: 2,
    lead: nil
  }
end

# A boat with what its lead's holder is this tick (VMC-097b).
led = fn boat, b, leader ->
  if leader && b["momentum"] do
    size = {leader["width"], leader["height"]}
    holder = {vec.(leader["position"]), size, leader["yaw"], vec.(leader["movement"])}
    %{boat | lead: {holder, leader["quad"], b["momentum"], nil}}
  else
    boat
  end
end

vehicle = fn b -> Map.new(~w(hurt hurt_dir damage fire_ticks)a, &{&1, b[to_string(&1)]}) end

scene_view = fn cells ->
  air = for x <- -16..16, y <- 50..96, z <- -16..16, into: %{}, do: {{x, y, z}, 0}
  Valimc.World.View.of(Map.merge(air, cells))
end

{ticks, differences} =
  raw["scenes"]
  |> Task.async_stream(
    fn scene ->
      size = vec.(raw["sizes"][if(scene["name"] =~ "raft", do: "bamboo_raft", else: "oak_boat")])
      cells = Map.new(scene["blocks"], fn [x, y, z, s] -> {{x, y, z}, s} end)

      near =
        for n <- scene["near"],
            do: %{
              position: vec.(n["position"]),
              box: vec.(n["box"]),
              vehicle: false,
              boards: false,
              rides: nil,
              boat: false
            }

      {_, _, count, bad} =
        Enum.reduce(
          Enum.with_index(scene["steps"]),
          {cells, scene_view.(cells), 0, []},
          fn {row, tick}, {cells, view, count, bad} ->
            boats = Enum.map(row["before"], &led.(boat.(&1, size), &1, row["leader"]))
            {:ok, results} = Kernel.boats(view, boats, near, nil)
            wanted = Enum.map(row["after"], &led.(boat.(&1, size), &1, row["leader"]))

            got =
              Enum.map(results, fn
                {:ok, next, _} -> %{next | seats: 2}
                other -> other
              end)

            outcomes = for {:ok, _, outcome} <- results, do: outcome

            events =
              for %{column: drag} when drag != nil <- outcomes, do: if(drag, do: 71, else: 72)

            # A honey slide's event has a chance of one in five.
            wanted_events = Enum.reject(row["events"], &(&1 == 53))
            slid = 53 not in row["events"] or Enum.any?(outcomes, & &1.slid)

            ticked =
              for {{:ok, next, outcome}, before} <- Enum.zip(results, row["before"]) do
                data = Map.merge(Boat.data("minecraft:oak_boat"), vehicle.(before))

                body = %{
                  data: data,
                  velocity: nil,
                  yaw: nil,
                  on_ground: nil,
                  passengers: [],
                  preserved: nil,
                  ride: nil
                }

                case Boat.tick(body, next, outcome, fn -> false end) do
                  {:ok, %{data: data}, heard} ->
                    {Map.take(data, ~w(hurt hurt_dir damage fire_ticks)a), heard}

                  {:broken, heard} ->
                    {:broken, heard}
                end
              end

            damage = Enum.map(ticked, &elem(&1, 0))

            heard =
              for {_, heard} <- ticked,
                  sound when is_atom(sound) <- heard,
                  do: if(sound == :scorch, do: "sizzle", else: "#{sound}")

            wanted_damage =
              for b <- row["after"], do: if(b["destroyed"], do: :broken, else: vehicle.(b))

            snaps =
              for {b, a} <- Enum.zip(row["before"], row["after"]),
                  do: a["snapped"] == true and b["snapped"] == false

            broken = outcomes |> Enum.flat_map(& &1.pads) |> Enum.uniq() |> Enum.sort()

            pushed =
              for {_, i} <- Enum.with_index(near) do
                for(%{pushed: pushes} <- outcomes, {^i, p} <- pushes, do: p)
                |> Enum.reduce({0.0, 0.0, 0.0}, fn {a, b, c}, {x, y, z} ->
                  {x + a, y + b, z + c}
                end)
              end

            bad =
              Enum.reduce(Enum.zip([boats, got, wanted]), bad, fn
                {_, same, same}, bad ->
                  bad

                {before, got, wanted}, bad when is_map(got) ->
                  keys = for {k, v} <- got, v != wanted[k], do: {k, v, wanted[k]}
                  if keys == [], do: bad, else: [{scene["name"], tick, keys, before} | bad]

                {before, got, _}, bad ->
                  [{scene["name"], tick, got, before} | bad]
              end)

            gone = row["broken"] |> Enum.map(vec) |> Enum.sort()

            other =
              for {name, got, wanted} <- [
                    {:events, events, wanted_events},
                    {:slid, slid, true},
                    {:snapped, Enum.map(outcomes, & &1.snapped), snaps},
                    {:damage, damage, wanted_damage},
                    {:broken, broken, gone},
                    {:heard, Enum.sort(heard), Enum.sort(row["heard"])},
                    {:pushed, pushed, Enum.map(row["pushed"], vec)}
                  ],
                  got != wanted,
                  do: {scene["name"], tick, name, got, wanted}

            {cells, view} =
              if gone == [] do
                {cells, view}
              else
                cells = Map.drop(cells, gone)
                {cells, scene_view.(cells)}
              end

            {cells, view, count + length(boats), other ++ bad}
          end
        )

      {count, Enum.reverse(bad)}
    end,
    timeout: :infinity
  )
  |> Enum.reduce({0, []}, fn {:ok, {n, bad}}, {count, all} -> {count + n, all ++ [bad]} end)

differences = Enum.reject(differences, &(&1 == []))

if differences != [] do
  for bad <- differences, do: IO.inspect(hd(bad), label: "#{length(bad)} differ, first")
  raise "boat ticks differ in #{length(differences)} scenes"
end

IO.puts("PASS: #{ticks} boat ticks equal vanilla's")
