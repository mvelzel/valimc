# Vanilla fishing hooks (FishingOracle) against ours (VMC-034q): the cast from
# the same random, then each tick bit for bit: motion, rotation, what the hook
# does and waits for, the state of its random, what it hits, the sounds and
# particles the server sends and whether it is gone. Then the reel: the rod's
# wear, the pull, the catch's flight and its orb.
alias Valimc.Data.JavaRandom
alias Valimc.Entity.FishingHook
alias Valimc.Physics.{BorderSnapshot, Kernel}
alias Valimc.Protocol.Particles

[path] = System.argv()
Valimc.Data.BlockFacts.install!()
cases = :json.decode(File.read!(path))["cases"]
unless length(cases) >= 250, do: raise("Incomplete casts")

double = fn hex ->
  <<v::float-64>> = Base.decode16!(hex, case: :lower)
  v
end

vector = fn [x, y, z] -> {double.(x), double.(y), double.(z)} end

float = fn bits ->
  <<v::float-32>> = <<bits::signed-32>>
  v
end

null = fn v -> if v == :null, do: nil, else: v end
states = %{"FLYING" => :flying, "HOOKED_IN_ENTITY" => :hooked, "BOBBING" => :bobbing}

state = fn s ->
  %{
    position: vector.(s["position"]),
    velocity: vector.(s["velocity"]),
    yaw: float.(s["yaw"]),
    pitch: float.(s["pitch"]),
    in_water: s["in_water"],
    on_ground: s["on_ground"],
    left_owner: s["left_owner"],
    stuck: vector.(s["stuck"]),
    fall: double.(s["fall"]),
    state: states[s["state"]],
    life: s["life"],
    nibble: s["nibble"],
    until_lured: s["timeUntilLured"],
    until_hooked: s["timeUntilHooked"],
    out_of_water: s["outOfWaterTime"],
    fish_angle: float.(s["fishAngle"]),
    open_water: s["openWater"],
    biting: s["biting"],
    hooked: null.(s["hooked"]),
    random: s["random"]
  }
end

cue = fn
  ["sound", name, source, volume, pitch] ->
    {:sound, "minecraft:" <> String.replace_prefix(name, "minecraft:", ""), source,
     float.(volume), float.(pitch)}

  ["particles", name, at, count, spread, speed] ->
    {:particles, name, vector.(at), count, vector.(spread), double.(speed)}
end

hit = fn
  nil ->
    nil

  %{"kind" => "block"} = h ->
    [x, y, z] = h["cell"]
    {:block, vector.(h["location"]), h["face"], {x, y, z}, h["inside"], h["border"]}

  %{"kind" => "entity"} = h ->
    {:entity, h["id"], vector.(h["location"])}

  %{"kind" => kind} ->
    kind
end

differ = fn where, got, want ->
  for {key, value} <- want, got[key] != value do
    raise "#{where}: #{key} #{inspect(got[key])}, vanilla #{inspect(value)}"
  end
end

# Air wherever a hook of these casts comes; a case's blocks go over it.
air = Valimc.Data.Blocks.default_state("air")

around =
  for x <- -20..32, y <- 24..100, z <- -20..20, into: <<>> do
    <<x::signed-32, y::signed-32, z::signed-32, air::16>>
  end

level = fn ->
  {value, random} = JavaRandom.next_double(Process.get(:level))
  Process.put(:level, random)
  value
end

{ticks, bites, reels} =
  for {c, n} <- Enum.with_index(cases), reduce: {0, 0, 0} do
    {ticks, bites, reels} ->
      name = "#{c["name"]} (cast #{n})"

      packed =
        for {{x, y, z}, s} <- Map.new(c["blocks"], fn [x, y, z, s] -> {{x, y, z}, s} end),
            into: around,
            do: <<x::signed-32, y::signed-32, z::signed-32, s::16>>

      scene = Valimc.Native.physics_scene(packed)
      owner = %{uuid: <<5::64, 6::64>>, id: c["angler"], player: true}
      cast = c["cast"]

      {body, at} =
        FishingHook.cast(
          owner,
          vector.(cast["feet"]),
          double.(cast["eye"]),
          {float.(cast["yaw"]), float.(cast["pitch"])},
          0,
          c["lure"],
          cast["random"]
        )

      differ.("#{name}: the cast", FishingHook.input(body, at), state.(c["start"]))
      uuid = <<17::64, c["uuid"]::signed-64>>

      border =
        with [x0, z0, x1, z1] <- c["border"] && Enum.map(c["border"], double) do
          {:ok, border} = BorderSnapshot.new((x0 + x1) / 2, (z0 + z1) / 2, x1 - x0)
          border
        end

      # A row names what stands around only when that changed.
      {rows, _} =
        Enum.map_reduce(c["ticks"], nil, fn row, near ->
          near = row["targets"] || near
          {Map.put(row, "targets", near), near}
        end)

      {body, at, last} =
        for {row, tick} <- Enum.with_index(rows), reduce: {body, at, nil} do
          {body, at, _} ->
            where = "#{name} tick #{tick}"
            held = Enum.find(row["targets"], &(&1["id"] == body.data.hooked))

            reads = %{
              owner: {vector.(row["owner"]), row["fishes"]},
              kin: [c["angler"]],
              held: held && {vector.(held["position"]), float.(held["height"])},
              rains: row["rains"],
              sky: row["sky"],
              shared: FishingHook.shared(uuid, row["time"])
            }

            targets =
              for t <- row["targets"],
                  do:
                    {t["id"], vector.(t["position"]),
                     t["box"] |> Enum.map(double) |> List.to_tuple()}

            deflecting = for t <- row["targets"], t["deflects"], do: t["id"]

            {:ok, [result]} =
              Kernel.hooks(
                {:scene, scene},
                [{FishingHook.input(body, at), reads}],
                targets,
                deflecting,
                border,
                false
              )

            {hook, {gone, met, turned, cues, fell, _lava, tops}} =
              case result do
                {:ok, hook, outcome} -> {hook, outcome}
                other -> raise "#{where}: #{inspect(other)}"
              end

            differ.(where, hook, state.(row["after"]))

            met =
              case met do
                _ when not turned -> met
                {:block, _, _, _, _, true} -> "border"
                {:entity, _, _} -> "deflected"
              end

            want = hit.(null.(row["met"]))
            if met != want, do: raise("#{where}: hit #{inspect(met)}, vanilla #{inspect(want)}")
            if gone != row["gone"], do: raise("#{where}: gone #{gone}, vanilla #{row["gone"]}")
            got = Enum.map(cues, &FishingHook.cue/1) ++ FishingHook.landing(fell)
            # The probe level's random starts anew for each column.
            risen =
              for top <- tops,
                  Process.put(:level, JavaRandom.new(3)) || true,
                  {name, at, spread, speed} <- Particles.bubbles(top, level),
                  do: {:particles, name, at, 1, spread, speed}

            got = got ++ risen
            want = Enum.map(row["cues"], cue)
            if got != want, do: raise("#{where}: #{inspect(got)}, vanilla #{inspect(want)}")
            {FishingHook.advance(body, hook), hook.position, reads}
        end

      bit = Enum.count(c["ticks"], &(&1["after"]["nibble"] > 0 and &1["cues"] != []))

      with %{} = reel <- c["reel"] do
        {owner, _} = last.owner
        held = if body.data.hooked, do: if(reel["item"], do: :item, else: :entity)
        wear = FishingHook.wear(body, held)

        if wear != reel["wear"],
          do: raise("#{name}: the reel wears #{wear}, vanilla #{reel["wear"]}")

        # An angler pulls themself, by the event.
        if reel["pulled"] && !reel["self"] do
          {x, y, z} = FishingHook.pull(owner, at)
          got = {0.125 + x, 0.25 + y, -0.5 + z}
          if got != vector.(reel["pulled"]), do: raise("#{name}: pulled to #{inspect(got)}")
        end

        if reel["orb"] do
          {value, _} = FishingHook.orb(body.data.random)

          if value != reel["orb"],
            do: raise("#{name}: an orb of #{value}, vanilla #{reel["orb"]}")

          got = {at, FishingHook.thrown(owner, at)}
          want = {vector.(reel["item_at"]), vector.(reel["item_velocity"])}
          if got != want, do: raise("#{name}: caught #{inspect(got)}, vanilla #{inspect(want)}")
          {x, y, z} = owner

          if {x, y + 0.5, z + 0.5} != vector.(reel["orb_at"]),
            do: raise("#{name}: the orb's place")
        end
      end

      {ticks + length(c["ticks"]), bites + bit, reels + if(c["reel"], do: 1, else: 0)}
  end

if bites < 10, do: raise("Only #{bites} bites")

IO.puts(
  "PASS: #{length(cases)} casts, #{ticks} ticks, #{bites} bites and #{reels} reels equal vanilla's."
)
