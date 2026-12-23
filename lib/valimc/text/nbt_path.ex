defmodule Valimc.Text.NbtPath do
  @moduledoc """
  Vanilla's NBT paths (`NbtPathArgument`, VMC-053q1): `foo.bar[0]`, `Items[{Slot:1b}].id`,
  `[]`, `foo{a:1b}`, and a pattern on the root as the first node.

  A path is a value, and so are the tags it is walked over: `set/3`, `insert/4`,
  `merge/3` and `remove/2` return the changed tag with the number of places they
  changed. When one fails, what the walk had already changed (the parents it
  made, the targets before the refused one) comes with the error, because
  vanilla changes the compound of a command storage in place; other callers
  drop it.
  """
  alias Valimc.Data.NBT
  alias Valimc.Text.{Error, Reader, Snbt}

  defstruct [:text, :nodes, :ends]

  @max_depth 512

  @doc "`NbtPathArgument.parse`: the path up to the next space."
  def parse(reader), do: parse(reader, reader.cursor, [])

  @doc "The path a whole string is, or an error message (`NbtPath.CODEC`)."
  def of(text) do
    case Error.catching(fn -> parse(Reader.new(text)) end) do
      {:ok, {path, _reader}} -> {:ok, path}
      {:error, error} -> {:error, error}
    end
  end

  defp parse(reader, start, nodes) do
    if Reader.can_read?(reader) and Reader.peek(reader) != ?\s do
      {node, reader} = node(Reader.peek(reader), reader, nodes == [])
      nodes = [{node, reader.cursor - start} | nodes]

      reader =
        if Reader.can_read?(reader) and Reader.peek(reader) not in [?\s, ?[, ?{],
          do: Reader.expect(reader, ?.),
          else: reader

      parse(reader, start, nodes)
    else
      nodes = Enum.reverse(nodes)
      # The error of a node names the path up to it; `[]` is one shared node in
      # vanilla, which knows only the last place it stands at.
      last_all = nodes |> Enum.filter(&(elem(&1, 0) == :all)) |> List.last()

      ends =
        for {node, stop} <- nodes, do: if(node == :all, do: elem(last_all, 1), else: stop)

      path = %__MODULE__{
        text: Reader.slice(reader, start, reader.cursor),
        nodes: Enum.map(nodes, &elem(&1, 0)),
        ends: ends
      }

      {path, reader}
    end
  end

  defp node(quote, reader, _first) when quote in [?", ?'] do
    {name, reader} = Reader.read_string(reader)
    named(name, reader)
  end

  defp node(?[, reader, _first) do
    reader = Reader.skip(reader)
    # Vanilla's reader fails past the end of the input.
    unless Reader.can_read?(reader),
      do:
        Error.fail_at!(
          "command.exception",
          ["Index #{reader.cursor} out of bounds for length #{reader.size}"],
          reader
        )

    case Reader.peek(reader) do
      ?{ ->
        {pattern, reader} = Snbt.parse_compound(reader)
        {{:elements, pattern}, Reader.expect(reader, ?])}

      ?] ->
        {:all, Reader.skip(reader)}

      _ ->
        {index, reader} = Reader.read_int(reader)
        {{:index, index}, Reader.expect(reader, ?])}
    end
  end

  defp node(?{, reader, true) do
    {pattern, reader} = Snbt.parse_compound(reader)
    {{:root, pattern}, reader}
  end

  defp node(?{, reader, false), do: invalid!(reader)

  defp node(_, reader, _first) do
    {name, reader} = Reader.take_while(reader, &(&1 not in ~c( "'[].{})))
    named(name, reader)
  end

  defp named("", reader), do: invalid!(reader)

  defp named(name, reader) do
    if Reader.at?(reader, ?{) do
      {pattern, reader} = Snbt.parse_compound(reader)
      {{:child, name, pattern}, reader}
    else
      {{:child, name}, reader}
    end
  end

  defp invalid!(reader), do: Error.fail_at!("arguments.nbtpath.node.invalid", [], reader)

  @doc "The tags the path leads to, or the error that nothing is found at a node."
  def get(%__MODULE__{} = path, tag) do
    path.nodes
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [tag]}, fn {node, index}, {:ok, tags} ->
      case Enum.flat_map(tags, &found(node, &1)) do
        [] -> {:halt, {:error, not_found(path, index)}}
        tags -> {:cont, {:ok, tags}}
      end
    end)
  end

  @doc "`get/2`, throwing its error."
  def get!(path, tag) do
    case get(path, tag) do
      {:ok, tags} -> tags
      {:error, error} -> Error.throw!(error)
    end
  end

  @doc "How many tags the path leads to."
  def count(path, tag) do
    case get(path, tag) do
      {:ok, tags} -> length(tags)
      {:error, _} -> 0
    end
  end

  defp found({:child, name}, {:compound, fields}), do: List.wrap(fields[name])

  defp found({:child, name, pattern}, {:compound, fields}),
    do: fields[name] |> List.wrap() |> Enum.filter(&NBT.contains?(&1, pattern))

  defp found({:root, pattern}, {:compound, _} = tag),
    do: if(NBT.contains?(tag, pattern), do: [tag], else: [])

  defp found({:elements, pattern}, {:list, _} = list),
    do: Enum.filter(NBT.items(list), &NBT.contains?(&1, pattern))

  defp found(:all, tag), do: elements(tag) || []

  defp found({:index, index}, tag) do
    with list when list != nil <- elements(tag), at when at != nil <- position(index, list) do
      [Enum.at(list, at)]
    else
      _ -> []
    end
  end

  defp found(_node, _tag), do: []

  @doc """
  `NbtPath.set`: puts `value` at every place of the path, making its parents:
  `{:ok, tag, changed}` or `{:error, error, tag}`.
  """
  def set(%__MODULE__{} = path, tag, value) do
    if too_deep?(value, length(path.nodes)) do
      {:error, Error.new("arguments.nbtpath.too_deep"), tag}
    else
      {parents, [last]} = Enum.split(path.nodes, -1)
      walk(path, parents, last, tag, &put(last, &1, value))
    end
  end

  @doc """
  `NbtPath.insert`: `values` into every list of the path at `index`, from the
  end when it is negative (`-1` appends), as `set/3`.
  """
  def insert(%__MODULE__{} = path, tag, index, values) do
    if Enum.any?(values, &too_deep?(&1, length(path.nodes))),
      do: {:error, Error.new("arguments.nbtpath.too_deep"), tag},
      else: walk(path, path.nodes, {:index, 0}, tag, &insert_all(&1, index, values))
  end

  @doc "`/data modify … merge`: every compound of `values` into each compound of the path."
  def merge(%__MODULE__{} = path, tag, values) do
    values
    |> Enum.reduce_while({:ok, {:compound, %{}}}, fn value, {:ok, combined} ->
      cond do
        too_deep?(value, 0) ->
          {:halt, {:error, Error.new("arguments.nbtpath.too_deep"), tag}}

        not match?({:compound, _}, value) ->
          {:halt, {:error, expected_object(value), tag}}

        true ->
          {:cont, {:ok, NBT.merge(combined, value)}}
      end
    end)
    |> case do
      {:ok, combined} ->
        walk(path, path.nodes, {:child, ""}, tag, fn
          {:compound, _} = target ->
            merged = NBT.merge(target, combined)
            {:ok, merged, if(NBT.same?(target, merged), do: 0, else: 1)}

          target ->
            {:error, expected_object(target), target}
        end)

      error ->
        error
    end
  end

  defp expected_object(tag),
    do: Error.new("commands.data.modify.expected_object", [Snbt.to_string(tag)])

  @doc "`NbtPath.remove`: `{tag, removed}`."
  def remove(%__MODULE__{} = path, tag) do
    {parents, [last]} = Enum.split(path.nodes, -1)
    take(parents, last, tag)
  end

  defp take([], last, tag), do: drop(last, tag)

  defp take([node | nodes], last, tag),
    do: through(node, tag, 0, fn child, removed -> add(take(nodes, last, child), removed) end)

  defp add({tag, count}, removed), do: {tag, removed + count}

  @doc "Whether a tag that lies `depth` deep reaches past 512 levels."
  def too_deep?(_tag, depth) when depth >= @max_depth, do: true

  def too_deep?({:compound, fields}, depth),
    do: Enum.any?(fields, fn {_, tag} -> too_deep?(tag, depth + 1) end)

  def too_deep?({:list, _} = list, depth),
    do: Enum.any?(NBT.items(list), &too_deep?(&1, depth + 1))

  def too_deep?(_tag, _depth), do: false

  # Follows `nodes` from `tag`, making what is missing, and lets `change` do
  # its work at each end: `{:ok, tag, count}` or `{:error, error, tag}`. `next`
  # is the node after the last of `nodes`, which says what that one makes. Every
  # end is reached before vanilla changes the first, so an error stops the
  # changes but not the making of parents.
  defp walk(path, nodes, next, tag, change) do
    nodes = Enum.zip(nodes, Enum.drop(nodes, 1) ++ [next])
    state = %{level: 0, count: 0, error: nil}
    {tag, state} = make(nodes, 0, tag, state, change)

    # Only the nodes before the path's last must lead somewhere.
    parents = length(path.nodes) - 1

    cond do
      state.error -> {:error, state.error, tag}
      state.level < parents -> {:error, not_found(path, state.level), tag}
      true -> {:ok, tag, state.count}
    end
  end

  defp make([], level, tag, state, change) do
    state = %{state | level: max(state.level, level)}

    if state.error do
      {tag, state}
    else
      case change.(tag) do
        {:ok, tag, count} -> {tag, %{state | count: state.count + count}}
        {:error, error, tag} -> {tag, %{state | error: error}}
      end
    end
  end

  defp make([{node, next} | nodes], level, tag, state, change) do
    state = %{state | level: max(state.level, level)}

    through(node, created(node, tag, next), state, fn child, state ->
      make(nodes, level + 1, child, state, change)
    end)
  end

  # `Node.getOrCreateTag`: the parent with what the node leads to in it.
  defp created({:child, name}, {:compound, fields}, next),
    do: {:compound, Map.put_new_lazy(fields, name, fn -> preferred(next) end)}

  defp created({:child, name, pattern}, {:compound, fields}, _next),
    do: {:compound, Map.put_new(fields, name, pattern)}

  defp created({:elements, pattern}, {:list, _} = list, _next) do
    items = NBT.items(list)

    if Enum.any?(items, &NBT.contains?(&1, pattern)),
      do: list,
      else: NBT.list(items ++ [pattern])
  end

  defp created(:all, {:list, {_, []}}, next), do: NBT.list([preferred(next)])
  defp created(_node, tag, _next), do: tag

  # `createPreferredParentTag`.
  defp preferred(node) when node == :all or elem(node, 0) in [:index, :elements],
    do: {:list, {:end, []}}

  defp preferred(_node), do: {:compound, %{}}

  # `fun.(child, state)` on every child the node leads to, put back in place.
  defp through({:child, name}, {:compound, fields} = tag, state, fun) do
    case fields do
      %{^name => child} ->
        {child, state} = fun.(child, state)
        {{:compound, %{fields | name => child}}, state}

      _ ->
        {tag, state}
    end
  end

  defp through({:child, name, pattern}, {:compound, fields} = tag, state, fun) do
    if found({:child, name, pattern}, {:compound, fields}) == [],
      do: {tag, state},
      else: through({:child, name}, tag, state, fun)
  end

  defp through({:root, _} = node, tag, state, fun),
    do: if(found(node, tag) == [], do: {tag, state}, else: fun.(tag, state))

  defp through({:elements, pattern}, {:list, _} = list, state, fun) do
    {items, state} =
      Enum.map_reduce(NBT.items(list), state, fn item, state ->
        if NBT.contains?(item, pattern), do: fun.(item, state), else: {item, state}
      end)

    {NBT.list(items), state}
  end

  defp through(:all, {:list, _} = list, state, fun) do
    {items, state} = Enum.map_reduce(NBT.items(list), state, fun)
    {NBT.list(items), state}
  end

  defp through({:index, index}, {:list, _} = list, state, fun) do
    items = NBT.items(list)

    case position(index, items) do
      nil ->
        {list, state}

      at ->
        {item, state} = fun.(Enum.at(items, at), state)
        {NBT.list(List.replace_at(items, at, item)), state}
    end
  end

  # The numbers of an array have nothing in them to change.
  defp through(node, tag, state, fun) when node == :all or elem(node, 0) == :index,
    do: {tag, Enum.reduce(found(node, tag), state, &elem(fun.(&1, &2), 1))}

  defp through(_node, tag, state, _fun), do: {tag, state}

  # `Node.setTag` on one parent.
  defp put({:child, name}, {:compound, fields}, value) do
    changed = if fields[name] && NBT.same?(fields[name], value), do: 0, else: 1
    {:ok, {:compound, Map.put(fields, name, value)}, changed}
  end

  defp put({:child, name, _} = node, {:compound, _} = tag, value) do
    if found(node, tag) == [], do: {:ok, tag, 0}, else: put({:child, name}, tag, value)
  end

  defp put(:all, tag, value) do
    case elements(tag) do
      nil ->
        {:ok, tag, 0}

      # Vanilla counts an array that refuses the value as changed.
      [] ->
        {:ok, built(tag, [value]) || tag, 1}

      list ->
        changed = Enum.count(list, &(not NBT.same?(&1, value)))

        cond do
          changed == 0 -> {:ok, tag, 0}
          new = built(tag, List.duplicate(value, length(list))) -> {:ok, new, changed}
          # Cleared before the value is refused.
          true -> {:ok, built(tag, []), 0}
        end
    end
  end

  defp put({:index, index}, tag, value) do
    with list when list != nil <- elements(tag),
         at when at != nil <- position(index, list),
         false <- NBT.same?(Enum.at(list, at), value),
         new when new != nil <- built(tag, List.replace_at(list, at, value)) do
      {:ok, new, 1}
    else
      _ -> {:ok, tag, 0}
    end
  end

  defp put({:elements, _}, {:list, {_, []}}, value), do: {:ok, NBT.list([value]), 1}

  defp put({:elements, pattern}, {:list, _} = list, value) do
    {items, changed} =
      Enum.map_reduce(NBT.items(list), 0, fn item, changed ->
        if NBT.contains?(item, pattern) and not NBT.same?(item, value),
          do: {value, changed + 1},
          else: {item, changed}
      end)

    {:ok, NBT.list(items), changed}
  end

  defp put(_node, tag, _value), do: {:ok, tag, 0}

  # `Node.removeTag` on one parent.
  defp drop({:child, name}, {:compound, fields}) when is_map_key(fields, name),
    do: {{:compound, Map.delete(fields, name)}, 1}

  defp drop({:child, name, _} = node, {:compound, fields} = tag) do
    if found(node, tag) == [], do: {tag, 0}, else: {{:compound, Map.delete(fields, name)}, 1}
  end

  defp drop(:all, tag) do
    case elements(tag) do
      list when list in [nil, []] -> {tag, 0}
      list -> {built(tag, []), length(list)}
    end
  end

  defp drop({:index, index}, tag) do
    with list when list != nil <- elements(tag), at when at != nil <- position(index, list) do
      {built(tag, List.delete_at(list, at)), 1}
    else
      _ -> {tag, 0}
    end
  end

  defp drop({:elements, pattern}, {:list, _} = list) do
    items = NBT.items(list)
    kept = Enum.reject(items, &NBT.contains?(&1, pattern))
    {NBT.list(kept), length(items) - length(kept)}
  end

  defp drop(_node, tag), do: {tag, 0}

  defp insert_all(tag, index, values) do
    case elements(tag) do
      nil ->
        {:error, Error.new("commands.data.modify.expected_list", [Snbt.to_string(tag)]), tag}

      list ->
        # An array takes the numbers among the values.
        values = Enum.filter(values, &built(tag, [&1]))
        at = if index < 0, do: length(list) + index + 1, else: index

        cond do
          # Nothing to insert is not refused, wherever it would go.
          values == [] ->
            {:ok, tag, 0}

          at < 0 or at > length(list) ->
            {:error, Error.new("commands.data.modify.invalid_index", [at]), tag}

          true ->
            {before, rest} = Enum.split(list, at)
            {:ok, built(tag, before ++ values ++ rest), 1}
        end
    end
  end

  defp position(index, list) do
    size = length(list)
    at = if index < 0, do: size + index, else: index
    if at in 0..(size - 1)//1, do: at
  end

  # The elements of a `CollectionTag`, nil for another tag.
  defp elements({:list, _} = list), do: NBT.items(list)
  defp elements({:byte_array, bytes}), do: for(<<v::signed-8 <- bytes>>, do: {:byte, v})
  defp elements({:int_array, bytes}), do: for(<<v::signed-32 <- bytes>>, do: {:int, v})
  defp elements({:long_array, bytes}), do: for(<<v::signed-64 <- bytes>>, do: {:long, v})
  defp elements(_tag), do: nil

  # A collection of the kind of `tag`, nil when an array cannot hold an element.
  defp built({:list, _}, elements), do: NBT.list(elements)
  defp built({:byte_array, _}, elements), do: array(:byte_array, 8, elements)
  defp built({:int_array, _}, elements), do: array(:int_array, 32, elements)
  defp built({:long_array, _}, elements), do: array(:long_array, 64, elements)

  defp array(kind, bits, elements) do
    values = Enum.map(elements, &NBT.to_integer(&1, bits))
    if nil not in values, do: {kind, for(v <- values, into: <<>>, do: <<v::size(bits)>>)}
  end

  defp not_found(path, index) do
    # The offsets count UTF-16 units, as the reader does.
    text = path.text |> Reader.new() |> Reader.slice(0, Enum.at(path.ends, index))
    Error.new("arguments.nbtpath.nothing_found", [text])
  end
end
