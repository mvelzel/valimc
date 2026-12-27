defmodule Valimc.Living.Armor do
  @moduledoc """
  What a living entity's equipment does for it: armor, toughness and burning
  time attributes, the enchantments it carries per slot, armor wear when hit,
  and freeze-immune wearables (vanilla `LivingEntity.hurtArmor`, the armor item
  attribute modifiers, `EnchantmentHelper` slot visits).

  Equipment is a map of stacks by vanilla slot (`:head`, `:chest`, `:legs`,
  `:feet`, `:mainhand`, `:offhand`); `equipment/1` reads it from a player
  inventory and `put_equipment/2` writes worn armor back.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.Float32
  use Valimc.Data.Facts, "protocol/item_armor_wear.json"
  alias Valimc.Living.Durability
  alias Valimc.Menus.Inventory
  alias Valimc.Living.{Attributes, DamageSource, Enchant, OwnAttributes, Weapons}
  alias Valimc.Protocol.ItemStack

  @armor_id Attributes.fetch("armor")["id"]
  @toughness_id Attributes.fetch("armor_toughness")["id"]
  @hurt MapSet.new(@facts["damage_on_hurt"])
  @break_events Map.new(@facts["break_events"], fn {slot, event} ->
                  {Map.fetch!(%{"5" => :head, "6" => :chest, "7" => :legs, "8" => :feet}, slot),
                   event}
                end)
  tagged(freeze_immune(tags), do: MapSet.new(ids(tags, "item", "freeze_immune_wearables")))

  # Inventory slots of the equipment.
  @armor_slots [head: 5, chest: 6, legs: 7, feet: 8]

  @doc "A player's equipment: its worn armor, selected hotbar slot and offhand."
  def equipment(%Inventory{slots: slots, selected: selected}) do
    %{
      head: Map.get(slots, 5),
      chest: Map.get(slots, 6),
      legs: Map.get(slots, 7),
      feet: Map.get(slots, 8),
      mainhand: Map.get(slots, 36 + selected),
      offhand: Map.get(slots, 45)
    }
  end

  @doc "Write worn armor from `equipment` back into a player's inventory."
  def put_equipment(%Inventory{} = inventory, equipment) do
    slots =
      Enum.reduce(@armor_slots, inventory.slots, fn {slot, index}, slots ->
        case equipment[slot] do
          nil -> Map.delete(slots, index)
          stack -> Map.put(slots, index, stack)
        end
      end)

    %{inventory | slots: slots}
  end

  @doc "The entity event of armor breaking in `slot`."
  def break_event(slot), do: Map.fetch!(@break_events, slot)

  @doc """
  What `stack` adds to attributes while in `slot`, itself and by its enchantments, as
  `{attribute, id, amount, operation}` (`ItemStack.forEachModifier`).
  """
  def modifiers(nil, _slot), do: []

  def modifiers(%ItemStack{} = stack, slot) do
    # A stored level of zero is no enchantment here, as the oracles' stacks hold it.
    case for({_, level} = entry <- Enchant.levels(stack), level > 0, do: entry) do
      [] -> Weapons.modifiers(stack, slot)
      levels -> Weapons.modifiers(stack, slot) ++ Enchant.modifiers(levels, slot)
    end
  end

  # The attributes enchantments modify on a player's equipment.
  @enchanted ~w(burning_time explosion_knockback_resistance mining_efficiency oxygen_bonus
                sneaking_speed submerged_mining_speed sweeping_damage_ratio
                water_movement_efficiency)
             |> Enum.map(&("minecraft:" <> &1))

  @doc """
  The equipment's attributes: armor and toughness, and `enchanted`, those vanilla's
  enchantments change (VMC-037q) as `{base, modifiers}` with the values they give a player
  (burning time, oxygen bonus, mining efficiency, water movement efficiency...);
  `burning_time` is one of them. `own` is what a player has of its own of each
  (`Valimc.Living.attributes/1`).
  """
  def attributes(equipment, own \\ %{}) do
    given = given(equipment)
    enchanted = Map.new(@enchanted, &{&1, merged(&1, given, own)})

    %{
      armor: floor(total("minecraft:armor", given, own)),
      toughness: total("minecraft:armor_toughness", given, own),
      burning_time: enchanted_value(enchanted, "minecraft:burning_time"),
      enchanted: enchanted
    }
  end

  @doc "The attributes `protocol_attributes/1` holds."
  def attribute_names, do: ["minecraft:armor", "minecraft:armor_toughness" | @enchanted]

  defp given(equipment) do
    for slot <- [:mainhand, :offhand, :feet, :legs, :chest, :head],
        {name, id, amount, op} <- modifiers(equipment[slot], slot),
        do: {name, {id, amount, op}}
  end

  # `{base, modifiers}`.
  defp merged(name, given, own) do
    worn = for {^name, modifier} <- given, do: modifier
    OwnAttributes.merge(own, name, Weapons.player_base(name), worn)
  end

  defp total(name, given, own) do
    {base, modifiers} = merged(name, given, own)
    Attributes.value(name, base, modifiers)
  end

  @doc "A player's value of attribute `name` under the equipment's enchantments (`attributes/1`)."
  def enchanted_value(%{enchanted: enchanted}, name), do: enchanted_value(enchanted, name)

  def enchanted_value(enchanted, name) do
    {base, modifiers} = Map.fetch!(enchanted, name)
    Attributes.value(name, base, modifiers)
  end

  @doc "The protocol attributes of `attributes/1`: the enchanted ones with their modifiers."
  def protocol_attributes(%{armor: armor, toughness: toughness} = attributes) do
    [{@armor_id, armor * 1.0, []}, {@toughness_id, toughness * 1.0, []}] ++
      for name <- @enchanted do
        {base, modifiers} = attributes.enchanted[name]
        {Attributes.fetch(String.trim_leading(name, "minecraft:"))["id"], base, modifiers}
      end
  end

  @doc "The enchantments of each piece in vanilla's slot order, for `Living.Enchant`."
  def enchantments(equipment) do
    for slot <- [:mainhand, :offhand, :feet, :legs, :chest, :head],
        levels = Enchant.levels(equipment[slot]),
        levels != [],
        do: {slot, levels}
  end

  @doc "The `oxygen_bonus` attribute the equipment's enchantments give (Respiration), and `own`."
  def oxygen_bonus(equipment, own \\ %{}),
    do: total("minecraft:oxygen_bonus", given(equipment), own)

  @doc "Whether worn armor includes a freeze-immune wearable."
  def freeze_immune?(equipment),
    do:
      Enum.any?(Keyword.keys(@armor_slots), fn slot ->
        case equipment[slot] do
          nil -> false
          stack -> MapSet.member?(freeze_immune(), stack.item_id)
        end
      end)

  @doc """
  Wear armor for an admitted hit (`Inventory.hurtArmor`): each piece loses a
  quarter of the raw damage, at least one point: `{:ok, equipment, broken}`
  with broken `{slot, stack}` in vanilla's feet-to-head order. `slots` are the
  pieces it reaches (`hurtHelmet`: the head's).
  """
  def wear(
        equipment,
        source,
        amount,
        infinite,
        wear \\ &Enchant.wear/3,
        slots \\ [:feet, :legs, :chest, :head]
      )

  def wear(equipment, source, amount, infinite, wear, slots)
      when is_map(equipment) and is_number(amount) and amount >= 0 and
             amount <= 3.4028234663852886e38 and is_boolean(infinite) and
             is_function(wear, 3) do
    if DamageSource.known?(source) do
      amount = Float32.round(amount)

      if infinite or amount == 0 or not DamageSource.wears_armor?(source) do
        {:ok, equipment, []}
      else
        cost = trunc(min(max(Float32.round(amount / 4.0), 1.0), 2_147_483_647))

        {equipment, broken} =
          Enum.reduce(slots, {equipment, []}, fn slot, {equipment, broken} ->
            stack = equipment[slot]

            case wear_piece(stack, source, cost, wear) do
              {^stack, nil} -> {equipment, broken}
              {next, nil} -> {Map.put(equipment, slot, next), broken}
              {next, event} -> {Map.put(equipment, slot, next), [{slot, event} | broken]}
            end
          end)

        {:ok, equipment, Enum.reverse(broken)}
      end
    else
      {:error, :invalid_armor_wear}
    end
  end

  def wear(_, _, _, _, _, _), do: {:error, :invalid_armor_wear}

  defp wear_piece(nil, _source, _cost, _wear), do: {nil, nil}

  defp wear_piece(%ItemStack{} = stack, source, cost, wear) do
    allowed =
      MapSet.member?(@hurt, stack.item_id) and
        not MapSet.member?(stack.removed, "minecraft:equippable") and
        not resists?(stack, source)

    if allowed, do: Durability.hurt_and_break(stack, cost, false, wear), else: {stack, nil}
  end

  @doc """
  Whether `source` cannot hurt `stack`, worn or lying about (`ItemStack.canBeHurtBy`): its
  `damage_resistant` component names the damage type or a tag that has it.
  """
  def resists?(%ItemStack{} = stack, source) do
    case ItemStack.component(stack, "minecraft:damage_resistant") do
      nil -> false
      %{"types" => {:tag, tag}} -> DamageSource.in_tag?(source, tag)
      %{"types" => names} -> DamageSource.name(source) in names
    end
  end
end
