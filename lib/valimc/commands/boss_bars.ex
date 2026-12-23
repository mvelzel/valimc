defmodule Valimc.Commands.BossBars do
  @moduledoc "`/bossbar` (`BossBarCommands`, VMC-053q3), over `Valimc.World.BossBars`."
  alias Valimc.Commands.{ComponentResolver, Feedback, Source, Targets}
  alias Valimc.Player.PlayerList
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.BossBars
  alias Valimc.World.BossBars.Bar

  def suggest(_path, _arguments, _source), do: {:resources, BossBars.ids()}

  def bossbar(%{"id" => id, "name" => name, literals: ["add"]}, source) do
    case BossBars.create(id, ComponentResolver.resolve(name, source)) do
      {:ok, bar} -> say(source, "create.success", [Bar.display_name(bar)])
      :exists -> fail!("create.failed", [id])
    end

    length(BossBars.all())
  end

  def bossbar(%{"id" => id, literals: ["remove"]}, source) do
    case BossBars.remove(id) do
      {:ok, bar} -> say(source, "remove.success", [Bar.display_name(bar)])
      :unknown -> unknown!(id)
    end

    length(BossBars.all())
  end

  def bossbar(%{literals: ["list"]}, source) do
    bars = BossBars.all()

    message =
      case bars do
        [] -> message("list.bars.none", [])
        bars -> message("list.bars.some", [length(bars), names(bars, &Bar.display_name/1)])
      end

    Feedback.success(source, message, false)
    length(bars)
  end

  def bossbar(%{"id" => id, literals: ["get", field]}, source) do
    bar = bar!(id)

    case field do
      "visible" ->
        say(source, "get.visible.#{shown(bar.visible)}", [Bar.display_name(bar)])
        if bar.visible, do: 1, else: 0

      "players" ->
        # Those it names that are here.
        players = Enum.filter(PlayerList.all(), &(&1.uuid in bar.players))
        said_players(source, "get.players", bar, players)
        length(players)

      number ->
        value = Map.fetch!(bar, if(number == "max", do: :max, else: :value))
        say(source, "get.#{number}", [Bar.display_name(bar), value])
        value
    end
  end

  def bossbar(%{"id" => id, literals: ["set", field | rest]} = arguments, source) do
    bar!(id)
    set(field, rest, id, arguments, source)
  end

  defp set("name", _, id, %{"name" => name}, source) do
    bar = set!(id, :name, ComponentResolver.resolve(name, source), "name.unchanged")
    say(source, "set.name.success", [Bar.display_name(bar)])
    0
  end

  defp set("color", [color], id, _arguments, source) do
    bar = set!(id, :color, color, "color.unchanged")
    say(source, "set.color.success", [Bar.display_name(bar)])
    0
  end

  defp set("style", [overlay], id, _arguments, source) do
    bar = set!(id, :overlay, overlay, "style.unchanged")
    say(source, "set.style.success", [Bar.display_name(bar)])
    0
  end

  defp set("visible", _, id, %{"visible" => visible}, source) do
    bar = set!(id, :visible, visible, "visibility.unchanged.#{shown(visible)}")
    say(source, "set.visible.success.#{shown(visible)}", [Bar.display_name(bar)])
    0
  end

  defp set("players", _, id, arguments, source) do
    players = if s = arguments["targets"], do: Targets.players(source, s), else: []
    bar = set!(id, :players, MapSet.new(players, & &1.uuid), "players.unchanged")
    said_players(source, "set.players.success", bar, players)
    length(players)
  end

  defp set(number, _, id, arguments, source) do
    value = Map.fetch!(arguments, number)
    field = if number == "max", do: :max, else: :value
    bar = set!(id, field, value, "#{number}.unchanged")
    say(source, "set.#{number}.success", [Bar.display_name(bar), value])
    value
  end

  @doc "The bar `id`, or `commands.bossbar.unknown`."
  def bar!(id), do: BossBars.get(id) || unknown!(id)

  defp unknown!(id), do: fail!("unknown", [id])

  defp set!(id, field, value, unchanged) do
    case BossBars.set(id, field, value) do
      {:ok, bar} -> bar
      :unchanged -> fail!("set." <> unchanged, [])
      :unknown -> unknown!(id)
    end
  end

  defp said_players(source, key, bar, []),
    do: say(source, key <> ".none", [Bar.display_name(bar)])

  defp said_players(source, key, bar, players) do
    names = names(players, &Source.display_name/1)
    say(source, key <> ".some", [Bar.display_name(bar), length(players), names])
  end

  # `ComponentUtils.formatList`.
  defp names(items, name), do: items |> Enum.map(name) |> Text.join()

  defp shown(true), do: "visible"
  defp shown(false), do: "hidden"

  defp fail!(key, arguments), do: Error.fail!("commands.bossbar." <> key, arguments)
  defp message(key, arguments), do: Text.translatable("commands.bossbar." <> key, arguments)
  defp say(source, key, arguments), do: Feedback.success(source, message(key, arguments), true)
end
