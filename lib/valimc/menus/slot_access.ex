defmodule Valimc.Menus.SlotAccess do
  @moduledoc """
  What commands do to slots (`SlotCollection`, VMC-053q5), run by the process that
  owns them on whatever holds them: a player, an entity or a container block.

  A holder is `{get, put}` over the owner's own state `acc`: `get.(acc, slot)` is
  `{:ok, stack | nil}` or `:none` where it has no such slot, `put.(acc, slot,
  stack)` is `{:ok, acc}` or `:refused`. Operations and their replies:

  - `{:read, slots}`: the stacks of those it has, nil for an empty one;
  - `{:put, slots, stacks, mode}`: `{selected, changed}`, the slots of those it has
    that got a stack to take and those that took it. The stacks go in once each
    (`:once`), over and over (`:cycle`) or once and then nothing (`:clear`);
  - `{:place, first, stacks}`: each stack (or nil) into the slot as many after
    `first`; whether each went in;
  - `{:take, slots}`: `{slot, stack | nil}` of those it has, and `{:exchange, [{slot,
    was, stack}]}`, which puts back what a command made of them: the slots that took
    theirs, or `:stale` with nothing done if one holds something else by now.
  """
  alias Valimc.Menus.SlotRanges
  alias Valimc.Protocol.ItemStack

  @doc "The reply to `operation` and the state after it."
  def run({:read, slots}, acc, {get, _put}),
    do: {for(slot <- slots, {:ok, stack} <- [get.(acc, slot)], do: stack), acc}

  def run({:put, slots, stacks, mode}, acc, {get, put}) do
    slots = Enum.filter(slots, &(get.(acc, &1) != :none))

    {changed, acc} =
      slots
      |> Enum.zip(supply(stacks, mode))
      |> Enum.reduce({0, acc}, fn {slot, stack}, {changed, acc} ->
        case put.(acc, slot, stack) do
          {:ok, acc} -> {changed + 1, acc}
          :refused -> {changed, acc}
        end
      end)

    selected = if mode == :once, do: min(length(slots), length(stacks)), else: length(slots)
    {{selected, changed}, acc}
  end

  def run({:place, first, stacks}, acc, {get, put}) do
    stacks
    |> Enum.with_index(first)
    |> Enum.map_reduce(acc, fn {stack, slot}, acc ->
      with {:ok, _} <- get.(acc, slot),
           {:ok, acc} <- put.(acc, slot, stack) do
        {true, acc}
      else
        _ -> {false, acc}
      end
    end)
  end

  def run({:take, slots}, acc, {get, _put}),
    do: {for(slot <- slots, {:ok, stack} <- [get.(acc, slot)], do: {slot, stack}), acc}

  def run({:exchange, changes}, acc, {get, put}) do
    if Enum.all?(changes, fn {slot, was, _} -> get.(acc, slot) == {:ok, was} end) do
      Enum.flat_map_reduce(changes, acc, fn {slot, _was, stack}, acc ->
        case put.(acc, slot, stack) do
          {:ok, acc} -> {[slot], acc}
          :refused -> {[], acc}
        end
      end)
    else
      {:stale, acc}
    end
  end

  @doc """
  Whether a living entity's equipment slot takes `stack`
  (`createEquipmentSlotAccess`): the hands and the head anything, the others
  what is made for them.
  """
  def wears?(_slot, nil), do: true

  def wears?(slot, stack) do
    case SlotRanges.equipment(slot) do
      any when any in [:mainhand, :offhand, :head] ->
        true

      worn ->
        case ItemStack.component(stack, "minecraft:equippable") do
          %{"slot" => name} -> name == Atom.to_string(worn)
          _ -> false
        end
    end
  end

  defp supply(stacks, :once), do: stacks
  defp supply(stacks, :cycle), do: Stream.cycle(stacks)
  defp supply(stacks, :clear), do: Stream.concat(stacks, Stream.cycle([nil]))
end
