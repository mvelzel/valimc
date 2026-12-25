# The facts vanilla made out of its tags, for those of a data pack
# (`Valimc.Data.TagFacts`, VMC-008b2): what each file's oracle writes on a server
# whose tags are the pack's against what `read!/2` makes of the committed file.
#
# What timelines make of their tags (the tracks and schedules of a dimension) is
# VMC-008c's.
#
#   mix run --no-start scripts/check_tag_facts.exs WORLD FILE OUT [FILE OUT]...
alias Valimc.Data.{Facts, TagFacts, Tags}
alias Valimc.Storage.{DataPack, PackTags}

[world | pairs] = System.argv()
:ok = Application.ensure_loaded(:valimc)
tags = PackTags.load([%DataPack{id: "vanilla", name: "vanilla"} | DataPack.discover(world)])
true = tags != Tags.vanilla()

# Where two terms differ, as `{path, vanilla, ours}`.
differ = fn differ, vanilla, ours, path ->
  cond do
    vanilla == ours ->
      []

    is_map(vanilla) and is_map(ours) ->
      (Map.keys(vanilla) ++ Map.keys(ours))
      |> Enum.uniq()
      |> Enum.flat_map(&differ.(differ, vanilla[&1], ours[&1], [&1 | path]))

    is_list(vanilla) and is_list(ours) and length(vanilla) == length(ours) and
        not is_integer(hd(vanilla)) ->
      [vanilla, ours]
      |> Enum.zip()
      |> Enum.with_index()
      |> Enum.flat_map(fn {{a, b}, i} -> differ.(differ, a, b, [i | path]) end)

    true ->
      [{Enum.reverse(path), vanilla, ours}]
  end
end

timeless = fn
  %{"dimensions" => %{} = dimensions} = facts ->
    %{facts | "dimensions" => Map.new(dimensions, fn {k, v} -> {k, Map.delete(v, "tracks")} end)}

  facts ->
    Map.delete(facts, "schedules")
end

results =
  pairs
  |> Enum.chunk_every(2)
  |> Task.async_stream(
    fn [file, out] ->
      [vanilla, ours, before] =
        [out |> File.read!() |> JSON.decode!(), TagFacts.read!(file, tags), Facts.read!(file)]
        |> Enum.map(timeless)

      {file, vanilla != before, differ.(differ, vanilla, ours, [])}
    end,
    timeout: :infinity
  )
  |> Enum.map(&elem(&1, 1))

for {file, _, found} <- results, found != [] do
  IO.puts("#{file}: #{length(found)} differ")

  for {path, vanilla, ours} <- Enum.take(found, 5) do
    IO.puts("  #{inspect(path)}")
    IO.puts("    vanilla #{inspect(vanilla, limit: 40, printable_limit: 200)}")
    IO.puts("    ours    #{inspect(ours, limit: 40, printable_limit: 200)}")
  end
end

# A pack that leaves a file as it was says nothing about it.
idle = for {file, false, _} <- results, do: file

if idle != [], do: raise("the pack changes nothing in #{Enum.join(idle, ", ")}")
if Enum.any?(results, &(elem(&1, 2) != [])), do: raise("facts differ from vanilla's")
IO.puts("PASS: #{length(results)} files of facts as vanilla makes them under a pack's tags")
