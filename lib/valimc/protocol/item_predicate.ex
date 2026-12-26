defmodule Valimc.Protocol.ItemPredicate do
  @moduledoc """
  What an item, or anything else with components, is tested by: vanilla's
  `ItemPredicate` and `DataComponentMatchers`.

  Components are asked for by name and read as tags, so that a stack, an entity
  and a block entity are tested alike: `matches?/2` takes the function that gives one.
  """
  import Valimc.Protocol.DataFields
  alias Valimc.Protocol.DataRegistries, as: Registries
  alias Valimc.Data.{EffectTypes, NBT, PotionTypes}
  alias Valimc.Protocol.{ItemData, ItemStack, ItemTypes, PotionContents}
  alias Valimc.Text.{Reader, Snbt}

  @any {nil, nil}
  @shapes ~w(small_ball large_ball star creeper burst)
  @slot_groups ~w(any mainhand offhand hand feet legs chest head armor body saddle)
  @operations ~w(add_value add_multiplied_base add_multiplied_total)

  # ## Reading

  @doc "`ItemPredicate.CODEC`"
  def read(tag) do
    fields = fields!(tag)

    {:item, optional!(fields, "items", nil, &items!/1),
     optional!(fields, "count", @any, &bounds!/1), matchers!(fields)}
  end

  @doc "The items a set names, in order."
  def items!(tag),
    do: Registries.set!(tag, "minecraft:item")

  @doc "`DataComponentMatchers`: the fields `components` and `predicates` of `fields`."
  def matchers!(fields),
    do:
      optional!(fields, "components", [], &exact!/1) ++
        optional!(fields, "predicates", [], &partial!/1)

  @doc "`DataComponentExactPredicate`: components with these values."
  def exact!(tag) do
    for {name, value} <- fields!(tag) do
      name = component!({:string, name})
      {:is, name, ItemStack.component_identity(name, component_value!(name, value))}
    end
  end

  @doc "`DataComponentPredicate`: components of which something holds."
  def partial!(tag) do
    for {name, value} <- fields!(tag) do
      name = id!({:string, name})

      cond do
        test = of(short(name), value) -> {:holds, name, test}
        Registries.known?("minecraft:data_component_type", name) -> {:has, name}
        true -> refuse!("there is no component predicate #{name}")
      end
    end
  end

  @doc "`MinMaxBounds.Ints`: a number, or its least and most."
  def bounds!(tag), do: bounds!(tag, &int!/1)
  @doc "`MinMaxBounds.Doubles`"
  def decimal_bounds!(tag), do: bounds!(tag, &double!/1)

  defp bounds!({:compound, fields}, read) do
    {min, max} = {optional!(fields, "min", nil, read), optional!(fields, "max", nil, read)}
    if min != nil and max != nil and min > max, do: refuse!("Swapped bounds in range")
    {min, max}
  end

  defp bounds!(tag, read) do
    value = read.(tag)
    {value, value}
  end

  defp double!(tag), do: NBT.to_double(tag) || refuse!("it is not a number")

  @doc "`NbtPredicate`: a compound, or a string that holds one."
  def compound!({:compound, _} = tag), do: tag

  def compound!(tag) do
    text = string!(tag)

    case Valimc.Text.Error.catching(fn -> Snbt.parse_compound(Reader.new(text)) end) do
      {:ok, {tag, _}} -> tag
      _ -> refuse!("#{text} is not a compound")
    end
  end

  @doc "`MobEffectsPredicate`: by the effect's id, what is asked of it."
  def effects!(tag) do
    for {name, asked} <- fields!(tag), into: %{} do
      name = Registries.name!({:string, name}, "minecraft:mob_effect")
      asked = fields!(asked)

      {EffectTypes.id(name),
       {optional!(asked, "amplifier", @any, &bounds!/1),
        optional!(asked, "duration", @any, &bounds!/1),
        optional!(asked, "ambient", nil, &flag!/1), optional!(asked, "visible", nil, &flag!/1)}}
    end
  end

  # The predicates of `DataComponentPredicates` by the component they read.
  defp of("damage", tag) do
    fields = fields!(tag)

    {:damage, optional!(fields, "durability", @any, &bounds!/1),
     optional!(fields, "damage", @any, &bounds!/1)}
  end

  defp of(kind, tag) when kind in ~w(enchantments stored_enchantments) do
    {:enchantments,
     list!(tag, fn tag ->
       fields = fields!(tag)

       {optional!(fields, "enchantments", nil, &Registries.set!(&1, "minecraft:enchantment")),
        optional!(fields, "levels", @any, &bounds!/1)}
     end)}
  end

  defp of("potion_contents", tag) do
    fields = fields!(tag)

    {:potion, optional!(fields, "potions", nil, &Registries.set!(&1, "minecraft:potion")),
     optional!(fields, "effects", nil, &collection!(&1, fn tag -> effects!(tag) end))}
  end

  defp of("custom_data", tag), do: {:data, compound!(tag)}

  defp of(kind, tag) when kind in ~w(container bundle_contents) do
    items = &collection!(&1, fn tag -> read(tag) end)
    {:items, tag |> fields!() |> optional!("items", nil, items)}
  end

  defp of("firework_explosion", tag), do: explosion!(tag)

  defp of("fireworks", tag) do
    fields = fields!(tag)

    {:fireworks,
     optional!(fields, "explosions", nil, &collection!(&1, fn tag -> explosion!(tag) end)),
     optional!(fields, "flight_duration", @any, &bounds!/1)}
  end

  defp of("writable_book_content", tag) do
    page = &{:text, string!(&1)}
    {:writable, tag |> fields!() |> optional!("pages", nil, &collection!(&1, page))}
  end

  defp of("written_book_content", tag) do
    fields = fields!(tag)
    page = &{:page, text_identity(component_value!("minecraft:custom_name", &1))}

    {:written, optional!(fields, "pages", nil, &collection!(&1, page)),
     optional!(fields, "author", nil, &string!/1), optional!(fields, "title", nil, &string!/1),
     optional!(fields, "generation", @any, &bounds!/1),
     optional!(fields, "resolved", nil, &flag!/1)}
  end

  defp of("attribute_modifiers", tag) do
    one = fn tag ->
      fields = fields!(tag)

      {:modifier,
       optional!(fields, "attribute", nil, &Registries.set!(&1, "minecraft:attribute")),
       optional!(fields, "id", nil, &id!/1),
       optional!(fields, "amount", @any, &decimal_bounds!/1),
       optional!(fields, "operation", nil, &one_of!(&1, @operations)),
       optional!(fields, "slot", nil, &one_of!(&1, @slot_groups))}
    end

    {:modifiers, tag |> fields!() |> optional!("modifiers", nil, &collection!(&1, one))}
  end

  defp of("trim", tag) do
    fields = fields!(tag)

    {:trim, optional!(fields, "material", nil, &Registries.set!(&1, "minecraft:trim_material")),
     optional!(fields, "pattern", nil, &Registries.set!(&1, "minecraft:trim_pattern"))}
  end

  defp of("jukebox_playable", tag),
    do:
      {:among,
       tag |> fields!() |> optional!("song", nil, &Registries.set!(&1, "minecraft:jukebox_song"))}

  defp of("villager/variant", tag), do: {:among, Registries.set!(tag, "minecraft:villager_type")}
  defp of(_kind, _tag), do: nil

  defp explosion!(tag) do
    fields = fields!(tag)

    {:explosion, optional!(fields, "shape", nil, &one_of!(&1, @shapes)),
     optional!(fields, "has_twinkle", nil, &flag!/1),
     optional!(fields, "has_trail", nil, &flag!/1)}
  end

  # `CollectionPredicate`
  defp collection!(tag, read) do
    fields = fields!(tag)

    one = fn tag ->
      fields = fields!(tag)
      {required!(fields, "test", read), required!(fields, "count", &bounds!/1)}
    end

    {optional!(fields, "contains", [], &list!(&1, read)),
     optional!(fields, "count", [], &list!(&1, one)), optional!(fields, "size", nil, &bounds!/1)}
  end

  # ## Asking

  @doc "What `read` throws for data that is not right, as `{:error, reason}`, else `{:ok, term}`."
  def catching(read) do
    {:ok, read.()}
  catch
    {:refused, reason} -> {:error, reason}
  end

  @doc "Whether `stack`, nil for none, passes the item predicate `test`."
  def passes?({:item, items, count, matchers}, stack) do
    empty = stack == nil or stack.count < 1 or stack.item_id == ItemTypes.id("minecraft:air")

    (items == nil or if(empty, do: "minecraft:air", else: name(stack)) in items) and
      within?(count, if(empty, do: 0, else: stack.count)) and
      matches?(matchers, if(empty, do: fn _ -> nil end, else: &component(stack, &1)))
  end

  defp name(stack), do: ItemTypes.item(stack.item_id)["name"]

  @doc "The component `name` of `stack` as a tag, or nil."
  def component(stack, name) do
    case ItemStack.component(stack, name) do
      value when value in [nil, :unknown] -> nil
      value -> ItemData.component_tag(name, value)
    end
  end

  @doc "Whether components pass `matchers!/1`'s tests; `get` gives one by its name, or nil."
  def matches?(matchers, get) do
    Enum.all?(matchers, fn
      {:is, name, identity} ->
        value = get.(name)

        value != nil and
          ItemStack.component_identity(name, component_value!(name, value)) == identity

      {:has, name} ->
        get.(name) != nil

      {:holds, name, {:damage, durability, damage}} ->
        with value when value != nil <- get.(name) do
          worn = whole(value, 0)
          most = whole(get.("minecraft:max_damage"), 0)
          within?(durability, most - worn) and within?(damage, worn)
        else
          _ -> false
        end

      {:holds, "minecraft:custom_data", {:data, pattern}} ->
        NBT.contains?(get.("minecraft:custom_data") || {:compound, %{}}, pattern)

      {:holds, name, test} ->
        value = get.(name)
        value != nil and holds?(test, value)
    end)
  end

  defp holds?({:enchantments, tests}, {:compound, levels}) do
    Enum.all?(tests, fn
      {nil, @any} ->
        levels != %{}

      {nil, range} ->
        Enum.any?(levels, fn {_, level} -> within?(range, whole(level, 0)) end)

      {names, range} ->
        Enum.any?(names, fn name ->
          level = whole(levels[name], 0)
          level != 0 and within?(range, level)
        end)
    end)
  end

  defp holds?({:potion, potions, effects}, tag) do
    contents = component_value!("minecraft:potion_contents", tag)
    potion = contents.potion && PotionTypes.name(contents.potion)

    (potions == nil or potion in potions) and
      (effects == nil or
         every?(effects, PotionContents.effects(contents), fn asked, {id, [first | _]} ->
           {duration, amplifier, ambient, visible, _} = first

           case asked do
             %{^id => test} -> effect?(test, amplifier, duration, ambient, visible)
             _ -> false
           end
         end))
  end

  defp holds?({:items, items}, tag),
    do: items == nil or every?(items, held(tag), &passes?/2)

  defp holds?({:explosion, shape, twinkle, trail}, {:compound, fields}) do
    shape in [nil, text(fields["shape"], "small_ball")] and
      twinkle in [nil, whole(fields["has_twinkle"], 0) != 0] and
      trail in [nil, whole(fields["has_trail"], 0) != 0]
  end

  defp holds?({:fireworks, explosions, flight}, {:compound, fields}) do
    (explosions == nil or every?(explosions, items(fields["explosions"]), &holds?/2)) and
      within?(flight, whole(fields["flight_duration"], 0))
  end

  defp holds?({:writable, pages}, {:compound, fields}) do
    pages == nil or
      every?(pages, items(fields["pages"]), fn {:text, text}, page ->
        raw(page) == {:string, text}
      end)
  end

  defp holds?({:written, pages, author, title, generation, resolved}, {:compound, fields}) do
    author in [nil, text(fields["author"], "")] and
      (title == nil or raw(fields["title"]) == {:string, title}) and
      within?(generation, whole(fields["generation"], 0)) and
      resolved in [nil, whole(fields["resolved"], 0) != 0] and
      (pages == nil or
         every?(pages, items(fields["pages"]), fn {:page, identity}, page ->
           text_identity(component_value!("minecraft:custom_name", raw(page))) == identity
         end))
  end

  defp holds?({:modifiers, modifiers}, tag) do
    modifiers == nil or
      every?(modifiers, items(tag), fn {:modifier, attributes, id, amount, operation, slot},
                                       {:compound, fields} ->
        (attributes == nil or text(fields["type"], nil) in attributes) and
          id in [nil, text(fields["id"], nil)] and
          within?(amount, NBT.to_double(fields["amount"])) and
          operation in [nil, text(fields["operation"], nil)] and
          slot in [nil, text(fields["slot"], "any")]
      end)
  end

  defp holds?({:trim, materials, patterns}, {:compound, fields}) do
    (materials == nil or text(fields["material"], nil) in materials) and
      (patterns == nil or text(fields["pattern"], nil) in patterns)
  end

  defp holds?({:among, nil}, _tag), do: true
  defp holds?({:among, names}, tag), do: text(tag, nil) in names

  @doc "Whether an effect is as one of `effects!/1` asks."
  def effect?({amplifiers, durations, ambients, visibles}, amplifier, duration, ambient, visible) do
    within?(amplifiers, amplifier) and within?(durations, duration) and
      ambients in [nil, ambient] and visibles in [nil, visible]
  end

  def within?({min, max}, value),
    do: (min == nil or value >= min) and (max == nil or value <= max)

  defp every?({contains, counts, size}, values, test) do
    Enum.all?(contains, fn asked -> Enum.any?(values, &test.(asked, &1)) end) and
      Enum.all?(counts, fn {asked, range} ->
        within?(range, Enum.count(values, &test.(asked, &1)))
      end) and
      (size == nil or within?(size, length(values)))
  end

  # A container's has the slots its items are in.
  defp held(tag) do
    for item <- items(tag) do
      item = with {:compound, %{"slot" => _, "item" => item}} <- item, do: item
      {:ok, stack} = ItemData.stack(item)
      stack
    end
  end

  defp items({:list, _} = list), do: NBT.items(list)
  defp items(_none), do: []

  defp raw({:compound, %{"raw" => raw}}), do: raw
  defp raw(tag), do: tag

  defp text({:string, text}, _default), do: text
  defp text(_none, default), do: default

  defp whole(nil, default), do: default
  defp whole(tag, _default), do: NBT.to_integer(tag, 32)

  defp text_identity(value), do: ItemStack.component_identity("minecraft:custom_name", value)
end
