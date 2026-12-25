defmodule Valimc.Commands.LootData.Context do
  @moduledoc """
  What loot data is asked of (`LootContext`): a map with `:origin` and
  `:dimension`, and what else is known of `:entities` (by the name a file calls
  each), `:luck`, `:tool` (nil for an empty hand), `:block_state`,
  `:block_entity` (`{type, compound}`), `:radius` of an explosion, `:source` of the
  damage, `:dynamic` drops, `:enchantment_level`, `:enchantment_active`,
  `:structures` that maps lead to and `:blocks`, states by place that are to count.

  An entity is one a selector picks (`Valimc.Commands.Targets`), whose data its
  owner is asked for once in each evaluation, or in play, where that owner is
  the one who asks, `%{kind: :known, type, x, y, z}` with what it knows itself:
  `:data`, its compound or the function that gives it, and `:slots`.
  """
  alias Valimc.Blocks.BlockData
  alias Valimc.Commands.{EntityData, Slots, Targets}
  alias Valimc.Commands.LootData.Fields
  alias Valimc.Data.{ComponentTypes, EntityTypes, NBT, UUID}
  alias Valimc.Protocol.{EnchantmentEffects, ItemData, ItemStack}

  @data {__MODULE__, :data}
  @targets ~w(this attacker direct_attacker attacking_player target_entity interacting_entity)
  @hands %{
    mainhand: 98,
    offhand: 99,
    feet: 100,
    legs: 101,
    chest: 102,
    head: 103,
    body: 105,
    saddle: 106
  }
  @equipment Map.new(@hands, fn {name, slot} -> {slot, to_string(name)} end)

  # The block entities that are a `Container`, by how much they hold.
  @sizes for {size, names} <- [
               {27, ~w(chest trapped_chest barrel shulker_box)},
               {9, ~w(dispenser dropper crafter)},
               {6, ~w(chiseled_bookshelf)},
               {5, ~w(hopper brewing_stand)},
               {3, ~w(furnace blast_furnace smoker shelf)},
               {1, ~w(decorated_pot jukebox)}
             ],
             name <- names,
             into: %{},
             do: {"minecraft:" <> name, size}

  # Components an entity holds itself, by the name it saves them under: as they are,
  # or as the number of a name, of which a horse's is a part.
  @named %{
    "minecraft:cat/variant" => "variant",
    "minecraft:cat/sound_variant" => "sound_variant",
    "minecraft:chicken/variant" => "variant",
    "minecraft:chicken/sound_variant" => "sound_variant",
    "minecraft:cow/variant" => "variant",
    "minecraft:cow/sound_variant" => "sound_variant",
    "minecraft:frog/variant" => "variant",
    "minecraft:pig/variant" => "variant",
    "minecraft:pig/sound_variant" => "sound_variant",
    "minecraft:wolf/variant" => "variant",
    "minecraft:wolf/sound_variant" => "sound_variant",
    "minecraft:zombie_nautilus/variant" => "variant",
    "minecraft:painting/variant" => "variant",
    "minecraft:salmon/size" => "type",
    "minecraft:fox/variant" => "Type",
    "minecraft:mooshroom/variant" => "Type",
    "minecraft:cushion/color" => "color"
  }
  @numbered %{
    "minecraft:cat/collar" => {"CollarColor", "dye_color"},
    "minecraft:wolf/collar" => {"CollarColor", "dye_color"},
    "minecraft:sheep/color" => {"Color", "dye_color"},
    "minecraft:shulker/color" => {"Color", "dye_color"},
    "minecraft:parrot/variant" => {"Variant", "parrot_variant"},
    "minecraft:llama/variant" => {"Variant", "llama_variant"},
    "minecraft:horse/variant" => {"Variant", "horse_variant"},
    "minecraft:rabbit/variant" => {"RabbitType", "rabbit_variant"},
    "minecraft:axolotl/variant" => {"Variant", "axolotl_variant"}
  }

  @doc "The name a file calls an entity of the context by (`LootContext.EntityTarget`)."
  def entity!(tag), do: Fields.one_of!(tag, @targets)

  @doc "That of an entity or of the block entity."
  def holder!(tag), do: Fields.one_of!(tag, ["block_entity" | @targets])

  def entity(context, target), do: context |> Map.get(:entities, %{}) |> Map.get(target)

  @doc "Runs `fun`, in which each entity's data is asked for once."
  def remember(fun) do
    if Process.get(@data) do
      fun.()
    else
      Process.put(@data, %{})

      try do
        fun.()
      after
        Process.delete(@data)
      end
    end
  end

  @doc "Keeps the compound of `entity`, which the caller has already."
  def known(entity, fields), do: Process.put(@data, Map.put(asked(), entity.uuid, fields))

  defp asked, do: Process.get(@data) || %{}

  @doc "The saved compound of an entity as a map of tags, empty for one that is gone."
  def data(%{kind: :known, data: fun, uuid: uuid}) when is_function(fun, 0) do
    with nil <- asked()[uuid] do
      fields = fun.()
      Process.put(@data, Map.put(asked(), uuid, fields))
      fields
    end
  end

  def data(%{kind: :known} = entity), do: Map.get(entity, :data) || %{}

  def data(%{uuid: uuid} = entity) do
    case asked() do
      %{^uuid => fields} ->
        fields

      others ->
        fields =
          case EntityData.read([entity]) do
            [{_, {:compound, fields}}] -> fields
            [] -> %{}
          end

        Process.put(@data, Map.put(others, uuid, fields))
        fields
    end
  end

  def type(%{kind: :known, type: type}), do: type
  def type(entity), do: Targets.type_of(entity)

  def position(%{x: x, y: y, z: z}), do: {x, y, z}

  @doc "The name `entity` has scores under."
  def score_name(context, target) do
    case entity(context, target) do
      nil -> nil
      %{kind: :known, name: name} when name != nil -> name
      %{kind: :known, uuid: uuid} when uuid != nil -> UUID.to_string(uuid)
      %{kind: :known} -> nil
      entity -> Targets.score_name(entity)
    end
  end

  @doc "The stacks in `slots` of `entity`, nil for an empty one, of those it has."
  def slots(%{kind: :known} = entity, slots) do
    held = Map.get(entity, :slots, %{})

    for slot <- slots do
      case held do
        %{^slot => stack} -> stack
        _ -> saved(data(entity), slot)
      end
    end
  end

  def slots(entity, slots), do: Slots.read({:entity, [entity]}, slots)

  @doc """
  `{number, stack}` of those of the slots `numbers` that a holder has: an entity, or
  the block entity with its items.
  """
  def held(context, "block_entity", numbers) do
    with {type, {:compound, _} = tag} <- context[:block_entity],
         size when size != nil <- @sizes[type] do
      items = saved_items(tag)
      for number <- numbers, number < size, do: {number, items[number]}
    else
      _ -> []
    end
  end

  def held(context, holder, numbers) do
    case entity(context, holder) do
      nil -> []
      %{kind: :known} = entity -> Enum.zip(numbers, slots(entity, numbers))
      entity -> Slots.held({:entity, [entity]}, numbers)
    end
  end

  defp saved_items({:compound, %{"Items" => {:list, _} = items}}) do
    for {:compound, %{"Slot" => slot} = item} <- NBT.items(items),
        {:ok, stack} <- [ItemData.stack({:compound, item})],
        into: %{},
        do: {NBT.to_integer(slot, 32), stack}
  end

  # A pot's and a jukebox's only one.
  defp saved_items({:compound, fields}) do
    with {:compound, _} = item <- fields["item"] || fields["RecordItem"],
         {:ok, stack} <- ItemData.stack(item),
         do: %{0 => stack},
         else: (_ -> %{})
  end

  defp saved(%{"equipment" => {:compound, worn}}, slot) when is_map_key(@equipment, slot) do
    with {:compound, _} = tag <- worn[@equipment[slot]],
         {:ok, stack} <- ItemData.stack(tag),
         do: stack,
         else: (_ -> nil)
  end

  defp saved(_fields, _slot), do: nil

  @doc "The highest level of `enchantment` in the slots of `entity` it works in."
  def enchantment_level(entity, enchantment) do
    if EntityTypes.living?(type(entity)) do
      slots = for slot <- EnchantmentEffects.slots(enchantment), do: @hands[slot]

      entity
      |> slots(slots)
      |> Enum.map(&level(&1, enchantment))
      |> Enum.max(fn -> 0 end)
    else
      0
    end
  end

  @doc "The level of `enchantment` on `stack` (`getItemEnchantmentLevel`)."
  def level(nil, _enchantment), do: 0

  def level(stack, enchantment),
    do: (ItemStack.component(stack, "minecraft:enchantments") || %{}) |> Map.get(enchantment, 0)

  @doc "`NbtProvider.get` of an entity or the block entity, or nil."
  def nbt(context, "block_entity") do
    with {_type, tag} <- context[:block_entity], do: tag
  end

  def nbt(context, target) do
    with %{} = entity <- entity(context, target), do: {:compound, data(entity)}
  end

  @doc """
  The components of an entity, the block entity or the tool, tags by name, or nil
  for one that is not there.
  """
  def components(context, "tool") do
    case context do
      %{tool: %ItemStack{} = stack} -> stack_components(stack)
      %{tool: nil} -> %{}
      _ -> nil
    end
  end

  def components(context, "block_entity") do
    with {type, tag} <- context[:block_entity], do: BlockData.components(type, tag)
  end

  def components(context, target) do
    with %{} = entity <- entity(context, target), do: entity_components(entity)
  end

  @doc "All components `stack` has, tags by name."
  def stack_components(stack) do
    for name <- ItemStack.supported_components(),
        ItemStack.has_component?(stack, name),
        value = ItemStack.component(stack, name),
        value != nil and value != :unknown,
        into: %{},
        do: {name, ItemData.component_tag(name, value)}
  end

  @doc "`Entity.get` of every component `entity` has, tags by name."
  def entity_components(entity) do
    "minecraft:" <> short = type(entity)
    fields = data(entity)

    own =
      for {component, tag} <- named(fields) ++ numbered(fields),
          own?(component, short),
          into: %{},
          do: {component, tag}

    # Of one in play its owner says them.
    said =
      for {"minecraft:" <> _ = name, value} <- Map.get(entity, :properties, %{}),
          into: %{},
          do: {name, {:string, value}}

    own
    |> Map.merge(said)
    |> put("minecraft:custom_name", fields["CustomName"])
    |> put("minecraft:custom_data", fields["data"] || {:compound, %{}})
    |> put("minecraft:villager/variant", villager(short, fields))
    |> put("minecraft:profile", if(short == "mannequin", do: fields["profile"]))
    |> put(
      "minecraft:potion_contents",
      if(short == "area_effect_cloud", do: fields["potion_contents"])
    )
  end

  defp put(components, _name, nil), do: components
  defp put(components, name, tag), do: Map.put(components, name, tag)

  defp named(fields), do: for({name, key} <- @named, tag = fields[key], do: {name, tag})

  defp numbered(fields) do
    for {name, {key, enum}} <- @numbered,
        tag = fields[key],
        id = NBT.to_integer(tag, 32),
        id = if(enum == "horse_variant", do: rem(max(id, 0), 256), else: id),
        {^id, value} <- names(enum),
        do: {name, {:string, value}}
  end

  # An axolotl's are among the buckets' facts.
  defp names("axolotl_variant"),
    do: with({:enum, names} <- ItemStack.codec("minecraft:axolotl/variant"), do: names)

  defp names(enum), do: ComponentTypes.enum(enum)

  defp own?("minecraft:" <> component, type) do
    case {component |> String.split("/") |> hd(), type} do
      {type, type} -> true
      {"llama", "trader_llama"} -> true
      _ -> false
    end
  end

  defp villager("villager", %{"VillagerData" => {:compound, %{"type" => type}}}), do: type
  defp villager(_type, _fields), do: nil

  @doc """
  The custom name of an entity or the block entity (`Nameable.getCustomName`):
  `{:ok, tag}`, nil for one without, or `:error` for one that takes no names.
  """
  def custom_name(context, "block_entity") do
    with {type, tag} <- context[:block_entity],
         true <- BlockData.named?(type) do
      {:ok, BlockData.components(type, tag)["minecraft:custom_name"]}
    else
      _ -> :error
    end
  end

  def custom_name(context, target) do
    case entity(context, target) do
      nil -> :error
      entity -> {:ok, data(entity)["CustomName"]}
    end
  end
end
