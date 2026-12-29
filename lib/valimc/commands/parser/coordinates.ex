defmodule Valimc.Commands.Parser.Coordinates do
  @moduledoc """
  Vanilla coordinate arguments (VMC-053): world (`1`, `~1`) and local (`^1`)
  coordinates for `vec3`, `block_pos`, `vec2` and `rotation`, with vanilla's
  centring of integer `vec3` components and errors.
  """
  alias Valimc.Data.{Float32, Mth}
  alias Valimc.Text.{Error, Reader}

  # `{:world, [{relative, value}, ...]}`, `{:local, left, up, forwards}` or, of two, `{:local, left, forwards}`

  def vec3(reader, center \\ true) do
    if Reader.at?(reader, ?^), do: local(reader), else: world(reader, :double, center)
  end

  def block_pos(reader) do
    if Reader.at?(reader, ?^), do: local(reader), else: world(reader, :int, false)
  end

  @doc "`vec2`: x and z."
  def vec2(reader, center \\ true), do: flat(reader, :double, center)

  @doc "`column_pos`: two integer (or `~`) coordinates, x then z."
  def column_pos(reader), do: flat(reader, :int, false)

  defp flat(reader, kind, center) do
    start = reader.cursor

    if Reader.at?(reader, ?^) do
      {left, reader} = local_double(reader, start)
      {forwards, reader} = local_double(next(reader, start, "argument.pos2d.incomplete"), start)
      {{:local, left, forwards}, reader}
    else
      unless Reader.can_read?(reader), do: Error.fail_at!("argument.pos2d.incomplete", [], reader)
      {x, reader} = coordinate(reader, kind, center)
      reader = next(reader, start, "argument.pos2d.incomplete")
      {z, reader} = coordinate(reader, kind, center)
      {{:world, [x, {false, 0.0}, z]}, reader}
    end
  end

  defp next(reader, start, incomplete) do
    if Reader.at?(reader, ?\s),
      do: Reader.skip(reader),
      else: Error.fail_at!(incomplete, [], Reader.set_cursor(reader, start))
  end

  def rotation(reader) do
    start = reader.cursor

    unless Reader.can_read?(reader),
      do: Error.fail_at!("argument.rotation.incomplete", [], reader)

    {y, reader} = coordinate(reader, :double, false)

    if Reader.at?(reader, ?\s) do
      {x, reader} = coordinate(Reader.skip(reader), :double, false)
      {{:world, [x, y, {false, 0.0}]}, reader}
    else
      Error.fail_at!("argument.rotation.incomplete", [], Reader.set_cursor(reader, start))
    end
  end

  defp world(reader, kind, center) do
    start = reader.cursor

    {values, reader} =
      Enum.reduce(1..3, {[], reader}, fn index, {acc, reader} ->
        reader =
          if index == 1, do: reader, else: next(reader, start, "argument.pos3d.incomplete")

        # y is never centred.
        {value, reader} = coordinate(reader, kind, center and index != 2)
        {acc ++ [value], reader}
      end)

    {{:world, values}, reader}
  end

  defp coordinate(reader, kind, center) do
    if Reader.at?(reader, ?^), do: Error.fail_at!("argument.pos.mixed", [], reader)

    unless Reader.can_read?(reader),
      do:
        Error.fail_at!(
          if(kind == :int, do: "argument.pos.missing.int", else: "argument.pos.missing.double"),
          [],
          reader
        )

    {relative, reader} =
      if Reader.peek(reader) == ?~, do: {true, Reader.skip(reader)}, else: {false, reader}

    start = reader.cursor

    {value, reader} =
      cond do
        not (Reader.can_read?(reader) and Reader.peek(reader) != ?\s) -> {0.0, reader}
        kind == :int and not relative -> Reader.read_int(reader)
        true -> Reader.read_double(reader)
      end

    number = Reader.slice(reader, start, reader.cursor)

    value =
      cond do
        relative and number == "" ->
          0.0

        kind == :double and center and not relative and not String.contains?(number, ".") ->
          add(value, 0.5)

        true ->
          value
      end

    {{relative, to_double(value)}, reader}
  end

  defp add(value, delta) when is_float(value), do: value + delta
  defp add(value, _delta), do: value

  defp to_double(value) when is_integer(value), do: value * 1.0
  defp to_double(value), do: value

  defp local(reader) do
    start = reader.cursor
    {left, reader} = local_double(reader, start)
    {up, reader} = local_double(next(reader, start, "argument.pos3d.incomplete"), start)
    {forwards, reader} = local_double(next(reader, start, "argument.pos3d.incomplete"), start)
    {{:local, left, up, forwards}, reader}
  end

  defp local_double(reader, start) do
    cond do
      not Reader.can_read?(reader) ->
        Error.fail_at!("argument.pos.missing.double", [], reader)

      Reader.peek(reader) != ?^ ->
        Error.fail_at!("argument.pos.mixed", [], Reader.set_cursor(reader, start))

      true ->
        reader = Reader.skip(reader)

        if Reader.can_read?(reader) and Reader.peek(reader) != ?\s,
          do: Reader.read_double(reader) |> then(fn {v, r} -> {to_double(v), r} end),
          else: {0.0, reader}
    end
  end

  # ---- resolution ----

  @doc "The position for a source at `{x, y, z}` facing `{yaw, pitch}` (its anchor, for local coordinates)."
  def position({:world, [x, y, z]}, {sx, sy, sz}, _rotation),
    do: {get(x, sx), get(y, sy), get(z, sz)}

  def position({:local, left, up, forwards}, {sx, sy, sz}, {yaw, pitch}) do
    yaw = radians(Float32.round(yaw + 90.0))
    pitch_up = radians(Float32.round(-pitch + 90.0))
    pitch = radians(-pitch)
    {y_cos, y_sin} = {Mth.cos(yaw), Mth.sin(yaw)}
    {x_cos, x_sin} = {Mth.cos(pitch), Mth.sin(pitch)}
    {x_cos_up, x_sin_up} = {Mth.cos(pitch_up), Mth.sin(pitch_up)}
    fwd = {Float32.round(y_cos * x_cos), x_sin, Float32.round(y_sin * x_cos)}
    upv = {Float32.round(y_cos * x_cos_up), x_sin_up, Float32.round(y_sin * x_cos_up)}
    {lx, ly, lz} = cross(fwd, upv) |> scale(-1.0)
    {fx, fy, fz} = fwd
    {ux, uy, uz} = upv

    {sx + (fx * forwards + ux * up + lx * left), sy + (fy * forwards + uy * up + ly * left),
     sz + (fz * forwards + uz * up + lz * left)}
  end

  # Along the ground: only the yaw counts (`LocalCoordinates.XZ`).
  def position({:local, left, forwards}, {sx, sy, sz}, {yaw, _pitch}) do
    yaw = radians(Float32.round(yaw + 90.0))
    {cos, sin} = {Mth.cos(yaw), Mth.sin(yaw)}
    {lx, _, lz} = cross({cos, 0.0, sin}, {0.0, 1.0, 0.0}) |> scale(-1.0)
    {sx + (cos * forwards + lx * left), sy, sz + (sin * forwards + lz * left)}
  end

  @radian Float32.round(:math.pi() / 180.0)
  defp radians(degrees), do: Float32.round(degrees * @radian)

  defp cross({ax, ay, az}, {bx, by, bz}),
    do: {ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx}

  defp scale({x, y, z}, f), do: {x * f, y * f, z * f}

  @doc """
  `getRotation` as `{yaw, pitch}`: a rotation argument stores pitch as its x and
  yaw as its y coordinate; local coordinates rotate to zero.
  """
  def rotation_of({:world, [x, y | _]}, {yaw, pitch}),
    do: {Float32.round_or_infinity(get(y, yaw)), Float32.round_or_infinity(get(x, pitch))}

  def rotation_of(_local, _), do: {0.0, 0.0}

  @doc "Whether x, y and z are relative (`isXRelative` and so on)."
  def relative({:world, [x, y, z]}), do: {elem(x, 0), elem(y, 0), elem(z, 0)}
  def relative({:local, _, _, _}), do: {true, true, true}

  @doc "Whether the pitch and the yaw are relative (`isXRelative`, `isYRelative`)."
  def relative_rotation({:world, [x, y | _]}), do: {elem(x, 0), elem(y, 0)}
  def relative_rotation({:local, _, _, _}), do: {true, true}

  @doc "`getBlockPos`: the floored position."
  def block({:world, _} = coordinates, origin, rotation),
    do: coordinates |> position(origin, rotation) |> floor3()

  def block(coordinates, origin, rotation),
    do: coordinates |> position(origin, rotation) |> floor3()

  defp floor3({x, y, z}), do: {floor(x), floor(y), floor(z)}

  defp get({true, value}, origin), do: value + origin
  defp get({false, value}, _origin), do: value
end
