# Campfires (VMC-032c6d) against vanilla's `CampfireBlockEntity`: each
# script of `placeFood`, `cookTick` (lit) and `cooldownTick` (unlit) leaves the
# same slots, progress, totals, drops and placements after every step, and the
# same update tag (`getUpdateTag`) for clients.
alias Valimc.Blocks.Campfire
alias Valimc.Protocol.{ItemStack, ItemTypes}
[path] = System.argv()
cases = path |> File.read!() |> JSON.decode!()

named = %{"minecraft:custom_name" => {:string, "Named"}}

spec = fn
  nil ->
    nil

  %ItemStack{item_id: id, count: count, components: components} ->
    [ItemTypes.item(id)["name"], count, Map.has_key?(components, "minecraft:custom_name")]
end

steps =
  for {c, n} <- Enum.with_index(cases), reduce: 0 do
    total ->
      Enum.zip(c["ops"], c["states"])
      |> Enum.reduce(%Campfire{}, fn {op, expected}, campfire ->
        {campfire, extra, drops} =
          case op do
            ["place", item, count, name] ->
              stack = %ItemStack{
                item_id: ItemTypes.id(item),
                count: count,
                components: if(name, do: named, else: %{})
              }

              input = Campfire.input?(stack)

              case input && Campfire.place_food(campfire, stack) do
                {:ok, next} ->
                  {next, %{"input" => true, "placed" => true, "held" => count - 1}, []}

                _ ->
                  {campfire, %{"input" => input, "placed" => false, "held" => count}, []}
              end

            ["lit", ticks] ->
              Enum.reduce(1..ticks, {campfire, %{}, []}, fn _, {c, extra, drops} ->
                {c, made} = Campfire.cook_tick(c)
                {c, extra, drops ++ made}
              end)

            ["unlit", ticks] ->
              {Enum.reduce(1..ticks, campfire, fn _, c -> Campfire.cooldown_tick(c) end), %{}, []}
          end

        update = expected["update"] |> Base.decode16!(case: :lower) |> Valimc.Data.NBT.decode()
        ours = campfire |> Campfire.update_tag() |> Valimc.Data.NBT.decode()

        actual =
          Map.merge(extra, %{
            "slots" => for(s <- Tuple.to_list(campfire.slots), do: spec.(s)),
            "progress" => Tuple.to_list(campfire.progress),
            "totals" => Tuple.to_list(campfire.totals),
            "drops" => Enum.map(drops, spec)
          })

        wanted = Map.delete(expected, "update")

        if actual != wanted or ours != update do
          IO.puts(
            "FAIL: script #{n} after #{inspect(op)}\n  vanilla #{inspect(wanted)} #{inspect(update)}\n  ours    #{inspect(actual)} #{inspect(ours)}"
          )

          System.halt(1)
        end

        campfire
      end)

      total + length(c["ops"])
  end

IO.puts(
  "PASS: #{length(cases)} vanilla campfire scripts (#{steps} steps): placements, cooking, cooling, drops and update tags."
)
