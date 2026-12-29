# VMC-051c2: armour stands against vanilla's (`ArmorStandOracle`): their
# entity data in NBT and on the wire, their boxes, runs of hits, what clicks
# swap and the way one placed faces.
import Bitwise
alias Valimc.Data.NBT
alias Valimc.Entity.{Body, Creation, EntityTag, NativeBody, Store}
alias Valimc.Living.DamageSource
alias Valimc.Native
alias Valimc.Protocol.ItemStack
alias Valimc.World.Section.Stands
Valimc.Data.BlockFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()
type = "minecraft:armor_stand"
sound_ids = ("priv/registry/combat_facts.json" |> File.read!() |> JSON.decode!())["sounds"]
rule = &:persistent_term.put({Valimc.World.GameRules, &1}, &2)
binary = fn hex -> Base.decode16!(hex, case: :lower) end

bits = fn hex ->
  <<v::float-64>> = binary.(hex)
  v
end

item = fn hex ->
  {:ok, stack} = ItemStack.decode(binary.(hex))
  stack
end

expect = fn what, case, got, want ->
  if got != want do
    IO.puts(
      :stderr,
      "#{what}: #{inspect(case, limit: 200, printable_limit: 900)}\n  got  #{inspect(got, limit: 200)}\n  want #{inspect(want, limit: 200)}"
    )

    System.halt(1)
  end
end

at = {5.25, 70.5, -8.75}

# A stand of entity data `tags` in a section of its own.
stand = fn tags ->
  {:ok, body} = Body.new(type)
  {patch, left} = EntityTag.read(type, Map.delete(tags, "Pos"))
  expect.("left", tags, left, %{})
  record = body |> EntityTag.apply(patch) |> Store.body_record(<<3::64, 4::64>>, at)
  section = Native.mob_section_new(0, -1)
  {:ok, [{300, _, row}]} = Native.mob_section_insert(section, [{300, record}], false)
  {x, y, z} = at
  entity = %{entity_id: 300, uuid: <<3::64, 4::64>>, x: x, y: y, z: z}
  %{kind: :mob, native: section, body: row, entity: entity}
end

record = fn %{native: section} -> section |> Native.mob_section_records([300]) |> hd() end

# What vanilla saves that ends with a fight or fall, or that every entity has.
base =
  ~w(Motion UUID Pos Brain FallFlying HurtTime DeathTime invulnerable_time
          current_impulse_context_reset_grace_time ticks_since_last_hurt_by_mob
          last_hurt_by_player_memory_time)

{data_id, _} = Valimc.Protocol.EntityPackets.metadata(300, no_gravity: true)

for c <- raw["saves"] do
  {:ok, {:compound, given}} = NBT.decode(binary.(c["data"]))
  entry = stand.(given)
  {:ok, body} = Body.restore(record.(entry))
  {:ok, {:compound, saved}} = NBT.decode(binary.(c["save"]))
  expect.("save", c, Map.delete(EntityTag.write(body), "Motion"), Map.drop(saved, base))
  {_, _, eye} = entry.body.dimensions
  got = {NativeBody.box(entry.body, at), eye}
  <<eye::float-32>> = <<c["eye"]::float-32>>
  expect.("box", c, got, {c["box"] |> Enum.map(bits) |> List.to_tuple(), eye})
  metadata = for {^data_id, payload} <- Body.pairing(300, entry.body), do: payload
  want = if c["metadata"] == "ac02ff", do: [], else: [binary.(c["metadata"])]
  expect.("metadata", c, metadata, want)
end

named = {:string, "Mine"}
curse = %{"minecraft:enchantments" => %{"minecraft:vanishing_curse" => 1}}

survivor = %{
  player: true,
  creative: false,
  type: "minecraft:player",
  uuid: <<1::128>>,
  entity_id: 1
}

creative = %{survivor | creative: true}
zombie = %{player: false, type: "minecraft:zombie", uuid: <<2::128>>, entity_id: 2}

sources = %{
  "survivor" => {:player_attack, survivor},
  "creative" => {:player_attack, creative},
  "guest" => {:player_attack, Map.put(survivor, :may_build, false)},
  "mob" => {:mob_attack, zombie},
  "explosion" => {:explosion, nil},
  # With no entity that blew up itself (`DamageSources.explosion`).
  "player_explosion" => {:explosion, survivor},
  "in_fire" => {:in_fire, nil},
  "on_fire" => {:on_fire, nil},
  "lava" => {:lava, nil},
  "fall" => {:fall, nil},
  "cactus" => {:cactus, nil},
  "arrow" => {:arrow, survivor},
  "mob_arrow" => {:arrow, zombie},
  "creative_arrow" => {:arrow, creative},
  "void" => {:out_of_world, nil},
  "kill" => {:generic_kill, nil}
}

flags = fn bits, locked ->
  names = ~w(Small ShowArms NoBasePlate Marker Invisible Invulnerable)
  tags = for {name, n} <- Enum.with_index(names), into: %{}, do: {name, {:byte, bits >>> n &&& 1}}
  Map.put(tags, "DisabledSlots", {:int, locked})
end

dress = fn %{native: section} = entry, worn ->
  for {slot, stack} <- worn, reduce: entry do
    entry ->
      {:ok, {true, _, {_, row}}} = Native.mob_section_set_slot(section, 300, slot, stack)
      %{entry | body: row}
  end
end

for %{"bits" => shape} = c <- raw["hits"] do
  rule.(:mob_griefing, c["griefing"])
  tags = flags.(shape, 0)
  tags = if shape == 1, do: Map.put(tags, "CustomName", named), else: tags

  entry =
    dress.(stand.(tags), %{
      "head" => %{ItemStack.new("iron_helmet") | components: %{"minecraft:custom_name" => named}},
      "feet" => %{ItemStack.new("golden_boots") | components: curse},
      "offhand" => ItemStack.new("shield")
    })

  Enum.reduce(c["steps"], {entry, 1000}, fn step, {entry, time} ->
    time = time + c["gap"]
    {source, attacker} = sources[step["source"]]
    hit = %{source: DamageSource.new(source), amount: 1.0, attacker: attacker}
    {change, outcome} = Stands.resolve(%{game_tick: time}, entry, hit)

    {entry, removed, log} =
      case change do
        :keep ->
          {entry, false, []}

        {:native, _, row, events} ->
          {%{entry | body: row}, false, for({:event, n} <- events, do: {:event, n})}

        broken when elem(broken, 0) == :break ->
          drops = elem(broken, 1)
          sounds = for {:sound, _, _, _, _, _} = sound <- outcome.feedback, do: sound
          {entry, true, sounds ++ for({:pop, cell, stack} <- drops, do: {:item, cell, stack})}
      end

    want =
      for e <- step["log"] do
        case e do
          %{"event" => n} ->
            {:event, n}

          %{"sound" => name, "at" => at} ->
            {:sound, name, e["source"], at |> Enum.map(bits) |> List.to_tuple(), e["volume"],
             e["pitch"]}

          %{"item" => stack, "at" => at} ->
            {:item, at |> Enum.map(&floor(bits.(&1))) |> List.to_tuple(), item.(stack)}
        end
      end

    expect.("hit log", {c, step}, Enum.sort(log), Enum.sort(want))
    expect.("removed", {c, step}, removed, step["removed"])
    # A blast, the void and /kill take it without its having been hurt.
    unless removed, do: expect.("hurt", {c, step}, outcome.hurt, step["hurt"])

    unless removed do
      {:ok, body} = Body.restore(record.(entry))
      living = body.mob.living
      <<health::float-32>> = <<step["health"]::float-32>>

      expect.(
        "state",
        {c, step},
        {living.health.value, body.mob.living.fire_ticks},
        {health, step["fire"]}
      )
    end

    {entry, time}
  end)
end

rule.(:mob_griefing, true)

for %{"bits" => shape} = c <- raw["uses"] do
  before = Map.new(c["before"], fn {slot, hex} -> {slot, item.(hex)} end)
  entry = dress.(stand.(flags.(shape, c["locked"])), before)
  held = item.(c["held"])
  ways = {c["creative"], false, bits.(c["height"]), true}

  {:ok, {outcome, _, _}} = Native.mob_section_interact(entry.native, 300, held, nil, ways, [])

  {used, hand, sounds} =
    case outcome do
      {:done, hand, true, events, nil, [], nil, [], false, false} ->
        {true, hand,
         for({:sound, id, source, volume, pitch} <- events, do: {id, source, volume, pitch})}

      :pass ->
        {false, :keep, []}
    end

  after_use =
    case hand do
      :keep -> held
      {:use, n} -> if held.count > n, do: %{held | count: held.count - n}
      {:set, stack} -> stack
    end

  {:ok, body} = Body.restore(record.(entry))

  worn =
    for {slot, stack} <- body.mob.equipment, stack != nil, into: %{}, do: {to_string(slot), stack}

  expect.("used", c, used, c["used"])
  expect.("worn", c, worn, Map.new(c["after"], fn {slot, hex} -> {slot, item.(hex)} end))
  expect.("hand", c, after_use, item.(c["hand"]))

  want =
    for %{"sound" => name} = e <- c["log"],
        do: {sound_ids[name], e["source"], e["volume"], e["pitch"]}

  expect.("use log", c, sounds, want)
end

for [yaw, turn] <- raw["turns"], do: expect.("turn", yaw, Creation.stand_yaw(yaw), turn)

counts = for key <- ~w(saves hits uses turns), do: "#{length(raw[key])} #{key}"
IO.puts("armor stands: #{Enum.join(counts, ", ")} equal vanilla's")
