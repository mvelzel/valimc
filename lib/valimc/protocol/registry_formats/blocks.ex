defmodule Valimc.Protocol.RegistryFormats.Blocks do
  @moduledoc """
  Block states, predicates and state providers written in the elements of registries
  (`BlockState`, `BlockPredicate`, `BlockStateProvider`, VMC-008c2), as
  `Valimc.Protocol.RegistryFormats.Reader` reads the rest.
  """
  import Valimc.Protocol.RegistryFormats.Reader
  alias Valimc.Data.Blocks

  @faces ~w(down up north south west east)
  # `DimensionType.MIN_Y..MAX_Y`.
  @heights -2032..2031

  @doc "`Vec3i`, each axis up to `most` where given."
  def offset(json, most \\ nil) do
    axes = json |> fixed(3, &int/1) |> Enum.map(&elem(&1, 1))

    if most && Enum.any?(axes, &(abs(&1) > most)),
      do: refuse("Position out of range, expected at most #{most}: #{inspect(axes)}")

    {:int_array, for(axis <- axes, into: <<>>, do: <<axis::signed-32>>)}
  end

  # ## States

  @doc "A block's state: one as its block has it by the block's name alone."
  def state(json) when is_binary(json), do: held(json, "minecraft:block")

  def state(json) do
    {id, properties, default} = parts(json)
    if properties == default, do: id, else: written(id, properties)
  end

  # `BlockState.FULL_CODEC`: with all of its properties.
  defp full(json) do
    {id, properties, _} = parts(json)
    written(id, properties)
  end

  # What is no property of the block's is left out; one with a value that is not its own
  # is as the block has it.
  defp parts(json) do
    %{"id" => {:string, "minecraft:" <> name} = id} =
      take(json, [{"id", :required, &held(&1, "minecraft:block")}])

    default = Map.new(Blocks.properties(Blocks.default_state(name)))
    given = if is_map(json["properties"]), do: json["properties"], else: %{}

    properties =
      Map.new(Blocks.definitions(name), fn {property, values} ->
        value = given[property]
        {property, if(value in Tuple.to_list(values), do: value, else: default[property])}
      end)

    {id, properties, default}
  end

  defp written(id, properties) when properties == %{}, do: {:compound, %{"id" => id}}

  defp written(id, properties) do
    properties = {:compound, Map.new(properties, fn {k, v} -> {k, {:string, v}} end)}
    {:compound, %{"id" => id, "properties" => properties}}
  end

  # ## Predicates

  @doc "`BlockPredicate`"
  def predicate(json) do
    kind = type(json)
    typed(kind, take(json, tested(kind)))
  end

  # `StatePropertiesPredicate`: a value of a property, or its bounds. None are not written.
  defp properties(json) when json == %{}, do: nil
  defp properties(json), do: map(json, &string/1, &matched/1)

  defp matched(value) when is_binary(value), do: string(value)

  defp matched(json),
    do: object(json, [{"min", :optional, &string/1}, {"max", :optional, &string/1}])

  @here {:default, {:int_array, <<0::96>>}}

  defp near, do: {"offset", @here, &offset(&1, 16)}

  defp tested("matching_blocks"),
    do: [near(), {"blocks", :required, &holders(&1, "minecraft:block")}]

  defp tested("matching_block_tag"), do: [near(), {"tag", :required, &id/1}]

  defp tested("matching_fluids"),
    do: [
      near(),
      {"fluids", :required, &holders(&1, "minecraft:fluid")},
      {"state", :optional, &properties/1}
    ]

  defp tested("matching_biomes"),
    do: [{"biomes", :required, &holders(&1, "minecraft:worldgen/biome")}]

  defp tested("has_sturdy_face"),
    do: [near(), {"direction", :required, &one_of(&1, @faces)}]

  defp tested(kind) when kind in ~w(solid replaceable inside_world_bounds), do: [near()]
  defp tested("would_survive"), do: [near(), {"state", :required, &state/1}]

  defp tested(kind) when kind in ~w(any_of all_of),
    do: [{"predicates", :required, &list(&1, fn json -> predicate(json) end)}]

  defp tested("not"), do: [{"predicate", :required, &predicate/1}]
  defp tested("true"), do: []

  defp tested("unobstructed"), do: [{"offset", @here, &offset/1}]

  defp tested("height_range"),
    do: [{"min_inclusive", :required, &anchor/1}, {"max_inclusive", :required, &anchor/1}]

  defp tested("volume_match") do
    [
      {"min", :required, &offset(&1, 16)},
      {"max", :required, &offset(&1, 16)},
      {"match", :required, &predicate/1}
    ]
  end

  defp tested(other), do: unknown("block_predicate_type", other)

  # `VerticalAnchor`: one of these alone.
  defp anchor(json) do
    kinds = ~w(absolute above_bottom below_top relative_to_sea_level)

    case take(json, for(kind <- kinds, do: {kind, :optional, &height/1})) do
      anchor when map_size(anchor) == 1 -> {:compound, anchor}
      _ -> refuse("Not one vertical anchor: #{inspect(json)}")
    end
  end

  # One that is no height is as if it were not there, as another may be meant.
  defp height(json) do
    if is_number(json) and trunc(json) in @heights, do: int(json)
  end

  # ## Providers

  @doc "`BlockStateProvider`: the name of one there is, a state or one written here."
  def provider(json), do: holder(json, "minecraft:worldgen/block_state_provider", &direct/1)

  @doc "A provider written here, `BlockStateProvider.DIRECT_CODEC`: a state or one with a type."
  def direct(json) do
    case {attempt(fn -> full(json) end), attempt(fn -> typed_provider(json) end)} do
      {{:ok, _}, {:ok, _}} -> refuse("Both alternatives read successfully, can not pick one")
      {{:ok, state}, _} -> state
      {_, {:ok, provider}} -> provider
      {{:refused, _}, {:refused, reason}} -> refuse(reason)
    end
  end

  defp typed_provider(json) do
    case type(json) do
      "simple" ->
        json |> take([{"state", :required, &simple/1}]) |> Map.fetch!("state")

      kind ->
        typed(kind, take(json, provided(kind)))
    end
  end

  defp simple(json) when is_binary(json), do: full(%{"id" => json})
  defp simple(json), do: full(json)

  defp provided("weighted"), do: [{"entries", :required, &weighted(&1, fn s -> state(s) end)}]

  defp provided("rule_based") do
    rule =
      &object(&1, [
        {"if_true", :required, fn json -> predicate(json) end},
        {"then", :required, fn json -> provider(json) end}
      ])

    [{"fallback", :optional, &provider/1}, {"rules", :required, &list(&1, rule)}]
  end

  defp provided("rotated"),
    do: [{"state", :required, &provider/1}, {"direction", :optional, &one_of(&1, @faces)}]

  defp provided("randomized_int") do
    [
      {"source", :required, &provider/1},
      {"property", :required, &string/1},
      {"values", :required, &int_provider/1}
    ]
  end

  defp provided("random_block"),
    do: [{"blocks", :required, &holders(&1, "minecraft:block")}]

  defp provided("copy_properties"), do: [{"source", :required, &provider/1}]
  defp provided("noise"), do: [{"states", :required, &states/1} | noises()]

  defp provided("dual_noise") do
    [
      {"variety", :required, &variety/1},
      {"slow_noise", :required, &noise/1},
      {"slow_scale", :required, &positive_float/1}
      | provided("noise")
    ]
  end

  defp provided("noise_threshold") do
    [
      {"threshold", :required, &float_in(&1, -1.0, 1.0)},
      {"high_chance", :required, &float_in(&1, 0.0, 1.0)},
      {"default_state", :required, &state/1},
      {"low_states", :required, &states/1},
      {"high_states", :required, &states/1}
      | noises()
    ]
  end

  defp provided(other), do: unknown("block_state_provider_type", other)

  defp states([]), do: refuse("List must have contents")
  defp states(json), do: list(json, &state/1)

  defp noises do
    [
      {"seed", :required, &long/1},
      {"noise", :required, &noise/1},
      {"scale", :required, &positive_float/1}
    ]
  end

  # `NormalNoise.Parameters`
  defp noise(json) do
    {:compound, fields} =
      noise =
      object(json, [
        {"base_amplitude", {:default, double(1)}, &double_in(&1, 1.0e-5, 1_000_000.0)},
        {"base_octave", :required, &int(&1, -32..32)},
        {"octave_count", {:default, {:int, 1}}, &int(&1, 1..32)},
        {"normalize", {:default, {:byte, 1}},
         fn
           "legacy" -> {:string, "legacy"}
           json -> flag(json)
         end},
        {"amplitude_modifiers", {:default, list([], & &1)},
         &list(&1, fn n -> double_in(n, 0.0, 1_000_000.0) end)}
      ])

    {:int, count} = fields["octave_count"] || {:int, 1}
    given = length(json["amplitude_modifiers"] || [])

    if given not in [0, count],
      do: refuse("amplitude_modifiers had size #{given}, but octave_count was #{count}"),
      else: noise
  end

  # `InclusiveRange` of 1 to 64: a number, two of them or both by name.
  defp variety(json) do
    {{:int, low}, {:int, high}} =
      cond do
        is_number(json) ->
          {int(json), int(json)}

        is_list(json) ->
          json |> fixed(2, &int/1) |> List.to_tuple()

        true ->
          ends =
            take(json, for(key <- ~w(min_inclusive max_inclusive), do: {key, :required, &int/1}))

          {ends["min_inclusive"], ends["max_inclusive"]}
      end

    cond do
      low > high -> refuse("min_inclusive must be less than or equal to max_inclusive")
      low < 1 -> refuse("Range limit too low, expected at least 1 [#{low}-#{high}]")
      high > 64 -> refuse("Range limit too high, expected at most 64 [#{low}-#{high}]")
      low == high -> {:int, low}
      true -> list([low, high], &int/1)
    end
  end

  defp unknown(registry, name),
    do: refuse("Unknown registry key in minecraft:#{registry}: minecraft:#{name}")
end
