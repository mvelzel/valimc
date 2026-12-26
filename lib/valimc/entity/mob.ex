defmodule Valimc.Entity.Mob do
  @moduledoc """
  The living part of a mob's record (VMC-043a), as vanilla's `LivingEntity`
  and `Mob` hold it: its living state (`Valimc.Living`: health with its hurt
  and death timers, absorption, effects, fire, air, freezing), its equipment
  by slot, its attribute overrides over the type's defaults, what its
  record keeps of its AI (`ai`: its random and a brain's saved memories,
  VMC-041a) and whether it is persistent (a name tag's
  `setPersistenceRequired`, VMC-042a). A mob lives in its section's
  resource (VMC-081d); this is the record it starts from and is read as.

  Attributes are the type's generated defaults (`Valimc.Data.EntityTypes`)
  with `attributes` overriding a base value and adding modifiers, as
  `%{name => %{base: float | nil, modifiers: [{id, amount, operation}]}}`;
  its equipment adds its items' stock modifiers (`value/3`).

  A mob remembers the player who last hurt it for 100 ticks
  (`lastHurtByPlayer`): only a death within them drops experience and the
  player-only loot. `hurt_by` is the last living entity that hurt it, for
  VMC-041a's targeting.

  A mob on a lead (VMC-043c3, `Leashable.LeashData`) has `leash`: its
  `holder` (`{:player, uuid}` or a fence knot's `{:knot, {x, y, z}}`), the
  holder's network id once found (`id`, which observers are linked to),
  its angular momentum and whether it was `restored` from its record
  (`delayedLeashInfo`: it looks for its holder first). Its `home` is
  `Mob.setHomeTo`'s `{{x, y, z}, radius}`, nil for none; both are saved.

  A mob riding another (VMC-044e4) saves its `vehicle`'s uuid; the links
  live in its section's native mobs (`valimc_core::mobs::riding`).
  """
  alias Valimc.Data.EntityTypes
  alias Valimc.Living
  alias Valimc.Living.{Armor, Attributes, Health, OwnAttributes}
  alias Valimc.Protocol.ItemStack

  alias Valimc.Entity.MobMotion

  @player_memory 100

  defstruct living: %Living{},
            equipment: %{},
            attributes: %{},
            ai: nil,
            # `NoAI`: no goals run and it does not travel (`Mob.isNoAi`); it
            # still pushes and is pushed.
            no_ai: false,
            motion: %MobMotion{},
            hurt_by_player: nil,
            player_memory: 0,
            hurt_by: nil,
            # What a death the owner has not dropped yet leaves (`Entity.Combat`).
            death: nil,
            # `PersistenceRequired`: a named mob never despawns (VMC-042a).
            persistent: false,
            # `LeftHanded`, `CanPickUpLoot` and the equipment's drop chances
            # by slot where not the default (VMC-043b).
            left_handed: false,
            can_pick_up_loot: false,
            drop_chances: %{},
            # The spawn reason of a mob whose `finalizeSpawn` is still to run
            # (its first tick runs it, VMC-043b), else nil.
            finalize: nil,
            # What its item gives it once that spawn finished (VMC-043f,
            # `Valimc.Entity.EntityTag`'s patch), else nil.
            patch: nil,
            leash: nil,
            # The uuid of the mob it rides (VMC-044e4), else nil.
            vehicle: nil,
            home: nil,
            # The item it is using (`useItem`): `{hand, ticks used}`, else nil
            # (a skeleton drawing its bow, VMC-043b).
            using: nil

  # `EquipmentSlot` ids, as the equipment packet numbers them.
  @slots [mainhand: 0, offhand: 1, feet: 2, legs: 3, chest: 4, head: 5, body: 6, saddle: 7]
  def slots, do: @slots

  @doc "The record a store saves."
  def record(%__MODULE__{} = mob) do
    %{
      living: Map.delete(Living.saved(mob.living), :attributes),
      equipment: mob.equipment,
      attributes: mob.attributes,
      ai: mob.ai,
      no_ai: mob.no_ai,
      motion: %{mob.motion | jump: false, rise: false},
      hurt_by_player: mob.hurt_by_player,
      player_memory: mob.player_memory
    }
    |> then(&if(mob.persistent, do: Map.put(&1, :persistent, true), else: &1))
    |> put_set(:left_handed, mob.left_handed, false)
    |> put_set(:can_pick_up_loot, mob.can_pick_up_loot, false)
    |> put_set(:drop_chances, mob.drop_chances, %{})
    |> put_set(:finalize, mob.finalize, nil)
    |> put_set(:patch, mob.patch, nil)
    |> put_set(:leash, mob.leash && %{holder: mob.leash.holder}, nil)
    |> put_set(:vehicle, mob.vehicle, nil)
    |> put_set(:home, mob.home, nil)
    |> put_set(:using, mob.using, nil)
  end

  defp put_set(record, _key, default, default), do: record
  defp put_set(record, key, value, _default), do: Map.put(record, key, value)

  @doc "A mob of `type` from its record."
  def restore(
        type,
        %{living: %{} = living, equipment: equipment, attributes: attributes} = record
      ) do
    motion = Map.get(record, :motion, %MobMotion{})
    memory = Map.get(record, :player_memory, 0)
    by = Map.get(record, :hurt_by_player)
    persistent = Map.get(record, :persistent, false)
    left_handed = Map.get(record, :left_handed, false)
    loot = Map.get(record, :can_pick_up_loot, false)
    chances = Map.get(record, :drop_chances, %{})
    finalize = Map.get(record, :finalize)
    patch = Map.get(record, :patch)
    leash = Map.get(record, :leash)
    vehicle = Map.get(record, :vehicle)
    home = Map.get(record, :home)
    using = Map.get(record, :using)

    with true <- valid_equipment?(equipment) and valid_attributes?(attributes),
         true <- MobMotion.valid?(motion),
         ai = Map.get(record, :ai),
         true <- ai == nil or valid_ai?(ai),
         no_ai = Map.get(record, :no_ai, false),
         true <- is_boolean(no_ai),
         true <- is_integer(memory) and memory in 0..@player_memory,
         true <- by == nil or (is_binary(by) and byte_size(by) == 16),
         true <- is_boolean(persistent) and is_boolean(left_handed) and is_boolean(loot),
         true <- valid_chances?(chances) and (finalize == nil or is_atom(finalize)),
         true <- patch == nil or is_map(patch),
         true <- leash == nil or holder?(leash[:holder]),
         true <- vehicle == nil or (is_binary(vehicle) and byte_size(vehicle) == 16),
         true <- home == nil or home?(home),
         true <-
           using == nil or
             match?({hand, t} when hand in [:main_hand, :off_hand] and is_integer(t), using),
         {:ok, restored} <- Living.restore(living),
         {:ok, health} <- Health.restore(living.health, max_health(type, attributes)) do
      {:ok,
       %__MODULE__{
         living: %{restored | health: health},
         equipment: equipment,
         attributes: attributes,
         ai: ai,
         no_ai: no_ai,
         motion: motion,
         hurt_by_player: if(memory > 0, do: by),
         player_memory: memory,
         persistent: persistent,
         left_handed: left_handed,
         can_pick_up_loot: loot,
         drop_chances: chances,
         finalize: finalize,
         patch: patch,
         leash: leash && %{holder: leash.holder, id: nil, momentum: 0.0, restored: true},
         vehicle: vehicle,
         home: home,
         using: using
       }}
    else
      _ -> {:error, :invalid_mob}
    end
  end

  def restore(_type, _record), do: {:error, :invalid_mob}

  # A mind's record: its random, a legacy random's 48-bit state.
  defp valid_ai?(%{random: random}),
    do: is_integer(random) and random >= 0 and random < 0x1000000000000

  defp valid_ai?(_ai), do: false

  @doc "Whether the mob is alive (`LivingEntity.isAlive`)."
  def alive?(%__MODULE__{living: %{health: %{value: value}}}), do: value > 0

  @doc """
  The value of attribute `name` (`getAttributeValue`): the base, its
  overrides' modifiers and those of the equipment in its slots and its enchantments.
  """
  def value(type, %__MODULE__{} = mob, name) do
    modifiers =
      (get_in(mob.attributes, [name, :modifiers]) || []) ++
        for {slot, stack} <- mob.equipment,
            {^name, id, amount, operation} <- Armor.modifiers(stack, slot),
            do: {id, amount, operation}

    Attributes.value(name, base(type, mob.attributes, name), modifiers)
  end

  @doc "The value of attribute `name` without its modifiers (the base)."
  def base(type, attributes, name) do
    case attributes do
      %{^name => %{base: base}} when is_float(base) ->
        base

      _ ->
        (EntityTypes.fetch(type).attributes || %{})[name] ||
          Attributes.fetch(plain(name))["default"]
    end
  end

  @doc """
  `op` (`t:OwnAttributes.op/0`) on attribute `name` of the mob whose entity record is
  `record`: `{:changed, patch}` with the patch that makes the change, `{:ok, answer}`
  or `{:error, reason}`; `:no_attribute` for one its type does not have.
  """
  def attribute(%{type: type, mob: %{attributes: own} = mob}, name, op) do
    equipment =
      for {slot, stack} <- mob.equipment,
          {^name, id, amount, operation} <- Armor.modifiers(stack, slot),
          do: {id, amount, operation}

    with {:ok, base} <- Map.fetch(EntityTypes.fetch(type).attributes || %{}, name),
         {:changed, own} <- OwnAttributes.run(own, name, op, base, equipment) do
      entry = Map.get(own, name, %{base: nil, modifiers: []})
      {:changed, %{mob: %{own_attributes: %{name => entry}}}}
    else
      :error -> {:error, :no_attribute}
      answer -> answer
    end
  end

  @doc """
  The attributes vanilla sends a client (the syncable ones the type has), as
  `{id, base, modifiers}` in id order.
  """
  def synced(type, attributes) do
    for {name, _} <- EntityTypes.fetch(type).attributes,
        fact = Attributes.fetch(plain(name)),
        fact["syncable"] do
      modifiers =
        for {id, amount, operation} <- get_in(attributes, [name, :modifiers]) || [],
            do: {id, amount, operation}

      {fact["id"], base(type, attributes, name), modifiers}
    end
    |> Enum.sort()
  end

  @doc "Equipment changes from `previous` to `current`, as `{slot id, stack | nil}`."
  def equipment_changes(current, previous) when current == previous, do: []

  def equipment_changes(current, previous) do
    for {slot, id} <- @slots, not same?(current[slot], previous[slot]), do: {id, current[slot]}
  end

  @max_health "minecraft:max_health"
  defp max_health(type, attributes) do
    modifiers = get_in(attributes, [@max_health, :modifiers]) || []
    Attributes.value(@max_health, base(type, attributes, @max_health), modifiers)
  end

  defp same?(nil, nil), do: true

  defp same?(%ItemStack{count: count} = a, %ItemStack{count: count} = b),
    do: ItemStack.same_item?(a, b)

  defp same?(_, _), do: false

  defp plain("minecraft:" <> name), do: name

  defp holder?({kind, <<_::128>>}) when kind in [:player, :mob], do: true
  defp holder?({:knot, {x, y, z}}), do: is_integer(x) and is_integer(y) and is_integer(z)
  defp holder?(_), do: false

  defp home?({{x, y, z}, radius}),
    do: is_integer(x) and is_integer(y) and is_integer(z) and is_integer(radius)

  defp home?(_), do: false

  defp valid_equipment?(equipment) when is_map(equipment),
    do:
      Enum.all?(equipment, fn {slot, stack} ->
        Keyword.has_key?(@slots, slot) and is_struct(stack, ItemStack)
      end)

  defp valid_equipment?(_), do: false

  defp valid_chances?(chances) when is_map(chances),
    do:
      Enum.all?(chances, fn {slot, chance} ->
        Keyword.has_key?(@slots, slot) and is_float(chance) and chance >= 0.0
      end)

  defp valid_chances?(_), do: false

  @doc """
  The drop chance of the equipment in `slot` (`DropChances.byEquipment`): a
  chance above 1 drops it whatever killed the mob, unworn (`isPreserved`).
  """
  def drop_chance(%__MODULE__{drop_chances: chances}, slot),
    do: Map.get(chances, slot, Valimc.Data.HostileFacts.drop_chance())

  @doc """
  `addEffect` of effect `id` (`rung` = `{ticks, amplifier, ambient,
  particles, icon}`) on a mob: the effect and the attribute modifiers it
  gives (a hard spider's speed, VMC-043b4).
  """
  def add_effect(%__MODULE__{living: living} = mob, id, {_, amplifier, _, _, _} = rung) do
    name = Valimc.Data.EffectTypes.name(id)

    attributes =
      Enum.reduce(Valimc.Data.HostileFacts.effect_modifiers(name, amplifier), mob.attributes, fn
        {attribute, mid, amount, op}, acc ->
          entry = Map.get(acc, attribute, %{base: nil, modifiers: []})
          modifiers = Enum.reject(entry.modifiers, &(elem(&1, 0) == mid)) ++ [{mid, amount, op}]
          Map.put(acc, attribute, %{entry | modifiers: modifiers})
      end)

    %{
      mob
      | living: %{living | effects: Map.put(living.effects, id, [rung])},
        attributes: attributes
    }
  end

  defp valid_attributes?(attributes) when is_map(attributes),
    do:
      Enum.all?(attributes, fn
        {"minecraft:" <> _, %{base: base, modifiers: modifiers}} ->
          (base == nil or is_float(base)) and is_list(modifiers)

        _ ->
          false
      end)

  defp valid_attributes?(_), do: false
end
