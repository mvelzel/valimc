defmodule Valimc.Player.Books do
  @moduledoc """
  A player's books (VMC-051b): writing in one and signing it (`edit_book`),
  and opening the one in a hand. A book whose text is not resolved yet is
  first resolved by the session, which can run selectors
  (`Valimc.Session.Books`).
  """
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{CreativeInventory, ItemUse}
  alias Valimc.Protocol.{Books, ItemTypes, Packets}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @books [ItemTypes.id("writable_book"), ItemTypes.id("written_book")]

  @doc "Whether using the stack opens it."
  def handles?(%{item_id: id}), do: id in @books
  def handles?(_), do: false

  @doc """
  `openItemGui`: the client shows the written book in the hand. A book and
  quill's screen is the client's own.
  """
  def use(state, hand) do
    book = Inventory.held(state.inventory, hand)
    state = Valimc.Player.Swing.item(state, hand, book)

    cond do
      Books.unresolved?(book) -> request(state, {:resolve_book, hand})
      Books.written?(book) -> open(state, hand)
      true -> state
    end
  end

  def open(state, hand) do
    send_packets(state, [Packets.open_book(hand)])
    state
  end

  @doc "A lectern at `position` took `book`: its text is resolved there."
  def on_lectern(state, position, book) do
    if Books.unresolved?(book),
      do: request(state, {:resolve_lectern_book, position, %{book | count: 1}}),
      else: state
  end

  @doc "The player's `edit_book`: a hotbar slot or the off hand, holding a book to write in."
  def edit(state, %{slot: slot, pages: pages, title: title}) do
    with slot when slot != nil <- menu_slot(slot),
         stack = Inventory.get(state.inventory, slot),
         true <- Books.writable?(stack) do
      book =
        if title,
          do: Books.sign(stack, title, state.player.name, pages),
          else: Books.write(stack, pages)

      replace(state, slot, book)
    else
      _ -> state
    end
  end

  @doc """
  Slot `slot` with `stack`, shown to the client. An inventory past its byte
  budget keeps the old one, which the client is shown again.
  """
  def replace(state, slot, stack) do
    state =
      case Inventory.replace(state.inventory, slot, stack) do
        {:ok, inventory} -> %{state | inventory: inventory}
        {:error, _} -> state
      end

    state |> CreativeInventory.resync_inventory(drag: :keep) |> ItemUse.publish_equipment()
  end

  @doc "The menu slot of a hand."
  def hand_slot(state, :main), do: 36 + state.inventory.selected
  def hand_slot(_state, :off), do: 45

  defp menu_slot(slot) when slot in 0..8, do: 36 + slot
  defp menu_slot(40), do: 45
  defp menu_slot(_), do: nil

  defp request(state, message) do
    send(self(), {:player, state.player.uuid, message})
    state
  end
end
