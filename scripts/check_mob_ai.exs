# Vanilla mobs ticking with their own goals and brains (MobAiOracle cases)
# against the owner's mob tick (VMC-041a): each scene's blocks as a supplied
# view, the same players standing still, the same items lying, the same
# hits between ticks, the mobs' (and their brains' and the level's) randoms
# seeded alike, and vanilla's path search over the same view (VMC-041b).
# Every tick, each mob's position, rotations (yaw, head, body, pitch),
# random seed, running goals and target goals, target, arms raised, path,
# hits on players and sounds must equal vanilla's; a brain's running
# behaviours, activity, off hand, admire time, the level random and items
# taken too; level events and the entities a mob adds (fireballs) too.
# An optional second argument is the least number of scenes (another
# family's oracle, VMC-043d's NetherMobOracle, has fewer).
#
# Every mob takes its turns in a native section (`MobTicks.native_steps/4`,
# VMC-081d), its mind seeded as the oracle seeds it (a brain's gates and
# sensors' countdowns, `mob_section_oracle_brain`), and the checks read its
# body, mind and brain from the section.
alias Valimc.Data.JavaRandom
alias Valimc.Entity.{Body, MobTicks, NativeMobs, Store}
alias Valimc.Living.DamageSource
alias Valimc.Native

{path, least} =
  case System.argv() do
    [path] -> {path, 9}
    [path, least] -> {path, String.to_integer(least)}
  end

Valimc.Entity.MobFacts.install!()
Valimc.Data.BlockFacts.install!()
{fixtures, :ok, ""} = :json.decode(File.read!(path), :ok, %{null: nil})
cases = fixtures["cases"]
unless length(cases) >= least, do: raise("Incomplete mob AI traces")

# A triage run may name its scenes (`VALIMC_CASES`, comma-separated).
cases =
  case System.get_env("VALIMC_CASES") do
    nil -> cases
    names -> Enum.filter(cases, &(&1["name"] in String.split(names, ",", trim: true)))
  end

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

Code.require_file("mob_cues.exs", __DIR__)

air = Valimc.Data.Blocks.default_state("air")
# What mobs read redstone power by (a sulfur cube, VMC-043m6).
Valimc.World.BlockRules.native()

# Sound ids the AI plays by name, and the farm animals' by their sound
# variants (VMC-043c).
sound_names =
  for file <- ~w(combat_facts ai_facts animal_facts),
      {n, id} <- :json.decode(File.read!("priv/registry/#{file}.json"))["sounds"],
      into: %{},
      do: {id, n}

# A scene as a supplied view: its blocks, and air around them as far as vanilla's
# mobs go.
view = fn blocks, flier, [reach_x, reach_y, reach_z] ->
  scene = Map.new(blocks, fn [x, y, z, s] -> {{x, y, z}, s} end)
  {xs, zs} = {Enum.map(blocks, &Enum.at(&1, 0)), Enum.map(blocks, &Enum.at(&1, 2))}
  {x0, x1} = {min(-16, Enum.min(xs) - 4), max(16, Enum.max(xs) + 4)}
  {z0, z1} = {min(-16, Enum.min(zs) - 4), max(16, Enum.max(zs) + 4)}
  ys = Enum.map(blocks, &Enum.at(&1, 1))
  {y0, y1} = {min(56, Enum.min(ys) - 4), max(80, Enum.max(ys) + 8)}
  # Wide enough for a flier's drift (a ghast's, VMC-043d).
  {x0, x1, z0, z1} = if flier, do: {x0 - 24, x1 + 24, z0 - 24, z1 + 24}, else: {x0, x1, z0, z1}
  {y0, y1} = if flier, do: {min(y0, 40), max(y1, 104)}, else: {y0, y1}
  wide = fn low, high, {least, most} -> {min(low, least - 4), max(high, most + 4)} end
  {{x0, x1}, {y0, y1}} = {wide.(x0, x1, reach_x), wide.(y0, y1, reach_y)}
  {z0, z1} = wide.(z0, z1, reach_z)

  packed =
    for x <- x0..x1, y <- y0..y1, z <- z0..z1, into: <<>> do
      <<x::signed-32, y::signed-32, z::signed-32, Map.get(scene, {x, y, z}, air)::16>>
    end

  # The kernel keeps the scene, so a tick does not decode it again.
  {scene, {:scene, Native.physics_scene(packed)}}
end

boat = fn at ->
  if at do
    boat = %Valimc.Entity.Body{type: "minecraft:oak_boat"}
    {width, height, _} = Valimc.Entity.Body.dimensions(boat)
    {vector.(at), width * 1.0, height * 1.0}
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
    yaw: if(p["yaw"], do: float.(p["yaw"]), else: 0.0),
    pitch: if(p["pitch"], do: float.(p["pitch"]), else: 0.0),
    eye: Valimc.Data.Float32.round(1.62),
    width: Valimc.Data.Float32.round(0.6),
    height: Valimc.Data.Float32.round(1.8),
    mode: mode,
    invulnerable: mode == :creative,
    alive: true,
    crouching: false,
    # How fast it walks into a sulfur cube (VMC-043m6).
    movement: if(p["movement"], do: vector.(p["movement"]), else: {0.0, 0.0, 0.0}),
    # The boat it sits in, which pushes one.
    mount: boat.(p["boat"]),
    drives: nil,
    riding: p["boat"] != nil,
    swimming: p["swimming"] == true,
    # What scares an armadillo (VMC-043k1).
    rushing: p["sprinting"] == true,
    invisible: false,
    armor_cover: 0.0,
    equipment: %{
      mainhand: p["mainhand"] && Valimc.Protocol.ItemTypes.id(p["mainhand"]),
      offhand: nil,
      head: p["head"] && Valimc.Protocol.ItemTypes.id(p["head"])
    }
  }
end

# The goals and target goals each type registers, in order, by their
# vanilla names (MobAiOracle's facts).
registered =
  for {type, m} <- :json.decode(File.read!("priv/registry/ai_facts.json"))["mobs"],
      into: %{},
      do:
        {type,
         %{
           goals: Enum.map(m["goals"], &Enum.at(&1, 1)),
           targets: Enum.map(m["targets"], &Enum.at(&1, 1))
         }}

# A mind's running goals by registration index: a goal its native module
# names by the vanilla goal registered there, a skeleton's weapon goal by
# the vanilla goal it stands for.
goal_names = fn body, which ->
  names = registered[body.type][which]

  for {i, name} <- Map.fetch!(body.mob.ai, which) do
    if String.starts_with?(name, "Valimc."), do: Enum.at(names, i), else: name
  end
end

offhand = fn
  nil -> nil
  stack -> stack.item_id
end

admiring = fn mind ->
  case mind.brain.memories do
    %{admiring_item: {_, ttl}} -> ttl
    _ -> -1
  end
end

# An entity a mob added, as the oracle records it: a projectile with its
# rotation, a thrown item with its stack.
zero = Enum.map([0.0, 0.0, 0.0], hex)

# Where a mob that became another stands: a tadpole's frog, taller, a little
# lower (`fudgePositionAfterSizeChange`; ours moves as its spawn finishes, on
# its first tick).
converted_at = fn
  "minecraft:tadpole", {x, y, z} ->
    <<height::float-32>> = <<0.3::float-32>>
    {x, y + height / 2.0 - 0.25, z}

  _type, at ->
    at
end

added = fn
  # A wither's skull, blue or not (VMC-045b2a).
  {:projectile, type, at, velocity, {yaw, pitch}, %{dangerous: dangerous}} ->
    [
      type,
      Enum.map(Tuple.to_list(at), hex),
      Enum.map(Tuple.to_list(velocity), hex),
      bits.(yaw),
      bits.(pitch),
      dangerous
    ]

  {:projectile, type, at, velocity, {yaw, pitch}} ->
    [
      type,
      Enum.map(Tuple.to_list(at), hex),
      Enum.map(Tuple.to_list(velocity), hex),
      bits.(yaw),
      bits.(pitch)
    ]

  # (A goat's horn can be picked up at once: its delay of 0.)
  thrown when elem(thrown, 0) == :throw ->
    [stack, at, velocity | _] = thrown |> Tuple.to_list() |> tl()

    [
      "minecraft:item",
      Enum.map(Tuple.to_list(at), hex),
      Enum.map(Tuple.to_list(velocity), hex),
      Valimc.Protocol.ItemTypes.item(stack.item_id)["name"],
      stack.count
    ] ++
      case Valimc.Protocol.Instruments.of(stack) do
        # A goat's horn (VMC-043k2).
        nil -> []
        instrument -> [instrument.name]
      end

  # An armadillo's scute (VMC-043k1), a sniffer's seed or egg (VMC-043l1),
  # launched by its own unseeded random.
  {:shed, stack, at} ->
    [
      "minecraft:item",
      Enum.map(Tuple.to_list(at), hex),
      Valimc.Protocol.ItemTypes.item(stack.item_id)["name"],
      stack.count
    ]

  # A sniffer's seed, either kind.
  {:dug, at} ->
    ["minecraft:item", Enum.map(Tuple.to_list(at), hex), "minecraft:torchflower_seeds", 1]

  # A shulker's bullet (at its box's centre, still) or offspring (VMC-043e).
  {:shoot_bullet, at, _, _} ->
    ["minecraft:shulker_bullet", Enum.map(Tuple.to_list(at), hex), zero, 0, 0]

  {:spawn_mob, type, at, _} ->
    [type, Enum.map(Tuple.to_list(at), hex), zero, 0, 0]

  # Fangs an evoker conjured and the vexes it summoned (VMC-044d3), with
  # their warmup, and a vex's owner, bound spot, life and sword.
  {:fang, at, yaw, warmup} ->
    ["minecraft:evoker_fangs", Enum.map(Tuple.to_list(at), hex), bits.(yaw), warmup]

  # A goat's child, by its age, voice and first cooldowns (VMC-043k2).
  {:summon, %{type: "minecraft:goat"} = record, _uuid} ->
    {:ok, kid} = Body.restore(record)
    {jump, _} = kid.mob.ai.memories.long_jump_cooling_down
    {ram, _} = kid.mob.ai.memories.ram_cooldown_ticks

    [
      "minecraft:goat",
      Enum.map([record.x, record.y, record.z], hex),
      [kid.data.age, kid.data.screaming, jump, ram]
    ]

  # A hoglin's child, by its age and whether it stays (VMC-043n1).
  {:summon, %{type: "minecraft:hoglin"} = record, _uuid} ->
    {:ok, child} = Body.restore(record)

    [
      "minecraft:hoglin",
      Enum.map([record.x, record.y, record.z], hex),
      [child.data.age, child.mob.persistent]
    ]

  {:summon, record, _uuid} ->
    {:ok, vex} = Body.restore(record)
    <<owner::64, _::64>> = vex.data.owner

    [
      vex.type,
      Enum.map([record.x, record.y, record.z], hex),
      bits.(vex.yaw),
      vex.data.life_ticks,
      vex.data.bound_pos && Tuple.to_list(vex.data.bound_pos),
      owner,
      vex.mob.equipment[:mainhand] &&
        Valimc.Protocol.ItemTypes.item(vex.mob.equipment[:mainhand].item_id)["name"]
    ]

  _ ->
    nil
end

sound_name = fn
  id when is_integer(id) -> sound_names[id]
  name -> name
end

# The sounds a mob made: at itself, or where it was (a shulker's teleport).
sound_of = fn
  {:sound, name, _, volume, pitch, _} -> [{name, volume, pitch}]
  {:sound_at, name, _, _, volume, pitch} -> [{name, volume, pitch}]
  {:sound_block, name, _, volume, pitch, _} -> [{name, volume, pitch}]
  _ -> []
end

# A cube's `setSize(size, true)`: maximum health its square (a sulfur cube's
# four times its size), movement speed `0.2F + 0.1F * size`, attack damage its
# size (none of a sulfur cube) and a magma cube's armour thrice it, full health.
set_size = fn body, size ->
  f = &Valimc.Data.Float32.round/1
  size = max(1, min(size, 127))

  health = if body.type == "minecraft:sulfur_cube", do: 4, else: size

  bases =
    [
      {"minecraft:max_health", health * size * 1.0},
      {"minecraft:movement_speed", f.(f.(0.2) + f.(f.(0.1) * size))}
    ] ++
      case body.type do
        "minecraft:sulfur_cube" ->
          []

        "minecraft:magma_cube" ->
          [{"minecraft:attack_damage", size * 1.0}, {"minecraft:armor", size * 3.0}]

        _ ->
          [{"minecraft:attack_damage", size * 1.0}]
      end

  attributes =
    Enum.reduce(bases, body.mob.attributes, fn {name, base}, attributes ->
      entry = Map.get(attributes, name, %{base: nil, modifiers: []})
      Map.put(attributes, name, %{entry | base: base})
    end)

  mob = %{body.mob | attributes: attributes}
  max = Valimc.Entity.Mob.value(body.type, mob, "minecraft:max_health")
  health = %{mob.living.health | maximum: max, value: min(mob.living.health.value, max)}
  {:ok, health} = Valimc.Living.Health.set(health, max)
  %{body | mob: %{mob | living: %{mob.living | health: health}}, data: %{body.data | size: size}}
end

# A zombie's `setBaby(true)`: the flag and the baby speed modifier.
set_baby = fn body ->
  entry = Map.get(body.mob.attributes, "minecraft:movement_speed", %{base: nil, modifiers: []})

  modifiers =
    Enum.reject(entry.modifiers, &(elem(&1, 0) == "minecraft:baby")) ++
      [{"minecraft:baby", 0.5, 1}]

  attributes =
    Map.put(body.mob.attributes, "minecraft:movement_speed", %{entry | modifiers: modifiers})

  %{body | data: Map.put(body.data, :baby, true), mob: %{body.mob | attributes: attributes}}
end

# A mob as the oracle set it up (VMC-043d): a weapon in hand, a baby (with
# its speed modifier, as `setBaby` adds it).
setup = fn body, m ->
  body = if m["no_ai"] == true, do: %{body | mob: %{body.mob | no_ai: true}}, else: body

  body =
    if boots = m["feet"],
      do: put_in(body.mob.equipment[:feet], Valimc.Protocol.ItemStack.new(boots)),
      else: body

  # An effect it has (VMC-110e).
  body =
    case m["effect"] && String.split(m["effect"], "*") do
      nil ->
        body

      [name, ticks, amplifier] ->
        rung = {String.to_integer(ticks), String.to_integer(amplifier), false, true, true}
        id = Valimc.Data.EffectTypes.id(name)
        update_in(body.mob.living.effects, &Map.put(&1, id, [rung]))
    end

  # A rider saved on its vehicle (VMC-044e4), by the vehicle's id as its
  # uuid: the section links them when both are in.
  body =
    case m["vehicle"] do
      nil -> body
      vehicle -> %{body | mob: %{body.mob | vehicle: <<vehicle::64, 0::64>>}}
    end

  body =
    case m["mainhand"] do
      nil ->
        body

      item ->
        stack = Valimc.Protocol.ItemStack.new(item)

        # Enchanted at level one (VMC-044d2: a multishot crossbow).
        stack =
          case m["enchantment"] do
            nil -> stack
            name -> put_in(stack.components["minecraft:enchantments"], %{name => 1})
          end

        %{body | mob: %{body.mob | equipment: Map.put(body.mob.equipment, :mainhand, stack)}}
    end

  body =
    case m["size"] do
      nil ->
        body

      size ->
        set_size.(body, size)
    end

  body = if m["name"], do: %{body | custom_name: m["name"]}, else: body

  # A baby hoglin is an ageable mob's: its age, a baby's attack damage.
  body =
    if m["baby"] == true and m["type"] in ["minecraft:hoglin", "minecraft:zoglin"] do
      attributes =
        Map.put(body.mob.attributes, "minecraft:attack_damage", %{base: 0.5, modifiers: []})

      young = if m["type"] == "minecraft:hoglin", do: %{age: -24_000}, else: %{baby: true}
      data = Map.merge(body.data, young)
      %{body | data: data, mob: %{body.mob | attributes: attributes}}
    else
      body
    end

  # A snifflet's age (VMC-043l1).
  if m["baby"] == true and m["type"] == "minecraft:sniffer" do
    %{body | data: %{body.data | age: -48_000}}
  else
    if m["baby"] == true and
         m["type"] in ~w(minecraft:dolphin minecraft:squid minecraft:glow_squid minecraft:armadillo
                        minecraft:goat minecraft:bee minecraft:turtle) do
      %{body | data: %{body.data | age: -24_000}}
    else
      if m["baby"] == true and m["type"] not in ["minecraft:hoglin", "minecraft:zoglin"] do
        speed = %{base: nil, modifiers: [{"minecraft:baby", Valimc.Data.Float32.round(0.2), 1}]}
        attributes = Map.put(body.mob.attributes, "minecraft:movement_speed", speed)
        %{body | data: %{body.data | baby: true}, mob: %{body.mob | attributes: attributes}}
      else
        body
      end
    end
  end
end

# A family's own state its mind keeps (`mob_section_oracle_mind`'s `own`),
# with a fresh one's fields where it kept none.
own = fn mind, key, fresh ->
  case mind.own do
    %{^key => _} = own -> own
    _ -> fresh
  end
end

# A raider's patrol (VMC-044d1), as the oracle reports it.
patrol = fn data ->
  %{
    "patrol_target" => data.patrol_target && Tuple.to_list(data.patrol_target),
    "patrol_leader" => data.patrol_leader,
    "patrolling" => data.patrolling
  }
end

# What a copper golem holds and the chests it remembers (VMC-043m3).
held = fn
  nil -> nil
  %{item_id: id, count: n} -> "#{n} #{Valimc.Protocol.ItemTypes.item(id)["name"]}"
end

places = fn mob, memory ->
  case mob.ai.brain.memories[memory] do
    {places, _} ->
      places
      # In vanilla's order of positions.
      |> Enum.map(&elem(&1, 1))
      |> Enum.sort_by(fn {x, y, z} -> {y, z, x} end)
      |> Enum.map(&Tuple.to_list/1)

    nil ->
      []
  end
end

# A scene's chests as their owner keeps them, and its part for the golems at
# them: what it tells each before the tick (`Section.Couriers.views/1`) and
# what they carried and hold open after it.
alias Valimc.World.Section.Couriers

chest_cells = fn cell, read -> Valimc.Blocks.Chest.positions(read.(cell), cell, read) end

chest_at = fn cells ->
  stocks = Process.get(:stocks)

  case cells do
    [cell] -> stocks[cell]
    [_, _] -> elem(Valimc.World.Containers.chest_view(cells, &stocks[&1]), 1)
  end
end

courier_views = fn entries, read ->
  golems = Process.get(:golem_chests)

  for {id, %{entity: %{uuid: uuid}, body: body}} <- entries, {cell, _} <- [golems[id]] do
    cells = chest_cells.(cell, read)
    hand = Valimc.Entity.NativeBody.equipment(body)[:mainhand]
    {filled, takes, fits} = Couriers.seen(chest_at.(cells), hand)
    open = Enum.count(golems, fn {other, {_, open}} -> other != id and cell in open end)
    {uuid, cell, filled, takes, fits, open, false}
  end
end

courier_visits = fn steps, native, read ->
  steps =
    for step <- steps do
      Enum.reduce(step.effects, step, fn
        {:carry, cell, take}, step ->
          cells = chest_cells.(cell, read)
          chest = chest_at.(cells)

          {next, moved} =
            if take,
              do: Couriers.take(chest),
              else: Couriers.put(chest, Valimc.Entity.NativeBody.equipment(step.body)[:mainhand])

          parts =
            case cells do
              [cell] -> [{cell, next.slots}]
              _ -> Valimc.World.Containers.chest_parts(next)
            end

          stocks =
            for {cell, slots} <- parts, reduce: Process.get(:stocks) do
              stocks -> put_in(stocks[cell].slots, slots)
            end

          Process.put(:stocks, stocks)

          patch =
            if moved,
              do: %{mob: %{equipment: %{mainhand: moved}, drop_chances: %{mainhand: 2.0}}},
              else: %{clear: [:mainhand]}

          {:ok, {_, _, {_, row}}} = Native.mob_section_patch(native.ref, step.id, patch)
          %{step | body: Valimc.Entity.NativeBody.merge(row, step.body)}

        _, step ->
          step
      end)
    end

  Process.put(
    :golem_chests,
    for(
      step <- steps,
      {:chest, cell, open} <- step.effects,
      into: %{},
      do: {step.id, {cell, if(open, do: chest_cells.(cell, read), else: [])}}
    )
  )

  steps
end

# What the oracle reports of the chests beside a golem's own data.
courier_data = fn
  %{"held" => _} = data, id ->
    opened =
      case Process.get(:golem_chests)[id] do
        {cell, [_ | _]} -> Tuple.to_list(cell)
        _ -> nil
      end

    stocks =
      for {cell, chest} <- Process.get(:stocks) do
        slots =
          for {stack, i} <- Enum.with_index(Tuple.to_list(chest.slots)),
              stack != nil,
              do: [i, Valimc.Protocol.ItemTypes.item(stack.item_id)["name"], stack.count]

        {Tuple.to_list(cell), slots}
      end

    Map.merge(data, %{"opened" => opened, "chests" => Map.new(stocks)})

  data, _ ->
    data
end

# What a family's mob keeps of its own (VMC-043e), as the oracle reports it.
kind_data = fn
  %{type: "minecraft:vindicator", data: data} ->
    Map.put(patrol.(data), "johnny", data.johnny)

  # A pillager's crossbow (VMC-044d2): charging, and how many it has loaded.
  %{type: "minecraft:pillager", data: data} = body ->
    loaded =
      case body.mob.equipment[:mainhand] do
        %{components: %{"minecraft:charged_projectiles" => list}} -> length(list)
        _ -> 0
      end

    Map.merge(patrol.(data), %{"charging" => data.charging_crossbow, "charged" => loaded})

  # A ravager's attack, stun and roar ticks (VMC-044d5).
  %{type: "minecraft:ravager", data: data} ->
    Map.merge(patrol.(data), %{
      "attackTick" => data.attack_tick,
      "stunnedTick" => data.stun_tick,
      "roarTick" => data.roar_tick
    })

  # An evoker's or illusioner's spell (VMC-044d3, VMC-043n3).
  %{type: type, data: data} when type in ~w(minecraft:evoker minecraft:illusioner) ->
    Map.merge(patrol.(data), %{"spell" => data.spell, "spell_ticks" => data.spell_ticks})

  %{type: type, data: data}
  when type in ~w(minecraft:vindicator minecraft:pillager minecraft:witch) ->
    patrol.(data)

  # A vex's owner, bound spot, life and charge (VMC-044d4).
  %{type: "minecraft:vex", data: data} ->
    %{
      "owner" =>
        case data.owner do
          <<owner::64, _::64>> -> owner
          nil -> -1
        end,
      "bound" => data.bound_pos && Tuple.to_list(data.bound_pos),
      "life" => data.life_ticks || -1,
      "charging" => data.charging
    }

  # A sheep's colour (an evoker's wololo).
  %{type: "minecraft:sheep", data: data} ->
    %{"color" => data.color}

  %{type: "minecraft:shulker", data: data, mob: mob} ->
    %{
      "attach_face" => data.attach_face,
      "peek" => data.peek,
      "peek_amount" => bits.(data.peek_amount),
      "armor" => hex.(Valimc.Entity.Mob.value("minecraft:shulker", mob, "minecraft:armor"))
    }

  %{type: "minecraft:copper_golem", data: data, mob: mob} ->
    rest = mob.ai.brain.memories[:transport_items_cooldown_ticks]

    %{
      "weather" => data.weather,
      "next_weather" => data.next_weather,
      "rest" => if(rest, do: elem(rest, 0), else: -1),
      "state" => data.state,
      "held" => held.(mob.equipment[:mainhand]),
      "visited_block_positions" => places.(mob, :visited_block_positions),
      "unreachable_transport_block_positions" =>
        places.(mob, :unreachable_transport_block_positions)
    }

  %{type: "minecraft:endermite", data: data} ->
    %{"life" => data.life}

  %{type: "minecraft:hoglin", data: data} ->
    %{"age" => data.age}

  %{type: "minecraft:strider", data: data} ->
    %{"suffocating" => data.suffocating}

  %{type: type, data: data, mob: mob} when type in ~w(minecraft:magma_cube minecraft:slime) ->
    %{
      "size" => data.size,
      "was_on_ground" => data.was_on_ground,
      "jump_delay" => own.(mob.ai, :jump_delay, %{jump_delay: 0}).jump_delay
    }

  %{type: "minecraft:sulfur_cube", data: data, mob: mob} ->
    block = mob.equipment[:body]

    %{
      "size" => data.size,
      "was_on_ground" => data.was_on_ground,
      "jump_delay" => own.(mob.ai, :jump_delay, %{jump_delay: 0}).jump_delay,
      "block" => block && Valimc.Protocol.ItemTypes.item(block.item_id)["name"],
      "age" => data.age,
      "forced_age" => data.forced_age,
      "pickup_timer" => data.pickup_timer,
      "push_wait" => data.push_wait,
      "fuse" => data.fuse,
      "max_fuse" => data.max_fuse,
      "invulnerable" => data.invulnerable,
      "fall" => hex.(mob.motion.fall_distance)
    }

  %{type: type, data: data, mob: mob} = body
  when type in ~w(minecraft:cod minecraft:salmon minecraft:tropical_fish minecraft:pufferfish
                  minecraft:tadpole) ->
    fish = %{
      "from_bucket" => data.from_bucket,
      "move_dist" => bits.(mob.motion.move_dist),
      "next_step" => bits.(mob.motion.next_step)
    }

    fish =
      if type in ~w(minecraft:cod minecraft:salmon minecraft:tropical_fish) do
        school = own.(mob.ai, :school, %{leader: nil, school: 1})

        Map.merge(fish, %{
          "leader" =>
            if(school.leader,
              do: :binary.decode_unsigned(binary_part(school.leader, 0, 8)),
              else: -1
            ),
          "school" => school.school
        })
      else
        fish
      end

    case type do
      "minecraft:salmon" ->
        Map.put(fish, "size", data.size)

      "minecraft:tropical_fish" ->
        Map.put(fish, "variant", data.variant)

      "minecraft:tadpole" ->
        Map.merge(fish, %{"age" => data.age, "age_locked" => data.age_locked})

      "minecraft:pufferfish" ->
        c = own.(mob.ai, :inflate, %{inflate: 0, deflate: 0})
        Map.merge(fish, %{"puff" => data.puff, "inflate" => c.inflate, "deflate" => c.deflate})

      _ ->
        _ = body
        fish
    end

  %{type: type, data: data, mob: mob} when type in ~w(minecraft:squid minecraft:glow_squid) ->
    # A squid's state is made with its mind (`mob_section_oracle_tentacle`).
    o = Map.fetch!(mob.ai, :own)

    squid = %{
      "tentacle" => bits.(o.tentacle),
      "tentacle_speed" => bits.(o.tentacle_speed),
      "rotate_speed" => bits.(o.rotate_speed),
      "x_rot" => bits.(o.x_rot),
      "z_rot" => bits.(o.z_rot),
      "movement" => Enum.map(Tuple.to_list(o.movement), hex),
      "age" => data.age
    }

    if type == "minecraft:glow_squid", do: Map.put(squid, "dark", data.dark), else: squid

  %{type: "minecraft:dolphin", data: data, mob: mob} ->
    held = mob.equipment[:mainhand]

    %{
      "age" => data.age,
      "got_fish" => data.got_fish,
      "treasure" => data.treasure && Tuple.to_list(data.treasure),
      "moistness" => data.moistness,
      "air" => mob.living.air_supply,
      "mainhand" => held && Valimc.Protocol.ItemTypes.item(held.item_id)["name"]
    }

  %{type: "minecraft:axolotl", data: data, mob: mob} ->
    ttl = fn name ->
      case mob.ai.brain.memories do
        %{^name => {value, :never}} -> value
        %{^name => {_, ttl}} -> ttl
        _ -> -1
      end
    end

    %{
      "playing_dead" => data.playing_dead,
      "air" => mob.living.air_supply,
      "play_dead" => ttl.(:play_dead_ticks),
      "hunting_cooldown" => ttl.(:has_hunting_cooldown),
      "attack_target" =>
        case mob.ai.brain.memories[:attack_target] do
          {{:mob, <<n::64, _::64>>}, _} -> n
          {{:player, <<_::64, n::64>>}, _} -> n
          _ -> nil
        end
    }

  %{type: "minecraft:armadillo", data: data, mob: mob} ->
    danger =
      case mob.ai.brain.memories[:danger_detected_recently] do
        {_, ttl} -> ttl
        nil -> -1
      end

    %{
      "state" => data.state,
      "scute_time" => data.scute_time,
      "danger" => danger,
      "age" => data.age,
      "in_love" => data.in_love
    }

  %{type: "minecraft:goat", data: data, mob: mob} ->
    memory = fn name, absent ->
      case mob.ai.brain.memories[name] do
        {value, _} -> value
        nil -> absent
      end
    end

    %{
      "screaming" => data.screaming,
      "left_horn" => data.left_horn,
      "right_horn" => data.right_horn,
      "jump_cooldown" => memory.(:long_jump_cooling_down, -1),
      "ram_cooldown" => memory.(:ram_cooldown_ticks, -1),
      "mid_jump" => memory.(:long_jump_mid_jump, false) != false,
      "ram_target" =>
        case memory.(:ram_target, nil) do
          nil -> nil
          at -> Enum.map(Tuple.to_list(at), hex)
        end,
      "pose" => to_string(mob.ai.pose || :standing),
      "attack" =>
        hex.(Valimc.Entity.Mob.base("minecraft:goat", mob.attributes, "minecraft:attack_damage")),
      "age" => data.age,
      "in_love" => data.in_love
    }

  %{type: "minecraft:frog", data: data, mob: mob} ->
    memory = fn name, absent ->
      case mob.ai.brain.memories[name] do
        {value, _} -> value
        nil -> absent
      end
    end

    %{
      "variant" => data.variant,
      "jump_cooldown" => memory.(:long_jump_cooling_down, -1),
      "mid_jump" => memory.(:long_jump_mid_jump, false) != false,
      "wet" => memory.(:is_in_water, false) != false,
      "pregnant" => memory.(:is_pregnant, false) != false,
      "eats" =>
        case memory.(:attack_target, nil) do
          # (`getTarget`: none once it is eaten.)
          {:mob, <<n::64, _::64>>} -> if Process.get({:eaten, n}), do: -1, else: n
          nil -> -1
        end,
      "tongue" => data.tongue_target || -1,
      "unreachable" => length(memory.(:unreachable_tongue_targets, [])),
      "pose" => to_string(mob.ai.pose || :standing),
      "age" => data.age,
      "in_love" => data.in_love
    }

  # A sniffer's state and the places it dug (VMC-043l1).
  %{type: "minecraft:sniffer", data: data, mob: mob} ->
    memories = mob.ai.brain.memories

    %{
      "state" => data.state,
      "seed_at" => data.seed_at,
      "cooldown" =>
        case memories[:sniff_cooldown] do
          {_, ttl} -> ttl
          nil -> -1
        end,
      "dug" =>
        case memories[:sniffer_explored_positions] do
          {dug, _} -> for {_dimension, {x, y, z}} <- dug, do: [x, y, z]
          nil -> []
        end,
      "age" => data.age,
      "in_love" => data.in_love
    }

  # Whether a creaking may move, is awake, comes down, sways, and its heart (VMC-043m4).
  %{type: "minecraft:creaking", data: data} ->
    row =
      for key <- ~w(can_move active tearing_down sway)a,
          into: %{},
          do: {Atom.to_string(key), Map.fetch!(data, key)}

    if data.home, do: Map.put(row, "heart", Tuple.to_list(data.home)), else: row

  # A breeze's pose, its waits, where it leaps and whether it fights (VMC-043m5).
  %{type: "minecraft:breeze", mob: mob} ->
    memories = mob.ai.brain.memories

    timed = ~w(breeze_jump_cooldown breeze_jump_inhaling breeze_shoot breeze_shoot_charging
               breeze_shoot_recover breeze_shoot_cooldown)a

    %{
      "pose" =>
        if(mob.living.health.value > 0, do: to_string(mob.ai.pose || :standing), else: "dying"),
      "cooldowns" =>
        for(
          name <- timed,
          {_, ttl} <- [memories[name]],
          into: %{},
          do: {Atom.to_string(name), ttl}
        ),
      "jump_target" => with({{x, y, z}, _} <- memories[:breeze_jump_target], do: [x, y, z]),
      "fights" => is_map_key(memories, :attack_target),
      "health" => bits.(mob.living.health.value)
    }

  # What a bee saves (VMC-043j1).
  %{type: "minecraft:bee", data: data, mob: mob} ->
    cell = &(&1 && Tuple.to_list(&1))
    {[new_hive, new_flower, since_sting, under_water], given_up} = mob.ai.own

    %{
      "hive" => cell.(data.hive),
      "flower" => cell.(data.flower),
      "nectar" => data.nectar,
      "stung" => data.stung,
      "rolling" => data.rolling,
      "since_pollination" => data.since_pollination,
      "stay_out" => data.stay_out,
      "crops" => data.crops,
      "anger_end" => data.anger_end,
      "angry_at" =>
        case data.angry_at do
          nil -> nil
          <<id::64, 0::64>> -> "mob #{id}"
          <<1::64, n::64>> -> "player #{n}"
        end,
      "new_hive" => new_hive,
      "new_flower" => new_flower,
      "since_sting" => since_sting,
      "under_water" => under_water,
      "given_up" => given_up,
      "age" => data.age,
      "in_love" => data.in_love
    }

  # A wither's charge, heads and bar (VMC-045b2a).
  %{type: "minecraft:wither", data: data, mob: mob} ->
    {heads, next, idle, breaks_in, progress} =
      mob.ai.own || {[nil, nil, nil], [0, 0], [0, 0], 0, 1.0}

    %{
      "invul" => data.invul,
      "heads" =>
        Enum.map(heads, fn
          nil -> nil
          {:mob, <<id::64, 0::64>>} -> "mob #{id}"
          {:player, <<1::64, n::64>>} -> "player #{n}"
        end),
      "next" => next,
      "idle" => idle,
      "breaks_in" => breaks_in,
      "progress" => bits.(progress),
      "health" => bits.(mob.living.health.value)
    }

  # What an allay likes, carries and waits for (VMC-043l2).
  %{type: "minecraft:allay", data: data, mob: mob} ->
    cell = fn
      {x, y, z} -> [x, y, z]
      nil -> nil
    end

    waits = fn name ->
      case mob.ai.brain.memories[name] do
        {n, _} -> n
        nil -> -1
      end
    end

    %{
      "liked" => with(<<_::64, n::64>> <- data.liked, do: n),
      "note_block" => with({_dimension, at} <- data.note_block, do: cell.(at)),
      "jukebox" => cell.(data.jukebox),
      "note_cooldown" => waits.(:liked_noteblock_cooldown_ticks),
      "pickup_cooldown" => waits.(:item_pickup_cooldown_ticks),
      "dancing" => data.dancing,
      "health" => bits.(mob.living.health.value),
      "duplication" => data.duplication,
      "carried" =>
        with [%{} = stack] <- data.inventory do
          [Valimc.Protocol.ItemTypes.item(stack.item_id)["name"], stack.count]
        else
          _ -> nil
        end
    }

  # A warden's pose, its anger and who it is angry at, and its cooldowns (VMC-045c).
  %{type: "minecraft:warden", data: data, mob: mob} ->
    timed = ~w(dig_cooldown sniff_cooldown touch_cooldown vibration_cooldown sonic_boom_cooldown
               recent_projectile disturbance_location)a

    %{
      "pose" => Atom.to_string(data.pose),
      "anger" => data.anger,
      "suspects" =>
        Enum.sort(
          for {<<a::64, b::64>>, anger} <- data.suspects, do: [if(b == 0, do: a, else: b), anger]
        ),
      "cooldowns" =>
        for(
          name <- timed,
          {_, ttl} <- [mob.ai.brain.memories[name]],
          into: %{},
          do: {Atom.to_string(name), ttl}
        )
    }

  %{type: "minecraft:turtle", data: data, mob: mob} ->
    own = own.(mob.ai, :going_home, %{going_home: false, travel: nil, lay: 0})
    {hx, hy, hz} = data.home

    turtle = %{
      "has_egg" => data.has_egg,
      "laying_egg" => data.laying_egg,
      "turtle_home" => [hx, hy, hz],
      "going_home" => own.going_home,
      "lay" => own.lay,
      "age" => data.age,
      "in_love" => data.in_love
    }

    case own.travel do
      {x, y, z} -> Map.put(turtle, "travel", [x, y, z])
      nil -> turtle
    end

  %{type: "minecraft:bat", data: data, mob: mob} ->
    case mob.ai.own do
      {x, y, z} -> %{"resting" => data.resting, "target" => [x, y, z]}
      nil -> %{"resting" => data.resting}
    end

  %{type: type, data: data, mob: mob}
  when type in ~w(minecraft:guardian minecraft:elder_guardian) ->
    guardian = %{"moving" => data.moving, "beam" => data.beam}

    case mob.home do
      {{x, y, z}, r} -> Map.put(guardian, "home", [x, y, z, r])
      nil -> guardian
    end

  _ ->
    %{}
end

# How a family's scene prepares a mob (VMC-043b): equipment, a baby, loot
# pickup, fire.
prepare = fn
  body, nil ->
    body

  body, p ->
    equipment =
      Map.new(p["equipment"], fn {slot, item} ->
        {String.to_existing_atom(slot), Valimc.Protocol.ItemStack.new(item)}
      end)

    mob = %{body.mob | equipment: Map.merge(body.mob.equipment, equipment)}
    mob = %{mob | can_pick_up_loot: p["loot"], living: %{mob.living | fire_ticks: p["fire"]}}
    body = %{body | mob: mob}

    # A lit or charged creeper (VMC-043b4).
    body =
      Enum.reduce(p["flags"] || [], body, fn
        "ignited", b ->
          %{b | data: %{b.data | ignited: true}}

        "powered", b ->
          %{b | data: %{b.data | powered: true}}

        # An enderman carrying a block.
        "effect=" <> effect, b ->
          [name, ticks, amplifier] = String.split(effect, "*")

          rung =
            {String.to_integer(ticks), String.to_integer(amplifier), false, true, true}

          update_in(
            b.mob.living.effects,
            &Map.put(&1, Valimc.Data.EffectTypes.id(name), [rung])
          )

        "carry=" <> name, b ->
          %{b | data: %{b.data | carried: Valimc.Data.Blocks.default_state(name)}}

        # A hoglin in love, time outside the Nether and what a piglin carries
        # (VMC-043n1). A brute's home needs its place.
        "home", b ->
          b

        "love", b ->
          %{b | data: %{b.data | in_love: 600}}

        "overworld=" <> time, b ->
          %{b | data: %{b.data | time_in_overworld: String.to_integer(time)}}

        "inventory=" <> held, b ->
          [name, n] = String.split(held, "*")
          stack = Valimc.Protocol.ItemStack.new(name, String.to_integer(n))
          %{b | data: %{b.data | inventory: List.replace_at(b.data.inventory, 0, stack)}}
      end)

    # Its spawn finishes on its first tick (a warden's, VMC-045c).
    body =
      if p["finalize"],
        do: put_in(body.mob.finalize, String.to_atom(p["finalize"])),
        else: body

    if p["baby"], do: set_baby.(body), else: body
end

# A family's extra fields of a mob's tick: fire, health, equipment (item,
# wear, drop chance), its type and whether it converts or was removed.
extras = fn body, step ->
  equipment =
    for {slot, stack} <- body.mob.equipment, into: %{} do
      {Atom.to_string(slot),
       [
         Valimc.Protocol.ItemTypes.item(stack.item_id)["name"],
         Map.get(stack.components, "minecraft:damage", 0),
         bits.(Valimc.Entity.Mob.drop_chance(body.mob, slot))
       ]}
    end

  %{
    "type" => body.type,
    "removed" => Enum.any?(step.effects, &(match?({:convert, _}, &1) or &1 == :discard)),
    "fire" => body.mob.living.fire_ticks,
    "health" => bits.(body.mob.living.health.value),
    "equipment" => equipment,
    "can_pick_up_loot" => body.mob.can_pick_up_loot,
    "converting" => Map.get(body.data, :converting),
    "frosting" => Map.get(body.data, :frosting)
  }
  |> Map.merge(
    case body.data do
      # A creeper's fuse (VMC-043b4).
      %{swell_dir: dir, swell: swell} ->
        %{"swell_dir" => dir, "swell" => swell}

      # A spider's climbing.
      %{climbing: climbing} ->
        %{"climbing" => climbing}

      # An enderman's block and flags (VMC-043b5).
      %{drinking: drinking} ->
        %{"drinking" => drinking}

      %{carried: carried, creepy: creepy, stared_at: stared} ->
        %{"carried" => carried, "creepy" => creepy, "stared_at" => stared}

      _ ->
        %{}
    end
  )
end

# The hit a mob's effect lands on a player, with what it adds (VMC-043b:
# fire, an effect): a melee hit, a guardian's beam or thorns (a pufferfish's
# sting on a player stands for the player's own touch, which the oracle's
# players do not run).
hit_of = fn
  {:attack, {:player, <<_::64, n::64>> = uuid}}, effects ->
    extras =
      Enum.find_value(effects, %{}, fn
        {:attack_extra, {:player, ^uuid}, extras} -> extras
        _ -> nil
      end)

    case extras do
      %{effect: {effect, {duration, _, _, _, _}}} ->
        {n, Valimc.Data.EffectTypes.name(effect), duration, extras[:ignite]}

      _ ->
        {n, nil, nil, extras[:ignite]}
    end

  {:hurt, {:player, <<_::64, n::64>>}, type, _, _}, _effects when type != :mob_attack ->
    {n, nil, nil, nil}

  # A spear's charge, by how hard (VMC-046f3); one that only pushes is no hit.
  {:stab, {:player, <<_::64, n::64>>}, %{stab: {true, _}} = hit, _}, _effects ->
    <<amount::signed-32>> = <<hit.amount::float-32>>
    {n, :spear, amount, nil}

  # A goat's ram on a player (VMC-043k2).
  {:ram, {:player, <<_::64, n::64>>}, _, _, _, _}, _effects ->
    {n, nil, nil, nil}

  # A cube a player touches (VMC-043d: the oracle's players touch cubes).
  {:touch, {:player, <<_::64, n::64>>}, _, _}, _effects ->
    {n, nil, nil, nil}

  # A dolphin's grace.
  {:effect, {:player, <<_::64, n::64>>}, [{:add, id, [{duration, _, _, _, _}]}]}, _effects ->
    {n, Valimc.Data.EffectTypes.name(id), duration, nil}

  # A warden's boom (VMC-045c).
  {:sonic_boom, {:player, <<_::64, n::64>>}, _, _, _}, _effects ->
    {n, nil, nil, nil}

  _, _ ->
    nil
end

# Whom a scene's mob is angry at: a player by its number, a mob by its id.
angry_at = fn
  nil -> nil
  "player " <> n -> <<1::64, String.to_integer(n)::64>>
  "mob " <> id -> <<String.to_integer(id)::64, 0::64>>
end

# What a scene set on a family's mob as it was made (VMC-043e: a dolphin's
# air and moistness).
start_data = fn
  %{type: "minecraft:turtle", data: data} = body, start ->
    [hx, hy, hz] = start["turtle_home"]
    %{body | data: %{data | home: {hx, hy, hz}, has_egg: start["has_egg"]}}

  %{type: "minecraft:armadillo", data: data} = body, start ->
    data = %{
      data
      | scute_time: start["scute_time"],
        state: start["state"],
        age: start["age"],
        in_love: start["in_love"]
    }

    %{body | data: data}

  # A goat's cooldowns are its brain's memories (VMC-043k2).
  %{type: "minecraft:goat", mob: mob, data: data} = body, start ->
    memories =
      for {key, name} <- [
            {"jump_cooldown", :long_jump_cooling_down},
            {"ram_cooldown", :ram_cooldown_ticks}
          ],
          start[key] != -1,
          into: %{},
          do: {name, {start[key], :never}}

    %{
      body
      | mob: %{mob | ai: Map.put(mob.ai, :memories, memories)},
        data: %{
          data
          | screaming: start["screaming"],
            age: start["age"],
            in_love: start["in_love"]
        }
    }

  %{type: "minecraft:frog", mob: mob, data: data} = body, start ->
    memories =
      for {name, value} <- [
            long_jump_cooling_down: start["jump_cooldown"] != -1 && start["jump_cooldown"],
            is_pregnant: start["pregnant"]
          ],
          value != false,
          into: %{},
          do: {name, {value, :never}}

    %{
      body
      | mob: %{mob | ai: Map.put(mob.ai, :memories, memories)},
        data: %{data | in_love: start["in_love"]}
    }

  %{type: "minecraft:tadpole", data: data} = body, start ->
    %{body | data: %{data | age: start["age"], age_locked: start["age_locked"]}}

  %{type: "minecraft:copper_golem", mob: mob, data: data} = body, start ->
    memories = %{transport_items_cooldown_ticks: {start["rest"], :never}}

    %{
      body
      | mob: %{mob | ai: Map.put(mob.ai, :memories, memories)},
        data: %{data | weather: start["weather"], next_weather: start["next_weather"]}
    }

  %{type: "minecraft:creaking", data: data} = body, start ->
    %{body | data: %{data | home: start["heart"] && List.to_tuple(start["heart"])}}

  %{type: "minecraft:sniffer", data: data} = body, start ->
    %{body | data: %{data | age: start["age"], in_love: start["in_love"]}}

  # A sulfur cube's size, age, block, fuse and speed (VMC-043m6).
  %{type: "minecraft:sulfur_cube"} = body, start ->
    body = set_size.(body, start["size"])

    data = %{
      body.data
      | age: start["age"],
        fuse: start["fuse"],
        max_fuse: start["max_fuse"]
    }

    held =
      if start["block"], do: %{body: Valimc.Protocol.ItemStack.new(start["block"])}, else: %{}

    mob = %{body.mob | equipment: held}
    velocity = if start["velocity"], do: vector.(start["velocity"]), else: body.velocity
    %{body | data: data, mob: mob, velocity: velocity}

  %{type: "minecraft:allay", data: data, mob: mob} = body, start ->
    carried =
      with [item, count] <- start["carried"],
           do: %{Valimc.Protocol.ItemStack.new(item) | count: count}

    data = %{
      data
      | liked: with(n when is_integer(n) <- start["liked"], do: <<1::64, n::64>>),
        inventory: [carried],
        duplication: start["duplication"]
    }

    living = %{mob.living | health: %{mob.living.health | value: float.(start["health"])}}
    %{body | data: data, mob: %{mob | living: living}}

  # A wither's charge and health (VMC-045b2a).
  %{type: "minecraft:wither", mob: mob, data: data} = body, start ->
    living = %{mob.living | health: %{mob.living.health | value: float.(start["health"])}}
    %{body | data: %{data | invul: start["invul"]}, mob: %{mob | living: living}}

  # A bee's hive, flower, nectar and anger (VMC-043j1).
  %{type: "minecraft:bee", data: data} = body, start ->
    cell = &(&1 && List.to_tuple(&1))

    data = %{
      data
      | hive: cell.(start["hive"]),
        flower: cell.(start["flower"]),
        nectar: start["nectar"],
        stung: start["stung"],
        since_pollination: start["since_pollination"],
        stay_out: start["stay_out"],
        crops: start["crops"],
        anger_end: start["anger_end"],
        angry_at: angry_at.(start["angry_at"]),
        age: start["age"],
        in_love: start["in_love"]
    }

    %{body | data: data}

  %{type: "minecraft:dolphin", mob: mob, data: data} = body, start ->
    mob = %{mob | living: %{mob.living | air_supply: start["air"]}}

    %{
      body
      | mob: mob,
        data: %{
          data
          | moistness: start["moistness"],
            got_fish: start["got_fish"],
            treasure: start["treasure"] && List.to_tuple(start["treasure"])
        }
    }

  %{type: type, data: data} = body, start
  when type in ~w(minecraft:vindicator minecraft:pillager minecraft:evoker minecraft:ravager minecraft:witch) ->
    data = %{
      data
      | patrol_target: start["patrol_target"] && List.to_tuple(start["patrol_target"]),
        patrol_leader: start["patrol_leader"],
        patrolling: start["patrolling"]
    }

    %{body | data: data}

  # A vex's owner, bound spot and life as the scene set them (VMC-044d4).
  %{type: "minecraft:vex", data: data} = body, start ->
    data = %{
      data
      | owner: if(start["owner"] == -1, do: nil, else: <<start["owner"]::64, 0::64>>),
        bound_pos: start["bound"] && List.to_tuple(start["bound"]),
        life_ticks: if(start["life"] == -1, do: nil, else: start["life"])
    }

    %{body | data: data}

  %{type: "minecraft:sheep", data: data} = body, %{"color" => color} ->
    %{body | data: %{data | color: color}}

  body, _start ->
    body
end

# What a raid scene (VMC-044e3) set as it made a mob: its health, and a
# raider's raid (the scene's, `<<1::128>>`), wave and whether it may join
# raids.
raid_start = fn body, start ->
  body =
    case start["start_health"] do
      nil ->
        body

      bits ->
        <<health::float-32>> = <<bits::32>>
        put_in(body.mob.living.health.value, health)
    end

  case start do
    %{"raid" => _} ->
      data = %{
        body.data
        | raid: if(start["in_raid"], do: <<1::128>>),
          wave: start["wave"],
          can_join_raid: start["can_join_raid"]
      }

      %{body | data: data}

    _ ->
      body
  end
end

# A raid scene's raider as the oracle reports it beside its family's data:
# its raid, wave, celebration, the ominous banner on its head and a witch's
# heal cooldown.
raid_data = fn body, data, expected ->
  case expected do
    %{"raid" => _} ->
      banner = Valimc.Entity.Raiders.ominous_banner()

      head =
        case body.mob.equipment[:head] do
          %{item_id: id, count: n, components: c} ->
            id == banner.item_id and n == banner.count and c == banner.components

          _ ->
            false
        end

      data
      |> Map.merge(%{
        "raid" => body.data.raid != nil,
        "wave" => body.data.wave,
        "can_join_raid" => body.data.can_join_raid,
        "celebrating" => body.data.celebrating,
        "banner" => head
      })
      |> then(fn d ->
        if Map.has_key?(expected, "heal_cooldown"),
          do: Map.put(d, "heal_cooldown", body.data.heal_cooldown),
          else: d
      end)

    _ ->
      data
  end
end

# A piglin's crossbow, inventory and memories of its hunt and meal, where the
# oracle reports them (VMC-043n).
piglin_data = fn
  %{type: "minecraft:hoglin", data: data}, mine, %{"in_love" => _} ->
    Map.merge(mine || %{}, %{
      "age" => data.age,
      "in_love" => data.in_love,
      "time_in_overworld" => data.time_in_overworld
    })

  %{type: "minecraft:piglin_brute", data: data}, mine, %{"time_in_overworld" => _} ->
    Map.put(mine || %{}, "time_in_overworld", data.time_in_overworld)

  %{type: "minecraft:piglin", data: data, mob: mob}, mine, %{"hunted" => _} ->
    loaded =
      case mob.equipment[:mainhand] do
        %{components: %{"minecraft:charged_projectiles" => list}} -> length(list)
        _ -> 0
      end

    Map.merge(mine, %{
      "time_in_overworld" => data.time_in_overworld,
      "charging" => data.charging,
      "charged" => loaded,
      "hunted" => Map.has_key?(mob.ai.brain.memories, :hunted_recently),
      "ate" => Map.has_key?(mob.ai.brain.memories, :ate_recently),
      "inventory" =>
        for(
          %{} = stack <- data.inventory,
          do: [Valimc.Protocol.ItemTypes.item(stack.item_id)["name"], stack.count]
        )
    })

  _body, mine, _expected ->
    mine
end

# What else a habit's scene reports (VMC-043n3): a creeper's fuse, whom an
# illusioner blinds and whether it is invisible.
habit_data = fn body, mine, expected ->
  ticks = fn name ->
    case body.mob.living.effects[Valimc.Data.EffectTypes.id(name)] do
      [{ticks, _, _, _, _} | _] -> ticks
      nil -> -1
    end
  end

  mine =
    if is_map_key(expected || %{}, "swell"),
      do: Map.merge(mine, %{"swell_dir" => body.data.swell_dir, "swell" => body.data.swell}),
      else: mine

  if is_map_key(expected || %{}, "blinded"),
    do:
      Map.merge(mine, %{
        "blinded" => ticks.("blindness"),
        "invisible" => ticks.("invisibility") != -1
      }),
    else: mine
end

# The oracle names a piglin's idle look before its celebration's; its brain
# runs them the other way round (`Activity`'s hash order).
gate_order = fn
  "minecraft:piglin", [avoid_look, avoid_walk, ride, idle_look, celebrate, idle_walk] ->
    [avoid_look, avoid_walk, ride, celebrate, idle_look, idle_walk]

  _type, seeds ->
    seeds
end

# A turtle egg cracked underfoot: one egg fewer, or none left.
cracked = fn state ->
  properties = Map.new(Valimc.Data.Blocks.properties(state))

  case Integer.parse(Map.get(properties, "eggs", "1")) do
    {n, ""} when n > 1 ->
      Valimc.Data.Blocks.state("turtle_egg", %{properties | "eggs" => Integer.to_string(n - 1)})

    _ ->
      Valimc.Data.BlockFacts.fluid_remains(state)
  end
end

# `hostStateByInfested`: the stone an infested state hides, its properties
# carried (a deepslate's axis).
host_of = fn state ->
  "infested_" <> host = Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state))
  Valimc.Data.Blocks.state(host, Map.new(Valimc.Data.Blocks.properties(state)))
end

# Piglins, brutes and hoglins are in the Nether, but where a scene has them
# turn (VMC-043n1).
scene_dimension = fn c ->
  nether = ~w(minecraft:piglin minecraft:piglin_brute minecraft:hoglin)

  cond do
    c["dimension"] -> String.to_atom(c["dimension"])
    c["zombify"] != true and Enum.any?(c["mobs"], &(&1["type"] in nether)) -> :the_nether
    true -> :overworld
  end
end

# The level a scene's turns read: its sky by day (full light above each
# column's top block), no chunks beyond its blocks, a treasure search
# answered at once.
scene_level = fn c ->
  tops =
    if c["day"] != nil do
      for {{x, z}, y} <-
            Enum.reduce(c["blocks"], %{}, fn [x, y, z, _], acc ->
              Map.update(acc, {x, z}, y, &max(&1, y))
            end),
          do: {x, z, y}
    end

  level = %{
    time: 0,
    day: 0,
    difficulty: String.to_existing_atom(c["difficulty"] || "normal"),
    darken: 0,
    bright: c["day"] == true,
    attributes: %{
      monsters_burn: c["day"] == true,
      piglins_zombify: scene_dimension.(c) != :the_nether,
      snow_golem_melts: scene_dimension.(c) == :the_nether
    },
    halloween: false,
    mob_griefing: c["mob_griefing"] != false,
    # While TNT explodes a sulfur cube may be lit (VMC-043m6).
    tnt_explodes: c["tnt_explodes"] != false,
    mob_drops: c["mob_drops"] != false,
    entity_drops: true,
    universal_anger: false,
    goals: true,
    min_y: -64,
    max_y: 319,
    sea_level: 63,
    border: nil,
    knots: [],
    wet: false,
    dimension: scene_dimension.(c),
    tops: tops,
    no_chunks: true
  }

  level =
    if Map.has_key?(c, "treasure_result"),
      do: Map.put(level, :locate, c["treasure_result"] && List.to_tuple(c["treasure_result"])),
      else: level

  # A scene's teams (VMC-052b): `name collision` each, its mobs' by index.
  level =
    case c["teams"] do
      nil ->
        level

      %{"rules" => rules, "members" => members} ->
        teams =
          for rule <- rules do
            [name, collision] = String.split(rule)
            {name, String.to_atom(collision), true}
          end

        members =
          for {m, team} <- Enum.zip(c["mobs"], members),
              team >= 0,
              do: {<<m["id"]::64, 0::64>>, team}

        Map.put(level, :teams, {teams, members})
    end

  # A raid scene's raid (VMC-044e3) as it began.
  case c["raid"] do
    nil ->
      level

    r ->
      Map.put(level, :raids, [
        %{
          center: List.to_tuple(r["center"]),
          status: String.to_atom(r["status"]),
          groups_spawned: r["groups_spawned"],
          omen_level: r["omen_level"],
          groups: r["groups"],
          leaders: []
        }
      ])
  end
end

# A scene's first player at the helm of a boat or nautilus, which goes a step
# a tick until it stops (VMC-043n3).
at_helm = fn
  players, nil, _tick ->
    players

  [p | others], voyage, tick ->
    {x, y, z} = vector.(voyage["from"])
    {dx, dy, dz} = step = vector.(voyage["step"])
    n = min(tick + 1, voyage["until"])
    {x, y, z} = at = {x + dx * n, y + dy * n, z + dz * n}

    p = %{
      p
      | x: x,
        y: y + 0.1875,
        z: z,
        movement: if(tick < voyage["until"], do: step, else: {0.0, 0.0, 0.0}),
        mount: {at, voyage["width"] * 1.0, voyage["height"] * 1.0},
        riding: true,
        drives: if(voyage["drive"] =~ "nautilus", do: :nautilus, else: :boat)
    }

    [p | others]
end

checked =
  for c <- cases, reduce: 0 do
    count ->
      # An allay, a bee or a wither may fly off its floor, a thrown sulfur cube
      # fall off it, a creeper start its fall high up (VMC-043n3).
      flier =
        Enum.any?(
          c["mobs"],
          &(&1["type"] in ~w(minecraft:ghast minecraft:phantom minecraft:allay minecraft:bee
                             minecraft:wither minecraft:sulfur_cube) or
              elem(vector.(&1["position"]), 1) > 80.0)
        )

      # What falls out of the world is lost there, not in its scene.
      inside = fn row ->
        Enum.all?(for(%{"position" => at} <- row, do: vector.(at)), &(elem(&1, 1) > -64.0))
      end

      c = %{c | "ticks" => Enum.take_while(c["ticks"], inside)}
      went = for t <- c["ticks"], %{"position" => at} <- t, do: vector.(at)

      reach =
        for axis <- 0..2 do
          {least, most} = went |> Enum.map(&elem(&1, axis)) |> Enum.min_max(fn -> {0.0, 0.0} end)
          {floor(least), ceil(most)}
        end

      {scene, kernel_view} = view.(c["blocks"], flier, reach)

      players = Enum.map(c["players"], player)

      # Players holding up a shield (VMC-044d5), where they stand.
      shields =
        for p <- c["players"],
            p["shield"] == true,
            into: %{},
            do: {<<1::64, p["uuid"]::64>>, vector.(p["position"])}

      # A treasure search is answered at once by the scene's level.
      Process.put(
        :mob_structure_queries,
        if(Map.has_key?(c, "treasure_result"), do: [], else: c["structure_queries"] || [])
      )

      items =
        for {item, n} <- Enum.with_index(c["items"]) do
          {x, y, z} = vector.(item["position"])

          %{
            kind: :item,
            uuid: <<n + 1::128>>,
            x: x,
            y: y,
            z: z,
            width: 0.25,
            height: 0.25,
            eye: Valimc.Data.Float32.round(0.2125),
            item: Valimc.Protocol.ItemTypes.id(item["item"]),
            count: item["count"],
            # The ominous banner (VMC-044e3) with its components.
            components:
              if(item["ominous"],
                do: Valimc.Entity.Raiders.ominous_banner().components,
                else: %{}
              ),
            pickup_delay: 0,
            alive: true
          }
        end

      # Blocks the mobs took or put down (an enderman's, VMC-043b5) read as
      # changed from then on; the kernel's view stays the scene's.
      for {{:mob_ai_edit, _} = key, _} <- Process.get(), do: Process.delete(key)
      for {{:eaten, _} = key, _} <- Process.get(), do: Process.delete(key)
      Process.delete(:edited_view)
      # How many bees each hive holds (VMC-043j1).
      Process.put(:hives, Map.new(c["hives"] || [], fn [at, n] -> {List.to_tuple(at), n} end))

      stocks =
        for %{"at" => at, "slots" => slots} <- c["chests"] || [], into: %{} do
          empty = List.duplicate(nil, 27)

          slots =
            Enum.reduce(slots, empty, fn [i, item, n], slots ->
              List.replace_at(slots, i, Valimc.Protocol.ItemStack.new(item, n))
            end)

          {List.to_tuple(at), %{rows: 3, slots: List.to_tuple(slots), revision: 1}}
        end

      Process.put(:stocks, stocks)
      Process.put(:golem_chests, %{})
      level0 = scene_level.(c)
      # A raid scene's claimed homes (a village, VMC-044e3), or a village's own.
      claims = c["claims"] || (c["raid"] || %{})["claims"] || []
      scene_pois = Map.new(claims, &{List.to_tuple(&1), 1})
      world = %{random: JavaRandom.new(7), items: items}
      native = %NativeMobs{ref: Native.mob_section_oracle_new()}

      # Each mob in the section from its record, its mind made and seeded
      # after it was made, as the oracle seeds it: its random, a brain's
      # gates and sensors' countdowns (they drew on the random before), a
      # squid's tentacle speed as vanilla drew it.
      entries =
        for {m, i} <- Enum.with_index(c["mobs"]) do
          yaw = float.(m["yaw"])
          {:ok, body} = Body.new(m["type"])
          {x, y, z} = vector.(m["position"])
          uuid = <<m["id"]::64, 0::64>>
          id = m["id"]
          random = JavaRandom.new(m["seed"])

          home =
            case m["start"]["home"] do
              [hx, hy, hz, r] -> {{hx, hy, hz}, r}
              nil -> nil
            end

          body = %{
            body
            | yaw: yaw,
              head_yaw: yaw,
              mob: %{body.mob | ai: %{random: random}, home: home}
          }

          body = start_data.(body, m["start"])
          body = raid_start.(body, m["start"])
          prep = Enum.find(c["prepare"] || [], &(&1["index"] == i))
          body = prepare.(body, prep)
          body = setup.(body, m)

          # A brute's home, where it starts (VMC-043n1).
          body =
            if prep && "home" in (prep["flags"] || []) do
              home = {scene_dimension.(c), {floor(x), floor(y), floor(z)}}
              put_in(body.mob.ai[:memories], %{home: {home, :never}})
            else
              body
            end

          record = Store.body_record(body, uuid, {x, y, z})
          {:ok, [{^id, _, row}]} = Native.mob_section_insert(native.ref, [{id, record}], false)
          # A cube's move control faces its spawn yaw, as the oracle sets it.
          :ok = Native.mob_section_oracle_prepare(native.ref, id, yaw, nil)

          if Native.mob_section_oracle_brain_view(native.ref, id) != nil do
            :ok =
              Native.mob_section_oracle_brain(
                native.ref,
                id,
                random,
                Enum.map(gate_order.(m["type"], Enum.at(c["gates"], i) || []), &JavaRandom.new/1),
                Enum.at(c["sensors"], i) || []
              )
          end

          if waits = (c["bee_waits"] || %{})["#{i}"] do
            :ok = Native.mob_section_oracle_bee(native.ref, id, List.to_tuple(waits))
          end

          if m["type"] in ~w(minecraft:squid minecraft:glow_squid) do
            speed = float.(m["start"]["tentacle_speed"])
            :ok = Native.mob_section_oracle_tentacle(native.ref, id, speed)
          end

          {id,
           %{
             kind: :mob,
             native: native.ref,
             entity: %{uuid: uuid, entity_id: id, x: x, y: y, z: z},
             body: row,
             revision: 1
           }}
        end

      # Armour stands about, which the scene leaves where they are (VMC-097j).
      dolls =
        for doll <- c["dolls"] || [] do
          {:ok, body} = Body.new("minecraft:armor_stand")
          kinds = if doll["kind"] in ["", "griefing"], do: [], else: [doll["kind"]]
          data = Enum.reduce(kinds, body.data, &%{&2 | String.to_existing_atom(&1) => true})
          uuid = <<doll["id"]::64, 0::64>>
          {x, y, z} = at = vector.(doll["position"])
          id = doll["id"]
          record = Store.body_record(%{body | data: data}, uuid, at)
          {:ok, [{^id, _, row}]} = Native.mob_section_insert(native.ref, [{id, record}], false)
          entity = %{uuid: uuid, entity_id: id, x: x, y: y, z: z}
          {id, %{kind: :mob, native: native.ref, entity: entity, body: row, revision: 1}}
        end

      # A mob as the checks read it: its record's body and its mind.
      native_body = fn id ->
        [record] = Native.mob_section_records(native.ref, [id])
        {:ok, body} = Body.restore(record)
        # A mob without a mind (NoAI) has a fresh one's fields.
        m =
          Native.mob_section_oracle_mind(native.ref, id) ||
            %{
              body_yaw: body.yaw,
              goals: [],
              targets: [],
              target: nil,
              aggressive: false,
              path: nil,
              ambient: 0,
              no_action: 0,
              pose: nil,
              own: nil
            }

        mind = %{
          body_yaw: m.body_yaw,
          random: record.mob.ai.random,
          goals: m.goals,
          targets: m.targets,
          target: m.target,
          aggressive: m.aggressive,
          navigation:
            case m.path do
              {x, y, z, speed} -> %{path: %{nodes: {{x, y, z}}, index: 0}, speed: speed}
              nil -> %{path: nil, speed: 0.0}
            end,
          ambient: m.ambient,
          no_action: m.no_action,
          pose: m.pose,
          # A family's own state and a brain as its record keeps them (a
          # squid's tentacle, a bat's target, a brain's memories).
          own: m.own,
          # A brain as the checks read it: its running behaviours,
          # activity, gates' randoms and memories.
          brain:
            case Native.mob_section_oracle_brain_view(native.ref, id) do
              {running, activity, gates, memories} ->
                %{
                  running: running,
                  activity: activity && Atom.to_string(activity),
                  gate_seeds: gates,
                  memories:
                    Map.new(memories, fn {name, value, ttl} ->
                      {String.to_atom(name), {value, ttl}}
                    end)
                }

              nil ->
                nil
            end
        }

        put_in(body.mob.ai, mind)
      end

      # Up to the tick that took the last of them (cubes that blew up).
      ticks =
        Enum.with_index(c["ticks"])
        |> Enum.reject(fn {_, tick} ->
          tick > 0 and Enum.all?(Enum.at(c["ticks"], tick - 1), & &1["removed"])
        end)

      {_, _, count} =
        Enum.reduce(ticks, {entries, world, count}, fn {row, tick}, {entries, world, count} ->
          # The loot seeds vanilla's random sequences gave this tick, in mob order.
          seeds =
            for r <- row,
                s <- r["sounds"],
                s["loot_seed"] != nil,
                do: String.to_integer(s["loot_seed"])

          # Players as they stand and look by now (VMC-043m4).
          players =
            for {p, n} <- Enum.with_index(players) do
              for u <- c["turns"] || [], u["player"] == n, u["tick"] <= tick, reduce: p do
                p ->
                  {x, y, z} = if u["at"], do: vector.(u["at"]), else: {p.x, p.y, p.z}
                  mode = if u["mode"], do: String.to_atom(u["mode"]), else: p.mode
                  yaw = float.(u["yaw"])
                  pitch = float.(u["pitch"])
                  creative = mode == :creative

                  %{
                    p
                    | x: x,
                      y: y,
                      z: z,
                      yaw: yaw,
                      pitch: pitch,
                      mode: mode,
                      invulnerable: creative
                  }
              end
            end
            |> at_helm.(c["voyage"], tick)

          # The effects a mob gets now (VMC-043m5).
          for e <- c["effects"] || [], e["tick"] == tick do
            {id, _} = Enum.at(entries, e["mob"])
            effect = Valimc.Data.EffectTypes.id(String.replace(e["id"], "minecraft:", ""))
            rung = {e["duration"], e["amplifier"], false, true, true}
            {:ok, _} = Native.mob_section_effect(native.ref, id, {:add, effect, rung})
          end

          # What a creaking's heart does to it (VMC-043m4).
          torn_events =
            for h <- c["hearts"] || [], h["tick"] == tick, reduce: %{} do
              events ->
                {id, _} = hd(entries)

                if h["what"] == "lost" do
                  {:ok, _} = Native.mob_section_data(native.ref, id, :unprotected, true)
                  events
                else
                  by = if h["player"] >= 0, do: Enum.at(players, h["player"]).uuid
                  {:ok, {true, made, _}} = Native.mob_section_tear(native.ref, id, by)
                  Map.put(events, id, made)
                end
            end

          # What one killed is worth its owner throws as orbs, by the level's random.
          orbs? = fn expected ->
            Enum.any?(expected["sounds"] || [], &(&1["add"] == "minecraft:experience_orb"))
          end

          # Hits between ticks, each as a player's attack (VMC-037n's one path).
          {entries, hurt_events, act_drops} =
            Enum.reduce(c["hurts"], {entries, torn_events, %{}}, fn h, {entries, events, drops} ->
              if h["tick"] == tick do
                {id, entry} = Enum.at(entries, h["mob"])
                p = Enum.at(players, h["player"])

                hit = %{
                  source: DamageSource.new(:player_attack),
                  amount: float.(h["amount"]),
                  attacker: %{
                    uuid: p.uuid,
                    entity_id: p.id,
                    player: true,
                    type: "minecraft:player",
                    mainhand: nil
                  },
                  direct: %{
                    uuid: p.uuid,
                    entity_id: p.id,
                    player: true,
                    type: "minecraft:player",
                    mainhand: nil
                  },
                  position: {p.x, p.y, p.z},
                  # Where it looks, which a sulfur cube flies by (VMC-043m6).
                  aim: {{p.x, p.y + p.eye, p.z}, {p.yaw, p.pitch}, {p.x, p.y, p.z}}
                }

                {:ok, {_, made, {_, left}}} = Native.mob_section_hurt(native.ref, id, hit)
                body = NativeMobs.merge(left, entry.body)

                # What a cube killed leaves: orbs where it is worth something, and its block.
                left =
                  with "minecraft:sulfur_cube" <- body.type,
                       [{_, death, _}] <- Native.mob_section_deaths(native.ref, [id]) do
                    true = orbs?.(Enum.at(row, h["mob"])) == death.experience > 0
                    Enum.map(death.equipment, &{&1, nil, nil})
                  else
                    _ -> []
                  end

                {List.replace_at(entries, h["mob"], {id, %{entry | body: body}}),
                 Map.put(events, id, made), Map.put(drops, id, left)}
              else
                {entries, events, drops}
              end
            end)

          # What a scene does to a sulfur cube: hurts, feeds, shears or lights
          # it (VMC-043m6), the last three as a dispenser would.
          {entries, hurt_events, act_drops} =
            for %{"tick" => ^tick, "mob" => n} = act <- c["acts"] || [],
                reduce: {entries, hurt_events, act_drops} do
              {entries, events, drops} ->
                {id, entry} = Enum.at(entries, n)

                {made, row, dropped} =
                  case act["kind"] do
                    "hurt" ->
                      "minecraft:" <> type = act["what"]

                      hit = %{
                        source: DamageSource.new(String.to_existing_atom(type)),
                        amount: float.(act["amount"]),
                        attacker: nil,
                        direct: nil,
                        position: act["from"] && vector.(act["from"])
                      }

                      {:ok, {_, made, {_, row}}} = Native.mob_section_hurt(native.ref, id, hit)
                      {made, row, []}

                    kind ->
                      item =
                        Valimc.Protocol.ItemStack.new(
                          case kind do
                            "feed" -> act["what"]
                            "shear" -> "minecraft:shears"
                            "light" -> "minecraft:flint_and_steel"
                          end
                        )

                      # A cube does not take what a pack's tags no longer let it.
                      {made, dropped, own, row} =
                        case Native.mob_section_interact(
                               native.ref,
                               id,
                               item,
                               nil,
                               {true, false, 0.0, true},
                               []
                             ) do
                          {:ok, {{:done, _, _, made, _, dropped, _, _, _, _}, own, {_, row}}} ->
                            {made, dropped, own, row}

                          {:ok, {:pass, own, {_, row}}} ->
                            {[], [], own, row}
                        end

                      made =
                        for {:sound, name, source, volume, pitch} <- made,
                            do: {:sound, name, source, volume, pitch, 0}

                      {own ++ made, row, dropped}
                  end

                row = NativeMobs.merge(row, entry.body)

                {List.replace_at(entries, n, {id, %{entry | body: row}}),
                 Map.update(events, id, made, &(&1 ++ made)), Map.put(drops, id, dropped)}
            end

          # The bodies' timers (the hurt cooldown) run as the owner's ageing
          # does, which removes a mob whose death animation ended.
          entries =
            Enum.map(entries, fn
              {id, %{gone: true} = entry} ->
                {id, entry}

              {id, entry} ->
                [{^id, _, row, _, done}] = Native.mob_section_age(native.ref, [{id, 1}], true)
                row = if row, do: NativeMobs.merge(row, entry.body), else: entry.body
                {id, Map.put(%{entry | body: row}, :gone, done or entry[:discarded] == true)}
            end)

          # The owner removes the mobs done dying before the next tick
          # (`Store.sync_native`): a dead vehicle's riders are put down and
          # take their own turns from then on (VMC-044e4).
          done =
            for {id, %{gone: true}} <- entries,
                Native.mob_section_records(native.ref, [id]) != [],
                do: id

          if done != [] do
            {:ok, _rows} = Native.mob_section_remove(native.ref, done)
          end

          live = Enum.reject(entries, fn {_, e} -> e.gone end)

          # Blocks the scene changes (a bee's flower picked, VMC-043j1).
          for %{"tick" => ^tick, "at" => at, "state" => state} <- c["changes"] || [],
              do: Process.put({:mob_ai_edit, List.to_tuple(at)}, state)

          # Whether it rains and bees stay in from this tick on.
          sky = Enum.filter(c["skies"] || [], &(&1["tick"] <= tick)) |> List.last(%{})

          # The blocks mobs took or put down, which the AI reads from its view.
          edits =
            for {{:mob_ai_edit, cell}, state} <- Process.get(), into: %{}, do: {cell, state}

          native_view =
            case Process.get(:edited_view) do
              _ when edits == %{} ->
                kernel_view

              {^edits, edited} ->
                edited

              _ ->
                blocks = for {{x, y, z}, state} <- Map.merge(scene, edits), do: [x, y, z, state]
                {_, edited} = view.(blocks, flier, reach)
                Process.put(:edited_view, {edits, edited})
                edited
            end

          # A jukebox that sounds or stops, as an allay hears it (VMC-043l2).
          for %{"tick" => ^tick, "at" => at, "playing" => playing} <- c["music"] || [] do
            {id, _} = hd(entries)
            data = native_body.(id).data
            cell = List.to_tuple(at)

            for {key, value} <-
                  (cond do
                     playing and not data.dancing -> [dancing: true, jukebox: cell]
                     not playing and data.jukebox in [nil, cell] -> [dancing: false, jukebox: nil]
                     true -> []
                   end),
                do: {:ok, _} = Native.mob_section_data(native.ref, id, key, value)
          end

          env = %{
            region: nil,
            level:
              Map.merge(level0, %{
                time: 1001 + tick,
                raining: sky["raining"] == true,
                attributes: Map.put(level0.attributes, :bees_stay, sky["bees_stay"] == true)
              }),
            hives: Map.to_list(Process.get(:hives)),
            players: players,
            items: world.items,
            random: world.random,
            loot_seeds: seeds,
            pois: scene_pois,
            chests: courier_views.(live, &Map.get(scene, &1, air)),
            # What reached a scene's first warden (VMC-045c).
            vibrations:
              for h <- c["vibrations"] || [], h["tick"] == tick do
                {id, _} = hd(entries)

                ref = fn
                  nil -> nil
                  ["player", n] -> {:player, <<1::64, n::64>>}
                  ["mob", n] -> {:mob, <<n::64, 0::64>>}
                end

                {<<id::64, 0::64>>, List.to_tuple(h["at"]), ref.(h["source"]), ref.(h["owner"])}
              end
          }

          {steps, env} =
            if live == [],
              do: {[], env},
              else: MobTicks.native_steps(native_view, live ++ dolls, native, env)

          steps = Enum.reject(steps, fn step -> List.keymember?(dolls, step.id, 0) end)

          steps = courier_visits.(steps, native, &Map.get(scene, &1, air))
          world = %{world | random: env.random, items: env.items}

          world =
            case Enum.find(row, orbs?) do
              nil -> world
              worth -> %{world | random: worth["level_seed"]}
            end

          # A piglin's barter: its table rolled with its seed and thrown, as
          # its owner throws it.
          sniffs = hd(c["mobs"])["type"] == "minecraft:sniffer"

          steps =
            for step <- steps do
              effects =
                Enum.flat_map(step.effects, fn
                  {:barter, seed, from, velocity} ->
                    {:ok, items} = Valimc.Blocks.Loot.barter(seed)
                    for stack <- items, do: {:throw, stack, from, velocity}

                  # A scute an armadillo sheds (VMC-043k1).
                  {:gift, table, _velocity} ->
                    {:ok, items} = Valimc.Blocks.Loot.entity_drops(table, 0, step.position, %{})
                    for stack <- items, do: {:shed, stack, step.position}

                  # A seed a sniffer digs up and the egg it lays (VMC-043l1).
                  {:throw_gift, "minecraft:gameplay/sniffer_digging" = table, from, _velocity} ->
                    # Which seed is the table's own random's.
                    {:ok, [_]} = Valimc.Blocks.Loot.entity_drops(table, 0, step.position, %{})
                    [{:dug, from}]

                  {:throw, stack, from, _velocity} when sniffs ->
                    [{:shed, stack, from}]

                  # The still water under a cold sulfur cube freezes where only
                  # air is above it (`ReplaceDisk`, VMC-110e), as its owner does it.
                  {:enchanted, {:place, spec}, at, _by} ->
                    look = &(Process.get({:mob_ai_edit, &1}) || scene[&1] || air)

                    for {x, y, z} = cell <- Valimc.Living.Enchant.cells(spec, at),
                        look.(cell) == Valimc.Data.Blocks.default_state("water"),
                        look.({x, y + 1, z}) == air,
                        do:
                          {:place_block, cell,
                           Valimc.Data.Blocks.state("frosted_ice", %{"age" => "0"})}

                  effect ->
                    [effect]
                end)

              %{step | effects: effects}
            end

          unless length(steps) == length(live),
            do: raise("#{c["name"]} tick #{tick}: a mob did not tick")

          # A door a raider opened or shut (VMC-044e3, `DoorBlock.setOpen`),
          # where it changes: its new state and its other half's (its shape
          # update), read from then on, and its sound pitched by the level's
          # random, as the owner's rule plays it.
          {doors, world} =
            for step <- steps, {:door, cell, open} <- step.effects, reduce: {%{}, world} do
              {acc, world} ->
                state = Process.get({:mob_ai_edit, cell}) || scene[cell]
                props = Map.new(Valimc.Data.Blocks.properties(state))

                if Map.has_key?(props, "open") and props["open"] != to_string(open) do
                  name = Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state))
                  new = Valimc.Data.Blocks.state(name, %{props | "open" => to_string(open)})
                  Process.put({:mob_ai_edit, cell}, new)
                  {x, y, z} = cell
                  other = if props["half"] == "upper", do: {x, y - 1, z}, else: {x, y + 1, z}
                  half = Process.get({:mob_ai_edit, other}) || scene[other]

                  half_props =
                    if is_integer(half) and
                         Valimc.Data.Blocks.block_id(half) == Valimc.Data.Blocks.block_id(state),
                       do: Map.new(Valimc.Data.Blocks.properties(half))

                  halves =
                    if half_props != nil and half_props["half"] != props["half"] and
                         half_props["open"] != to_string(open) do
                      changed =
                        Valimc.Data.Blocks.state(name, %{half_props | "open" => to_string(open)})

                      Process.put({:mob_ai_edit, other}, changed)
                      [{Tuple.to_list(other), changed, nil}]
                    else
                      []
                    end

                  {roll, random} = JavaRandom.next_float(world.random)
                  f32 = &Valimc.Data.Float32.round/1
                  pitch = f32.(f32.(roll * f32.(0.1)) + f32.(0.9))
                  sound = "minecraft:block.wooden_door.#{if open, do: "open", else: "close"}"

                  door =
                    [{Tuple.to_list(cell), new, nil}] ++
                      halves ++ [{nil, nil, {sound, bits.(1.0), bits.(pitch)}}]

                  {Map.update(acc, step.id, door, &(&1 ++ door)), %{world | random: random}}
                else
                  {acc, world}
                end
            end

          for step <- steps, effect <- step.effects do
            case effect do
              {:remove_block, cell} ->
                Process.put({:mob_ai_edit, cell}, air)

              {:crack_egg, cell, state} ->
                Process.put({:mob_ai_edit, cell}, cracked.(state))

              {:take_block, cell, taken} ->
                Process.put({:mob_ai_edit, cell}, Valimc.Data.BlockFacts.fluid_remains(taken))

              {:destroy_block, cell, state} ->
                Process.put({:mob_ai_edit, cell}, Valimc.Data.BlockFacts.fluid_remains(state))

              {:place_carried, cell, carried} ->
                Process.put({:mob_ai_edit, cell}, carried)

              {edit, cell, placed} when edit in [:place_block, :statue] ->
                Process.put({:mob_ai_edit, cell}, placed)

              {:grow, cell, _from, to} ->
                Process.put({:mob_ai_edit, cell}, to)

              {:enter_hive, cell} ->
                Process.put(:hives, Map.update(Process.get(:hives), cell, 1, &(&1 + 1)))

              {:lay_eggs, cell, n} ->
                Process.put(
                  {:mob_ai_edit, cell},
                  Valimc.Data.Blocks.state("turtle_egg", %{"eggs" => "#{n}"})
                )

              _ ->
                :ok
            end
          end

          # A shield's block handed back to the mob that struck, as the
          # player's owner hands it (`Region.blocked_by_item/4`, VMC-044d5):
          # its events join its tick's, and the pushes the players take.
          {steps, shield_pushes} =
            Enum.map_reduce(steps, %{}, fn step, pushes ->
              struck =
                for effect <- step.effects,
                    {target, from} <-
                      (case effect do
                         {:attack, {:player, uuid}} ->
                           extras =
                             Enum.find_value(step.effects, %{}, fn
                               {:attack_extra, {:player, ^uuid}, extras} -> extras
                               _ -> nil
                             end)

                           [{uuid, extras[:shield_from]}]

                         {:hurt, {:player, uuid}, :mob_attack, _, _} ->
                           [{uuid, step.position}]

                         _ ->
                           []
                       end),
                    from != nil and Map.has_key?(shields, target),
                    do: {from, shields[target]}

              Enum.reduce(struck, {step, pushes}, fn {from, at}, {step, pushes} ->
                {:ok, {push, events, _}} =
                  Native.mob_section_effect(native.ref, step.id, {:blocked_by_item, from, at})

                push = Enum.map(Tuple.to_list(push || {0.0, 0.0, 0.0}), hex)

                {%{step | events: step.events ++ events},
                 Map.update(pushes, step.id, [push], &(&1 ++ [push]))}
              end)
            end)

          # What a frog ate is gone (VMC-043k3).
          eaten = for step <- steps, {:swallow, {:mob, <<n::64, _::64>>}} <- step.effects, do: n
          for id <- eaten, do: Process.put({:eaten, id}, true)
          if eaten != [], do: {:ok, _rows} = Native.mob_section_remove(native.ref, eaten)

          entries =
            for {id, entry} <- entries,
                do: {id, if(id in eaten, do: %{entry | gone: true}, else: entry)}

          steps = Enum.reject(steps, &(&1.id in eaten))
          # What a bee's sting does to it once it took (`{:hit_taken}`,
          # VMC-043j1), as the player's owner hands it back.
          steps =
            for step <- steps do
              stung =
                Enum.any?(step.effects, fn
                  {:attack_extra, {:player, uuid}, %{taken_actions: [:sting]}} ->
                    not Map.has_key?(shields, uuid)

                  _ ->
                    false
                end)

              if stung do
                {:ok, {_, events, _}} =
                  Native.mob_section_effect(native.ref, step.id, {:hit_taken})

                %{step | events: step.events ++ events}
              else
                step
              end
            end

          # An illusioner's blindness on a mob (VMC-043n3), which its owner lands
          # after the turns: vanilla's has run for a tick by then where the
          # blinded one's turn came later.
          for %{id: from} = step <- steps,
              {:effect, {:mob, <<id::64, _::64>>}, actions} <- step.effects,
              {:add, effect, [{ticks, amplifier, ambient, particles, icon}]} <- actions do
            ticks = if id > from, do: ticks - 1, else: ticks
            rung = {ticks, amplifier, ambient, particles, icon}
            {:ok, _} = Native.mob_section_effect(native.ref, id, {:add, effect, rung})
          end

          by_id = Map.new(steps, &{&1.id, &1})

          # The mob at the bottom of those `id`, first on each, steers.
          steered = fn steered, id, by_id ->
            {_, _, _, _, _, vehicle} = by_id[id].body.shown

            case by_id[vehicle] do
              %{body: %{shown: {_, _, _, _, [^id | _], _}}} -> steered.(steered, vehicle, by_id)
              _ -> id
            end
          end

          entries =
            Enum.map(entries, fn {id, entry} ->
              case by_id[id] do
                nil ->
                  {id, entry}

                step ->
                  {x, y, z} = step.position
                  {id, %{entry | body: step.body, entity: %{entry.entity | x: x, y: y, z: z}}}
              end
            end)

          steps = Enum.map(entries, fn {id, _} -> by_id[id] end)

          checks =
            Enum.zip_with([entries, steps, row], fn
              [_, nil, _] ->
                0

              [{id, _}, step, expected] ->
                body = native_body.(id)
                mind = body.mob.ai
                {x, y, z} = step.position

                # `getTarget` (`asValidTarget`): none once the mob it holds
                # is dead.
                target =
                  case mind.target do
                    {:player, <<_::64, n::64>>} ->
                      n

                    nil ->
                      nil

                    {:mob, <<n::64, _::64>>} ->
                      if Map.has_key?(by_id, n) and native_body.(n).mob.living.health.value <= 0,
                        do: nil,
                        else: n
                  end

                # A rider steering its vehicle (VMC-044e3): `getNavigation()`
                # is the vehicle's, or that of what the vehicle steers.
                navigation =
                  case steered.(steered, id, by_id) do
                    ^id -> mind.navigation
                    v -> native_body.(v).mob.ai.navigation
                  end

                path =
                  case navigation.path do
                    %{nodes: nodes, index: index} when index < tuple_size(nodes) ->
                      {nx, ny, nz} = elem(nodes, index)
                      [nx, ny, nz, hex.(navigation.speed)]

                    _ ->
                      nil
                  end

                # Melee hits with what they add, and a guardian's beam and thorns.
                hits =
                  for effect <- step.effects,
                      hit = hit_of.(effect, step.effects),
                      hit != nil,
                      do: hit

                # A ravager's roar on a player (VMC-044d5).
                hits =
                  if body.type == "minecraft:ravager",
                    do:
                      hits ++
                        for(
                          {:hurt, {:player, <<_::64, n::64>>}, :mob_attack, _, _} <- step.effects,
                          do: {n, nil, nil, nil}
                        ),
                    else: hits

                # Whom a warden darkens (VMC-045c): the players of its own mode
                # within 20 blocks.
                hits =
                  hits ++
                    for {:darkness, {dx, dy, dz}} <- step.effects,
                        %{uuid: <<_::64, n::64>>, mode: :survival} = p <- players,
                        (p.x - dx) ** 2 + (p.y - dy) ** 2 + (p.z - dz) ** 2 < 400.0,
                        do: {n, "minecraft:darkness", 260, nil}

                # A guardian's, a ravager's, a warden's and VMC-043k's and l's animals'
                # entity events (the oracle records only theirs).
                entity_events =
                  if body.type in ~w(minecraft:guardian minecraft:elder_guardian minecraft:ravager
                                     minecraft:armadillo minecraft:goat minecraft:frog
                                     minecraft:tadpole minecraft:warden minecraft:sniffer
                                     minecraft:creaking minecraft:copper_golem),
                    do: for({:event, n} <- Map.get(hurt_events, id, []) ++ step.events, do: n),
                    # A charging spear's hit is any mob's (VMC-046f3).
                    else: for({:event, 2} <- step.events, do: 2)

                # What a sulfur cube's bounces and its lit fuse tell (VMC-043m6).
                game_events =
                  if body.type == "minecraft:sulfur_cube",
                    do: for({:game_event, event, _} <- step.effects, do: to_string(event)),
                    else: []

                # The blocks it let go of, launched by its own random.
                act_adds =
                  for {stack, _offset, _} <- Map.get(act_drops, id, []) do
                    [
                      "minecraft:item",
                      Valimc.Protocol.ItemTypes.item(stack.item_id)["name"],
                      stack.count
                    ]
                  end

                sounds =
                  for event <- Map.get(hurt_events, id, []) ++ step.events,
                      {name, volume, pitch} <- sound_of.(event),
                      do: {sound_name.(name), bits.(volume), bits.(pitch)}

                # A skeleton's shot sounds where it shot, from the owner (VMC-043b3).
                sounds =
                  sounds ++
                    for {:shoot, %{pitch: pitch}} <- step.effects,
                        do: {"minecraft:entity.skeleton.shoot", bits.(1.0), bits.(pitch)}

                # A crossbow's shot sound at the shooter, from the owner (VMC-044d2).
                sounds =
                  sounds ++
                    for {:shoot_crossbow, %{pitch: pitch}} <- step.effects,
                        do: {"minecraft:item.crossbow.shoot", bits.(1.0), bits.(pitch)}

                # A cube's attack sound as a player touches it (VMC-043d).
                sounds =
                  sounds ++
                    for {:touch, _, _, {name, volume, pitch}} <- step.effects,
                        do: {sound_name.(name), bits.(volume), bits.(pitch)}

                swings = for {:swing, hand} <- step.events, do: "#{hand}:whack:6"

                want_sounds =
                  for s <- expected["sounds"],
                      s["sound"] != nil,
                      MobCues.audible?(s["sound"]),
                      do: {s["sound"], s["volume"], s["pitch"]}

                want_swings = for s <- expected["sounds"], s["swing"] != nil, do: s["swing"]

                want_hits =
                  for h <- expected["hits"],
                      do:
                        if(h["type"] == "minecraft:spear",
                          do: {h["player"], :spear, h["amount"], h["ignite"]},
                          else: {h["player"], h["effect"], h["duration"], h["ignite"]}
                        )

                want_entity_events =
                  for s <- expected["sounds"], s["entity_event"], do: s["entity_event"]

                takes = for {:pickup, _, n} <- step.effects, do: n
                want_takes = for s <- expected["sounds"], s["take"] != nil, do: s["take"]

                # Its level events, those of the blocks it breaks among them
                # (`destroyBlock`): infested ones woken, eggs, a ravager's
                # leaves (VMC-044d5), what is around a wither.
                level_events =
                  Enum.flat_map(step.effects, fn
                    {:level_event, at, type, data} -> [[type, Tuple.to_list(at), data]]
                    {:wake_infested, at, state, true} -> [[2001, Tuple.to_list(at), state]]
                    {:crack_egg, at, state} -> [[2001, Tuple.to_list(at), state]]
                    {:destroy_block, at, state} -> [[2001, Tuple.to_list(at), state]]
                    _ -> []
                  end)

                want_events =
                  for s <- expected["sounds"],
                      s["event"] != nil,
                      do: [s["event"], s["at"], s["data"]]

                # The blocks an enderman took or put down (VMC-043b5).
                blocks =
                  for effect <- step.effects,
                      edit =
                        (case effect do
                           {:take_block, {bx, by, bz}, taken} ->
                             [[bx, by, bz], Valimc.Data.BlockFacts.fluid_remains(taken)]

                           {:place_carried, {bx, by, bz}, carried} ->
                             [[bx, by, bz], carried]

                           # What a bee's nectar grew (VMC-043j1).
                           {:grow, {bx, by, bz}, _from, to} ->
                             [[bx, by, bz], to]

                           # Turtle eggs cracked underfoot and stamped out (VMC-043b2).
                           {:crack_egg, {bx, by, bz}, state} ->
                             [[bx, by, bz], cracked.(state)]

                           {:remove_block, {bx, by, bz}} ->
                             [[bx, by, bz], 0]

                           {:destroy_block, {bx, by, bz}, state} ->
                             [[bx, by, bz], Valimc.Data.BlockFacts.fluid_remains(state)]

                           # A silverfish's stone and the friends it wakes (VMC-043b6).
                           {:infest, {bx, by, bz}, infested} ->
                             [[bx, by, bz], infested]

                           {:wake_infested, {bx, by, bz}, state, true} ->
                             [[bx, by, bz], Valimc.Data.BlockFacts.fluid_remains(state)]

                           {:wake_infested, {bx, by, bz}, state, false} ->
                             [[bx, by, bz], host_of.(state)]

                           # A frog's spawn (VMC-043k3), a snow golem's snow (VMC-043m1)
                           # and what a copper golem turned into (VMC-043m2).
                           {edit, {bx, by, bz}, placed} when edit in [:place_block, :statue] ->
                             [[bx, by, bz], placed]

                           # A turtle's eggs (VMC-043e).
                           {:lay_eggs, {bx, by, bz}, n} ->
                             [
                               [bx, by, bz],
                               Valimc.Data.Blocks.state("turtle_egg", %{"eggs" => "#{n}"})
                             ]

                           _ ->
                             nil
                         end),
                      edit != nil,
                      do: edit

                blocks =
                  blocks ++
                    for(
                      {cell, state, _} <- Map.get(doors, id, []),
                      cell != nil,
                      do: [cell, state]
                    )

                sounds =
                  sounds ++ for({_, _, sound} <- Map.get(doors, id, []), sound != nil, do: sound)

                want_blocks =
                  for s <- expected["sounds"], s["block"] != nil, do: [s["block"], s["state"]]

                # A creeper's explosion where it stood (VMC-043b4).
                want_blasts =
                  for s <- expected["sounds"], s["explode"] != nil, do: [s["explode"], s["at"]]

                blasts =
                  for {:explode, blast} <- step.effects,
                      do: [bits.(blast.radius), Enum.map(Tuple.to_list(blast.center), hex)]

                adds =
                  for effect <- step.effects,
                      added = added.(effect),
                      added != nil,
                      do: added

                # The cloud of its effects (VMC-097j).
                adds =
                  adds ++
                    for {:explode, %{effects: effects} = blast} <- step.effects,
                        cloud = Valimc.Entity.EffectCloud.left(effects),
                        cloud != nil do
                      d = cloud.data
                      {_, {:color, argb}} = d.particle
                      <<color::signed-32>> = <<argb::32>>

                      given =
                        for {id, [{ticks, amplifier, _, _, _}]} <-
                              Valimc.Protocol.PotionContents.effects(d.potion, d.scale),
                            do: "#{Valimc.Data.EffectTypes.name(id)}*#{ticks}*#{amplifier}"

                      [
                        cloud.type,
                        Enum.map(Tuple.to_list(blast.center), hex),
                        [hex.(d.radius), hex.(d.radius_on_use), hex.(d.radius_per_tick)] ++
                          [d.wait, d.duration, d.reapplication, color] ++ Enum.sort(given)
                      ]
                    end

                # A skeleton's arrow (VMC-043b3) where it was loosed: its own
                # random draws its flight, so only its type and start compare.
                adds =
                  adds ++
                    for {:shoot, %{from: {fx, fy, fz}}} <- step.effects,
                        do: ["minecraft:arrow", Enum.map([fx, fy - 0.10000000149011612, fz], hex)]

                # A silverfish out of each infested block it woke (VMC-043b6).
                adds =
                  adds ++
                    for {:wake_infested, {bx, by, bz}, _, true} <- step.effects,
                        do: [
                          "minecraft:silverfish",
                          Enum.map([bx + 0.5, by * 1.0, bz + 0.5], hex),
                          Enum.map([0.0, 0.0, 0.0], hex),
                          bits.(0.0),
                          bits.(0.0)
                        ]

                # A witch's splash potion where it was thrown (VMC-043b6): its own
                # random draws its spread, so its type, start and potion compare.
                adds =
                  adds ++
                    for {:launch, "minecraft:splash_potion", %{from: from, stack: stack}} <-
                          step.effects,
                        do: [
                          "minecraft:splash_potion",
                          Enum.map(Tuple.to_list(from), hex),
                          Valimc.Data.PotionTypes.name(
                            stack.components["minecraft:potion_contents"].potion
                          )
                        ]

                # What a piglin lets go of for something better (VMC-043n).
                adds =
                  adds ++
                    for {:drop, stack} <- step.effects, body.type == "minecraft:piglin" do
                      name = Valimc.Protocol.ItemTypes.item(stack.item_id)["name"]
                      ["minecraft:item", name, stack.count]
                    end

                # A crossbow's arrows where they were loosed (VMC-044d2).
                adds =
                  adds ++
                    for {:shoot_crossbow, %{from: {fx, fy, fz}}} <- step.effects,
                        do: ["minecraft:arrow", Enum.map([fx, fy, fz], hex)]

                # A drowned's trident (VMC-043b2), a snow golem's snowball
                # (VMC-043m1) and a frostbite's ice ball where they were thrown.
                adds =
                  adds ++
                    for {:launch, type, %{from: from}} <- step.effects,
                        type in ~w(minecraft:trident minecraft:snowball minecraft:ice_ball),
                        do: [type, Enum.map(Tuple.to_list(from), hex)]

                # A breeze's wind charge where it was shot (VMC-043m5); its aim is
                # vanilla's within the spread of each.
                adds =
                  adds ++
                    for {:launch, "minecraft:breeze_wind_charge" = type, shot} <- step.effects do
                      {x, y, z} = Valimc.Entity.Projectile.normalize(shot.direction)

                      for s <- expected["sounds"], s["add"] == type do
                        {vx, vy, vz} = vector.(s["velocity"])

                        for {ours, theirs} <- [{x, vx}, {y, vy}, {z, vz}],
                            abs(ours - theirs / shot.velocity) >
                              2 * 0.0172275 * abs(shot.uncertainty) + 1.0e-6,
                            do: raise("a wind charge aimed elsewhere: #{inspect(shot)}")
                      end

                      [type, Enum.map(Tuple.to_list(shot.from), hex)]
                    end

                # A converted mob is a new one where the old one was (VMC-043b).
                adds =
                  adds ++
                    for {:convert, type} <- step.effects,
                        do: [
                          type,
                          Enum.map(Tuple.to_list(converted_at.(body.type, step.position)), hex),
                          Enum.map(Tuple.to_list(body.velocity), hex),
                          bits.(body.yaw),
                          bits.(body.pitch)
                        ]

                # A piglin that keeps all of an item throws none of it: an
                # empty entity, gone the next tick, which no player sees.
                want_adds =
                  for s <- expected["sounds"],
                      s["add"] not in [nil, "minecraft:experience_orb"],
                      s["item"] != "minecraft:air" do
                    cond do
                      s["add"] in ~w(minecraft:arrow minecraft:trident minecraft:snowball minecraft:ice_ball) or
                          s["add"] == "minecraft:breeze_wind_charge" ->
                        [s["add"], s["position"]]

                      s["cloud"] ->
                        [s["add"], s["position"], s["cloud"]]

                      s["potion"] ->
                        [s["add"], s["position"], s["potion"]]

                      s["instrument"] ->
                        [
                          s["add"],
                          s["position"],
                          s["velocity"],
                          s["item"],
                          s["count"],
                          s["instrument"]
                        ]

                      s["item"] == "minecraft:pitcher_pod" ->
                        [s["add"], s["position"], "minecraft:torchflower_seeds", s["count"]]

                      s["item"] && body.type == "minecraft:sulfur_cube" ->
                        [s["add"], s["item"], s["count"]]

                      # What a piglin drops where it stands, flung by an
                      # unseeded random.
                      s["item"] && body.type == "minecraft:piglin" &&
                          (s["position"] == expected["position"] or expected["removed"]) ->
                        [s["add"], s["item"], s["count"]]

                      s["item"] && body.type in ~w(minecraft:armadillo minecraft:sniffer) ->
                        [s["add"], s["position"], s["item"], s["count"]]

                      s["item"] ->
                        [s["add"], s["position"], s["velocity"], s["item"], s["count"]]

                      s["child"] ->
                        [s["add"], s["position"], s["child"]]

                      s["dangerous"] != nil ->
                        [
                          s["add"],
                          s["position"],
                          s["velocity"],
                          s["yaw"],
                          s["pitch"],
                          s["dangerous"]
                        ]

                      s["warmup"] != nil ->
                        [s["add"], s["position"], s["yaw"], s["warmup"]]

                      s["add"] == "minecraft:vex" ->
                        [
                          s["add"],
                          s["position"],
                          s["yaw"],
                          s["life"],
                          s["bound"],
                          s["owner"],
                          s["mainhand"]
                        ]

                      true ->
                        [s["add"], s["position"], s["velocity"], s["yaw"], s["pitch"]]
                    end
                  end

                # A boom's particles, and the push it gives (VMC-045c).
                booms =
                  for {:sonic_boom, _, {bx, by, bz}, {tx, ty, tz}, steps} <- step.effects,
                      n <- 1..(steps - 1)//1,
                      do: Enum.map([bx + tx * n, by + ty * n, bz + tz * n], hex)

                boom_pushes =
                  for {:sonic_boom, _, _, {tx, ty, tz}, _} <- step.effects,
                      do: Enum.map([tx * 2.5, ty * 0.5, tz * 2.5], hex)

                # A cube lets its block go where it was as the tick began.
                adds = adds ++ act_adds

                got = %{
                  game_events: game_events,
                  booms: booms,
                  boom_pushes: boom_pushes,
                  position: Enum.map(Tuple.to_list({x, y, z}), hex),
                  velocity: Enum.map(Tuple.to_list(body.velocity), hex),
                  yaw: bits.(body.yaw),
                  head: bits.(body.head_yaw),
                  body: bits.(mind.body_yaw),
                  pitch: bits.(body.pitch),
                  seed: mind.random,
                  goals: Enum.join(goal_names.(body, :goals), ","),
                  targets: Enum.join(goal_names.(body, :targets), ","),
                  target: target,
                  aggressive: mind.aggressive,
                  path: path,
                  # A tick's sounds as a set: the move's (a swim) and its
                  # blocks' (a fire put out) come from separate passes here.
                  sounds: Enum.sort(sounds),
                  particles: MobCues.ours(Map.get(hurt_events, id, []) ++ step.events),
                  swings: swings,
                  entered: for({:enter_hive, at} <- step.effects, do: Tuple.to_list(at)),
                  hits: hits,
                  entity_events: entity_events,
                  takes: takes,
                  level_events: level_events,
                  blasts: blasts,
                  blocks: blocks,
                  adds: adds,
                  level_seed: world.random,
                  ambient: mind.ambient,
                  no_action: mind.no_action,
                  health: bits.(body.mob.living.health.value),
                  data:
                    piglin_data.(
                      body,
                      raid_data.(
                        body,
                        courier_data.(kind_data.(body), step.id),
                        expected["data"] || %{}
                      ),
                      expected["data"]
                    )
                    |> then(&habit_data.(body, &1, expected["data"])),
                  cracks:
                    for(
                      {:destroy_progress, {cx, cy, cz}, p} <- step.effects,
                      do: [[cx, cy, cz], p]
                    ),
                  shield_pushes: Map.get(shield_pushes, id, [])
                }

                got =
                  if mind.brain,
                    do:
                      Map.merge(got, %{
                        behaviors: mind.brain.running,
                        activity: mind.brain.activity,
                        offhand: offhand.(body.mob.equipment[:offhand]),
                        admiring: admiring.(mind),
                        gate_seeds: mind.brain.gate_seeds
                      }),
                    else: got

                want = %{
                  game_events: for(s <- expected["sounds"], s["game_event"], do: s["game_event"]),
                  booms: for(s <- expected["sounds"], s["boom"], do: s["boom"]),
                  boom_pushes: for(h <- expected["hits"], h["push"], do: h["push"]),
                  position: expected["position"],
                  velocity: expected["velocity"],
                  yaw: expected["yaw"],
                  head: expected["head"],
                  body: expected["body"],
                  pitch: expected["pitch"],
                  seed: expected["seed"],
                  goals: expected["goals"],
                  targets: expected["targets"],
                  target: expected["target"],
                  aggressive: expected["aggressive"],
                  path: expected["path"],
                  sounds: Enum.sort(want_sounds),
                  particles: MobCues.theirs(expected["sounds"]),
                  swings: want_swings,
                  entered: for(s <- expected["sounds"], s["enter_hive"], do: s["enter_hive"]),
                  hits: want_hits,
                  entity_events: want_entity_events,
                  takes: want_takes,
                  level_events: want_events,
                  blasts: want_blasts,
                  blocks: want_blocks,
                  adds: want_adds,
                  # A tadpole's frog draws its spawn on its first tick here.
                  level_seed:
                    if({:convert, "minecraft:frog"} in step.effects,
                      do: world.random,
                      else: expected["level_seed"]
                    ),
                  ambient: expected["ambient"],
                  no_action: expected["no_action"],
                  health: expected["health"],
                  data:
                    with(
                      %{"held" => _, "chests" => chests} <- expected["data"],
                      do: %{
                        expected["data"]
                        | "chests" => Map.new(chests || [], &{&1["at"], &1["slots"]})
                      }
                    ),
                  cracks:
                    for(
                      s <- expected["sounds"],
                      s["crack"] != nil,
                      do: [s["crack"], s["progress"]]
                    ),
                  shield_pushes: for(h <- expected["hits"], h["blocked"], do: h["blocked"])
                }

                # A bee that dies in its own turn takes no further counts.
                want =
                  if is_map_key(expected["data"] || %{}, "nectar") and
                       body.mob.living.health.value <= 0.0,
                     do: %{want | data: nil},
                     else: want

                # Our bee learns of a shield that stopped its sting after its
                # tick: it still turned from its target in it. Its sting puts
                # nothing on the player.
                blocked =
                  body.type == "minecraft:bee" and
                    Enum.any?(want.hits, fn {n, _, _, _} ->
                      Map.has_key?(shields, <<1::64, n::64>>)
                    end)

                if blocked, do: Process.put({:bee_blocked, id}, true)

                want =
                  if Process.get({:bee_blocked, id}),
                    do: Map.drop(want, [:head, :pitch, :body, :shield_pushes]),
                    else: want

                got =
                  if blocked,
                    do: %{got | hits: for({n, _, _, _} <- got.hits, do: {n, nil, nil, nil})},
                    else: got

                # Health and a family's own data, where the oracle reports them.
                want = Map.reject(want, fn {k, v} -> k in [:health, :data] and v == nil end)

                want =
                  if mind.brain,
                    do:
                      Map.merge(want, %{
                        behaviors: expected["behaviors"],
                        activity: expected["activity"],
                        offhand:
                          expected["offhand"] && Valimc.Protocol.ItemTypes.id(expected["offhand"]),
                        admiring: expected["admiring"],
                        gate_seeds: gate_order.(body.type, expected["gate_seeds"])
                      }),
                    else: want

                {got, want} =
                  if expected["fire"] != nil do
                    ours = extras.(body, step)

                    {Map.merge(got, Map.new(ours, fn {k, v} -> {String.to_atom(k), v} end)),
                     Map.merge(want, Map.new(Map.keys(ours), &{String.to_atom(&1), expected[&1]}))}
                  else
                    {got, want}
                  end

                # What turned as it thought (VMC-043n1) is nobody's: vanilla's old
                # body still makes its last move, with empty hands.
                want =
                  if body.type in ~w(minecraft:piglin minecraft:piglin_brute minecraft:hoglin) and
                       expected["removed"],
                     do:
                       Map.drop(
                         want,
                         [
                           :position,
                           :velocity,
                           :yaw,
                           :head,
                           :body,
                           :pitch,
                           :path,
                           :equipment,
                           :offhand,
                           :admiring,
                           :data
                         ]
                       ),
                     else: want

                # A mob its AI removed mid-tick (a silverfish slipping into
                # stone) does not move on: where it would have is moot, and
                # its mind is empty.
                want =
                  if Enum.any?(step.effects, &(&1 == :discard or match?({:enter_hive, _}, &1))),
                    do: Map.drop(want, [:position, :velocity, :data]),
                    else: want

                got =
                  if :discard in step.effects and is_map_key(got.data, "rest"),
                    do: put_in(got.data["rest"], -1),
                    else: got

                # How cold it is and how fast that leaves it (`FrostOracle`).
                {got, want} =
                  if expected["cold"] do
                    speed =
                      Valimc.Entity.Mob.value(body.type, body.mob, "minecraft:movement_speed")

                    cold = [body.mob.living.freezing.frozen_ticks, bits.(speed)]
                    {Map.put(got, :cold, cold), Map.put(want, :cold, expected["cold"])}
                  else
                    {got, want}
                  end

                differ = for {k, v} <- want, got[k] != v, do: {k, v, got[k]}

                unless differ == [] do
                  raise "#{c["name"]} tick #{tick} mob #{id}: " <>
                          Enum.map_join(differ, "; ", fn {k, v, g} ->
                            "#{k} vanilla #{inspect(v)} ours #{inspect(g)}"
                          end)
                end

                1
            end)

          # A mob its AI removed (a copper golem turned to a statue) is gone.
          discarded = for step <- steps, step != nil, :discard in step.effects, do: step.id

          entries =
            for {id, entry} <- entries,
                do: {id, if(id in discarded, do: Map.put(entry, :discarded, true), else: entry)}

          # A bee in its hive is gone, and a cube that blew up (VMC-043m6).
          entries =
            Enum.zip_with([entries, steps, row], fn [{id, entry}, step, expected] ->
              entered = step != nil and Enum.any?(step.effects, &match?({:enter_hive, _}, &1))
              gone = entered or expected["removed"] == true
              {id, if(gone, do: Map.put(entry, :gone, true), else: entry)}
            end)

          {entries, world, count + Enum.sum(checks)}
        end)

      unless Process.get(:mob_structure_queries) == [],
        do: raise("Missing structure query")

      count
  end

IO.puts(
  "PASS: #{checked} mob AI ticks of #{length(cases)} scenes equal vanilla's (goals, targets, brains, rotations, paths, randoms, hits, sounds, item takes, level events, added entities)"
)
