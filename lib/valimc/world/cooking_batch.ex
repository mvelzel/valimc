defmodule Valimc.World.CookingBatch do
  @moduledoc """
  Bounded owned processor proposals: furnaces, brewing stands (VMC-034o),
  campfires (VMC-032c6d) and crafters' crafting ticks (VMC-032c6e); only
  the enclosing durable commit publishes a result.
  """
  alias Valimc.Blocks.{Brewing, BrewingStand, Campfire, Cooking, Crafter}
  alias Valimc.Blocks.CookingBlocks
  alias Valimc.World.{Containers, CookingEntry}
  alias Valimc.World.ContainerSpills
  alias Valimc.Entity.Store
  @limit 1024

  @doc "Whether an owned processor can change on its next logical tick."
  def awake?(%{kind: kind, cooking: %Cooking{} = cooking}, block) do
    with true <- kind != nil and CookingBlocks.kind(block) == kind,
         {:ok, next, _} <- Cooking.step(cooking, block),
         {:ok, replacement} <- lit(block, cooking, next) do
      next != cooking or replacement != block
    else
      _ -> false
    end
  end

  def awake?(%{brewing: %Brewing{} = brewing}, block) do
    if BrewingStand.stand?(block) do
      {next, events} = Brewing.tick(brewing)
      next != brewing or Enum.any?(events, &match?({:bottles, _}, &1))
    else
      false
    end
  end

  # A lit campfire with food cooks; an unlit one with progress cools.
  def awake?(%{campfire: %Campfire{} = campfire}, block),
    do: Campfire.campfire?(block) and Campfire.ticks?(campfire, Campfire.lit?(block))

  # A crafter counts its crafting ticks down (VMC-032c6e).
  def awake?(%{kind: :crafter} = crafter, block),
    do: Crafter.crafter?(block) and Crafter.ticks?(crafter)

  def awake?(_, _), do: false

  # The block changes only as its fire starts or ends (`serverTick`): one put
  # down lit without fuel stays lit (VMC-060b1).
  defp lit(block, %{burn_left: before}, %{burn_left: now}) when before > 0 == now > 0,
    do: {:ok, block}

  defp lit(block, _before, %{burn_left: now}), do: CookingBlocks.lit(block, now > 0)

  @doc "Whether an entry ticks with the processors: a furnace's, a brewing stand's or a campfire's."
  def processor?(%{cooking: _}), do: true
  def processor?(%{brewing: _}), do: true
  def processor?(%{campfire: _}), do: true
  def processor?(%{kind: :crafter}), do: true
  def processor?(_), do: false

  @doc "A processor's slots."
  def slots(%{cooking: cooking}), do: cooking.slots
  def slots(%{brewing: brewing}), do: brewing.slots
  def slots(%{campfire: campfire}), do: campfire.slots
  def slots(%{kind: :crafter, slots: slots}), do: slots

  def plan(%Containers{} = containers, %Store{} = items, key, blocks)
      when is_map(blocks) and map_size(blocks) <= @limit do
    if Enum.all?(blocks, &consistent?(&1, containers)) do
      initial = %{
        containers: containers,
        items: items,
        expected: blocks,
        changes: %{},
        changed: [],
        refused: %{},
        level_events: []
      }

      result =
        blocks
        |> Enum.sort()
        |> Enum.reduce(initial, fn {position, block}, acc ->
          entry = acc.containers.entries[position]

          case advance(acc, key, position, block, entry) do
            {:ok, next} -> next
            {:error, reason} -> %{acc | refused: Map.put(acc.refused, position, reason)}
          end
        end)

      {:ok, %{result | changed: Enum.reverse(result.changed)}}
    else
      {:error, :invalid_cooking_batch}
    end
  end

  def plan(_, _, _, _), do: {:error, :invalid_cooking_batch}

  defp consistent?({position, block}, containers) when is_map_key(containers.entries, position) do
    case containers.entries[position] do
      %{brewing: %Brewing{}} -> BrewingStand.stand?(block)
      %{campfire: %Campfire{}} -> Campfire.campfire?(block)
      %{kind: :crafter} -> Crafter.crafter?(block)
      _ -> cooking_consistent?({position, block}, containers)
    end
  end

  defp consistent?(_, _), do: false

  defp cooking_consistent?({position, block}, containers) do
    kind = CookingBlocks.kind(block)
    kind != nil and match?(%{kind: ^kind, cooking: %Cooking{}}, containers.entries[position])
  end

  # `CampfireBlockEntity.cookTick` or `cooldownTick` (VMC-032c6d): a cooked
  # slot drops its result at the block's corner (`Containers.dropItemStack`).
  defp advance(acc, key, position, block, %{campfire: campfire} = entry) do
    {next, drops} = Campfire.tick(campfire, block)

    with {:ok, containers, _} <-
           Containers.replace_campfire(acc.containers, position, entry.revision, next),
         {:ok, items} <- ContainerSpills.add_drops(acc.items, key, position, drops) do
      {:ok,
       %{
         acc
         | containers: containers,
           items: items,
           changed: if(next != campfire, do: [position | acc.changed], else: acc.changed)
       }}
    end
  end

  # `CrafterBlockEntity.serverTick` (VMC-032c6e): the block stops showing
  # `crafting` when the countdown ends.
  defp advance(acc, _key, position, block, %{kind: :crafter} = entry) do
    {next, replacement} = Crafter.tick(entry, block)

    with {:ok, containers, _} <-
           Containers.replace_crafter(acc.containers, position, entry.revision, next) do
      {:ok,
       %{
         acc
         | containers: containers,
           changes:
             if(replacement != block,
               do: Map.put(acc.changes, position, replacement),
               else: acc.changes
             ),
           changed: if(next != entry, do: [position | acc.changed], else: acc.changed)
       }}
    end
  end

  # `BrewingStandBlockEntity.serverTick`: its bottles' states, its dropped
  # remainders and the brew's level event.
  defp advance(acc, key, position, block, %{brewing: brewing} = entry) do
    {next, events} = Brewing.tick(brewing)
    bits = Enum.find_value(events, fn e -> match?({:bottles, _}, e) && elem(e, 1) end)
    replacement = if bits, do: BrewingStand.with_bottles(block, bits), else: block
    drops = for {:drop, stack} <- events, do: stack
    brewed = for {:level_event, type} <- events, do: {position, type, 0}

    with {:ok, containers, _} <-
           Containers.replace_brewing(acc.containers, position, entry.revision, next),
         {:ok, items} <- ContainerSpills.add_remainder(acc.items, key, position, drops) do
      content_changed = next.slots != brewing.slots

      {:ok,
       %{
         acc
         | containers: containers,
           items: items,
           changes:
             if(replacement != block or content_changed,
               do: Map.put(acc.changes, position, replacement),
               else: acc.changes
             ),
           changed:
             if(next != brewing or replacement != block,
               do: [position | acc.changed],
               else: acc.changed
             ),
           level_events: acc.level_events ++ brewed
       }}
    end
  end

  defp advance(acc, key, position, block, entry) do
    with {:ok, cooking, events} <- Cooking.step(entry.cooking, block),
         {:ok, replacement} <- lit(block, entry.cooking, cooking),
         recipes = uses(entry.recipes, events.completed),
         {:ok, containers} <- replace(acc.containers, position, entry, cooking, recipes),
         {:ok, items} <- ContainerSpills.add_remainder(acc.items, key, position, events.drops) do
      changed = cooking != entry.cooking or recipes != entry.recipes or replacement != block
      content_changed = cooking.slots != entry.cooking.slots or recipes != entry.recipes

      {:ok,
       %{
         acc
         | containers: containers,
           items: items,
           changes:
             if(replacement != block or content_changed,
               do: Map.put(acc.changes, position, replacement),
               else: acc.changes
             ),
           changed: if(changed, do: [position | acc.changed], else: acc.changed)
       }}
    end
  end

  defp uses(recipes, nil), do: recipes
  defp uses(recipes, key), do: Map.update(recipes, key, 1, &(&1 + 1))

  defp replace(containers, position, entry, cooking, recipes) do
    next = %{entry | cooking: cooking, recipes: recipes}

    cond do
      cooking.slots != entry.cooking.slots or recipes != entry.recipes ->
        with {:ok, updated, _} <-
               Containers.replace_cooking(containers, position, entry.revision, cooking, recipes),
             do: {:ok, updated}

      # Menu request revisions fence item identity/count and recipe awards.
      # The same region owns timers; progress cannot invalidate an item intent.
      CookingEntry.valid?(next) ->
        {:ok, %{containers | entries: Map.put(containers.entries, position, next)}}

      true ->
        {:error, :invalid_cooking_entry}
    end
  end
end
