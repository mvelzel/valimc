# VMC-053r6: mannequins against vanilla's (`MannequinOracle`): their entity
# data in NBT and on the wire, their boxes and eyes, and runs of hits.
alias Valimc.Data.NBT
alias Valimc.Entity.{Body, Combat, EntityTag, NativeBody, Store}
alias Valimc.Living.DamageSource
alias Valimc.Native
alias Valimc.Protocol.ItemStack
Valimc.Data.BlockFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()
type = "minecraft:mannequin"
binary = fn hex -> Base.decode16!(hex, case: :lower) end

bits = fn hex ->
  <<v::float-64>> = binary.(hex)
  v
end

single = fn n ->
  <<v::float-32>> = <<n::float-32>>
  v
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

# A mannequin of entity data `tags` in a section of its own.
doll = fn tags ->
  {:ok, body} = Body.new(type)
  {patch, _unread} = EntityTag.read(type, Map.delete(tags, "Pos"))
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
  entry = doll.(given)
  {:ok, body} = Body.restore(record.(entry))
  {:ok, {:compound, saved}} = NBT.decode(binary.(c["save"]))
  expect.("save", given, Map.delete(EntityTag.write(body), "Motion"), Map.drop(saved, base))
  {_, _, eye} = entry.body.dimensions
  got = {NativeBody.box(entry.body, at), eye}
  expect.("box", given, got, {c["box"] |> Enum.map(bits) |> List.to_tuple(), single.(c["eye"])})
  metadata = for {^data_id, payload} <- Body.pairing(300, entry.body), do: payload
  expect.("metadata", given, metadata, [binary.(c["metadata"])])
end

there = {6.5, 70.5, -10.0}

player = %{
  player: true,
  creative: false,
  type: "minecraft:player",
  uuid: <<1::128>>,
  entity_id: 1
}

creative = %{player | creative: true}
zombie = %{player: false, type: "minecraft:zombie", uuid: <<2::128>>, entity_id: 2}

sources = %{
  "survivor" => {:player_attack, player},
  "creative" => {:player_attack, creative},
  "mob" => {:mob_attack, zombie},
  "fall" => {:fall, nil},
  "cactus" => {:cactus, nil},
  "on_fire" => {:on_fire, nil},
  "magic" => {:magic, nil},
  "void" => {:out_of_world, nil},
  "kill" => {:generic_kill, nil}
}

sounds = ("priv/registry/combat_facts.json" |> File.read!() |> JSON.decode!())["sounds"]

for c <- raw["hits"] do
  flag = fn on -> {:byte, if(on, do: 1, else: 0)} end

  entry =
    doll.(%{
      "immovable" => flag.(c["immovable"]),
      "Invulnerable" => flag.(c["invulnerable"]),
      "OnGround" => flag.(true)
    })

  worn =
    if c["armoured"],
      do: %{
        "chest" => ItemStack.new("diamond_chestplate"),
        "mainhand" => ItemStack.new("apple", 2)
      },
      else: %{}

  entry =
    for {slot, stack} <- worn, reduce: entry do
      entry ->
        {:ok, {true, _, {_, row}}} = Native.mob_section_set_slot(entry.native, 300, slot, stack)
        %{entry | body: row}
    end

  {source, attacker} = sources[c["source"]]

  c["steps"]
  |> Enum.with_index()
  |> Enum.reduce(entry, fn {step, n}, entry ->
    hit = %{source: DamageSource.new(source), amount: c["amount"] + n * 2, attacker: attacker}
    hit = if attacker, do: Map.put(hit, :position, there), else: hit
    {change, outcome} = Combat.resolve(entry, hit)

    {entry, events} =
      case change do
        :keep -> {entry, []}
        {:native, _, row, events} -> {%{entry | body: row}, events}
      end

    case = {Map.delete(c, "steps"), n}
    expect.("hurt", case, outcome.hurt, step["hurt"])
    {:ok, body} = Body.restore(record.(entry))
    expect.("health", case, body.mob.living.health.value, single.(step["health"]))
    {_, _, eye} = entry.body.dimensions
    expect.("eye", case, eye, single.(step["eye"]))

    # A hit from nowhere throws it a random way.
    if attacker do
      velocity = step["velocity"] |> Enum.map(bits) |> List.to_tuple()
      expect.("velocity", case, body.velocity, velocity)
    end

    heard =
      for {:sound, id, _source, volume, _pitch, _seed} <- events, do: {id, volume}

    want = for %{"sound" => name} = e <- step["log"], do: {sounds[name], e["volume"]}
    expect.("sounds", case, heard, want)
    entry
  end)
  |> then(fn entry ->
    {:ok, body} = Body.restore(record.(entry))
    held = body.mob.equipment[:mainhand]
    expect.("held", c, if(held, do: held.count, else: 0), c["worn"])
  end)
end

counts = for key <- ~w(saves hits), do: "#{length(raw[key])} #{key}"
IO.puts("mannequins: #{Enum.join(counts, ", ")} equal vanilla's")
