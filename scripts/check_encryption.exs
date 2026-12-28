# Logins ValiMC serves, for Mojang's client side to answer (EncryptionOracle), and its answers.
alias Valimc.Protocol.Encryption
[mode, path] = System.argv()
hex = &Base.encode16(&1, case: :lower)
raw = &Base.decode16!(&1, case: :lower)

sizes =
  [0, 1, 2, 3, 5, 7, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127] ++
    [128, 129, 255, 256, 257, 511, 512, 513, 1023, 1024, 1025, 2047, 2048, 2049, 4096, 8192]

# The client's key pairs and names are the same in every run; the server's are new.
cases =
  for {size, i} <- Enum.with_index(sizes) do
    {public, private} =
      :crypto.generate_key(:ecdh, :x25519, :crypto.hash(:sha256, "client #{i}"))

    name = String.slice("Player_#{i}_abcdefghijkl", 0, 3 + rem(i, 14))
    plain = for j <- 1..size//1, into: <<>>, do: <<rem(j * 37 + i, 256)>>
    {public, private, name, plain, rem(i, 2) == 0}
  end

if mode == "generate" do
  served =
    for {public, private, name, plain, authenticate} <- cases do
      offer = Encryption.offer(authenticate)
      {_, packet} = Encryption.key_packet(offer)
      shared = :crypto.compute_key(:ecdh, public, offer.private, :x25519)
      keys = Encryption.derive(shared, offer.salt, authenticate, name, {offer.public, public})
      {:ok, to_client} = Encryption.encrypt(Encryption.new(keys), plain)
      # What the client is to write: the same stream, run the other way.
      {:ok, to_server} =
        Encryption.encrypt(Encryption.new(%{keys | outgoing: keys.incoming}), plain)

      {offer,
       %{
         key: hex.(IO.iodata_to_binary(packet)),
         authenticate: authenticate,
         name: name,
         client_private: hex.(private),
         client_public: hex.(Encryption.encoded(public)),
         digest: keys.digest,
         signature: hex.(keys.signature),
         plaintext: hex.(plain),
         to_client: hex.(to_client),
         to_server: hex.(to_server)
       }}
    end

  File.write!(path, JSON.encode!(Enum.map(served, &elem(&1, 1))))
  File.write!(path <> ".offers", :erlang.term_to_binary(Enum.map(served, &elem(&1, 0))))
  IO.puts("Served #{length(served)} logins")
else
  offers = File.read!(path <> ".offers") |> :erlang.binary_to_term()
  served = path |> File.read!() |> JSON.decode!()
  answers = (path <> ".native") |> File.read!() |> JSON.decode!()
  true = length(answers) == length(cases)

  for {offer, mine, theirs} <- Enum.zip([offers, served, answers]) do
    {:ok, keys} = Encryption.accept(offer, mine["name"], raw.(theirs["response"]))
    context = Encryption.new(keys)

    plain =
      for <<byte <- raw.(mine["to_server"])>>, into: <<>> do
        {:ok, decoded} = Encryption.decrypt(context, <<byte>>)
        decoded
      end

    if plain != raw.(mine["plaintext"]) or keys.digest != mine["digest"],
      do: raise("#{mine["name"]}: the answer leads to other keys")
  end

  IO.puts("PASS: #{length(answers)} answers of Mojang's client accepted, and its stream read")
end
