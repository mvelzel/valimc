defmodule Valimc.Player.Advancements.Progress do
  @moduledoc """
  A player's progress in advancements (VMC-052c), as a value:
  `%{group => %{advancement id => %{criterion => seconds}}}`, only what is
  obtained, with the Unix time it was. The groups are
  `Valimc.Player.Advancements.Facts`' and split what the player's file keeps,
  so that an award writes a small record.

  Also vanilla's file of it (`players/advancements/<uuid>.json`), and which
  advancements a player's progress shows (`AdvancementVisibilityEvaluator`).
  """
  alias Valimc.Player.Advancements.Facts

  @type t :: %{String.t() => %{String.t() => %{String.t() => integer}}}

  @doc "The criteria obtained of advancement `id`."
  def criteria(progress, id) do
    case progress do
      %{} when progress == %{} -> %{}
      _ -> progress |> Map.get(Facts.group(id), %{}) |> Map.get(id, %{})
    end
  end

  @doc "Whether advancement `id` is done: each requirement has a criterion obtained."
  def done?(progress, id), do: complete?(Facts.get(id), criteria(progress, id))

  # A pack's that is gone is not done.
  defp complete?(advancement, criteria) when advancement == nil or criteria == %{}, do: false

  defp complete?(%{requirements: requirements}, criteria),
    do:
      requirements != [] and
        Enum.all?(requirements, fn names -> Enum.any?(names, &is_map_key(criteria, &1)) end)

  @doc "Whether `criterion` of `id` still listens."
  def listens?(progress, id, criterion) do
    criteria = criteria(progress, id)

    not is_map_key(criteria, criterion) and
      not complete?(Facts.get(id), criteria)
  end

  @doc "`progress` with the criteria of `id` obtained, no other."
  def put(progress, id, criteria) do
    group = Facts.group(id)
    members = Map.get(progress, group, %{})

    members =
      if criteria == %{}, do: Map.delete(members, id), else: Map.put(members, id, criteria)

    if members == %{}, do: Map.delete(progress, group), else: Map.put(progress, group, members)
  end

  @doc "The advancements a client may be shown with any criterion obtained."
  def started(progress),
    do: for({_, members} <- progress, {id, _} <- members, Facts.vanilla(id), do: id)

  @doc "Whether `progress` is one a player may have."
  def valid?(progress) when is_map(progress) do
    Enum.all?(progress, fn {group, members} ->
      is_map(members) and members != %{} and
        Enum.all?(members, fn {id, criteria} ->
          is_binary(id) and is_map(criteria) and criteria != %{} and Facts.group(id) == group and
            Enum.all?(criteria, fn {name, at} -> known?(id, name) and is_integer(at) end)
        end)
    end)
  end

  def valid?(_), do: false

  # Packs come and go; what a player obtained in one's stays.
  defp known?(id, name) do
    case Facts.vanilla(id) do
      nil -> is_binary(name)
      %{criteria: criteria} -> name in criteria
    end
  end

  ## What the client is shown

  @doc """
  The advancements of the tree of `root` that `progress` shows: those done or
  with a descendant done, and those at most two steps below one that is done,
  unless it or one between is hidden or has no display.
  """
  def visible(progress, root) do
    {_, shown} = visible(progress, root, [], [])
    shown
  end

  defp visible(progress, id, above, shown) do
    %{type: type, hidden: hidden} = Facts.fetch!(id)
    done = done?(progress, id)

    rule =
      cond do
        type == nil -> :hide
        done -> :show
        hidden -> :hide
        true -> :no_change
      end

    above = Enum.take([rule | above], 3)

    {any, shown} =
      Enum.reduce(Facts.shown_children(id), {done, shown}, fn child, {any, shown} ->
        {below, shown} = visible(progress, child, above, shown)
        {any or below, shown}
      end)

    if any or Enum.find(above, &(&1 != :no_change)) == :show,
      do: {any, [id | shown]},
      else: {any, shown}
  end

  ## Vanilla's file

  @doc "The path of a player's advancements in a vanilla world."
  def file(uuid),
    do: Path.join("players/advancements", Valimc.Data.UUID.to_string(uuid) <> ".json")

  @doc """
  The progress of a player new to this world in the vanilla world it was
  imported from, whose files the import kept.
  """
  def imported(uuid) do
    with base when base != nil <- Valimc.config(:world_path, uuid),
         {:ok, text} <- File.read(Path.join([base, "vanilla", file(uuid)])) do
      decode(text)
    else
      _ -> %{}
    end
  end

  @doc """
  `PlayerAdvancements.save`: progress as vanilla's file holds it. Whether one of
  a pack that is not loaded is done stays out; vanilla works it out on reading.
  """
  def encode(progress) do
    rows =
      for {_, members} <- progress,
          {id, criteria} <- members,
          into: %{} do
        row = %{"criteria" => Map.new(criteria, fn {name, at} -> {name, date(at)} end)}
        {id, if(Facts.get(id), do: Map.put(row, "done", done?(progress, id)), else: row)}
      end

    rows
    |> Map.put("DataVersion", Valimc.Storage.Schema.data_version())
    |> Jason.encode!(pretty: true)
  end

  @doc """
  The progress in a file's text, as vanilla reads it: a file that is not
  right in every part holds none, and what is right but names no advancement
  or criterion there is falls out. With `:all`, for an import, whose packs are not
  loaded, advancements that are none of vanilla's stay.
  """
  def decode(text, which \\ :known) do
    with {:ok, %{} = rows} <- Jason.decode(text) do
      rows
      |> Map.delete("DataVersion")
      |> Enum.reduce(%{}, fn {id, row}, progress ->
        {:ok, id} = Valimc.Text.Identifier.parse(id)
        criteria = criteria!(row)

        case Facts.get(id) do
          nil when which == :all and criteria != %{} -> put(progress, id, criteria)
          nil -> progress
          %{criteria: known} -> put(progress, id, Map.take(criteria, known))
        end
      end)
    else
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp criteria!(%{} = row) do
    true = Map.get(row, "done", true) in [true, false]
    %{} = criteria = Map.get(row, "criteria", %{})
    Map.new(criteria, fn {name, text} -> {name, seconds!(text)} end)
  end

  # `yyyy-MM-dd HH:mm:ss Z`, the zone as `+0100`; written in UTC.
  defp date(at), do: Calendar.strftime(DateTime.from_unix!(at), "%Y-%m-%d %H:%M:%S +0000")

  defp seconds!(
         <<date::binary-size(10), " ", time::binary-size(8), " ", sign, hours::binary-size(2),
           minutes::binary-size(2)>>
       )
       when sign in [?+, ?-] do
    offset = String.to_integer(hours) * 3600 + String.to_integer(minutes) * 60
    offset = if sign == ?+, do: offset, else: -offset
    {:ok, at} = DateTime.new(Date.from_iso8601!(date), Time.from_iso8601!(time))
    DateTime.to_unix(at) - offset
  end
end
