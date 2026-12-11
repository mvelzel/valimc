# Vanilla raids (RaidOracle, VMC-044e1) against `valimc_core::mobs::raids`
# (`Valimc.Native.raid_scene_run`): per case the raid made at the same
# centre with the same random, run over the case's scene, claimed POIs and
# players, with the same raiders killed at the same steps by the first
# player, the difficulty and the `raids` rule changed and the POIs
# released where vanilla's were. Per step the raid's fields (saved, the
# celebration's count, the cached spawn position) and its bar's state, the
# raiders alive, every boss-bar operation and horn each player got, the
# spawns (type, position, wave, captain, the raider a rider rides) and Hero
# of the Village must equal
# vanilla's. Each spawned raider then finishes its spawn as a section
# adopts it (`finalizeSpawn` with reason `EVENT`, then `applyRaidBuffs`,
# `mob_oracle_ai_spawn` with the raid), from the seeds vanilla's got: its
# equipment and enchantments, health and both randoms after must equal
# vanilla's.
#
# `export OUT`: ValiMC's raids in the `raids` saved data an export writes
# (`Valimc.Storage.Anvil.Raids`), for RaidOracle's codec step.
alias Valimc.Data.JavaRandom
alias Valimc.Entity.Body
alias Valimc.Native
alias Valimc.Protocol.Data

Valimc.World.Spawning.install!()
Valimc.Entity.MobFacts.install!()

defmodule RaidCheck do
  @levels {:peaceful, :easy, :normal, :hard}

  def float(bits) do
    <<v::float-32>> = <<bits::signed-32>>
    v
  end

  def bits(v) do
    <<b::signed-32>> = <<v::float-32>>
    b
  end

  def double(hex) do
    <<v::float-64>> = Base.decode16!(hex, case: :lower)
    v
  end

  def level(d), do: elem(@levels, d)

  def id(seed), do: <<seed::64, 0::64>>

  # Players by their index in the scene (uuids `7000…0001` up).
  @first 0x70000000000000000000000000000001
  def player(<<n::128>>), do: n - @first

  def player_of_uuid(s), do: String.to_integer(String.replace(s, "-", ""), 16) - @first

  def name(:raid), do: "raid"
  def name(:victory), do: "victory"
  def name(:defeat), do: "defeat"
  def name({:remaining, n}), do: ["remaining", n]

  # The raid as vanilla's trace keeps it.
  def fields(nil, _alive), do: nil

  def fields(r, alive) do
    {x, y, z} = r.center

    %{
      "started" => r.started,
      "active" => r.active,
      "ticks_active" => r.ticks_active,
      "omen_level" => r.omen_level,
      "groups_spawned" => r.groups_spawned,
      "cooldown" => r.cooldown,
      "post_raid" => r.post_raid,
      "total_health" => bits(r.total_health),
      "groups" => r.groups,
      "status" => Atom.to_string(r.status),
      "center" => [x, y, z],
      "heroes" => Enum.sort(Enum.map(r.heroes, &player/1)),
      "celebration" => r.celebration,
      "spawn_pos" => if(r.spawn_pos, do: Tuple.to_list(r.spawn_pos)),
      "bar" => %{
        "visible" => r.bar.visible,
        "progress" => bits(r.bar.progress),
        "name" => name(r.bar.name),
        "players" => Enum.sort(Enum.map(r.bar.players, &player/1))
      },
      "alive" => alive
    }
  end

  def vanilla_fields(nil), do: nil

  def vanilla_fields(f) do
    f
    |> Map.update!("heroes", fn hs -> Enum.sort(Enum.map(hs, &player_of_uuid/1)) end)
    |> Map.update!("bar", &Map.update!(&1, "players", fn ps -> Enum.sort(ps) end))
  end

  # Red, ten notches: what `Valimc.World.Raids` sends with every add.
  def op({:add, name, progress}), do: ["add", name(name), bits(progress), 2, 2]
  def op(:remove), do: ["remove"]
  def op({:name, name}), do: ["name", name(name)]
  def op({:progress, p}), do: ["progress", bits(p)]

  def by_player(list), do: Enum.group_by(list, &hd/1, &tl/1)

  # A bell's scene (VMC-044e5): its mobs standing still in a native section,
  # the bell rung and ticked as vanilla's (`mob_section_bell_ring`, then
  # `mob_section_bell_tick`). Per tick its counters, the raiders it cached,
  # its resonance sound (the region's `block.bell.resonate` at its centre)
  # and each mob's Glowing must equal vanilla's. The number of ticks.
  def bell(c) do
    native = Native.mob_section_oracle_new()
    [bx, by, bz] = c["bell"]
    glowing = Valimc.Data.EffectTypes.id("glowing")

    ids =
      for {[type, x, y, z], i} <- Enum.with_index(c["mobs"], 1) do
        {:ok, body} = Body.new(type)
        record = Valimc.Entity.Store.body_record(body, <<i::128>>, {x, y, z})
        {:ok, [{^i, _, _}]} = Native.mob_section_insert(native, [{i, record}], false)
        i
      end

    Enum.reduce(Enum.with_index(c["steps"], 1), nil, fn {want, t}, bell ->
      time = 1000 + t

      bell =
        if t in c["rings"],
          do: Native.mob_section_bell_ring(native, bell, {bx, by, bz}, time),
          else: bell

      {bell, began} = Native.mob_section_bell_tick(native, bell, {bx, by, bz})
      {_, ticks, shaking, resonating, resonation_ticks, nearby} = bell

      sounds =
        if began,
          do: [
            [
              "minecraft:block.bell.resonate",
              "block",
              bx + 0.5,
              by + 0.5,
              bz + 0.5,
              bits(1.0),
              bits(1.0)
            ]
          ],
          else: []

      glows =
        for record <- Native.mob_section_records(native, ids) do
          {:ok, made} = Body.restore(record)

          case made.mob.living.effects[glowing] do
            [{duration, amplifier, ambient, particles, icon}] ->
              [duration, amplifier, ambient, particles, icon]

            nil ->
              nil
          end
        end

      got = %{
        "ticks" => ticks,
        "shaking" => shaking,
        "resonating" => resonating,
        "resonation_ticks" => resonation_ticks,
        "nearby" => nearby && Enum.sort(for <<n::128>> <- nearby, do: n - 1),
        "sounds" => sounds,
        "glowing" => glows
      }

      # Vanilla caches every living entity; ValiMC's bell only the raiders
      # and villagers it can change.
      matters = fn i -> hd(Enum.at(c["mobs"], i)) != "minecraft:zombie" end
      want = Map.update!(want, "nearby", &(&1 && Enum.filter(&1, matters)))

      if got != want,
        do: raise("#{c["name"]} tick #{t}: bell vanilla #{inspect(want)}, ours #{inspect(got)}")

      bell
    end)

    length(c["steps"])
  end
end

case System.argv() do
  ["export", out] ->
    # Two raids as ValiMC keeps them, exported as vanilla's `raids` data.
    center = {0, 65, 0}
    a = Native.raid_new(RaidCheck.id(4401), center, 2)
    a = %{a | omen_level: 3, started: true, groups_spawned: 2, ticks_active: 901, cooldown: 0}
    a = %{a | total_health: 98.5, heroes: [<<7::128>>], post_raid: 3}
    b = Native.raid_new(RaidCheck.id(4402), {300, 70, -40}, 3)
    b = %{b | status: :victory, omen_level: 5, active: false}
    :ok = Valimc.Storage.Anvil.Raids.write(out, [a, b], 1234)
    IO.puts("PASS: exported two raids for vanilla's codec")

  [path] ->
    Valimc.Data.BlockFacts.install!()
    loot = Valimc.Blocks.Loot.registry()
    air = Valimc.Data.Blocks.default_state("air")
    {fixtures, :ok, ""} = :json.decode(File.read!(path), :ok, %{null: nil})
    cases = fixtures["cases"]
    unless length(cases) >= 11, do: raise("Incomplete raid fixtures")
    hero = Valimc.World.Raids.hero_effect(0)
    {hero_id, [{hero_ticks, _, ambient, particles, icon}]} = hero

    totals =
      for c <- cases, reduce: {0, 0} do
        {steps_seen, raiders_seen} ->
          name = c["name"]
          biome = Data.registry_id("minecraft:worldgen/biome", c["biome"])
          [cx, cy, cz] = c["center"]
          raid_id = RaidCheck.id(c["seed_raid"])
          record = Native.raid_new(raid_id, {cx, cy, cz}, c["difficulty"])
          record = %{record | omen_level: c["omen"], ticks_active: c["ticks_active"]}

          steps =
            for s <- c["steps"],
                do: {s["kills"], s["difficulty"], s["rule"], s["release"]}

          ours = Native.raid_scene_run(Map.drop(c, ["steps", "spawns"]), biome, record, steps)

          if length(ours) != length(c["steps"]),
            do: raise("#{name}: #{length(ours)} steps, vanilla #{length(c["steps"])}")

          spawns_by_step = Enum.group_by(c["spawns"], &Enum.at(&1, 1))
          [time, inhabited, moon] = c["local"]
          local = {time, inhabited, RaidCheck.float(moon) * 1.0}

          raiders =
            Enum.zip(c["steps"], ours)
            |> Enum.reduce(0, fn {want, {rec, alive, spawns, bar, horns, heroes}}, count ->
              step = want["step"]
              where = "#{name} step #{step}"
              got_fields = RaidCheck.fields(rec, alive)
              want_fields = RaidCheck.vanilla_fields(want["raid"])

              if got_fields != want_fields do
                differ =
                  if is_map(got_fields) and is_map(want_fields),
                    do: for({k, v} <- want_fields, got_fields[k] != v, do: {k, v, got_fields[k]}),
                    else: {want_fields, got_fields}

                raise "#{where}: raid #{inspect(differ)} (vanilla, ours)"
              end

              {sounds, boss} = Enum.split_with(want["packets"], &(Enum.at(&1, 1) == "sound"))
              want_bar = RaidCheck.by_player(boss)
              got_bar = RaidCheck.by_player(for {p, op} <- bar, do: [p | RaidCheck.op(op)])

              if want_bar != got_bar,
                do:
                  raise(
                    "#{where}: bar packets vanilla #{inspect(want_bar)}, ours #{inspect(got_bar)}"
                  )

              want_horns =
                for [p, "sound", sound, source, x, y, z, volume, pitch, seed] <- sounds do
                  unless sound == "minecraft:event.raid.horn" and source == "neutral" and
                           RaidCheck.float(volume) == 64.0 and RaidCheck.float(pitch) == 1.0,
                         do: raise("#{where}: vanilla's sound #{inspect({sound, source})}")

                  [p, x, y, z, seed]
                end

              got_horns =
                for {p, {x, y, z}, seed} <- horns,
                    do: [p, trunc(x * 8.0), trunc(y * 8.0), trunc(z * 8.0), seed]

              if Enum.sort(want_horns) != Enum.sort(got_horns),
                do:
                  raise(
                    "#{where}: horns vanilla #{inspect(want_horns)}, ours #{inspect(got_horns)}"
                  )

              want_heroes =
                for [p, effect, ticks, amp, amb, visible, show] <- want["effects"] do
                  unless effect == "minecraft:hero_of_the_village" and ticks == hero_ticks and
                           amb == ambient and visible == particles and show == icon and
                           hero_id == Valimc.Data.EffectTypes.id("hero_of_the_village"),
                         do: raise("#{where}: vanilla's effect #{inspect(want["effects"])}")

                  [p, amp]
                end

              got_heroes = for {p, a} <- heroes, do: [p, a]

              if Enum.sort(want_heroes) != Enum.sort(got_heroes),
                do:
                  raise(
                    "#{where}: heroes vanilla #{inspect(want_heroes)}, ours #{inspect(got_heroes)}"
                  )

              want_spawns = Map.get(spawns_by_step, step, [])

              got_spawns =
                for {type, i, {x, y, z}, wave, leader, vehicle} <- spawns,
                    do: [i, type, x, y, z, wave, leader, vehicle]

              want_short =
                for [i, _, type, x, y, z, wave, leader | rest] <- want_spawns,
                    do: [
                      i,
                      type,
                      RaidCheck.double(x),
                      RaidCheck.double(y),
                      RaidCheck.double(z),
                      wave,
                      leader,
                      List.last(rest)
                    ]

              if want_short != got_spawns,
                do:
                  raise(
                    "#{where}: spawns vanilla #{inspect(want_short)}, ours #{inspect(got_spawns)}"
                  )

              # Each raider as its section finishes its spawn.
              for [
                    i,
                    _,
                    type,
                    x,
                    y,
                    z,
                    wave,
                    leader,
                    mob_seed,
                    level_seed,
                    equipment,
                    health,
                    mob_after,
                    level_after,
                    vehicle
                  ] <- want_spawns do
                position = {RaidCheck.double(x), RaidCheck.double(y), RaidCheck.double(z)}
                vehicle = if vehicle >= 0, do: <<vehicle::128>>

                mob =
                  Valimc.World.Raids.raider(
                    type,
                    <<i::128>>,
                    position,
                    raid_id,
                    wave,
                    leader,
                    vehicle
                  )

                mob = put_in(mob, [:mob, :ai], %{random: JavaRandom.new(mob_seed)})

                scene = %{
                  random: JavaRandom.new(level_seed),
                  difficulty: RaidCheck.level(want["difficulty"]),
                  local: local,
                  biome: c["biome"],
                  halloween: false,
                  blocks: [],
                  air: air,
                  mobs: [],
                  raids: [rec]
                }

                {mob, _, _, _, _, level_random, _} =
                  Native.mob_oracle_ai_spawn(mob, scene, loot, nil)

                {:ok, made} = Body.restore(mob)

                got_equipment =
                  for {slot, stack} <- made.mob.equipment, into: %{} do
                    enchantments =
                      stack.components
                      |> Map.get("minecraft:enchantments", %{})
                      |> Enum.map(fn {e, l} -> [e, l] end)
                      |> Enum.sort()

                    {Atom.to_string(slot),
                     %{
                       "item" => Valimc.Protocol.ItemTypes.item(stack.item_id)["name"],
                       "enchantments" => enchantments
                     }}
                  end

                want_equipment =
                  Map.new(equipment, fn {slot, e} ->
                    {slot, %{e | "enchantments" => Enum.sort(e["enchantments"])}}
                  end)

                got =
                  {got_equipment, mob.mob.living.health.value, made.mob.ai.random, level_random}

                want_raider = {want_equipment, RaidCheck.float(health), mob_after, level_after}

                if got != want_raider,
                  do:
                    raise(
                      "#{where}: raider #{i} (#{type}, wave #{wave}) vanilla #{inspect(want_raider)}, ours #{inspect(got)}"
                    )
              end

              count + length(want_spawns)
            end)

          {steps_seen + length(ours), raiders_seen + raiders}
      end

    {steps, raiders} = totals

    IO.puts(
      "PASS: #{length(cases)} raids over #{steps} ticks equal vanilla's (fields, bar, horns, spawns, heroes) with #{raiders} raiders' spawns (equipment, buffs, randoms)"
    )

    bells = fixtures["bells"]
    unless length(bells) >= 3, do: raise("Incomplete bell fixtures")
    bell_ticks = bells |> Enum.map(&RaidCheck.bell/1) |> Enum.sum()

    IO.puts(
      "PASS: #{length(bells)} bells over #{bell_ticks} ticks equal vanilla's (counters, cached raiders, resonance, Glowing)"
    )
end
