# VMC-046b2: the physics kernel's minecart tick against vanilla's
# (`MinecartOracle`), each tick from vanilla's own state before it, and what
# `Valimc.Entity.Cart` makes of it: damage, fire and fuel.
alias Valimc.Entity.Cart
alias Valimc.Data.{EntityTypes, Float32}
alias Valimc.Physics.Kernel
alias Valimc.World.{BlockRules, View}

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()

true =
  raw["version"] == Valimc.Data.Version.minecraft() and
    raw["server_sha1"] == Valimc.Data.Version.server_sha1()

rules = BlockRules.native()

for {type, facts} <- raw["types"] do
  ^facts = %{
    "offset" => Cart.types()[type].offset,
    "slots" => Cart.slots(type),
    "drop" => Cart.drop(type),
    "pick" => Cart.picked(type),
    "rideable" => Cart.seats(type) == 1
  }
end

true = map_size(raw["types"]) == map_size(Cart.types())

vec = fn
  nil -> nil
  list -> List.to_tuple(list)
end

cart = fn c, kind, intent ->
  facts = EntityTypes.fetch("minecraft:" <> kind["type"])

  %{
    position: vec.(c["position"]),
    velocity: vec.(c["velocity"]),
    yaw: c["yaw"],
    flipped: c["flipped"],
    on_ground: c["on_ground"],
    no_gravity: c["no_gravity"],
    size:
      {Float32.round(facts.width), Float32.round(facts.height), Float32.round(facts.eye_height)},
    stuck: vec.(c["stuck"]),
    fall: c["fall"],
    wet: c["wet"],
    lava: c["lava"],
    first: c["first"],
    kind: Cart.types()["minecraft:" <> kind["type"]].kind,
    guest: kind["guest"],
    signal: kind["signal"],
    push: vec.(c["push"]),
    occupied: c["occupied"],
    intent: vec.(intent)
  }
end

# What the kernel's tick does to its body: damage, fire and fuel.
kept = fn c, kind, got, outcome ->
  type = "minecraft:" <> kind["type"]

  data =
    Map.merge(Cart.data(type), %{
      hurt: c["hurt"],
      hurt_dir: c["hurt_dir"],
      damage: c["damage"],
      fire_ticks: c["fire_ticks"],
      quiet: c["quiet"]
    })

  data =
    if c["fuel"],
      do:
        Map.merge(data, Map.new(Enum.zip([:push_x, :push_y, :push_z], c["push"])))
        |> Map.put(:fuel, c["fuel"]),
      else: data

  data =
    Enum.reduce([fuse: "fuse", enabled: "enabled"], data, fn {key, name}, data ->
      if is_map_key(c, name), do: Map.put(data, key, c[name]), else: data
    end)

  body = %{
    type: type,
    velocity: nil,
    yaw: nil,
    pitch: 0.0,
    on_ground: nil,
    data: data,
    passengers: [],
    preserved: nil
  }

  case Cart.tick(body, got, outcome, fn -> false end) do
    {:ok, %{data: data}, heard} ->
      {%{
         "hurt" => data.hurt,
         "hurt_dir" => data.hurt_dir,
         "damage" => data.damage,
         "fire_ticks" => data.fire_ticks,
         "fuel" => data[:fuel],
         "push" => if(data[:fuel], do: [data.push_x, data.push_y, data.push_z]),
         "fuse" => data[:fuse],
         "enabled" => data[:enabled],
         "lit" => data[:lit]
       }, heard}

    # What a blast drowns out is not told.
    {:explodes, speed2, primed} ->
      {{:explodes, [speed2, primed]}, nil}

    {:broken, heard} ->
      {:broken, heard}
  end
end

lit = fn now, want ->
  true = now["fuse"] in -1..38
  Map.new(now, fn {k, v} -> {k, if(k in ["fuse", "lit"], do: v, else: want[k])} end)
end

sum = fn pushes ->
  Enum.reduce(pushes, {0.0, 0.0, 0.0}, fn {a, b, c}, {x, y, z} -> {x + a, y + b, z + c} end)
end

air = for x <- -18..18, y <- 48..96, z <- -18..18, into: %{}, do: {{x, y, z}, 0}

scene = fn scene ->
  cells = Map.new(scene["blocks"], fn [x, y, z, s] -> {{x, y, z}, s} end)

  near =
    for n <- scene["near"],
        do: %{
          position: vec.(n["position"]),
          box: vec.(n["box"]),
          vehicle: false,
          boards: not n["stand"],
          rides: nil,
          living: not n["stand"],
          boat: false,
          stand: n["stand"]
        }

  carts = fn rows ->
    for {{row, kind}, intent} <- Enum.zip(Enum.zip(rows, scene["kinds"]), scene["intents"]),
        do: cart.(row, kind, intent)
  end

  # Powder snow that a burning minecart melted is gone from the next tick on.
  melted = Enum.scan([%{"broken" => []} | scene["steps"]], [], &(&1["broken"] ++ &2))
  whole = Map.merge(air, cells)

  Enum.zip(scene["steps"], melted)
  |> Enum.with_index()
  |> Enum.flat_map(fn {{row, gone}, tick} ->
    view = View.of(Map.merge(whole, Map.new(gone, fn [x, y, z] -> {{x, y, z}, 0} end)))
    before = carts.(row["before"])
    {:ok, results} = Kernel.carts(rules, view, before, near, nil)
    outcomes = for {:ok, _, outcome} <- results, do: outcome

    ticked =
      for {{{{:ok, got, outcome}, was}, want}, {kind, did}} <-
            results
            |> Enum.zip(row["before"])
            |> Enum.zip(row["after"])
            |> Enum.zip(Enum.zip(scene["kinds"], row["did"])),
          not kind["guest"] do
        {now, heard} = kept.(was, kind, got, outcome)

        data =
          cond do
            did["destroyed"] -> {now, :broken}
            did["exploded"] -> {now, {:explodes, did["exploded"]}}
            not is_map(now) -> {now, :whole}
            # A hit lights it with a fuse of its own chance.
            did["random"] -> {now, lit.(now, want)}
            true -> {now, Map.new(now, fn {k, _} -> {k, Map.merge(did, want)[k]} end)}
          end

        {data, heard}
      end

    data = Enum.map(ticked, &elem(&1, 0))
    met = Enum.map(ticked, &elem(&1, 1))
    broken = row["broken"] |> Enum.map(&List.to_tuple/1) |> Enum.uniq() |> Enum.sort()

    # What a blast drowns out is not compared.
    {doused, heard} =
      if nil in met,
        do: {broken, []},
        else: met |> Enum.concat() |> Enum.split_with(&is_tuple/1)

    heard =
      if nil in met,
        do: Enum.sort(row["heard"]),
        else:
          heard
          |> Enum.map(&if(&1 == :scorch, do: "sizzle", else: "#{&1}"))
          |> Enum.sort()

    # The furnace's fire burns after the kernel's tick.
    burnt =
      for {c, after_row} <- Enum.zip(carts.(row["after"]), row["after"]),
          do: if(after_row["fuel"] == 0, do: %{c | push: :out}, else: c)

    states =
      for {{{got, want}, was}, did} <-
            Enum.zip(Enum.zip(Enum.zip(results, burnt), before), row["did"]) do
        case got do
          # One that broke on the way is gone.
          {:ok, _, _}
          when :erlang.map_get("destroyed", did) or is_list(:erlang.map_get("exploded", did)) ->
            []

          {:ok, got, _} ->
            got = if want.push == :out, do: %{got | push: :out}, else: got
            # Powder snow melted halfway through its tick breaks no fall after.
            for {k, v} <- got,
                v != want[k],
                k != :fall or row["broken"] == [],
                do: {k, v, want[k], was[k]}

          other ->
            [other]
        end
      end

    did =
      for o <- outcomes,
          do: %{
            "splashes" => if(o.splash, do: 1, else: 0),
            "fell" => for({_, distance} <- o.fell, do: distance),
            "activated" => o.activated,
            "hit" => o.hit
          }

    wanted =
      for d <- row["did"],
          do:
            d
            |> Map.drop(["destroyed", "exploded", "lit", "random"])
            |> Map.put_new("activated", nil)

    # A honey slide's event has a chance of one in five.
    slid = 53 not in row["events"] or Enum.any?(outcomes, & &1.slid)

    indexes = Enum.to_list(0..(length(near) - 1)//1)

    pushed =
      for i <- indexes, do: sum.(for %{pushed: pushes} <- outcomes, {^i, p} <- pushes, do: p)

    boarded = for i <- indexes, do: Enum.any?(outcomes, &(i in &1.boarded))

    for {what, got, want} <- [
          {:state, states, Enum.map(states, fn _ -> [] end)},
          {:did, did, wanted},
          {:data, Enum.map(data, &elem(&1, 0)), Enum.map(data, &elem(&1, 1))},
          {:slid, slid, true},
          {:heard, heard, Enum.sort(row["heard"])},
          {:broken, doused |> Enum.uniq() |> Enum.sort(), broken},
          {:pushed, pushed, Enum.map(row["pushed"], vec)},
          {:boarded, boarded, row["boarded"]}
        ],
        got != want do
      # Of two lists of one length, only what differs.
      if is_list(got) and is_list(want) and length(got) == length(want),
        do: {scene["name"], tick, what, for({g, w} <- Enum.zip(got, want), g != w, do: {g, w})},
        else: {scene["name"], tick, what, got, want}
    end
  end)
end

bad =
  raw["scenes"]
  |> Task.async_stream(scene, timeout: :infinity)
  |> Enum.flat_map(fn {:ok, bad} -> Enum.take(bad, 1) end)

ticks = for s <- raw["scenes"], row <- s["steps"], do: length(row["before"])

if bad != [] do
  for b <- Enum.take(bad, 8), do: IO.inspect(b, limit: 60)
  raise "minecart ticks differ in #{length(bad)} of #{length(raw["scenes"])} scenes"
end

IO.puts("PASS: #{Enum.sum(ticks)} minecart ticks equal vanilla's")
