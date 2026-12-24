# Vanilla farm animals (AnimalOracle cases) against the owner's mob tick
# (VMC-043c), as check_mob_ai.exs runs mobs: each scene's blocks as a
# supplied view, the same players standing still, randoms seeded alike, and
# between ticks what the scene does to the animals (falling in love, a baby
# fed). Every tick, each animal's position, motion, rotations, random,
# running goals, age, love and own data (wool, type, variant, egg time, a
# rabbit's hop), its sounds and entity events must equal vanilla's, and the
# blocks they ate, the children born (seeded as the oracle seeds them) and
# breeding's orbs too. Lead scenes (VMC-043c3) move their players as the
# oracle did and add each lead (holder, angular momentum, home, stopped
# `:move` goals), the links sent, the break's sound and the leads dropped.
# Wolves (VMC-043g) add their tamable state, target goals and hits on players.
#
# Every mob takes its turns in a native section (`MobTicks.native_steps/4`,
# VMC-081d) and the checks read its record and mind there. Breedings,
# spawns (`mob_oracle_ai_breed`, `mob_oracle_ai_spawn`) and loot run
# natively too, each mob made first and seeded as the oracle seeds it.
alias Valimc.Data.JavaRandom
alias Valimc.Entity.{Body, MobTicks, NativeMobs, Store}
alias Valimc.Living.DamageSource
alias Valimc.Native

[path, least] = System.argv()
Valimc.Entity.MobFacts.install!()
Valimc.Data.BlockFacts.install!()
{fixtures, :ok, ""} = :json.decode(File.read!(path), :ok, %{null: nil})
cases = fixtures["cases"]
unless length(cases) >= String.to_integer(least), do: raise("Incomplete animal traces")

double = fn hex ->
  <<v::float-64>> = Base.decode16!(hex, case: :lower)
  v
end

vector = fn [x, y, z] -> {double.(x), double.(y), double.(z)} end

float = fn bits ->
  <<v::float-32>> = <<bits::signed-32>>
  v * 1.0
end

bits = fn v ->
  <<b::signed-32>> = <<v::float-32>>
  b
end

hex = fn v -> Base.encode16(<<v::float-64>>, case: :lower) end
air = Valimc.Data.Blocks.default_state("air")

sound_names =
  for file <- ~w(ai animal combat),
      {n, id} <- :json.decode(File.read!("priv/registry/#{file}_facts.json"))["sounds"],
      into: %{},
      do: {id, n}

sound_name = fn
  id when is_integer(id) -> sound_names[id]
  name -> name
end

# Those whose scenes are wider, or go deeper: a nautilus flees below its pool.
roamers = ~w(minecraft:parrot minecraft:fox minecraft:panda minecraft:polar_bear
             minecraft:nautilus minecraft:zombie_nautilus)

# A scene's blocks around it: a flier's ways go further, a happy ghast's most.
packed = fn scene, flies ->
  {across, up} =
    case flies do
      :far -> {56, 40..110}
      true -> {40, 40..100}
      false -> {16, 56..80}
    end

  for x <- -across..across, y <- up, z <- -across..across, into: <<>> do
    <<x::signed-32, y::signed-32, z::signed-32, Map.get(scene, {x, y, z}, air)::16>>
  end
end

player = fn p ->
  {x, y, z} = vector.(p["position"])
  mode = String.to_atom(p["mode"])

  %{
    kind: :player,
    uuid: <<1::64, p["uuid"]::64>>,
    id: p["id"],
    x: x,
    y: y,
    z: z,
    yaw: 0.0,
    pitch: 0.0,
    eye: Valimc.Data.Float32.round(1.62),
    width: Valimc.Data.Float32.round(0.6),
    height: Valimc.Data.Float32.round(1.8),
    mode: mode,
    invulnerable: mode == :creative,
    alive: true,
    crouching: false,
    invisible: false,
    armor_cover: 0.0,
    equipment: %{
      mainhand: p["mainhand"] && Valimc.Protocol.ItemTypes.id(p["mainhand"]),
      offhand: nil
    }
  }
end

# The goals each type registers, in order, by their vanilla names
# (MobAiOracle's facts).
registered =
  for {type, m} <- :json.decode(File.read!("priv/registry/ai_facts.json"))["mobs"],
      into: %{},
      do: {type, Enum.map(m["goals"], &Enum.at(&1, 1))}

registered_targets =
  for {type, m} <- :json.decode(File.read!("priv/registry/ai_facts.json"))["mobs"],
      into: %{},
      do: {type, Enum.map(m["targets"], &Enum.at(&1, 1))}

# What a fox hunts comes after its first turn (`setTargetGoals`, VMC-043i).
registered_targets =
  Map.update!(
    registered_targets,
    "minecraft:fox",
    &(&1 ++ List.duplicate("NearestAttackableTargetGoal", 3))
  )

# A mind's running goals (`[{index, name}]`) by vanilla name: a goal its
# native module names by the vanilla goal registered there.
named_by = fn registered, type, running ->
  # A trap's own goal, which vanilla's has only while it is one (VMC-046c4).
  for {i, name} <- running, name != "Valimc.Entity.Animals.Equine.Trap" do
    if String.starts_with?(name, "Valimc."), do: Enum.at(registered[type], i), else: name
  end
end

goal_names = &named_by.(registered, &1, &2)

Code.require_file("mob_cues.exs", __DIR__)
# The shared data of tame animals and their equipment (`check_tame` too).
Code.require_file("tame_records.exs", __DIR__)
# Horses' and llamas' (VMC-046c1).
Code.require_file("equine_records.exs", __DIR__)
equine? = &EquineRecords.equine?/1
Code.require_file("ridden_records.exs", __DIR__)
born_health = &EquineRecords.born_health/1

# The oracle's data of an animal: its type's own fields.
put_other = fn
  %{type: "minecraft:wandering_trader"} = body, data ->
    %{body | data: %{body.data | despawn_delay: data["despawn_delay"]}}

  # What only stands in a scene (a skeleton, a llama).
  %{data: own} = body, data when own == %{} or data == %{} ->
    body

  body, data ->
    if equine?.(body.type) do
      EquineRecords.put(body, data)
    else
      own =
        for {key, value} <- data,
            key not in ["age", "in_love", "jumping", "saddle"],
            into: %{} do
          case {body.type, key} do
            {"minecraft:mooshroom", "type"} -> {:type, value}
            {_, "variant"} -> {:variant, value}
            {_, key} -> {String.to_atom(key), value}
          end
        end

      shared = %{age: data["age"], in_love: data["in_love"]}
      body = %{body | data: Map.merge(body.data, Map.merge(own, shared))}
      if data["saddle"], do: RiddenRecords.saddle(body), else: body
    end
end

put_data = fn body, data ->
  if TameRecords.type?(body.type) and data != %{},
    do: TameRecords.put(body, data, data["health"]),
    else: put_other.(body, data)
end

our_data = fn body ->
  data = body.data

  cond do
    TameRecords.type?(body.type) ->
      TameRecords.data(body)

    equine?.(body.type) ->
      EquineRecords.data(body)

    # What only stands in a scene (a skeleton, a salmon).
    not is_map_key(data, :in_love) ->
      %{}

    true ->
      base = %{"age" => data.age, "in_love" => data.in_love}

      own =
        case body.type do
          "minecraft:sheep" ->
            %{"color" => data.color, "sheared" => data.sheared}

          "minecraft:rabbit" ->
            %{"type" => data.type, "jumping" => body.mob.motion.hop.jumping}

          "minecraft:mooshroom" ->
            %{"type" => data.type}

          "minecraft:chicken" ->
            %{"egg_time" => data.egg_time, "variant" => data.variant}

          # VMC-043e: no variant in the oracle's rows (an axolotl's) or none at all.
          type when type in ~w(minecraft:axolotl minecraft:turtle minecraft:armadillo
                                minecraft:goat minecraft:sniffer) ->
            %{}

          # VMC-046d1: under a saddle.
          "minecraft:strider" ->
            RiddenRecords.steered(body) |> Map.put("suffocating", data.suffocating)

          "minecraft:pig" ->
            RiddenRecords.steered(body) |> Map.put("variant", data.variant)

          _ ->
            %{"variant" => data.variant}
        end

      Map.merge(base, own)
  end
end

# A panda cub's genes are drawn from its own random, which no scene seeds.
inherited = &Map.drop(&1, ["main_gene", "hidden_gene"])

entry = fn id, type, uuid_n, position, {yaw, head, body_yaw}, seed, data, no_ai ->
  {:ok, body} = Body.new(type)
  body = put_data.(body, data)
  body = %{body | mob: %{body.mob | no_ai: no_ai}}
  uuid = <<uuid_n::64, 0::64>>

  body = %{
    body
    | yaw: yaw,
      head_yaw: head,
      mob: %{body.mob | ai: %{random: JavaRandom.new(seed)}}
  }

  {x, y, z} = position
  {id, %{entity: %{uuid: uuid, x: x, y: y, z: z}, body: body, body_yaw: body_yaw, revision: 1}}
end

grass_block = Valimc.Data.Blocks.default_state("grass_block")
dirt = Valimc.Data.Blocks.default_state("dirt")

checked =
  for c <- cases, reduce: 0 do
    count ->
      scene0 = Map.new(c["blocks"], fn [x, y, z, s] -> {{x, y, z}, s} end)
      players = Enum.map(c["players"], player)
      ghasts = Enum.any?(c["mobs"], &(&1["type"] == "minecraft:happy_ghast"))
      flies = if ghasts, do: :far, else: Enum.any?(c["mobs"], &(&1["type"] in roamers))

      # By day the sky, open above each column's top block.
      tops =
        if c["bright"] do
          tops =
            Enum.reduce(scene0, %{}, fn {{x, y, z}, _}, tops ->
              Map.update(tops, {x, z}, y, &max(&1, y))
            end)

          for {{x, z}, y} <- tops, do: {x, z, y}
        end

      leads = (c["leads"] || []) != []

      # What lies about the scene (VMC-043i).
      items =
        for {item, n} <- Enum.with_index(c["items"]) do
          {x, y, z} = vector.(item["position"])

          %{
            uuid: <<n + 1::128>>,
            x: x,
            y: y,
            z: z,
            item: Valimc.Protocol.ItemTypes.id(item["item"]),
            count: item["count"],
            pickup_delay: 0,
            in_water: false,
            components: %{}
          }
        end

      entries =
        for m <- c["mobs"] do
          entry.(
            m["id"],
            m["type"],
            m["id"],
            vector.(m["position"]),
            {float.(m["yaw"]), float.(m["yaw"]), float.(m["yaw"])},
            m["seed"],
            if(equine?.(m["type"]) or m["type"] =~ ~r/nautilus|happy_ghast/,
              do: Map.put(m["data"], "health", m["health"]),
              else: m["data"]
            ),
            m["no_ai"]
          )
        end

      born_by_tick = Enum.group_by(c["born"], & &1["tick"])

      # Leads: a player's (by its index) or a fence knot's.
      knots = Map.new(c["knots"] || [], fn [x, y, z, id] -> {{x, y, z}, id} end)

      entries =
        Enum.reduce(c["leads"] || [], entries, fn l, entries ->
          {id, e} = Enum.at(entries, l["mob"])

          {holder, holder_id} =
            cond do
              by = l["by"] ->
                {holder, held} = Enum.at(entries, by)
                {{:mob, held.entity.uuid}, holder}

              l["player"] >= 0 ->
                p = Enum.at(c["players"], l["player"])
                {{:player, <<1::64, p["uuid"]::64>>}, p["id"]}

              true ->
                [x, y, z] = l["knot"]
                {{:knot, {x, y, z}}, knots[{x, y, z}]}
            end

          leash = %{holder: holder, id: holder_id, momentum: 0.0, restored: false}
          e = put_in(e.body.mob.leash, leash)
          List.replace_at(entries, l["mob"], {id, e})
        end)

      # Whose hurts and blows a scene is about.
      fights =
        Enum.any?(c["mobs"], &(TameRecords.type?(&1["type"]) or equine?.(&1["type"])))

      # A scene ends with the tick a mob held still dies (VMC-044a3: a cat's
      # rabbit): the owner lands a kill after the tick, vanilla within the
      # attacker's.
      death =
        Enum.find_index(c["ticks"], fn row -> Enum.any?(row["mobs"], &(&1["health"] <= 0)) end)

      ticks = if death, do: Enum.take(c["ticks"], death + 1), else: c["ticks"]
      # The tick whose first act is what a dead one leaves (VMC-046c3).
      last = Enum.find(c["acts"], &(&1["what"] == "die"))
      ticks = if last, do: Enum.take(ticks, last["tick"]), else: ticks

      # The scene's section, its farm animals there from their records.
      native = %NativeMobs{ref: Native.mob_section_oracle_new()}

      to_native = fn {id, e} ->
        {x, y, z} = {e.entity.x, e.entity.y, e.entity.z}
        record = Store.body_record(e.body, e.entity.uuid, {x, y, z})
        {:ok, [{^id, _, row}]} = Native.mob_section_insert(native.ref, [{id, record}], false)
        leash = e.body.mob.leash
        :ok = Native.mob_section_oracle_prepare(native.ref, id, e.body_yaw, leash && leash.id)

        # Its brain's randoms and first scans, as the oracle seeded them.
        if Native.mob_section_oracle_brain_view(native.ref, id) != nil do
          nth = Enum.find_index(c["mobs"], &(&1["id"] == id))
          born = Enum.find(c["born"], %{}, &(&1["id"] == id))
          brain = &(if(nth, do: Enum.at(c[&1], nth), else: born[&1]) || [])
          gates = Enum.map(brain.("gates"), fn seed -> JavaRandom.new(seed) end)
          random = e.body.mob.ai.random
          :ok = Native.mob_section_oracle_brain(native.ref, id, random, gates, brain.("sensors"))
        end

        {id,
         %{
           kind: :mob,
           native: native.ref,
           entity: Map.put(e.entity, :entity_id, id),
           body: row,
           revision: 1
         }}
      end

      entries = Enum.map(entries, to_native)

      # What an animal's record and mind show.
      native_view = fn id ->
        [record] = Native.mob_section_records(native.ref, [id])

        [{body_yaw, _, leash, home, move_off}] =
          Native.mob_section_oracle_minds(native.ref, [id])

        goals =
          case Native.mob_section_oracle_mind(native.ref, id) do
            %{goals: goals} -> goals
            nil -> []
          end

        %{
          record: record,
          body_yaw: body_yaw,
          goals: goals,
          leash: leash,
          home: home,
          move_off: move_off
        }
      end

      link_of = fn {id, _} ->
        case native_view.(id).leash do
          {holder, _} when holder >= 0 -> holder
          _ -> nil
        end
      end

      {entries, _, _, _, count} =
        Enum.reduce(
          Enum.with_index(ticks),
          {entries, {scene0, {:scene, Valimc.Native.physics_scene(packed.(scene0, flies))}},
           JavaRandom.new(7), items, count},
          fn {row, tick}, {entries, {scene, kernel_view}, level, items, count} ->
            # Players as the oracle moved them this tick.
            players =
              case row["players"] do
                nil ->
                  players

                moved ->
                  Enum.zip_with(players, moved, fn p, m ->
                    {x, y, z} = vector.(m["position"])

                    look =
                      for k <- ~w(yaw pitch),
                          b = m[k],
                          into: %{},
                          do: {String.to_atom(k), float.(b)}

                    p
                    |> Map.merge(%{
                      x: x,
                      y: y,
                      z: z,
                      movement: vector.(m["movement"]),
                      width: Valimc.Data.Float32.round(m["width"]),
                      height: Valimc.Data.Float32.round(m["height"]),
                      eye: Valimc.Data.Float32.round(m["eye"]),
                      sleep: {m["asleep"], m["sleep"]}
                    })
                    |> Map.merge(look)
                  end)
              end

            # What the scene does before the tick: love, a baby fed, a
            # player's hit or hand.
            acted =
              for a <- c["acts"],
                  a["tick"] == tick and a["what"] not in ["hurt", "hurt_by", "sleep", "wake"],
                  reduce: %{} do
                acted ->
                  {id, _} = Enum.at(entries, a["mob"])

                  p =
                    (a["what"] != "strike" and a["player"] >= 0) && Enum.at(players, a["player"])

                  events =
                    case a["what"] do
                      "hit" ->
                        by = TameRecords.player(p)

                        hit = %{
                          source: DamageSource.new(:player_attack),
                          amount: float.(a["amount"]),
                          attacker: by,
                          direct: by,
                          position: {p.x, p.y, p.z}
                        }

                        {:ok, {_, events, _}} = Native.mob_section_hurt(native.ref, id, hit)
                        events

                      "strike" ->
                        {striker, %{entity: %{uuid: uuid} = at}} = Enum.at(entries, a["player"])
                        by = %{uuid: uuid, entity_id: striker, type: "minecraft:skeleton"}

                        hit = %{
                          source: DamageSource.new(:mob_attack),
                          amount: float.(a["amount"]),
                          attacker: by,
                          direct: by,
                          position: {at.x, at.y, at.z}
                        }

                        {:ok, {_, events, _}} = Native.mob_section_hurt(native.ref, id, hit)
                        events

                      "hand" ->
                        item = Enum.at(c["players"], a["player"])["mainhand"]
                        TameRecords.hand(native.ref, id, item, p)

                      # A hand until it won the animal's trust.
                      "win" ->
                        item = Enum.at(c["players"], a["player"])["mainhand"]

                        if native_view.(id).record.data.trusting,
                          do: [],
                          else: TameRecords.hand(native.ref, id, item, p)

                      "bare" ->
                        TameRecords.hand(native.ref, id, nil, p)

                      "ride" ->
                        item = Enum.at(c["players"], a["player"])["mainhand"]
                        RiddenRecords.ride(native.ref, id, p, item)

                      "boost" ->
                        Native.mob_section_boost(native.ref, id, p.uuid)
                        []

                      "swap" ->
                        RiddenRecords.hold(native.ref, id, p, a["item"])
                        []

                      "use" ->
                        nth =
                          Enum.count(
                            Enum.take_while(c["acts"], &(&1 != a)),
                            &(&1["tick"] == tick and &1["what"] == "use")
                          )

                        want = Enum.at(row["uses"], nth)

                        {held, opened, riding, events, fallen} =
                          RiddenRecords.use(
                            native.ref,
                            id,
                            a["item"],
                            p,
                            float.(a["amount"]) == 1.0
                          )

                        theirs =
                          {want["held"], want["opened"], want["riding"],
                           for(
                             %{"stack" => s} = b <- Map.get(born_by_tick, tick, []),
                             do: {s, vector.(b["position"])}
                           )}

                        # What comes off a foal falls from an adult's seat, scaled.
                        [%{data: %{age: age}}] = Native.mob_section_records(native.ref, [id])

                        near = fn {stack, at}, {want, there} ->
                          stack == want and
                            (at == there or
                               (age < 0 and
                                  Enum.all?(0..2, &(abs(elem(at, &1) - elem(there, &1)) < 0.3))))
                        end

                        {_, _, _, theirs_fell} = theirs

                        unless {held, opened, riding} == Tuple.delete_at(theirs, 3) and
                                 length(fallen) == length(theirs_fell) and
                                 Enum.all?(Enum.zip(fallen, theirs_fell), fn {a, b} ->
                                   near.(a, b)
                                 end),
                               do:
                                 raise(
                                   "#{c["name"]} tick #{tick} mob #{id}: #{a["item"]} used vanilla #{inspect(theirs)} ours #{inspect({held, opened, riding, fallen})}"
                                 )

                        events

                      "jump" ->
                        RiddenRecords.jump(native.ref, id, p)

                      "off" ->
                        off = Enum.find(row["offs"], &(&1["player"] == a["player"]))
                        place = {vector.(off["position"]), off["pose"]}
                        ours = RiddenRecords.off(kernel_view, native.ref, id, p, off["left"])

                        unless ours == place,
                          do:
                            raise(
                              "#{c["name"]} tick #{tick} mob #{id}: off vanilla #{inspect(place)} ours #{inspect(ours)}"
                            )

                        []

                      what ->
                        Native.mob_section_oracle_act(native.ref, id, String.to_atom(what))
                    end

                  Map.update(acted, id, events, &(&1 ++ events))
              end

            for d <- c["drives"], d["tick"] == tick do
              p = Enum.at(players, d["player"])

              move = %{
                position: vector.(d["position"]),
                yaw: float.(d["yaw"]),
                pitch: float.(d["pitch"]),
                on_ground: d["on_ground"]
              }

              verdict = RiddenRecords.drive(kernel_view, native.ref, d["id"], p, move)

              unless verdict == :moved,
                do:
                  raise(
                    "#{c["name"]} tick #{tick} mob #{d["id"]}: its drive is #{inspect(verdict)}"
                  )
            end

            # What they hold by now.
            players =
              for {p, n} <- Enum.with_index(players) do
                swaps =
                  for %{"what" => "swap", "player" => ^n, "tick" => at} = a when at <= tick <-
                        c["acts"],
                      do: a["item"]

                case List.last(swaps) do
                  nil -> p
                  item -> put_in(p.equipment.mainhand, Valimc.Protocol.ItemTypes.id(item))
                end
              end

            # What a happy ghast sees above it: whom no happy ghast carries.
            players =
              if ghasts,
                do: RiddenRecords.roots(native.ref, for({id, _} <- entries, do: id), players),
                else: players

            # Whom the players fought so far.
            players =
              for {p, n} <- Enum.with_index(players),
                  do:
                    TameRecords.fights(
                      p,
                      for(a <- c["acts"], a["player"] == n, do: a),
                      entries,
                      tick
                    )

            # Hurt timers run as the owner's ageing runs them.
            if fights,
              do: Native.mob_section_age(native.ref, for({id, _} <- entries, do: {id, 1}), true)

            links_before = Map.new(entries, fn {id, _} = entry -> {id, link_of.(entry)} end)

            env = %{
              region: nil,
              level: %{
                time: 1001 + tick,
                day: 0,
                difficulty: :normal,
                darken: 0,
                bright: c["bright"],
                thundering: c["thundering"],
                monsters_burn: false,
                halloween: false,
                mob_griefing: true,
                mob_drops: true,
                entity_drops: true,
                universal_anger: false,
                goals: true,
                # Where the view ends: vanilla's scene has nothing below either.
                min_y: if(flies, do: 40, else: 56),
                max_y: 319,
                sea_level: 63,
                border: nil,
                knots: Enum.to_list(knots),
                wet: false,
                zoom_seed: 0,
                open: Enum.map(c["open"], &List.to_tuple/1),
                cat_gift: c["gift"],
                tops: tops
              },
              players: players,
              items: items,
              random: level
            }

            {steps, %{random: level, items: items}} =
              MobTicks.native_steps(kernel_view, entries, native, env)

            unless length(steps) == length(entries),
              do: raise("#{c["name"]} tick #{tick}: a mob did not tick")

            # The links observers are sent: a lead's holder that changed.
            stepped =
              Enum.zip_with(entries, steps, fn {id, e}, step ->
                {x, y, z} = step.position
                {id, %{e | body: step.body, entity: %{e.entity | x: x, y: y, z: z}}}
              end)

            links =
              Enum.map(stepped, fn {id, _} = entry ->
                after_link = link_of.(entry)
                if links_before[id] == after_link, do: [], else: [{id, after_link || 0}]
              end)
              |> Map.new(fn
                [] -> {nil, nil}
                [{id, to}] -> {id, to}
              end)
              |> Map.delete(nil)

            # Melee hits on mobs (a cat's on a rabbit) land in the section
            # within the attacker's turn.
            entries = stepped

            checks =
              Enum.zip_with([entries, steps, row["mobs"]], fn [{id, _}, step, expected] ->
                # An animal as its record and mind show it.
                nv = native_view.(id)
                r = nv.record
                {yaw, pitch, head} = r.rotation

                body = %{
                  type: r.type,
                  data: r.data,
                  mob: r.mob,
                  velocity: r.velocity,
                  on_ground: r.on_ground,
                  yaw: yaw,
                  pitch: pitch,
                  head_yaw: head
                }

                mind = %{body_yaw: nv.body_yaw, random: r.mob.ai.random}

                {x, y, z} = step.position

                sounds =
                  for event <- Map.get(acted, id, []) ++ step.events,
                      out <-
                        (case event do
                           {:sound, name, _, volume, pitch, _} ->
                             [{sound_name.(name), bits.(volume), bits.(pitch)}]

                           {:sound, name, _, volume, pitch} ->
                             [{sound_name.(name), bits.(volume), bits.(pitch)}]

                           {:event, n} ->
                             [{:event, n}]

                           # A bite's own (VMC-043i); a lead's is its holder's.
                           {:sound_at, name, _, _, volume, pitch} when not leads ->
                             [{sound_name.(name), bits.(volume), bits.(pitch)}]

                           _ ->
                             []
                         end),
                      do: out

                want_sounds =
                  for s <- expected["sounds"],
                      out <-
                        (cond do
                           s["sound"] != nil and MobCues.audible?(s["sound"]) ->
                             [{s["sound"], s["volume"], s["pitch"]}]

                           s["event"] != nil ->
                             [{:event, s["event"]}]

                           true ->
                             []
                         end),
                      do: out

                # A fall hurts after its type's own part of the tick, not before
                # it: a landing's cry has other draws of the same random. So has
                # a swim of one that is driven (VMC-046d3).
                [sounds, want_sounds] =
                  if c["name"] in ~w(equine_falls ridden_falls horse_driven_fall camel_falls
                                      nautilus_ridden zombie_nautilus_ridden),
                    do:
                      for(
                        list <- [sounds, want_sounds],
                        do:
                          Enum.map(list, fn
                            {name, volume, pitch} ->
                              {name, volume, if(name =~ ~r/(hurt|swim)$/, do: 0, else: pitch)}

                            event ->
                              event
                          end)
                      ),
                    else: [sounds, want_sounds]

                got = %{
                  id: id,
                  position: Enum.map(Tuple.to_list({x, y, z}), hex),
                  velocity: Enum.map(Tuple.to_list(body.velocity), hex),
                  on_ground: body.on_ground,
                  yaw: bits.(body.yaw),
                  head: bits.(body.head_yaw),
                  body: bits.(mind.body_yaw),
                  pitch: bits.(body.pitch),
                  seed: mind.random,
                  goals: Enum.join(goal_names.(body.type, nv.goals), ","),
                  data: our_data.(body),
                  sounds: Enum.sort(sounds),
                  particles: MobCues.ours(Map.get(acted, id, []) ++ step.events)
                }

                want = %{
                  id: expected["id"],
                  position: expected["position"],
                  velocity: expected["velocity"],
                  on_ground: expected["on_ground"],
                  yaw: expected["yaw"],
                  head: expected["head"],
                  body: expected["body"],
                  pitch: expected["pitch"],
                  seed: expected["seed"],
                  goals: expected["goals"],
                  data: expected["data"],
                  sounds: Enum.sort(want_sounds),
                  particles: MobCues.theirs(expected["sounds"])
                }

                # A lead's state and the link sent (VMC-043c3).
                {got, want} =
                  case expected["leash"] do
                    nil ->
                      {got, want}

                    l ->
                      ours = %{
                        "holder" => if(nv.leash, do: elem(nv.leash, 0), else: -1),
                        "momentum" => nv.leash && hex.(elem(nv.leash, 1)),
                        "home" => nv.home && Tuple.to_list(nv.home),
                        "move_off" => nv.move_off
                      }

                      # Whether a happy ghast shows that it holds one on four leads.
                      ours =
                        if Map.has_key?(l, "holds"),
                          do: Map.put(ours, "holds", body.data[:leash_holder] == true),
                          else: ours

                      theirs = Map.put_new(l, "home", nil)
                      link = for %{"link" => [_, to]} <- expected["sounds"], do: to
                      ours_link = if Map.has_key?(links, id), do: [links[id]], else: []

                      {Map.merge(got, %{leash: ours, link: ours_link}),
                       Map.merge(want, %{leash: theirs, link: link})}
                  end

                {got, want} =
                  if expected["targets"] do
                    mind =
                      Native.mob_section_oracle_mind(native.ref, id) || %{targets: []}

                    targets = named_by.(registered_targets, body.type, mind.targets)

                    {Map.merge(got, %{
                       targets: Enum.join(targets, ","),
                       hits: TameRecords.hits(step),
                       health: bits.(body.mob.living.health.value)
                     }),
                     Map.merge(want, %{
                       targets: expected["targets"],
                       hits: for(h <- expected["hits"], do: h["player"]),
                       health: bits.(expected["health"])
                     })}
                  else
                    {got, want}
                  end

                # A blow's push, or a lead's pull, stays on a mob held still,
                # which never moves by it.
                {got, want} =
                  if (fights or expected["leash"] != nil) and body.mob.no_ai,
                    do: {Map.delete(got, :velocity), Map.delete(want, :velocity)},
                    else: {got, want}

                health = body.mob.living.health.value

                {got, want} =
                  if equine?.(body.type),
                    do:
                      {Map.put(got, :health, bits.(health)),
                       Map.put(want, :health, bits.(expected["health"]))},
                    else: {got, want}

                # The death tick: the kill is what it checks.
                differ =
                  cond do
                    tick == death and body.mob.no_ai and health != expected["health"] ->
                      [{:health, expected["health"], health}]

                    tick == death ->
                      []

                    # One that went with its trader.
                    id in (row["gone"] || []) ->
                      if :discard in step.effects, do: [], else: [{:gone, true, false}]

                    :discard in step.effects ->
                      [{:gone, false, true}]

                    # What stands in a scene for the others to meet.
                    body.mob.no_ai and
                        body.type in ~w(minecraft:llama minecraft:skeleton minecraft:zombie
                                        minecraft:creeper minecraft:salmon minecraft:pufferfish
                                        minecraft:wandering_trader) ->
                      []

                    true ->
                      for {k, v} <- want, got[k] != v, do: {k, v, got[k]}
                  end

                unless differ == [] do
                  raise "#{c["name"]} tick #{tick} mob #{id}: " <>
                          Enum.map_join(differ, "; ", fn {k, v, g} ->
                            "#{k} vanilla #{inspect(v)} ours #{inspect(g)}"
                          end)
                end

                1
              end)

            # Who sits on what, and whom a fall hurt with its mount.
            if row["riders"] do
              vanilla =
                for r <- row["riders"], do: {r["mob"], r["player"], vector.(r["position"])}

              ours = RiddenRecords.riders(native.ref, for({id, _} <- entries, do: id), players)
              falls = RiddenRecords.falls(steps, vanilla)

              unless Enum.sort(vanilla) == Enum.sort(ours) and
                       Enum.sort(row["falls"]) == Enum.sort(falls),
                     do:
                       raise(
                         "#{c["name"]} tick #{tick}: riders vanilla #{inspect({vanilla, row["falls"]})} ours #{inspect({ours, falls})}"
                       )
            end

            # The blocks they ate.
            {scene, edits} =
              for step <- steps, effect <- step.effects, reduce: {scene, []} do
                {scene, edits} ->
                  case effect do
                    {:eat_block, {x, y, z} = cell, :dirt} ->
                      {Map.put(scene, cell, dirt),
                       edits ++
                         [
                           %{"at" => [x, y, z], "event" => 2001, "data" => grass_block},
                           %{"at" => [x, y, z], "state" => dirt}
                         ]}

                    {:eat_block, {x, y, z} = cell, :destroy} ->
                      {Map.put(scene, cell, air), edits ++ [%{"at" => [x, y, z], "state" => air}]}

                    # A fox's bush, picked (VMC-043i), and the snow it dived into.
                    {:pick_berries, {x, y, z} = cell, state} ->
                      {Map.put(scene, cell, state),
                       edits ++ [%{"at" => [x, y, z], "state" => state}]}

                    {:level_event, {x, y, z}, type, data} ->
                      {scene, edits ++ [%{"at" => [x, y, z], "event" => type, "data" => data}]}

                    _ ->
                      {scene, edits}
                  end
              end

            unless edits == row["edits"],
              do:
                raise(
                  "#{c["name"]} tick #{tick}: edits vanilla #{inspect(row["edits"])} ours #{inspect(edits)}"
                )

            # A kill that counts for a player draws its orbs there, which the
            # owner drops later.
            killed = (fights or leads) and tick == death

            unless killed or level == row["level_seed"],
              do:
                raise(
                  "#{c["name"]} tick #{tick}: level random vanilla #{row["level_seed"]} ours #{level}"
                )

            # A lead's break at its holder (VMC-043c3).
            if row["holder_sounds"] do
              ours =
                for step <- steps,
                    {:sound_at, name, _, _, volume, pitch} <- step.events,
                    do: {sound_name.(name), bits.(volume), bits.(pitch)}

              theirs =
                for s <- row["holder_sounds"],
                    s["sound"],
                    do: {s["sound"], s["volume"], s["pitch"]}

              unless ours == theirs,
                do:
                  raise(
                    "#{c["name"]} tick #{tick}: holder sounds vanilla #{inspect(theirs)} ours #{inspect(ours)}"
                  )
            end

            # Children and orbs, where the parent stood; leads dropped where
            # the mob stood.
            made =
              for step <- steps,
                  effect <- step.effects,
                  out <- [effect],
                  match?({:leave_gift, _, _}, out) or match?({:throw, _, _, _, _}, out) or
                    match?({:offspring, _, _, _}, out) or match?({:summon, _, _}, out) or
                    match?({:orb, _, _}, out) or match?({:bolt, _}, out) or
                    match?({:lead, _}, out) or match?({:projectile, _, _, _, _}, out),
                  do: out

            # Vanilla adds a breeding's orb before its child.
            made = Enum.sort_by(made, &(elem(&1, 0) != :orb))
            wanted = Map.get(born_by_tick, tick, [])

            wanted =
              if killed, do: Enum.filter(wanted, &(&1["item"] == "minecraft:lead")), else: wanted

            # What shears took off fell before the tick.
            used = Enum.any?(c["acts"], &(&1["what"] == "use"))
            wanted = if used, do: Enum.reject(wanted, & &1["stack"]), else: wanted

            # A fox adds its after it (VMC-043i). What a panda sneezes out
            # its table draws.
            wanted =
              wanted
              |> Enum.reject(&(&1["item"] == "minecraft:slime_ball"))
              |> Enum.sort_by(&(&1["orb"] == nil))

            unless length(made) == length(wanted),
              do:
                raise(
                  "#{c["name"]} tick #{tick}: births vanilla #{inspect(wanted)} ours #{inspect(made)}"
                )

            entries =
              Enum.zip(made, wanted)
              |> Enum.reduce(entries, fn
                {{:lead, at}, w}, entries ->
                  unless w["item"] == "minecraft:lead" and
                           Enum.map(Tuple.to_list(at), hex) == w["position"],
                         do:
                           raise(
                             "#{c["name"]} tick #{tick}: lead vanilla #{inspect(w)} ours #{inspect(at)}"
                           )

                  entries

                # What is in it the owner draws.
                {{:leave_gift, "minecraft:gameplay/cat_morning_gift", at}, w}, entries ->
                  unless w["item"] != nil and Enum.map(Tuple.to_list(at), hex) == w["position"],
                    do:
                      raise(
                        "#{c["name"]} tick #{tick}: gift vanilla #{inspect(w)} ours #{inspect(at)}"
                      )

                  entries

                # What a fox or a panda lets go (VMC-043i).
                {{:throw, stack, at, _, _}, w}, entries ->
                  ours = {Valimc.Protocol.ItemTypes.item(stack.item_id)["name"], stack.count}

                  unless ours == {w["item"], w["count"]} and
                           Enum.map(Tuple.to_list(at), hex) == w["position"],
                         do:
                           raise(
                             "#{c["name"]} tick #{tick}: item vanilla #{inspect(w)} ours #{inspect({ours, at})}"
                           )

                  entries

                {{:orb, value, at}, w}, entries ->
                  unless value == w["orb"] and Enum.map(Tuple.to_list(at), hex) == w["position"],
                    do:
                      raise(
                        "#{c["name"]} tick #{tick}: orb vanilla #{inspect(w)} ours #{inspect({value, at})}"
                      )

                  entries

                # A skeleton trap's lightning.
                {{:bolt, at}, w}, entries ->
                  unless w["other"] == "minecraft:lightning_bolt" and
                           Enum.map(Tuple.to_list(at), hex) == w["position"],
                         do:
                           raise(
                             "#{c["name"]} tick #{tick}: bolt vanilla #{inspect(w)} ours #{inspect(at)}"
                           )

                  entries

                # A llama's spit; how it flies off has a random of its own.
                {{:projectile, "minecraft:llama_spit", at, _, _}, w}, entries ->
                  unless w["other"] == "minecraft:llama_spit" and
                           Enum.map(Tuple.to_list(at), hex) == w["position"],
                         do:
                           raise(
                             "#{c["name"]} tick #{tick}: spit vanilla #{inspect(w)} ours #{inspect(at)}"
                           )

                  entries

                # A pup or foal made whole: its owner's, with their wolves'
                # health, or with what it took after its parents; or what a
                # skeleton trap called, its horses pushed apart.
                {{:summon, record, _}, w}, entries ->
                  {:ok, pup} = Body.restore(record)
                  bare = w["data"] == %{}
                  gear = for slot <- [:mainhand, :head], do: pup.mob.equipment[slot]
                  shield = Map.get(record.mob.living, :shield, 0)

                  {got, want} =
                    {{if(bare, do: %{}, else: our_data.(pup)),
                      Enum.map(gear, &EquineRecords.held/1), shield,
                      Enum.map(Tuple.to_list(pup.velocity), hex)},
                     {w["data"], w["gear"], w["shield"], w["velocity"]}}

                  unless got == want and pup.type == w["type"] and
                           pup.mob.living.health.value == born_health.(w) and
                           Enum.map([record.x, record.y, record.z], hex) == w["position"],
                         do:
                           raise(
                             "#{c["name"]} tick #{tick}: pup vanilla #{inspect(w)} ours #{inspect(record)}"
                           )

                  # What a trap called ends its scene.
                  if bare,
                    do: entries,
                    else:
                      entries ++
                        [
                          to_native.(
                            entry.(
                              w["id"],
                              w["type"],
                              w["id"],
                              {record.x, record.y, record.z},
                              {float.(w["yaw"]), float.(w["head"]), float.(w["body"])},
                              w["seed"],
                              Map.merge(w["data"], %{
                                "sound_variant" => Map.get(pup.data, :sound_variant),
                                "health" => born_health.(w)
                              }),
                              false
                            )
                          )
                        ]

                {{:offspring, type, data, at}, w}, entries ->
                  {:ok, child} = Body.new(type)
                  ours = our_data.(%{child | data: data}) |> inherited.()
                  theirs = w["data"] |> Map.drop(["egg_time"]) |> inherited.()

                  unless type == w["type"] and Map.drop(ours, ["egg_time"]) == theirs and
                           Enum.map(Tuple.to_list(at), hex) == w["position"],
                         do:
                           raise(
                             "#{c["name"]} tick #{tick}: child vanilla #{inspect(w)} ours #{inspect({type, ours, at})}"
                           )

                  # The child's own draws (a chick's egg time) are the oracle's.
                  entries ++
                    [
                      to_native.(
                        entry.(
                          w["id"],
                          type,
                          w["id"],
                          at,
                          {float.(w["yaw"]), float.(w["head"]), float.(w["body"])},
                          w["seed"],
                          Map.merge(Map.new(data, fn {k, v} -> {to_string(k), v} end), w["data"]),
                          false
                        )
                      )
                    ]
              end)

            # The view packs again only after an animal ate a block.
            view =
              if edits == [],
                do: kernel_view,
                else: {:scene, Valimc.Native.physics_scene(packed.(scene, flies))}

            {entries, {scene, view}, level, items, count + Enum.sum(checks)}
          end
        )

      if last do
        ours =
          for {id, _} <- entries, stack <- RiddenRecords.spilled(native.ref, id) do
            EquineRecords.held(stack)
          end

        theirs = for b <- born_by_tick[last["tick"]] || [], do: b["stack"]

        unless ours == theirs,
          do:
            raise(
              "#{c["name"]}: what they carried vanilla #{inspect(theirs)} ours #{inspect(ours)}"
            )
      end

      count
  end

# Breedings on their own (`mob_oracle_ai_breed`): the child's data, the orb,
# the parents after, and the parent's and the level's randoms. The oracle
# seeded the randoms directly: their states are the seeds.
bred =
  for {b, n} <- Enum.with_index(fixtures["breeding"]), reduce: 0 do
    count ->
      type = b["type"]
      {:ok, body} = Body.new(type)

      record = fn type, data, uuid, x ->
        {:ok, body} = Body.new(type)
        body = put_data.(body, data)
        body = %{body | mob: %{body.mob | ai: %{random: b["seed"]}}}
        Store.body_record(body, uuid, {x, 64.0, 0.5})
      end

      {parent, partner, child, whole, orb, seed, level_seed} =
        Native.mob_oracle_ai_breed(
          record.(type, b["parent"], <<1::128>>, 0.5),
          record.(b["partner_type"], b["partner"], <<2::128>>, 1.5),
          b["level_seed"]
        )

      # A child made whole may be of another type (a mule) and has its own
      # attributes.
      born = if whole, do: elem(Body.restore(whole), 1), else: %{body | data: child}

      parted = fn record ->
        {:ok, body} = Body.restore(record)
        our_data.(body)
      end

      got = %{
        child_type: born.type,
        child: Map.drop(our_data.(born), ["egg_time"]) |> inherited.(),
        child_sounds: if(TameRecords.type?(type), do: Map.get(child, :sound_variant)),
        orb: orb,
        parent: parted.(parent),
        partner: parted.(partner),
        seed: seed,
        level_seed: level_seed
      }

      want = %{
        child_type: b["child_type"],
        child: Map.drop(b["child"], ["egg_time"]) |> inherited.(),
        child_sounds: b["child_sounds"],
        orb: b["orb"],
        parent: b["parent_after"],
        partner: b["partner_after"],
        seed: b["seed_after"],
        level_seed: b["level_seed_after"]
      }

      differ = for {k, v} <- want, got[k] != v, do: {k, v, got[k]}

      unless differ == [],
        do: raise("breeding #{n} (#{type}): #{inspect(differ)}")

      count + 1
  end

IO.puts("PASS: #{bred} breedings equal vanilla's (children, orbs, parents, randoms)")

# `finalizeSpawn` of fresh animals by biome (`mob_oracle_ai_spawn`): their
# variants, sound variants, colours and types, the follow range bonus,
# handedness and both randoms.
loot = Valimc.Blocks.Loot.registry()

spawned =
  for {c, n} <- Enum.with_index(fixtures["spawns"]), reduce: 0 do
    count ->
      type = c["type"]
      biome = c["biome"]
      {:ok, body} = Body.spawned(type, :natural)
      body = %{body | mob: %{body.mob | ai: %{random: JavaRandom.new(c["mob_seed"])}}}

      scene = %{
        random: JavaRandom.new(c["level_seed"]),
        difficulty: :normal,
        local: nil,
        biome: biome,
        halloween: false,
        blocks: [],
        air: air,
        mobs: []
      }

      {record, _, _, _, _, level_seed, nil} =
        Native.mob_oracle_ai_spawn(
          Store.body_record(body, <<1::128>>, {0.5, 64.0, 0.5}),
          scene,
          loot,
          nil
        )

      {:ok, made} = Body.restore(record)

      bonus =
        case get_in(made.mob.attributes, ["minecraft:follow_range", :modifiers]) do
          [{_, amount, _}] -> hex.(amount)
          _ -> nil
        end

      got = %{
        data: Map.drop(our_data.(made), ["egg_time", "jumping"]),
        sound_variant: Map.get(made.data, :sound_variant),
        follow_bonus: bonus,
        left_handed: made.mob.left_handed,
        level_seed: level_seed,
        mob_seed: made.mob.ai.random
      }

      want = %{
        data: Map.drop(c["data"], ["egg_time", "jumping"]),
        sound_variant: c["sound_variant"],
        follow_bonus: c["follow_bonus"],
        left_handed: c["left_handed"],
        level_seed: c["level_seed_after"],
        mob_seed: c["mob_seed_after"]
      }

      differ = for {k, v} <- want, got[k] != v, do: {k, v, got[k]}
      unless differ == [], do: raise("spawn #{n} (#{type} in #{biome}): #{inspect(differ)}")
      count + 1
  end

IO.puts("PASS: #{spawned} spawns equal vanilla's (variants, colours, types, bonus, randoms)")

# The animals' loot tables with the same animal, seed and origin: deaths,
# shearing and laying (`Valimc.Blocks.Loot.entity_drops/4` reading the
# animal's properties, `mob_section_properties`).
section = Native.mob_section_oracle_new()

dropped =
  for {c, n} <- Enum.with_index(fixtures["drops"]), reduce: 0 do
    count ->
      {:ok, body} = Body.new(c["type"])
      body = put_data.(body, c["data"])
      {x, y, z} = vector.(c["position"])
      id = n + 1
      record = Store.body_record(body, <<id::128>>, {x, y, z})
      {:ok, _} = Native.mob_section_insert(section, [{id, record}], false)

      stacks =
        case Valimc.Blocks.Loot.entity_drops(c["table"], c["seed"], {x, y, z}, %{
               on_fire: c["on_fire"],
               properties: Native.mob_section_properties(section, id)
             }) do
          {:ok, stacks} -> stacks
          # A wolf's table has nothing in it.
          {:error, :unknown_loot_table} -> []
        end

      got = for s <- stacks, do: {Valimc.Protocol.ItemTypes.item(s.item_id)["name"], s.count}
      want = for i <- c["items"], do: {i["id"], i["count"] || 1}

      unless got == want,
        do:
          raise(
            "drops #{n} (#{c["table"]}, #{inspect(c["data"])}): vanilla #{inspect(want)} ours #{inspect(got)}"
          )

      count + 1
  end

IO.puts("PASS: #{dropped} drops equal vanilla's (deaths, shearing, laying)")

IO.puts(
  "PASS: #{checked} animal ticks of #{length(cases)} scenes equal vanilla's (goals, rotations, randoms, age, love, wool, hops, sounds, events, grazing, births, leads, owners)"
)
