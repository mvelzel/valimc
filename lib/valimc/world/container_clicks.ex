defmodule Valimc.World.ContainerClicks do
  @moduledoc """
  A click in a chest's, a barrel's, a furnace's, a hopper's, a dispenser's or a crafter's menu (VMC-077i3): the container's owner
  applies it to the container and the player's inventory together, as a
  plain call from the player's group, with every gesture of the menu click
  engine (`Valimc.Menus.Click`): pick up, shift-click, swaps, creative clone,
  drags, double-click collect and throws. What a click throws out comes back
  for the player's session to drop (`drops: true`); a session that cannot
  drop where it stands asks for the clicks that drop nothing.

  Taking a furnace's earned output (its result while recipes are credited)
  awards the experience vanilla's `AbstractFurnaceBlockEntity` spawns as orbs
  at the player, and the player learns those recipes.
  """
  alias Valimc.Blocks.{Cooking, CookingAwards, CookingBlocks}
  alias Valimc.Menus.{Click, Inventory, Menu, RecipePlacement, Recipes}
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.Containers
  alias Valimc.Entity.ExperienceOrbs

  @storage Containers.storage()

  @doc """
  The menu's view of a container entry: a chest's rows and slots, a
  storage block's or a machine's kind and slots, or a furnace's kind and slots.
  """
  def view(%{rows: rows, slots: slots}), do: %{rows: rows, slots: slots}

  def view(%{kind: kind, slots: slots}) when is_map_key(@storage, kind),
    do: %{storage: kind, slots: slots}

  def view(%{kind: :crafter, slots: slots, disabled: disabled}),
    do: %{crafter: disabled, slots: slots}

  def view(%{kind: kind, slots: slots}), do: %{machine: kind, slots: slots}
  def view(%{brewing: brewing}), do: %{brewing: true, slots: brewing.slots}
  def view(%{kind: kind, cooking: cooking}), do: %{kind: kind, slots: cooking.slots}

  @doc """
  The click `action` on window `slot` with `button` against the container's
  `view`: `{:ok, slots, inventory, drops}`; with `drops` false a click that
  would drop anything is refused.
  """
  def plan(%{slots: _} = view, %Inventory{} = inventory, action, slot, button, drops \\ true) do
    with {:ok, menu} <- menu(view) do
      if drops do
        Click.plan(menu, view.slots, inventory, action, slot, button)
      else
        with {:ok, slots, inventory} <-
               Click.plan_without_drops(menu, view.slots, inventory, action, slot, button),
             do: {:ok, slots, inventory, []}
      end
    end
  end

  defp menu(%{rows: rows}), do: {:ok, Menu.chest(rows)}
  defp menu(%{machine: kind}), do: {:ok, Menu.machine(kind)}
  defp menu(%{crafter: disabled}), do: {:ok, Menu.crafter(disabled)}
  defp menu(%{storage: kind}), do: {:ok, Menu.storage(kind)}
  defp menu(%{brewing: true}), do: {:ok, Menu.brewing()}

  defp menu(%{kind: kind}) do
    with {:ok, block} <- CookingBlocks.placement(kind, 0.0), do: {:ok, Menu.cooking(block)}
  end

  @doc """
  Apply a click to the entry at `position` of `containers`: `{:ok, containers,
  inventory, orbs, learned, drops}`, where `orbs` are the experience orb
  records an earned output's withdrawal spawns at `at`, `learned` its recipes
  (or `:ghost`, for a recipe of the book whose items lack)
  and `drops` the stacks the click throws out.
  """
  # A crafter's slot toggle (`ServerboundContainerSlotStateChangedPacket`,
  # VMC-032c6e): only an empty slot changes (`setSlotState`).
  def apply(
        %Containers{} = containers,
        position,
        inventory,
        %{action: :slot_state, slot: slot, enabled: enabled},
        _at
      ) do
    with {:ok, %{kind: :crafter} = entry} <- Containers.observe(containers, position),
         next = Valimc.Blocks.Crafter.set_slot_state(entry, slot, enabled),
         {:ok, containers, _} <-
           if(next == entry,
             do: {:ok, containers, entry},
             else: Containers.replace_crafter(containers, position, entry.revision, next)
           ) do
      {:ok, containers, inventory, [], [], []}
    else
      {:ok, _} -> {:error, :missing_container}
      :error -> {:error, :missing_container}
      error -> error
    end
  end

  # A recipe of a furnace's book (`AbstractFurnaceMenu.handlePlacement`,
  # VMC-033i). The input was cleared before it was filled, so its progress
  # starts again; what the furnace earned stays with it.
  def apply(%Containers{} = containers, position, inventory, %{action: :place_recipe} = click, _) do
    with {:ok, %{cooking: %{slots: before} = cooking} = entry} <-
           Containers.observe(containers, position),
         recipe when recipe != nil <- Recipes.get(click.recipe),
         {placed, slots, inventory, drops} when drops == [] or click.drops <-
           RecipePlacement.plan(:cooking, before, inventory, recipe, click.all, click.creative),
         {:ok, block} <- CookingBlocks.placement(entry.kind, 0.0),
         {:ok, cleared} <- Cooking.edit_slots(cooking, {nil, elem(before, 1), nil}, block),
         {:ok, edited} <- Cooking.edit_slots(cleared, slots, block),
         {:ok, containers, _} <-
           Containers.replace_cooking(containers, position, entry.revision, edited, entry.recipes) do
      {:ok, containers, inventory, [], if(placed == :ghost, do: :ghost, else: []), drops}
    else
      :unchanged -> {:ok, containers, inventory, [], [], []}
      {:error, _} = error -> error
      _ -> {:error, :missing_container}
    end
  end

  def apply(%Containers{} = containers, position, inventory, click, at) do
    %{action: action, slot: slot, button: button} = click

    with {:ok, entry} <- Containers.observe(containers, position),
         {:ok, slots, inventory, drops} <-
           plan(view(entry), inventory, action, slot, button, Map.get(click, :drops, false)) do
      result =
        cond do
          slots == view(entry).slots ->
            {:ok, containers, inventory, [], []}

          Map.has_key?(entry, :slots) ->
            with {:ok, next, _} <-
                   Containers.replace(containers, position, entry.revision, slots),
                 do: {:ok, next, inventory, [], []}

          Map.has_key?(entry, :brewing) ->
            brewing = %{entry.brewing | slots: slots}

            with {:ok, next, _} <-
                   Containers.replace_brewing(containers, position, entry.revision, brewing),
                 do: {:ok, next, inventory, [], []}

          entry.recipes != %{} and withdrawal?(elem(entry.cooking.slots, 2), elem(slots, 2)) ->
            award(containers, position, entry, slots, inventory, at)

          true ->
            with {:ok, block} <- CookingBlocks.placement(entry.kind, 0.0),
                 {:ok, edited} <- Cooking.edit_slots(entry.cooking, slots, block),
                 {:ok, next, _} <-
                   Containers.replace_cooking(
                     containers,
                     position,
                     entry.revision,
                     edited,
                     entry.recipes
                   ),
                 do: {:ok, next, inventory, [], []}
        end

      case result do
        {:ok, containers, inventory, orbs, learned} ->
          cooked(click, entry, slots)
          {:ok, containers, inventory, orbs, learned, drops}

        error ->
          error
      end
    else
      :error -> {:error, :missing_container}
      error -> error
    end
  end

  # What the player took of a furnace's result counts as crafted (VMC-052a),
  # but not into a hotbar slot (`FurnaceResultSlot` has no `onSwapCraft`).
  defp cooked(%{action: action, player: player}, %{cooking: cooking}, slots)
       when action != :swap do
    with %{item_id: item, count: count} <- elem(cooking.slots, 2) do
      left = if stack = elem(slots, 2), do: stack.count, else: 0

      if left < count,
        do: Valimc.Player.Statistics.award(player, {:crafted, item}, count - left)
    end
  end

  # `PotionSlot.onTake`: a bottle with a potion, water too, left the stand.
  defp cooked(%{player: player}, %{brewing: brewing}, slots) when is_binary(player) do
    taken? =
      Enum.any?(0..2, fn slot ->
        stack = elem(brewing.slots, slot)

        stack != nil and not ItemStack.same_item?(stack, elem(slots, slot)) and
          ItemStack.component(stack, "minecraft:potion_contents") != nil
      end)

    if taken?, do: Valimc.Player.Advancements.trigger(player, :brewed_potion)
  end

  defp cooked(_click, _entry, _slots), do: :ok

  # Vanilla draws each recipe's fractional experience at random.
  defp award(containers, position, entry, slots, inventory, at) do
    recipes = entry.recipes |> CookingAwards.known() |> Map.keys() |> Enum.sort()

    draws =
      Map.new(recipes, fn name ->
        <<sample::24>> = :crypto.strong_rand_bytes(3)
        {name, sample}
      end)

    with {:ok, award} <- CookingAwards.plan(entry.recipes, draws),
         {:ok, block} <- CookingBlocks.placement(entry.kind, 0.0),
         {:ok, edited} <- Cooking.edit_slots(entry.cooking, slots, block),
         {:ok, next, _} <-
           Containers.replace_cooking(containers, position, entry.revision, edited, %{}) do
      {:ok, next, inventory, ExperienceOrbs.award(at, award), recipes}
    end
  end

  defp withdrawal?(nil, _), do: false
  defp withdrawal?(_, nil), do: true

  defp withdrawal?(before, after_stack),
    do: ItemStack.same_item?(before, after_stack) and after_stack.count < before.count
end
