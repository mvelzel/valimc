defmodule Valimc.Blocks.Lectern do
  @moduledoc """
  Lecterns (`LecternBlock`, `LecternBlockEntity`, `LecternMenu`, VMC-032c6c):
  an owned holder entry (`Valimc.Blocks.Holders`) of one book slot and the
  `page` it is open at.

  - A use with a book (`#minecraft:lectern_books`) on a lectern without one
    puts one on it (`has_book`, `item.book.put`); a main-hand use of a
    lectern with a book opens the `lectern` menu at its page. Any other
    main-hand use with an item consumes the click.
  - The menu's buttons turn the page (1 back, 2 on, 100 and up to a page)
    within the book's pages, `Mth.clamp` as vanilla calls it; a turned page
    pulses the lectern (`powered` for two ticks, level event 1043, the rules'
    `{:page, position}`). Button 3 takes the book when the player may build.
  - A comparator reads the page's progress through the book; hoppers do not
    reach it (its block entity is no container). Breaking it drops the book
    above its front half (`preRemoveSideEffects`).
  """
  use Valimc.Blocks.Behaviour
  use Valimc.Data.Tags
  alias Valimc.Data.{Blocks, Float32}
  alias Valimc.Protocol.ItemStack

  @states Blocks.states("lectern")
  tagged(books(tags), do: MapSet.new(ids(tags, "item", "lectern_books")))
  @steps %{"north" => {0, -1}, "south" => {0, 1}, "west" => {-1, 0}, "east" => {1, 0}}

  @impl true
  def block_entity(state) when state in @states, do: :lectern
  def block_entity(_state), do: nil

  @doc "Whether a block state is a lectern."
  def lectern?(state), do: is_integer(state) and state in @states

  @doc "Whether the state shows a book."
  def has_book?(state), do: property(state, "has_book") == "true"

  @doc "Whether a stack goes on a lectern."
  def book?(%ItemStack{item_id: id}), do: MapSet.member?(books(), id)
  def book?(_), do: false

  @doc """
  `LecternBlockEntity.hasBook`: the book holds writable or written content
  (an item without either sits on the lectern but opens no menu).
  """
  def readable?(nil), do: false

  def readable?(%ItemStack{} = book),
    do:
      ItemStack.has_component?(book, "minecraft:writable_book_content") or
        ItemStack.has_component?(book, "minecraft:written_book_content")

  @doc "`getPageCount`: the written content's pages, else the writable content's."
  def pages(nil), do: 0

  def pages(%ItemStack{} = book) do
    case ItemStack.component(book, "minecraft:written_book_content") do
      %{"pages" => pages} when is_list(pages) ->
        length(pages)

      _ ->
        case ItemStack.component(book, "minecraft:writable_book_content") do
          %{"pages" => pages} when is_list(pages) -> length(pages)
          _ -> 0
        end
    end
  end

  @doc """
  A use (`useItemOn`, then `useWithoutItem` for the main hand): `:open` the
  menu, `:place` the held book, `:consume` the click or `:pass`.
  """
  def use(state, held, hand) do
    cond do
      has_book?(state) -> if hand == :main, do: :open, else: :pass
      book?(held) -> :place
      hand == :main and held != nil -> :consume
      true -> :pass
    end
  end

  @doc """
  A page button (`LecternMenu.clickMenuButton`) on a book of `count` pages
  open at `page`: the page it asks for, clamped (`setPage`), `:take` or
  `:invalid`.
  """
  def button(button, page, count) when is_integer(button) do
    cond do
      button >= 100 -> {:page, clamp(button - 100, count)}
      button == 1 -> {:page, clamp(page - 1, count)}
      button == 2 -> {:page, clamp(page + 1, count)}
      button == 3 -> :take
      true -> :invalid
    end
  end

  def button(_button, _page, _count), do: :invalid

  @doc "`Mth.clamp(page, 0, count - 1)`: -1 for a book without pages."
  def clamp(page, count), do: min(max(page, 0), count - 1)

  @doc "`getRedstoneSignal`: the page's progress through the book, plus one with a book."
  def signal(book, page) do
    count = pages(book)

    progress =
      if count > 1,
        do: Float32.round(page / Float32.round(count - 1.0)),
        else: 1.0

    floor(Float32.round(progress * 14.0)) + if(readable?(book), do: 1, else: 0)
  end

  @doc "The state with `has_book` set and not powered (`resetBookState`)."
  def with_book(state, book) when is_boolean(book) do
    properties =
      state
      |> Blocks.properties()
      |> Map.new()
      |> Map.merge(%{"has_book" => to_string(book), "powered" => "false"})

    Blocks.state("lectern", properties)
  end

  @doc """
  Where a broken lectern's book drops (`preRemoveSideEffects`): a quarter
  block towards its front, on top.
  """
  def drop_at({x, y, z}, state) do
    {dx, dz} = Map.fetch!(@steps, property(state, "facing"))
    {x + 0.5 + Float32.round(0.25 * dx), y + 1.0, z + 0.5 + Float32.round(0.25 * dz)}
  end

  defp property(state, name), do: state |> Blocks.properties() |> List.keyfind(name, 0) |> elem(1)
end
