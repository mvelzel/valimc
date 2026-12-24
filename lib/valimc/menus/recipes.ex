defmodule Valimc.Menus.Recipes do
  @moduledoc """
  The recipes the server plays by (VMC-033i): vanilla's, from the generated
  `priv/crafting/vanilla_recipes.json` in vanilla's own data form.
  """
  use Valimc.Data.Facts, "crafting/vanilla_recipes.json"
  alias Valimc.Menus.Recipes.{Parser, Table}
  alias Valimc.Protocol.Wire

  # Kinds the parser does not know yet: they are special, in no book (VMC-033j).
  @later ~w(crafting_decorated_pot crafting_special_bannerduplicate crafting_special_bookcloning
            crafting_special_firework_rocket crafting_special_firework_star
            crafting_special_firework_star_fade crafting_special_mapextending
            crafting_special_repairitem crafting_special_shielddecoration brewing)
         |> Enum.map(&("minecraft:" <> &1))

  @vanilla @facts["recipes"]
           |> Enum.reject(fn {_name, form} -> form["type"] in @later end)
           |> Enum.map(fn {name, form} ->
             case Parser.parse(name, form) do
               {:ok, recipe} -> recipe
               {:error, reason} -> raise("vanilla's recipe #{name}: #{reason}")
             end
           end)
           |> Table.build()

  @doc "The recipes in use (`Valimc.Menus.Recipes.Table`)."
  def table, do: @vanilla

  @doc "The recipe `name`, or nil."
  def get(name), do: table().recipes[name]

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
