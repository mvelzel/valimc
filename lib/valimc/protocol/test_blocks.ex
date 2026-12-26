defmodule Valimc.Protocol.TestBlocks do
  @moduledoc """
  What the screens of test blocks and test instance blocks send and are told (VMC-053r7):
  `set_test_block`, `test_instance_block_action`, `test_instance_block_status` and
  `game_test_highlight_pos`.
  """
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.Text
  alias Valimc.Text.Identifier

  @text 32_767
  # A test's name and a message of the longest a client may send, and the numbers.
  @max_bytes 6 * (@text + 1) + 64
  @modes {:start, :log, :fail, :accept}
  @actions {:init, :query, :set, :reset, :save, :export, :run}
  @statuses {:cleared, :running, :finished}
  # The longest side the screen gives a test.
  @longest 48

  @doc "`{:ok, %{position, fields}}` of `set_test_block`."
  def test(bytes) do
    checked(bytes, fn bytes ->
      {position, rest} = Wire.take_position(bytes)
      {mode, rest} = take_enum(rest, @modes)
      {message, <<>>} = Wire.take_text(rest, @text)
      %{position: position, fields: %{mode: mode, message: message}}
    end)
  end

  @doc "`{:ok, %{position, action, fields}}` of `test_instance_block_action`."
  def instance(bytes) do
    checked(bytes, fn bytes ->
      {position, rest} = Wire.take_position(bytes)
      {action, rest} = take_enum(rest, @actions)
      {test, rest} = take_optional(rest, &take_id/1)
      {x, rest} = Wire.take_varint(rest)
      {y, rest} = Wire.take_varint(rest)
      {z, rest} = Wire.take_varint(rest)
      {turn, <<ignore, rest::binary>>} = Wire.take_varint(rest)
      {status, rest} = take_enum(rest, @statuses)
      {error, <<>>} = take_optional(rest, &Text.Codec.take/1)

      %{
        position: position,
        action: action,
        fields: %{
          test: test,
          size: {side(x), side(y), side(z)},
          turn: Integer.mod(turn, 4),
          ignore_entities: ignore != 0,
          status: status,
          error: error
        }
      }
    end)
  end

  @doc "What the screen shows of the test it names, and the size of its structure when known."
  def status(description, size) do
    size =
      case size do
        nil -> <<0>>
        {x, y, z} -> [<<1>>, Wire.varint(x), Wire.varint(y), Wire.varint(z)]
      end

    Packets.packet("test_instance_block_status", [Wire.text_component(description), size])
  end

  @doc "The block a player asked the place of (`/test pos`), and that place in its test."
  def highlight(position, relative),
    do:
      Packets.packet("game_test_highlight_pos", [Wire.position(position), Wire.position(relative)])

  defp checked(bytes, take) when byte_size(bytes) <= @max_bytes do
    {:ok, take.(bytes)}
  rescue
    _ in [ArgumentError, MatchError, FunctionClauseError, CaseClauseError] ->
      {:error, :invalid_test_block}
  end

  defp checked(_bytes, _take), do: {:error, :invalid_test_block}

  # A number that names none is the first (`OutOfBoundsStrategy.ZERO`).
  defp take_enum(bytes, values) do
    {index, rest} = Wire.take_varint(bytes)
    index = if index in 0..(tuple_size(values) - 1), do: index, else: 0
    {elem(values, index), rest}
  end

  defp take_optional(<<0, rest::binary>>, _take), do: {nil, rest}
  defp take_optional(<<_, rest::binary>>, take), do: take.(rest)

  defp take_id(bytes) do
    {text, rest} = Wire.take_text(bytes, @text)
    {:ok, id} = Identifier.parse(text)
    {id, rest}
  end

  # The screen lets nobody ask for more.
  defp side(value), do: value |> max(0) |> min(@longest)
end
