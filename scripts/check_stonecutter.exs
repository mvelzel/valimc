# The stonecutter (VMC-034p) against vanilla's menu: clicks and buttons through
# the click engine and `Valimc.Menus.Stonecutter`, what they count and name, and
# the packet with the recipes a client holds.
#
#   mix run --no-start scripts/check_stonecutter.exs TRACES.json PACKET
alias Valimc.Menus.{Click, Inventory, Menu, Recipes, Stonecutter}
alias Valimc.Protocol.{ItemStack, ItemTypes}

[traces, packet] = System.argv()

{_id, body} = Recipes.packet()

unless body |> IO.iodata_to_binary() |> Base.encode16(case: :lower) == File.read!(packet),
  do: raise("the recipes a client gets differ")

stack = fn
  "" ->
    nil

  hex ->
    {:ok, stack} = hex |> Base.decode16!(case: :lower) |> ItemStack.decode()
    stack
end

key = fn stack -> stack && ItemStack.normalize(stack) end

# Window slots 0..37 and the offhand.
load = fn slots, creative ->
  [input, _result | held] = Enum.map(slots, stack)

  held =
    for {stack, index} <- Enum.with_index(held, 9),
        stack != nil,
        into: %{},
        do: {index, stack}

  %{Inventory.new(creative) | slots: held, payments: {input}}
end

seen = fn choice, inventory ->
  {input} = inventory.payments

  [key.(input), key.(Stonecutter.result(choice, input))] ++
    Enum.map(9..45, &key.(Inventory.get(inventory, &1)))
end

# What vanilla counts and which recipe it names.
noted = fn notes ->
  Enum.reduce(notes, {nil, 0}, fn note, {name, count} ->
    case String.split(note, " of ") do
      [recipe, _stacks] ->
        {recipe, count}

      [counted] ->
        {name, count + (counted |> String.split(" ") |> List.last() |> String.to_integer())}
    end
  end)
end

# All of a result thrown out goes on in steps, as in the player's session.
plan = fn plan, menu, inventory, click, drops ->
  {:ok, nil, next, batch} =
    Click.plan(menu, nil, inventory, click.action, click.slot, click.button)

  if Click.again?(menu, inventory, next, click, batch),
    do: plan.(plan, menu, next, click, drops ++ batch),
    else: {next, drops ++ batch}
end

step = fn step, {choice, inventory} ->
  if step["action"] == "button" do
    case Stonecutter.choose(choice, step["slot"]) do
      {:ok, choice} -> {choice, inventory, [], {nil, 0}}
      :error -> {choice, inventory, [], {nil, 0}}
    end
  else
    action = String.to_existing_atom(step["action"])
    click = %{action: action, slot: step["slot"], button: step["button"]}
    {next, drops} = plan.(plan, Menu.stonecutter(choice), inventory, click, [])
    {input} = inventory.payments

    counted =
      case Stonecutter.cut(choice, click, input, elem(next.payments, 0), drops) do
        {recipe, count} -> {recipe.name, count}
        nil -> {nil, 0}
      end

    {Stonecutter.slots_changed(choice, elem(next.payments, 0)), next, drops, counted}
  end
end

traces = traces |> File.read!() |> JSON.decode!()

check = fn {trace, number} ->
  inventory = load.(trace["before"], trace["creative"])
  {input} = inventory.payments

  start =
    {if(input,
       do: Stonecutter.slots_changed(Stonecutter.fresh(), input),
       else: Stonecutter.fresh()
     ), inventory}

  Enum.reduce(Enum.with_index(trace["steps"]), start, fn {row, at}, {_, before} = state ->
    {{index, _, shown} = choice, inventory, drops, counted} = step.(row, state)
    thrown = not (row["action"] == "quick_move" and row["slot"] == 1)

    ours = {
      index,
      length(shown),
      seen.(choice, inventory),
      key.(inventory.carried),
      Enum.map(drops, &{key.(&1), thrown}),
      counted
    }

    theirs = {
      row["index"],
      row["shown"],
      Enum.map(row["slots"], &key.(stack.(&1))),
      key.(stack.(row["carried"])),
      Enum.map(row["dropped"], fn [hex, thrown] -> {key.(stack.(hex)), thrown} end),
      noted.(row["notes"])
    }

    if ours != theirs do
      differ =
        for {a, b, place} <- Enum.zip([Tuple.to_list(ours), Tuple.to_list(theirs), 0..5]),
            a != b,
            do:
              {place,
               if(place == 2,
                 do: Enum.reject(Enum.zip(a, b), fn {x, y} -> x == y end),
                 else: {a, b}
               )}

      raise(
        "trace #{number} step #{at}: #{row["action"]} #{row["button"]} on #{row["slot"]} of " <>
          "#{inspect(before.payments)} with #{inspect(before.carried)}: #{inspect(differ)}"
      )
    end

    {choice, inventory}
  end)
end

traces |> Enum.with_index() |> Task.async_stream(check, timeout: :infinity) |> Stream.run()

stones = Enum.count(0..(ItemTypes.count() - 1), &(Recipes.stonecutting(&1) != []))

IO.puts(
  "PASS: #{length(traces)} traces of 40 steps at a stonecutter and the recipes of #{stones} stones"
)
