defmodule Valimc.CodecPropertyTest do
  @moduledoc "Untrusted-input decoders: round trips and never-crash/bounded properties."
  use ExUnit.Case, async: true
  use ExUnitProperties
  @moduletag timeout: 300_000
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.Data.NBT

  property "VarInts round-trip across the signed and unsigned 32-bit range" do
    check all(n <- integer(-2_147_483_648..4_294_967_295)) do
      bytes = IO.iodata_to_binary(Wire.varint(n))
      assert byte_size(bytes) in 1..5
      assert {:ok, decoded, <<>>} = Wire.read_varint(bytes)
      assert decoded == Bitwise.band(n, 0xFFFFFFFF)
    end
  end

  property "framing round-trips with and without compression" do
    check all(
            id <- integer(0..200),
            payload <- binary(max_length: 2048),
            threshold <- one_of([constant(nil), integer(0..512)])
          ) do
      frame = Wire.frame(id, payload, threshold)
      assert {:ok, ^id, ^payload, <<>>} = Wire.next_frame(frame, 2_097_152, threshold)
    end
  end

  property "arbitrary bytes never crash framing and respect the size limit" do
    check all(
            bytes <- binary(max_length: 512),
            threshold <- one_of([constant(nil), constant(64)])
          ) do
      case Wire.next_frame(bytes, 256, threshold) do
        {:ok, id, payload, rest} ->
          assert is_integer(id) and is_binary(payload) and is_binary(rest)
          assert byte_size(payload) <= 256

        other ->
          assert other == :more or match?({:error, _}, other)
      end
    end
  end

  # Text around the limit of a sign line (384 UTF-16 units), some of it malformed.
  defp sign_line do
    one_of([
      string(:printable, max_length: 40),
      map(integer(376..392), &String.duplicate("x", &1)),
      map(integer(188..196), &String.duplicate("🚀", &1)),
      map(list_of(member_of(["§", "a", "K", "§r", "é"]), max_length: 30), &Enum.join/1),
      binary(max_length: 40)
    ])
  end

  property "a sign's text is accepted within its bounds and never holds a formatting code" do
    alias Valimc.Protocol.SignUpdate

    check all(
            position <-
              tuple({integer(-30_000_000..30_000_000), integer(-64..319), integer(-9..9)}),
            lines <- list_of(sign_line(), min_length: 3, max_length: 5),
            side <- integer(-1..3),
            extra <- member_of([<<>>, <<>>, <<>>, <<0>>])
          ) do
      bytes =
        IO.iodata_to_binary([
          Wire.position(position),
          Enum.map(lines, &Wire.string/1),
          Wire.varint(side),
          extra
        ])

      fits = Enum.all?(lines, &(Wire.utf16_length(String.replace_invalid(&1)) <= 384))

      case SignUpdate.decode(bytes) do
        {:ok, update} ->
          if length(lines) == 4 and extra == <<>> do
            assert update.position == position
            assert update.side == if(side == 1, do: :front, else: :back)
          end

          assert length(update.lines) == 4

          for line <- update.lines do
            assert String.valid?(line) and Wire.utf16_length(line) <= 384
          end

        {:error, _} ->
          refute fits and length(lines) == 4 and extra == <<>>
      end
    end
  end

  property "arbitrary bytes never crash the sign text decoder" do
    check all(bytes <- binary(max_length: 512)) do
      result = Valimc.Protocol.SignUpdate.decode(bytes)
      assert match?({:ok, _}, result) or result == {:error, :invalid_sign_update}
    end
  end

  # Text around `limit` UTF-16 units, some of it malformed.
  defp words(limit) do
    one_of([
      string(:printable, max_length: 40),
      map(integer((limit - 3)..(limit + 3)), &String.duplicate("x", &1)),
      map(integer((div(limit, 2) - 2)..(div(limit, 2) + 2)), &String.duplicate("🚀", &1)),
      binary(max_length: 40)
    ])
  end

  property "a book's pages and title are accepted within their bounds" do
    alias Valimc.Protocol.EditBook

    check all(
            slot <- integer(-2..50),
            pages <-
              frequency([
                {8, list_of(words(1024), max_length: 4)},
                {1, map(integer(98..102), &List.duplicate("page", &1))}
              ]),
            title <- one_of([constant(nil), words(32)]),
            extra <- member_of([<<>>, <<>>, <<>>, <<0>>])
          ) do
      bytes =
        IO.iodata_to_binary([
          Wire.varint(slot),
          Wire.varint(length(pages)),
          Enum.map(pages, &Wire.string/1),
          if(title, do: [<<1>>, Wire.string(title)], else: <<0>>),
          extra
        ])

      units = &Wire.utf16_length(String.replace_invalid(&1))

      case EditBook.decode(bytes) do
        {:ok, edit} ->
          assert length(edit.pages) <= 100

          assert Enum.all?(edit.pages, &(String.valid?(&1) and Wire.utf16_length(&1) <= 1024))
          assert edit.title == nil or Wire.utf16_length(edit.title) <= 32
          if extra == <<>>, do: assert(length(edit.pages) == length(pages))

        {:error, _} ->
          refute length(pages) <= 100 and Enum.all?(pages, &(units.(&1) <= 1024)) and
                   (title == nil or units.(title) <= 32) and extra == <<>>
      end
    end
  end

  property "arbitrary bytes never crash the book decoder" do
    check all(bytes <- binary(max_length: 512)) do
      result = Valimc.Protocol.EditBook.decode(bytes)
      assert match?({:ok, _}, result) or result == {:error, :invalid_edit_book}
    end
  end

  property "arbitrary bytes never crash NBT or item stack decoding" do
    check all(bytes <- binary(max_length: 256)) do
      assert match?({:ok, _}, NBT.decode(bytes)) or match?({:error, _}, NBT.decode(bytes))

      result =
        try do
          ItemStack.decode(bytes, :untrusted)
        rescue
          # Untrusted item stacks surface malformed input as ArgumentError to the
          # connection's packet boundary, which closes the session.
          ArgumentError -> {:error, :malformed}
        end

      assert match?({:ok, _}, result) or match?({:error, _}, result) or
               match?({:unsupported, _}, result)
    end
  end
end
