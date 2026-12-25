defmodule Valimc.Session.ChatWindow do
  @moduledoc """
  What one client has seen of signed chat (VMC-009), held by its connection, which
  sends the messages and reads the acknowledgements in one order.

  - `tracked` (`LastSeenMessagesValidator`): the client's last 20 places and the signed
    messages sent after them, by number from `first`. With every message or command of its
    own the client says how far its window moved and which of the 20 it saw; a signature
    covers those. Anything it cannot have seen ends the connection.
  - `cache` (`MessageSignatureCache`): the 128 signatures both sides know, so a message
    names them by place.
  - `sent`: how many messages it got.
  """
  alias Valimc.Protocol.SignedChat

  @window 20
  @cache 128
  # `MessageSignatureTracker`'s limit in `sendPlayerChatMessage`.
  @max_tracked 4096

  defstruct first: 0,
            next: @window,
            tracked: %{},
            last: nil,
            cache: [],
            sent: 0

  @doc "The packet of `outgoing` (`SignedChat.outgoing/2`) for this client: `{packet, window}`."
  def deliver(window, outgoing) do
    packet = SignedChat.encode(outgoing, window.sent, Enum.map(outgoing.seen, &place(window, &1)))
    window = %{window | sent: window.sent + 1}

    case outgoing.signature do
      nil ->
        {packet, window}

      signature ->
        cache = push(window.cache, outgoing.seen, signature)
        {packet, pending(%{window | cache: cache}, signature)}
    end
  end

  @doc "Whether the client has acknowledged too little of what it was sent."
  def overrun?(window), do: window.next - window.first > @max_tracked

  defp place(window, signature),
    do: Enum.find_index(window.cache, &(&1 == signature)) || signature

  defp pending(%{last: signature} = window, signature), do: window

  defp pending(window, signature) do
    %{
      window
      | tracked: Map.put(window.tracked, window.next, {signature, true}),
        next: window.next + 1,
        last: signature
    }
  end

  # The newest first; what moves on keeps its order behind it, and is not kept twice.
  defp push(cache, seen, signature) do
    new = Enum.uniq([signature | Enum.reverse(seen)])
    Enum.take(new ++ (cache -- new), @cache)
  end

  @doc "The client's window moved `offset` messages on."
  def advance(window, offset) do
    if offset >= 0 and offset <= window.next - window.first - @window do
      gone = Enum.to_list(window.first..(window.first + offset - 1)//1)
      {:ok, %{window | first: window.first + offset, tracked: Map.drop(window.tracked, gone)}}
    else
      :error
    end
  end

  @doc "A client's `update`: `{:ok, the signatures it says it saw, window}` or `:error`."
  def update(window, {offset, bits, checksum}) do
    with {:ok, window} <- advance(window, offset),
         true <- bits < Bitwise.bsl(1, @window),
         {:ok, tracked, seen} <- acknowledge(window, bits),
         true <- checksum in [0, SignedChat.checksum(seen)] do
      {:ok, seen, %{window | tracked: tracked}}
    else
      _ -> :error
    end
  end

  defp acknowledge(window, bits) do
    Enum.reduce_while(0..(@window - 1), {:ok, window.tracked, []}, fn i, {:ok, tracked, seen} ->
      number = window.first + i

      case {Bitwise.band(Bitwise.bsr(bits, i), 1), tracked[number]} do
        {1, nil} ->
          {:halt, :error}

        {1, {signature, _}} ->
          {:cont, {:ok, Map.put(tracked, number, {signature, false}), [signature | seen]}}

        # Seen before, and now said not to be.
        {0, {_, false}} ->
          {:halt, :error}

        {0, _} ->
          {:cont, {:ok, Map.delete(tracked, number), seen}}
      end
    end)
    |> case do
      {:ok, tracked, seen} -> {:ok, tracked, Enum.reverse(seen)}
      :error -> :error
    end
  end
end
