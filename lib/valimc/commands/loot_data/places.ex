defmodule Valimc.Commands.LootData.Places do
  @moduledoc """
  What a place and a block are tested by (`LocationPredicate`, `BlockPredicate`,
  `FluidPredicate`, `LightPredicate`).

  Blocks and biomes come from the published snapshots. Light, structures and what a
  block entity holds are the owner's: a command asks it
  (`Valimc.World.Region.place/3`), while the owner itself, dropping something in play,
  cannot answer its own call; what it does not know then does not match.
  """
  import Valimc.Protocol.DataFields
  alias Valimc.Blocks.{Beehive, BlockData}
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Commands.EntityData
  alias Valimc.Protocol.ItemPredicate, as: Items
  alias Valimc.Protocol.DataRegistries, as: Registries
  alias Valimc.Data.{BlockFacts, Blocks, Grid, NBT}
  alias Valimc.Player.Advancements.Checks
  alias Valimc.Protocol.Data, as: Registry
  alias Valimc.World
  alias Valimc.World.{BoxEdit, Dimension, Lightning, Raids, Region, View}

  # ## Reading

  @doc "`LocationPredicate.CODEC`: its tests, in the order they are asked."
  def read(tag) do
    fields = fields!(tag)

    for {key, read} <- [
          {"position", &position!/1},
          {"dimension", &dimension!/1},
          {"biomes", &Registries.set!(&1, "minecraft:worldgen/biome")},
          {"structures", &structures!/1},
          {"smokey", &flag!/1},
          {"light", fn tag -> tag |> fields!() |> optional!("light", nil, &Items.bounds!/1) end},
          {"block", fn tag -> tag |> fields!() |> block!() end},
          {"fluid", &fluid!/1},
          {"can_see_sky", &flag!/1}
        ],
        is_map_key(fields, key),
        do: {key, required!(fields, key, read)}
  end

  defp position!(tag) do
    fields = fields!(tag)

    for {axis, index} <- [{"x", 0}, {"y", 1}, {"z", 2}],
        is_map_key(fields, axis),
        do: {index, required!(fields, axis, &Items.decimal_bounds!/1)}
  end

  # A dimension there is not is no error, and no place is in it.
  defp dimension!(tag) do
    case tag |> id!() |> Dimension.parse() do
      {:ok, dimension} -> dimension
      :error -> :none
    end
  end

  @doc "`BlockPredicate`, out of the fields of a compound."
  def block!(fields) do
    blocks = fn tag ->
      tag |> Registries.set!("minecraft:block") |> MapSet.new(&Blocks.id(short(&1)))
    end

    {optional!(fields, "blocks", nil, blocks), optional!(fields, "state", [], &properties!/1),
     optional!(fields, "nbt", nil, &Items.compound!/1), Items.matchers!(fields)}
  end

  defp fluid!(tag) do
    fields = fields!(tag)

    {optional!(fields, "fluids", nil, &Registries.set!(&1, "minecraft:fluid")),
     optional!(fields, "state", [], &properties!/1)}
  end

  # A region keeps the starts of only these.
  defp structures!(tag) do
    names = Registries.set!(tag, "minecraft:worldgen/structure")

    case Enum.reject(names, &kept?/1) do
      [] -> names
      [other | _] -> refuse!("ValiMC does not keep where #{other} is")
    end
  end

  # Those that say what spawns in them, and those an advancement asks for
  # (`valimc_core`'s `StructureDef::kept`).
  @located ~w(minecraft:bastion_remnant minecraft:end_city minecraft:stronghold)
  defp kept?(name),
    do: name in @located or is_map_key(Valimc.Worldgen.Facts.spawn_overrides(), name)

  # `StatePropertiesPredicate`: a value, or the least and the most of a range.
  defp properties!(tag) do
    for {name, value} <- fields!(tag) do
      case value do
        {:string, value} ->
          {name, value}

        range ->
          fields = fields!(range)

          {name,
           {optional!(fields, "min", nil, &string!/1), optional!(fields, "max", nil, &string!/1)}}
      end
    end
  end

  # ## Asking

  @doc "Whether `position` is as the tests of `read/1` ask."
  def match?(tests, position, %{dimension: dimension} = context),
    do: Enum.all?(tests, &holds?(&1, position, dimension, context))

  defp holds?({"position", ranges}, position, _dimension, _context),
    do: Enum.all?(ranges, fn {axis, range} -> Items.within?(range, elem(position, axis)) end)

  defp holds?({"dimension", asked}, _position, dimension, _context), do: asked == dimension

  defp holds?({key, asked}, position, dimension, context) do
    cell = cell(position)

    # Nothing is known of a place that is not loaded.
    case Map.get(context, :blocks, %{})[cell] || Checks.block(dimension, cell) do
      nil -> false
      state -> at?(key, asked, state, cell, dimension, context)
    end
  end

  defp at?("biomes", biomes, _state, cell, dimension, _context) do
    biome = Checks.biome(dimension, cell)
    biome != nil and Registry.registry_name("minecraft:worldgen/biome", biome) in biomes
  end

  defp at?("smokey", smokey, _state, cell, dimension, _context),
    do: Beehive.smokey?(cell, &Checks.block(dimension, &1)) == smokey

  defp at?("block", block, state, cell, dimension, _context) do
    block?(block, state, fn ->
      with type when type != nil <- Types.type_id(state),
           true <- asks?(section(dimension, cell)),
           {:ok, %{^cell => tag}} <- BoxEdit.data(dimension, [cell]) do
        {Types.type_name(type), tag}
      else
        _ -> nil
      end
    end)
  end

  defp at?("fluid", {fluids, properties}, state, _cell, _dimension, _context) do
    fluid = BlockFacts.fluid(state)
    (fluids == nil or fluid(fluid) in fluids) and fluid_state?(properties, fluid)
  end

  defp at?("can_see_sky", sees, _state, cell, dimension, _context) do
    (Dimension.facts(dimension).sky_light and Lightning.sees_sky?(View.new(dimension), cell)) ==
      sees
  end

  defp at?("light", nil, _state, _cell, _dimension, _context), do: true

  defp at?("light", range, _state, cell, dimension, _context) do
    case place(dimension, cell) do
      %{brightness: brightness} when brightness != nil -> Items.within?(range, brightness)
      _ -> false
    end
  end

  defp at?("structures", names, _state, cell, dimension, _context) do
    case place(dimension, cell) do
      %{structures: structures} -> Enum.any?(structures, &(&1 in names))
      _ -> false
    end
  end

  defp place(dimension, cell) do
    case owned(section(dimension, cell), &Region.place(&1, cell)) do
      {:ok, place} -> place
      _ -> nil
    end
  end

  @doc "Whether `position` is within a raid that goes on (`ServerLevel.getRaidAt`)."
  def raid?({x, y, z}, %{dimension: dimension}) do
    cell = cell({x, y, z})

    # The section a raid's centre is in knows it.
    near =
      for dx <- [-96, 0, 96],
          dz <- [-96, 0, 96],
          uniq: true,
          do: section(dimension, cell({x + dx, y, z + dz}))

    raids =
      for section <- near,
          {:ok, %{raids: raids}} <- [owned(section, &Region.place(&1, cell))],
          raid <- raids,
          do: raid

    Raids.raid_at(raids, cell) != nil
  end

  # Nothing where this process owns the place itself, which would wait for itself.
  defp owned(section, fun), do: if(asks?(section), do: EntityData.owned(section, fun))

  defp asks?(section) do
    case World.existing_owner(section) do
      {:ok, {pid, _}} -> pid != self()
      _ -> false
    end
  end

  defp section(dimension, {x, _, z}), do: Grid.section(dimension, Grid.chunk_key(x, z))

  @doc """
  Whether a block passes `block!/1`'s test; `entity` gives its block entity,
  `{type, compound}`, or nil.
  """
  def block?({blocks, properties, nbt, matchers}, state, entity) do
    (blocks == nil or MapSet.member?(blocks, Blocks.block_id(state))) and
      state?(properties, state) and
      ((nbt == nil and matchers == []) or entity?(nbt, matchers, entity.()))
  end

  defp entity?(_nbt, _matchers, nil), do: false

  defp entity?(nbt, matchers, {type, tag}) do
    (nbt == nil or NBT.contains?(tag, nbt)) and
      (matchers == [] or Items.matches?(matchers, &BlockData.components(type, tag)[&1]))
  end

  defp state?([], _state), do: true

  defp state?(properties, state) do
    values = state |> Blocks.properties() |> Map.new()

    known =
      state
      |> Blocks.block_id()
      |> Blocks.name()
      |> Blocks.definitions()
      |> Map.new(fn {name, values} -> {name, Tuple.to_list(values)} end)

    Enum.all?(properties, fn {name, asked} ->
      case known do
        %{^name => order} -> value?(asked, values[name], order)
        _ -> false
      end
    end)
  end

  defp value?({min, max}, value, order) do
    at = place_of(value, order)

    (min == nil or (place_of(min, order) != nil and at >= place_of(min, order))) and
      (max == nil or (place_of(max, order) != nil and at <= place_of(max, order)))
  end

  defp value?(asked, value, _order), do: asked == value

  # Numbers as such, `false` before `true`, and names as their type lists them.
  defp place_of(value, ["true", "false"]), do: Enum.find_index(["false", "true"], &(&1 == value))
  defp place_of(value, order), do: Enum.find_index(order, &(&1 == value))

  defp fluid(%{kind: :empty}), do: "minecraft:empty"
  defp fluid(%{kind: kind, source: true}), do: "minecraft:#{kind}"
  defp fluid(%{kind: kind}), do: "minecraft:flowing_#{kind}"

  defp fluid_state?([], _fluid), do: true
  defp fluid_state?(_properties, %{kind: :empty}), do: false

  defp fluid_state?(properties, fluid) do
    falling = {to_string(Map.get(fluid, :falling, false)), ["false", "true"]}

    known =
      if fluid.source,
        do: %{"falling" => falling},
        else: %{
          "falling" => falling,
          "level" => {to_string(fluid.amount), Enum.map(1..8, &to_string/1)}
        }

    Enum.all?(properties, fn {name, asked} ->
      case known do
        %{^name => {value, order}} -> value?(asked, value, order)
        _ -> false
      end
    end)
  end

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}
end
