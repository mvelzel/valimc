defmodule Valimc.Blocks.Campfire do
  @moduledoc """
  Campfires and soul campfires (`CampfireBlock`, `CampfireBlockEntity`,
  VMC-032c6d). The block owns a campfire entry
  (`Valimc.World.Containers.create_owned/4` with `:campfire`) whose
  `%Campfire{}` holds four slots with each slot's cooking progress and total,
  ticking with the furnaces: a lit campfire cooks (`cookTick`), an unlit one
  cools (`cooldownTick`).

  The recipes are 26.3's `minecraft:campfire_cooking`
  (`priv/crafting/campfire.json`, `CampfireOracle facts`). A use with one of
  their inputs puts one item in the first empty slot (`placeFood`); a douser
  (`#minecraft:douses_campfires`, shovels) puts a lit campfire out; flint and
  steel or a fire charge lights one that is neither lit nor waterlogged
  (`canLight`). What a campfire shows (its items) goes to clients as its
  update tag.
  """
  use Valimc.Blocks.Behaviour
  use Valimc.Data.Facts, "crafting/campfire.json"
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.{ItemData, ItemStack, ItemTypes}

  defstruct slots: {nil, nil, nil, nil}, progress: {0, 0, 0, 0}, totals: {0, 0, 0, 0}

  @type t :: %__MODULE__{}

  @names ["campfire", "soul_campfire"]
  @states Enum.flat_map(@names, &Enum.to_list(Blocks.states(&1)))
  @state_set MapSet.new(@states)

  @recipes Map.new(@facts["recipes"], fn row ->
             {ItemTypes.id(row["input"]),
              {%ItemStack{item_id: ItemTypes.id(row["result"]), count: row["count"]},
               row["ticks"]}}
           end)
  @inputs MapSet.new(@facts["inputs"], &ItemTypes.id/1)

  @tags Valimc.Protocol.Data.tags()
  @dousers MapSet.new(@tags["minecraft:item"]["minecraft:douses_campfires"])
  @douses_fire MapSet.new(@tags["minecraft:potion"]["minecraft:douses_fire"])

  @int_max 2_147_483_647

  unless map_size(@recipes) == 9 and MapSet.equal?(@inputs, MapSet.new(Map.keys(@recipes))) and
           MapSet.size(@dousers) > 0 and length(@states) == 64,
         do: raise("Wrong campfire facts")

  @impl true
  def block_entity(state) when is_integer(state) do
    if MapSet.member?(@state_set, state), do: :campfire
  end

  def block_entity(_state), do: nil

  @doc "Whether a block state is a campfire or a soul campfire."
  def campfire?(state), do: is_integer(state) and MapSet.member?(@state_set, state)

  @doc "Every campfire state."
  def states, do: @states

  @doc "Whether a campfire state is lit (`CampfireBlock.isLitCampfire`)."
  def lit?(state), do: campfire?(state) and property(state, "lit") == "true"

  @doc "Whether flint and steel or a fire charge lights it (`CampfireBlock.canLight`)."
  def can_light?(state),
    do:
      campfire?(state) and property(state, "lit") == "false" and
        property(state, "waterlogged") == "false"

  @doc "The campfire state with `lit` set."
  def with_lit(state, lit) when is_boolean(lit) do
    if campfire?(state) do
      name = Blocks.name(Blocks.block_id(state))
      Blocks.state(name, Map.put(Map.new(Blocks.properties(state)), "lit", Atom.to_string(lit)))
    else
      state
    end
  end

  @doc "Whether a held stack puts a lit campfire out (`#douses_campfires`)."
  def douser?(%ItemStack{item_id: id}), do: MapSet.member?(@dousers, id)
  def douser?(_), do: false

  @doc "Whether a potion douses fire (`#douses_fire`, water)."
  def douses_fire?(potion), do: is_integer(potion) and MapSet.member?(@douses_fire, potion)

  @doc "Whether a stack is a campfire input (`RecipePropertySet.CAMPFIRE_INPUT`)."
  def input?(%ItemStack{item_id: id}), do: MapSet.member?(@inputs, id)
  def input?(_), do: false

  @doc "The recipe for an item: `{result, cooking_time}`, or nil."
  def recipe(%ItemStack{item_id: id}), do: Map.get(@recipes, id)
  def recipe(_), do: nil

  @doc "Whether a campfire's state is in its bounds."
  def valid?(%__MODULE__{slots: slots, progress: progress, totals: totals}) do
    is_tuple(slots) and tuple_size(slots) == 4 and is_tuple(progress) and
      tuple_size(progress) == 4 and is_tuple(totals) and tuple_size(totals) == 4 and
      Enum.all?(
        Tuple.to_list(slots),
        &(&1 == nil or match?(%ItemStack{count: c} when c >= 1, &1))
      ) and
      Enum.all?(
        Tuple.to_list(progress) ++ Tuple.to_list(totals),
        &(is_integer(&1) and &1 in -@int_max..@int_max)
      )
  end

  def valid?(_), do: false

  @doc "Whether a campfire holds nothing and counts nothing (a fresh entry)."
  def empty?(%__MODULE__{} = c), do: c == %__MODULE__{}
  def empty?(_), do: false

  @doc """
  `placeFood`: one of `stack` in the first empty slot, with its recipe's
  cooking time and no progress. `{:ok, campfire}`, or `:full` when no slot is
  empty or the first empty one finds no recipe.
  """
  def place_food(%__MODULE__{slots: slots} = c, %ItemStack{} = stack) do
    case Enum.find_index(Tuple.to_list(slots), &is_nil/1) do
      nil ->
        :full

      slot ->
        case recipe(stack) do
          nil ->
            :full

          {_result, ticks} ->
            {:ok,
             %{
               c
               | slots: put_elem(slots, slot, %{stack | count: 1}),
                 progress: put_elem(c.progress, slot, 0),
                 totals: put_elem(c.totals, slot, ticks)
             }}
        end
    end
  end

  @doc """
  `cookTick`, a lit campfire's tick: each filled slot's progress grows, and a
  slot that reached its total drops its recipe's result (the item itself
  without one) and empties, its progress kept. `{campfire, drops}`.
  """
  def cook_tick(%__MODULE__{} = c) do
    Enum.reduce(0..3, {c, []}, fn slot, {c, drops} ->
      case elem(c.slots, slot) do
        nil ->
          {c, drops}

        stack ->
          progress = min(elem(c.progress, slot) + 1, @int_max)
          c = %{c | progress: put_elem(c.progress, slot, progress)}

          if progress >= elem(c.totals, slot) do
            result =
              case recipe(stack) do
                {result, _} -> result
                nil -> stack
              end

            {%{c | slots: put_elem(c.slots, slot, nil)}, drops ++ [result]}
          else
            {c, drops}
          end
      end
    end)
  end

  @doc "`cooldownTick`, an unlit campfire's tick: each progress falls by two, within its total."
  def cooldown_tick(%__MODULE__{} = c) do
    progress =
      for slot <- 0..3 do
        p = elem(c.progress, slot)
        # `Mth.clamp(progress - 2, 0, total)`.
        if p > 0, do: if(p - 2 < 0, do: 0, else: min(p - 2, elem(c.totals, slot))), else: p
      end

    %{c | progress: List.to_tuple(progress)}
  end

  @doc "Whether the campfire's tick would change it (`setChanged`), lit or not."
  def ticks?(%__MODULE__{} = c, true), do: Enum.any?(Tuple.to_list(c.slots), &(&1 != nil))
  def ticks?(%__MODULE__{} = c, false), do: Enum.any?(Tuple.to_list(c.progress), &(&1 > 0))

  @doc "One tick of a campfire in `block`: `{campfire, drops}`."
  def tick(%__MODULE__{} = c, block) do
    if lit?(block), do: cook_tick(c), else: {cooldown_tick(c), []}
  end

  @doc """
  The update tag clients render the campfire's items from (`getUpdateTag`:
  `Items`, written even when empty), as network NBT.
  """
  def update_tag(%__MODULE__{slots: slots}) do
    IO.iodata_to_binary(Valimc.Data.NBT.encode({:compound, %{"Items" => items_tag(slots)}}))
  end

  @doc "`ContainerHelper.saveAllItems`: the filled slots with their `Slot`."
  def items_tag(slots) do
    slots
    |> Tuple.to_list()
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {nil, _} ->
        []

      {%ItemStack{} = stack, slot} ->
        {:compound, item} = ItemData.tag(stack)
        [{:compound, Map.put(item, "Slot", {:byte, slot})}]
    end)
    |> Valimc.Data.NBT.list()
  end

  defp property(state, name) do
    case List.keyfind(Blocks.properties(state), name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end
end
