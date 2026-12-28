defmodule Valimc.Blocks.Brewing do
  @moduledoc """
  The brewing stand (VMC-034o): it brews by the `minecraft:brewing` recipes in
  use (`Valimc.Menus.Recipes`) and burns vanilla's fuels
  (`priv/crafting/brewing.json`, `BrewingOracle facts`). `tick/2` is
  `BrewingStandBlockEntity.serverTick` as a pure step over the five slots (three
  bottles, the ingredient, the fuel) and the stand's times.

  A stand's state is `%Brewing{}`: its five slots, the brew time left and its
  total, the fuel uses left and their total, the fuel's speed, the ingredient
  a brew started with (`ingredient`, an item id) and the bottle bits last
  shown on the block (`shown`, nil before the first tick).
  """
  use Valimc.Data.Facts, "crafting/brewing.json"
  use Valimc.Data.Tags
  alias Valimc.Blocks.ItemNumber
  alias Valimc.Menus.Recipes
  alias Valimc.Menus.Recipes.Assembly
  alias Valimc.Protocol.{ItemPredicate, ItemStack, ItemTypes, PotionContents}

  # A placed stand's totals start at 0; a saved one without them reads 400
  # and 20 (`loadAdditional`).
  defstruct slots: {nil, nil, nil, nil, nil},
            brew_time: 0,
            total_brew_time: 0,
            fuel: 0,
            total_fuel: 0,
            speed: 1.0,
            ingredient: nil,
            shown: nil

  @type t :: %__MODULE__{}

  tagged(bottles(tags), do: MapSet.new(ids(tags, "item", "brewing_potion_inputs")))

  @fuels Map.new(@facts["fuels"], fn row ->
           {ItemTypes.id(row["item"]), {row["uses"], row["speed"] * 1.0}}
         end)

  @int_max 2_147_483_647

  @doc "Whether a stand's state is in its bounds (slots, times, speed, ingredient, bottles)."
  def valid?(%__MODULE__{slots: slots} = b) do
    is_tuple(slots) and tuple_size(slots) == 5 and
      Enum.all?(
        Tuple.to_list(slots),
        &(&1 == nil or match?(%ItemStack{count: c} when c >= 1, &1))
      ) and
      Enum.all?(
        [b.brew_time, b.total_brew_time, b.fuel, b.total_fuel],
        &(is_integer(&1) and &1 in 0..@int_max)
      ) and
      is_float(b.speed) and Valimc.Data.Float32.round(b.speed) == b.speed and
      (b.ingredient == nil or (is_integer(b.ingredient) and b.ingredient in 0..@int_max)) and
      (b.shown == nil or
         (is_list(b.shown) and length(b.shown) == 3 and Enum.all?(b.shown, &is_boolean/1)))
  end

  def valid?(_), do: false

  @doc "Whether a stand holds nothing and runs nothing (an empty entry)."
  def empty?(%__MODULE__{slots: {nil, nil, nil, nil, nil}, brew_time: 0, fuel: 0}), do: true
  def empty?(_), do: false

  @doc "Whether `stack` is a reagent (`RecipePropertySet.BREWING_REAGENTS`)."
  def reagent?(%ItemStack{item_id: id}), do: Recipes.input?("brewing_reagent", id)
  def reagent?(_), do: false

  @doc "Whether `stack` may stand in a bottle slot (`PotionIngredient.isPotionInput`)."
  def potion_input?(%ItemStack{item_id: id}),
    do: MapSet.member?(bottles(), id) or Recipes.input?("brewing_input", id)

  def potion_input?(_), do: false

  @doc "Whether `stack` fuels a stand (its `brewing_fuel` component)."
  def fuel?(stack), do: fuel(stack) != nil

  # `{uses, speed}`; fewer than no uses are none.
  defp fuel(%ItemStack{item_id: id, removed: removed, components: components} = stack) do
    of = fn field, at, default ->
      stock = &elem(@fuels[&1], at)
      ItemNumber.resolve(stack, "minecraft:brewing_fuel", field, Map.keys(@fuels), stock, default)
    end

    cond do
      MapSet.member?(removed, "minecraft:brewing_fuel") ->
        nil

      Map.has_key?(components, "minecraft:brewing_fuel") ->
        {max(of.("uses", 0, 0), 0), of.("speed_multiplier", 1, 1.0)}

      true ->
        @fuels[id]
    end
  end

  defp fuel(_), do: nil

  @doc "What a recipe makes of `bottle` with `reagent` (`BrewingRecipe.assemble`), or nil."
  def brew(%ItemStack{item_id: input} = bottle, %ItemStack{item_id: item} = reagent) do
    Recipes.table().brewing
    |> Map.get({input, item}, [])
    |> Enum.find_value(fn recipe ->
      if holds?(recipe.input.potions, bottle) and holds?(recipe.reagent.potions, reagent),
        do: recipe.result
    end)
  end

  def brew(_, _), do: nil

  # `PotionsPredicate`: no demand, any contents or one of these potions, and what
  # is asked of the effects.
  defp holds?(nil, _stack), do: true
  defp holds?(:any, stack), do: ItemStack.has_component?(stack, "minecraft:potion_contents")

  defp holds?({potions, effects}, stack) do
    holds?(potions, stack) and
      ItemPredicate.matches?(effects, &ItemPredicate.component(stack, &1))
  end

  defp holds?(potions, stack), do: MapSet.member?(potions, potion(stack))

  # The potion of a stack's contents, its own or its item's default.
  defp potion(%ItemStack{components: components, removed: removed, item_id: id}) do
    cond do
      MapSet.member?(removed, "minecraft:potion_contents") ->
        nil

      Map.has_key?(components, "minecraft:potion_contents") ->
        components["minecraft:potion_contents"].potion

      bytes = ItemTypes.defaults(id).values["minecraft:potion_contents"] ->
        {value, <<>>} = PotionContents.take(bytes)
        value.potion

      true ->
        nil
    end
  end

  @doc """
  One `serverTick`: `{stand, events}`. The slots are 0..2 the bottles, 3 the
  ingredient and 4 the fuel. Events, in order: `:changed` (`setChanged`),
  `{:drop, stack}` (a remainder dropped at the stand), `{:level_event, 1035}`
  (a brew finished) and `{:bottles, [b0, b1, b2]}` (the `has_bottle_*`
  states to set).
  """
  def tick(%__MODULE__{slots: tuple} = stand) do
    slots =
      for {stack, i} <- Enum.with_index(Tuple.to_list(tuple)),
          stack != nil,
          into: %{},
          do: {i, stack}

    {stand, slots, events} = tick(stand, slots)
    {%{stand | slots: List.to_tuple(for i <- 0..4, do: slots[i])}, events}
  end

  defp tick(%__MODULE__{} = stand, slots) do
    {stand, slots, events} = refuel(stand, slots, [])
    brewable = brewable?(slots)
    ingredient = slots[3]

    {stand, slots, events} =
      cond do
        stand.brew_time > 0 ->
          stand = %{stand | brew_time: stand.brew_time - 1}

          cond do
            stand.brew_time == 0 and brewable ->
              {slots, events} = do_brew(slots, events)
              {stand, slots, [:changed | events]}

            not brewable or ingredient == nil or ingredient.item_id != stand.ingredient ->
              {%{stand | brew_time: 0}, slots, [:changed | events]}

            true ->
              {stand, slots, [:changed | events]}
          end

        brewable and stand.fuel > 0 ->
          speed = if stand.speed > 0.0, do: stand.speed, else: 1.0

          time =
            ceil(Valimc.Data.Float32.round(min(400.0 / speed, @int_max * 1.0))) |> min(@int_max)

          stand = %{
            stand
            | fuel: stand.fuel - 1,
              brew_time: time,
              total_brew_time: time,
              ingredient: ingredient.item_id
          }

          {stand, slots, [:changed | events]}

        true ->
          {stand, slots, events}
      end

    bits = for slot <- 0..2, do: slots[slot] != nil

    if bits == stand.shown,
      do: {stand, slots, Enum.reverse(events)},
      else: {%{stand | shown: bits}, slots, Enum.reverse([{:bottles, bits} | events])}
  end

  defp refuel(%{fuel: fuel} = stand, slots, events) when fuel <= 0 do
    case fuel(slots[4]) do
      nil ->
        {stand, slots, events}

      {uses, speed} ->
        {left, events} = shrink(slots[4], events)
        stand = %{stand | fuel: uses, total_fuel: uses, speed: speed}
        {stand, put(slots, 4, left), [:changed | events]}
    end
  end

  defp refuel(stand, slots, events), do: {stand, slots, events}

  # One taken off `stack`: its remainder replaces it when it runs out, and
  # drops beside the stand otherwise.
  defp shrink(stack, events) do
    remainder = Assembly.remainder(stack)
    left = if stack.count > 1, do: %{stack | count: stack.count - 1}

    cond do
      remainder == nil -> {left, events}
      left == nil -> {remainder, events}
      true -> {left, [{:drop, remainder} | events]}
    end
  end

  defp brewable?(slots) do
    ingredient = slots[3]

    reagent?(ingredient) and
      Enum.any?(0..2, fn slot -> slots[slot] != nil and brew(slots[slot], ingredient) != nil end)
  end

  defp do_brew(slots, events) do
    ingredient = slots[3]

    slots =
      Enum.reduce(0..2, slots, fn slot, slots ->
        case slots[slot] && brew(slots[slot], ingredient) do
          nil -> slots
          made -> Map.put(slots, slot, made)
        end
      end)

    {left, events} = shrink(ingredient, events)
    {put(slots, 3, left), [{:level_event, 1035} | events]}
  end

  defp put(slots, slot, nil), do: Map.delete(slots, slot)
  defp put(slots, slot, stack), do: Map.put(slots, slot, stack)
end
