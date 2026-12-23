defmodule Valimc.World.Scoreboard.Saved do
  @moduledoc """
  The scoreboard's file (VMC-052b): vanilla's `ScoreboardSaveData`, gzip NBT
  `{data: {Objectives, PlayerScores, DisplaySlots, Teams}, DataVersion}`.
  ValiMC keeps the same form in its own world directory, so an import and an
  export convert nothing. Fields at their defaults are left out, as vanilla
  leaves them.
  """
  alias Valimc.Data.NBT
  alias Valimc.Storage.{DurableFile, Schema}
  alias Valimc.Text
  alias Valimc.World.Scoreboard.{Board, Criteria, Packets}

  @file_name "scoreboard.dat"
  @vanilla "data/minecraft/scoreboard.dat"
  @visibility %{
    always: "always",
    never: "never",
    hide_for_other_teams: "hideForOtherTeams",
    hide_for_own_team: "hideForOwnTeam"
  }
  @collision %{
    always: "always",
    never: "never",
    push_other_teams: "pushOtherTeams",
    push_own_team: "pushOwnTeam"
  }

  @doc "The file's path in a vanilla world."
  def vanilla_path, do: @vanilla

  @doc "The file's path in the ValiMC world at `base`."
  def path(base), do: Path.join(base, @file_name)

  @doc "Vanilla's names of the name tag and death message visibilities, by atom."
  def visibilities, do: @visibility

  @doc "Vanilla's names of the collision rules, by atom."
  def collisions, do: @collision

  @doc "The board in the file at `path`: `{:ok, board}` (empty without a file) or `{:error, reason}`."
  def read(path) do
    case File.read(path) do
      {:error, :enoent} ->
        {:ok, %Board{}}

      {:error, reason} ->
        {:error, {:scoreboard_unreadable, path, reason}}

      {:ok, bytes} ->
        with {:ok, root} <- NBT.read_compressed(bytes, :gzip),
             :ok <- known(root),
             {:ok, board} <- from_nbt(root) do
          {:ok, board}
        else
          {:error, {:newer_data_version, _} = reason} -> {:error, reason}
          _ -> {:error, {:invalid_scoreboard, path}}
        end
    end
  end

  # The format has not changed since the data versions ValiMC upgrades.
  defp known(root) do
    with {:ok, _} <- Valimc.Storage.DataFix.readable(:data, root), do: :ok
  end

  @doc "Write `board` to `path`, crash-safely."
  def write(path, board),
    do: DurableFile.write(path, NBT.write_compressed(to_nbt(board), :gzip))

  # ---- to NBT ----

  def to_nbt(board) do
    members = Enum.group_by(board.members, &elem(&1, 1), &elem(&1, 0))

    data = %{
      "Objectives" => list(board.objectives, fn {_, o} -> objective(o) end),
      "PlayerScores" =>
        NBT.list(
          for {holder, scores} <- Enum.sort(board.scores),
              {name, score} <- Enum.sort(scores),
              do: score(holder, name, score)
        ),
      "DisplaySlots" =>
        {:compound, Map.new(board.display, fn {slot, name} -> {slot, {:string, name}} end)},
      "Teams" => list(board.teams, fn {name, t} -> team(t, Map.get(members, name, [])) end)
    }

    {:compound, %{"data" => {:compound, data}, "DataVersion" => {:int, Schema.data_version()}}}
  end

  defp list(map, fun), do: map |> Enum.sort() |> Enum.map(fun) |> NBT.list()

  defp objective(o) do
    fields(%{
      "Name" => {:string, o.name},
      "CriteriaName" => unless_default({:string, o.criteria}, {:string, "dummy"}),
      "DisplayName" => o.display,
      "RenderType" => if(o.render == :hearts, do: {:string, "hearts"}),
      "display_auto_update" => if(o.auto, do: {:byte, 1}),
      "format" => format(o.format)
    })
  end

  defp score(holder, name, score) do
    fields(%{
      "Name" => {:string, holder},
      "Objective" => {:string, name},
      "Score" => unless_default({:int, score.value}, {:int, 0}),
      "Locked" => if(score.locked, do: {:byte, 1}),
      "display" => score.display,
      "format" => format(score.format)
    })
  end

  defp team(team, members) do
    empty = Text.empty()

    fields(%{
      "Name" => {:string, team.name},
      "DisplayName" => team.display,
      "TeamColor" => if(team.color, do: {:string, team.color}),
      "AllowFriendlyFire" => if(not team.friendly_fire, do: {:byte, 0}),
      "SeeFriendlyInvisibles" => if(not team.see_invisible, do: {:byte, 0}),
      "MemberNamePrefix" => unless_default(team.prefix, empty),
      "MemberNameSuffix" => unless_default(team.suffix, empty),
      "NameTagVisibility" => enum(team.nametag, @visibility),
      "DeathMessageVisibility" => enum(team.death, @visibility),
      "CollisionRule" => enum(team.collision, @collision),
      "Players" => if(members != [], do: NBT.list(Enum.map(members, &{:string, &1})))
    })
  end

  defp enum(:always, _names), do: nil
  defp enum(value, names), do: {:string, Map.fetch!(names, value)}

  defp unless_default(value, value), do: nil
  defp unless_default(value, _default), do: value

  defp format(nil), do: nil
  defp format(:blank), do: {:compound, %{"type" => {:string, "minecraft:blank"}}}

  defp format({:styled, style}),
    do: {:compound, Map.put(style, "type", {:string, "minecraft:styled"})}

  defp format({:fixed, contents}),
    do: {:compound, %{"type" => {:string, "minecraft:fixed"}, "value" => contents}}

  defp fields(map), do: {:compound, Map.reject(map, fn {_, value} -> value == nil end)}

  # ---- from NBT ----

  @doc "`{:ok, board}`, or `:error` for data vanilla would not have written."
  def from_nbt({:compound, %{"data" => {:compound, data}}}) do
    objectives = for {:compound, o} <- items(data["Objectives"]), do: read_objective(o)
    objectives = Map.new(objectives, &{&1.name, &1})
    known = &is_map_key(objectives, &1)

    scores =
      for {:compound, s} <- items(data["PlayerScores"]),
          name = string!(s["Objective"]),
          known.(name),
          reduce: %{} do
        scores ->
          holder = string!(s["Name"])
          Map.update(scores, holder, %{name => read_score(s)}, &Map.put(&1, name, read_score(s)))
      end

    display =
      for {slot, {:string, name}} <- compound(data["DisplaySlots"]),
          slot in Packets.slots(),
          known.(name),
          into: %{},
          do: {slot, name}

    teams = for {:compound, t} <- items(data["Teams"]), do: read_team(t)

    {:ok,
     %Board{
       objectives: objectives,
       scores: scores,
       display: display,
       teams: Map.new(teams, fn {team, _} -> {team.name, team} end),
       members: for({team, members} <- teams, m <- members, into: %{}, do: {m, team.name})
     }}
  catch
    :invalid -> :error
  end

  def from_nbt(_), do: :error

  defp read_objective(o) do
    {:ok, criteria} = Criteria.parse(string!(o["CriteriaName"] || {:string, "dummy"})) |> valid!()

    %{
      name: string!(o["Name"]),
      criteria: criteria,
      display: component!(o["DisplayName"]),
      render: if(o["RenderType"] == {:string, "hearts"}, do: :hearts, else: :integer),
      auto: flag(o["display_auto_update"], false),
      format: read_format(o["format"])
    }
  end

  defp read_score(s) do
    %{
      value: int(s["Score"]),
      locked: flag(s["Locked"], false),
      display: if(s["display"], do: component!(s["display"])),
      format: read_format(s["format"])
    }
  end

  defp read_team(t) do
    team = Board.new_team(string!(t["Name"]))

    team = %{
      team
      | display: component(t["DisplayName"], team.display),
        prefix: component(t["MemberNamePrefix"], team.prefix),
        suffix: component(t["MemberNameSuffix"], team.suffix),
        color: color(t["TeamColor"]),
        friendly_fire: flag(t["AllowFriendlyFire"], true),
        see_invisible: flag(t["SeeFriendlyInvisibles"], true),
        nametag: read_enum(t["NameTagVisibility"], @visibility),
        death: read_enum(t["DeathMessageVisibility"], @visibility),
        collision: read_enum(t["CollisionRule"], @collision)
    }

    {team, Enum.map(items(t["Players"]), &string!/1)}
  end

  defp read_format(nil), do: nil

  defp read_format({:compound, fields}) do
    case string!(fields["type"]) |> String.replace_prefix("minecraft:", "") do
      "blank" ->
        :blank

      "styled" ->
        {:ok, style} =
          Text.Codec.decode_style({:compound, Map.delete(fields, "type")}) |> valid!()

        {:styled, style}

      "fixed" ->
        {:fixed, component!(fields["value"])}

      _ ->
        throw(:invalid)
    end
  end

  defp read_format(_), do: throw(:invalid)

  defp read_enum(nil, _names), do: :always

  defp read_enum({:string, name}, names) do
    case Enum.find(names, &(elem(&1, 1) == name)) do
      {value, _} -> value
      nil -> throw(:invalid)
    end
  end

  defp color(nil), do: nil

  defp color({:string, color}),
    do: if(color in Criteria.colors(), do: color, else: throw(:invalid))

  defp component(nil, default), do: default
  defp component(tag, _default), do: component!(tag)

  defp component!(nil), do: throw(:invalid)
  defp component!(tag), do: tag |> Text.Codec.decode() |> valid!() |> elem(1)

  defp valid!({:ok, _} = ok), do: ok
  defp valid!(_), do: throw(:invalid)

  defp string!({:string, text}), do: text
  defp string!(_), do: throw(:invalid)

  defp int({type, value}) when type in [:byte, :short, :int, :long], do: value
  defp int(_), do: 0

  defp flag({type, value}, _default) when type in [:byte, :short, :int], do: value != 0
  defp flag(_, default), do: default

  defp items({:list, _} = list), do: NBT.items(list)
  defp items(_), do: []

  defp compound({:compound, fields}), do: fields
  defp compound(_), do: %{}
end
