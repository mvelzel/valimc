defmodule Valimc.Protocol.Books do
  @moduledoc """
  The two books' contents (`WritableBookContent`, `WrittenBookContent`,
  VMC-051b) as pure changes of a stack: written, signed and resolved.
  """
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.Text.Codec

  @writable "minecraft:writable_book_content"
  @written "minecraft:written_book_content"
  # `WrittenBookContent.PAGE_LENGTH`, of a page as JSON.
  @page_length 32_767

  @doc "Whether the stack can be written in."
  def writable?(nil), do: false
  def writable?(%ItemStack{} = stack), do: ItemStack.has_component?(stack, @writable)

  @doc "Whether the stack is a signed book."
  def written?(nil), do: false
  def written?(%ItemStack{} = stack), do: ItemStack.has_component?(stack, @written)

  @doc "`updateBookContents`: the book with `pages` instead of its own."
  def write(%ItemStack{} = stack, pages),
    do: put(stack, @writable, %{"pages" => Enum.map(pages, &pass_through/1)})

  @doc "`signBook`: the written book it becomes, by `author`."
  def sign(%ItemStack{} = stack, title, author, pages) do
    content = %{
      "title" => pass_through(title),
      "author" => author,
      "generation" => 0,
      "pages" => for(page <- pages, do: pass_through({:string, page})),
      "resolved" => true
    }

    put(
      %{
        stack
        | item_id: ItemTypes.id("written_book"),
          components: Map.delete(stack.components, @writable),
          removed: MapSet.delete(stack.removed, @writable)
      },
      @written,
      content
    )
  end

  @doc "The content of a written book, or nil."
  def content(nil), do: nil

  def content(%ItemStack{} = stack) do
    if written?(stack), do: ItemStack.component(stack, @written)
  end

  @doc "Whether opening the book resolves its text first."
  def unresolved?(stack), do: match?(%{"resolved" => false}, content(stack))

  @doc """
  `WrittenBookContent.resolveForItem`: the book with each page through
  `resolve` (a decoded text to a decoded text; a page it fails for stays). When
  a page grows past its limit the whole book keeps its text.
  """
  def resolve(%ItemStack{} = stack, resolve) do
    %{"pages" => pages} = content = content(stack)

    resolved =
      Enum.reduce_while(pages, [], fn %{"raw" => raw, "filtered" => filtered}, acc ->
        with {:ok, raw} <- page(raw, resolve),
             {:ok, filtered} <- if(filtered, do: page(filtered, resolve), else: {:ok, nil}),
             do: {:cont, [%{"raw" => raw, "filtered" => filtered} | acc]},
             else: (:too_long -> {:halt, nil})
      end)

    pages = if resolved, do: Enum.reverse(resolved), else: pages
    put(stack, @written, %{content | "pages" => pages, "resolved" => true})
  end

  @doc "`WrittenBookContent.craftCopy` on `stack`: a copy of a copy, one further on."
  def copied(%ItemStack{} = stack) do
    content = content(stack)
    put(stack, @written, %{content | "generation" => content["generation"] + 1})
  end

  defp page(text, resolve) do
    with {:ok, decoded} <- Codec.decode(text),
         {:ok, resolved} <- resolve.(decoded),
         {:ok, resolved} <- Codec.canonical(resolved),
         :ok <- if(Codec.valid?(resolved), do: :ok, else: :error) do
      if Codec.json_length(resolved) > @page_length, do: :too_long, else: {:ok, resolved}
    else
      _ -> {:ok, text}
    end
  end

  # `ItemStack.set`: a value that is the item's own leaves no patch.
  defp put(stack, name, value) do
    ItemStack.normalize(%{
      stack
      | components: Map.put(stack.components, name, value),
        removed: MapSet.delete(stack.removed, name)
    })
  end

  defp pass_through(value), do: %{"raw" => value, "filtered" => nil}
end
