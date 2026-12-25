defmodule Valimc.Blocks.ChiseledBookshelf do
  @moduledoc """
  Chiseled bookshelves (`ChiseledBookShelfBlock`, `ChiseledBookShelfBlockEntity`,
  VMC-032c6b): an owned holder entry (`Valimc.Blocks.Holders`) of six book
  slots and `last`, the last slot a book went into or out of (-1 before
  any).

  - A click on the front face picks a slot, two rows of three
    (`Valimc.Blocks.SlotHit`). A use with a book (`#minecraft:bookshelf_books`)
    puts one in an empty slot; any other use from the main hand takes the
    slot's book (`useWithoutItem`), and an empty slot consumes the click.
  - Each change sets `slot_N_occupied` from the slots, plays
    `block.chiseled_bookshelf.insert` or `pickup` (their `enchanted`
    variants for an enchanted book), and moves `last`.
  - A comparator reads `last + 1`; hoppers put books in empty slots and
    take them out; breaking spills them.
  """
  use Valimc.Blocks.Behaviour
  use Valimc.Data.Tags
  alias Valimc.Blocks.SlotHit
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.{Data, ItemStack}

  @states Blocks.states("chiseled_bookshelf")
  tagged(books(tags), do: MapSet.new(ids(tags, "item", "bookshelf_books")))
  @enchanted Data.item("enchanted_book")

  @impl true
  def block_entity(state) when state in @states, do: :chiseled_bookshelf
  def block_entity(_state), do: nil

  @doc "Whether a block state is a chiseled bookshelf."
  def bookshelf?(state), do: is_integer(state) and state in @states

  @doc "Whether a stack goes on a chiseled bookshelf (`acceptsItemType`)."
  def book?(%ItemStack{item_id: id}), do: MapSet.member?(books(), id)
  def book?(_), do: false

  @doc "The slot a click on `face` at `cursor` hits, or nil."
  def hit(state, face, cursor), do: SlotHit.slot(face, cursor, property(state, "facing"), 2, 3)

  @doc "Whether the state shows `slot` occupied."
  def occupied?(state, slot), do: property(state, "slot_#{slot}_occupied") == "true"

  @doc "The state showing `slots` (`updateState`)."
  def with_slots(state, slots) do
    properties =
      for {stack, slot} <- slots |> Tuple.to_list() |> Enum.with_index(),
          into: Map.new(Blocks.properties(state)),
          do: {"slot_#{slot}_occupied", to_string(stack != nil)}

    Blocks.state("chiseled_bookshelf", properties)
  end

  @doc """
  A use of a bookshelf in `state` hitting `slot` (nil off the front) with
  `held` from `hand`, as `useItemOn` then `useWithoutItem` decide:
  `{:insert, book}` (one of the held stack), `:take`, `:consume` (an empty
  slot clicked without a book) or `:pass`.
  """
  def use(_state, nil, _held, _hand), do: :pass

  def use(state, slot, held, hand) do
    cond do
      book?(held) and not occupied?(state, slot) -> {:insert, %{held | count: 1}}
      hand != :main -> :pass
      occupied?(state, slot) -> :take
      true -> :consume
    end
  end

  @doc "The sound of a book going in (`:insert`) or out (`:pickup`)."
  def sound(:insert, book), do: name("insert", book)
  def sound(:pickup, book), do: name("pickup", book)

  defp name(action, %ItemStack{item_id: @enchanted}),
    do: "minecraft:block.chiseled_bookshelf.#{action}.enchanted"

  defp name(action, _book), do: "minecraft:block.chiseled_bookshelf.#{action}"

  @doc "A comparator's reading (`getLastInteractedSlot() + 1`)."
  def signal(last), do: last + 1

  defp property(state, name) do
    case List.keyfind(Blocks.properties(state), name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end
end
