defmodule Valimc.Player.Advancements.Facts do
  @moduledoc """
  Vanilla's advancements (VMC-052c), from the generated
  `priv/advancements/advancements.json`: what each one asks, gives and shows,
  and its criteria indexed by the trigger that awards them.

  An advancement is `%{id, parent, root, group, criteria, requirements,
  experience, recipes, type, announce, hidden, name, entry}`; `entry` is its
  form in an update packet with its place on the screen, `name` its name in
  chat (`Advancement.name`), `type` nil without a display. `group` is the first part of its id,
  with the second for a recipe's: what its progress is kept under.

  A listener is `{advancement id, criterion, tests}`
  (`Valimc.Player.Advancements.Predicate`).
  """
  alias Valimc.Player.Advancements.Predicate
  alias Valimc.Protocol.Data
  alias Valimc.Text
  use Valimc.Data.Facts, "advancements/advancements.json"

  plain = fn "minecraft:" <> name -> name end
  parents = Map.new(@facts["advancements"], &{&1["id"], &1["parent"]})

  root = fn id, root ->
    case parents[id] do
      nil -> id
      parent -> root.(parent, root)
    end
  end

  group = fn id ->
    case String.split(plain.(id), "/") do
      ["recipes", category, _] -> "recipes/" <> category
      [group | _] -> group
    end
  end

  # The title in brackets, with the title and description on hover, in the
  # type's colour.
  name = fn
    %{"title" => %{"translate" => title}, "description" => %{"translate" => description}} = row ->
      color = if row["type"] == "challenge", do: "dark_purple", else: "green"

      shown =
        Text.translatable(title)
        |> Text.color(color)
        |> Text.append(Text.literal("\n"))
        |> Text.append(Text.translatable(description))

      title =
        Text.style(Text.translatable(title), [{"hover_event", Text.show_text(shown)}])

      Text.translatable("chat.square_brackets", [title]) |> Text.color(color)

    row ->
      Text.literal(row["id"])
  end

  @all Map.new(@facts["advancements"], fn row ->
         rewards = row["rewards"] || %{}
         # No vanilla advancement gives loot or runs a function.
         [] = Map.keys(rewards) -- ["experience", "recipes"]

         {row["id"],
          %{
            id: row["id"],
            parent: row["parent"],
            root: root.(row["id"], root),
            group: group.(row["id"]),
            criteria: Map.keys(row["criteria"]),
            requirements: row["requirements"],
            experience: rewards["experience"] || 0,
            recipes: rewards["recipes"] || [],
            type: row["type"] && String.to_atom(row["type"]),
            announce: row["announce"] == true,
            hidden: row["hidden"] == true,
            name: name.(row),
            entry: Base.decode64!(row["entry"])
          }}
       end)

  @listeners (for row <- @facts["advancements"],
                  {criterion, %{"trigger" => trigger} = c} <- row["criteria"] do
                trigger = plain.(trigger)

                {Map.fetch!(Predicate.triggers(), trigger),
                 {row["id"], criterion, Predicate.compile(trigger, c["conditions"] || %{})}}
              end)
             |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  # The triggers with many listeners have an index of their own.
  @recipes for(
             {_, _, [{:recipes, {:in, names}}]} = listener <- @listeners.recipe_unlocked,
             name <- names,
             do: {name, listener}
           )
           |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  @items for(
           {_, _, [{:items, {:each, [{:item, [{:item_in, ids}]}]}}]} = listener <-
             @listeners.inventory_changed,
           id <- ids,
           do: {id, listener}
         )
         |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  @inventory Enum.reject(
               @listeners.inventory_changed,
               &match?({_, _, [{:items, {:each, [{:item, [{:item_in, _}]}]}}]}, &1)
             )

  @biomes for(
            {_, _, [{:player, {:entity, [{:where, {:location, [{:biome, ids}]}}]}}]} = listener <-
              @listeners.location,
            id <- ids,
            do: {id, listener}
          )
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  @location Enum.reject(
              @listeners.location,
              &match?({_, _, [{:player, {:entity, [{:where, {:location, [{:biome, _}]}}]}}]}, &1)
            )

  # The structures the location criteria ask for: chunks keep their starts
  # (`SpawnStructure`, `worldgen::structure::LOCATED`).
  @structures for(
                {_, _, [{:player, {:entity, tests}}]} <- @listeners.location,
                {:where, {:location, tests}} <- tests,
                {:structure, names} <- tests,
                name <- names,
                do: name
              )
              |> Enum.uniq()
              |> Enum.sort()

  @others Map.drop(@listeners, [:recipe_unlocked, :inventory_changed, :location])

  @children @facts["advancements"]
            |> Enum.filter(& &1["parent"])
            |> Enum.group_by(& &1["parent"], & &1["id"])

  @ids @facts["advancements"] |> Enum.map(& &1["id"]) |> Enum.sort()
  @groups @all |> Map.values() |> Enum.map(& &1.group) |> Enum.uniq() |> Enum.sort()

  @doc "Every advancement's id, in order."
  def ids, do: @ids

  @doc "The groups progress is kept under."
  def groups, do: @groups

  @doc "The advancement `id`, or nil."
  def get(id), do: Map.get(@all, id)
  def fetch!(id), do: Map.fetch!(@all, id)

  @doc "The advancements whose parent is `id`."
  def children(id), do: Map.get(@children, id, [])

  @doc "The advancements whose tree starts at them."
  def roots, do: unquote(for {id, nil} <- parents, do: id)

  @doc "Whether an advancement uses `trigger`."
  def used?(trigger), do: is_map_key(@others, trigger) or trigger == :recipe_unlocked

  @doc "The listeners of `trigger`, except the ones with an index below."
  def listeners(trigger), do: Map.get(@others, trigger, [])

  @doc "The listeners for a recipe learned."
  def recipe_listeners(name), do: Map.get(@recipes, name, [])

  @doc "The listeners for an item of id `item` in a slot that changed."
  def item_listeners(item), do: Map.get(@items, item, [])

  @doc "The listeners for any change of the inventory."
  def inventory_listeners, do: @inventory

  @doc "The listeners for the biome a player is in."
  def biome_listeners(biome), do: Map.get(@biomes, biome, [])

  @doc "The other listeners for where a player is."
  def location_listeners, do: @location

  @doc "The structures the criteria ask for."
  def structures, do: @structures

  @doc "The advancements that lead to `id`, its parent first."
  def ancestors(id) do
    case fetch!(id).parent do
      nil -> []
      parent -> [parent | ancestors(parent)]
    end
  end

  @doc "Every advancement below `id`."
  def descendants(id), do: Enum.flat_map(children(id), &[&1 | descendants(&1)])

  @doc "A biome's id (for tests)."
  def biome(name), do: Data.registry_id("minecraft:worldgen/biome", name)
end
