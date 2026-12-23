# The recipe book's packets of `Valimc.Player.RecipeBook` (VMC-052c) against
# vanilla's: single recipes learned, all of them learned at once, and what a
# joining player knows.
#
#   mix run --no-start scripts/check_recipe_book.exs RECIPE_BOOK.json
alias Valimc.Player.RecipeBook

[path] = System.argv()
data = path |> File.read!() |> JSON.decode!()
hex = fn {_id, body} -> body |> IO.iodata_to_binary() |> Base.encode16(case: :lower) end

for row <- data["single"] do
  unless hex.(RecipeBook.learned([row["recipe"]])) == row["learned"],
    do: raise("learning #{row["recipe"]} differs")
end

all = MapSet.new(RecipeBook.names())
true = hex.(RecipeBook.learned(all)) == data["learned"]
true = hex.(RecipeBook.packet(all)) == data["known"]
true = hex.(RecipeBook.packet(MapSet.new())) == data["empty"]

IO.puts(
  "PASS: #{length(data["single"])} recipes learned alone and all #{MapSet.size(all)} at once, " <>
    "a joining player's and an empty book."
)
