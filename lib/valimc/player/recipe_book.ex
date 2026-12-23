defmodule Valimc.Player.RecipeBook do
  @moduledoc """
  The recipes a player knows (VMC-052c): `ServerRecipeBook` without its
  settings and highlights, which with `place_recipe` are VMC-033's.

  A session's `:recipes` is the set of their names, durable with the player.
  What the client shows of each comes as it is from the generated
  `priv/crafting/recipe_book.json`: every recipe that is not special, its
  display entries and whether learning it gives a toast.
  """
  import Valimc.Protocol.Codec, only: [send_packets: 2]
  alias Valimc.Menus.{Crafting, Inventory}
  alias Valimc.Player.Advancements
  alias Valimc.Player.Advancements.Events
  alias Valimc.Protocol.{Packets, Wire}
  use Valimc.Data.Facts, "crafting/recipe_book.json"

  # `ClientboundRecipeBookAddPacket.Entry`'s flags.
  @notification 1
  @highlight 2

  @rows @facts["recipes"]
        |> Enum.with_index()
        |> Map.new(fn {row, index} ->
          learned = @highlight + if(row["notification"], do: @notification, else: 0)

          {row["recipe"],
           {index, learned, Enum.map(row["displays"], &Base.decode16!(&1, case: :lower))}}
        end)

  @doc "Whether `name` is a recipe a player can know."
  def recipe?(name), do: is_map_key(@rows, name)

  @doc "Every recipe a player can know."
  def names, do: Map.keys(@rows)

  @doc "Whether `recipes` is a set a player may know."
  def valid?(%MapSet{} = recipes), do: Enum.all?(recipes, &recipe?/1)
  def valid?(_), do: false

  @doc "The recipes a session's player knows."
  def known(state), do: Map.get(state, :recipes) || MapSet.new()

  @doc "`sendInitialRecipeBook`: all a player knows, in place of what the client had."
  def packet(recipes), do: add(recipes, fn _learned -> 0 end, true)

  @doc "New recipes, highlighted, with a toast for those that have one."
  def learned(recipes), do: add(recipes, & &1, false)

  defp add(recipes, flags, replace) do
    entries =
      for {_, learned, displays} <- recipes |> Enum.map(&Map.fetch!(@rows, &1)) |> Enum.sort(),
          display <- displays,
          do: [display, flags.(learned)]

    Packets.packet("recipe_book_add", [
      Wire.varint(length(entries)),
      entries,
      if(replace, do: 1, else: 0)
    ])
  end

  @doc """
  A click in the player's own menu or a crafting table's that took the
  result of `before`'s grid and left `inventory` (`awardUsedRecipes`): its
  recipe counts as crafted and is known.
  """
  def crafted(state, %{slot: 0, action: action}, before, inventory) when action != :clone do
    grid = Inventory.grid(before)

    with false <- grid == Inventory.grid(inventory),
         {:ok, name, _result} <- Crafting.recipe(grid),
         do: used(state, name, grid),
         else: (_ -> state)
  end

  def crafted(state, _click, _before, _inventory), do: state

  @doc "The player made something by recipe `name` from `ingredients`."
  def used(state, name, ingredients) do
    Events.crafted(state.player.uuid, name, ingredients)
    learn(state, [name])
  end

  @doc """
  `ServerRecipeBook.addRecipes`: the player learns the recipes of `names` it
  does not know, but no special one.
  """
  def learn(state, names) do
    known = known(state)

    case names |> Enum.uniq() |> Enum.filter(&(recipe?(&1) and not MapSet.member?(known, &1))) do
      [] ->
        state

      new ->
        for name <- new,
            do: Advancements.trigger(state.player.uuid, :recipe_unlocked, %{recipes: name})

        send_packets(state, [learned(new)])
        Map.put(state, :recipes, MapSet.union(known, MapSet.new(new)))
    end
  end
end
