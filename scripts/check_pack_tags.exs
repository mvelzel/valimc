# Tags of data packs (`Valimc.Storage.PackTags`, VMC-008b1) against vanilla's with
# the same packs: the bytes of `update_tags` and the tags no client is told of.
#
#   mix run --no-start scripts/check_pack_tags.exs PACKS.json
alias Valimc.Data.Tags
alias Valimc.Protocol.Data
alias Valimc.Storage.{DataPack, PackTags}

Logger.configure(level: :none)
[path] = System.argv()
base = Path.join(System.tmp_dir!(), "valimc-pack-tags-#{System.unique_integer([:positive])}")
vanilla = %DataPack{id: "vanilla", name: "vanilla"}

# `update_tags` as `%{registry => %{tag => ids}}`, to name what differs.
read = fn bytes ->
  string = fn bytes ->
    {size, rest} = Valimc.Protocol.Wire.take_varint(bytes)
    <<text::binary-size(^size), rest::binary>> = rest
    {text, rest}
  end

  map = fn map, bytes, value ->
    {count, rest} = Valimc.Protocol.Wire.take_varint(bytes)

    Enum.reduce(List.duplicate(nil, count), {%{}, rest}, fn _, {read, rest} ->
      {key, rest} = string.(rest)
      {item, rest} = value.(map, rest)
      {Map.put(read, key, item), rest}
    end)
  end

  ids = fn _map, bytes ->
    {count, rest} = Valimc.Protocol.Wire.take_varint(bytes)

    Enum.map_reduce(List.duplicate(nil, count), rest, fn _, rest ->
      {id, rest} = Valimc.Protocol.Wire.take_varint(rest)
      {id, rest}
    end)
  end

  {read, ""} = map.(map, bytes, fn map, rest -> map.(map, rest, ids) end)
  read
end

sizes =
  for {world, number} <- path |> File.read!() |> JSON.decode!() |> Enum.with_index() do
    base = Path.join(base, "#{number}")

    for {files, pack} <- Enum.with_index(world["packs"]), {name, text} <- files do
      file = Path.join([base, "datapacks", "#{pack}", name])
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, text)
    end

    tags = PackTags.load([vanilla | DataPack.discover(base)])
    ours = Data.update_tags(tags)
    theirs = Base.decode16!(world["update_tags"], case: :lower)

    if ours != theirs do
      {ours, theirs} = {read.(ours), read.(theirs)}

      differ =
        for registry <- Enum.uniq(Map.keys(ours) ++ Map.keys(theirs)),
            {a, b} = {ours[registry] || %{}, theirs[registry] || %{}},
            tag <- Enum.uniq(Map.keys(a) ++ Map.keys(b)),
            a[tag] != b[tag],
            do: {registry, tag, a[tag], b[tag]}

      raise "world #{number}: ours and vanilla's differ in #{length(differ)}: " <>
              inspect(Enum.take(differ, 8), charlists: :as_lists, limit: 60)
    end

    ours_only =
      Map.reject(tags, fn {registry, _} -> is_map_key(Tags.networked(tags), registry) end)

    if ours_only != world["server_only"],
      do: raise("world #{number}: the server's own tags differ")

    byte_size(ours)
  end

File.rm_rf!(base)

IO.puts(
  "PASS: the tags of #{length(sizes)} worlds with two packs, and #{Enum.sum(sizes)} bytes of `update_tags`"
)
