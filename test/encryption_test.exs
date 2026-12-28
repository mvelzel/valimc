defmodule Valimc.EncryptionTest do
  use ExUnit.Case, async: true
  alias Valimc.Protocol.Encryption
  alias Valimc.TestClient, as: Client

  defp exchange(authenticate \\ false) do
    offer = Encryption.offer(authenticate)
    {_id, packet} = Encryption.key_packet(offer)
    {answer, keys} = Client.answer_key(IO.iodata_to_binary(packet), "Player")
    {offer, answer, keys}
  end

  defp split(context, direction, bytes) do
    for <<byte <- bytes>>, into: <<>> do
      {:ok, part} = apply(Encryption, direction, [context, <<byte>>])
      part
    end
  end

  test "both sides reach the same keys, and what they are stays out of logs" do
    for authenticate <- [true, false] do
      {offer, answer, theirs} = exchange(authenticate)
      assert {:ok, ours} = Encryption.accept(offer, "Player", answer)
      assert ours.digest == theirs.digest and byte_size(ours.digest) == 40
      assert ours.incoming == theirs.outgoing and ours.outgoing == theirs.incoming
      assert ours.incoming != ours.outgoing
      refute inspect(ours) =~ "digest"
      refute inspect(offer) =~ "private"
    end

    # A second login shares nothing with the first.
    {offer, _, _} = exchange()
    {other, _, _} = exchange()
    assert offer.public != other.public and offer.salt != other.salt
  end

  test "an answer that is cut, changed or for another name or offer is refused" do
    {offer, answer, _} = exchange()
    size = byte_size(answer)
    <<head::binary-size(^size - 1), last>> = answer
    <<44, der::binary-12, _public::binary-32, signature::binary-32>> = answer

    for body <- [
          <<>>,
          head,
          answer <> <<0>>,
          <<head::binary, Bitwise.bxor(last, 1)>>,
          # A public key that gives no shared secret, and one of another kind.
          <<44, der::binary, 0::256, signature::binary>>,
          <<44, 0::96, 9::256, signature::binary>>
        ] do
      assert {:error, :invalid_encryption_response} = Encryption.accept(offer, "Player", body)
    end

    assert {:error, _} = Encryption.accept(offer, "Other", answer)
    assert {:error, _} = Encryption.accept(%{offer | authenticate: true}, "Player", answer)
    assert {:error, _} = Encryption.accept(Encryption.offer(false), "Player", answer)
    assert {:ok, _} = Encryption.accept(offer, "Player", answer)
  end

  test "a stream does not depend on how its bytes are split, and each way has its own" do
    {offer, answer, theirs} = exchange()
    {:ok, ours} = Encryption.accept(offer, "Player", answer)
    {server, client} = {Encryption.new(ours), Encryption.new(theirs)}
    plain = :binary.copy(<<0, 1, 2, 255>>, 128)
    assert {:ok, whole} = Encryption.encrypt(server, plain)
    assert split(client, :decrypt, whole) == plain
    assert {:ok, back} = Encryption.encrypt(client, plain)
    assert back != whole
    assert split(server, :decrypt, back) == plain
    assert split(Encryption.new(ours), :encrypt, plain) == whole
  end

  test "cross-owner and oversize rejection do not advance a cipher" do
    {_, _, keys} = exchange()
    context = Encryption.new(keys)
    task = Task.async(fn -> Encryption.encrypt(context, <<1>>) end)
    assert Task.await(task, 60_000) == {:error, :cipher_owner_mismatch}

    assert {:error, :invalid_cipher_chunk} =
             Encryption.encrypt(context, :binary.copy(<<0>>, Encryption.max_chunk() + 1))

    assert {:error, :invalid_cipher_chunk} = Encryption.decrypt(context, [<<1>>])
    reference = Encryption.new(keys)
    assert Encryption.encrypt(context, <<1, 2, 3>>) == Encryption.encrypt(reference, <<1, 2, 3>>)
  end
end
