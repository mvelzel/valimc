# VMC-034r: cushions against vanilla's (`CushionOracle`): where a click lays
# one, what its floor, fire and lava do to it, its entity data in NBT and on
# the wire, hits and lightning, the item of every colour, and sitting on one.
import Bitwise
alias Valimc.Data.{Box, NBT}
alias Valimc.Entity.{Attached, Body, Creation, Cushion, EntityTag, Vehicle, View}
alias Valimc.Living.DamageSource
alias Valimc.Physics.Kernel
alias Valimc.Protocol.ItemStack
Valimc.Data.BlockFacts.install!()
Valimc.Entity.MobFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()

bits = fn hex ->
  <<v::float-64>> = Base.decode16!(hex, case: :lower)
  v
end

vec = fn list -> list |> Enum.map(bits) |> List.to_tuple() end
binary = fn hex -> Base.decode16!(hex, case: :lower) end

item = fn hex ->
  {:ok, stack} = ItemStack.decode(binary.(hex))
  stack
end

expect = fn what, case, got, want ->
  if got != want do
    IO.puts(:stderr, "#{what}: #{inspect(case, limit: 60, printable_limit: 600)}")
    IO.puts(:stderr, "  got #{inspect(got, limit: 80)}\n  want #{inspect(want, limit: 80)}")
    System.halt(1)
  end
end

# What is not in a scene is air.
blocks = fn cells ->
  states = Map.new(cells, fn [x, y, z, state] -> {{x, y, z}, state} end)
  &Enum.map(&1, fn cell -> Map.get(states, cell, 0) end)
end

read_log = fn case ->
  for e <- case["log"] || [] do
    case e do
      %{"sound" => name} ->
        {:sound, name, e["source"], vec.(e["at"]), e["volume"], e["pitch"]}

      %{"item" => stack} ->
        {:item_at, vec.(e["at"]), item.(stack)}

      %{"particles" => "minecraft:block"} ->
        {:particles, e["state"], vec.(e["at"]), vec.(e["spread"]), e["speed"], e["count"]}
    end
  end
  |> Enum.sort()
end

# Our effects and drops as the log has them (its volumes are floats).
f32 = &Valimc.Data.Float32.round/1

log = fn effects, drops ->
  effects =
    for effect <- effects do
      case effect do
        {:sound, name, source, at, volume, pitch} ->
          {:sound, name, source, at, volume, pitch}

        {:particles, {:block, block}, at, spread, speed, count} ->
          {:particles, Valimc.Data.Blocks.default_state(block), at, spread, speed, count}
      end
    end

  drops = for drop <- drops, do: {:item_at, elem(drop, 1), elem(drop, 2)}
  Enum.sort(effects ++ drops)
end

round_log = fn entries ->
  for e <- entries do
    case e do
      # Vanilla's own random picks its pitch.
      {:sound, "minecraft:entity.generic.burn", source, at, volume, pitch}
      when pitch >= 2.0 and pitch <= 2.4000001 ->
        {:hiss, source, at, f32.(volume * 1.0)}

      {:sound, name, source, at, volume, pitch} ->
        {:sound, name, source, at, f32.(volume * 1.0), f32.(pitch * 1.0)}

      other ->
        other
    end
  end
end

{:ok, fresh} = Body.new("minecraft:cushion")

for c <- raw["clicks"] do
  read = blocks.(c["cells"])
  <<yaw::float-32>> = <<c["yaw"]::32>>
  [[x, y, z, state] | _] = c["cells"]

  click = %{
    position: {x, y, z},
    face: c["face"],
    cursor: vec.(c["cursor"]),
    yaw: yaw,
    pitch: 0.0,
    secondary: false
  }

  other = c["other"] && Cushion.box(vec.(c["other"]))

  got =
    with {:ok, _cell, at} <- Cushion.spot(state, click, vec.(c["eye"])),
         true <- Cushion.fits?(read, at),
         false <- other != nil and Box.intersects?(other, Cushion.box(at)) do
      {:ok, %{burns: burns}} = Cushion.ground(read, at)
      {at, Cushion.yaw(yaw), burns == :in_fire}
    else
      _ -> nil
    end

  want = c["position"] && {vec.(c["position"]), c["turned"] * 1.0, c["removed"]}
  expect.("click", c, got, want)

  if got != nil do
    at = elem(got, 0)
    body = %{fresh | data: %{fresh.data | colour: c["colour"]}}
    {{:break, drops}, effects} = Cushion.break(body, at, false)
    broken = if elem(got, 2), do: log.(effects, drops), else: []
    want = Enum.sort(round_log.([Cushion.sound(:place, at) | broken]))
    expect.("click log", c, want, round_log.(read_log.(c)))
  end
end

for c <- raw["grounds"] do
  read = blocks.(c["cells"])
  at = vec.(c["at"])
  data = %{fresh.data | colour: "blue", invulnerable: c["invulnerable"]}
  body = %{fresh | data: data}
  {:ok, ground} = Cushion.ground(read, at)
  expect.("fits", c, {Cushion.fits?(read, at), ground.lies}, {c["fits"], c["lies"]})
  burns = ground.burns != nil and not c["invulnerable"]

  {killed, effects, drops} =
    cond do
      burns ->
        rules = %{mob_griefing: true, entity_drops: true}
        {{:break, drops}, outcome} = Cushion.burn(body, at, ground.burns, rules)
        {true, outcome.feedback, drops}

      ground.lies ->
        {false, [], []}

      true ->
        {{:break, drops}, effects} = Cushion.break(body, at, false)
        {false, effects, drops}
    end

  got = {burns or not ground.lies, killed, round_log.(log.(effects, drops))}
  expect.("ground", c, got, {c["removed"], c["killed"], round_log.(read_log.(c))})
end

# Vanilla's own fields of every entity, which export writes beside these.
base = ~w(Motion UUID fall_distance Fire Air Pos Rotation OnGround PortalCooldown)

saved = fn body, position ->
  {body, ^position} = Body.settle(body, position)
  body |> EntityTag.write() |> Map.drop(base)
end

for c <- raw["saves"] do
  {:ok, {:compound, given}} = NBT.decode(binary.(c["data"]))
  {patch, left} = EntityTag.read("minecraft:cushion", Map.drop(given, ["Pos"]))
  # A colour that is none is white, and kept beside it.
  expect.("left", c, Map.delete(left, "color"), %{})
  position = vec.(c["position"])
  {body, ^position} = fresh |> EntityTag.apply(patch) |> Body.settle(position)
  {:ok, {:compound, save}} = NBT.decode(binary.(c["save"]))
  expect.("save", c, saved.(body, position), Map.drop(save, base))

  expect.(
    "box",
    c,
    {Body.box(body, position), Cushion.box(position)},
    {vec.(c["box"]), vec.(c["box"])}
  )

  expect.("pick", c, Attached.pick(body), item.(c["pick"]))
  metadata = for {_, payload} <- Body.pairing(300, body), do: payload

  expect.(
    "metadata",
    c,
    metadata,
    if(c["metadata"] == "", do: [], else: [binary.(c["metadata"])])
  )

  view = %{
    kind: :object,
    type: body.type,
    body: body,
    entity_id: 300,
    uuid: <<3::64, 4::64>>,
    at: position,
    yaw: body.yaw,
    pitch: body.pitch,
    head_yaw: body.head_yaw
  }

  {_, spawn} = View.spawn(view, position, {0.0, 0.0, 0.0})
  expect.("spawn", c, spawn, binary.(c["spawn"]))
end

player = %{player: true, creative: false, may_build: true, type: "minecraft:player"}
visitor = %{player | may_build: false}
mob = %{player: false, type: "minecraft:zombie"}

hits = %{
  "survivor" => {:player_attack, player},
  "creative" => {:player_attack, %{player | creative: true}},
  "visitor" => {:player_attack, visitor},
  "mob" => {:mob_attack, mob},
  "explosion" => {:explosion, nil},
  "fire" => {:in_fire, nil},
  "lava" => {:lava, nil},
  "visitor_thrown" => {:thrown, visitor},
  "mob_thrown" => {:thrown, mob},
  "void" => {:out_of_world, nil},
  "fall" => {:fall, nil}
}

at = {5.5, 70.5, -8.5}

for %{"flags" => flags, "rules" => rules} = c <- raw["hits"] do
  data = %{fresh.data | colour: c["colour"], invulnerable: (flags &&& 1) != 0}
  name = if (flags &&& 2) != 0, do: {:string, "Mine"}
  body = %{fresh | data: data, custom_name: name}
  rules = %{mob_griefing: (rules &&& 1) == 0, entity_drops: (rules &&& 2) == 0}

  {change, outcome} =
    if c["source"] == "lightning" do
      {{:break, [drop]} = change, effects} = Cushion.thunder(body, at)
      if c["spared"], do: expect.("spared", c, elem(drop, 3), c["spared"])
      {change, %{hurt: true, feedback: effects}}
    else
      {type, attacker} = hits[c["source"]]
      hit = %{source: DamageSource.new(type), amount: 3.0, attacker: attacker}
      Attached.hit(body, at, hit, rules)
    end

  {removed, drops} =
    with {:break, drops} <- change, do: {true, drops}, else: (:keep -> {false, []})

  drops = if rules.entity_drops, do: drops, else: []
  expect.("hurt", c, {outcome.hurt, removed}, {c["hurt"], c["removed"]})
  got = round_log.(log.(Map.get(outcome, :feedback, []), drops))
  expect.("hit log", c, got, round_log.(read_log.(c)))
end

for c <- raw["items"] do
  body = Creation.equip(%{fresh | yaw: Cushion.yaw(91.0)}, item.(c["item"]), false)
  {:ok, {:compound, save}} = NBT.decode(binary.(c["save"]))
  expect.("item", c, saved.(body, {5.5, 70.0, -8.5}), Map.drop(save, base))
end

for c <- raw["sits"] do
  at = vec.(c["at"])
  expect.("sits", c, {c["sits"], c["swings"]}, {not c["sneaks"], not c["sneaks"]})

  sounds =
    if c["sits"] do
      expect.("full", c, c["full"], Vehicle.seats("minecraft:cushion") == 1)
      seat = {0, 1}
      type = "minecraft:cushion"
      got = Valimc.Native.vehicle_seat(type, "minecraft:player", at, c["yaw"] * 1.0, seat)
      expect.("seat", c, got, vec.(c["seat"]))
      rider = %{position: got, width: 0.6, heights: [1.8], yaw: 0.0}
      view = {:states, <<>>}
      way = Vehicle.way(fresh)
      {:ok, {off, nil}} = Kernel.get_off(view, at, {1.0, 0.25}, rider, way, nil)
      expect.("off", c, off, vec.(c["off"]))
      [Cushion.sound(:sit, at), Cushion.sound(:get_up, at)]
    else
      []
    end

  expect.("sit log", c, Enum.sort(sounds), read_log.(c))
end

counts = for key <- ~w(clicks grounds saves hits items sits), do: "#{length(raw[key])} #{key}"
IO.puts("cushions: #{Enum.join(counts, ", ")} equal vanilla's")
