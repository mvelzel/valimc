# A player's steps, strokes and splashes as others hear them (VMC-042d): vanilla's
# client moves of `PlayerStepOracle` through the kernel's move and tick, each
# with the sounds vanilla's server player made of it.
alias Valimc.Data.PlayerPose
alias Valimc.Player.{Abilities, GameMode, Input, Kinetics, Motion, Steps}

[path] = System.argv()
cases = path |> File.read!() |> :json.decode()
Valimc.Data.BlockFacts.install!()

id = fn name ->
  {_, payload} = Valimc.Protocol.CombatPackets.sound(name, "player", {0.0, 0.0, 0.0}, 1.0, 1.0, 0)
  {id, _} = Valimc.Protocol.Wire.take_varint(IO.iodata_to_binary(payload))
  id - 1
end

bits = fn n ->
  <<bits::32>> = <<n::float-32>>
  bits
end

swim = id.("minecraft:entity.player.swim")
chime = id.("minecraft:block.amethyst_block.chime")
splashes = for v <- [0.0, 1.0], do: id.(Steps.splash(v))
splashed = fn v -> if v, do: [{id.(Steps.splash(v)), bits.(v), :drawn}], else: [] end

single = fn n ->
  <<f::float-32>> = <<n::float-32>>
  f
end

# The sounds of a move, a drawn pitch left out, and the last chime after it.
sounds = fn
  nil, last, _age ->
    {[], last}

  {step, stroke}, last, age ->
    strokes = if stroke, do: [{swim, bits.(stroke), :drawn}], else: []

    steps =
      for {s, volume, pitch} <- Steps.sounds(step, stroke), do: {s, bits.(volume), bits.(pitch)}

    loud = step && Steps.chime(last, elem(step, 0), age)
    chimes = if loud, do: [{chime, bits.(0.1 + loud * 1.2), :drawn}], else: []
    {strokes ++ steps ++ chimes, if(loud, do: {age, loud}, else: last)}
end

expected = fn rows ->
  for [sound, volume, pitch] <- rows do
    if sound in [swim, chime | splashes] do
      <<drawn::float-32>> = <<pitch::32>>
      true = drawn >= 0.5 and drawn <= 1.7
      {sound, volume, :drawn}
    else
      {sound, volume, pitch}
    end
  end
end

# A chime's volume goes through vanilla's float products: within a step or two.
same = fn ours, theirs ->
  length(ours) == length(theirs) and
    Enum.zip(ours, theirs)
    |> Enum.all?(fn {{s, v, p}, {t, w, q}} ->
      s == t and p == q and (v == w or (s == chime and abs(v - w) <= 8))
    end)
end

failures =
  cases
  |> Task.async_stream(
    fn c ->
      top = max(84, trunc(Enum.at(c["at"], 1)) + 4)
      blocks = for x <- -14..14, y <- 54..top, z <- -14..14, into: %{}, do: {{x, y, z}, 0}
      blocks = for [x, y, z, s] <- c["blocks"], into: blocks, do: {{x, y, z}, s}
      view = Valimc.World.View.of(blocks)
      [x, y, z] = c["at"]

      player = %{
        x: x * 1.0,
        y: y * 1.0,
        z: z * 1.0,
        yaw: 0.0,
        pitch: 0.0,
        entity_id: 1,
        pose: :standing,
        input: Input.loaded(%Input{}),
        abilities: %{Abilities.for_mode(:survival) | flying: c["flying"]},
        game_mode: GameMode.new(:survival),
        living: %Valimc.Living{
          attributes:
            Map.new(c["attributes"], fn {name, base} ->
              {"minecraft:" <> name, %{base: base * 1.0, modifiers: []}}
            end)
        },
        motion: %Motion{}
      }

      {_, _, failures, count} =
        Enum.reduce(Enum.with_index(c["ticks"]), {player, {0, 0.0}, [], {0, 0}}, fn
          {t, n}, {p, last, failures, {heard, left}} ->
            shared = if(t["sneak"], do: 2, else: 0) + if(t["sprint"], do: 8, else: 0)
            before = p.input
            input = %{before | shared_flags: shared}
            p = %{p | yaw: t["yaw"] * 1.0, pitch: t["pitch"] * 1.0, input: input}
            age = t["age"]

            {p, moved, ticked, last} =
              case t do
                %{"to" => [x, y, z]} ->
                  target = %{x: x * 1.0, y: y * 1.0, z: z * 1.0}
                  flags = if(t["ground"], do: 1, else: 0)
                  {:ok, query} = Kinetics.player_query(Kinetics.player(p), target, flags)

                  {:ok, r} =
                    Kinetics.player_move(view, query, Kinetics.player(p), target, flags, [])

                  {moved, last} = sounds.(r.packet.heard, last, age - 1)
                  moved = moved ++ splashed.(r.packet.splash)
                  {ticked, last} = sounds.(r.tick.heard, last, age)
                  ticked = splashed.(r.tick.splash) ++ ticked
                  p = Map.merge(p, target)

                  {%{p | pose: PlayerPose.from_id(r.pose), motion: struct!(Motion, r.ticked)},
                   moved, ticked, last}

                # At rest nothing is sampled but a change of what it holds.
                _ when p.motion.settled and p.input == before ->
                  {p, [], [], last}

                _ ->
                  {:ok, query} = Kinetics.player_query(Kinetics.player(p), nil)
                  {:ok, r} = Kinetics.player_rest(view, query, Kinetics.player(p), [])
                  {ticked, last} = sounds.(r.tick.heard, last, age)
                  ticked = splashed.(r.tick.splash) ++ ticked

                  {%{p | pose: PlayerPose.from_id(r.pose), motion: struct!(Motion, r.ticked)}, [],
                   ticked, last}
              end

            theirs = {expected.(Map.get(t, "moved", [])), expected.(t["ticked"])}
            [vx, vy, vz] = t["velocity"]
            speed = {vx * 1.0, vy * 1.0, vz * 1.0}
            support = with [x, y, z] <- t["support"], do: {trunc(x), trunc(y), trunc(z)}
            stride = {single.(t["walked"]), single.(t["next"]), t["stands"], support}

            good =
              same.(moved, elem(theirs, 0)) and same.(ticked, elem(theirs, 1)) and
                p.motion.stride == stride and p.motion.wet == t["wet"]

            # The server's own speed, and when a swim begins, are other rules'.
            # Each tick starts from vanilla's, and one that ends otherwise is
            # left out.
            left_out =
              {p.motion.velocity, p.motion.swimming, Atom.to_string(p.pose)} !=
                {speed, t["swimming"], t["pose"]}

            failures =
              if good or left_out,
                do: failures,
                else: [
                  {n, {moved, ticked, p.motion.stride}, {theirs, stride}, t["to"]} | failures
                ]

            motion = %{
              p.motion
              | velocity: speed,
                swimming: t["swimming"],
                on_ground: t["stands"],
                wet: t["wet"],
                stride: if(left_out, do: stride, else: p.motion.stride)
            }

            pose = String.to_existing_atom(t["pose"])
            count = {heard + length(moved ++ ticked), left + if(left_out, do: 1, else: 0)}
            {%{p | motion: Motion.finish_tick(motion), pose: pose}, last, failures, count}
        end)

      {c["name"], Enum.reverse(failures), count, length(c["ticks"])}
    end,
    timeout: 120_000,
    max_concurrency: 4
  )
  |> Enum.map(fn {:ok, r} -> r end)

for {name, [first | _] = all, _, ticks} <- failures do
  IO.puts(
    "#{name}: #{length(all)} of #{ticks} ticks differ, first #{inspect(first, limit: :infinity)}"
  )
end

for {"able" <> _ = name, _, {_, left}, ticks} <- failures, left * 50 > ticks do
  raise(
    "#{name}: the speed of a player with other attributes differs in #{left} of #{ticks} ticks"
  )
end

if Enum.any?(failures, &(elem(&1, 1) != [])), do: raise("Player steps differ from vanilla's")

sum = fn value -> failures |> Enum.map(value) |> Enum.sum() end
ticks = sum.(&elem(&1, 3))
left = sum.(&elem(elem(&1, 2), 1))
if left * 400 > ticks, do: raise("The player's speed differs in #{left} of #{ticks} ticks")

IO.puts(
  "PASS: #{sum.(&elem(elem(&1, 2), 0))} step, stroke and splash sounds over #{ticks} ticks of " <>
    "#{length(failures)} scenes match vanilla's (#{left} ticks left out: speed or swim differs)"
)
