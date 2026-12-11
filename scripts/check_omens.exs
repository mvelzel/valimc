# Vanilla's Bad Omen and Raid Omen (OmenOracle, VMC-044e2) against
# `Valimc.Player.Omens`: each case's steps replayed on players as their
# effect tick runs them (`Valimc.Player.Vitals.tick_effects/1`'s omen
# steps around `Effects.tick/1`), the village and raid reads over the
# case's claimed bells and `Valimc.World.Raids.create_or_extend/6` making
# the raids. After every step the player's effects (every rung), the effect
# events (added, updated, removed), the sounds, its Raid Omen position and
# the raids (centre, omen level, started, active) equal vanilla's.
alias Valimc.Data.EffectFacts
alias Valimc.Living.Effects
alias Valimc.Player.Omens
alias Valimc.World.{Pois, Raids}

[path] = System.argv()
cases = :json.decode(File.read!(path))["cases"]
raid_omen = Omens.raid_omen()

rung = fn [ticks, amplifier, ambient, visible, icon] ->
  {ticks, amplifier, ambient, visible, icon}
end

json_rung = fn {ticks, amplifier, ambient, visible, icon} ->
  [ticks, amplifier, ambient, visible, icon]
end

sound = fn id ->
  case EffectFacts.get(id).sound do
    {name, _} -> [name]
    nil -> []
  end
end

# `apply_effect`: the map, the event and the added sound of a new effect.
add = fn effects, id, incoming ->
  {:ok, next, changed} = Effects.add(effects, id, incoming)
  new = not Map.has_key?(effects, id)

  cond do
    not changed -> {next, [], []}
    new -> {next, [["add", id, json_rung.(hd(next[id]))]], sound.(id)}
    true -> {next, [["update", id, json_rung.(hd(next[id]))]], []}
  end
end

events = fn list ->
  for event <- list do
    case event do
      {:update, id, r, _} -> ["update", id, json_rung.(r)]
      {:remove, id} -> ["remove", id, :null]
    end
  end
end

total =
  for c <- cases, reduce: 0 do
    count ->
      bells = MapSet.new(c["bells"], &List.to_tuple/1)
      state = c["bell_state"]

      world = %{
        read: fn pos -> if MapSet.member?(bells, pos), do: state end,
        find: fn {x0, y0, z0, x1, y1, z1}, states ->
          for {x, y, z} = pos <- bells,
              x in x0..x1 and y in y0..y1 and z in z0..z1 and MapSet.member?(states, state),
              do: {pos, state}
        end,
        pois: Map.new(bells, &{&1, 1})
      }

      players =
        for _ <- 1..c["players"],
            do: %{
              player: %{
                x: 8.5,
                y: 65.0,
                z: 8.5,
                dimension: :overworld,
                game_mode: %{current: :survival},
                raid_omen_position: nil,
                raid_omen: Omens.ledger()
              },
              effects: %{}
            }

      Process.put(:raids, [])

      reads = %{
        difficulty: c["difficulty"],
        village: fn pos ->
          raid = Raids.raid_at(Process.get(:raids), pos)

          {:ok,
           {Pois.sections_to_village(world, Pois.section(pos)) <= 1, raid && raid.omen_level}}
        end
      }

      act = fn st, pos, amplifier ->
        {:ok, record} =
          Raids.create_or_extend(
            world,
            Process.get(:raids),
            pos,
            amplifier,
            c["difficulty"],
            true
          )

        raids = Process.get(:raids)

        raids =
          if Enum.any?(raids, &(&1.id == record.id)),
            do: Enum.map(raids, &if(&1.id == record.id, do: record, else: &1)),
            else: raids ++ [record]

        Process.put(:raids, raids)
        st
      end

      Enum.zip(c["steps"], c["trace"])
      |> Enum.with_index()
      |> Enum.reduce(players, fn {{[op, index | args], want}, i}, players ->
        p = Enum.at(players, index)

        {p, got_events, got_sounds} =
          case {op, args} do
            {"effect", [id, ticks, amplifier, flags]} ->
              incoming = [
                {ticks, amplifier, Bitwise.band(flags, 1) != 0, Bitwise.band(flags, 2) != 0,
                 Bitwise.band(flags, 4) != 0}
              ]

              {effects, e, s} = add.(p.effects, id, incoming)
              {%{p | effects: effects}, e, s}

            {"tick", []} ->
              {p, ticked, held, before, added} = Omens.bad_omen(p, p.effects, reads)
              {:ok, after_tick, ticks} = Effects.tick(ticked)
              after_tick = Map.merge(after_tick, held)
              got = events.(before ++ ticks)

              {after_tick, got, sounds} =
                if added do
                  {next, e, s} = add.(after_tick, raid_omen, [added])
                  {next, got ++ e, s}
                else
                  {after_tick, got, []}
                end

              p = %{p | effects: after_tick}
              {p, remove} = Omens.expired(p, ticked, after_tick, act)

              {p, got} =
                if remove,
                  do:
                    {%{p | effects: Map.delete(p.effects, raid_omen)},
                     got ++ [["remove", raid_omen, :null]]},
                  else: {p, got}

              {p, got, sounds}

            {"move", [[x, y, z]]} ->
              {put_in(p.player, %{p.player | x: x, y: y, z: z}), [], []}

            {"spectator", [on]} ->
              {put_in(p.player.game_mode.current, if(on, do: :spectator, else: :survival)), [],
               []}

            {"start", []} ->
              Process.put(:raids, Enum.map(Process.get(:raids), &%{&1 | started: true}))
              {p, [], []}
          end

        got = %{
          "effects" =>
            for({id, rungs} <- Enum.sort(p.effects), do: [id, Enum.map(rungs, json_rung)]),
          "events" => got_events,
          "sounds" => got_sounds,
          "position" =>
            case p.player.raid_omen_position do
              nil -> :null
              {x, y, z} -> [x, y, z]
            end,
          "raids" =>
            for r <- Process.get(:raids) do
              {x, y, z} = r.center
              [[x, y, z], r.omen_level, r.started, r.active]
            end
        }

        if got != want,
          do:
            raise(
              "#{c["name"]} step #{i} #{inspect([op, index | args])}: #{inspect(got)}, vanilla #{inspect(want)}"
            )

        List.replace_at(players, index, p)
      end)

      count + length(c["steps"])
  end

IO.puts("PASS: #{total} omen steps in #{length(cases)} cases equal vanilla's.")
