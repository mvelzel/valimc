defmodule Valimc.Menus.Recipes do
  @moduledoc """
  The recipes the server plays by (VMC-033i): vanilla's, from the generated
  `priv/crafting/vanilla_recipes.json` in vanilla's own data form, or what the
  world's data packs make of them (VMC-008a).

  `table/0` is an immutable `Valimc.Menus.Recipes.Table` that everyone reads.
  Vanilla's is compiled in; one with packs is put in use by `use_table/1` when the
  packs are read.
  """
  use Valimc.Data.Facts, "crafting/vanilla_recipes.json"
  alias Valimc.Menus.Recipes.{Parser, Table}
  alias Valimc.Protocol.{Packets, Wire}

  @key __MODULE__
  @names Map.keys(@facts["recipes"])
  @vanilla @facts["recipes"]
           |> Enum.map(fn {name, form} ->
             case Parser.parse(name, form) do
               {:ok, recipe} -> recipe
               {:error, reason} -> raise("vanilla's recipe #{name}: #{reason}")
             end
           end)
           |> Table.build()

  @doc "The recipes in use (`Valimc.Menus.Recipes.Table`)."
  def table, do: :persistent_term.get(@key, nil) || @vanilla

  @doc "Vanilla's own recipes, whatever the packs make of them."
  def vanilla, do: @vanilla

  @doc "The names of vanilla's recipes."
  def names, do: @names

  @doc """
  Reads the recipes `files`, by name the JSON of a pack or `:vanilla` for one of
  vanilla's own, instead of those before. `tags` are the item tags with the packs'
  (`%{tag => ids}`). Gives `{table, refused}` for `use_table/1`: what cannot be
  used is left out and given back as `[{name, reason}]`.
  """
  def build(files, tags) do
    forms = Valimc.Data.Facts.read!("crafting/vanilla_recipes.json")["recipes"]

    {recipes, refused} =
      Enum.reduce(files, {[], []}, fn {name, file}, {recipes, refused} ->
        case read(name, file, forms, tags) do
          {:ok, recipe} -> {[recipe | recipes], refused}
          {:error, reason} -> {recipes, [{name, reason} | refused]}
        end
      end)

    {Table.build(recipes), Enum.sort(refused)}
  end

  @doc "Puts a table of `build/2` or `vanilla/0` in use."
  def use_table(table) when table == @vanilla do
    :persistent_term.erase(@key)
    :ok
  end

  def use_table(table), do: :persistent_term.put(@key, table)

  defp read(name, :vanilla, forms, tags), do: Parser.parse(name, Map.fetch!(forms, name), tags)

  defp read(name, bytes, _forms, tags) do
    case JSON.decode(bytes) do
      {:ok, %{"shapes" => %{}} = form} -> Parser.parse(name, in_order(form, bytes), tags)
      {:ok, %{} = form} -> Parser.parse(name, form, tags)
      _ -> {:error, "it is not a JSON object"}
    end
  end

  # An item of two shapes gives a firework star the one written first.
  defp in_order(form, bytes) do
    pairs = [object_finish: fn pairs, outer -> {Enum.reverse(pairs), outer} end]
    {ordered, _, _} = JSON.decode(bytes, [], pairs)
    {"shapes", shapes} = ordered |> Enum.reverse() |> List.keyfind("shapes", 0)
    shapes = for {shape, _} <- shapes, do: {shape, form["shapes"][shape]}
    %{form | "shapes" => {:in_order, shapes}}
  end

  @doc "The recipe `name`, or nil."
  def get(name), do: Table.get(table(), name)

  @doc "The recipe that cooks `item` in a `type` of cooking, or nil."
  def cooking(type, item), do: Map.get(Map.fetch!(table().cooking, type), item)

  @doc "Whether a work block takes `item` in its place `set` (`RecipePropertySet`)."
  def input?(set, item), do: MapSet.member?(Map.fetch!(table().inputs, set), item)

  @doc "The recipes a stonecutter shows for `item`, in the order a client names them by."
  def stonecutting(item), do: Map.get(table().stonecutting, item, [])

  @doc "`ClientboundUpdateRecipesPacket`: what work blocks take and a stonecutter shows."
  def packet, do: Packets.packet("update_recipes", table().update)

  @doc "Whether a player can know recipe `name`."
  def learnable?(name), do: is_map_key(table().book, name)

  @doc "Every recipe a player can know."
  def learnable, do: Map.keys(table().book)

  @doc "The recipe shown under `number` in the book and its display: `{name, display}`, or nil."
  def shown(number) do
    displays = table().displays

    if number in 0..(tuple_size(displays) - 1)//1 do
      {name, display, _rest} = elem(displays, number)
      {name, display}
    end
  end

  @doc "The numbers a client knows the recipes `names` by, in order."
  def numbers(names) do
    book = table().book

    for(name <- names, {numbers, _, _} <- row(book, name), do: numbers)
    |> Enum.concat()
    |> Enum.sort()
  end

  @doc """
  The book's entries of the recipes `names` (`RecipeDisplayEntry`), in the
  book's order: `{name, notification, entry}` each.
  """
  def entries(names) do
    %{book: book, displays: displays} = table()

    for {numbers, notification, name} <-
          names
          |> Enum.flat_map(&row(book, &1))
          |> Enum.sort_by(fn {first.._//_, _, _} -> first end),
        number <- numbers do
      {_, display, rest} = elem(displays, number)
      {name, notification, [Wire.varint(number), display, rest]}
    end
  end

  defp row(book, name) do
    case book do
      %{^name => {numbers, notification}} -> [{numbers, notification, name}]
      _ -> []
    end
  end
end
