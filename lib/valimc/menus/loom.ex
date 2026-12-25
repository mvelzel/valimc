defmodule Valimc.Menus.Loom do
  @moduledoc """
  The loom's rules (VMC-051f1, `LoomMenu`), pure: which patterns a banner, a
  dye and a pattern item offer, which one stays chosen as the slots change,
  and the banner they make. The inputs are `{banner, dye, pattern item}`.

  A pattern is its registry name. `choice` is what the menu holds:
  `{index, patterns}`, the chosen one's place among those offered (-1 for
  none), as the client counts its buttons.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.{Data, ItemStack}

  @most 6
  @patterns "minecraft:banner_patterns"
  @provides "minecraft:provides_banner_patterns"
  tagged(dyes(tags), do: MapSet.new(ids(tags, "item", "loom_dyes")))
  tagged(items(tags), do: MapSet.new(ids(tags, "item", "loom_patterns")))
  @names List.to_tuple(Data.registries()["minecraft:banner_pattern"])
  tagged(patterns(tags),
    do:
      Map.new(Map.get(tags, "minecraft:banner_pattern", %{}), fn {tag, ids} ->
        {tag, Enum.map(ids, &elem(@names, &1))}
      end)
  )

  # `BannerItem`: the items that place a standing banner, and their colour.
  @banners for id <- 0..(Blocks.block_count() - 1),
               name = Blocks.name(id),
               Blocks.class(Blocks.default_state(name)) == "BannerBlock",
               into: %{},
               do:
                 {Valimc.Protocol.ItemTypes.id(name), String.replace_suffix(name, "_banner", "")}

  @doc "The colour of the banner item `stack` is, or nil."
  def banner(%ItemStack{item_id: item}), do: @banners[item]
  def banner(_), do: nil

  @doc "The pattern layers of `stack`, first to last."
  def layers(%ItemStack{} = stack), do: ItemStack.component(stack, @patterns) || []

  @doc "The most layers a loom adds to and a craft copies."
  def most, do: @most

  @doc "Whether `stack` may go in the menu's slot `slot` (0 the banner, 1 the dye, 2 a pattern item)."
  def may_place?(0, stack), do: banner(stack) != nil

  def may_place?(1, %{item_id: item} = stack),
    do: MapSet.member?(dyes(), item) and ItemStack.has_component?(stack, "minecraft:dye")

  def may_place?(2, %{item_id: item} = stack),
    do: MapSet.member?(items(), item) and ItemStack.has_component?(stack, @provides)

  @doc "The choice of a menu that has just opened."
  def fresh, do: {0, []}

  @doc """
  Whether a click that made the inputs `now` of `before` has vanilla look at
  them again: one changed, or one was clicked, with whatever.
  """
  def looks?(%{action: action, slot: slot}, before, now),
    do: now != before or (action == :pickup and slot in 0..2)

  @doc "`slotsChanged`: the choice once the inputs are `inputs`."
  def slots_changed({_, _}, {banner, dye, _}) when banner == nil or dye == nil, do: {-1, []}

  def slots_changed({index, before}, {banner, _dye, item}) do
    offered = offered(item)
    chosen = if index >= 0, do: Enum.at(before, index)

    index =
      cond do
        match?([_], offered) -> 0
        chosen == nil -> -1
        true -> Enum.find_index(offered, &(&1 == chosen)) || -1
      end

    if length(layers(banner)) >= @most, do: {-1, offered}, else: {index, offered}
  end

  defp offered(nil), do: Map.get(patterns(), "minecraft:no_item_required", [])

  defp offered(item) do
    case ItemStack.component(item, @provides) do
      {:tag, tag} -> Map.get(patterns(), tag, [])
      patterns when is_list(patterns) -> patterns
      nil -> []
    end
  end

  @doc """
  `clickMenuButton`: the choice with the pattern at `button` chosen, or `:error`
  for a button that is not there. The client has none for a banner that takes
  no more layers.
  """
  def choose({_, offered}, {banner, _, _}, button) do
    if button in 0..(length(offered) - 1)//1 and length(layers(banner)) < @most,
      do: {:ok, {button, offered}},
      else: :error
  end

  @doc "The banner the inputs make with the pattern chosen, or nil."
  def result({index, offered}, {%ItemStack{} = banner, %ItemStack{} = dye, _}) when index >= 0 do
    pattern = Enum.at(offered, index)
    colour = ItemStack.component(dye, "minecraft:dye")

    if pattern != nil and colour != nil do
      layers = layers(banner) ++ [%{"pattern" => pattern, "color" => colour}]

      %{
        banner
        | count: 1,
          components: Map.put(banner.components, @patterns, layers),
          removed: MapSet.delete(banner.removed, @patterns)
      }
    end
  end

  def result(_choice, _inputs), do: nil
end
