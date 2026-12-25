defmodule Valimc.Blocks.StructureBlock do
  @moduledoc """
  Structure blocks (`StructureBlock`, `StructureBlockEntity`, VMC-054c), as pure
  rules over the compound vanilla saves for one. Its mode is the block's own
  state too: `:save` and `:load` a box, `:corner` marks one, `:data` holds a word
  for generation.
  """
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Text.Identifier

  @modes ~w(save load corner data)a
  @states Map.new(Blocks.states("structure_block"), fn state ->
            {"mode", mode} = List.keyfind(Blocks.properties(state), "mode", 0)
            {state, String.to_existing_atom(mode)}
          end)
  @of_mode Map.new(@states, fn {state, mode} -> {mode, state} end)
  # Legacy names of `Rotation` and `Mirror`, as the block saves them.
  @rotations ~w(NONE CLOCKWISE_90 CLOCKWISE_180 COUNTERCLOCKWISE_90)
  @mirrors ~w(NONE LEFT_RIGHT FRONT_BACK)
  # The farthest corner and largest side of its box.
  @reach 48
  @texts ~w(author metadata)a
  @flags [
    {:ignore_entities, "ignoreEntities", true},
    {:strict, "strict", false},
    {:powered, "powered", false},
    {:show_air, "showair", false},
    {:show_box, "showboundingbox", true}
  ]

  defstruct name: nil,
            author: "",
            metadata: "",
            offset: {0, 1, 0},
            size: {0, 0, 0},
            rotation: "NONE",
            mirror: "NONE",
            mode: :load,
            ignore_entities: true,
            strict: false,
            powered: false,
            show_air: false,
            show_box: true,
            integrity: <<1.0::float-32>>,
            seed: 0,
            components: {:compound, %{}}

  def structure_block?(state), do: is_map_key(@states, state)

  @doc "The mode of a structure block's state."
  def mode(state), do: Map.fetch!(@states, state)

  @doc "The state of `mode`."
  def state(mode), do: Map.fetch!(@of_mode, mode)

  def modes, do: @modes
  def rotations, do: @rotations
  def mirrors, do: @mirrors
  def reach, do: @reach

  @doc "The record a compound describes; no compound is a new block's, of its state's mode."
  def read(nil, state), do: %__MODULE__{mode: mode(state)}

  def read({:compound, fields}, _state) do
    record = %__MODULE__{
      name: name(text(fields["name"])),
      offset: triple(fields, ~w(posX posY posZ), {0, 1, 0}, -@reach),
      size: triple(fields, ~w(sizeX sizeY sizeZ), {0, 0, 0}, 0),
      rotation: one_of(fields["rotation"], @rotations, "NONE"),
      mirror: one_of(fields["mirror"], @mirrors, "NONE"),
      mode:
        fields["mode"]
        |> one_of(Enum.map(@modes, &(&1 |> to_string() |> String.upcase())), "DATA")
        |> String.downcase()
        |> String.to_existing_atom(),
      integrity: float(fields["integrity"]),
      seed: with(tag when tag != nil <- fields["seed"], do: NBT.to_integer(tag, 64)) || 0,
      components:
        with(
          {:compound, _} = kept <- fields["components"],
          do: kept,
          else: (_ -> {:compound, %{}})
        )
    }

    record = Enum.reduce(@texts, record, &Map.put(&2, &1, text(fields[to_string(&1)])))

    Enum.reduce(@flags, record, fn {key, field, default}, record ->
      Map.put(record, key, flag(fields[field], default))
    end)
  end

  @doc "A structure's name as the block keeps it: an identifier, nil for none or for no name at all."
  def name(""), do: nil

  def name(text) do
    case Identifier.parse(text) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp text({:string, text}), do: text
  defp text(_), do: ""

  defp one_of({:string, value}, values, default),
    do: if(value in values, do: value, else: default)

  defp one_of(_, _values, default), do: default

  defp triple(fields, names, {a, b, c}, least) do
    [names, [a, b, c]]
    |> Enum.zip_with(fn [name, default] ->
      value = if tag = fields[name], do: NBT.to_integer(tag, 32)
      (value || default) |> max(least) |> min(@reach)
    end)
    |> List.to_tuple()
  end

  defp flag({_, value} = tag, default) when is_number(value) do
    case NBT.to_integer(tag, 8) do
      nil -> default
      value -> value != 0
    end
  end

  defp flag(_, default), do: default

  # Kept as its bits: a file may hold a value no Elixir float does.
  defp float({:float, bits}), do: bits

  defp float(tag) do
    case tag && NBT.to_double(tag) do
      value when is_number(value) -> <<value::float-32>>
      _ -> <<1.0::float-32>>
    end
  end

  @doc "The share of blocks a load keeps, from 0 to 1."
  def integrity(%{integrity: <<value::float-32>>}), do: value |> max(0.0) |> min(1.0)
  def integrity(_not_a_number), do: 1.0

  @doc "The compound vanilla saves for the block at `position` (`saveWithFullMetadata`)."
  def write(record, {x, y, z}) do
    {ox, oy, oz} = record.offset
    {sx, sy, sz} = record.size

    fields = %{
      "id" => {:string, "minecraft:structure_block"},
      "x" => {:int, x},
      "y" => {:int, y},
      "z" => {:int, z},
      "components" => record.components,
      "name" => {:string, record.name || ""},
      "posX" => {:int, ox},
      "posY" => {:int, oy},
      "posZ" => {:int, oz},
      "sizeX" => {:int, sx},
      "sizeY" => {:int, sy},
      "sizeZ" => {:int, sz},
      "rotation" => {:string, record.rotation},
      "mirror" => {:string, record.mirror},
      "mode" => {:string, record.mode |> to_string() |> String.upcase()},
      "integrity" => {:float, record.integrity},
      "seed" => {:long, record.seed}
    }

    fields =
      Enum.reduce(@texts, fields, &Map.put(&2, to_string(&1), {:string, Map.fetch!(record, &1)}))

    {:compound,
     Enum.reduce(@flags, fields, fn {key, field, _}, fields ->
       Map.put(fields, field, {:byte, if(Map.fetch!(record, key), do: 1, else: 0)})
     end)}
  end

  @doc """
  The offset and size a save block at `position` takes from the `corners` that
  carry its name (`detectSize`), or nil when they span no box: one corner and the
  block itself, or all the corners there are.
  """
  def detected(_position, []), do: nil
  def detected(position, [corner]), do: detected(position, [position, corner])

  def detected({x, y, z}, corners) do
    {x0, x1} = corners |> Enum.map(&elem(&1, 0)) |> Enum.min_max()
    {y0, y1} = corners |> Enum.map(&elem(&1, 1)) |> Enum.min_max()
    {z0, z1} = corners |> Enum.map(&elem(&1, 2)) |> Enum.min_max()

    if x1 - x0 > 1 and y1 - y0 > 1 and z1 - z0 > 1,
      do: {{x0 - x + 1, y0 - y + 1, z0 - z + 1}, {x1 - x0 - 1, y1 - y0 - 1, z1 - z0 - 1}}
  end
end
