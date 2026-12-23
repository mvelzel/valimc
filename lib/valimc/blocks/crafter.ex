defmodule Valimc.Blocks.Crafter do
  @moduledoc """
  Crafters (`CrafterBlock`, `CrafterBlockEntity`, VMC-032c6e): a 3×3 grid
  that crafts on a redstone pulse.

  Its owned entry is `%{kind: :crafter, slots, disabled, ticks}`: the nine
  grid stacks, the disabled slots as a bit mask (bit `i` for slot `i`) and
  `crafting_ticks_remaining`, which holds the block's `crafting` state for
  six ticks after a craft. The `triggered` data slot is the block state's
  `triggered`, which the redstone rules set together with vanilla's block
  entity flag.

  A craft (`dispenseFrom`) takes the grid's recipe (the crafting table's,
  `Valimc.Menus.Crafting`), shrinks every filled slot by one and ejects the
  result and the recipe's remainders through the front face.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.Blocks
  alias Valimc.Menus.{Crafting, MapItems}
  alias Valimc.Protocol.ItemStack

  @states Blocks.states("crafter")
  @all_slots 0b111111111
  @max_crafting_ticks 6
  @directions %{
    "down" => {0, -1, 0},
    "up" => {0, 1, 0},
    "north" => {0, 0, -1},
    "south" => {0, 0, 1},
    "west" => {-1, 0, 0},
    "east" => {1, 0, 0}
  }
  # `Direction.get3DDataValue`: down, up, north, south, west, east.
  @data_values %{"down" => 0, "up" => 1, "north" => 2, "south" => 3, "west" => 4, "east" => 5}

  @impl true
  def block_entity(state) when state in @states, do: :crafter
  def block_entity(_state), do: nil

  @doc "Whether a block state is a crafter."
  def crafter?(state), do: is_integer(state) and state in @states

  @doc "An empty crafter entry's fields."
  def new, do: %{kind: :crafter, slots: Tuple.duplicate(nil, 9), disabled: 0, ticks: 0}

  @doc "Whether an entry's fields are a crafter's."
  def valid?(%{kind: :crafter, slots: slots, disabled: disabled, ticks: ticks})
      when is_tuple(slots) and tuple_size(slots) == 9 and is_integer(disabled) and
             disabled in 0..@all_slots and is_integer(ticks) and
             ticks in -2_147_483_648..2_147_483_647 do
    Enum.all?(0..8, fn slot -> not disabled?(disabled, slot) or elem(slots, slot) == nil end)
  end

  def valid?(_), do: false

  @doc "The front a crafter's `orientation` faces: its unit step."
  def front(state), do: Map.fetch!(@directions, front_name(state))

  @doc "The front's `Direction.get3DDataValue` (the dispense particles' data, 2010)."
  def front_data(state), do: Map.fetch!(@data_values, front_name(state))

  defp front_name(state), do: state |> property("orientation") |> String.split("_") |> hd()

  @doc "Whether the block state is `triggered` (the menu's tenth data slot)."
  def triggered?(state), do: crafter?(state) and property(state, "triggered") == "true"

  @doc "Whether the block state shows `crafting`."
  def crafting?(state), do: crafter?(state) and property(state, "crafting") == "true"

  @doc "The state with `crafting` set."
  def with_crafting(state, crafting) when is_boolean(crafting) do
    Blocks.state(
      "crafter",
      Map.put(Map.new(Blocks.properties(state)), "crafting", Atom.to_string(crafting))
    )
  end

  @doc "Whether `slot` is disabled in a mask."
  def disabled?(disabled, slot) when is_integer(disabled) and slot in 0..8,
    do: Bitwise.band(disabled, Bitwise.bsl(1, slot)) != 0

  def disabled?(_disabled, _slot), do: false

  @doc """
  `CrafterBlockEntity.setSlotState`: an empty slot is disabled or enabled;
  a filled one keeps its state (`slotCanBeDisabled`).
  """
  def set_slot_state(%{slots: slots, disabled: disabled} = entry, slot, enabled)
      when slot in 0..8 and is_boolean(enabled) do
    if elem(slots, slot) == nil do
      bit = Bitwise.bsl(1, slot)

      %{
        entry
        | disabled:
            if(enabled,
              do: Bitwise.band(disabled, Bitwise.bnot(bit)),
              else: Bitwise.bor(disabled, bit)
            )
      }
    else
      entry
    end
  end

  def set_slot_state(entry, _slot, _enabled), do: entry

  @doc """
  The ten data slots of the menu (`containerData`): each slot's state (1
  disabled) and `triggered`.
  """
  def data(%{disabled: disabled}, block),
    do:
      Enum.map(0..8, &if(disabled?(disabled, &1), do: 1, else: 0)) ++
        [if(triggered?(block), do: 1, else: 0)]

  @doc """
  `canPlaceItem`, the smart distribution hoppers fill through: an enabled
  slot that is not full, and no later enabled slot empty or holding fewer
  of the same item.
  """
  def can_place?(%{slots: slots, disabled: disabled}, slot, _stack) do
    current = elem(slots, slot)

    cond do
      disabled?(disabled, slot) -> false
      current == nil -> true
      current.count >= ItemStack.max_stack_size(current) -> false
      true -> not smaller_stack?(slots, disabled, current, slot)
    end
  end

  defp smaller_stack?(slots, disabled, base, slot) when slot < 8 do
    Enum.any?((slot + 1)..8, fn i ->
      other = elem(slots, i)

      not disabled?(disabled, i) and
        (other == nil or (other.count < base.count and ItemStack.same_item?(other, base)))
    end)
  end

  defp smaller_stack?(_slots, _disabled, _base, _slot), do: false

  @doc "`getRedstoneSignal`: the slots that are filled or disabled."
  def signal(%{slots: slots, disabled: disabled}),
    do: Enum.count(0..8, &(elem(slots, &1) != nil or disabled?(disabled, &1)))

  @doc """
  The grid's result as the menu shows it (`refreshRecipeResult`), or nil.
  """
  def result(%{slots: slots}) do
    case Crafting.result(Tuple.to_list(slots)) do
      {:ok, result} -> result
      _ -> nil
    end
  end

  @doc """
  `CrafterBlock.dispenseFrom`'s craft: `{:ok, recipe, result, remainders, entry}`
  with every filled slot shrunk by one and the crafting ticks set, or
  `:none` (level event 1050).
  """
  def craft(%{slots: slots} = entry) do
    case Crafting.recipe(Tuple.to_list(slots)) do
      {:ok, name, result} ->
        stacks = Tuple.to_list(slots)

        remainders = stacks |> Crafting.remainders() |> Enum.reject(&is_nil/1)

        shrunk =
          Enum.map(stacks, fn
            nil -> nil
            %{count: 1} -> nil
            stack -> %{stack | count: stack.count - 1}
          end)

        {:ok, name, MapItems.taken(result), remainders,
         %{entry | slots: List.to_tuple(shrunk), ticks: @max_crafting_ticks}}

      _ ->
        :none
    end
  end

  @doc """
  `CrafterBlockEntity.serverTick`: `{entry, block}` a tick later; the block
  stops showing `crafting` when the countdown reaches zero.
  """
  def tick(%{ticks: ticks} = entry, block) do
    case ticks - 1 do
      0 -> {%{entry | ticks: 0}, with_crafting(block, false)}
      left when left > 0 -> {%{entry | ticks: left}, block}
      _ -> {entry, block}
    end
  end

  @doc "Whether the entry still counts its crafting ticks down."
  def ticks?(%{ticks: ticks}), do: ticks > 0

  defp property(state, name), do: state |> Blocks.properties() |> List.keyfind(name, 0) |> elem(1)
end
