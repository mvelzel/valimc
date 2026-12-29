# Evoker fangs (VMC-044d3) as `EvokerFangs.tick/3` runs them over the living
# entities round them, against vanilla's: who each bites (6, `magic` without
# an owner, `indirect_magic` for it otherwise, never its owner or allies), its
# snap (entity event 4) and the tick it goes; and their save keeps the owner
# and warmup.
alias Valimc.Entity.{Body, EvokerFangs, Store}
alias Valimc.Living.DamageSource

[file] = System.argv()
raw = file |> File.read!() |> JSON.decode!()

true =
  raw["version"] == Valimc.Data.Version.minecraft() and
    raw["server_sha1"] == Valimc.Data.Version.server_sha1()

hex = fn s ->
  <<v::float-64>> = <<String.to_integer(s, 16)::64>>
  v
end

float32 = fn n ->
  <<v::float-32>> = <<n::signed-32>>
  v
end

bits32 = fn v ->
  <<n::signed-32>> = <<v::float-32>>
  n
end

uuid = fn id -> <<id::64, 0::64>> end

checked =
  for c <- raw["cases"], reduce: 0 do
    count ->
      living =
        for {v, i} <- Enum.with_index(c["living"]) do
          [x0, y0, z0, x1, y1, z1] = Enum.map(v["box"], hex)

          target = %{
            ref:
              if(v["type"] == "minecraft:player", do: {:player, uuid.(v["id"])}, else: {:mob, i}),
            uuid: uuid.(v["id"]),
            type: v["type"],
            box: {x0, y0, z0, x1, y1, z1}
          }

          case v["owner"] do
            nil -> target
            -1 -> Map.put(target, :owner, nil)
            owner -> Map.put(target, :owner, uuid.(owner))
          end
        end

      index = Map.new(Enum.with_index(living), fn {t, i} -> {t.uuid, i} end)

      owner_of = fn id ->
        v = Enum.find(c["living"], &(&1["id"] == id))
        %{uuid: uuid.(id), id: id, player: false, type: v["type"]}
      end

      fangs =
        for f <- c["fangs"] do
          owner = if f["owner"] == -1, do: nil, else: owner_of.(f["owner"])
          [x, y, z] = Enum.map(f["position"], hex)
          body = EvokerFangs.new(owner, float32.(f["yaw"]), f["warmup"])

          # Saved and loaded, they keep their owner and warmup.
          record = Store.body_record(body, uuid.(1000), {x, y, z})
          {:ok, restored} = Body.restore(record)
          true = restored.data.owner == owner and restored.data.warmup == f["warmup"]
          true = bits32.(restored.yaw) == f["yaw"]

          {body, {x, y, z}}
        end

      {_, count} =
        Enum.reduce(Enum.with_index(c["ticks"]), {fangs, count}, fn {row, tick}, {fangs, count} ->
          next =
            Enum.zip_with([fangs, row, Enum.with_index(c["fangs"])], fn [fang, want, {f, n}] ->
              {got, fang} =
                case fang do
                  :removed ->
                    {%{"removed" => true}, :removed}

                  {body, position} ->
                    {effects, kept} =
                      case EvokerFangs.tick(body, position, living) do
                        {:keep, body, effects} -> {effects, {body, position}}
                        {:remove, effects} -> {effects, :removed}
                      end

                    bites =
                      for {:hurt, target, type, amount} <- effects,
                          # A pack may make the bite a fire or a fall, which some never feel.
                          not DamageSource.unfelt?(type, target.type) do
                        by = if f["owner"] == -1, do: -1, else: f["owner"]
                        [index[target.uuid], "minecraft:#{type}", bits32.(amount), by]
                      end

                    {%{
                       "bites" => bites,
                       "events" => for({:event, e} <- effects, do: e),
                       "removed" => kept == :removed
                     }, kept}
                end

              unless got == want,
                do:
                  raise(
                    "#{c["name"] || "fangs"} tick #{tick} fangs #{n}: vanilla #{inspect(want)} ours #{inspect(got)}"
                  )

              fang
            end)

          {next, count + length(row)}
        end)

      count
  end

IO.puts(
  "PASS: #{checked} evoker fang ticks equal vanilla's (bites past owner and allies, magic without an owner, the snap, removal, saved owner and warmup)"
)
