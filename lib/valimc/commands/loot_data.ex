defmodule Valimc.Commands.LootData do
  @moduledoc """
  Loot tables, predicates, item modifiers, slot sources and number providers written as
  data (VMC-053r4a, VMC-053r4b): those of the world's data packs, and those a command
  holds.

  Vanilla's tables, and a pack's made of the same parts, run in Rust
  (`Valimc.Blocks.Loot`). What that does not know runs here, over what Elixir holds:
  components, text, scores, storages, entities. Both draw the same random numbers.

  `prepare/1` reads the packs' files into terms, in which another element is named,
  `{:ref, kind, id}`, or a tag of them, `{:tagged, kind, id}`; `fetch!/2` finds it when
  it is used. What names something that is not there, or itself, is left out with what
  names it. A tag of anything else (`#minecraft:logs`) is read as what is in it, vanilla's
  own elements being read anew where packs change the tags.
  """
  alias Valimc.Blocks.Loot
  alias Valimc.Commands.LootData.{Conditions, Context, Draws, Modifiers, Numbers}
  alias Valimc.Commands.LootData.{SlotSources, Tables, Validation}
  alias Valimc.Protocol.DataRegistries, as: Registries
  alias Valimc.Data.{Facts, Tags}
  alias Valimc.Native
  alias Valimc.Player.PlayerList
  alias Valimc.Storage.PackTags
  alias Valimc.Text
  alias Valimc.Text.{Error, Identifier, Reader, Snbt}
  alias Valimc.World.CommandStorage

  @key __MODULE__
  @none %{elements: %{}, tags: %{}, vanilla: nil}

  # A pack's directory of each kind, which is its registry too.
  @directories %{
    int: "context_int_provider",
    float: "context_float_provider",
    slot_source: "slot_source",
    predicate: "predicate",
    modifier: "item_modifier",
    table: "loot_table"
  }
  @kinds Map.keys(@directories)

  @type kind :: :int | :float | :slot_source | :predicate | :modifier | :table

  # ## The packs' files

  @doc "The kinds and the directory a pack holds each in."
  def directories, do: @directories

  @doc "The registry of `kind`."
  def registry(kind), do: "minecraft:" <> @directories[kind]

  @doc """
  Reads the packs' files, `%{kind => {files, tags}}` with `%{id => JSON}` and
  `%{tag => [{pack, JSON}]}`, under `Tags.current/0`: `{data, refused}`, what `use_data/1`
  puts in the place of what was before, and what cannot be used, `[{kind, id, reason}]`,
  a table among them only if nothing else can run it.
  """
  def prepare(given) do
    read =
      for {kind, {files, _}} <- given, {id, bytes} <- files, into: %{} do
        {{kind, id}, parsed(kind, bytes)}
      end

    tags =
      for {kind, {_, stacks}} <- given,
          known = &(is_map_key(read, {kind, &1}) or vanilla(kind, &1) != nil),
          {id, members} <-
            PackTags.build(stacks, "tags/" <> @directories[kind], &if(known.(&1), do: &1)),
          into: %{},
          do: {{kind, id}, members}

    elements = linked(read, tags)
    # What vanilla's own say of a tag is what is in it now.
    own = if Tags.current() != Tags.vanilla(), do: read_vanilla()
    refused = for {{kind, id}, {:error, reason}} <- Enum.sort(elements), do: {kind, id, reason}
    {%{elements: elements, tags: tags, vanilla: own}, refused}
  end

  @doc "Puts what `prepare/1` gave in use."
  def use_data(data) do
    # Every process is looked through when a term changes, so only then.
    if data != published(), do: :persistent_term.put(@key, data)
    :ok
  end

  @doc "`prepare/1`, put in use at once: what is refused."
  def publish(given) do
    {data, refused} = prepare(given)
    :ok = use_data(data)
    refused
  end

  @doc "What `use_data/1` put in use."
  def published, do: :persistent_term.get(@key, @none)

  @doc "What the packs hold of all this, or nil for nothing at all."
  def given(data \\ published()) do
    given = %{data | vanilla: nil}
    if given != @none, do: given
  end

  defp parsed(kind, bytes) do
    case JSON.decode(bytes) do
      # The codecs of these two registries take no list, as one written in place does.
      {:ok, json} when is_list(json) and kind in [:modifier, :slot_source] ->
        {:error, "Not a JSON object: #{bytes}"}

      {:ok, json} ->
        read(kind, Text.from_json(json))

      _ ->
        {:error, "it is not JSON"}
    end
  end

  @doc "The term of what a tag describes, whose names are not looked for."
  def read(kind, tag) do
    {:ok, direct(kind, tag)}
  catch
    {:refused, reason} -> {:error, reason}
  end

  defp direct(:int, tag), do: Numbers.direct_int(tag)
  defp direct(:float, tag), do: Numbers.direct_float(tag)
  defp direct(:slot_source, tag), do: SlotSources.direct(tag)
  defp direct(:predicate, tag), do: Conditions.direct(tag)
  defp direct(:modifier, tag), do: Modifiers.direct(tag)
  defp direct(:table, tag), do: Tables.read(tag)

  # `read` with an error for each that names what is not there, or comes to itself.
  defp linked(read, tags) do
    checked =
      Enum.reduce(Map.keys(read), %{}, fn key, checked ->
        elem(check(key, [], read, tags, checked), 1)
      end)

    Map.new(read, fn {key, term} ->
      case checked[key] do
        :ok -> {key, term}
        error -> {key, error}
      end
    end)
  end

  defp check({kind, id} = key, above, read, tags, checked) do
    cond do
      is_map_key(checked, key) ->
        {checked[key], checked}

      key in above ->
        {{:error, "it holds itself"}, checked}

      true ->
        case read[key] do
          nil ->
            known =
              if vanilla(kind, id), do: :ok, else: {:error, "there is no #{name(kind)} #{id}"}

            {known, checked}

          {:error, _} = error ->
            {error, Map.put(checked, key, error)}

          {:ok, term} ->
            {result, checked} =
              check_all(references(term, tags), [key | above], read, tags, checked)

            {result, Map.put(checked, key, result)}
        end
    end
  end

  defp check_all([], _above, _read, _tags, checked), do: {:ok, checked}

  defp check_all([{:no_tag, kind, id} | _], _above, _read, _tags, checked),
    do: {{:error, "there is no tag #{id} of #{name(kind)}s"}, checked}

  defp check_all([key | rest], above, read, tags, checked) do
    case check(key, above, read, tags, checked) do
      {:ok, checked} ->
        check_all(rest, above, read, tags, checked)

      {{:error, reason}, checked} ->
        {_, id} = key
        named = if is_map_key(read, key), do: "#{id}: #{reason}", else: reason
        {{:error, named}, checked}
    end
  end

  @doc "What `kind` is called."
  def name(kind), do: String.replace(@directories[kind], "_", " ")

  @doc "The other elements `term` names, `{kind, id}`."
  def names(term), do: references(term, published().tags)

  defp references(term, tags), do: term |> references(tags, []) |> Enum.uniq()

  defp references({:ref, kind, id}, _tags, found) when kind in @kinds, do: [{kind, id} | found]

  defp references({:tagged, kind, id}, tags, found) when kind in @kinds do
    case tags do
      %{{^kind, ^id} => members} -> Enum.map(members, &{kind, &1}) ++ found
      _ -> [{:no_tag, kind, id} | found]
    end
  end

  defp references(%_{}, _tags, found), do: found
  defp references(%{} = map, tags, found), do: map |> Map.values() |> references(tags, found)

  defp references(tuple, tags, found) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> references(tags, found)

  defp references([head | rest], tags, found),
    do: references(rest, tags, references(head, tags, found))

  defp references(_value, _tags, found), do: found

  @doc """
  The tables that have to run here: of those Rust refused (`[{id, reason}]`), the ones
  that can be read, with all, vanilla's too, that name one of these or something of
  vanilla's that a pack has changed.
  """
  def tables(refused, data \\ published()) do
    %{elements: elements, tags: tags} = data

    own =
      for {id, _} <- refused, match?({:ok, _}, elements[{:table, id}]), into: MapSet.new() do
        {:table, id}
      end

    changed =
      for {{kind, id} = key, {:ok, _}} <- elements,
          kind != :table,
          vanilla(kind, id) != nil,
          into: own,
          do: key

    if MapSet.size(changed) == 0 do
      MapSet.new()
    else
      all =
        Map.merge(
          all_vanilla(data),
          for({key, {:ok, term}} <- elements, into: %{}, do: {key, term})
        )

      names = Map.new(all, fn {key, term} -> {key, references(term, tags)} end)
      for {:table, id} <- reached(names, changed), into: MapSet.new(), do: id
    end
  end

  # All that name one of `found`, or one that does.
  defp reached(names, found) do
    more = for {key, named} <- names, Enum.any?(named, &(&1 in found)), into: found, do: key
    if MapSet.size(more) == MapSet.size(found), do: found, else: reached(names, more)
  end

  defp all_vanilla(data),
    do:
      for(
        {kind, elements} <- vanilla(data),
        {id, term} <- elements,
        into: %{},
        do: {{kind, id}, term}
      )

  # ## Looking up

  @doc "The term of `id`, a pack's or vanilla's own."
  def fetch!(kind, id) do
    with {:ok, term} <- find(kind, id),
         do: term,
         else: (_ -> throw({:refused, "there is no #{name(kind)} #{id}"}))
  end

  @doc "`{:ok, term}`, `{:error, reason}` for one that cannot be used, or nil."
  def find(kind, id) do
    with nil <- published().elements[{kind, id}],
         term when term != nil <- vanilla(kind, id),
         do: {:ok, term}
  end

  @doc "The names of all there are of `kind`."
  def ids(kind) do
    own = for {^kind, id} <- Map.keys(published().elements), do: id
    Enum.uniq(own ++ Map.keys(vanilla()[kind] || %{}))
  end

  @doc "The elements of a list of them or of a tag."
  def elements({:tagged, kind, id}) do
    case published().tags do
      %{{^kind, ^id} => members} -> Enum.map(members, &{:ref, kind, &1})
      _ -> throw({:refused, "there is no tag #{id}"})
    end
  end

  def elements(list), do: list

  defp vanilla(kind, id), do: vanilla()[kind][id]

  # Vanilla's own under the tags of packs, or as vanilla has them, which are read once
  # when something asks for one by its name.
  defp vanilla(data \\ published())
  defp vanilla(%{vanilla: read}) when read != nil, do: read

  defp vanilla(_data) do
    case :persistent_term.get({@key, :vanilla}, nil) do
      nil ->
        read = Tags.reading(Tags.vanilla(), &read_vanilla/0)
        :persistent_term.put({@key, :vanilla}, read)
        read

      read ->
        read
    end
  end

  defp read_vanilla do
    elements = Map.put(Registries.elements(), :table, Facts.read!("loot/tables.json"))

    for {kind, files} <- elements, into: %{} do
      terms =
        for {id, json} <- files,
            {:ok, term} <- [read(kind, Text.from_json(json))],
            into: %{},
            do: {id, term}

      {kind, terms}
    end
  end

  # ## An argument of a command

  @doc """
  `ResourceOrIdArgument` of `kind`: `{{:ref, kind, id}, reader}`, or the term of what is
  written there, if all it asks for is there in `context`. `known` tells whether an id is known where that is not `find/2`'s to say.
  """
  def parse(reader, kind, context, known \\ nil) do
    {term, _} = parsed = parse_known(reader, kind, known)

    case Validation.problems(kind, term, context) do
      [] -> parsed
      found -> Error.throw!(%{Error.new("argument.resource.validation_failed") | problems: found})
    end
  end

  defp parse_known(reader, kind, known) do
    if written?(reader) do
      {tag, reader} = Snbt.parse(reader)

      with {:ok, term} <- read(kind, tag), :ok <- linked?(term) do
        {term, reader}
      else
        {:error, reason} ->
          Error.fail_at!("argument.resource_or_id.failed_to_parse", [reason], reader)
      end
    else
      {id, reader} = Identifier.read(reader)

      case if(known && known.(id), do: {:ok, id}, else: find(kind, id)) do
        {:ok, _} ->
          {{:ref, kind, id}, reader}

        {:error, reason} ->
          Error.throw!(Error.unsupported("This #{name(kind)} cannot be used: #{reason}", reader))

        nil ->
          Error.fail_at!("argument.resource_or_id.no_such_element", [id, registry(kind)], reader)
      end
    end
  end

  @doc "Whether the argument at `reader` is written as data, not named."
  def written?(reader), do: Reader.can_read?(reader) and Reader.peek(reader) in [?{, ?[, ?", ?']

  @doc "`:ok` if there is all that `term` names, or `{:error, reason}`."
  def linked?(term) do
    %{elements: elements, tags: tags} = published()
    term |> references(tags) |> check_all([], elements, tags, %{}) |> elem(0)
  end

  # ## Evaluating

  @doc """
  What `fun` gives with `random` (`Valimc.Commands.LootData.Draws`), and the random after
  it: `{:ok, result, random}`, `{:locate, tag, radius, skip_known}` for a structure that is
  to be given in the context, or `{:error, reason}`.
  """
  def evaluate(random, fun) do
    Context.remember(fn ->
      {result, random} = Draws.run(random, fun)
      {:ok, result, random}
    end)
  catch
    {:locate, _, _, _} = locate -> locate
    {:refused, reason} -> {:error, reason}
  end

  @doc """
  The enchantments of a random enchanting (`EnchantmentHelper.selectEnchantment`),
  `[{name, level}]`, among `options` or all that enchanting gives.
  """
  def enchantments(item, enchantable, cost, options) do
    Draws.outside(fn random ->
      {:ok, {chosen, state}} =
        Native.loot_enchant_options(Loot.registry(), random, item, enchantable, cost, options)

      {chosen, if(match?({:legacy, _}, random), do: {:legacy, state}, else: state)}
    end)
  end

  @doc "`NbtProvider.get`, nil for what is not there."
  def nbt({:storage, id}, _context), do: CommandStorage.get(id)
  def nbt({:context, target}, context), do: Context.nbt(context, target)

  @doc "The profile properties of a player that plays."
  def profile_properties(uuid) do
    case PlayerList.find(uuid) do
      {_, player} -> Map.get(player, :properties) || []
      nil -> []
    end
  end
end
