defmodule Valimc.Living.Enchant do
  @moduledoc """
  The enchantment engine (VMC-037q, `valimc_core::mobs::living::enchant`)
  for players: vanilla's `EnchantmentHelper` hooks over the effect
  components of the pinned data pack, through `Valimc.Native.enchant_*`.
  Mobs call the same engine in Rust. The living facts must be installed
  (`Entity.MobFacts.install!/0`, at application start).

  Enchantments are `[{name, level}]` (`levels/1` of a stack). A context holds
  the loot context's entities (`entity/1`), the damage (`{type id,
  direct?}`), the tool's item id, the weather and the block at the origin
  (`{block id, can see sky}`). Entity hooks answer actions for the caller to
  apply, in order:

  - `{:mob_effect, name, ticks, amplifier}`, `{:ignite, seconds}`,
    `{:damage, amount, damage type}` (caused by the item's owner),
    `{:item_damage, points}` (the enchanted item), `{:exhaustion, amount}`,
    `{:impulse, direction, scale, magnitude}` (along the look);
  - `{:sound, name, volume, pitch}`, `{:particles, spec}` (`particles/3`),
    `{:summon, types, join_team}`,
    `{:explode, number, radius, knockback multiplier or nil}` (`explosion/1`),
    `{:place, %{placer, offset, disk: nil | {radius, height}, event}}` (what the block
    rules do at `cells/2`) and `{:function, name}`;
  - `{:add_modifier, attribute, id, amount, operation}`,
    `{:remove_modifier, attribute, id}` (location effects).

  Random draws come from a legacy random seeded from `:rand`.

  A requirement of a pack that the engine does not read (time, weather, a place, scores,
  numbers) is a question, which the evaluator of loot data (`put_answers/1`) answers before
  the hook runs (VMC-008c7). For it a context may have `origin`, `dimension`, `stack` (the tool
  itself), `block_state` and `active`, and an entity its `who` (`known/3`). Rust asks a mob's own
  through its section (`Valimc.World.Section.Enchanted`).
  """
  use Valimc.Data.Tags
  import Bitwise, only: [<<<: 2]
  alias Valimc.Data.{Blocks, EnchantmentParts}
  alias Valimc.Native
  alias Valimc.Protocol.{ExplodePacket, ItemStack, Particles}

  @entity %{
    type_id: 0,
    on_ground: false,
    in_water: false,
    fall_flying: false,
    flying: false,
    vehicle: false,
    can_see_sky: false,
    affected_by: nil,
    horizontal_speed: 0.0,
    fall_distance: 0.0,
    tick_count: 0,
    # `states/0`'s bits, `[{effect id, amplifier}]` and `[{slot index, item id}]`.
    state: 0,
    effects: [],
    equipment: [],
    player: nil,
    answers: []
  }
  # `Slot` of the native engine.
  @slots %{mainhand: 0, offhand: 1, feet: 2, legs: 3, chest: 4, head: 5}
  @context %{
    this: nil,
    attacker: nil,
    direct: nil,
    damage: nil,
    tool: nil,
    thundering: false,
    block: nil,
    answers: []
  }
  @answer {__MODULE__, :answer}

  @doc "A stack's applied enchantments as `[{name, level}]` (none for nil)."
  def levels(nil), do: []

  def levels(%ItemStack{components: components}),
    do: components |> Map.get("minecraft:enchantments", %{}) |> Enum.sort()

  @doc "An entity view for requirements: `fields` over the defaults."
  def entity(fields), do: Map.merge(@entity, Map.new(fields))

  @doc """
  What requirements ask of the `equipment` of an entity (`Living.Armor.equipment/1`), its
  `effects` and what it does: some of `:on_fire`, `:sneaking`, `:sprinting` and `:swimming`.
  """
  def condition(equipment, effects, states) do
    bits = %{on_fire: 1, sneaking: 2, sprinting: 4, swimming: 8}

    %{
      state: states |> Enum.map(&bits[&1]) |> Enum.sum(),
      effects: for({id, [rung | _]} <- effects, do: {id, elem(rung, 1)}),
      equipment:
        for({slot, %ItemStack{item_id: id}} <- equipment, at = @slots[slot], do: {at, id})
    }
  end

  @doc "A context: `fields` over the defaults."
  def context(fields \\ %{}), do: Map.merge(@context, Map.new(fields))

  @doc """
  Whom loot data takes an entity for (`Valimc.Commands.LootData.Context`): one of `type` at
  `position` with what else is known of it, its `uuid`, `name`, `slots` and `data`, a function.
  """
  def known(type, {x, y, z}, fields \\ []) do
    Map.merge(
      %{
        kind: :known,
        type: type,
        x: x * 1.0,
        y: y * 1.0,
        z: z * 1.0,
        uuid: nil,
        name: nil,
        data: %{},
        slots: %{},
        properties: %{},
        vehicle: nil
      },
      Map.new(fields)
    )
  end

  @doc """
  Puts who answers questions, `fun.(number, level, context)`, in force, or nobody (nil).
  """
  def put_answers(nil), do: :persistent_term.erase(@answer)
  def put_answers(fun), do: :persistent_term.put(@answer, fun)

  @doc "What of `questions`, `[{number, level}]`, holds in `ctx`: `[{number, level, holds}]`."
  def answers(questions, ctx) do
    case questions != [] and :persistent_term.get(@answer, nil) do
      none when none in [false, nil] -> []
      answer -> for {number, level} <- questions, do: {number, level, answer.(number, level, ctx)}
    end
  end

  # The context of a hook over `enchantments` in effect `component`.
  defp asked(ctx, component, enchantments) do
    ctx = context(ctx)

    if enchantments == [] or :persistent_term.get(@answer, nil) == nil do
      ctx
    else
      {:ok, questions} = Native.enchant_questions("minecraft:" <> component, enchantments)
      %{ctx | answers: answers(questions, ctx)}
    end
  end

  @doc """
  The attacker of `ctx`, as the one it strikes with a weapon of `enchantments` is told of it:
  with the answers to the weapon's questions, and without what only this process has.
  """
  def seen(%{attacker: attacker} = ctx, enchantments) do
    answers =
      if enchantments == [] or :persistent_term.get(@answer, nil) == nil do
        []
      else
        {:ok, questions} = Native.enchant_questions(nil, enchantments)
        answers(questions, context(ctx))
      end

    attacker |> Map.delete(:who) |> Map.put(:answers, answers)
  end

  @doc "The slots enchantment `name` works in (`Enchantment.getSlotItems`)."
  def slots(name) do
    {:ok, slots} = Native.enchant_slots(name)
    Enum.map(slots, &String.to_existing_atom/1)
  end

  @doc """
  `getDamageProtection`: the protection points of `equipment`, `[{slot,
  enchantments}]` (`Living.Armor.enchantments/1`), in the hit of `ctx`.
  """
  def protection([], _ctx), do: 0.0

  def protection(equipment, ctx) do
    ctx = asked(ctx, "damage_protection", Enum.flat_map(equipment, &elem(&1, 1)))
    {:ok, points} = Native.enchant_protection(named(equipment), ctx, seed())
    points
  end

  @doc "`isImmuneToDamage`: whether `equipment` spares its wearer the hit of `ctx`."
  def immune?([], _ctx), do: false

  def immune?(equipment, ctx) do
    ctx = asked(ctx, "damage_immunity", Enum.flat_map(equipment, &elem(&1, 1)))
    {:ok, immune} = Native.enchant_immune(named(equipment), ctx, seed())
    immune
  end

  defp named(equipment),
    do: for({slot, enchantments} <- equipment, do: {Atom.to_string(slot), enchantments})

  @doc "`processDurabilityChange`: what is left of `cost` points of wear on `item`, a stack."
  def wear([], _item, cost), do: cost

  def wear(enchantments, %ItemStack{item_id: id} = stack, cost) do
    ctx = asked(%{tool: id, stack: stack}, "item_damage", enchantments)
    {:ok, left} = Native.enchant_wear(enchantments, id, cost, ctx.answers, seed())
    left
  end

  @doc "A value hook (`:item_damage`, `:ammo_use`, `:block_experience`...) on `value`."
  def value(hook, enchantments, ctx, value) do
    {:ok, {out, _}} =
      Native.enchant_value(
        Atom.to_string(hook),
        enchantments,
        asked(ctx, Atom.to_string(hook), enchantments),
        seed(),
        value * 1.0
      )

    out
  end

  @doc "An unconditioned value hook (`:crossbow_charge_time`, `:trident_spin_attack_strength`)."
  def unconditioned(hook, enchantments, value) do
    {:ok, out} = Native.enchant_unconditioned(Atom.to_string(hook), enchantments, value * 1.0)
    out
  end

  @doc "`forEachModifier(stack, slot)`: `[{attribute, id, amount, operation}]`."
  def modifiers(enchantments, slot) do
    {:ok, out} = Native.enchant_modifiers(enchantments, Atom.to_string(slot))
    out
  end

  @doc """
  `doPostAttack` of one item held by `enchanted` (`:attacker` or `:victim`)
  in `slot` (nil: all its enchantments): `[{affected, action}]`.
  """
  def post_attack(enchanted, enchantments, slot, ctx) do
    {:ok, {out, _}} =
      Native.enchant_post_attack(
        Atom.to_string(enchanted),
        enchantments,
        slot && Atom.to_string(slot),
        asked(ctx, "post_attack", enchantments),
        seed()
      )

    out
  end

  @doc """
  An entity hook (`:tick`, `:projectile_spawned`, `:hit_block`,
  `:post_piercing_attack`) of one item in `slot` (nil: all its
  enchantments).
  """
  def entity_hook(hook, enchantments, ctx, slot \\ nil) do
    {:ok, {out, _}} =
      Native.enchant_entity(
        Atom.to_string(hook),
        enchantments,
        slot && Atom.to_string(slot),
        asked(ctx, Atom.to_string(hook), enchantments),
        seed()
      )

    out
  end

  @doc """
  `runLocationChangedEffects` for the item in `slot`: `{actions, active}`,
  where `active` is the entity's list of active location effects.
  """
  def location_changed(slot, enchantments, active, ctx) do
    slot = Atom.to_string(slot)
    ctx = Map.put(ctx, :active, Enum.any?(active, &(elem(&1, 0) == slot)))
    ctx = asked(ctx, "location_changed", enchantments)

    {:ok, {actions, active, _}} =
      Native.enchant_location(slot, enchantments, active, ctx, seed())

    {actions, active}
  end

  @doc "`stopLocationBasedEffects` for the item leaving `slot`: `{actions, active}`."
  def stop_location(slot, enchantments, active) do
    {:ok, out} = Native.enchant_stop_location(Atom.to_string(slot), enchantments, active)
    out
  end

  @doc "How many of `enchantments` acting in `slot` have value component `hook`."
  def count_with(hook, enchantments, slot) do
    {:ok, count} =
      Native.enchant_count_with(Atom.to_string(hook), enchantments, Atom.to_string(slot))

    count
  end

  @doc "A crossbow's charging sounds (`{start, mid, end}`, each nil or a name), nil for the defaults."
  def charging_sounds(enchantments) do
    {:ok, sounds} = Native.enchant_charging_sounds(enchantments)
    sounds
  end

  @doc "The trident sound of the highest-levelled enchantment with one (`trident_sound`), or nil."
  def trident_sound(enchantments) do
    {:ok, sound} = Native.enchant_trident_sound(enchantments)
    sound
  end

  @doc "Curse of Binding's `prevent_armor_change`."
  def prevents_armor_change?(enchantments) do
    {:ok, {armor, _drop}} = Native.enchant_flags(enchantments)
    armor
  end

  tagged particle_options(tags) do
    EnchantmentParts.read!(tags).particles |> Enum.map(&Particles.encoded/1) |> List.to_tuple()
  end

  tagged explosions(tags) do
    for form <- EnchantmentParts.read!(tags).explosions do
      immune =
        case form["immune_blocks"] do
          nil -> nil
          "#minecraft:" <> tag -> block_states(tags, tag)
          "#" <> tag -> block_states(tags, tag)
          names -> for "minecraft:" <> name <- List.wrap(names), s <- Blocks.states(name), do: s
        end

      %{
        blames: form["attribute_to_user"] == true,
        damage_type: form["damage_type"],
        immune: immune && Enum.sort(immune),
        offset: List.to_tuple(for axis <- form["offset"] || [0, 0, 0], do: axis * 1.0),
        fire: form["create_fire"] == true,
        interaction: form["block_interaction"],
        shown: ExplodePacket.shown(form)
      }
    end
    |> List.to_tuple()
  end

  @doc "What explosion `number` of an enchantment is, for `Valimc.World.Explosion.enchantment/5`."
  def explosion(number), do: elem(explosions(), number)

  @doc """
  The packet of `spec`'s particle (`SpawnParticlesEffect`) from an entity of `size` (`{width,
  height}`) at `{x, y, z}` that moves by `{dx, dy, dz}`.
  """
  def particles(spec, {x, y, z}, {width, height}, {dx, dy, dz}) do
    place = fn {in_box, offset, scale}, position, middle, span ->
      start = if in_box, do: middle + (:rand.uniform() - 0.5) * span * scale, else: position
      start + offset
    end

    velocity = fn {scale, base}, movement -> movement * scale + sample(base) end
    {across, up} = {spec.horizontal, spec.vertical}
    {drift, rise} = {spec.horizontal_velocity, spec.vertical_velocity}
    speed = sample(spec.speed)

    Particles.packet(
      elem(particle_options(), spec.particle),
      {place.(across, x, x, width), place.(up, y, y + height / 2.0, height),
       place.(across, z, z, width)},
      {velocity.(drift, dx), velocity.(rise, dy), velocity.(drift, dz)},
      {speed, speed, speed},
      0,
      0
    )
  end

  # `FloatProvider.sample`
  defp sample({:clamped_normal, [mean, deviation, min, max]}),
    do: (mean + :rand.normal() * deviation) |> max(min) |> min(max)

  defp sample({:trapezoid, [min, max, plateau]}) do
    side = (max - min - plateau) / 2.0
    min + :rand.uniform() * (max - min - side) + :rand.uniform() * side
  end

  defp sample({min, max}), do: min + :rand.uniform() * (max - min)
  defp sample(value), do: value

  @doc "The blocks that a `:place` of `spec` does something with, from an entity at `position`."
  def cells(%{disk: {radius, height}, offset: offset}, position) do
    {:ok, out} = Native.enchant_disk_positions(position, offset, radius, height)
    out
  end

  def cells(%{disk: nil, offset: {dx, dy, dz}}, {x, y, z}),
    do: [{floor(x) + dx, floor(y) + dy, floor(z) + dz}]

  defp seed, do: :rand.uniform(1 <<< 48) - 1
end
