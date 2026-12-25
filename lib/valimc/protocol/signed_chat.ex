defmodule Valimc.Protocol.SignedChat do
  @moduledoc """
  Signed chat on the wire (VMC-009): the packets of a client's chat session and its
  messages, what a signature covers (`PlayerChatMessage.updateSignature`), and the
  message each receiver gets.

  Who holds what: the sender's session its key and chain (`Valimc.Session.ChatChain`),
  each connection what its client has seen (`Valimc.Session.ChatWindow`).
  """
  alias Valimc.Protocol.{Data, Packets, Wire}
  alias Valimc.Text

  @nil_uuid <<0::128>>
  # `ProfilePublicKey.Data` and `ByteBufCodecs.PUBLIC_KEY`.
  @max_key 512
  @max_key_signature 4096
  @max_arguments 8
  @keys {__MODULE__, :services_keys}

  # `PlayerChatMessage`: the link (`sender`, `session`, `index`), the body
  # (`content`, `time` in milliseconds, `salt`, the signatures `seen`) and what
  # the server made of the text where that differs (`unsigned`, a component).
  defstruct [
    :sender,
    :signature,
    :content,
    session: @nil_uuid,
    index: 0,
    time: 0,
    salt: 0,
    seen: [],
    unsigned: nil
  ]

  @doc "`PlayerChatMessage.unsigned`."
  def unsigned(sender, content),
    do: %__MODULE__{sender: sender, content: content, time: System.os_time(:millisecond)}

  # ---- keys ----

  @doc "Mojang's keys for chat keys, or nil while there are none."
  def services_keys, do: :persistent_term.get(@keys, nil)

  @doc "Take Mojang's `keys` (nil: none)."
  def put_services_keys(keys), do: :persistent_term.put(@keys, keys)

  @doc "Whether players must sign their chat (`DedicatedServer.enforceSecureProfile`)."
  def enforced? do
    Valimc.config(:enforce_secure_profile) and Valimc.config(:online_mode) and
      services_keys() != nil
  end

  @doc "The RSA key of a `SubjectPublicKeyInfo`; raises on anything else."
  def rsa_key!(der) do
    {:RSAPublicKey, _, _} =
      :public_key.pem_entry_decode({:SubjectPublicKeyInfo, der, :not_encrypted})
  end

  # ---- from the client ----

  @doc "A `chat_session_update`: the session's id and its key, as `%{id, expires, key, signature}`."
  def take_session(<<id::binary-size(16), expires::signed-64, rest::binary>>) do
    {key, rest} = take_bytes(rest, @max_key)
    {signature, <<>>} = take_bytes(rest, @max_key_signature)
    %{id: id, expires: expires, key: key, signature: signature}
  end

  @doc "Whether one of `keys` signed the chat key of `session` for the player `uuid`."
  def certified?(session, uuid, keys) do
    payload = [uuid, <<session.expires::signed-64>>, session.key]
    Enum.any?(keys, &verify?(payload, :sha, session.signature, &1))
  end

  @doc "A `chat` packet: `{%{content, time, salt, signature}, update}`."
  def take_chat(payload) do
    {content, <<time::signed-64, salt::signed-64, rest::binary>>} = Wire.take_string(payload, 256)

    {signature, rest} =
      case rest do
        <<0, rest::binary>> -> {nil, rest}
        <<_, signature::binary-size(256), rest::binary>> -> {signature, rest}
      end

    {%{content: content, time: time, salt: salt, signature: signature}, take_update(rest)}
  end

  @doc "A `chat_command_signed`: `{%{command, time, salt, signatures}, update}`."
  def take_command(payload) do
    {command, <<time::signed-64, salt::signed-64, rest::binary>>} =
      Wire.take_string(payload, 32_767)

    {count, rest} = Wire.take_varint(rest)
    true = count in 0..@max_arguments

    {signatures, rest} =
      Enum.map_reduce(1..count//1, rest, fn _, rest ->
        {name, <<signature::binary-size(256), rest::binary>>} = Wire.take_string(rest, 16)
        {{name, signature}, rest}
      end)

    {%{command: command, time: time, salt: salt, signatures: signatures}, take_update(rest)}
  end

  @doc "A `chat_ack`: how many messages the client's window moved on."
  def take_ack(payload) do
    {offset, <<>>} = Wire.take_varint(payload)
    offset
  end

  # `LastSeenMessages.Update`: `{offset, one bit per place of the window, checksum}`.
  defp take_update(payload) do
    {offset, <<seen::binary-size(3), checksum>>} = Wire.take_varint(payload)
    <<bits::little-24>> = seen
    {offset, bits, checksum}
  end

  defp take_bytes(payload, max) do
    {size, rest} = Wire.take_varint(payload)
    true = size in 0..max
    <<bytes::binary-size(^size), rest::binary>> = rest
    {bytes, rest}
  end

  # ---- signatures ----

  @doc "Whether `key` signed `message`."
  def signed?(message, key), do: verify?(covered(message), :sha256, message.signature, key)

  defp covered(message) do
    [
      <<1::32>>,
      message.sender,
      message.session,
      <<message.index::32, message.salt::signed-64>>,
      <<Integer.floor_div(message.time, 1000)::signed-64, byte_size(message.content)::32>>,
      message.content,
      <<length(message.seen)::32>>,
      message.seen
    ]
  end

  defp verify?(payload, digest, signature, key) do
    :public_key.verify(IO.iodata_to_binary(payload), digest, signature, key)
  rescue
    _ -> false
  end

  @doc "`LastSeenMessages.computeChecksum`: Java's hash of the signatures' hashes, never 0."
  def checksum(signatures) do
    sum = Enum.reduce(signatures, 1, &rem(31 * &2 + hash(&1), 0x100000000))

    case Bitwise.band(sum, 0xFF),
      do: (
        0 -> 1
        byte -> byte
      )
  end

  defp hash(bytes),
    do:
      for(<<byte::signed-8 <- bytes>>,
        reduce: 1,
        do: (acc -> Integer.mod(31 * acc + byte, 0x100000000))
      )

  # ---- to the clients ----

  @doc """
  `message` as every receiver gets it under the chat type `type` (`bound/3`): the parts
  that are the same for all, for `encode/3`.
  """
  def outgoing(message, type) do
    %{
      link: message_link(message),
      body: IO.iodata_to_binary([Wire.string(message.content), times(message)]),
      signature: message.signature,
      seen: message.seen,
      # No filter: vanilla's needs a service of Mojang's partners.
      tail: IO.iodata_to_binary([component(message.unsigned), <<0>>, type])
    }
  end

  defp message_link(message) do
    signature = if message.signature, do: [<<1>>, message.signature], else: <<0>>
    IO.iodata_to_binary([message.sender, Wire.varint(message.index), signature])
  end

  defp times(message), do: <<message.time::signed-64, message.salt::signed-64>>
  defp component(nil), do: <<0>>
  defp component(component), do: [<<1>>, bare(component)]

  # Plain text alone is a string (`ComponentSerialization`).
  defp bare({:compound, %{"text" => text} = fields}) when map_size(fields) == 1,
    do: Wire.text_component(Text.encode(text))

  defp bare(component), do: Wire.text_component(Text.encode(component))

  @doc "`message` with the server's `component` for its text, where that is not the text itself."
  def with_component(message, component) do
    if component == Text.literal(message.content),
      do: message,
      else: %{message | unsigned: component}
  end

  # `PlayerChatMessage.MESSAGE_EXPIRES_AFTER_SERVER`.
  @trusted_ms 5 * 60_000

  @doc "Whether `message` is signed and not old (`PlayerList.verifyChatTrusted`)."
  def trusted?(message),
    do: message.signature != nil and System.os_time(:millisecond) <= message.time + @trusted_ms

  @doc """
  The `player_chat` packet of an `outgoing/2` message, the `index`th to this client,
  with the signatures it saw as `seen` names them (`ChatWindow`): a place in the
  client's cache, or the signature.
  """
  def encode(outgoing, index, seen) do
    Packets.packet("player_chat", [
      Wire.varint(index),
      outgoing.link,
      outgoing.body,
      Wire.varint(length(seen)),
      Enum.map(seen, fn
        place when is_integer(place) -> Wire.varint(place + 1)
        signature -> [<<0>>, signature]
      end),
      outgoing.tail
    ])
  end

  @doc "`ChatType.Bound`: the chat type `type` said by `name`, to `target` (nil: none)."
  def bound(type, name, target \\ nil) do
    IO.iodata_to_binary([
      Wire.varint(Data.registry_id("minecraft:chat_type", type) + 1),
      bare(name),
      component(target)
    ])
  end

  @doc "The chat session of a player, as its `player_info_update` entry has it (nil: none)."
  def session_info(nil), do: <<0>>

  def session_info(session) do
    [
      <<1>>,
      session.id,
      <<session.expires::signed-64>>,
      Wire.varint(byte_size(session.key)),
      session.key,
      Wire.varint(byte_size(session.signature)),
      session.signature
    ]
  end
end
