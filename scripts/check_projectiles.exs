# Vanilla projectile flights (ProjectileOracle) against the kernel's
# projectile tick (VMC-037o): arrows, snowballs, ice balls, splash potions, small, large
# and dragon fireballs and eyes of ender over block scenes with zombies to
# hit. Each tick's position, velocity, rotation and water, ground and owner
# flags are compared bit for bit, and each hit (block, face, cell, point,
# inside and border flags, or the entity and point) as vanilla's `onHit`
# received it, and whether an arrow's hit rang a bell (VMC-044e5). An arrow
# that hits an entity is compared as it stopped there. Firework rockets
# (VMC-044e6) fly until they explode, then the zombies their explosion hurt
# and the damage (`FireworkRocket.hurts/4`) are compared too.
alias Valimc.Blocks.Bell
alias Valimc.Entity.{FireworkRocket, Projectile}
alias Valimc.Native

[path] = System.argv()
Valimc.Data.BlockFacts.install!()
fixtures = :json.decode(File.read!(path))
cases = fixtures["cases"]
unless length(cases) >= 150, do: raise("Incomplete projectile flights")

double = fn hex ->
  <<v::float-64>> = Base.decode16!(hex, case: :lower)
  v
end

vector = fn [x, y, z] -> {double.(x), double.(y), double.(z)} end

float = fn bits ->
  <<v::float-32>> = <<bits::32>>
  v * 1.0
end

air = Valimc.Data.Blocks.default_state("air")
stone = Valimc.Data.Blocks.default_state("stone")

# The scene's cells around a tick's path, as a supplied view.
window = fn scene, {x, y, z}, {vx, vy, vz} ->
  lo = fn a, d -> floor(min(a, a + d)) - 4 end
  hi = fn a, d -> floor(max(a, a + d)) + 4 end

  packed =
    for cx <- lo.(x, vx)..hi.(x, vx),
        cy <- lo.(y, vy)..hi.(y, vy),
        cz <- lo.(z, vz)..hi.(z, vz),
        into: <<>> do
      <<cx::signed-32, cy::signed-32, cz::signed-32, Map.get(scene, {cx, cy, cz}, air)::16>>
    end

  {:states, packed}
end

state_of = fn s ->
  {vector.(s["position"]), vector.(s["velocity"]), {float.(s["yaw"]), float.(s["pitch"])},
   {s["in_water"], Map.get(s, "in_ground", false), Map.get(s, "left_owner", true)}}
end

hit_of = fn
  %{"kind" => "block"} = h ->
    [x, y, z] = h["cell"]
    {:block, vector.(h["location"]), h["face"], {x, y, z}, h["inside"], h["border"]}

  %{"kind" => "entity"} = h ->
    {:entity, h["id"], vector.(h["location"])}
end

# The entity type of a case, which says how it burns.
type_of = fn c ->
  Enum.find_value(
    [
      {"arrow", "arrow"},
      {"snowball", "snowball"},
      {"ice_ball", "ice_ball"},
      {"potion", "splash_potion"},
      {"pearl", "ender_pearl"},
      {"spit", "llama_spit"},
      {"small_fireball", "small_fireball"},
      {"fireball", "fireball"},
      {"dragon_fireball", "dragon_fireball"},
      {"blue_skull", "wither_skull"},
      {"skull", "wither_skull"},
      {"wind_charge", "wind_charge"},
      {"breeze_wind_charge", "breeze_wind_charge"},
      {"eye", "eye_of_ender"},
      {"rocket", "firework_rocket"}
    ],
    fn {prefix, type} -> String.starts_with?(c["name"], prefix) and type end
  )
end

{flights, ticks, hits} =
  for c <- cases, reduce: {0, 0, 0} do
    {flights, ticks, hits} ->
      scene = Map.new(c["blocks"], fn [x, y, z, s] -> {{x, y, z}, s} end)
      parameter = double.(c["parameter"])

      kind =
        case c["kind"] do
          "arrow" -> {:arrow, parameter}
          "throwable" -> {:throwable, parameter}
          "pearl" -> {:throwable, {parameter, true}}
          "spit" -> {:spit, parameter}
          "hurting" -> {:hurting, parameter}
          "wind" -> {:wind, parameter}
          "blue_skull" -> {:hurting, {parameter, 0.73}}
          "eye" -> {:eye, c["target"] && vector.(c["target"])}
          "rocket" -> {:rocket, c["angle"]}
        end

      size = {float.(c["width"]), float.(c["height"])}
      random = c["random"] |> Enum.map(float) |> List.to_tuple()

      targets =
        for t <- c["targets"] do
          {t["id"], vector.(t["position"]), t["box"] |> Enum.map(double) |> List.to_tuple()}
        end

      border = c["border"] && c["border"] |> Enum.map(double) |> List.to_tuple()
      {p, v, rotation, flags} = state_of.(c["start"])
      start = {p, v, rotation, 0, flags, -1}
      type = "minecraft:" <> type_of.(c)

      {_, count, hit_count, _fire} =
        Enum.reduce_while(Enum.with_index(c["ticks"]), {start, 0, 0, c["start"]["fire"]}, fn {row,
                                                                                              tick},
                                                                                             {state,
                                                                                              count,
                                                                                              hit_count,
                                                                                              fire} ->
          {position, velocity, _, _, _, _} = state
          where = "#{c["name"]} (#{flights}) tick #{tick} from #{inspect(state)}"

          {:ok, [result]} =
            Native.physics_projectiles(
              window.(scene, position, velocity),
              [{state, kind, size, random, {List.wrap(c["owner"]), []}}],
              targets,
              border,
              false
            )

          {:ok, next, hit, {_, _, steps, bubbles}, loosened} =
            case result do
              {:ok, _, _, _, _} = ok -> ok
              other -> raise("#{where}: #{inspect(other)}")
            end

          # A border deflects an arrow (vanilla's `deflect`, no `onHit`).
          {borders, expected} = Enum.split_with(row["hits"], &(&1["kind"] == "border"))

          if borders != [] and not match?({:block, _, _, _, _, true}, hit),
            do: raise("#{where}: hit #{inspect(hit)}, vanilla a border deflection")

          hit = if borders != [], do: nil, else: hit

          # An arrow that hits an entity stops there, before drag and gravity.
          {want, got_hit} =
            case {hit, expected} do
              {{:entities, [{id, at} | _]}, [%{"kind" => "entity", "at" => at_state}]} ->
                {state_of.(at_state), {:entity, id, at}}

              {hit, _} ->
                {state_of.(row), hit}
            end

          {np, nv, nr, _, nflags, _} = next

          for {field, got, vanilla} <- [
                {:position, np, elem(want, 0)},
                {:velocity, nv, elem(want, 1)},
                {:rotation, nr, elem(want, 2)},
                {:flags, nflags, elem(want, 3)}
              ],
              got != vanilla,
              do: raise("#{where}: #{field} #{inspect(got)}, vanilla #{inspect(vanilla)}")

          case expected do
            [] when got_hit == nil ->
              :ok

            [h] ->
              # Inside a cauldron vanilla names the face of its interaction shape
              # instead (`BlockGetter.clipWithInteractionOverride`), which nothing
              # that flies in play depends on.
              face = fn
                {:block, at, _face, cell, inside, border} = hit ->
                  if String.contains?(c["name"], "cauldrons") and scene[cell] != stone,
                    do: {:block, at, nil, cell, inside, border},
                    else: hit

                hit ->
                  hit
              end

              unless face.(got_hit) == face.(hit_of.(h)),
                do: raise("#{where}: hit #{inspect(got_hit)}, vanilla #{inspect(hit_of.(h))}")

              # A bell struck rings as vanilla's did (VMC-044e5).
              with %{"rang" => rang, "cell" => [x, y, z], "face" => face} <- h,
                   {:block, at, ^face, cell, _, _} <- got_hit,
                   rings = Bell.rings?(scene[{x, y, z}], face, at, cell),
                   true <- rings != rang do
                raise("#{where}: the bell rings #{rings}, vanilla #{rang}")
              end

            _ ->
              raise("#{where}: hit #{inspect(got_hit)}, vanilla #{inspect(expected)}")
          end

          # A rocket's explosion: the zombies it hurt, and how much.
          if c["kind"] == "rocket" and row["removed"] do
            living =
              for t <- c["targets"],
                  do: %{
                    id: t["id"],
                    position: vector.(t["position"]),
                    box: t["box"] |> Enum.map(double) |> List.to_tuple()
                  }

            got =
              for {t, damage} <-
                    FireworkRocket.hurts(np, c["explosions"], living, &Map.get(scene, &1)),
                  do: [t.id, damage]

            want = for [id, bits] <- row["hurts"], do: [id, float.(bits)]

            unless got == want,
              do: raise("#{where}: the explosion hurt #{inspect(got)}, vanilla #{inspect(want)}")
          end

          hit_count = hit_count + length(expected) + length(borders)

          # A llama's spit flies on through what it hits (VMC-046c1).
          spit = c["kind"] == "spit"
          gone = loosened or match?({:block, _, _, _, _, _}, got_hit)

          if spit and gone != row["removed"],
            do: raise("#{where}: gone #{gone}, vanilla #{row["removed"]}")

          # What its way does to its fire, and what that does to its way
          # (VMC-097h). An arrow stopped by an entity goes no further here.
          {_, _, _, _, {in_water, in_ground, _}, _} = state
          data = %{fire: fire, in_water: in_water, in_ground: in_ground, attached: nil}
          body = %Valimc.Entity.Body{type: type, data: data}
          {fire, doused} = Projectile.burn(body, steps, fn -> false end)

          unless match?({:entities, _}, hit) do
            unless fire == row["fire"],
              do: raise("#{where}: burns #{fire}, vanilla #{row["fire"]} #{inspect(steps)}")

            unless Enum.sort(doused) == row["doused"] |> Enum.map(&List.to_tuple/1) |> Enum.sort(),
              do: raise("#{where}: went out in #{inspect(doused)}, #{inspect(row["doused"])}")

            unless length(bubbles) * 2 == row["splashes"],
              do: raise("#{where}: #{length(bubbles)} bubbles, vanilla #{row["splashes"]}")
          end

          if row["removed"] or (match?({:entity, _, _}, got_hit) and not spit),
            do: {:halt, {next, count + 1, hit_count, fire}},
            else: {:cont, {next, count + 1, hit_count, fire}}
        end)

      {flights + 1, ticks + count, hits + hit_count}
  end

# Rockets attached to a glider (VMC-046e): the push on its velocity, the
# rocket held at it, what it hits on the way and what its end hurts.
pulls = fixtures["pulls"]
unless length(pulls) >= 12, do: raise("Incomplete glider rockets")

pushes =
  for {p, n} <- Enum.with_index(pulls), reduce: 0 do
    pushes ->
      scene = Map.new(p["blocks"], fn [x, y, z, s] -> {{x, y, z}, s} end)
      {yaw, pitch} = {float.(p["yaw"]), float.(p["pitch"])}
      {_, _, rotation, flags} = state_of.(p["start"])

      Enum.reduce(Enum.with_index(p["ticks"]), {rotation, 0, flags}, fn {row, tick},
                                                                        {rotation, age, flags} ->
        where = "Glider rocket #{n} tick #{tick}"
        {at, before, _, _} = state_of.(row["before"])
        {_, after_push, _, _} = state_of.(row["after"])

        {:ok, pushed} = Native.physics_player_parity(:rocket_boost, {before, pitch, yaw})

        if pushed != after_push,
          do: raise("#{where}: pushed to #{inspect(pushed)}, vanilla #{inspect(after_push)}")

        box = row["box"] |> Enum.map(double) |> List.to_tuple()

        {:ok, [{:ok, next, hit, _, _}]} =
          Native.physics_projectiles(
            window.(scene, at, pushed),
            [
              {{at, pushed, rotation, age, flags, -1}, {:rocket, :attached},
               {float.(p["width"]), float.(p["height"])}, {0.0, 0.0, 0.0}, {[p["id"]], []}}
            ],
            [{p["id"], at, box}],
            nil,
            false
          )

        {position, velocity, rotation, age, flags, _} = next
        want = state_of.(row["rocket"])

        if {position, velocity, rotation, flags} != want,
          do: raise("#{where}: #{inspect(next)}, vanilla #{inspect(want)}")

        want = Enum.map(row["hits"], hit_of)

        if List.wrap(hit) != want,
          do: raise("#{where}: hit #{inspect(hit)}, vanilla #{inspect(want)}")

        gone = tick + 1 > p["lifetime"] or (hit != nil and p["bursts"] > 0)
        if gone != row["removed"], do: raise("#{where}: went off #{gone}, vanilla #{not gone}")

        hurt = if gone and p["bursts"] > 0, do: [[p["id"], FireworkRocket.damage(p["bursts"])]]

        if (hurt || []) != for([id, bits] <- row["hurts"], do: [id, float.(bits)]),
          do: raise("#{where}: hurt #{inspect(hurt)}, vanilla #{inspect(row["hurts"])}")

        {rotation, age, flags}
      end)

      pushes + length(p["ticks"])
  end

balls = fixtures["balls"]
unless length(balls) >= 20, do: raise("Incomplete ice ball hits")

for ball <- balls do
  body = %{type: "minecraft:ice_ball", velocity: vector.(ball["velocity"])}
  damage = Valimc.World.Projectiles.ball_damage(body, %{type: "minecraft:zombie"})

  if damage != ball["damage"],
    do: raise("an ice ball of #{inspect(body.velocity)} hurts #{damage}, not #{ball["damage"]}")
end

IO.puts(
  "PASS: #{length(balls)} ice balls' damages, #{length(pulls)} rockets pushed a glider #{pushes} times and #{flights} projectile flights, #{ticks} ticks and #{hits} hits equal vanilla's (arrows, thrown items, fireballs, eyes of ender, firework rockets)."
)
