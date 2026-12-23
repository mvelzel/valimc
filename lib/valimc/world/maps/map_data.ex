defmodule Valimc.World.Maps.MapData do
  @moduledoc """
  One map (`MapItemSavedData`, VMC-051d1) as a value: where it lies, its
  colours (128 rows of 128 bytes), and its marks: players, banners, frames and
  what an explorer map points at. Marks keep the order they came in, which is
  the order a client draws them in; `version` changes with them.
  """
  alias Valimc.Data.{Float32, NBT}
  alias Valimc.Text
  import Bitwise

  use Valimc.Data.Facts, "registry/map_facts.json"
  @counted for {type, true} <- @facts["counted_decorations"], into: MapSet.new(), do: type

  @size 128
  @pixels @size * @size
  @blank :binary.copy(<<0>>, @pixels)
  # How many marks that count a map takes (`isTrackedCountOverLimit`).
  @most 256

  @player "minecraft:player"
  @off_map "minecraft:player_off_map"
  @off_limits "minecraft:player_off_limits"
  @frame "minecraft:frame"

  @enforce_keys [:dimension, :x, :z]
  defstruct [
    :dimension,
    :x,
    :z,
    scale: 0,
    tracking: true,
    unlimited: false,
    locked: false,
    colours: @blank,
    banners: %{},
    frames: %{},
    marks: %{},
    version: 0
  ]

  @doc """
  A new map of `scale` that holds the block column `(x, z)`: maps of a scale
  tile the world (`createFresh`).
  """
  def fresh(dimension, x, z, scale, opts \\ []) do
    size = @size <<< scale
    corner = fn at -> Integer.floor_div(at + 64, size) * size + div(size, 2) - 64 end

    struct!(
      %__MODULE__{dimension: dimension, x: corner.(x), z: corner.(z), scale: scale},
      opts
    )
  end

  @doc "The map one scale up that holds this one's centre, not drawn yet (`scaled`)."
  def scaled(%{dimension: dimension, x: x, z: z} = map) do
    opts = [tracking: map.tracking, unlimited: map.unlimited]
    fresh(dimension, x, z, min(map.scale + 1, 4), opts)
  end

  @doc "A copy that no longer changes (`locked`). Its frames stay with the original."
  def locked(map), do: %{map | locked: true, frames: %{}}

  @doc "What readers outside the owner know of a map (`Valimc.World.Maps.header/1`)."
  def header(map) do
    map
    |> Map.take([:dimension, :x, :z, :scale, :tracking, :unlimited, :locked])
    |> Map.put(:crowded, crowded?(map, @most))
  end

  @doc "Whether the point `(x, z)` lies on the map, but for its last pixel."
  def inside?(%{scale: scale} = map, {x, z}),
    do: within?((x - map.x) / (1 <<< scale), (z - map.z) / (1 <<< scale))

  ## Marks

  @doc """
  Mark `key` at `(x, z)` (`addDecoration`): one that belongs nowhere on the
  map goes. `time` is the game time, or nil for a mark the map loads with.
  """
  def mark(map, type, key, {x, z}, yaw, name \\ nil, time \\ nil) do
    blocks = 1 <<< map.scale
    dx = Float32.round(x - map.x) / blocks
    dy = Float32.round(z - map.z) / blocks

    case placed(map, type, dx, dy) do
      nil ->
        unmark(map, key)

      type ->
        put_mark(map, key, {type, pixel(dx), pixel(dy), turned(map, yaw, time), name})
    end
  end

  defp put_mark(map, key, mark) do
    case map.marks do
      %{^key => {_, ^mark}} -> map
      %{^key => {place, _}} -> change(map, Map.put(map.marks, key, {place, mark}))
      marks -> change(map, Map.put(marks, key, {map.version, mark}))
    end
  end

  @doc "Without the mark `key`."
  def unmark(map, key) do
    if is_map_key(map.marks, key), do: change(map, Map.delete(map.marks, key)), else: map
  end

  defp change(map, marks), do: %{map | marks: marks, version: map.version + 1}

  # A player beyond the map keeps a mark at its edge, up to a distance.
  defp placed(map, @player, dx, dy) do
    cond do
      within?(dx, dy) -> @player
      abs(dx) < 320 and abs(dy) < 320 -> @off_map
      map.unlimited -> @off_limits
      true -> nil
    end
  end

  defp placed(map, type, dx, dy), do: if(within?(dx, dy) or map.unlimited, do: type)

  defp within?(dx, dy), do: abs(dx) <= 63 and abs(dy) <= 63

  # Half pixels from the centre.
  defp pixel(d) when d <= -63, do: -128
  defp pixel(d) when d >= 63, do: 127
  defp pixel(d), do: trunc(d * 2 + 0.5)

  # A sixteenth of a turn; in the Nether marks spin.
  defp turned(%{dimension: "minecraft:the_nether"}, _yaw, time) when time != nil do
    s = signed(div(time, 10))
    signed(signed(signed(s * s) * 34_187_121) + s * 121) >>> 15 &&& 15
  end

  defp turned(_map, yaw, _time) do
    yaw = if yaw < 0, do: yaw - 8, else: yaw + 8
    trunc(yaw * 16 / 360) &&& 15
  end

  defp signed(n) do
    <<n::signed-32>> = <<n::32>>
    n
  end

  @doc """
  The marks a player sees, in order, for `Valimc.Protocol.MapPackets`: all but
  those in `hidden`.
  """
  def shown(map, hidden \\ MapSet.new()) do
    map.marks
    |> Enum.reject(fn {key, _} -> MapSet.member?(hidden, key) end)
    |> Enum.sort_by(fn {_, {place, _}} -> place end)
    |> Enum.map(fn {_, {_, mark}} -> mark end)
  end

  @doc "Whether the map holds more than `limit` marks of the types that count."
  def crowded?(map, limit) do
    Enum.count(map.marks, fn {_, {_, mark}} -> MapSet.member?(@counted, elem(mark, 0)) end) >
      limit
  end

  @doc "The map with `colours` where it is blank."
  def paint(%{colours: @blank} = map, colours), do: %{map | colours: colours}

  def paint(map, colours) do
    drawn = Enum.zip(:binary.bin_to_list(map.colours), :binary.bin_to_list(colours))
    %{map | colours: for({c, new} <- drawn, into: <<>>, do: <<if(c == 0, do: new, else: c)>>)}
  end

  @doc "The colours of the rectangle from `(x0, y0)` to `(x1, y1)`, as a packet's patch."
  def patch(map, {x0, y0, x1, y1}) do
    width = x1 - x0 + 1
    rows = for y <- y0..y1, into: <<>>, do: binary_part(map.colours, y * @size + x0, width)
    {x0, y0, width, y1 - y0 + 1, rows}
  end

  ## Files

  @doc "The map as vanilla saves it."
  def to_tag(map) do
    fields = %{
      "dimension" => {:string, map.dimension},
      "xCenter" => {:int, map.x},
      "zCenter" => {:int, map.z},
      "colors" => {:byte_array, map.colours}
    }

    optional = [
      {"scale", {:byte, map.scale}, map.scale != 0},
      {"trackingPosition", {:byte, 0}, not map.tracking},
      {"unlimitedTracking", {:byte, 1}, map.unlimited},
      {"locked", {:byte, 1}, map.locked},
      {"banners", banners_tag(map.banners), map.banners != %{}},
      {"frames", frames_tag(map.frames), map.frames != %{}}
    ]

    {:compound, for({key, tag, true} <- optional, into: fields, do: {key, tag})}
  end

  defp banners_tag(banners) do
    NBT.list(
      for {pos, {colour, name}} <- Enum.sort(banners) do
        fields = %{"pos" => position(pos)}

        fields =
          if colour == "white", do: fields, else: Map.put(fields, "color", {:string, colour})

        {:compound, if(name, do: Map.put(fields, "name", name), else: fields)}
      end
    )
  end

  defp frames_tag(frames) do
    NBT.list(
      for {pos, {rotation, id}} <- Enum.sort(frames) do
        {:compound,
         %{"pos" => position(pos), "rotation" => {:int, rotation}, "entity_id" => {:int, id}}}
      end
    )
  end

  defp position({x, y, z}), do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}

  @doc "A saved map: `{:ok, map}`, or `:error` for what vanilla would not read either."
  def from_tag({:compound, fields}) do
    with {:string, dimension} <- fields["dimension"],
         x when is_integer(x) <- NBT.to_integer(fields["xCenter"], 32),
         z when is_integer(z) <- NBT.to_integer(fields["zCenter"], 32),
         {:byte_array, colours} <- fields["colors"] do
      map = %__MODULE__{
        dimension: qualified(dimension),
        x: x,
        z: z,
        scale: (NBT.to_integer(fields["scale"], 8) || 0) |> max(0) |> min(4),
        tracking: flag(fields["trackingPosition"], true),
        unlimited: flag(fields["unlimitedTracking"], false),
        locked: flag(fields["locked"], false),
        colours: if(byte_size(colours) == @pixels, do: colours, else: @blank)
      }

      map = Enum.reduce(compounds(fields["banners"]), map, &load_banner/2)
      {:ok, Enum.reduce(compounds(fields["frames"]), map, &load_frame/2)}
    else
      _ -> :error
    end
  end

  def from_tag(_), do: :error

  defp load_banner(fields, map) do
    colour =
      case fields["color"] do
        {:string, colour} -> colour
        _ -> "white"
      end

    name =
      with tag when tag != nil <- fields["name"],
           {:ok, text} <- Text.Codec.canonical(tag),
           do: text,
           else: (_ -> nil)

    case fields["pos"] do
      {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>} ->
        put_banner(map, {x, y, z}, {colour, name}, {x, z})

      _ ->
        map
    end
  end

  defp load_frame(fields, map) do
    with {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>} <- fields["pos"],
         rotation when is_integer(rotation) <- NBT.to_integer(fields["rotation"], 32),
         id when is_integer(id) <- NBT.to_integer(fields["entity_id"], 32) do
      put_frame(map, {x, y, z}, rotation, id)
    else
      _ -> map
    end
  end

  defp compounds({:list, _} = list), do: for({:compound, fields} <- NBT.items(list), do: fields)
  defp compounds(_), do: []

  defp flag(nil, default), do: default
  defp flag(tag, _default), do: (NBT.to_integer(tag, 8) || 0) != 0

  defp qualified(name), do: if(String.contains?(name, ":"), do: name, else: "minecraft:" <> name)

  ## Banners and frames

  @doc """
  Mark the banner `{colour, name}` (`name` a text as it is saved, or nil) at
  `position`, drawn at `(x, z)`.
  """
  def put_banner(map, position, {colour, name} = banner, at) do
    %{map | banners: Map.put(map.banners, position, banner)}
    |> mark("minecraft:banner_" <> colour, banner_key(position), at, 180.0, name && encoded(name))
  end

  @doc "The banner comes off when it is there as it is, else it goes on if there is room."
  def toggle_banner(map, {x, _, z} = position, banner) do
    cond do
      map.banners[position] == banner -> drop_banner(map, position)
      crowded?(map, @most) -> map
      true -> put_banner(map, position, banner, {x + 0.5, z + 0.5})
    end
  end

  def drop_banner(map, position) do
    unmark(%{map | banners: Map.delete(map.banners, position)}, banner_key(position))
  end

  defp encoded(name), do: IO.iodata_to_binary(Text.Codec.encode(name))

  @doc "Mark the frame `id` at `position`, turned by `rotation` degrees."
  def put_frame(map, {x, _, z} = position, rotation, id, time \\ nil) do
    map =
      case map.frames do
        %{^position => {_, other}} when other != id -> unmark(map, frame_key(other))
        _ -> map
      end

    %{map | frames: Map.put(map.frames, position, {rotation, id})}
    |> mark(@frame, frame_key(id), {x, z}, rotation * 1.0, nil, time)
  end

  @doc "The frame `id` at `position` is gone; its mark stays when it hangs elsewhere by now."
  def drop_frame(map, position, id) do
    map =
      case map.frames do
        %{^position => {_, ^id}} -> %{map | frames: Map.delete(map.frames, position)}
        _ -> map
      end

    elsewhere = Enum.any?(map.frames, fn {_, {_, other}} -> other == id end)
    if elsewhere, do: map, else: unmark(map, frame_key(id))
  end

  @doc "In the Nether the frames' marks spin with the game `time`."
  def spin(map, time) do
    Enum.reduce(map.frames, map, fn {position, {rotation, id}}, map ->
      put_frame(map, position, rotation, id, time)
    end)
  end

  def spins?(%{dimension: dimension, frames: frames}),
    do: dimension == "minecraft:the_nether" and frames != %{}

  defp banner_key({x, y, z}), do: "banner-#{x},#{y},#{z}"
  defp frame_key(id), do: "frame-#{id}"
end
