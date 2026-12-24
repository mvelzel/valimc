# VMC-034t: brushes against vanilla's (`BrushOracle`): when a use brushes, with
# which sound and when it ends, and suspicious blocks brushed and left alone.
alias Valimc.Blocks.Brushable
alias Valimc.Data.Blocks
alias Valimc.Physics.Clip
Valimc.Data.BlockFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()

vec = fn list ->
  list
  |> Enum.map(fn hex ->
    <<v::float-64>> = Base.decode16!(hex, case: :lower)
    v
  end)
  |> List.to_tuple()
end

expect = fn what, case, got, want ->
  if got != want do
    IO.puts(:stderr, "#{what}: #{inspect(case, limit: 40, printable_limit: 600)}")
    IO.puts(:stderr, "  got #{inspect(got, limit: 80)}\n  want #{inspect(want, limit: 80)}")
    System.halt(1)
  end
end

at = {5, 70, -9}
eye = {5.5, 71 + 1.6200000047683716, -8.5}

for %{"block" => name, "ticks" => ticks} <- raw["uses"] do
  state = Blocks.default_state(name)
  to = put_elem(eye, 1, elem(eye, 1) - 4.5)
  read = &if(&1 == at, do: state, else: 0)
  hit = Clip.clip(eye, to, :none, read, :collider)

  ours =
    if hit.miss do
      [%{"left" => Brushable.ticks(), "released" => true}]
    else
      for left <- Brushable.ticks()..1//-1, Brushable.stroke?(left) do
        sound = Brushable.sound(state) <> " block true 1.0 1.0"
        %{"left" => left, "released" => false, "sound" => sound, "at" => {5.5, 70.5, -8.5}}
      end
    end

  theirs = for t <- ticks, do: if(t["at"], do: %{t | "at" => vec.(t["at"])}, else: t)
  expect.("use", name, ours, theirs)
end

for %{"steps" => steps, "state" => state, "start" => start} = row <- raw["digs"] do
  case = Map.delete(row, "steps")

  steps
  |> Enum.with_index(start + 1)
  |> Enum.reduce({state, nil}, fn {[face, wears, after_, side, look, seen], now}, {state, dig} ->
    {state, dig} =
      if dig && dig.look && dig.look <= now do
        dig = Brushable.check(dig, now)
        {Brushable.dusted(state, dig), dig}
      else
        {state, dig}
      end

    {state, dig, done} =
      if face >= 0 do
        case Brushable.brush(dig || %Brushable{}, now, face) do
          {:waits, dig} -> {state, dig, false}
          {:brushed, dig} -> {Brushable.dusted(state, dig), dig, false}
          {:done, dig} -> {Brushable.into(state), dig, true}
        end
      else
        {state, dig, false}
      end

    ours = {state, done, (dig && dig.face) || -1, (not done && dig && dig.look) || -1}
    expect.("dig at #{now}", case, ours, {after_, wears, side, look})

    if done do
      {_, before} = {state, Brushable.dusted(row["state"], dig)}
      expect.("event", case, "3008 5, 70, -9 #{before}", seen["event"])

      if row["count"] > 0 do
        stack = Valimc.Protocol.ItemStack.new("emerald", row["count"])
        out = {Brushable.out(at, dig.face), Brushable.split(stack, seen["split"]).count}
        expect.("item", case, out, {vec.(seen["item_at"]), seen["count"]})

        expect.("motion", case, {vec.(seen["velocity"]), seen["waits"]}, {{0.0, 0.0, 0.0}, false})
      else
        expect.("no item", case, seen["count"], nil)
      end
    end

    {state, dig}
  end)
end

steps = raw["digs"] |> Enum.map(&length(&1["steps"])) |> Enum.sum()
IO.puts("brushing: #{length(raw["uses"])} uses and #{length(raw["digs"])} digs, #{steps} ticks")
