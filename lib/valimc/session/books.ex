defmodule Valimc.Session.Books do
  @moduledoc """
  Resolves a written book's text (`WrittenBookContent.resolveForItem`,
  VMC-051b) when a player first opens it or puts it on a lectern: selectors,
  scores and what they nest in become plain text, once.
  """
  alias Valimc.Commands.{ComponentResolver, Source}
  alias Valimc.Data.Grid
  alias Valimc.Menus.Inventory
  alias Valimc.Player
  alias Valimc.Protocol.Books
  alias Valimc.Text.Error
  alias Valimc.World
  alias Valimc.World.Region

  @doc "The book in `hand`, resolved as the player, then opened."
  def open(state, hand) do
    book = Inventory.held(state.inventory, hand)

    cond do
      Books.unresolved?(book) ->
        state
        |> Player.Books.replace(
          Player.Books.hand_slot(state, hand),
          resolve(book, Source.player(state))
        )
        |> Player.Books.open(hand)

      Books.written?(book) ->
        Player.Books.open(state, hand)

      true ->
        state
    end
  end

  @doc """
  The `book` the player put on the lectern at `position`, resolved with a game
  master's permissions there (`LecternBlockEntity.createCommandSourceStack`).
  The owner takes it while that book is still on it.
  """
  def lectern(state, {x, y, z} = position, book) do
    source = %{
      Source.player(state)
      | level: 2,
        position: {x + 0.5, y + 0.5, z + 0.5},
        rotation: {0.0, 0.0},
        silent: true
    }

    section = Grid.section(state.player.dimension, Grid.chunk_key(x, z))

    with {:ok, owner} <- World.existing_owner(section),
         do: Region.lectern_book(owner, position, book, resolve(book, source))

    state
  end

  defp resolve(book, source) do
    Books.resolve(book, fn text ->
      Error.catching(fn -> ComponentResolver.resolve(text, source) end)
    end)
  end
end
