defmodule Valimc.Blocks.Holders do
  @moduledoc """
  Item holders (VMC-032c6): blocks whose block entity holds items outside a
  chest menu, each an owned entry (`Valimc.World.Containers`)
  `%{kind, slots, ...}` with its kind's own fields beside the slots:

  - `:decorated_pot`: one slot and `sides`, the pot's four sides
    (`Valimc.Blocks.DecoratedPot`);
  - `:jukebox`: one slot and `song`, the song it plays
    (`Valimc.Blocks.Jukebox`);
  - `:chiseled_bookshelf`: six slots and `last`, the slot last changed
    (`Valimc.Blocks.ChiseledBookshelf`);
  - `:shelf`: three slots and `align`, whether its items sit at the bottom
    (`Valimc.Blocks.Shelf`);
  - `:lectern`: one slot and `page`, the page its book is open at
    (`Valimc.Blocks.Lectern`); hoppers do not reach it.

  Hoppers (but a lectern's), comparators and the spill on breaking reach
  the slots as any container's.
  """
  alias Valimc.Blocks.DecoratedPot

  @sizes %{decorated_pot: 1, jukebox: 1, chiseled_bookshelf: 6, shelf: 3, lectern: 1}
  @ids %{decorated_pot: 0, jukebox: 1, chiseled_bookshelf: 2, shelf: 3, lectern: 4}
  @kinds Map.new(@ids, fn {kind, id} -> {id, kind} end)

  @doc "The holder kinds and their slot counts."
  def sizes, do: @sizes

  @doc "A holder kind's id in the container format, and back."
  def id(kind), do: Map.fetch!(@ids, kind)
  def kind_of(id), do: Map.fetch!(@kinds, id)

  @doc "The holder kind of a block state, or nil."
  def kind(state) do
    kind = Valimc.Blocks.block_entity(state)
    if is_map_key(@sizes, kind), do: kind
  end

  @doc "Whether an entry is a holder's."
  def holder?(%{kind: kind, slots: _}), do: is_map_key(@sizes, kind)
  def holder?(_), do: false

  @doc "An empty holder entry of `kind`, without its revision."
  def new(:decorated_pot),
    do: %{kind: :decorated_pot, slots: {nil}, sides: DecoratedPot.no_sides()}

  def new(:jukebox), do: %{kind: :jukebox, slots: {nil}, song: nil}

  def new(:chiseled_bookshelf),
    do: %{kind: :chiseled_bookshelf, slots: Tuple.duplicate(nil, 6), last: -1}

  def new(:shelf), do: %{kind: :shelf, slots: {nil, nil, nil}, align: false}
  def new(:lectern), do: %{kind: :lectern, slots: {nil}, page: 0}

  @doc "The fields a kind keeps beside its slots, in the order they are stored."
  def fields(:decorated_pot), do: [:sides]
  def fields(:jukebox), do: [:song]
  def fields(:chiseled_bookshelf), do: [:last]
  def fields(:shelf), do: [:align]
  def fields(:lectern), do: [:page]

  @doc "Whether an entry's own fields are valid."
  def valid?(%{kind: :decorated_pot, slots: {_}, sides: sides} = entry)
      when map_size(entry) in 3..5,
      do: DecoratedPot.valid_sides?(sides)

  def valid?(%{kind: :jukebox, slots: {_}, song: song} = entry) when map_size(entry) in 3..5 do
    case song do
      nil ->
        true

      {id, ticks} ->
        is_integer(id) and id in 0..(Valimc.Blocks.Jukebox.count() - 1) and is_integer(ticks) and
          ticks in 0..9_223_372_036_854_775_807
    end
  end

  def valid?(%{kind: :chiseled_bookshelf, slots: slots, last: last} = entry)
      when map_size(entry) in 3..5 and tuple_size(slots) == 6,
      do: last in -1..5 and Enum.all?(Tuple.to_list(slots), &(&1 == nil or &1.count == 1))

  def valid?(%{kind: :shelf, slots: slots, align: align} = entry)
      when map_size(entry) in 3..5 and tuple_size(slots) == 3,
      do: is_boolean(align) and Enum.all?(Tuple.to_list(slots), &Valimc.Blocks.Shelf.fits?/1)

  # A lectern's page lies within its book's (`Mth.clamp`, -1 for no pages).
  def valid?(%{kind: :lectern, slots: {book}, page: page} = entry)
      when map_size(entry) in 3..5 and is_integer(page) do
    case book do
      nil ->
        page == 0

      # `setBook` opens it at 0 whatever its pages.
      %{count: 1} ->
        page == 0 or page == Valimc.Blocks.Lectern.clamp(page, Valimc.Blocks.Lectern.pages(book))

      _ ->
        false
    end
  end

  def valid?(_), do: false
end
