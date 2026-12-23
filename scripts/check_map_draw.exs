# VMC-051d1: maps draw what vanilla's `MapItem.update` draws over a vanilla
# world (MapOracle draw), tick by tick: the same area of chunks with the same
# changed columns, published as snapshots, repeats in every direction.
alias Valimc.Data.{Grid, NBT}
alias Valimc.Native
alias Valimc.Storage.Anvil.{Chunk, RegionFile}
alias Valimc.World.Blocks
alias Valimc.World.Maps.MapData

[chunks_path, draw_path] = System.argv()
Valimc.Data.BlockFacts.install!()
rows = (chunks_path |> File.read!() |> JSON.decode!())["chunks"]

%{"area" => [x0, z0, size], "edits" => edits, "scenes" => scenes} =
  draw_path |> File.read!() |> JSON.decode!()

files = Map.new(rows, &{&1["path"], nil}) |> Map.keys() |> Map.new(&{&1, File.read!(&1)})

images =
  for %{"x" => cx, "z" => cz} = row <- rows,
      cx in x0..(x0 + size - 1),
      cz in z0..(z0 + size - 1),
      into: %{} do
    bytes = files[row["path"]]
    {:ok, region} = RegionFile.coords(row["path"])
    slot = Enum.find(RegionFile.slots(bytes), &(elem(&1, 0) == row["index"]))
    {:ok, nbt} = RegionFile.chunk(bytes, slot, {Path.dirname(row["path"]), region})
    {:ok, tag} = NBT.read(nbt)
    {{:ok, %{sections: specs}}, _} = Chunk.column(tag)
    {:ok, image} = Native.column_image_of(specs)
    {{cx, cz}, image}
  end

edits =
  Enum.group_by(edits, fn [x, _, z, _] -> {Bitwise.bsr(x, 4), Bitwise.bsr(z, 4)} end)

tile = fn cx, cz -> {x0 + Integer.mod(cx - x0, size), z0 + Integer.mod(cz - z0, size)} end

# Every section a scene can see, its chunks copies of the area's.
sections =
  for %{"ticks" => ticks} <- scenes, reduce: MapSet.new() do
    seen ->
      {xs, zs} = {Enum.map(ticks, &hd/1), Enum.map(ticks, &Enum.at(&1, 1))}

      for cx <- floor((Enum.min(xs) - 160) / 16)..floor((Enum.max(xs) + 160) / 16),
          cz <- floor((Enum.min(zs) - 160) / 16)..floor((Enum.max(zs) + 160) / 16),
          into: seen,
          do: Grid.region_key({cx, cz})
  end

side = Grid.region_size()

snapshots =
  sections
  |> Task.async_stream(
    fn {rx, rz} = key ->
      chunks =
        for cx <- (rx * side)..(rx * side + side - 1),
            cz <- (rz * side)..(rz * side + side - 1),
            do: {cx, cz}

      changed =
        for {cx, cz} <- chunks,
            {tx, tz} = from = tile.(cx, cz),
            [x, y, z, state] <- Map.get(edits, from, []),
            into: %{},
            do: {{x + (cx - tx) * 16, y, z + (cz - tz) * 16}, state}

      {:ok, blocks} =
        Blocks.new(
          key,
          changed,
          Map.new(chunks, fn {cx, cz} = c -> {c, images[tile.(cx, cz)]} end)
        )

      {:ok, handles} =
        Native.snapshot_publish(blocks.ref, for({cx, cz} <- chunks, do: {cx, cz, nil}), 1)

      Enum.zip(chunks, handles)
    end,
    timeout: :infinity
  )
  |> Enum.flat_map(fn {:ok, list} -> list end)
  |> Map.new()

failures =
  for {scene, n} <- Enum.with_index(scenes) do
    [from_x, from_z] = scene["from"]
    dimension = if scene["ceiling"], do: "minecraft:the_nether", else: "minecraft:overworld"
    map = MapData.fresh(dimension, floor(from_x), floor(from_z), scene["scale"])
    if {map.x, map.z} != {scene["x"], scene["z"]}, do: raise("scene #{n}: another centre")

    {colours, wrong} =
      scene["ticks"]
      |> Enum.with_index(1)
      |> Enum.reduce({map.colours, nil}, fn {[x, z, crc], step}, {colours, wrong} ->
        near =
          for cx <- floor((x - 145) / 16)..floor((x + 145) / 16),
              cz <- floor((z - 145) / 16)..floor((z + 145) / 16),
              do: snapshots[{cx, cz}]

        holder =
          {map.x, map.z, Bitwise.bsl(1, map.scale), floor(x - map.x), floor(z - map.z), step,
           scene["ceiling"], -64}

        {:ok, {changed, []}} = Native.map_draw(colours, near, holder, [])

        next =
          with {next, {ax, ay, bx, by}} <- changed do
            # Outside the rectangle nothing changed.
            for i <- 0..16_383, :binary.at(next, i) != :binary.at(colours, i) do
              {px, py} = {rem(i, 128), div(i, 128)}
              true = px in ax..bx and py in ay..by
            end

            next
          else
            nil -> colours
          end

        {next, wrong || (:erlang.crc32(next) != crc && step) || nil}
      end)

    theirs = Base.decode16!(scene["colours"], case: :lower)

    cells =
      for i <- 0..16_383,
          :binary.at(colours, i) != :binary.at(theirs, i),
          do: {rem(i, 128), div(i, 128), :binary.at(colours, i), :binary.at(theirs, i)}

    if wrong || cells != [], do: {n, scene["scale"], wrong, length(cells), Enum.take(cells, 6)}
  end
  |> Enum.reject(&is_nil/1)

if failures != [],
  do:
    raise(
      "maps differ from vanilla's (scene, scale, first tick, cells, {x, y, ours, vanilla}): #{inspect(failures, limit: 80)}"
    )

drawn = for s <- scenes, <<c <- Base.decode16!(s["colours"], case: :lower)>>, c != 0, do: c

IO.puts(
  "PASS: #{length(scenes)} maps of 5 scales drawn over #{size * size} chunks of a vanilla world, " <>
    "#{length(scenes) * 24} ticks, equal vanilla's: #{length(drawn)} pixels in #{drawn |> Enum.uniq() |> length()} colours"
)
