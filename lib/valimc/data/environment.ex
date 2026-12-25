defmodule Valimc.Data.Environment do
  @moduledoc """
  Environment attributes and what sets them (VMC-008c3): each attribute's type, default,
  bounds and flags (`EnvironmentAttributes`), what weather makes of them, and the timelines
  and dimension types there are, those of the world's packs among them
  (`priv/registry/environment.json`, `EnvironmentOracle`).

  A timeline moves attributes with a clock and marks times of it by name; a dimension type
  says how high a dimension is, which clock and timelines it follows, and its attributes.
  Both are in the form of their files.
  """
  use Valimc.Data.Facts, "registry/environment.json"
  use Valimc.Data.Tags
  alias Valimc.Data.{TagFacts, Tags}

  @doc "`%{\"type\", \"default\", \"synced\", \"positional\", …}` of an attribute, or nil."
  def attribute(name), do: @facts["attributes"][name]

  @doc "The names of the activities a villager's schedule may have."
  def activities, do: @facts["activities"]

  tagged(known_timelines(tags),
    do: TagFacts.read!("registry/environment.json", tags)["timelines"]
  )

  tagged(dimension_types(tags),
    do: TagFacts.read!("registry/environment.json", tags)["dimension_types"]
  )

  # A clock's markers are of its timelines, no two of which mark the same (`together/1`).
  tagged markers(tags) do
    for {_name, timeline} <- TagFacts.read!("registry/environment.json", tags)["timelines"],
        {marker, info} <- timeline["time_markers"] || %{},
        into: %{} do
      {ticks, shown} =
        if is_map(info), do: {info["ticks"], info["show_in_commands"]}, else: {info, false}

      {{timeline["clock"], marker},
       %{ticks: ticks, period: timeline["period_ticks"], shown: shown == true}}
    end
  end

  @doc "The timelines by name."
  def timelines, do: known_timelines()

  @doc "The timeline `name`, or nil."
  def timeline(name), do: known_timelines()[name]

  @doc "The dimension type `name`, or nil."
  def dimension_type(name), do: dimension_types()[name]

  @doc "The mark `name` of `clock`: `%{ticks, period, shown}`, or nil."
  def marker(clock, name), do: markers()[{clock, name}]

  @doc "The marks of `clock` that `/time set` suggests."
  def shown_markers(clock),
    do: for({{^clock, name}, %{shown: true}} <- markers(), do: name)

  @doc "Whether `clock` at `ticks` is at `marker` (`ClockTimeMarker.occursAt`)."
  def at?(%{period: nil, ticks: at}, ticks), do: at == ticks
  def at?(%{period: period, ticks: at}, ticks), do: at == rem(ticks, period)

  @doc "The time a clock at `ticks` moves on to for `marker` (`resolveTimeToMoveTo`)."
  def next(%{period: nil, ticks: at}, _ticks), do: at

  def next(%{period: period, ticks: at}, ticks) do
    ahead = at - rem(ticks, period)
    ticks + if(ahead > 0, do: ahead, else: period + ahead)
  end

  @doc """
  The timelines that mark a time of a clock another one marks too
  (`Timeline.validateRegistry`), of all there are by name: `[{name, marker, clock}]`.
  """
  def marked_twice(timelines) do
    timelines
    |> Enum.sort()
    |> Enum.flat_map(fn {name, timeline} ->
      for {marker, _} <- timeline["time_markers"] || %{},
          do: {name, marker, timeline["clock"]}
    end)
    |> Enum.group_by(fn {_name, marker, clock} -> {marker, clock} end)
    |> Enum.flat_map(fn {_, [_first | again]} -> again end)
  end

  @doc "The timelines `type` follows, by name."
  def followed(tags \\ Tags.current(), type) do
    case type["timelines"] do
      nil -> []
      "#" <> tag -> for id <- tags["minecraft:timeline"][tag] || [], do: name(tags, id)
      names -> List.wrap(names)
    end
  end

  defp name(tags, id), do: Valimc.Data.Registries.name(tags, "minecraft:timeline", id)
end
