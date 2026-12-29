defmodule Valimc.Commands.LootData.Modifiers do
  @moduledoc """
  Item modifiers (`LootItemFunctions`), all of vanilla's: `read/1` turns one into
  `{kind, condition, arguments}`, `run/3` gives the stack it makes of another.

  A stack goes through empty or not (`Valimc.Commands.LootData.Stacks`), as
  what is asked of the random does not depend on it.
  """
  import Valimc.Protocol.DataFields
  alias Valimc.Commands.{ComponentResolver, LootData, Source}

  alias Valimc.Commands.LootData.{Conditions, Context, Draws, Numbers, Stacks, Tables}
  alias Valimc.Protocol.ItemPredicate, as: Items
  alias Valimc.Protocol.DataRegistries, as: Registries

  alias Valimc.Data.{Blocks, ComponentTypes, Float32, NBT}
  alias Valimc.Living.Durability
  alias Valimc.Menus.Recipes
  alias Valimc.Menus.Recipes.Assembly
  alias Valimc.Protocol.ItemStack
  alias Valimc.Text.{Codec, NbtPath, Reader, Snbt}

  @int_max 2_147_483_647
  @dyes ComponentTypes.enum("dye_color") |> Enum.sort() |> Enum.map(&elem(&1, 1))
  @slot_groups ~w(any mainhand offhand hand feet legs chest head armor body saddle)
  @operations ~w(add_value add_multiplied_base add_multiplied_total)
  @shapes ~w(small_ball large_ball star creeper burst)
  # A map a table made, until the command or the job that asked for it charts it.
  @uncharted 2_147_483_647

  # ## Reading

  @doc "A modifier or the name of one (`LootItemFunctions.CODEC`)."
  def read(tag), do: holder!(tag, :modifier, &direct/1)

  @doc "A modifier written out: one function, or a list that runs in order."
  def direct({:list, _} = tag), do: {:sequence, nil, holders!(tag, :modifier, &typed/1)}
  def direct(tag), do: typed(tag)

  defp typed(tag) do
    {kind, fields} = typed!(tag)

    arguments = arguments(kind, fields)
    condition = optional!(fields, "condition", nil, &Conditions.read/1)
    {String.to_existing_atom(kind), condition, arguments}
  end

  defp arguments(kind, _fields) when kind in ~w(explosion_decay discard), do: nil

  defp arguments("sequence", fields),
    do: required!(fields, "functions", &holders!(&1, :modifier, fn tag -> typed(tag) end))

  defp arguments("filtered", fields) do
    {required!(fields, "item_filter", &Items.read/1), optional!(fields, "on_pass", nil, &read/1),
     optional!(fields, "on_fail", nil, &read/1)}
  end

  defp arguments("set_count", fields),
    do: {required!(fields, "count", &Numbers.read_int/1), flag(fields, "add", false)}

  defp arguments("limit_count", fields), do: required!(fields, "limit", &Numbers.read_limit/1)
  defp arguments("set_item", fields), do: required!(fields, "item", &item!/1)

  defp arguments("set_damage", fields),
    do: {required!(fields, "damage", &Numbers.read_float/1), flag(fields, "add", false)}

  defp arguments("enchant_with_levels", fields),
    do: {required!(fields, "levels", &Numbers.read_int/1), enchantments(fields), cost?(fields)}

  defp arguments("enchant_randomly", fields),
    do: {enchantments(fields), flag(fields, "only_compatible", true), cost?(fields)}

  defp arguments("set_enchantments", fields) do
    levels =
      optional!(fields, "enchantments", [], fn tag ->
        for {name, level} <- fields!(tag),
            do: {enchantment!({:string, name}), Numbers.read_int(level)}
      end)

    {levels, flag(fields, "add", false)}
  end

  defp arguments("enchanted_count_increase", fields) do
    {required!(fields, "enchantment", &enchantment!/1),
     required!(fields, "count", &Numbers.read_float/1), optional!(fields, "limit", 0, &int!/1)}
  end

  defp arguments("apply_bonus", fields) do
    of = &required!(fields, "parameters", fn tag -> tag |> fields!() |> required!(&1, &2) end)

    formula =
      case required!(fields, "formula", &(&1 |> id!() |> short())) do
        "ore_drops" ->
          :ore_drops

        "uniform_bonus_count" ->
          {:uniform, of.("bonusMultiplier", &int!/1)}

        "binomial_with_bonus_count" ->
          {:binomial, of.("extra", &int!/1), of.("probability", &float!/1)}

        other ->
          refuse!("there is no formula #{other}")
      end

    {required!(fields, "enchantment", &enchantment!/1), formula}
  end

  defp arguments("furnace_smelt", fields), do: flag(fields, "use_input_count", true)

  defp arguments("set_custom_data", fields) do
    required!(fields, "tag", fn
      {:compound, _} = tag ->
        tag

      tag ->
        text = string!(tag)

        case Valimc.Text.Error.catching(fn -> Snbt.parse_compound(Reader.new(text)) end) do
          {:ok, {tag, _}} -> tag
          _ -> refuse!("it is not a compound")
        end
    end)
  end

  defp arguments("set_components", fields), do: required!(fields, "components", &patch!/1)

  defp arguments("set_attributes", fields) do
    one = fn tag ->
      fields = fields!(tag)

      slots =
        required!(fields, "slot", fn
          {:string, _} = tag -> [one_of!(tag, @slot_groups)]
          tag -> list!(tag, &one_of!(&1, @slot_groups))
        end)

      if slots == [], do: refuse!("List must have contents")

      {required!(fields, "attribute", &attribute!/1), required!(fields, "id", &id!/1),
       required!(fields, "amount", &Numbers.read_float/1),
       required!(fields, "operation", &one_of!(&1, @operations)), slots}
    end

    {required!(fields, "modifiers", &list!(&1, one)), flag(fields, "replace", true)}
  end

  defp arguments("set_name", fields) do
    {optional!(fields, "name", nil, &text!/1),
     optional!(fields, "entity", nil, &Context.entity!/1),
     "minecraft:" <>
       optional!(fields, "target", "custom_name", &one_of!(&1, ~w(custom_name item_name)))}
  end

  defp arguments("set_lore", fields) do
    {required!(fields, "lore", &limited!(&1, 256, fn tag -> text!(tag) end)),
     operation(fields, 256), optional!(fields, "entity", nil, &Context.entity!/1)}
  end

  defp arguments("exploration_map", fields) do
    {required!(fields, "destination", &structures!/1),
     optional!(fields, "decoration", "minecraft:mansion", &decoration!/1),
     optional!(fields, "zoom", 2, &NBT.to_integer(&1, 8)),
     optional!(fields, "search_radius", 50, &int!/1), flag(fields, "skip_existing_chunks", true)}
  end

  defp arguments("set_stew_effect", fields) do
    one = fn tag ->
      fields = fields!(tag)
      {required!(fields, "type", &effect!/1), required!(fields, "duration", &Numbers.read_int/1)}
    end

    effects = optional!(fields, "effects", [], &list!(&1, one))
    names = Enum.map(effects, &elem(&1, 0))
    if Enum.uniq(names) != names, do: refuse!("Encountered duplicate mob effect")
    effects
  end

  defp arguments("copy_name", fields), do: required!(fields, "source", &Context.holder!/1)

  defp arguments("set_contents", fields) do
    {required!(fields, "component", &holding!/1),
     required!(fields, "entries", &list!(&1, fn tag -> Tables.read_entry(tag) end))}
  end

  defp arguments("modify_contents", fields),
    do: {required!(fields, "component", &holding!/1), required!(fields, "modifier", &read/1)}

  defp arguments("set_loot_table", fields) do
    {required!(fields, "loot_table_id", &{:ref, :table, id!(&1)}),
     optional!(fields, "seed", 0, &NBT.to_integer(&1, 64))}
  end

  defp arguments("fill_player_head", fields), do: required!(fields, "entity", &Context.entity!/1)

  defp arguments("copy_custom_data", fields) do
    one = fn tag ->
      fields = fields!(tag)

      {required!(fields, "source", &path!/1), required!(fields, "target", &path!/1),
       required!(fields, "op", &one_of!(&1, ~w(replace append merge)))}
    end

    {required!(fields, "source", &nbt_source!/1), required!(fields, "ops", &list!(&1, one))}
  end

  defp arguments("copy_state", fields) do
    block = required!(fields, "block", &id!/1)

    if not Registries.known?("minecraft:block", block), do: refuse!("there is no block #{block}")
    {short(block), required!(fields, "properties", &list!(&1, fn tag -> string!(tag) end))}
  end

  defp arguments("copy_components", fields) do
    names = &list!(&1, fn tag -> component!(tag) end)

    {required!(fields, "source", fn tag ->
       if tag == {:string, "tool"}, do: "tool", else: Context.holder!(tag)
     end), optional!(fields, "include", nil, names), optional!(fields, "exclude", [], names)}
  end

  defp arguments("set_banner_pattern", fields) do
    {required!(fields, "patterns", &checked!("minecraft:banner_patterns", &1)),
     required!(fields, "append", &flag!/1)}
  end

  defp arguments("set_potion", fields), do: required!(fields, "id", &potion!/1)

  defp arguments("set_random_potion", fields) do
    optional!(
      fields,
      "options",
      Registries.names("minecraft:potion"),
      &Registries.set!(&1, "minecraft:potion")
    )
  end

  defp arguments("set_random_dyes", fields),
    do: required!(fields, "number_of_dyes", &Numbers.read_int/1)

  defp arguments("set_instrument", fields) do
    required!(
      fields,
      "options",
      &Registries.set!(&1, "minecraft:instrument")
    )
  end

  defp arguments("set_fireworks", fields) do
    one = &checked!("minecraft:firework_explosion", &1)

    {optional!(fields, "explosions", nil, &standing!(&1, 256, one)),
     optional!(fields, "flight_duration", nil, &int!(&1, 0..255))}
  end

  defp arguments("set_firework_explosion", fields) do
    colours = &{:list, {:int, list!(&1, fn tag -> int!(tag) end)}}
    flag = &{:byte, if(flag!(&1), do: 1, else: 0)}

    [
      {"shape", "shape", &{:string, one_of!(&1, @shapes)}},
      {"colors", "colors", colours},
      {"fade_colors", "fade_colors", colours},
      {"trail", "has_trail", flag},
      {"twinkle", "has_twinkle", flag}
    ]
    |> Enum.flat_map(fn {key, name, read} ->
      case optional!(fields, key, nil, read) do
        nil -> []
        {:list, {:int, []}} -> [{name, NBT.list([])}]
        tag -> [{name, tag}]
      end
    end)
    |> Map.new()
  end

  defp arguments("set_book_cover", fields) do
    [
      {"title", &filterable!(&1, fn text -> String.length(string!(text)) <= 32 end)},
      {"author", &{:string, string!(&1)}},
      {"generation", &{:int, int!(&1, 0..3)}}
    ]
    |> Enum.flat_map(fn {key, read} ->
      case optional!(fields, key, nil, read) do
        nil -> []
        tag -> [{key, tag}]
      end
    end)
    |> Map.new()
  end

  defp arguments("set_written_book_pages", fields) do
    {required!(
       fields,
       "pages",
       &list!(&1, fn tag -> filterable!(tag, fn page -> text!(page) end) end)
     ), operation(fields, @int_max)}
  end

  defp arguments("set_writable_book_pages", fields) do
    page = &filterable!(&1, fn text -> String.length(string!(text)) <= 1024 end)
    {required!(fields, "pages", &limited!(&1, 100, page)), operation(fields, 100)}
  end

  defp arguments("toggle_tooltips", fields) do
    required!(fields, "toggles", fn tag ->
      for {name, shown} <- fields!(tag), do: {component!({:string, name}), flag!(shown)}
    end)
  end

  defp arguments("set_ominous_bottle_amplifier", fields),
    do: required!(fields, "amplifier", &Numbers.read_int/1)

  defp arguments("set_custom_model_data", fields) do
    # A colour may be written as its three parts.
    colour = fn
      {:list, _} = tag ->
        case list!(tag, &float!/1) do
          [r, g, b] -> rgb(r, g, b)
          _ -> refuse!("it is no colour")
        end

      tag ->
        Numbers.read_int(tag)
    end

    for {key, read} <- [
          {"floats", &Numbers.read_float/1},
          {"flags", &flag!/1},
          {"strings", &string!/1},
          {"colors", colour}
        ],
        do: {key, optional!(fields, key, nil, &standing!(&1, @int_max, read))}
  end

  defp arguments(kind, _fields), do: refuse!("there is no function #{kind}")

  # Only a trade may ask for this, which is made elsewhere (`Validation`).
  defp cost?(fields), do: flag(fields, "include_additional_cost_component", false)

  defp flag(fields, key, default), do: optional!(fields, key, default, &flag!/1)

  # `ARGB.colorFromFloat` of an opaque colour.
  defp rgb(r, g, b) do
    [r, g, b] = for part <- [r, g, b], do: floor(Float32.round(part * 255.0))
    <<colour::signed-32>> = <<255, r, g, b>>
    colour
  end

  defp limited!(tag, most, read) do
    list = list!(tag, read)
    if length(list) > most, do: refuse!("List is too long: #{length(list)}"), else: list
  end

  # `ListOperation.StandAlone`
  defp standing!(tag, most, read) do
    fields = fields!(tag)
    {required!(fields, "values", &limited!(&1, most, read)), operation(fields, most)}
  end

  # `ListOperation`: what becomes of a list that others go into, `most` at the most.
  defp operation(fields, most) do
    offset = fn -> optional!(fields, "offset", 0, &int!(&1, 0..@int_max)) end

    case required!(fields, "mode", &string!/1) do
      "replace_all" ->
        :replace_all

      "replace_section" ->
        {:replace_section, offset.(), optional!(fields, "size", nil, &int!(&1, 0..most)), most}

      "insert" ->
        {:insert, offset.(), most}

      "append" ->
        {:append, most}

      mode ->
        refuse!("there is no mode #{mode}")
    end
  end

  defp enchantments(fields) do
    optional!(
      fields,
      "options",
      nil,
      &Registries.set!(&1, "minecraft:enchantment")
    )
  end

  # A tag of structures is found by its name, and any other set by its members'.
  defp structures!({:string, "#" <> name}), do: id!({:string, name})
  defp structures!(tag), do: Registries.set!(tag, "minecraft:worldgen/structure")

  @doc "The name of a component that holds items."
  def holding!(tag) do
    name = component!(tag)
    if name in Stacks.holders(), do: name, else: refuse!("No items in component")
  end

  defp attribute!(tag), do: Registries.name!(tag, "minecraft:attribute")
  defp potion!(tag), do: Registries.name!(tag, "minecraft:potion")
  defp decoration!(tag), do: Registries.name!(tag, "minecraft:map_decoration_type")
  defp effect!(tag), do: Registries.name!(tag, "minecraft:mob_effect")

  defp text!(tag), do: checked!("minecraft:custom_name", tag)

  # A tag that is a right value of the component `name`.
  defp checked!(name, tag) do
    component_value!(name, tag)
    tag
  end

  defp filterable!({:compound, %{"raw" => raw}} = tag, check) do
    if check.(raw) == false, do: refuse!("it is too long")
    tag
  end

  defp filterable!(tag, check) do
    if check.(tag) == false, do: refuse!("it is too long")
    {:compound, %{"raw" => tag}}
  end

  @doc "`DataComponentPatch.CODEC`: the components it sets and the names of those it takes away."
  def patch!(tag) do
    Enum.reduce(fields!(tag), {%{}, []}, fn
      {"!" <> name, _}, {set, gone} ->
        {set, [component!({:string, name}) | gone]}

      {name, value}, {set, gone} ->
        name = component!({:string, name})
        {Map.put(set, name, component_value!(name, value)), gone}
    end)
  end

  @doc "`NbtProviders.CODEC`: `{:context, target}` or `{:storage, id}`."
  def nbt_source!({:string, _} = tag), do: {:context, Context.holder!(tag)}

  def nbt_source!(tag) do
    case typed!(tag) do
      {"storage", fields} -> {:storage, required!(fields, "source", &id!/1)}
      {"context", fields} -> {:context, required!(fields, "target", &Context.holder!/1)}
      {kind, _} -> refuse!("there is no nbt source #{kind}")
    end
  end

  defp path!(tag) do
    case tag |> string!() |> NbtPath.of() do
      {:ok, path} -> path
      _ -> refuse!("it is no path")
    end
  end

  # ## Running

  @doc "`LootItemFunction.apply`"
  def run(nil, stack, _context), do: stack

  def run({:ref, _, id}, stack, context),
    do: :modifier |> LootData.fetch!(id) |> run(stack, context)

  def run({kind, condition, arguments}, stack, context) do
    Draws.step()

    if condition == nil or Conditions.test?(condition, context),
      do: apply(kind, arguments, stack, context),
      else: stack
  end

  defp apply(:sequence, functions, stack, context),
    do: functions |> LootData.elements() |> Enum.reduce(stack, &run(&1, &2, context))

  defp apply(:discard, _, _stack, _context), do: Stacks.air()

  defp apply(:filtered, {filter, pass, fail}, stack, context),
    do: run(if(Items.passes?(filter, stack), do: pass, else: fail), stack, context)

  defp apply(:set_count, {count, add}, stack, context) do
    base = if add, do: max(stack.count, 0), else: 0
    %{stack | count: base + Numbers.int(count, context)}
  end

  defp apply(:limit_count, limit, stack, context),
    do: %{stack | count: Numbers.clamp(limit, context, count(stack))}

  defp apply(:set_item, item, stack, _context), do: Stacks.transmute(stack, item)

  defp apply(:set_damage, {damage, add}, stack, context) do
    if Stacks.damageable?(stack) do
      most = ItemStack.component(stack, "minecraft:max_damage")
      now = stack |> ItemStack.component("minecraft:damage") |> max(0) |> min(most)
      base = if add, do: Float32.round(1.0 - Float32.round(now / most)), else: 0.0
      left = Float32.round(Numbers.float(damage, context) + base) |> max(0.0) |> min(1.0)
      worn = floor(Float32.round(Float32.round(1.0 - left) * most))
      Stacks.put_value(stack, "minecraft:damage", worn |> max(0) |> min(most))
    else
      stack
    end
  end

  defp apply(:enchant_with_levels, {levels, options, _}, stack, context) do
    cost = Numbers.int(levels, context)

    enchantable =
      case Stacks.get(stack, "minecraft:enchantable") do
        {:compound, %{"value" => value}} -> NBT.to_integer(value, 32)
        _ -> 0
      end

    chosen = LootData.enchantments(Stacks.name(stack), enchantable, cost, options)

    stack =
      if Stacks.is?(stack, "minecraft:book"),
        do: ItemStack.new("minecraft:enchanted_book", 1),
        else: stack

    Enum.reduce(chosen, stack, &enchant/2)
  end

  defp apply(:enchant_randomly, {options, compatible, _}, stack, _context) do
    book? = Stacks.is?(stack, "minecraft:book")
    options = options || Registries.enchantments()
    name = Stacks.name(stack)

    options =
      if book? or not compatible,
        do: options,
        else: Enum.filter(options, &(name in Registries.enchantment(&1)["supported_items"]))

    case Draws.one_of(options) do
      nil ->
        stack

      id ->
        level = Draws.between(1, Registries.enchantment(id)["max_level"])

        enchant(
          {id, level},
          if(book?, do: ItemStack.new("minecraft:enchanted_book", 1), else: stack)
        )
    end
  end

  defp apply(:set_enchantments, {levels, add}, stack, context) do
    stack =
      if Stacks.is?(stack, "minecraft:book"),
        do: Stacks.transmute(stack, "minecraft:enchanted_book"),
        else: stack

    name = enchantments_name(stack)

    case ItemStack.component(stack, name) do
      # Drawn for only where there is something to enchant.
      nil ->
        stack

      now ->
        next =
          Enum.reduce(levels, now, fn {id, level}, now ->
            base = if add, do: Map.get(now, id, 0), else: 0
            level = (base + Numbers.int(level, context)) |> max(0) |> min(255)
            if level > 0, do: Map.put(now, id, level), else: Map.delete(now, id)
          end)

        Stacks.put_value(stack, name, next)
    end
  end

  defp apply(:enchanted_count_increase, {enchantment, count, limit}, stack, context) do
    level =
      case Context.entity(context, "attacker") do
        nil -> 0
        attacker -> Context.enchantment_level(attacker, enchantment)
      end

    if level == 0 do
      stack
    else
      more = Float32.round(level * Numbers.float(count, context))
      stack = %{stack | count: count(stack) + floor(more + 0.5)}
      if limit > 0, do: Stacks.limited(stack, limit), else: stack
    end
  end

  defp apply(:apply_bonus, {enchantment, formula}, stack, context) do
    case context do
      %{tool: tool} ->
        %{stack | count: bonus(formula, count(stack), Context.level(tool, enchantment))}

      _ ->
        stack
    end
  end

  defp apply(:explosion_decay, _, stack, %{radius: radius}) when radius != nil do
    chance = Float32.round(1.0 / radius)
    left = Enum.count(1..count(stack)//1, fn _ -> Draws.float() <= chance end)
    %{stack | count: left}
  end

  defp apply(:explosion_decay, _, stack, _context), do: stack

  defp apply(:furnace_smelt, use_count, stack, _context) do
    with false <- Stacks.empty?(stack),
         %{result: %ItemStack{} = result} <- Recipes.cooking(:smelting, stack.item_id) do
      count = if(use_count, do: stack.count, else: 1) * result.count
      %{result | count: min(count, ItemStack.max_stack_size(result))}
    else
      _ -> stack
    end
  end

  defp apply(:set_custom_data, tag, stack, _context) do
    now = Stacks.get(stack, "minecraft:custom_data") || {:compound, %{}}
    custom_data(stack, NBT.merge(now, tag))
  end

  defp apply(:set_components, {set, gone}, stack, _context) do
    next =
      Stacks.normalize(%{
        stack
        | components: stack.components |> Map.drop(gone) |> Map.merge(set),
          removed:
            stack.removed
            |> MapSet.union(MapSet.new(gone))
            |> MapSet.difference(MapSet.new(Map.keys(set)))
      })

    # `applyComponentsAndValidate`: what does not go together, or is worn
    # through, changes nothing.
    valid = match?({:ok, _}, encoded(next)) and not Durability.broken?(next)
    if Stacks.empty?(next) or valid, do: next, else: stack
  end

  defp apply(:set_attributes, {modifiers, replace}, stack, context) do
    name = "minecraft:attribute_modifiers"

    now =
      case {replace, Stacks.get(stack, name)} do
        {false, {:list, _} = list} -> NBT.items(list)
        _ -> []
      end

    next =
      Enum.reduce(modifiers, now, fn {attribute, id, amount, operation, slots}, now ->
        slot = Draws.one_of(slots)

        entry =
          {:compound,
           %{
             "type" => {:string, attribute},
             "id" => {:string, id},
             "amount" => NBT.double(Numbers.float(amount, context)),
             "operation" => {:string, operation},
             "slot" => {:string, slot}
           }}

        Enum.reject(now, fn {:compound, held} ->
          held["type"] == {:string, attribute} and held["id"] == {:string, id}
        end) ++ [entry]
      end)

    Stacks.put(stack, name, NBT.list(next))
  end

  defp apply(:set_name, {nil, _, _}, stack, _context), do: stack

  defp apply(:set_name, {name, target, component}, stack, context),
    do: Stacks.put(stack, component, resolver(target, context).(name))

  defp apply(:set_lore, {lore, operation, target}, stack, context) do
    lore = Enum.map(lore, resolver(target, context))
    listed(stack, "minecraft:lore", &changed(operation, &1, lore))
  end

  defp apply(:exploration_map, {tag, decoration, zoom, radius, skip}, stack, context) do
    if Stacks.empty?(stack) or context[:origin] == nil do
      stack
    else
      found = Enum.find(Map.get(context, :structures, []), &(elem(&1, 0) in [tag, "*"]))

      case found do
        nil ->
          throw({:locate, tag, radius, skip})

        {_, nil} ->
          stack

        {_, {x, _y, z}} ->
          mark =
            {:compound,
             %{
               "type" => {:string, decoration},
               "x" => NBT.double(x * 1.0),
               "z" => NBT.double(z * 1.0),
               "rotation" => NBT.float(180.0)
             }}

          {:compound, marks} =
            Stacks.get(stack, "minecraft:map_decorations") || {:compound, %{}}

          stack
          |> Stacks.put_value("minecraft:map_id", @uncharted - (zoom |> max(0) |> min(4)))
          |> Stacks.put("minecraft:map_decorations", {:compound, Map.put(marks, "+", mark)})
      end
    end
  end

  defp apply(:set_stew_effect, effects, stack, context) do
    if Stacks.is?(stack, "minecraft:suspicious_stew") and effects != [] do
      {effect, duration} = Draws.one_of(effects)
      duration = Numbers.int(duration, context)
      duration = if Registries.instant?(effect), do: duration, else: duration * 20
      entry = {:compound, %{"id" => {:string, effect}, "duration" => {:int, duration}}}
      listed(stack, "minecraft:suspicious_stew_effects", &(&1 ++ [entry]))
    else
      stack
    end
  end

  defp apply(:copy_name, source, stack, context) do
    case Context.custom_name(context, source) do
      {:ok, name} -> Stacks.put(stack, "minecraft:custom_name", name)
      :error -> stack
    end
  end

  defp apply(:set_contents, {component, entries}, stack, context) do
    if Stacks.empty?(stack) do
      stack
    else
      items =
        Tables.collect(fn out -> Enum.each(entries, &Tables.create_all(&1, out, context)) end)

      Stacks.with_contents(stack, component, items)
    end
  end

  defp apply(:modify_contents, {component, modifier}, stack, context) do
    case not Stacks.empty?(stack) and Stacks.contents(stack, component) do
      none when none in [false, nil] ->
        stack

      items ->
        items =
          for item <- items do
            if Stacks.empty?(item),
              do: item,
              else: modifier |> run(item, context) |> Stacks.limited()
          end

        Stacks.with_contents(stack, component, items)
    end
  end

  defp apply(:set_loot_table, {{:ref, _, id}, seed}, stack, _context) do
    if Stacks.empty?(stack) do
      stack
    else
      seed = if seed == 0, do: %{}, else: %{"seed" => {:long, seed}}
      tag = {:compound, Map.put(seed, "loot_table", {:string, id})}
      Stacks.put(stack, "minecraft:container_loot", tag)
    end
  end

  defp apply(:fill_player_head, target, stack, context) do
    with true <- Stacks.is?(stack, "minecraft:player_head"),
         %{} = entity <- Context.entity(context, target),
         "minecraft:player" <- Context.type(entity),
         %{uuid: uuid, name: name} when uuid != nil <- entity do
      Stacks.put(stack, "minecraft:profile", profile(uuid, name))
    else
      _ -> stack
    end
  end

  defp apply(:copy_custom_data, {source, operations}, stack, context) do
    case LootData.nbt(source, context) do
      nil ->
        stack

      tag ->
        now = Stacks.get(stack, "minecraft:custom_data") || {:compound, %{}}

        case Enum.reduce(operations, {now, false}, &copied(&1, &2, tag)) do
          {_, false} -> stack
          {next, true} -> custom_data(stack, next)
        end
    end
  end

  defp apply(:copy_state, {block, properties}, stack, context) do
    case context[:block_state] do
      nil ->
        stack

      state ->
        known = Blocks.definitions(block) |> Map.new() |> Map.keys()
        held = Map.new(Blocks.properties(state))

        take =
          for name <- properties, name in known, value = held[name], into: %{}, do: {name, value}

        now = ItemStack.component(stack, "minecraft:block_state") || %{}
        next = Map.merge(now, take)
        if next == now, do: stack, else: Stacks.put_value(stack, "minecraft:block_state", next)
    end
  end

  defp apply(:copy_components, {source, include, exclude}, stack, context) do
    (Context.components(context, source) || %{})
    |> Map.drop(exclude)
    |> then(&if(include, do: Map.take(&1, include), else: &1))
    |> Enum.reduce(stack, fn {name, tag}, stack -> Stacks.put(stack, name, tag) end)
  end

  defp apply(:set_banner_pattern, {{:list, _} = patterns, append}, stack, _context) do
    listed(stack, "minecraft:banner_patterns", fn now ->
      if append, do: now ++ NBT.items(patterns), else: NBT.items(patterns)
    end)
  end

  defp apply(:set_potion, potion, stack, _context), do: potion(stack, potion)

  defp apply(:set_random_potion, options, stack, _context) do
    case Draws.one_of(options) do
      nil -> stack
      potion -> potion(stack, potion)
    end
  end

  defp apply(:set_random_dyes, number, stack, context) do
    case Numbers.int(number, context) do
      rolls when rolls > 0 ->
        dyes = for _ <- 1..rolls, do: Draws.one_of(@dyes)
        if Stacks.empty?(stack), do: Stacks.air(), else: Assembly.dyed(stack, dyes)

      _ ->
        stack
    end
  end

  defp apply(:set_instrument, options, stack, _context) do
    case Draws.one_of(options) do
      nil -> stack
      instrument -> Stacks.put(stack, "minecraft:instrument", {:string, instrument})
    end
  end

  defp apply(:set_fireworks, {explosions, flight}, stack, _context) do
    compound(stack, "minecraft:fireworks", fn now ->
      now = Map.put_new(now, "flight_duration", {:byte, 0})
      now = if flight, do: Map.put(now, "flight_duration", {:int, flight}), else: now
      in_list(now, "explosions", explosions)
    end)
  end

  defp apply(:set_firework_explosion, parts, stack, _context) do
    compound(stack, "minecraft:firework_explosion", fn now ->
      %{"shape" => {:string, "small_ball"}} |> Map.merge(now) |> Map.merge(parts)
    end)
  end

  defp apply(:set_book_cover, parts, stack, _context),
    do: compound(stack, "minecraft:written_book_content", &(&1 |> book() |> Map.merge(parts)))

  defp apply(:set_written_book_pages, pages, stack, _context) do
    compound(stack, "minecraft:written_book_content", fn now ->
      now |> book() |> in_list("pages", pages) |> Map.put("resolved", {:byte, 0})
    end)
  end

  defp apply(:set_writable_book_pages, pages, stack, _context),
    do: compound(stack, "minecraft:writable_book_content", &in_list(&1, "pages", pages))

  defp apply(:toggle_tooltips, toggles, stack, _context) do
    compound(stack, "minecraft:tooltip_display", fn now ->
      hidden =
        Enum.reduce(toggles, items(now["hidden_components"]), fn {name, shown}, hidden ->
          left = List.delete(hidden, {:string, name})
          if shown, do: left, else: left ++ [{:string, name}]
        end)

      Map.put(now, "hidden_components", NBT.list(hidden))
    end)
  end

  defp apply(:set_ominous_bottle_amplifier, amplifier, stack, context) do
    value = amplifier |> Numbers.int(context) |> max(0) |> min(4)
    Stacks.put_value(stack, "minecraft:ominous_bottle_amplifier", value)
  end

  defp apply(:set_custom_model_data, lists, stack, context) do
    compound(stack, "minecraft:custom_model_data", fn now ->
      Enum.reduce(lists, now, fn
        {_key, nil}, now ->
          now

        {key, {values, operation}}, now ->
          values =
            for value <- values do
              case key do
                "floats" -> NBT.float(Numbers.float(value, context))
                "flags" -> {:byte, if(value, do: 1, else: 0)}
                "strings" -> {:string, value}
                "colors" -> {:int, Numbers.int(value, context)}
              end
            end

          in_list(now, key, {values, operation})
      end)
    end)
  end

  # ---- What they share ----

  defp count(stack), do: if(Stacks.empty?(stack), do: 0, else: stack.count)

  defp bonus({:binomial, extra, chance}, count, level),
    do: count + Enum.count(1..(level + extra)//1, fn _ -> Draws.float() < chance end)

  defp bonus({:uniform, each}, count, level), do: count + Draws.int(max(each * level + 1, 1))

  defp bonus(:ore_drops, count, level) do
    if level > 0, do: count * (max(Draws.int(level + 2) - 1, 0) + 1), else: count
  end

  defp enchantments_name(stack) do
    if Stacks.is?(stack, "minecraft:enchanted_book"),
      do: "minecraft:stored_enchantments",
      else: "minecraft:enchantments"
  end

  # `ItemStack.enchant`: the higher of two levels stays.
  defp enchant({id, level}, stack) do
    name = enchantments_name(stack)

    case ItemStack.component(stack, name) do
      nil ->
        stack

      _ when level < 1 ->
        stack

      now ->
        Stacks.put_value(
          stack,
          name,
          Map.update(now, id, min(level, 255), &max(&1, min(level, 255)))
        )
    end
  end

  defp encoded(stack) do
    {:ok, ItemStack.encode(stack)}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  # `CustomData.set`: nothing in it is no component.
  defp custom_data(stack, {:compound, fields} = tag),
    do: Stacks.put(stack, "minecraft:custom_data", if(fields == %{}, do: nil, else: tag))

  defp copied({from, to, how}, {now, touched}, tag) do
    case NbtPath.get(from, tag) do
      {:ok, [_ | _] = found} -> {put_copy(how, to, now, found), true}
      _ -> {now, touched}
    end
  end

  # What a path cannot take is left out, and what was done before it stays.
  defp put_copy(how, path, now, found) do
    result =
      case how do
        "replace" -> NbtPath.set(path, now, List.last(found))
        "append" -> NbtPath.insert(path, now, -1, found)
        "merge" -> NbtPath.merge(path, now, Enum.filter(found, &match?({:compound, _}, &1)))
      end

    case result do
      {:ok, next, _} -> next
      {:error, _, next} -> next
    end
  end

  # `SetNameFunction.createResolver`: the text as the entity reads it.
  defp resolver(target, context) do
    with name when name != nil <- target,
         %{} = entity <- Context.entity(context, name),
         false <- match?(%{kind: :known}, entity) do
      source = %{
        Source.with_entity(Source.console(), entity)
        | position: {entity.x, entity.y, entity.z},
          dimension: context.dimension,
          level: 2
      }

      fn text ->
        # Kept as a component read from data is, so that equal names are one item.
        with {:ok, text} <-
               Valimc.Text.Error.catching(fn -> ComponentResolver.resolve(text, source) end),
             {:ok, text} <- Codec.canonical(text),
             do: text,
             else: (_ -> text)
      end
    else
      _ -> & &1
    end
  end

  defp profile(uuid, name) do
    properties =
      for %{name: key, value: value} = property <- LootData.profile_properties(uuid) do
        signed =
          if property[:signature], do: %{"signature" => {:string, property.signature}}, else: %{}

        {:compound, Map.merge(%{"name" => {:string, key}, "value" => {:string, value}}, signed)}
      end

    fields = %{"name" => {:string, name}, "id" => {:int_array, uuid}}

    {:compound,
     if(properties == [], do: fields, else: Map.put(fields, "properties", NBT.list(properties)))}
  end

  defp potion(stack, potion) do
    now =
      case Stacks.get(stack, "minecraft:potion_contents") do
        {:compound, fields} -> fields
        _ -> %{}
      end

    Stacks.put(
      stack,
      "minecraft:potion_contents",
      {:compound, Map.put(now, "potion", {:string, potion})}
    )
  end

  defp book(now) do
    Map.merge(
      %{
        "title" => {:compound, %{"raw" => {:string, ""}}},
        "author" => {:string, ""},
        "resolved" => {:byte, 1}
      },
      now
    )
  end

  # `ItemStack.update` of a component that is a compound or a list, from nothing without it.
  defp compound(stack, name, change) do
    now =
      case Stacks.get(stack, name) do
        {:compound, fields} -> fields
        _ -> %{}
      end

    Stacks.put(stack, name, {:compound, change.(now)})
  end

  defp listed(stack, name, change),
    do: Stacks.put(stack, name, stack |> Stacks.get(name) |> items() |> change.() |> NBT.list())

  defp in_list(fields, _key, nil), do: fields

  defp in_list(fields, key, {values, operation}),
    do: Map.put(fields, key, operation |> changed(items(fields[key]), values) |> NBT.list())

  defp items({:list, _} = list), do: NBT.items(list)

  defp items({kind, _} = tag) when kind in [:int_array, :byte_array, :long_array],
    do: list!(tag, & &1)

  defp items(_none), do: []

  # `ListOperation.apply`: what does not fit leaves the list as it was.
  defp changed(:replace_all, _list, values), do: values

  defp changed({:append, most}, list, values),
    do: if(length(list) + length(values) > most, do: list, else: list ++ values)

  defp changed({:insert, offset, most}, list, values) do
    if offset > length(list) or length(list) + length(values) > most do
      list
    else
      {before, rest} = Enum.split(list, offset)
      before ++ values ++ rest
    end
  end

  defp changed({:replace_section, offset, size, most}, list, values) do
    next =
      Enum.take(list, offset) ++ values ++ Enum.drop(list, offset + (size || length(values)))

    if offset > length(list) or length(next) > most, do: list, else: next
  end
end
