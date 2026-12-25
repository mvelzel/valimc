defmodule Valimc.Session.ChatChain do
  @moduledoc """
  A player's own signed chat (VMC-009), held by its session: the chat session its
  client opened with a key of Mojang's, and the chain its messages form
  (`SignedMessageChain`). Each one is signed over the number that follows the last;
  a gap, a wrong signature or an older time breaks the chain, and only another
  session with a new key mends it.
  """
  alias Valimc.Protocol.SignedChat

  # `session`: as the client sent it (`SignedChat.take_session/1`), `key`: its key decoded.
  defstruct session: nil, key: nil, index: 0, last: 0, broken: false

  @doc """
  The client's `session` of the player `uuid` (`handleChatSessionUpdate`):
  `{:ok, chain}`, `:same` for the key it has, `:unavailable` while Mojang's keys are,
  or `{:error, translation key}`, which ends the connection.
  """
  def open(chain, session, uuid) do
    key = SignedChat.rsa_key!(session.key)
    old = chain.session

    cond do
      old != nil and Map.delete(old, :id) == Map.delete(session, :id) ->
        :same

      old != nil and session.expires < old.expires ->
        {:error, "multiplayer.disconnect.expired_public_key"}

      SignedChat.services_keys() == nil ->
        :unavailable

      not SignedChat.certified?(session, uuid, SignedChat.services_keys()) ->
        {:error, "multiplayer.disconnect.invalid_public_key_signature"}

      true ->
        {:ok, %__MODULE__{session: session, key: key}}
    end
  end

  @doc """
  The message `content` of the player `uuid` with its `signature` (nil: none), as
  `{:ok, message, chain}`; or `{:error, translation key, chain}`: the player is told,
  and nothing is said (`SignedMessageChain.Decoder.unpack`).
  """
  def unpack(%{session: nil} = chain, uuid, _signature, body) do
    if SignedChat.enforced?(),
      do: {:error, "chat.disabled.missingProfileKey", chain},
      else: {:ok, SignedChat.unsigned(uuid, body.content), chain}
  end

  def unpack(chain, uuid, signature, body) do
    message = %SignedChat{
      sender: uuid,
      session: chain.session.id,
      index: chain.index,
      signature: signature,
      content: body.content,
      time: body.time,
      salt: body.salt,
      seen: body.seen
    }

    cond do
      signature == nil ->
        {:error, "chat.disabled.missingProfileKey", chain}

      chain.session.expires < System.os_time(:millisecond) ->
        {:error, "chat.disabled.expiredProfileKey", chain}

      chain.broken ->
        {:error, "chat.disabled.chain_broken", chain}

      message.time < chain.last ->
        {:error, "chat.disabled.out_of_order_chat", broken(chain)}

      not SignedChat.signed?(message, chain.key) ->
        {:error, "chat.disabled.invalid_signature", broken(chain)}

      true ->
        {:ok, message, %{chain | index: chain.index + 1, last: message.time}}
    end
  end

  @doc "`chain` with nothing that can follow (`setChainBroken`)."
  def broken(chain), do: %{chain | broken: true}
end
