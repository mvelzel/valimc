# VMC-051c3: displays, interactions and markers against vanilla's
# (`DisplayOracle`): their entity data in NBT and on the wire, their boxes and
# the parts a transformation given as a matrix comes apart in.
alias Valimc.Data.NBT
alias Valimc.Entity.{Body, EntityData}
Valimc.Data.BlockFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()
binary = fn hex -> Base.decode16!(hex, case: :lower) end

bits = fn hex ->
  <<v::float-64>> = binary.(hex)
  v
end

expect = fn what, case, got, want ->
  if got != want do
    {:ok, given} = NBT.decode(binary.(case["data"]))

    {got, want} =
      if is_map(got) and is_map(want),
        do:
          {Map.reject(got, &(want[elem(&1, 0)] == elem(&1, 1))),
           Map.reject(want, &(got[elem(&1, 0)] == elem(&1, 1)))},
        else: {got, want}

    IO.puts(
      :stderr,
      "#{what} of #{case["type"]} #{Valimc.Text.Snbt.to_string(given)}\n  got  #{inspect(got, limit: 200)}\n  want #{inspect(want, limit: 200)}"
    )

    System.halt(1)
  end
end

at = {5.25, 70.5, -8.75}
{data_id, _} = Valimc.Protocol.EntityPackets.metadata(300, no_gravity: true)

negative = <<0x80000000::32>>
unturned = <<14, 40, negative::binary, negative::binary, negative::binary, 1.0::float-32>>

{:ok, fresh} = Body.new("minecraft:block_display")
unmoved = Valimc.Entity.EntityTag.write(fresh)["transformation"]

for part <- ["saves", "matrices"], c <- raw[part] do
  {:ok, {:compound, given}} = NBT.decode(binary.(c["data"]))
  {:ok, [{record, _}]} = EntityData.made(c["type"], given, at, <<3::64, 4::64>>)
  {:ok, {:compound, saved}} = NBT.decode(binary.(c["save"]))
  # Numbers that are none, of a rotation without length, are no transformation here.
  {:compound, parts} = saved["transformation"] || {:compound, %{}}
  floats = for {_, list} <- parts, tag <- NBT.items(list), do: NBT.to_double(tag)
  none = not Enum.all?(floats, &is_float/1)
  saved = if none, do: Map.put(saved, "transformation", unmoved), else: saved
  expect.("save", c, Map.delete(EntityData.of(record), "UUID"), Map.delete(saved, "UUID"))
  {:ok, body} = Body.restore(record)
  {_, _, eye} = Body.dimensions(body)
  <<want::float-32>> = <<c["eye"]::float-32>>
  box = c["box"] |> Enum.map(bits) |> List.to_tuple()
  expect.("box", c, {Body.box(body, at), eye}, {box, want})
  metadata = for {^data_id, payload} <- Body.pairing(300, body), do: payload
  metadata = if none, do: [], else: metadata

  # Vanilla also sends a rotation of nothing for its zeros' signs.
  want = String.replace(binary.(c["metadata"]), unturned, "")
  want = if none or want == <<0xAC, 2, 0xFF>>, do: [], else: [want]
  # The fields of a text come in no order.
  sorted = fn list -> for b <- list, do: b |> :binary.bin_to_list() |> Enum.sort() end
  order = if c["type"] == "minecraft:text_display", do: sorted, else: & &1
  expect.("metadata", c, order.(metadata), order.(want))
end

IO.puts(
  "displays: #{length(raw["saves"])} saves, #{length(raw["matrices"])} matrices equal vanilla's"
)
