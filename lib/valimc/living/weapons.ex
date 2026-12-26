defmodule Valimc.Living.Weapons do
  @moduledoc """
  What an item does in a fight (VMC-037n), from `CombatOracle`'s facts: its
  default attribute modifiers (the attack damage and speed of weapons and
  tools), its `weapon` component (wear per attack, the seconds a hit disables
  a shield), its `blocks_attacks` component (shields), the damage type it
  attacks with and the attack charge it needs, and a spear's reach, jab and
  charge (`attack_range`, `piercing_weapon`, `kinetic_weapon`, VMC-037q);
  and the player's base attributes.

  A stack's own attribute modifiers count (VMC-008c7); component patches of the
  others are not decoded yet (VMC-004b), so there it acts with its item's
  defaults.
  """
  use Valimc.Data.Facts, "registry/combat_facts.json"
  use Valimc.Data.Tags
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @modifiers "minecraft:attribute_modifiers"
  @operations %{"add_value" => 0, "add_multiplied_base" => 1, "add_multiplied_total" => 2}
  # `EquipmentSlotGroup`s by the slots they cover.
  @groups %{
    "any" => [:mainhand, :offhand, :feet, :legs, :chest, :head, :body, :saddle],
    "hand" => [:mainhand, :offhand],
    "armor" => [:feet, :legs, :chest, :head],
    "mainhand" => [:mainhand],
    "offhand" => [:offhand],
    "feet" => [:feet],
    "legs" => [:legs],
    "chest" => [:chest],
    "head" => [:head],
    "body" => [:body],
    "saddle" => [:saddle]
  }

  # A damage type set as a codec writes it: a tag (`{:tag, atom}`) or types.
  types = fn
    nil ->
      nil

    "#minecraft:" <> tag ->
      {:tag, String.to_atom(tag)}

    "minecraft:" <> type ->
      {:types, [String.to_atom(type)]}

    list when is_list(list) ->
      {:types, Enum.map(list, fn "minecraft:" <> t -> String.to_atom(t) end)}
  end

  # `KineticWeapon.Condition`, its speeds widened from floats.
  condition = fn
    nil ->
      nil

    c ->
      %{
        ticks: c["max_duration_ticks"],
        speed: Valimc.Data.Float32.round(Map.get(c, "min_speed", 0) * 1.0),
        relative: Valimc.Data.Float32.round(Map.get(c, "min_relative_speed", 0) * 1.0)
      }
  end

  @items Map.new(@facts["items"], fn {name, components} ->
           modifiers =
             for m <- Map.get(components, "minecraft:attribute_modifiers", []) do
               {m["type"], m["id"], m["amount"] * 1.0, Map.fetch!(@operations, m["operation"]),
                Map.fetch!(@groups, Map.get(m, "slot", "any"))}
             end

           weapon =
             case components["minecraft:weapon"] do
               nil ->
                 nil

               w ->
                 %{
                   wear: Map.get(w, "item_damage_per_attack", 1),
                   disables: Map.get(w, "disable_blocking_for_seconds", 0) * 1.0
                 }
             end

           blocks =
             case components["minecraft:blocks_attacks"] do
               nil ->
                 nil

               b ->
                 damage =
                   Map.get(b, "item_damage", %{"threshold" => 1, "base" => 0, "factor" => 1})

                 %{
                   delay: Map.get(b, "block_delay_seconds", 0) * 1.0,
                   disable_scale: Map.get(b, "disable_cooldown_scale", 1) * 1.0,
                   reductions:
                     for r <-
                           Map.get(b, "damage_reductions", [%{"base" => 0, "factor" => 1}]) do
                       %{
                         angle: Map.get(r, "horizontal_blocking_angle", 90) * 1.0,
                         types: types.(r["type"]),
                         base: r["base"] * 1.0,
                         factor: r["factor"] * 1.0
                       }
                     end,
                   item_damage:
                     {damage["threshold"] * 1.0, damage["base"] * 1.0, damage["factor"] * 1.0},
                   bypassed_by: types.(b["bypassed_by"]),
                   disabled_sound: b["disabled_sound"]
                 }
             end

           {ItemTypes.id(name),
            %{
              modifiers: modifiers,
              weapon: weapon,
              blocks_attacks: blocks,
              damage_type:
                case components["minecraft:damage_type"] do
                  nil -> nil
                  "minecraft:" <> type -> String.to_atom(type)
                end,
              minimum_charge: Map.get(components, "minecraft:minimum_attack_charge", 0) * 1.0,
              attack_range:
                case components["minecraft:attack_range"] do
                  nil ->
                    nil

                  r ->
                    Map.new(
                      ~w(min_reach max_reach min_creative_reach max_creative_reach hitbox_margin mob_factor),
                      fn key ->
                        default = if key == "mob_factor", do: 1, else: 0
                        {String.to_atom(key), Map.get(r, key, default) * 1.0}
                      end
                    )
                end,
              piercing:
                case components["minecraft:piercing_weapon"] do
                  nil ->
                    nil

                  p ->
                    %{
                      knockback: Map.get(p, "deals_knockback", true),
                      dismounts: Map.get(p, "dismounts", false),
                      sound: p["sound"],
                      hit_sound: p["hit_sound"]
                    }
                end,
              kinetic:
                case components["minecraft:kinetic_weapon"] do
                  nil ->
                    nil

                  k ->
                    %{
                      contact_cooldown: Map.get(k, "contact_cooldown_ticks", 10),
                      delay: Map.get(k, "delay_ticks", 0),
                      dismount: condition.(k["dismount_conditions"]),
                      knockback: condition.(k["knockback_conditions"]),
                      damage: condition.(k["damage_conditions"]),
                      multiplier: Map.get(k, "damage_multiplier", 1) * 1.0,
                      sound: k["sound"],
                      hit_sound: k["hit_sound"]
                    }
                end,
              animation:
                case components["minecraft:attack_animation"] do
                  nil -> nil
                  a -> {String.to_atom(Map.get(a, "type", "whack")), Map.get(a, "duration", 6)}
                end
            }}
         end)
  @player @facts["player_attributes"]
  tagged(swords(tags), do: MapSet.new(ids(tags, "item", "swords")))

  @doc """
  The attribute modifiers `stack` adds while in `slot`, its own or its
  item's, as `{attribute, id, amount, operation}` (operations 0 add, 1
  multiply the base, 2 multiply the total).
  """
  def modifiers(nil, _slot), do: []

  def modifiers(%ItemStack{components: components, removed: removed, item_id: id}, slot) do
    all =
      case components do
        %{@modifiers => own} when is_list(own) -> Enum.flat_map(own, &modifier/1)
        _ -> if MapSet.member?(removed, @modifiers), do: [], else: facts(id).modifiers
      end

    for {attribute, mid, amount, operation, slots} <- all,
        slot in slots,
        do: {attribute, mid, amount, operation}
  end

  defp modifier(%{"type" => type, "id" => id, "amount" => amount, "operation" => operation} = m)
       when is_number(amount) do
    [
      {type, id, amount * 1.0, Map.fetch!(@operations, operation),
       Map.fetch!(@groups, Map.get(m, "slot", "any"))}
    ]
  end

  # (An amount without end is none.)
  defp modifier(_modifier), do: []

  @doc "The `weapon` component: `%{wear, disables}` or nil."
  def weapon(stack), do: stack && facts(stack.item_id).weapon

  @doc "The `blocks_attacks` component (a shield's), or nil."
  def blocks_attacks(stack), do: stack && facts(stack.item_id).blocks_attacks

  @doc "The damage type an attack with `stack` deals (`ItemStack.getDamageSource`)."
  def damage_type(stack, default), do: (stack && facts(stack.item_id).damage_type) || default

  @doc "The attack charge `stack` needs (`minimum_attack_charge`), 0.0 for most items."
  def minimum_charge(stack), do: if(stack, do: facts(stack.item_id).minimum_charge, else: 0.0)

  @doc """
  A spear's `attack_range` (`%{min_reach, max_reach, min_creative_reach,
  max_creative_reach, hitbox_margin, mob_factor}`), or nil.
  """
  def attack_range(stack), do: stack && facts(stack.item_id).attack_range

  @doc "A spear's `piercing_weapon` (its jab: `%{knockback, dismounts, sound, hit_sound}`), or nil."
  def piercing(stack), do: stack && facts(stack.item_id).piercing

  @doc """
  A spear's `kinetic_weapon` (its charge: `%{contact_cooldown, delay,
  dismount, knockback, damage, multiplier, sound, hit_sound}`, each
  condition `%{ticks, speed, relative}` or nil), or nil.
  """
  def kinetic(stack), do: stack && facts(stack.item_id).kinetic

  @doc """
  The swing an attack with `stack` shows (`attack_animation`,
  `ItemStack.getAttackAnimation`): `{type, duration}`, vanilla's
  `{:whack, 6}` unless the item says otherwise.
  """
  def animation(stack), do: (stack && facts(stack.item_id).animation) || {:whack, 6}

  @doc "Whether `stack` is a sword (`#minecraft:swords`, which sweeps)."
  def sword?(stack), do: stack != nil and MapSet.member?(swords(), stack.item_id)

  @doc "A player's base value of attribute `name` (`Player.createAttributes`)."
  def player_base(name), do: Map.fetch!(@player, name)

  @doc "The attributes a player has."
  def player_attributes, do: Map.keys(@player)

  defp facts(id),
    do:
      Map.get(@items, id, %{
        modifiers: [],
        weapon: nil,
        blocks_attacks: nil,
        damage_type: nil,
        minimum_charge: 0.0,
        attack_range: nil,
        piercing: nil,
        kinetic: nil,
        animation: nil
      })
end
