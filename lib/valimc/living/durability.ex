defmodule Valimc.Living.Durability do
  @moduledoc """
  Item wear (vanilla `ItemStack.hurtAndBreak`), shared by tools and armor: the
  stack's damage grows by what its enchantments leave of the cost
  (`Living.Enchant.wear/3`: Unbreaking), clamped to its maximum; at the
  maximum the item breaks.
  """
  alias Valimc.Blocks.MiningTools
  alias Valimc.Living.Enchant
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @doc "Whether nothing of `stack` is left to wear (`ItemStack.isBroken`)."
  def broken?(%ItemStack{} = stack), do: worn_to?(stack, 0)

  @doc "Wear `stack` by `cost`: `{remaining stack or nil, broken stack or nil}`."
  def hurt_and_break(stack, cost, infinite, wear \\ &Enchant.wear/3)

  def hurt_and_break(nil, _cost, infinite, _wear) when is_boolean(infinite), do: {nil, nil}

  def hurt_and_break(%ItemStack{} = stack, cost, infinite, wear)
      when is_boolean(infinite) and is_function(wear, 3) do
    case context(stack, cost, infinite) do
      :unchanged ->
        {stack, nil}

      {maximum, damage} ->
        left = wear.(Enchant.levels(stack), stack, cost)
        apply_wear(stack, maximum, damage, left)
    end
  end

  @doc "`ItemStack.nextDamageWillBreak`: whether one more point of wear breaks `stack`."
  def breaks_next?(%ItemStack{} = stack), do: worn_to?(stack, 1)

  defp worn_to?(stack, left) do
    case {ItemStack.component(stack, "minecraft:max_damage"),
          ItemStack.component(stack, "minecraft:damage")} do
      {max, damage} when is_integer(max) and is_integer(damage) ->
        ItemStack.component(stack, "minecraft:unbreakable") == nil and damage >= max - left

      _ ->
        false
    end
  end

  @doc "Stock mining wear of the tool that broke `state`."
  def mine(stack, state, infinite, wear \\ &Enchant.wear/3)
  def mine(nil, _state, infinite, _wear) when is_boolean(infinite), do: {nil, nil}

  def mine(%ItemStack{} = stack, state, infinite, wear),
    do: hurt_and_break(stack, MiningTools.damage_per_block(stack, state), infinite, wear)

  defp context(stack, cost, infinite) do
    maximum =
      component(stack, "minecraft:max_damage", ItemTypes.item(stack.item_id)["max_damage"])

    default_damage =
      if MapSet.member?(ItemTypes.defaults(stack.item_id).present, "minecraft:damage"), do: 0

    damage = component(stack, "minecraft:damage", default_damage)

    if infinite or cost == 0 or maximum == nil or damage == nil or
         component(stack, "minecraft:unbreakable", nil) != nil do
      :unchanged
    else
      {maximum, damage}
    end
  end

  defp apply_wear(stack, _maximum, _damage, 0), do: {stack, nil}

  defp apply_wear(stack, maximum, damage, wear) do
    # Native signed-int addition precedes clamping, including custom INT_MAX durability.
    value = min(damage, maximum) + wear
    value = if value > 2_147_483_647, do: value - 4_294_967_296, else: value
    value = value |> max(0) |> min(maximum)
    next = %{stack | components: Map.put(stack.components, "minecraft:damage", value)}
    if value >= maximum, do: {nil, next}, else: {next, nil}
  end

  defp component(stack, name, default),
    do:
      if(MapSet.member?(stack.removed, name),
        do: nil,
        else: Map.get(stack.components, name, default)
      )
end
