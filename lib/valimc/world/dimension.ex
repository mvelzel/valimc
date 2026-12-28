defmodule Valimc.World.Dimension do
  @moduledoc """
  The normal world preset's dimensions (VMC-026b): the overworld, the Nether
  and the End. `priv/worldgen/dimensions.json` says which dimension type and
  generator each has, the types are those in force (`Valimc.Data.Environment`,
  VMC-008c3).

  Each dimension is its own world: its own sections, stores, generation
  scheduler and generator. World routing (`Valimc.World`, the directory and
  registries, spatial topics, the player index) names a section by the
  dimension-explicit key `{dimension, sx, sz}` (VMC-077j), so equal coordinates
  of two dimensions never meet. Durable records name sections of the dimension
  whose store holds them. A process still works in one dimension at a time,
  its *context*, for the dimension's facts (build height, base profile, sky
  light): group processes and schedulers take theirs when they start, a
  connection takes its player's, and tasks carry it with `bind/1`.

  Every dimension's chunks are stored in the overworld's 24 sections (y −64
  to 319); the Nether's and the End's blocks (y 0 to 255) fill sections 4 to
  19 and the rest stays air. Packets send only the dimension's own sections.
  """
  alias Valimc.Data.{Environment, Grid}

  @ids Grid.levels()
  @context {__MODULE__, :current}

  def ids, do: @ids

  @doc "A dimension's stored code (0 overworld, 1 the Nether, 2 the End)."
  def code(dimension) when dimension in @ids,
    do: Enum.find_index(@ids, &(&1 == dimension))

  @doc "The calling process's dimension (the overworld unless set)."
  def current, do: Process.get(@context, :overworld)

  @doc "Make `dimension` the calling process's context; returns the previous one."
  def put(dimension) when dimension in @ids, do: Process.put(@context, dimension) || :overworld

  @doc "Run `fun` with `dimension` as the context, restoring the previous one."
  def within(dimension, fun) when dimension in @ids do
    previous = put(dimension)

    try do
      fun.()
    after
      put(previous)
    end
  end

  @doc """
  `fun` bound to the caller's context, for another process (a task) to run:
  the work stays in the dimension that started it.
  """
  def bind(fun) when is_function(fun, 0) do
    dimension = current()
    fn -> within(dimension, fun) end
  end

  def bind(fun) when is_function(fun, 1) do
    dimension = current()
    fn a -> within(dimension, fn -> fun.(a) end) end
  end

  @doc "The dimension's resource name, e.g. `minecraft:the_nether`."
  def name(dimension) when dimension in @ids, do: "minecraft:#{dimension}"

  @doc "The dimension of a resource name, or `:error`."
  def parse("minecraft:" <> id), do: parse(id)

  def parse(id) when is_binary(id) do
    case Enum.find(@ids, &(Atom.to_string(&1) == id)) do
      nil -> :error
      dimension -> {:ok, dimension}
    end
  end

  def parse(_), do: :error

  @doc """
  Where `dimension` keeps its files in the world folder `base`: the overworld
  at `base` itself, the others under `dimensions/minecraft/<name>` as vanilla's
  `DimensionType.getStorageFolder` lays them out.
  """
  def storage(nil, _dimension), do: nil
  def storage(base, :overworld), do: base

  def storage(base, dimension) when dimension in [:the_nether, :the_end],
    do: Path.join([base, "dimensions", "minecraft", Atom.to_string(dimension)])

  @doc "The dimension's facts: dimension type, bounds, generator and flags."
  def facts(dimension \\ current()) when dimension in @ids do
    case :persistent_term.get({__MODULE__, :facts}, nil) do
      nil ->
        load!()
        facts(dimension)

      facts ->
        Map.fetch!(facts, dimension)
    end
  end

  @doc """
  Works the facts out of the dimension types in force; one higher or deeper than the
  sections that hold every dimension is refused.
  """
  def load! do
    facts = load_facts()

    for {dimension, %{min_y: low, height: height, type: type}} <- facts,
        low < -64 or low + height > 320,
        do:
          raise(
            "#{name(dimension)} is of the dimension type #{type}, from #{low} to " <>
              "#{low + height} high; ValiMC keeps blocks from -64 to 320"
          )

    :persistent_term.put({__MODULE__, :facts}, facts)
  end

  @doc "The lowest block Y and the height of the dimension."
  def bounds(dimension \\ current()) do
    %{min_y: min_y, height: height} = facts(dimension)
    {min_y, height}
  end

  @doc "The dimension's sea level (its noise settings')."
  def sea_level(dimension \\ current()), do: facts(dimension).sea_level

  @doc "Whether a block Y is inside the dimension's build height."
  def in_height?(y, dimension \\ current()) when is_integer(y) do
    {min_y, height} = bounds(dimension)
    y >= min_y and y < min_y + height
  end

  @doc "The stored sections (of the overworld's 24) the dimension's height spans."
  def section_window(dimension \\ current()) do
    {min_y, height} = bounds(dimension)
    {div(min_y + 64, 16), div(height, 16)}
  end

  defp load_facts do
    json = Valimc.Worldgen.fact("dimensions")

    Map.new(@ids, fn dimension ->
      entry = Map.fetch!(json, name(dimension))

      type =
        Environment.dimension_type(entry["type"]) ||
          raise "#{name(dimension)} is of the dimension type #{entry["type"]}, which is not there"

      {dimension,
       %{
         type: entry["type"],
         type_id: Valimc.Protocol.Data.registry_id("minecraft:dimension_type", entry["type"]),
         min_y: type["min_y"],
         height: type["height"],
         logical_height: type["logical_height"],
         sky_light: type["has_skylight"],
         ceiling: type["has_ceiling"],
         fixed_time: type["has_fixed_time"] == true,
         dragon_fight: type["has_ender_dragon_fight"],
         coordinate_scale: type["coordinate_scale"],
         default_clock: type["default_clock"],
         noise_settings: entry["noise_settings"],
         biome_source: entry["biome_source"],
         sea_level: noise_sea_level(entry["noise_settings"])
       }}
    end)
  end

  defp noise_sea_level(settings) do
    Valimc.Worldgen.fact("noise_settings")
    |> Map.fetch!(settings)
    |> Map.fetch!("sea_level")
  end
end
