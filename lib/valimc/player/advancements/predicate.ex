defmodule Valimc.Player.Advancements.Predicate do
  @moduledoc """
  The conditions of advancement criteria (VMC-052c): vanilla's item, entity,
  location, damage and distance predicates, as far as its advancements use
  them.

  `compile/2` turns a criterion's conditions, as the generated facts hold
  them, into tests over registry ids and sets; a condition it does not know
  raises, when the facts compile. `match?/3` answers one for an event.

  A subject is a plain value:

  - an item is an `ItemStack` or nil;
  - an entity is a map with `type`, `position`, `dimension`, and where they
    are known `baby`, `equipment` (`%{head: stack}`), `components`
    (`%{"minecraft:cat/variant" => name}`), `vehicle` (an entity), `passengers`,
    `on_ground` and `blocks_on_fire` (of a lightning bolt); what is missing
    does not match;
  - a block and what was used on it are `%{position, tool}`, with `state` when
    the event knows what is there;
  - a damage source is `%{type, direct}` (or `%{tags, direct}`), damage `%{source, dealt, taken,
    blocked}`, a distance `{x, y, z}`.

  What a test asks of the world it asks of `world`: `origin` (the player's
  position), `dimension`, and the functions `block`, `biome`, `structure` and
  `looking_at` (the entity the player looks at, or nil).
  """
  alias Valimc.Blocks.Beehive
  alias Valimc.Data.{Blocks, EntityTypes, Float32}
  alias Valimc.Living.DamageSource
  alias Valimc.Protocol.{Data, Enchantments, ItemData, ItemStack, ItemTypes, Registries}

  @type test :: tuple | {:all, [tuple]}

  ## Compiling

  # What each condition of a trigger tests; those left out of a criterion pass.
  @kinds %{
    "allay_drop_item_on_block" => %{"location" => :blocks},
    "avoid_vibration" => %{},
    "bee_nest_destroyed" => %{
      "blocks" => :state,
      "item" => :item,
      "num_bees_inside" => :number
    },
    "bred_animals" => %{"child" => :entity, "parent" => :entity, "partner" => :entity},
    "brewed_potion" => %{},
    "changed_dimension" => %{"from" => :dimension, "to" => :dimension},
    "channeled_lightning" => %{"victims" => :entities_each},
    "construct_beacon" => %{"level" => :number},
    "consume_item" => %{"item" => :item},
    "crafter_recipe_crafted" => %{"recipes" => :recipe},
    "cured_zombie_villager" => %{},
    "effects_changed" => %{"effects" => :effects, "source" => :entity},
    "enchanted_item" => %{},
    "enter_block" => %{"blocks" => :state},
    "entity_hurt_player" => %{"damage" => :damage},
    "entity_killed_player" => %{},
    "fall_after_explosion" => %{"cause" => :entity, "distance" => :distance},
    "fall_from_height" => %{"distance" => :distance, "start_position" => :location},
    "filled_bucket" => %{"item" => :item},
    "fishing_rod_hooked" => %{"entity" => :entity, "item" => :item_among, "rod" => :item},
    "hero_of_the_village" => %{},
    "impossible" => %{},
    "inventory_changed" => %{"items" => :held, "slots" => :slots},
    "item_durability_changed" => %{"item" => :item},
    "item_used_on_block" => %{"location" => :blocks},
    "kill_mob_near_sculk_catalyst" => %{},
    "killed_by_arrow" => %{
      "fired_from_weapon" => :item,
      "unique_entity_types" => :number,
      "victims" => :entities
    },
    "levitation" => %{"distance" => :distance},
    "lightning_strike" => %{"bystander" => :entity_among, "lightning" => :entity},
    "location" => %{},
    "nether_travel" => %{"distance" => :distance},
    "placed_block" => %{"location" => :blocks},
    "player_generates_container_loot" => %{"loot_tables" => :name},
    "player_hurt_entity" => %{"damage" => :damage},
    "player_interacted_with_entity" => %{"entity" => :entity, "item" => :item},
    "player_killed_entity" => %{"entity" => :entity, "killing_blow" => :source},
    "player_sheared_equipment" => %{"entity" => :entity, "item" => :item},
    "recipe_crafted" => %{"ingredients" => :items, "recipes" => :recipe},
    "recipe_unlocked" => %{"recipes" => :recipe},
    "ride_entity_in_lava" => %{"distance" => :distance},
    "shot_crossbow" => %{"item" => :item},
    "slept_in_bed" => %{},
    "slide_down_block" => %{"blocks" => :state},
    "spear_mobs" => %{"count" => :at_least},
    "started_riding" => %{},
    "summoned_entity" => %{"entity" => :entity},
    "tame_animal" => %{"entity" => :entity},
    "target_hit" => %{"projectile" => :entity, "signal_strength" => :number},
    "thrown_item_picked_up_by_entity" => %{"entity" => :entity, "item" => :item},
    "thrown_item_picked_up_by_player" => %{"entity" => :entity, "item" => :item},
    "tick" => %{},
    "used_totem" => %{"item" => :item},
    "using_item" => %{"item" => :item},
    "villager_trade" => %{"item" => :item, "villager" => :entity}
  }
  @triggers Map.new(@kinds, fn {name, _} -> {name, String.to_atom(name)} end)

  @doc "The triggers there are, by name."
  def triggers, do: @triggers

  @doc """
  The tests of a criterion of `trigger` (without its namespace) with
  `conditions`: `[{key, test}]`, `key` naming the event's subject.
  """
  def compile(trigger, conditions) do
    kinds = Map.fetch!(@kinds, trigger) |> Map.put("player", :entity)

    for {key, value} <- Enum.sort(conditions),
        do: {String.to_atom(key), test(Map.fetch!(kinds, key), value)}
  end

  defp test(:item, value), do: item(value)
  defp test(:items, values), do: {:distinct, Enum.map(values, &item/1)}
  defp test(:held, values), do: {:each, Enum.map(values, &item/1)}
  defp test(:item_among, value), do: {:each, [item(value)]}
  defp test(:entity, value), do: condition(value)
  defp test(:entity_among, value), do: {:each, [condition(value)]}
  defp test(:entities, values), do: {:distinct, Enum.map(values, &condition/1)}
  defp test(:entities_each, values), do: {:each, Enum.map(values, &condition/1)}
  defp test(:blocks, value), do: condition(value)
  defp test(:location, value), do: location(value)
  defp test(:distance, value), do: distance(value)
  defp test(:damage, value), do: damage(value)
  defp test(:source, value), do: source(value)
  defp test(:number, value), do: {:number, bounds(value)}
  defp test(:at_least, value) when is_integer(value), do: {:number, {value, nil}}
  defp test(:state, value), do: {:state, blocks(value), []}
  defp test(:dimension, value), do: {:dimension, dimension(value)}
  defp test(:recipe, value), do: {:in, names(value)}
  defp test(:name, value), do: {:in, names(value)}

  defp test(:effects, value) do
    {:effects,
     for {effect, conditions} <- value do
       true = conditions == %{}
       Valimc.Data.EffectTypes.id(plain(effect))
     end}
  end

  defp test(:slots, %{"occupied" => value} = slots) when map_size(slots) == 1,
    do: {:number, bounds(value)}

  # Loot conditions: over an entity, or over a block and the tool used on it.
  defp condition(%{"type" => type} = value) do
    case {plain(type), Map.delete(value, "type")} do
      {"entity_properties", %{"entity" => "this", "predicate" => predicate} = c}
      when map_size(c) == 2 ->
        entity(predicate)

      {"all_of", %{"terms" => terms} = c} when map_size(c) == 1 ->
        {:all, Enum.map(terms, &condition/1)}

      {"any_of", %{"terms" => terms} = c} when map_size(c) == 1 ->
        {:any, Enum.map(terms, &condition/1)}

      {"inverted", %{"term" => term} = c} when map_size(c) == 1 ->
        {:not, condition(term)}

      {"match_tool", %{"predicate" => predicate} = c} when map_size(c) == 1 ->
        {:tool, item(predicate)}

      {"match_block", %{"blocks" => blocks} = c} ->
        [] = Map.keys(c) -- ["blocks", "state"]
        {:block, {0, 0, 0}, {:state, blocks(blocks), properties(c["state"])}}

      {"location_check", c} ->
        [] = Map.keys(c) -- ~w(offsetX offsetY offsetZ predicate)
        offset = {c["offsetX"] || 0, c["offsetY"] || 0, c["offsetZ"] || 0}
        {:at, offset, location(c["predicate"])}
    end
  end

  @doc "An item's predicate, as a test of a stack."
  def item(value) do
    tests =
      for {key, value} <- value do
        case key do
          "items" -> {:item_in, ids("minecraft:item", value)}
          "components" -> {:all, Enum.map(value, &exact/1)}
          "predicates" -> {:all, Enum.map(value, &component/1)}
        end
      end

    {:item, Enum.sort(tests)}
  end

  # `DataComponentExactPredicate`: by the identity a stack's own value has.
  defp exact({name, value}) do
    value = ItemData.component_value(name, tag(value))
    {:component, name, ItemStack.component_identity(name, value)}
  end

  defp component({"minecraft:jukebox_playable", empty}) when empty == %{},
    do: {:has, "minecraft:jukebox_playable"}

  defp component({"minecraft:enchantments", [%{"enchantments" => name} = value]}) do
    [] = Map.keys(value) -- ["enchantments", "levels"]
    true = Enchantments.id(name) != nil
    {:enchanted, name, bounds(value["levels"] || %{})}
  end

  @doc "An entity's predicate, as a test of its facts."
  def entity(value) do
    tests =
      for {key, value} <- value do
        case plain(key) do
          "entity_type" ->
            {:type, ids("minecraft:entity_type", value)}

          "distance" ->
            distance(value)

          "location" ->
            {:where, location(value)}

          "stepping_on" ->
            {:stepping_on, location(value)}

          "equipment" ->
            {:equipment, for({slot, item} <- value, do: {String.to_atom(slot), item(item)})}

          "components" ->
            {:holds, value}

          "vehicle" ->
            {:vehicle, entity(value)}

          "passenger" ->
            {:passenger, entity(value)}

          "flags" ->
            %{"is_baby" => baby} = value
            1 = map_size(value)
            {:baby, baby}

          "type_specific/lightning" ->
            %{"blocks_set_on_fire" => count} = value
            1 = map_size(value)
            {:blocks_on_fire, bounds(count)}

          "type_specific/player" ->
            %{"looking_at" => target} = value
            1 = map_size(value)
            {:looking_at, entity(target)}
        end
      end

    {:entity, Enum.sort(tests)}
  end

  @doc "A place's predicate, as a test of a position."
  def location(value) do
    tests =
      for {key, value} <- value do
        case key do
          "position" ->
            {:position, for({axis, range} <- value, do: {axis_index(axis), bounds(range)})}

          "dimension" ->
            {:dimension, dimension(value)}

          "biomes" ->
            {:biome, ids("minecraft:worldgen/biome", value)}

          "structures" ->
            {:structure, names(value)}

          "smokey" ->
            {:smokey, value}

          "block" ->
            [] = Map.keys(value) -- ["blocks", "state"]
            {:state, blocks(value["blocks"]), properties(value["state"])}
        end
      end

    {:location, Enum.sort(tests)}
  end

  defp axis_index(axis), do: Map.fetch!(%{"x" => 0, "y" => 1, "z" => 2}, axis)

  defp damage(value) do
    tests =
      for {key, value} <- value do
        case key do
          "type" -> {:source, source(value)}
          "blocked" when is_boolean(value) -> {:blocked, value}
          "dealt" -> {:dealt, bounds(value)}
          "taken" -> {:taken, bounds(value)}
        end
      end

    {:damage, Enum.sort(tests)}
  end

  defp source(value) do
    tests =
      Enum.flat_map(value, fn
        {"tags", tags} ->
          for %{"id" => tag, "expected" => expected} <- tags,
              do: {:tagged, String.to_atom(plain(String.trim_leading(tag, "#"))), expected}

        {"direct_entity", entity} ->
          [{:direct, entity(entity)}]
      end)

    {:source, Enum.sort(tests)}
  end

  defp distance(value) do
    {:distance,
     for {axis, range} <- Enum.sort(value) do
       {Map.fetch!(
          %{
            "x" => :x,
            "y" => :y,
            "z" => :z,
            "horizontal" => :horizontal,
            "absolute" => :absolute
          },
          axis
        ), bounds(range)}
     end}
  end

  defp bounds(value) when is_number(value), do: {value, value}

  defp bounds(value) do
    [] = Map.keys(value) -- ["min", "max"]
    {value["min"], value["max"]}
  end

  defp blocks(value) do
    case value do
      "#" <> tag -> tagged("minecraft:block", tag)
      value -> value |> List.wrap() |> MapSet.new(&(Blocks.id(plain(&1)) || raise(&1)))
    end
  end

  defp properties(nil), do: []
  defp properties(%{} = state), do: Enum.sort(state)

  defp ids(registry, "#" <> tag), do: tagged(registry, tag)
  defp ids(registry, names), do: names |> List.wrap() |> MapSet.new(&id(registry, &1))

  # Asked when it counts: a pack may change the tag (VMC-008b1).
  defp tagged(registry, tag) do
    tag = named(tag)
    if Registries.tag(registry, tag) == nil, do: raise(tag)
    {:tag, registry, tag}
  end

  @doc "The ids a test of items or biomes takes, with `tags`."
  def members({:tag, registry, tag}, tags), do: get_in(tags, [registry, tag]) || []
  def members(ids, _tags), do: ids

  defp among?({:tag, registry, tag}, id), do: id in Registries.members(registry, tag)
  defp among?(ids, id), do: MapSet.member?(ids, id)

  defp id("minecraft:item", name), do: ItemTypes.id(name)
  defp id("minecraft:entity_type", name), do: EntityTypes.id(name)
  defp id(registry, name), do: Data.registry_id(registry, named(name))

  defp names("#" <> tag), do: raise("a tag of names: #{tag}")
  defp names(names), do: names |> List.wrap() |> MapSet.new(&named/1)

  defp dimension(name), do: String.to_atom(plain(name))
  # A pack may leave the namespace out.
  defp plain("minecraft:" <> name), do: name
  defp plain(name) when is_binary(name), do: name

  defp named(name), do: if(String.contains?(name, ":"), do: name, else: "minecraft:" <> name)

  defp tag(value) when is_integer(value), do: {:int, value}
  defp tag(value) when is_binary(value), do: {:string, value}

  defp tag(value) when is_map(value),
    do: {:compound, Map.new(value, fn {key, value} -> {key, tag(value)} end)}

  defp tag([first | _] = values),
    do: {:list, {elem(tag(first), 0), Enum.map(values, &elem(tag(&1), 1))}}

  ## Matching

  @doc "Whether `subject` passes `test` in `world`."
  def match?(test, subject, world)

  def match?({:all, tests}, subject, world),
    do: Enum.all?(tests, &match?(&1, subject, world))

  def match?({:any, tests}, subject, world),
    do: Enum.any?(tests, &match?(&1, subject, world))

  def match?({:not, test}, subject, world), do: not match?(test, subject, world)
  def match?(_test, nil, _world), do: false

  def match?({:in, names}, name, _world), do: MapSet.member?(names, name)
  def match?({:number, bounds}, number, _world), do: within?(bounds, number)
  def match?({:dimension, dimension}, value, _world), do: value == dimension

  def match?({:effects, effects}, active, _world),
    do: Enum.all?(effects, &Map.has_key?(active, &1))

  def match?({:state, blocks, properties}, state, _world), do: state?(blocks, properties, state)

  # Each test passes for one of the subjects, or for one of its own.
  def match?({:each, tests}, subjects, world),
    do: Enum.all?(tests, fn test -> Enum.any?(subjects, &match?(test, &1, world)) end)

  def match?({:distinct, tests}, subjects, world) do
    Enum.reduce_while(tests, subjects, fn test, left ->
      case Enum.find_index(left, &match?(test, &1, world)) do
        nil -> {:halt, nil}
        index -> {:cont, List.delete_at(left, index)}
      end
    end) != nil
  end

  def match?({:item, tests}, %ItemStack{} = stack, _world),
    do: Enum.all?(tests, &item?(&1, stack))

  def match?({:entity, tests}, entity, world), do: Enum.all?(tests, &entity?(&1, entity, world))

  def match?({:tool, test}, %{tool: tool}, world), do: match?(test, tool, world)

  def match?({:block, offset, test}, subject, world),
    do: match?(test, block(subject, offset, world), world)

  def match?({:at, offset, {:location, tests}}, subject, world) do
    {x, y, z} = shifted(subject.position, offset)
    at = {x + 0.5, y + 0.5, z + 0.5}

    Enum.all?(tests, fn
      {:state, blocks, properties} -> state?(blocks, properties, block(subject, offset, world))
      # Whether a campfire's smoke reaches the block.
      {:smokey, smokey} -> Beehive.smokey?(subject.position, world.block) == smokey
      test -> location?(test, at, world.dimension, world)
    end)
  end

  def match?({:location, tests}, position, world),
    do: Enum.all?(tests, &location?(&1, position, world.dimension, world))

  def match?({:distance, axes}, {x, y, z}, _world) do
    {x, y, z} = {Float32.round(x), Float32.round(y), Float32.round(z)}

    Enum.all?(axes, fn
      {:x, bounds} -> within?(bounds, abs(x))
      {:y, bounds} -> within?(bounds, abs(y))
      {:z, bounds} -> within?(bounds, abs(z))
      {:horizontal, bounds} -> squared?(bounds, sum(square(x), square(z)))
      {:absolute, bounds} -> squared?(bounds, sum(sum(square(x), square(y)), square(z)))
    end)
  end

  def match?({:source, tests}, source, world) do
    Enum.all?(tests, fn
      {:tagged, tag, expected} -> tagged?(source, tag) == expected
      {:direct, test} -> match?(test, Map.get(source, :direct), world)
    end)
  end

  def match?({:damage, tests}, damage, world) do
    Enum.all?(tests, fn
      {:source, test} -> match?(test, damage.source, world)
      {:blocked, blocked} -> damage.blocked == blocked
      {:dealt, bounds} -> within?(bounds, damage.dealt)
      {:taken, bounds} -> within?(bounds, damage.taken)
    end)
  end

  # A death knows the tags of what dealt it, not its type.
  defp tagged?(%{tags: tags}, tag), do: "minecraft:#{tag}" in tags
  defp tagged?(%{type: type}, tag), do: DamageSource.is?(type, tag)

  defp square(value), do: Float32.round(value * value)
  defp sum(a, b), do: Float32.round(a + b)

  defp shifted({x, y, z}, {dx, dy, dz}), do: {x + dx, y + dy, z + dz}

  # The event's own block as it was then, its neighbours as they are.
  defp block(%{state: state}, {0, 0, 0}, _world) when state != nil, do: state
  defp block(subject, offset, world), do: world.block.(shifted(subject.position, offset))

  defp state?(_blocks, _properties, nil), do: false

  defp state?(blocks, properties, state) do
    among?(blocks, Blocks.block_id(state)) and
      (properties == [] or properties -- Blocks.properties(state) == [])
  end

  defp item?({:item_in, ids}, stack), do: among?(ids, stack.item_id)
  defp item?({:all, tests}, stack), do: Enum.all?(tests, &item?(&1, stack))
  defp item?({:has, name}, stack), do: ItemStack.has_component?(stack, name)

  defp item?({:component, name, identity}, stack) do
    case ItemStack.component(stack, name) do
      value when value in [nil, :unknown] -> false
      value -> ItemStack.component_identity(name, value) == identity
    end
  end

  defp item?({:enchanted, name, bounds}, stack) do
    enchantments = ItemStack.component(stack, "minecraft:enchantments") || %{}
    level = Map.get(enchantments, name, 0)
    level > 0 and within?(bounds, level)
  end

  defp entity?({:type, ids}, entity, _world),
    do: among?(ids, EntityTypes.id(entity.type))

  defp entity?({:distance, _} = test, entity, world) do
    {x0, y0, z0} = world.origin
    {x, y, z} = entity.position
    match?(test, {x0 - x, y0 - y, z0 - z}, world)
  end

  defp entity?({:where, {:location, tests}}, entity, world) do
    dimension = Map.get(entity, :dimension, world.dimension)
    Enum.all?(tests, &location?(&1, entity.position, dimension, world))
  end

  defp entity?({:stepping_on, test}, entity, world) do
    case entity do
      %{on_ground: true, stepping_on: {x, y, z}} ->
        match?({:at, {0, 0, 0}, test}, %{position: {x, y, z}}, world)

      _ ->
        false
    end
  end

  defp entity?({:equipment, slots}, entity, world) do
    equipment = Map.get(entity, :equipment, %{})
    Enum.all?(slots, fn {slot, test} -> match?(test, Map.get(equipment, slot), world) end)
  end

  defp entity?({:holds, components}, entity, _world) do
    held = Map.get(entity, :components, %{})
    Enum.all?(components, fn {name, value} -> Map.get(held, name) == value end)
  end

  defp entity?({:vehicle, test}, entity, world),
    do: match?(test, Map.get(entity, :vehicle), world)

  defp entity?({:passenger, test}, entity, world),
    do: Enum.any?(Map.get(entity, :passengers, []), &match?(test, &1, world))

  defp entity?({:baby, baby}, entity, _world), do: Map.get(entity, :baby, false) == baby

  defp entity?({:blocks_on_fire, bounds}, entity, _world),
    do: Map.has_key?(entity, :blocks_on_fire) and within?(bounds, entity.blocks_on_fire)

  defp entity?({:looking_at, test}, _entity, world), do: match?(test, world.looking_at.(), world)

  defp location?({:position, axes}, position, _dimension, _world),
    do: Enum.all?(axes, fn {axis, bounds} -> within?(bounds, elem(position, axis)) end)

  defp location?({:dimension, dimension}, _position, current, _world), do: dimension == current

  defp location?({:biome, ids}, position, _dimension, world) do
    case world.biome.(cell(position)) do
      nil -> false
      id -> among?(ids, id)
    end
  end

  defp location?({:structure, names}, position, _dimension, world),
    do: world.structure.(cell(position), names)

  defp location?({:state, blocks, properties}, position, _dimension, world),
    do: state?(blocks, properties, world.block.(cell(position)))

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  defp within?({min, max}, value),
    do: (min == nil or value >= min) and (max == nil or value <= max)

  defp squared?({min, max}, value),
    do: (min == nil or value >= min * min) and (max == nil or value <= max * max)
end
