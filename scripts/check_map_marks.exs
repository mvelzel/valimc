# VMC-051d1: the marks of maps several players carry equal vanilla's after
# every tick (MapOracle marks), and what our packets show each player are the
# map's marks of at most five ticks ago: vanilla's own packets show the same
# once nothing moved for so long. The map saves as vanilla's does.
alias Valimc.Data.{BuiltinRegistries, NBT}
alias Valimc.Protocol.{ItemData, ItemStack, Wire}
alias Valimc.World.Maps.{MapData, MapHolders}

[path] = System.argv()
%{"scenes" => scenes} = path |> File.read!() |> JSON.decode!()
hex = &Base.decode16!(&1, case: :lower)
signed = fn <<n::signed-8>> -> n end

# The marks a client shows after `packet`, `shown` before it, once its whole
# picture of colours has come.
read = fn packet, shown, id, scale, ours? ->
  {^id, <<^scale, 0, rest::binary>>} = Wire.take_varint(packet)

  {marks, rest} =
    case rest do
      <<0, rest::binary>> ->
        {shown, rest}

      <<1, rest::binary>> ->
        {count, rest} = Wire.take_varint(rest)

        {list, rest} =
          Enum.map_reduce(List.duplicate(0, count), rest, fn _, rest ->
            {type, <<x::binary-1, y::binary-1, turn, 0, rest::binary>>} = Wire.take_varint(rest)
            name = BuiltinRegistries.name("minecraft:map_decoration_type", type)
            {{name, signed.(x), signed.(y), turn}, rest}
          end)

        {Enum.sort(list), rest}
    end

  case rest do
    <<0>> ->
      :ok

    <<w, h, _, _, rest::binary>> ->
      {size, <<_::binary>>} = {w * h, rest}
      {^size, _} = Wire.take_varint(rest)
  end

  # Vanilla keeps who dropped the map until someone else carries it.
  if ours? and shown == :nothing and (rest == <<0>> or marks == :nothing),
    do: raise("no picture at first")

  marks
end

counts =
  for {scene, n} <- Enum.with_index(scenes) do
    data =
      struct!(
        MapData.fresh(scene["dimension"], scene["x"], scene["z"], scene["scale"]),
        tracking: scene["tracking"],
        unlimited: scene["unlimited"]
      )

    if {data.x, data.z} != {scene["x"], scene["z"]}, do: raise("scene #{n}: another centre")
    id = scene["id"]
    players = 1..length(hd(scene["ticks"])["players"])
    start = {%MapHolders{id: id, data: data}, [], %{}, %{}, 0}

    {map, _, _, _, compared} =
      Enum.reduce(scene["ticks"], start, fn tick, {map, truths, ours, theirs, compared} ->
        carriers =
          for {%{"carries" => true} = p, i} <- Enum.with_index(tick["players"], 1),
              into: %{} do
            {:ok, tag} = NBT.decode(hex.(p["stack"]))
            {:ok, stack} = ItemData.stack(tag)

            {i,
             %{
               name: "Fighter#{i}",
               dimension: scene["dimension"],
               at: {p["x"], p["z"]},
               yaw: p["yaw"],
               count: 1,
               held: 0,
               hidden: p["hidden"],
               frames: [],
               connection: nil,
               marks: ItemStack.component(stack, "minecraft:map_decorations") || []
             }}
          end

        map = Enum.reduce(Enum.sort(Map.keys(carriers)), map, &MapHolders.join(&2, &1))
        {map, packets} = MapHolders.tick(map, carriers, tick["time"], fn d, _, _ -> {d, nil} end)

        # Who hides is on the map only for themselves; vanilla puts them on and
        # takes them off again as each player ticks.
        hidden = for {_, %{hidden: true, name: name}} <- carriers, do: name

        marks =
          for {key, {_, {type, x, y, turn, nil}}} <- map.data.marks,
              into: %{},
              do: {key, [type, x, y, turn]}

        gone = for i <- players, not is_map_key(carriers, i), do: "Fighter#{i}"
        # Vanilla forgets who dropped the map when the next one looks.
        vanilla = if carriers == %{}, do: Map.drop(tick["marks"], gone), else: tick["marks"]

        # The holder after one who left keeps their old mark when someone next
        # looks: `tickCarriedBy` skips them in its list.
        looked = Enum.find(truths, %{}, fn truth -> Enum.any?(Map.values(truth)) end)
        left = Enum.any?(looked, fn {i, seen} -> seen && not is_map_key(carriers, i) end)

        if not left and Map.drop(marks, hidden) != Map.drop(vanilla, hidden),
          do: raise("scene #{n}: marks #{inspect(marks)}, vanilla #{inspect(vanilla)}")

        truth =
          for i <- players, into: %{} do
            seen = Map.drop(marks, hidden -- ["Fighter#{i}"])

            {i,
             is_map_key(carriers, i) &&
               seen |> Map.values() |> Enum.map(&List.to_tuple/1) |> Enum.sort()}
          end

        truths = [truth | truths]

        show = fn before, packets, ours? ->
          for i <- players, into: %{} do
            shown = if is_map_key(carriers, i), do: Map.get(before, i, :nothing), else: :nothing
            mine = for {^i, packet} <- packets, do: packet
            {i, Enum.reduce(mine, shown, &read.(&1, &2, id, scene["scale"], ours?))}
          end
        end

        ours =
          show.(
            ours,
            for({i, {_, payload}} <- packets, do: {i, IO.iodata_to_binary(payload)}),
            true
          )

        theirs =
          show.(
            theirs,
            for({%{"packet" => p}, i} <- Enum.with_index(tick["players"], 1), do: {i, hex.(p)}),
            false
          )

        compared =
          for {i, _} <- carriers, reduce: compared do
            compared ->
              lately = truths |> Enum.take(6) |> Enum.map(& &1[i])

              if ours[i] not in lately,
                do:
                  raise(
                    "scene #{n}, player #{i}: shows #{inspect(ours[i])}, not one of #{inspect(lately)}"
                  )

              if length(lately) == 6 and length(Enum.uniq(lately)) == 1 do
                if theirs[i] != ours[i],
                  do:
                    raise(
                      "scene #{n}, player #{i}: #{inspect(ours[i])}, vanilla #{inspect(theirs[i])}"
                    )

                compared + 1
              else
                compared
              end
          end

        {map, truths, ours, theirs, compared}
      end)

    {:ok, saved} = NBT.decode(hex.(scene["saved"]))
    if MapData.to_tag(map.data) != saved, do: raise("scene #{n}: saved otherwise")
    {:ok, again} = MapData.from_tag(saved)
    if MapData.header(again) != MapData.header(map.data), do: raise("scene #{n}: read otherwise")
    compared
  end

if Enum.sum(counts) < 500, do: raise("too few packets compared: #{Enum.sum(counts)}")

IO.puts(
  "PASS: the marks of #{length(scenes)} maps equal vanilla's over #{length(scenes) * 64} ticks, " <>
    "and what its packets show at #{Enum.sum(counts)} resting player ticks"
)
