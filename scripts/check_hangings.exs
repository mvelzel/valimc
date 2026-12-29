# VMC-051c1: paintings and item frames against vanilla's (`HangingOracle`):
# their boxes, what holds them, their entity data in NBT and on the wire, and
# what hits and uses do.
import Bitwise
alias Valimc.Data.{Blocks, NBT}
alias Valimc.Entity.{Body, EntityTag, Hanging, View}
alias Valimc.Living.DamageSource
alias Valimc.Protocol.ItemStack
alias Valimc.World.Section.Hangings
Valimc.Data.BlockFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()

bits = fn hex ->
  <<v::float-64>> = Base.decode16!(hex, case: :lower)
  v
end

vec = fn list -> list |> Enum.map(bits) |> List.to_tuple() end

item = fn hex ->
  {:ok, stack} = ItemStack.decode(Base.decode16!(hex, case: :lower))
  stack
end

binary = fn hex -> Base.decode16!(hex, case: :lower) end
facing = &Enum.find_index(~w(down up north south west east), fn name -> name == &1 end)

{:ok, painting} = Body.new("minecraft:painting")
{:ok, frame} = Body.new("minecraft:item_frame")
hang = fn body, data -> %{body | data: Map.merge(body.data, data)} end

fail = fn what, case, got ->
  IO.puts(
    :stderr,
    "#{what}: #{inspect(case, limit: 80, printable_limit: 400)}\n  got #{inspect(got, limit: 80)}"
  )

  System.halt(1)
end

expect = fn what, case, got, want ->
  if got != want, do: fail.(what, case, %{got: got, want: want})
end

for %{"what" => what, "cell" => cell} = c <- raw["boxes"] do
  at = %{cell: List.to_tuple(cell), facing: facing.(c["facing"])}

  body =
    case what do
      "frame" ->
        hang.(frame, at)

      "map" ->
        hang.(
          frame,
          Map.put(at, :item, %{
            ItemStack.new("filled_map")
            | components: %{"minecraft:map_id" => 1}
          })
        )

      variant ->
        hang.(painting, Map.put(at, :variant, variant))
    end

  {body, position} = Hanging.settle(body, List.to_tuple(cell))
  expect.("box", c, {Hanging.box(body), position}, {vec.(c["box"]), vec.(c["position"])})
  expect.("rotation", c, {body.yaw, body.pitch}, {c["yaw"] * 1.0, c["pitch"] * 1.0})
end

air = Blocks.default_state("air")

for %{"cell" => cell, "facing" => way} = c <- raw["walls"] do
  {x, y, z} = cell = List.to_tuple(cell)

  around =
    for dx <- -9..9, dy <- -9..9, dz <- -9..9, into: %{}, do: {{x + dx, y + dy, z + dz}, air}

  blocks = Map.new(c["blocks"], fn [bx, by, bz, state] -> {{bx, by, bz}, state} end)
  view = Valimc.World.View.of(Map.merge(around, blocks))

  others =
    for o <- c["others"] do
      {:ok, body} = Body.new(o["type"])
      data = %{cell: List.to_tuple(o["cell"]), facing: facing.(o["facing"])}
      data = if o["variant"], do: Map.put(data, :variant, o["variant"]), else: data
      hang.(body, data)
    end

  at = %{cell: cell, facing: facing.(way)}
  stands = &(Hangings.stands(view, nil, &1, others) == true)

  for type <- ~w(item_frame glow_item_frame) do
    {:ok, body} = Body.new("minecraft:" <> type)
    expect.(type, c, stands.(hang.(body, at)), c[type])
  end

  if at.facing in 2..5 do
    fit = for v <- Hanging.placeable(), stands.(hang.(painting, Map.put(at, :variant, v))), do: v
    want = for v <- c["paintings"], v in Hanging.placeable(), do: v
    expect.("paintings", c, Enum.sort(fit), Enum.sort(want))
    expect.("chosen", c, Enum.sort(Hanging.largest(fit)), Enum.sort(c["chosen"]))
  end
end

# Vanilla's own fields of every entity, which export writes beside these.
base = ~w(Motion UUID fall_distance Fire Air Pos)

for %{"type" => type} = c <- raw["saves"] do
  {:ok, body} = Body.new(type)
  {:ok, {:compound, given}} = NBT.decode(binary.(c["data"]))
  {patch, left} = EntityTag.read(type, Map.drop(given, base))
  expect.("left", c, left, %{})
  [px, py, pz] = for {:double, <<v::float-64>>} <- NBT.items(given["Pos"]), do: v
  {body, position} = body |> EntityTag.apply(patch) |> Body.settle({px, py, pz})
  {:ok, {:compound, saved}} = NBT.decode(binary.(c["save"]))
  written = EntityTag.write(body)
  expect.("save", c, Map.delete(written, "Motion"), Map.drop(saved, base))
  expect.("position", c, {position, Hanging.box(body)}, {vec.(c["position"]), vec.(c["box"])})
  expect.("pick", c, Hanging.pick(body), item.(c["pick"]))

  metadata = for {_, payload} <- Body.pairing(300, body), do: payload
  want = if c["metadata"] in [nil, "", "ac02ff"], do: [], else: [binary.(c["metadata"])]
  expect.("metadata", c, metadata, want)

  view = %{
    kind: :object,
    type: type,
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

named = {:string, "Mine"}
player = %{player: true, creative: false, type: "minecraft:player", uuid: <<1::128>>}
creative = %{player | creative: true}
mob = %{player: false, type: "minecraft:zombie", uuid: <<2::128>>}

hits = %{
  "survivor" => {:player_attack, player},
  "creative" => {:player_attack, creative},
  "mob" => {:mob_attack, mob},
  "explosion" => {:explosion, nil},
  # With no entity that blew up itself, which is no player's (`DamageSources.explosion`).
  "player_explosion" => {:explosion, player},
  "fire" => {:in_fire, nil},
  "thrown" => {:thrown, player},
  "creative_thrown" => {:thrown, creative},
  "mob_thrown" => {:thrown, mob},
  "void" => {:out_of_world, nil},
  "kill" => {:generic_kill, nil}
}

cell = {5, 70, -9}

place = fn kind, item, extra ->
  item = item && %{item | count: 1}

  {body, data} =
    case kind do
      0 -> {frame, %{facing: 2, rotation: 3, item: item}}
      1 -> {%{frame | type: "minecraft:glow_item_frame"}, %{facing: 1, rotation: 3, item: item}}
      2 -> {painting, %{facing: 5, variant: "minecraft:backyard"}}
    end

  Hanging.settle(hang.(body, Map.merge(Map.put(data, :cell, cell), extra)), cell)
end

log = fn entries -> for e <- entries, do: {hd(Map.keys(e) -- ~w(at source volume pitch)), e} end

read_log = fn case ->
  for {kind, e} <- log.(case["log"]) do
    case kind do
      "sound" -> {:sound, e["sound"], e["source"], vec.(e["at"]), e["volume"], e["pitch"]}
      "item" -> {:item_at, vec.(e["at"]), item.(e["item"])}
      "signal" -> :signal
    end
  end
end

sorted = fn list -> Enum.sort(list) end

for %{"kind" => kind, "flags" => flags, "source" => source, "rules" => rules} = c <- raw["hits"] do
  extra = %{invulnerable: (flags &&& 2) != 0}
  extra = if kind < 2, do: Map.put(extra, :fixed, (flags &&& 1) != 0), else: extra
  {body, position} = place.(kind, item.(c["item"]), extra)
  body = if (flags &&& 4) != 0, do: %{body | custom_name: named}, else: body
  {type, attacker} = hits[source]
  hit = %{source: DamageSource.new(type), amount: 1.0, attacker: attacker}
  rules = %{mob_griefing: (rules &&& 1) == 0, entity_drops: (rules &&& 2) == 0}
  {change, outcome} = Hanging.hit(body, position, hit, rules)

  {left, removed, drops} =
    case change do
      :keep -> {body, false, []}
      {:shed, left, drops} -> {left, false, drops}
      {:break, drops} -> {%{body | data: Map.put(body.data, :item, nil)}, true, drops}
    end

  drops = if rules.entity_drops, do: drops, else: []
  got = Map.get(outcome, :feedback, []) ++ drops
  want = read_log.(c)
  expect.("hurt", c, {outcome.hurt, removed}, {c["hurt"], c["removed"]})
  expect.("hit log", c, sorted.(got), sorted.(want -- List.duplicate(:signal, 9)))
  # A frame gone or changed tells comparators (`Hangings.frames_changed/1`).
  signals =
    kind < 2 and
      if(removed, do: not body.data.fixed, else: Hanging.signal(left) != Hanging.signal(body))

  expect.("signal", c, signals, :signal in want)
  if kind < 2 and not removed, do: expect.("left", c, left.data.item, item.(c["left"]))
end

for %{"kind" => kind} = c when kind < 2 <- raw["uses"] do
  {body, position} = place.(kind, item.(c["item"]), %{fixed: c["fixed"]})
  held = item.(c["held"])

  {left, sounds, taken} =
    case Hanging.use(body, position, held) do
      {:ok, left, sound, taken} -> {left, [sound], taken}
      :pass -> {body, [], false}
    end

  after_use =
    if taken and not c["creative"],
      do: if(held.count > 1, do: %{held | count: held.count - 1}),
      else: held

  expect.(
    "use",
    c,
    {after_use, left.data.item, left.data.rotation, Hanging.signal(left)},
    {item.(c["after"]), item.(c["left"]), c["rotation"], c["output"]}
  )

  expect.("use log", c, sounds, read_log.(c) -- List.duplicate(:signal, 9))
end

counts = for key <- ~w(boxes walls saves hits uses), do: "#{length(raw[key])} #{key}"
IO.puts("hangings: #{Enum.join(counts, ", ")} equal vanilla's")
