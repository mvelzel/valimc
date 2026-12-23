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
  raw["version"] == "26.3" and raw["server_sha1"] == "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"

rules = BlockRules.native()

for {type, facts} <- raw["types"],
    do: ^facts = %{"offset" => Cart.types()[type].offset, "slots" => Cart.slots(type)}

3 = map_size(raw["types"])

vec = fn
  nil -> nil
  list -> List.to_tuple(list)
end

kinds = %{"minecart" => :rideable, "chest_minecart" => :container, "furnace_minecart" => :furnace}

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
    first: c["first"],
    kind: Map.fetch!(kinds, kind["type"]),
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
      fire_ticks: c["fire_ticks"]
    })

  data =
    if c["fuel"],
      do:
        Map.merge(data, Map.new(Enum.zip([:push_x, :push_y, :push_z], c["push"])))
        |> Map.put(:fuel, c["fuel"]),
      else: data

  body = %{
    type: type,
    velocity: nil,
    yaw: nil,
    pitch: 0.0,
    on_ground: nil,
    data: data,
    passengers: []
  }

  case Cart.tick(body, got, outcome, fn -> false end) do
    {:ok, %{data: data}} ->
      %{
        "hurt" => data.hurt,
        "hurt_dir" => data.hurt_dir,
        "damage" => data.damage,
        "fire_ticks" => data.fire_ticks,
        "fuel" => data[:fuel],
        "push" => if(data[:fuel], do: [data.push_x, data.push_y, data.push_z])
      }

    :broken ->
      :broken
  end
end

sum = fn pushes ->
  Enum.reduce(pushes, {0.0, 0.0, 0.0}, fn {a, b, c}, {x, y, z} -> {x + a, y + b, z + c} end)
end

air = for x <- -18..18, y <- 48..96, z <- -18..18, into: %{}, do: {{x, y, z}, 0}

scene = fn scene ->
  cells = Map.new(scene["blocks"], fn [x, y, z, s] -> {{x, y, z}, s} end)
  view = View.of(Map.merge(air, cells))

  near =
    for n <- scene["near"],
        do: %{
          position: vec.(n["position"]),
          box: vec.(n["box"]),
          vehicle: false,
          boards: true,
          rides: nil,
          living: true,
          boat: false
        }

  carts = fn rows ->
    for {{row, kind}, intent} <- Enum.zip(Enum.zip(rows, scene["kinds"]), scene["intents"]),
        do: cart.(row, kind, intent)
  end

  Enum.flat_map(Enum.with_index(scene["steps"]), fn {row, tick} ->
    before = carts.(row["before"])
    {:ok, results} = Kernel.carts(rules, view, before, near, nil)
    outcomes = for {:ok, _, outcome} <- results, do: outcome

    data =
      for {{{{:ok, got, outcome}, was}, want}, {kind, did}} <-
            results
            |> Enum.zip(row["before"])
            |> Enum.zip(row["after"])
            |> Enum.zip(Enum.zip(scene["kinds"], row["did"])),
          not kind["guest"] do
        now = kept.(was, kind, got, outcome)

        cond do
          did["destroyed"] -> {now, :broken}
          now == :broken -> {now, :whole}
          true -> {now, Map.new(now, fn {k, _} -> {k, want[k]} end)}
        end
      end

    # The furnace's fire burns after the kernel's tick.
    burnt =
      for {c, after_row} <- Enum.zip(carts.(row["after"]), row["after"]),
          do: if(after_row["fuel"] == 0, do: %{c | push: :out}, else: c)

    states =
      for {{{got, want}, was}, did} <-
            Enum.zip(Enum.zip(Enum.zip(results, burnt), before), row["did"]) do
        case got do
          # One that broke on the way is gone.
          {:ok, _, _} when :erlang.map_get("destroyed", did) ->
            []

          {:ok, got, _} ->
            got = if want.push == :out, do: %{got | push: :out}, else: got
            for {k, v} <- got, v != want[k], do: {k, v, want[k], was[k]}

          other ->
            [other]
        end
      end

    did =
      for o <- outcomes,
          do: %{
            "splashes" => if(o.splash, do: 1, else: 0),
            "fell" => for({_, distance} <- List.wrap(o.fell), do: distance),
            "activated" => o.activated,
            "hit" => o.hit != nil
          }

    wanted =
      for d <- row["did"], do: d |> Map.delete("destroyed") |> Map.put_new("activated", nil)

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
          {:pushed, pushed, Enum.map(row["pushed"], vec)},
          {:boarded, boarded, row["boarded"]}
        ],
        got != want,
        do: {scene["name"], tick, what, got, want}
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
