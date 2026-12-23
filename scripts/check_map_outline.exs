# VMC-051d4: the outline of land and water on an explorer map equals vanilla's
# `MapItem.renderBiomePreviewMap` (MapOracle outline), over several seeds and
# maps of every scale.
[path] = System.argv()
%{"scenes" => scenes} = path |> File.read!() |> JSON.decode!()

drawn =
  for %{"seed" => seed, "x" => x, "z" => z, "scale" => scale, "colours" => theirs} <- scenes do
    {:ok, state} = Valimc.Worldgen.new(seed, "minecraft:overworld")

    source = "minecraft:overworld"

    {:ok, ours} =
      Valimc.World.Maps.Explorer.render(state, source, {x, z}, Bitwise.bsl(1, scale), 63)

    theirs = Base.decode16!(theirs, case: :lower)

    if ours != theirs do
      wrong = Enum.count(0..16_383, &(:binary.at(ours, &1) != :binary.at(theirs, &1)))
      raise "seed #{seed}, #{x},#{z} at scale #{scale}: #{wrong} pixels differ"
    end

    for <<colour <- ours>>, colour != 0, reduce: 0 do
      count -> count + 1
    end
  end

IO.puts("PASS: #{length(drawn)} outlines, #{Enum.sum(drawn)} drawn pixels")
