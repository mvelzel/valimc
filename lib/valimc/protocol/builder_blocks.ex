defmodule Valimc.Protocol.BuilderBlocks do
  @moduledoc """
  What the screens of structure blocks and jigsaw blocks send (VMC-054c):
  `set_structure_block`, `set_jigsaw_block` and `jigsaw_generate`.
  """
  import Bitwise, only: [<<<: 2, |||: 2]
  alias Valimc.Protocol.Wire
  alias Valimc.Text.Identifier

  @text 32_767
  # Three texts of the longest a client may send, and the numbers.
  @max_bytes 9 * (@text + 1) + 64
  @reach 48
  @actions {:update, :save, :load, :detect}
  @modes {:save, :load, :corner, :data}
  @mirrors {"NONE", "LEFT_RIGHT", "FRONT_BACK"}
  @rotations {"NONE", "CLOCKWISE_90", "CLOCKWISE_180", "COUNTERCLOCKWISE_90"}

  @doc "`{:ok, %{position, action, name, ...}}` of `set_structure_block`, the rest as the block keeps it."
  def structure(bytes), do: checked(bytes, &take_structure/1)

  defp take_structure(bytes) do
    {position, rest} = Wire.take_position(bytes)
    {action, rest} = take_enum(rest, @actions)
    {mode, rest} = take_enum(rest, @modes)
    {name, rest} = Wire.take_text(rest, @text)

    <<x::signed-8, y::signed-8, z::signed-8, width::signed-8, height::signed-8, depth::signed-8,
      rest::binary>> = rest

    {mirror, rest} = take_enum(rest, @mirrors)
    {rotation, rest} = take_enum(rest, @rotations)
    {metadata, <<integrity::binary-4, rest::binary>>} = Wire.take_text(rest, 128)
    {seed, <<_::4, strict::1, box::1, air::1, bare::1>>} = take_varlong(rest, 0, 0)

    %{
      position: position,
      action: action,
      typed: name,
      fields: %{
        mode: mode,
        offset: {within(x, -@reach), within(y, -@reach), within(z, -@reach)},
        size: {within(width, 0), within(height, 0), within(depth, 0)},
        mirror: mirror,
        rotation: rotation,
        metadata: metadata,
        integrity: share(integrity),
        seed: seed,
        ignore_entities: bare == 1,
        show_air: air == 1,
        show_box: box == 1,
        strict: strict == 1
      }
    }
  end

  @doc "`{:ok, %{position, fields}}` of `set_jigsaw_block`."
  def jigsaw(bytes), do: checked(bytes, &take_jigsaw/1)

  defp take_jigsaw(bytes) do
    {position, rest} = Wire.take_position(bytes)
    {name, rest} = take_id(rest)
    {target, rest} = take_id(rest)
    {pool, rest} = take_id(rest)
    {final_state, rest} = Wire.take_text(rest, @text)
    {joint, rest} = Wire.take_text(rest, @text)
    {selection, rest} = Wire.take_varint(rest)
    {placement, <<>>} = Wire.take_varint(rest)

    %{
      position: position,
      fields: %{
        name: name,
        target: target,
        pool: pool,
        final_state: final_state,
        joint: if(joint == "rollable", do: joint, else: "aligned"),
        selection_priority: selection,
        placement_priority: placement
      }
    }
  end

  @doc "`{:ok, %{position, levels, keep}}` of `jigsaw_generate`."
  def generate(bytes) do
    checked(bytes, fn bytes ->
      {position, rest} = Wire.take_position(bytes)
      {levels, <<keep>>} = Wire.take_varint(rest)
      %{position: position, levels: levels, keep: keep != 0}
    end)
  end

  defp checked(bytes, take) when byte_size(bytes) <= @max_bytes do
    {:ok, take.(bytes)}
  rescue
    _ in [ArgumentError, MatchError, FunctionClauseError, CaseClauseError] ->
      {:error, :invalid_builder_block}
  end

  defp checked(_bytes, _take), do: {:error, :invalid_builder_block}

  defp take_enum(bytes, values) do
    {index, rest} = Wire.take_varint(bytes)
    if index in 0..(tuple_size(values) - 1), do: {elem(values, index), rest}, else: bad!()
  end

  defp take_id(bytes) do
    {text, rest} = Wire.take_text(bytes, @text)

    case Identifier.parse(text) do
      {:ok, id} -> {id, rest}
      :error -> bad!()
    end
  end

  defp take_varlong(<<more::1, bits::7, rest::binary>>, shift, value) when shift < 70 do
    value = value ||| bits <<< shift

    if more == 1 do
      take_varlong(rest, shift + 7, value)
    else
      <<value::signed-64>> = <<value::64>>
      {value, rest}
    end
  end

  defp bad!, do: raise(ArgumentError, "a value no client sends")

  defp within(value, least), do: value |> max(least) |> min(@reach)

  # `Mth.clamp` leaves a value that is no number as it is.
  defp share(<<value::float-32>>), do: <<value |> max(0.0) |> min(1.0)::float-32>>
  defp share(<<sign::1, 255, 0::23>>), do: <<1.0 - sign::float-32>>
  defp share(bits), do: bits
end
