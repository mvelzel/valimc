# Crafters (VMC-032c6e) against vanilla's `CrafterBlockEntity` and
# `CrafterBlock.dispenseFrom`: each script's grid, disabled slots, signal,
# crafting ticks and state, spawned items, level events and front hopper
# after every step, replayed through `Valimc.Blocks.Crafter` and the hoppers'
# `ItemTransfer` as the owner runs them (the result and remainders into the
# hopper in front, the rest out of the front with 1049 and 2010).
alias Valimc.Blocks.{Crafter, ItemTransfer}
alias Valimc.Protocol.{ItemStack, ItemTypes}

[path] = System.argv()
cases = path |> File.read!() |> JSON.decode!()

block = Valimc.Data.Blocks.state("crafter", %{"orientation" => "east_up"})
data = Crafter.front_data(block)

stack = fn name, count -> ItemStack.new(String.replace_prefix(name, "minecraft:", ""), count) end

spec = fn
  nil ->
    nil

  %ItemStack{item_id: id, count: count} ->
    [ItemTypes.item(id)["name"] || "minecraft:#{id}", count]
end

hopper = fn -> %{kind: :hopper, slots: Tuple.duplicate(nil, 5), cooldown: -1, order: 1} end

eject = fn world, item ->
  {front, rest} =
    case world.front do
      nil ->
        {nil, item}

      front ->
        front |> ItemTransfer.add(item, :west) |> then(fn {next, rest, _} -> {next, rest} end)
    end

  if rest,
    do: %{
      world
      | front: front,
        drops: world.drops ++ [rest],
        events: world.events ++ [[1049, 0], [2010, data]]
    },
    else: %{world | front: front}
end

step = fn world, op ->
  world = %{world | drops: [], events: []}

  case op do
    ["set", slot, name, count] ->
      %{
        world
        | crafter: %{
            world.crafter
            | slots: put_elem(world.crafter.slots, slot, stack.(name, count))
          }
      }

    ["toggle", slot, enabled] ->
      %{world | crafter: Crafter.set_slot_state(world.crafter, slot, enabled)}

    ["hopper", name, count] ->
      crafter =
        Enum.reduce(1..count, world.crafter, fn _, acc ->
          {next, _rest, _} = ItemTransfer.add(acc, stack.(name, 1), :up)
          next
        end)

      %{world | crafter: crafter}

    ["front", "hopper"] ->
      %{world | front: hopper.()}

    ["front", "none"] ->
      %{world | front: nil}

    ["fill_front", name, count] ->
      %{world | front: %{world.front | slots: Tuple.duplicate(stack.(name, count), 5)}}

    ["craft"] ->
      case Crafter.craft(world.crafter) do
        :none ->
          %{world | events: [[1050, 0]]}

        {:ok, _, result, remainders, next} ->
          world = %{world | block: Crafter.with_crafting(world.block, true)}
          world = Enum.reduce([result | remainders], world, &eject.(&2, &1))
          %{world | crafter: %{world.crafter | slots: next.slots, ticks: next.ticks}}
      end

    ["tick", n] ->
      {crafter, block} =
        Enum.reduce(1..n, {world.crafter, world.block}, fn _, {c, b} -> Crafter.tick(c, b) end)

      %{world | crafter: crafter, block: block}
  end
end

steps =
  for row <- cases, reduce: 0 do
    count ->
      initial = %{crafter: Crafter.new(), block: block, front: nil, drops: [], events: []}

      Enum.zip(row["ops"], row["states"])
      |> Enum.reduce({initial, count}, fn {op, expected}, {world, n} ->
        world = step.(world, op)

        actual = %{
          "slots" => Enum.map(Tuple.to_list(world.crafter.slots), spec),
          "disabled" => for(i <- 0..8, Crafter.disabled?(world.crafter.disabled, i), do: i),
          "signal" => Crafter.signal(world.crafter),
          "ticks" => world.crafter.ticks,
          "crafting" => Crafter.crafting?(world.block),
          "drops" => Enum.map(world.drops, spec),
          "events" => world.events,
          "front" => world.front && Enum.map(Tuple.to_list(world.front.slots), spec)
        }

        unless actual == expected,
          do:
            raise(
              "crafter step #{inspect(op)} of #{inspect(row["ops"])}: #{inspect(actual)}, vanilla #{inspect(expected)}"
            )

        {world, n + 1}
      end)
      |> elem(1)
  end

IO.puts("PASS: #{length(cases)} vanilla crafter scripts (#{steps} steps)")
