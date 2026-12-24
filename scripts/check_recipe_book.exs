# The recipe book's packets of `Valimc.Player.RecipeBook` (VMC-052c, VMC-033i)
# against vanilla's: single recipes learned, all of them at once, what a
# joining player knows, the ghost of every display and the book's settings.
#
#   mix run --no-start scripts/check_recipe_book.exs RECIPE_BOOK.json
alias Valimc.Menus.Recipes
alias Valimc.Player.RecipeBook

[path] = System.argv()
data = path |> File.read!() |> JSON.decode!()
hex = fn {_id, body} -> body |> IO.iodata_to_binary() |> Base.encode16(case: :lower) end

joining = fn recipes ->
  [_settings, book] = RecipeBook.packets(%{recipes: MapSet.new(recipes)})
  hex.(book)
end

for row <- data["single"] do
  unless hex.(RecipeBook.learned([row["recipe"]])) == row["learned"],
    do: raise("learning #{row["recipe"]} differs")
end

all = RecipeBook.names()

for {ghost, number} <- Enum.with_index(data["ghosts"]) do
  {name, display} = Recipes.shown(number)

  unless hex.(RecipeBook.ghost(rem(number, 128), display)) == ghost,
    do: raise("the ghost of #{name} (#{number}) differs")
end

nil = Recipes.shown(length(data["ghosts"]))
nil = Recipes.shown(-1)
true = hex.(RecipeBook.learned(all)) == data["learned"]
true = joining.(all) == data["known"]
true = joining.([]) == data["empty"]

for [states, expected] <- data["settings"] do
  settings =
    for {book, bits} <- Enum.zip(RecipeBook.books(), states),
        into: %{},
        do: {book, {Bitwise.band(bits, 1) != 0, Bitwise.band(bits, 2) != 0}}

  true = hex.(RecipeBook.settings(settings)) == expected
end

IO.puts(
  "PASS: #{length(data["single"])} recipes learned alone and all #{length(all)} at once, " <>
    "a joining player's and an empty book, #{length(data["ghosts"])} ghosts and " <>
    "#{length(data["settings"])} settings."
)
