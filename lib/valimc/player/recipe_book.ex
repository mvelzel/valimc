defmodule Valimc.Player.RecipeBook do
  @moduledoc """
  A player's recipe book (`ServerRecipeBook`, VMC-052c, VMC-033i).

  A session's `:recipes` is the set of the recipes it knows. Its
  `:recipe_book` holds the rest: the recipes that are `new` to it (highlighted
  until it looks at them) and the `settings` of the four books, `{open,
  filtering}` each. Both are durable with the player. What the client shows of
  a recipe comes from `Valimc.Menus.Recipes`.
  """
  import Valimc.Protocol.Codec, only: [send_packets: 2]
  alias Valimc.Menus.{Crafting, Inventory, Recipes}
  alias Valimc.Player.Advancements
  alias Valimc.Player.Advancements.Events
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.World.GameRules

  # `ClientboundRecipeBookAddPacket.Entry`'s flags.
  @notification 1
  @highlight 2

  # `RecipeBookType`, in its order.
  @books [:crafting, :furnace, :blast_furnace, :smoker]
  @empty %{new: MapSet.new(), settings: Map.new(@books, &{&1, {false, false}})}

  @doc "The four books, in the order the client knows them by."
  def books, do: @books

  @doc "A book nobody opened, with nothing new in it."
  def empty, do: @empty

  @doc "Whether `name` is a recipe a player can know."
  def recipe?(name), do: Recipes.learnable?(name)

  @doc "Every recipe a player can know."
  def names, do: Recipes.learnable()

  @doc "Whether `recipes` is a set a player's file may hold. One that is gone is no error."
  def valid?(%MapSet{} = recipes), do: Enum.all?(recipes, &is_binary/1)
  def valid?(_), do: false

  @doc "Whether `book` is one a player's file may hold."
  def valid_book?(%{new: new, settings: settings} = book)
      when map_size(book) == 2 and is_map(settings) do
    valid?(new) and Enum.sort(Map.keys(settings)) == Enum.sort(@books) and
      Enum.all?(settings, fn {_, pair} ->
        match?({open, filtering} when is_boolean(open) and is_boolean(filtering), pair)
      end)
  end

  def valid_book?(_), do: false

  @doc "`loadUntrusted`: what a file holds (`recipes` and `book`), without recipes that are gone."
  def loaded(recipes, book) do
    recipes = MapSet.filter(recipes, &recipe?/1)
    {recipes, %{book | new: MapSet.filter(book.new, &recipe?/1)}}
  end

  @doc "The recipes a session's player knows."
  def known(state), do: Map.get(state, :recipes) || MapSet.new()

  @doc "The settings and new recipes of a session's player."
  def book(state), do: Map.get(state, :recipe_book) || @empty

  @doc "`sendInitialRecipeBook`: the settings, and all a player knows in place of what the client had."
  def packets(state) do
    book = book(state)

    flags = fn name, _notification ->
      if MapSet.member?(book.new, name), do: @highlight, else: 0
    end

    [settings(book.settings), add(known(state), flags, true)]
  end

  @doc "`ClientboundRecipeBookSettingsPacket`."
  def settings(settings) do
    Packets.packet(
      "recipe_book_settings",
      for(book <- @books, value <- Tuple.to_list(settings[book]), do: Wire.bool(value))
    )
  end

  @doc "New recipes, highlighted, with a toast for those that have one."
  def learned(recipes) do
    add(
      recipes,
      fn _name, notification -> @highlight + if(notification, do: @notification, else: 0) end,
      false
    )
  end

  defp add(recipes, flags, replace) do
    entries =
      for {name, notification, entry} <- Recipes.entries(recipes),
          do: [entry, flags.(name, notification)]

    Packets.packet("recipe_book_add", [
      Wire.varint(length(entries)),
      entries,
      if(replace, do: 1, else: 0)
    ])
  end

  @doc "`ClientboundPlaceGhostRecipePacket`: a recipe shown in menu `container` without its items."
  def ghost(container, display),
    do: Packets.packet("place_ghost_recipe", [Wire.varint(container), display])

  @doc "The client opened, closed or filtered a book (`recipe_book_change_settings`)."
  def change_settings(state, payload) do
    {type, <<open, filtering>>} = Wire.take_varint(payload)
    # An index past the last raises: the packet is malformed, as in vanilla.
    type = Enum.fetch!(@books, type)
    book = book(state)
    settings = %{book.settings | type => {open != 0, filtering != 0}}
    Map.put(state, :recipe_book, %{book | settings: settings})
  end

  @doc "The client showed a new recipe (`recipe_book_seen_recipe`): it is new no more."
  def seen(state, payload) do
    {number, <<>>} = Wire.take_varint(payload)

    with {name, _display} <- Recipes.shown(number),
         book = book(state),
         true <- MapSet.member?(book.new, name) do
      Map.put(state, :recipe_book, %{book | new: MapSet.delete(book.new, name)})
    else
      _ -> state
    end
  end

  @doc """
  With `limited_crafting` the inventory gives results only for the recipes the
  player knows (`ResultContainer.setRecipeUsed`).
  """
  def limit(%{inventory: %Inventory{} = inventory} = state) do
    allowed = if GameRules.get(:limited_crafting), do: known(state)
    %{state | inventory: %{inventory | allowed_recipes: allowed}}
  end

  def limit(state), do: state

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
  def learn(state, names), do: state |> give(names) |> elem(1)

  @doc "As `learn/2`, with how many displays the client got: `{count, state}`."
  def give(state, names) do
    known = known(state)

    case names |> Enum.uniq() |> Enum.filter(&(recipe?(&1) and not MapSet.member?(known, &1))) do
      [] ->
        {0, state}

      new ->
        for name <- new,
            do: Advancements.trigger(state.player.uuid, :recipe_unlocked, %{recipes: name})

        send_packets(state, [learned(new)])
        new = MapSet.new(new)
        book = book(state)

        state =
          state
          |> Map.put(:recipes, MapSet.union(known, new))
          |> Map.put(:recipe_book, %{book | new: MapSet.union(book.new, new)})
          |> limit()

        {length(Recipes.numbers(new)), state}
    end
  end

  @doc """
  `ServerRecipeBook.removeRecipes`: the player forgets the recipes of `names`,
  with how many displays the client lost: `{count, state}`.
  """
  def forget(state, names) do
    known = known(state)
    gone = names |> MapSet.new() |> MapSet.intersection(known)
    numbers = Recipes.numbers(gone)

    if numbers != [] do
      send_packets(state, [
        Packets.packet("recipe_book_remove", [
          Wire.varint(length(numbers)),
          Enum.map(numbers, &Wire.varint/1)
        ])
      ])
    end

    book = book(state)

    state =
      state
      |> Map.put(:recipes, MapSet.difference(known, gone))
      |> Map.put(:recipe_book, %{book | new: MapSet.difference(book.new, gone)})
      |> limit()

    {length(numbers), state}
  end
end
