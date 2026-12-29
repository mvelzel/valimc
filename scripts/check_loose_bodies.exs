# VMC-097k: the physics kernel's ticks of items, orbs, primed TNT and falling
# blocks against vanilla's (`LooseBodiesOracle`), each from vanilla's own state
# before it: where it goes, what slows its next move and what it met.
alias Valimc.Physics.Kernel
alias Valimc.World.View
Valimc.Data.BlockFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()

true =
  raw["version"] == Valimc.Data.Version.minecraft() and
    raw["server_sha1"] == Valimc.Data.Version.server_sha1()

# The blocks around a body's move.
around = fn blocks, %{"position" => p, "velocity" => v} ->
  [xs, ys, zs] =
    for {at, by} <- Enum.zip(p, v), do: floor(at + min(by, 0) - 3)..floor(at + max(by, 0) + 3)

  for x <- xs, y <- ys, z <- zs, into: %{}, do: {{x, y, z}, Map.get(blocks, {x, y, z}, 0)}
end

vec = fn list -> list && List.to_tuple(list) end
stuck = fn list -> if Enum.all?(list, &(&1 == 0)), do: nil, else: List.to_tuple(list) end
mushrooms = MapSet.new(Valimc.Data.Blocks.states("shelf_mushroom"))

# How far a fall counts on the block it ends on (`Block.fallOn`).
landing = fn
  nil ->
    nil

  {ground, fallen} ->
    {:ok, call} = Valimc.Living.Landing.call(ground, fallen, false)
    call && call.distance
end

nothing = %{slid: false, bounced: nil, bubbles: [], splash: nil}

step = fn view, kind, %{"before" => b, "draws" => draws} = row ->
  {position, velocity, slows} = {vec.(b["position"]), vec.(b["velocity"]), stuck.(b["stuck"])}

  case kind do
    "item" ->
      flags = {b["on_ground"], b["no_gravity"], b["wet"], b["first"]}
      world = {false, List.first(draws, 0)}

      {:ok, [result]} =
        Kernel.items(view, [{position, velocity, flags, slows, b["fall"]}], nil, world)

      with {:ok, to, v, {ground, _, wet, fallen}, _, slowed, met} <- result,
           do: {to, v, ground, slowed, wet, fallen, nil, met || nothing}

    "orb" ->
      [low, time] = for key <- ~w(uuid time), do: String.to_integer(row[key])
      jump = Valimc.Entity.OrbMotion.hop(<<0::64, low::64>>, time)
      push = List.first(draws, 0)
      flags = {b["on_ground"], b["no_gravity"], b["wet"]}
      orb = {position, velocity, flags, slows, b["fall"], vec.(row["target"]), jump}
      {:ok, [result]} = Kernel.orbs(view, [orb], nil, {false, push})

      with {:ok, to, v, {ground, _, wet, fallen}, _, slowed, met} <- result,
           do: {to, v, ground, slowed, wet, fallen, nil, met || nothing}

    _ ->
      flags = {b["on_ground"], b["no_gravity"], {b["wet"], b["lava"]}}
      body = {position, velocity, flags, slows, b["fall"], String.to_existing_atom(kind)}
      {:ok, [result]} = Kernel.block_bodies(view, [body], nil)

      with {:ok, to, v, {ground, _, fallen, fell, {wet, lava}}, slowed, met} <- result do
        # Lava counts for the TNT alone, which looks.
        ^lava = row["after"]["lava"]
        {to, v, ground, slowed, wet, fallen, landing.(fell), met || nothing}
      end
  end
end

compare = fn kind, row, got ->
  a = row["after"]
  # A block that lands also slows down before it goes.
  landed = kind == "falling_block" and a["on_ground"]
  {to, v, ground, slowed, wet, fallen, fell, met} = got
  loud = kind in ["orb", "falling_block"] and met.bounced != nil

  checks = [
    position: {to, vec.(a["position"])},
    velocity: if(landed, do: {nil, nil}, else: {v, vec.(a["velocity"])}),
    on_ground: {ground, a["on_ground"]},
    stuck: {slowed, stuck.(a["stuck"])},
    wet: {wet, a["wet"]},
    fallen: {fallen, a["fall"]},
    fell: if(kind == "falling_block", do: {fell, row["fell"]}, else: {nil, nil}),
    splash: {met.splash, vec.(row["splash"])},
    bounced: {met.bounced != nil, row["bounced"]},
    bubbles: {met.bubbles, Enum.map(row["bubbles"], &List.to_tuple/1)},
    mushrooms:
      {if(loud and MapSet.member?(mushrooms, elem(met.bounced, 1)),
         do: [elem(met.bounced, 0)],
         else: []
       ), Enum.map(row["mushrooms"], &List.to_tuple/1)}
  ]

  for {name, {ours, vanilla}} <- checks, ours != vanilla, do: {name, ours, vanilla}
end

{count, wrong} =
  Enum.reduce(raw["scenes"], {0, []}, fn scene, acc ->
    blocks =
      for [x, y, z, state] <- scene["blocks"], into: %{}, do: {{x, y, z}, state}

    {_, acc} =
      Enum.reduce(scene["steps"], {blocks, acc}, fn step_rows, {blocks, acc} ->
        Enum.zip(scene["kinds"], step_rows)
        |> Enum.reduce({blocks, acc}, fn
          {_kind, nil}, acc ->
            acc

          {kind, row}, {blocks, {count, wrong}} ->
            case step.(View.of(around.(blocks, row["before"])), kind, row) do
              got when tuple_size(got) == 8 ->
                case compare.(kind, row, got) do
                  [] -> {count + 1, wrong}
                  differs -> {count + 1, [{scene["name"], kind, differs, row} | wrong]}
                end

              other ->
                {count + 1, [{scene["name"], kind, other, row} | wrong]}
            end
            |> then(fn acc ->
              {Enum.reduce(row["broken"], blocks, &Map.put(&2, List.to_tuple(&1), 0)), acc}
            end)
        end)
      end)

    acc
  end)

if wrong != [] do
  for {name, kind, differs, row} <-
        Enum.reverse(wrong)
        |> Enum.uniq_by(&{elem(&1, 1), Enum.map(elem(&1, 2), fn d -> elem(d, 0) end)}),
      do: IO.puts("#{name} #{kind}: #{inspect(differs)}\n  #{inspect(row, limit: :infinity)}")

  raise "#{length(wrong)} of #{count} ticks differ from vanilla's: " <>
          inspect(
            Enum.frequencies_by(wrong, fn {_, kind, d, _} ->
              {kind, is_list(d) && Enum.map(d, &elem(&1, 0))}
            end)
          )
end

IO.puts("PASS: #{count} ticks of items, orbs, primed TNT and falling blocks equal vanilla's")
