defmodule Valimc.World.CookingEntry do
  @moduledoc "Bounded persistent cooking inventory/progress within the existing region container authority."
  alias Valimc.Blocks.Cooking
  alias Valimc.Protocol.ItemStack
  @kinds [:furnace, :smoker, :blast_furnace]
  @max_bytes 524_288

  def new(kind) when kind in @kinds, do: {:ok, %{kind: kind, cooking: %Cooking{}, recipes: %{}}}
  def new(_), do: {:error, :invalid_cooking_entry}

  def empty?(%{
        cooking: %Cooking{slots: {nil, nil, nil}, burn_left: 0, progress: 0},
        recipes: recipes
      })
      when is_map(recipes) and map_size(recipes) == 0, do: true

  def empty?(_), do: false

  @doc "Whether an entry's fields are what a furnace can hold and a client can be sent."
  def valid?(%{name: _} = entry), do: valid?(Map.delete(entry, :name))
  def valid?(%{lock: _} = entry), do: valid?(Map.delete(entry, :lock))
  def valid?(%{components: _} = entry), do: valid?(Map.delete(entry, :components))

  def valid?(%{kind: kind, revision: revision, cooking: cooking, recipes: recipes} = entry)
      when map_size(entry) == 4 and kind in @kinds and is_integer(revision) and revision > 0 and
             is_map(recipes) do
    Cooking.valid?(cooking) and Enum.all?(Tuple.to_list(cooking.slots), &sendable?/1) and
      Enum.all?(recipes, fn {key, count} ->
        # Kept by name: the recipe can come and go with a data pack.
        is_binary(key) and is_integer(count) and count in 1..2_147_483_647
      end)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def valid?(_), do: false

  defp sendable?(stack) do
    bytes = stack |> ItemStack.encode() |> IO.iodata_to_binary()
    byte_size(bytes) <= @max_bytes and ItemStack.decode(bytes) == {:ok, stack}
  end
end
