defmodule Valimc.Protocol.Encryption do
  @moduledoc """
  The login's key exchange and the streams it opens: X25519 with a key pair for each
  connection, HKDF-SHA256 for the keys, AES-128 in CFB8 mode for the bytes. The server is
  side A and the client side B. A context's streams belong to one socket owner and
  change in place.
  """
  alias Valimc.Data.{JavaRandom, Version}
  alias Valimc.Protocol.{Packets, Wire}

  defmodule Exchange do
    @moduledoc "One login's offer: this side's key pair, the salt and whether the client must authenticate."
    @derive {Inspect, only: [:authenticate]}
    defstruct [:public, :private, :salt, :authenticate]
  end

  defmodule Keys do
    @moduledoc "What both sides derived: the streams' keys and first vectors, and what the session service is asked for."
    @derive {Inspect, only: []}
    defstruct [:incoming, :outgoing, :digest, :signature]
  end

  @server "server"
  # What comes before a raw X25519 public key in its X.509 encoding.
  @x509 Base.decode16!("302A300506032B656E032100")
  @salt <<3_195_254_534_265_565_831::64, 8_302_438_179_253_405_948::64,
          6_794_457_759_077_931_664::64>>
  @max_chunk 2_097_152
  defstruct [:owner, :incoming, :outgoing]
  def max_chunk, do: @max_chunk

  @doc "A new offer; cheap enough to make for every login."
  def offer(authenticate) when is_boolean(authenticate) do
    {public, private} = :crypto.generate_key(:ecdh, :x25519)

    %Exchange{
      public: public,
      private: private,
      salt: :crypto.strong_rand_bytes(8),
      authenticate: authenticate
    }
  end

  @doc "The packet that offers `exchange` to the client."
  def key_packet(%Exchange{} = exchange) do
    encoded = encoded(exchange.public)

    Packets.packet(
      "key",
      [
        exchange.salt,
        Wire.string(@server),
        Wire.varint(byte_size(encoded)),
        encoded,
        flag(exchange.authenticate)
      ],
      :login
    )
  end

  @doc """
  The keys of `name`'s answer to `exchange`: its public key and its signature of all that was
  said, which must be the one this side computes.
  """
  def accept(%Exchange{} = exchange, name, answer) do
    prefix = byte_size(@x509) + 32
    {^prefix, <<@x509, public::binary-32, signature::binary-32>>} = Wire.take_varint(answer)
    shared = :crypto.compute_key(:ecdh, public, exchange.private, :x25519)
    keys = derive(shared, exchange.salt, exchange.authenticate, name, {exchange.public, public})

    if :crypto.hash_equals(keys.signature, signature),
      do: {:ok, keys},
      else: {:error, :invalid_encryption_response}
  rescue
    _ -> {:error, :invalid_encryption_response}
  end

  @doc "The server's keys from the secret both sides `shared` and what was said in the open."
  def derive(shared, salt, authenticate, name, {server, client}) do
    # HKDF: one extraction, and one block for each key.
    secret = hmac([salt, @salt], shared)
    sides = "a=#{@server};b=#{name}"
    stream = "#{sides};protocol=#{Version.protocol()}"
    <<outgoing::binary-16, _::binary>> = hmac(secret, ["a_to_b;", stream, 1])
    <<incoming::binary-16, _::binary>> = hmac(secret, ["b_to_a;", stream, 1])
    ours = encoded(server)
    theirs = encoded(client)

    <<digest::binary-25, _::binary>> =
      hmac(hmac(secret, ["authenticate;", sides, 1]), [ours, ?+, theirs])

    said = [
      [<<Version.protocol()::32>>, ?+, salt, ?+, if(authenticate, do: 1, else: 2)],
      [?+, @server, ?+, ours, ?+, name, ?+, theirs]
    ]

    signature = hmac(hmac(secret, ["verify;", sides, 1]), said)
    {first, second} = vectors(signature)

    %Keys{
      outgoing: {outgoing, first},
      incoming: {incoming, second},
      digest: Base.hex_encode32(digest),
      signature: signature
    }
  end

  # The streams' first vectors, to the client and from it: 32 bytes of a `java.util.Random`
  # with `Arrays.hashCode` of the signature as its seed.
  defp vectors(signature) do
    seed =
      for <<byte::signed-8 <- signature>>, reduce: 1 do
        hash ->
          <<hash::signed-32>> = <<31 * hash + byte::32>>
          hash
      end

    {bytes, _random} =
      Enum.map_reduce(1..8, JavaRandom.new(seed), fn _, random ->
        {int, random} = JavaRandom.next_int(random)
        {<<int::little-32>>, random}
      end)

    <<first::binary-16, second::binary-16>> = IO.iodata_to_binary(bytes)
    {first, second}
  end

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)

  @doc "The X.509 encoding of a raw public key."
  def encoded(public), do: @x509 <> public
  defp flag(true), do: <<1>>
  defp flag(false), do: <<0>>

  @doc "The streams of `keys`, for the calling process."
  def new(%Keys{incoming: {key_in, iv_in}, outgoing: {key_out, iv_out}}) do
    %__MODULE__{
      owner: self(),
      incoming: :crypto.crypto_init(:aes_128_cfb8, key_in, iv_in, false),
      outgoing: :crypto.crypto_init(:aes_128_cfb8, key_out, iv_out, true)
    }
  end

  def encrypt(%__MODULE__{} = context, bytes), do: update(context, context.outgoing, bytes)
  def decrypt(%__MODULE__{} = context, bytes), do: update(context, context.incoming, bytes)

  defp update(%{owner: owner}, _, _) when owner != self(), do: {:error, :cipher_owner_mismatch}

  defp update(_, state, bytes) when is_binary(bytes) and byte_size(bytes) <= @max_chunk,
    do: {:ok, :crypto.crypto_update(state, bytes)}

  defp update(_, _, _), do: {:error, :invalid_cipher_chunk}
end
