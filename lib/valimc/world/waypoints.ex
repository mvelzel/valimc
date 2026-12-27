defmodule Valimc.World.Waypoints do
  @moduledoc """
  The waypoints the locator bar shows (VMC-097g, vanilla's
  `ServerWaypointManager.waypoints`): one table of the entities that transmit
  one, in every dimension. Whoever owns an entity writes its row (a player's
  session, a mob's section); each connection reads its dimension's rows,
  packed once for all of them (`packed/2`), and works out its own bar
  (`Valimc.Session.LocatorBar`). No process holds the pairs.

  A row is

      {{dimension, uuid}, source, life, made, position, range, spectator, icon, riders}

  - `source`: who writes it, a player's connection or `{:section, key}`. Only
    the rows of a source that ended are deleted for it, so an entity's next
    owner may write before the last one takes its row away.
  - `life` is `{entity, count, own icon}` (`default_icon/0`). It changes where
    vanilla forgets the waypoint and tracks another: connections drop it and
    start over. `made` changes where vanilla makes
    its connections again.
  - `range` is the transmit range, `icon` is `{style, colour}`, the colour RGB
    or nil for the client's own choice, and `riders` the players riding it.
  """
  alias Valimc.Data.NBT
  alias Valimc.Protocol.Wire
  alias Valimc.Text.{Codec, Identifier}
  alias Valimc.World.Scoreboard

  @table __MODULE__
  @packs Module.concat(__MODULE__, Packs)
  @default_style "minecraft:default"
  # A black team's, which would not show on the bar.
  @black 0x303030

  @doc "Create the table; the application owns it."
  def init! do
    :ets.new(@table, [
      :named_table,
      :public,
      :ordered_set,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.new(@packs, [:named_table, :public, read_concurrency: true])

    if :persistent_term.get(@table, nil) == nil,
      do: :persistent_term.put(@table, :atomics.new(1, signed: false))

    :ok
  end

  @doc "How many entities transmit a waypoint."
  def count, do: :ets.info(@table, :size)

  # Another number after every change of a row: a reader that asks before it reads
  # the rows knows by it that nothing changed since.
  defp revision, do: :atomics.get(:persistent_term.get(@table), 1)

  defp changed, do: :atomics.add(:persistent_term.get(@table), 1, 1)

  @doc "The rows of `dimension`, by uuid."
  def rows(dimension),
    do: :ets.select(@table, [{{{dimension, :_}, :_, :_, :_, :_, :_, :_, :_, :_}, [], [:"$_"]}])

  @doc """
  The rows of `dimension` as native code reads them (`valimc_core::waypoints`):
  `{revision, binary}`, another revision once they changed. They may be as they
  were `age` ms ago: hundreds of players change their rows one after another,
  and whoever looks in between need not pack them all anew.
  """
  def packed(dimension, age) do
    revision = revision()
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@packs, dimension) do
      [{_, last, made, binary}] when last == revision or now - made < age ->
        {last, binary}

      _ ->
        binary = for row <- rows(dimension), into: <<>>, do: pack(row)
        :ets.insert(@packs, {dimension, revision, now, binary})
        {revision, binary}
    end
  end

  # Of `life` and `made`, and of the rest but its place, only whether they are
  # others than before counts. The icon is as `ClientboundTrackedWaypointPacket` has it.
  defp pack({{_, uuid}, _, life, made, {x, y, z}, range, spectator, {style, color}, riders}) do
    color = if color, do: <<1, color::24>>, else: <<0>>
    icon = IO.iodata_to_binary([Wire.string(style), color])

    facts = hash({range, spectator, icon, riders})

    <<uuid::binary-16, hash(life)::32, hash(made)::32, facts::32, x::float-64, y::float-64,
      z::float-64, range::float-64, if(spectator, do: 1, else: 0), byte_size(icon)::16,
      icon::binary, length(riders)::16, IO.iodata_to_binary(riders)::binary>>
  end

  defp hash(term), do: :erlang.phash2(term, 0x100000000)

  @doc "Write an entity's row."
  def put(row) do
    :ets.insert(@table, row)
    changed()
  end

  @doc "Delete the row of `key` (`{dimension, uuid}`) if `source` wrote it."
  def delete(key, source), do: delete_rows(key, source)

  @doc "Delete every row of a `source` that ended."
  def drop(source), do: delete_rows({:_, :_}, source)

  defp delete_rows(key, source) do
    :ets.match_delete(@table, {key, source, :_, :_, :_, :_, :_, :_, :_})
    changed()
  end

  @doc """
  The icon shown (`Waypoint.Icon.cloneAndAssignStyle`) of an entity whose own
  is `own` and who is on the scoreboard as `name`: its own colour, else its
  team's.
  """
  def icon(%{style: style, color: nil}, name), do: {style, team_color(Scoreboard.team_of(name))}
  def icon(%{style: style, color: color}, _name), do: {style, Bitwise.band(color, 0xFFFFFF)}

  defp team_color(%{color: "black"}), do: @black
  defp team_color(%{color: color}) when color != nil, do: Codec.rgb(color)
  defp team_color(_team), do: nil

  @doc "An entity's own icon as it is made; `color` is the int its data keeps, or nil."
  def default_icon, do: %{style: @default_style, color: nil}

  @doc "`icon` with `/waypoint`'s change."
  def change_icon(icon, {:style, style}), do: %{icon | style: style || @default_style}
  def change_icon(icon, {:color, color}), do: %{icon | color: color}

  @doc "Whether `icon` is one an entity may keep."
  def valid_icon?(%{style: style, color: color} = icon) when map_size(icon) == 2,
    do: is_binary(style) and (color == nil or color in -0x80000000..0x7FFFFFFF)

  def valid_icon?(_icon), do: false

  @doc "The icon an entity's data keeps (`locator_bar_icon`); one as it is made for no valid one."
  def read_icon({:compound, %{"style" => {:string, style}} = fields}) do
    with {:ok, style} <- Identifier.parse(style),
         {:ok, color} <- read_color(fields["color"]),
         do: %{style: style, color: color},
         else: (_ -> default_icon())
  end

  def read_icon(_none), do: default_icon()

  # `ExtraCodecs.RGB_COLOR_CODEC`: an int, or red, green and blue up to 1.
  defp read_color(nil), do: {:ok, nil}

  defp read_color({:list, _} = list) do
    case for part <- NBT.items(list), do: NBT.to_double(part) do
      [r, g, b] when is_float(r) and is_float(g) and is_float(b) ->
        <<color::signed-32>> = <<255, floor(r * 255), floor(g * 255), floor(b * 255)>>
        {:ok, color}

      _ ->
        :error
    end
  end

  defp read_color(tag) do
    case NBT.to_integer(tag, 32) do
      nil -> :error
      color -> {:ok, color}
    end
  end

  @doc "The data of `icon`, nil for one as an entity is made."
  def write_icon(%{style: @default_style, color: nil}), do: nil

  def write_icon(%{style: style, color: color}) do
    fields = %{"style" => {:string, style}}
    {:compound, if(color, do: Map.put(fields, "color", {:int, color}), else: fields)}
  end
end
