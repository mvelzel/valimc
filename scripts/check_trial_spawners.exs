# Vanilla's trial spawners (TrialSpawnerOracle, VMC-034u) against
# `Valimc.World.TrialSpawner`: every trial from the same compound and random,
# tick by tick over the same players and mobs. What the spawner does, in order,
# the random after the tick and the block entity saved after it are vanilla's; a
# spawned mob's place, yaw and equipment too (`Valimc.Entity.TrialMob`, the native
# spawn rules, the loot tables from the same sequences). How `finalizeSpawn` dresses
# a mob is its family's check: the random goes on from where vanilla's left it.
# Item spawners tell and let go at vanilla's ticks and by its events, what vanilla's
# lets go with a speed within the noise both draw.
alias Valimc.Blocks.{Dispensing, Loot, TrialConfig}
alias Valimc.Data.{Blocks, EntityTypes, NBT}
alias Valimc.Entity.{Body, Mob, OminousItemSpawner, TrialMob}
alias Valimc.Protocol.{Data, ItemData, ItemStack}
alias Valimc.Storage.Anvil.BlockEntity
alias Valimc.Text.{Reader, Snbt}
alias Valimc.World.Section.ItemSpawners
alias Valimc.World.TrialSpawner

defmodule CheckTrials do
  @spawner Blocks.default_state("trial_spawner")

  def snbt(text) do
    {{:compound, fields}, _} = Snbt.parse_compound(Reader.new(text))
    fields
  end

  def uuid(text), do: Base.decode16!(String.replace(text, "-", ""), case: :lower)

  def double(hex),
    do: elem({:erlang.binary_to_float(Base.decode16!(hex, case: :lower) |> f()), 0}, 0)

  defp f(<<v::float-64>>), do: :erlang.float_to_binary(v, [:short])

  def bits(value), do: Base.encode16(<<value * 1.0::float-64>>, case: :lower)

  # The scene's blocks: the last box that holds a cell.
  def reader(row) do
    fills = Enum.reverse(row["fills"])
    at = List.to_tuple(row["at"])

    fn
      ^at ->
        @spawner

      {x, y, z} ->
        Enum.find_value(fills, 0, fn [x0, y0, z0, x1, y1, z1, state] ->
          if x in x0..x1 and y in y0..y1 and z in z0..z1, do: state
        end)
    end
  end

  # An item as its codec writes it, for both sides.
  def item(%{} = stack) when is_struct(stack), do: plain(ItemData.tag(stack))
  def item(json), do: json

  def plain({:compound, fields}), do: Map.new(fields, fn {k, v} -> {k, plain(v)} end)
  def plain({:list, _} = list), do: Enum.map(NBT.items(list), &plain/1)
  def plain({type, <<v::float-32>>}) when type == :float, do: v
  def plain({:double, <<v::float-64>>}), do: v
  def plain({_, v}), do: v

  # A range is written with its ends named or as a list.
  def said({:compound, %{"min_inclusive" => least, "max_inclusive" => most}}),
    do: said(NBT.list([least, most]))

  def said({:compound, fields}), do: {:compound, said(fields)}
  def said({:list, _} = list), do: Enum.map(NBT.items(list), &said/1)
  def said(%{} = map), do: Map.new(map, fn {k, v} -> {k, said(v)} end)
  def said(list) when is_list(list), do: Enum.map(list, &said/1)
  def said({data, weight}) when is_map(data), do: {said(data), weight}
  def said(other), do: other

  # The saved compound: sets as sets, configurations by what they say.
  def saved(fields) do
    sets =
      for name <- ["registered_players", "current_mobs"],
          into: %{},
          do: {name, Enum.sort(NBT.items(fields[name] || NBT.list([])))}

    fields
    |> Map.drop(["normal_config", "ominous_config", "id", "components"])
    |> Map.merge(sets)
    |> Map.put(:config, TrialConfig.read(fields))
    |> said()
  end
end

[path] = System.argv()
Valimc.World.Spawning.install!()
%{"cases" => cases, "hanging" => hanging} = JSON.decode!(File.read!(path))

run = fn row ->
  biome = Data.registry_id("minecraft:worldgen/biome", row["biome"])

  scene =
    Map.take(
      row,
      ~w(fills lights sky players dimension seed sea_level darken thundering difficulty slime_chance)
    )

  read = CheckTrials.reader(row)
  at = List.to_tuple(row["at"])
  fields = CheckTrials.snbt(row["nbt"])
  start = {TrialSpawner.read(fields), {row["state"], false}, String.to_integer(row["random"])}

  world = %{
    fields: fields,
    sequences:
      Map.new(row["sequences"], fn {id, pair} ->
        {id, List.to_tuple(Enum.map(pair, &String.to_integer/1))}
      end),
    players: [],
    want: nil,
    actions: []
  }

  row["ticks"]
  |> Enum.with_index()
  |> Enum.reduce({start, world}, fn {tick, index}, {{machine, block, random}, world} ->
    where = "#{row["name"]}, tick #{index}"

    players =
      case tick["players"] do
        nil ->
          world.players

        list ->
          for [uuid, x, y, z, eye, barred, omen, amplifier] <- list do
            %{
              uuid: CheckTrials.uuid(uuid),
              position: {x * 1.0, y * 1.0, z * 1.0},
              eye: {x * 1.0, CheckTrials.double(eye), z * 1.0},
              height: 1.8,
              alive: true,
              barred: barred,
              omen: %{"trial" => :trial, "bad" => {:bad, amplifier}, "none" => nil}[omen]
            }
          end
      end

    mobs =
      Map.new(tick["mobs"], fn [uuid, x, y, z] ->
        {CheckTrials.uuid(uuid), {x * 1.0, y * 1.0, z * 1.0}}
      end)

    # An egg set it since: its block entity as vanilla's says then.
    {machine, block, world} =
      Enum.reduce(tick["early"] || [], {machine, block, world}, fn
        ["egg", entity], {machine, block, world} ->
          fields =
            TrialConfig.override(
              TrialSpawner.write(world.fields, machine),
              CheckTrials.snbt(entity)
            )

          {%{TrialSpawner.read(fields) | shown: machine.shown, falling: machine.falling},
           {"inactive", elem(block, 1)}, %{world | fields: fields}}

        ["block", "inactive", _], acc ->
          acc
      end)

    want = tick["actions"] || []
    spawns = for ["spawn" | rest] <- want, do: rest
    boxes = world[:boxes] || %{}

    level = %{
      time: row["clock"] + index + 1,
      seed: row["seed"],
      can: tick["can"],
      block: read,
      players: fn -> players end,
      mob: fn _, uuid ->
        with %{^uuid => position} <- mobs do
          %{position: position, height: elem(boxes[uuid], 1)}
        else
          _ -> nil
        end
      end,
      loot: fn world, table ->
        {:ok, stacks, state} = Loot.items(table, world.sequences[table], {0, 0, 0})
        {stacks, put_in(world.sequences[table], state)}
      end,
      spawn: fn world, mob, random ->
        {:ok, made} = TrialMob.made(mob)
        {x, y, z} = mob.position

        bodies =
          for {{x, y, z}, w, h} <-
                for(p <- players, not p.barred, do: {p.position, 0.6, 1.8}) ++
                  for({uuid, position} <- mobs, {w, h} = boxes[uuid], do: {position, w, h}),
              do: {{x - w / 2, y, z - w / 2}, {x + w / 2, y + h, z + w / 2}}

        {:ok, {yaw, after_}} =
          Valimc.Native.spawn_trial_scene(
            scene,
            biome,
            if(tick["can"], do: 2, else: 0),
            bodies,
            %{kind: EntityTypes.id(mob.type), at: {x, y, z}, size: made.size, light: made.light},
            random
          )

        case {yaw, spawns} do
          {nil, _} ->
            {nil, after_, world}

          {_, []} ->
            raise "#{where}: we spawn #{inspect(mob)} at yaw #{yaw}, vanilla nothing"

          {yaw, [[type, uuid, vx, vy, vz, vyaw, persistent, baby, worn, state]]} ->
            {:ok, holder} = Agent.start_link(fn -> world.sequences end)

            dress =
              TrialMob.equipment(mob.data, fn table ->
                {:ok, stacks, state} =
                  Loot.items(table, Agent.get(holder, & &1[table]), {0, 0, 0})

                Agent.update(holder, &Map.put(&1, table, state))
                stacks
              end)

            world = %{world | sequences: Agent.get(holder, & &1)}
            [{record, _} | _] = TrialMob.placed(made.records, yaw, dress)
            {:ok, body} = Body.restore(record)

            got =
              {mob.type, CheckTrials.bits(x), CheckTrials.bits(y), CheckTrials.bits(z),
               Float.round(Valimc.Data.Mth.wrap(body.yaw), 3)}

            wrapped = Valimc.Data.Mth.wrap(CheckTrials.double(vyaw))
            expected = {type, vx, vy, vz, Float.round(wrapped, 3)}

            if got != expected,
              do: raise("#{where}: spawned #{inspect(got)}, vanilla #{inspect(expected)}")

            true = persistent

            patch = if body.mob.finalize, do: body.mob.patch.mob, else: Map.from_struct(body.mob)
            true = patch.persistent

            if body.mob.finalize == nil do
              {w, h} = made.size
              {:ok, plain} = Body.new(type)
              {pw, ph, _} = Body.dimensions(plain)

              if baby and not (h < ph),
                do: raise("#{where}: a baby #{type} is #{w} by #{h}, grown #{pw} by #{ph}")
            end

            for [slot, item, chance] <- worn,
                slot = String.to_atom(slot),
                is_map_key(dress[:equipment] || %{}, slot) do
              ours = CheckTrials.item(dress.equipment[slot])

              if ours != item,
                do: raise("#{where}: #{slot} #{inspect(ours)}, vanilla #{inspect(item)}")

              ours = Mob.drop_chance(%Mob{drop_chances: dress.drop_chances}, slot)

              if ours != chance,
                do: raise("#{where}: #{slot} drops #{ours}, vanilla #{chance}")
            end

            {CheckTrials.uuid(uuid), String.to_integer(state),
             %{world | actions: [["spawn" | hd(spawns)] | world.actions]}}
        end
      end,
      act: fn world, action ->
        name =
          case action do
            :updated ->
              ["updated"]

            {:block, state, ominous} ->
              ["block", state, ominous]

            {:event, id, {x, y, z}, data} ->
              ["event", id, x, y, z, data]

            {:sound, name, {x, y, z}, pitch} ->
              ["sound", name, "block", x, y, z, CheckTrials.bits(1.0), CheckTrials.bits(pitch)]

            {:omen, uuid, amplifier} ->
              hero = Enum.find_index(players, &(&1.uuid == uuid))
              time = 18_000 * (amplifier + 1)
              ["effect", hero, "minecraft:trial_omen", time, 0, false, true, true]

            {:discard, _} ->
              nil

            {:throw, stack, {x, y, z}, {vx, vy, vz}} ->
              ["item" | Enum.map([x, y, z, vx, vy, vz], &CheckTrials.bits/1)] ++
                [CheckTrials.item(stack)]

            {:item_spawner, {x, y, z}, stack, delay} ->
              ["item_spawner" | Enum.map([x, y, z], &CheckTrials.bits/1)] ++
                [CheckTrials.item(stack), delay]
          end

        if name, do: %{world | actions: [name | world.actions]}, else: world
      end
    }

    {machine, block, random, world} =
      TrialSpawner.tick(machine, at, block, level, {random, %{world | actions: []}})

    got = Enum.reverse(world.actions)

    if got != want do
      {a, b} = Enum.zip(got ++ [nil], want ++ [nil]) |> Enum.find(fn {a, b} -> a != b end)

      raise "#{where}: we do\n  #{inspect(a, limit: :infinity)}\nvanilla\n  #{inspect(b, limit: :infinity)}"
    end

    if Integer.to_string(random) != tick["random"],
      do: raise("#{where}: the random is #{random}, vanilla's #{tick["random"]}")

    fields = TrialSpawner.write(world.fields, machine)

    # What the clients are sent of it: no time is the time 0.
    if sent = tick["sent"] do
      ours = BlockEntity.update_tag("minecraft:trial_spawner", {:compound, fields})
      vanilla = CheckTrials.snbt(sent)
      vanilla = {:compound, Map.reject(vanilla, &(&1 == {"next_mob_spawns_at", {:long, 0}}))}

      if CheckTrials.said(ours) != CheckTrials.said(vanilla),
        do: raise("#{where}: sent #{inspect(ours)}, vanilla #{inspect(vanilla)}")
    end

    vanilla = tick["saved"] || world[:saved]

    if vanilla != world[:saved] or fields != world.fields do
      {a, b} = {CheckTrials.saved(fields), CheckTrials.saved(CheckTrials.snbt(vanilla))}

      if a != b,
        do:
          raise(
            "#{where}: saved\n  #{inspect(Map.to_list(a) -- Map.to_list(b))}\nvanilla\n  #{inspect(Map.to_list(b) -- Map.to_list(a))}"
          )
    end

    boxes =
      for [type, uuid | _] <- spawns, into: boxes do
        facts = EntityTypes.fetch(type)
        {CheckTrials.uuid(uuid), {facts.width, facts.height}}
      end

    {{machine, block, random},
     Map.merge(world, %{players: players, saved: vanilla, fields: fields, boxes: boxes})}
  end)

  length(row["ticks"])
end

ticks =
  cases
  |> Task.async_stream(run, timeout: :infinity, ordered: true)
  |> Enum.sum_by(fn {:ok, n} -> n end)

hung = fn %{"item" => item, "delay" => delay, "ticks" => ticks} ->
  stack = ItemStack.new(item["id"])

  %{data: data} = OminousItemSpawner.new(stack, delay)
  owner = %{uuid: <<1::128>>, id: 1, player: false, type: OminousItemSpawner.type()}

  Enum.reduce(Enum.with_index(ticks, 1), data, fn {want, age}, data ->
    where = "#{item["id"]}, tick #{age} of #{delay}"
    {next, told} = OminousItemSpawner.tick(data)

    {got, noise} =
      case {next, told} do
        {:gone, stack} ->
          {out, events, sound} = ItemSpawners.released(stack, {3.5, 71.25, -2.5}, owner)

          {out, noise} =
            case out do
              %{stack: thrown, motion: %{velocity: v}} ->
                {{"item", {out.x, out.y, out.z}, v, thrown.count}, 0.2}

              _ ->
                config = Dispensing.shot(stack)
                {:ok, body} = Body.restore(out)

                {{body.type, {out.x, out.y, out.z}, body.velocity, nil},
                 2 * 0.0172275 * config.uncertainty * config.power}
            end

          events = for {{x, y, z}, id, data} <- events, do: ["event", id, x, y, z, data]
          {{sound, out, events}, noise}

        {_, :warn} ->
          {:warn, 0}

        _ ->
          {nil, 0}
      end

    vector = fn list -> list |> Enum.map(&CheckTrials.double/1) |> List.to_tuple() end

    expected =
      case want do
        [] ->
          nil

        [["sound", "minecraft:block.trial_spawner.about_to_spawn_item", "neutral" | _]] ->
          :warn

        _ ->
          {sounds, [out | events]} = Enum.split_while(want, &(hd(&1) == "sound"))

          out =
            case out do
              ["item", x, y, z, vx, vy, vz, %{"count" => count}] ->
                {"item", vector.([x, y, z]), vector.([vx, vy, vz]), count}

              ["shot", type, x, y, z, vx, vy, vz] ->
                {type, vector.([x, y, z]), vector.([vx, vy, vz]), nil}
            end

          {sounds, out, events}
      end

    # What it is shot with, as loud and high as it may be.
    heard = fn
      nil, [] ->
        true

      {id, volume, pitch}, [["sound", name, "neutral", x, y, z, loud, high]] ->
        within = fn
          {low, top}, v when is_float(low) -> v >= low - 1.0e-6 and v <= top + 1.0e-6
          {_spread, [low, top | _]}, v -> v >= low - 1.0e-6 and v <= top + 1.0e-6
          only, v -> abs(only - v) < 1.0e-6
        end

        id == Valimc.Data.Registries.sound(name) and vector.([x, y, z]) == {3.5, 71.25, -2.5} and
          within.(volume, CheckTrials.double(loud)) and within.(pitch, CheckTrials.double(high))

      _, _ ->
        false
    end

    same =
      case {got, expected} do
        {{sound, {kind, at, v, count}, events}, {sounds, {kind, at, w, count}, events}} ->
          heard.(sound, sounds) and
            Enum.all?(0..2, &(abs(elem(v, &1) - elem(w, &1)) <= noise + 1.0e-6))

        {same, same} when not is_tuple(same) ->
          true

        _ ->
          false
      end

    if not same, do: raise("#{where}: we do #{inspect(got)}, vanilla #{inspect(expected)}")
    next
  end)
  |> then(&(&1 == :gone || raise("#{item["id"]} still hangs")))
end

Enum.each(hanging, hung)

IO.puts(
  "PASS: #{length(cases)} trials, #{ticks} ticks as vanilla's, " <>
    "#{length(hanging)} item spawners"
)
