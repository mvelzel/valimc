defmodule Valimc.Blocks.DecoratedPot do
  @moduledoc """
  Decorated pots (`DecoratedPotBlock`, `DecoratedPotBlockEntity`, VMC-032c6a):
  an owned holder entry (`Valimc.Blocks.Holders`) of one stack and the pot's
  four sides (`PotDecorations`: back, left, right and front, each an item
  template or none).

  - `useItemOn` adds one of the held stack when the pot is empty or holds
    the same item and components below its stack size; it wobbles the pot
    (block event 1, `POSITIVE`), plays `block.decorated_pot.insert` at a
    pitch that rises with the stack's fullness and shows seven dust plumes.
  - Any other use (`useWithoutItem`, reached from the main hand) wobbles it
    `NEGATIVE` and plays `insert_fail`.
  - The pot keeps what it holds and its sides through placement (the item's
    `minecraft:container` and `minecraft:pot_decorations`) and breaking: the
    stack spills (`Containers.dropContents`), an intact pot drops with its
    sides and a cracked one drops them as sherds.
  - Its update tag (`saveCustomOnly`) carries `sherds` and `item`, which the
    client renders.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.{Blocks, Float32}
  alias Valimc.Protocol.{ItemData, ItemStack}

  @states Blocks.states("decorated_pot")
  @item Valimc.Protocol.Data.item("decorated_pot")
  @decorations "minecraft:pot_decorations"
  @container "minecraft:container"
  # `PotDecorations`' fields in codec order.
  @sides ~w(back left right front)
  # `WobbleStyle` ordinals.
  @positive 0
  @negative 1

  @impl true
  def block_entity(state) when state in @states, do: :decorated_pot
  def block_entity(_state), do: nil

  @doc "Whether a block state is a decorated pot."
  def pot?(state), do: is_integer(state) and state in @states

  @doc """
  Whether a decorated pot stack with components can be placed: its sides,
  contents and name are all a placed pot reads (`applyImplicitComponents`).
  """
  def placeable_stack?(%ItemStack{item_id: id, components: components, removed: removed} = stack) do
    id == @item and MapSet.size(removed) == 0 and
      Map.keys(components) -- [@decorations, @container, "minecraft:custom_name"] == [] and
      valid_sides?(sides(stack)) and (item(stack) == nil or is_struct(item(stack), ItemStack))
  end

  def placeable_stack?(_), do: false

  @doc "Whether a pot state is cracked."
  def cracked?(state), do: pot?(state) and property(state, "cracked") == "true"

  @doc "The pot state with `cracked` set (`playerWillDestroy`, `onProjectileHit`)."
  def with_cracked(state) do
    Blocks.state(
      "decorated_pot",
      state |> Blocks.properties() |> Map.new() |> Map.put("cracked", "true")
    )
  end

  @doc "A pot's sides when nothing set them (`PotDecorations.EMPTY`)."
  def no_sides, do: {nil, nil, nil, nil}

  @doc """
  The sides a pot placed from `stack` takes (`applyImplicitComponents`):
  `{back, left, right, front}` item templates, nil where absent.
  """
  def sides(%ItemStack{} = stack) do
    case ItemStack.component(stack, @decorations) do
      %{} = sides -> @sides |> Enum.map(&template(sides[&1])) |> List.to_tuple()
      _ -> no_sides()
    end
  end

  @doc "The stack a pot placed from `stack` holds (`ItemContainerContents.copyOne`), or nil."
  def item(%ItemStack{} = stack) do
    case ItemStack.component(stack, @container) do
      [%ItemStack{} = first | _] -> first
      _ -> nil
    end
  end

  defp template(%ItemStack{} = stack), do: stack
  defp template(_), do: nil

  @doc "Whether `sides` is a valid 4-tuple of item templates or nil."
  def valid_sides?({_, _, _, _} = sides),
    do: Enum.all?(Tuple.to_list(sides), &(is_nil(&1) or is_struct(&1, ItemStack)))

  def valid_sides?(_), do: false

  @doc """
  The pot item a broken pot drops (`copy_components` of
  `minecraft:pot_decorations`): its sides as the component, all four bricks
  being the item's default.
  """
  def drop_item(%ItemStack{} = stack, sides) do
    value =
      @sides
      |> Enum.zip(Tuple.to_list(sides))
      |> Enum.reject(fn {_, side} -> side == nil end)
      |> Map.new()

    ItemStack.normalize(%{stack | components: Map.put(stack.components, @decorations, value)})
  end

  @doc """
  The sherds a cracked pot drops (`getDrops`' dynamic `minecraft:sherds`):
  its left, back, front and right sides, those it has.
  """
  def sherds({back, left, right, front}),
    do: for(side <- [left, back, front, right], side != nil, do: ItemStack.normalize(side))

  @doc """
  A use of a pot holding `item` with `held` (nil for an empty hand) from
  `hand`, as `useItemOn` and then `useWithoutItem` decide:

  - `{:insert, next, pitch}`: the held stack goes in one item; `next` is
    what the pot holds then and `pitch` the insert sound's;
  - `:fail`: the main hand's empty-handed use (`insert_fail`);
  - `:pass`: an off-hand use that inserts nothing, which goes on to the
    item.
  """
  def use(item, held, hand) do
    cond do
      held != nil and
          (item == nil or
             (ItemStack.same_item?(item, held) and item.count < ItemStack.max_stack_size(item))) ->
        next = if item == nil, do: %{held | count: 1}, else: %{item | count: item.count + 1}
        fullness = Float32.round(next.count / ItemStack.max_stack_size(next))
        {:insert, next, Float32.round(0.7 + Float32.round(0.5 * fullness))}

      hand == :main ->
        :fail

      true ->
        :pass
    end
  end

  @doc "The wobble's block event data: `POSITIVE` for an insert, `NEGATIVE` for a fail."
  def wobble(:insert), do: @positive
  def wobble(:fail), do: @negative

  @doc """
  The pot's update tag (`saveCustomOnly`): `sherds` unless it has no sides,
  `item` unless empty, as a compound; nil when both are absent (vanilla
  sends an empty tag as none).
  """
  def update_tag(item, sides) do
    fields =
      %{}
      |> then(fn fields ->
        if sides == no_sides(),
          do: fields,
          else: Map.put(fields, "sherds", sides_tag(sides))
      end)
      |> then(fn fields ->
        if item == nil, do: fields, else: Map.put(fields, "item", ItemData.tag(item))
      end)

    if map_size(fields) == 0, do: nil, else: {:compound, fields}
  end

  defp sides_tag(sides) do
    fields =
      for {name, side} <- Enum.zip(@sides, Tuple.to_list(sides)),
          side != nil,
          into: %{},
          do: {name, ItemData.template_tag(side)}

    {:compound, fields}
  end

  defp property(state, name), do: state |> Blocks.properties() |> List.keyfind(name, 0) |> elem(1)
end
