defmodule Valimc.World.BossBars.Bar do
  @moduledoc """
  One boss bar of `/bossbar` (`CustomBossEvent`, VMC-053q3): its fields, what
  a client that sees it is sent as they change, and vanilla's saved form.
  `uuid` names it to the clients and is new at every start.
  """
  alias Valimc.Data.{Float32, NBT}
  alias Valimc.Protocol.BossPackets
  alias Valimc.Text

  # In the order of their network ids, colours with their chat colour.
  @colors ~w(pink blue red green yellow purple white)
  @chat %{
    "pink" => "red",
    "blue" => "blue",
    "red" => "dark_red",
    "green" => "green",
    "yellow" => "yellow",
    "purple" => "dark_blue",
    "white" => "white"
  }
  @overlays ~w(progress notched_6 notched_10 notched_12 notched_20)

  defstruct [
    :id,
    :uuid,
    :name,
    color: "white",
    overlay: "progress",
    visible: true,
    value: 0,
    max: 100,
    darken: false,
    music: false,
    fog: false,
    players: MapSet.new()
  ]

  def new(id, name), do: %__MODULE__{id: id, uuid: :crypto.strong_rand_bytes(16), name: name}

  @doc "`CustomBossEvent.getDisplayName`."
  def display_name(%{id: id} = bar) do
    Text.translatable("chat.square_brackets", [bar.name])
    |> Text.style([
      {"color", @chat[bar.color]},
      {"hover_event", Text.show_text(Text.literal(id))},
      {"insertion", id}
    ])
  end

  @doc "How far it is filled, 0 to 1."
  def progress(%{max: 0, value: value}), do: if(value > 0, do: 1.0, else: 0.0)

  def progress(%{value: value, max: max}),
    do: Float32.round(Float32.round(value * 1.0) / max) |> max(0.0) |> min(1.0)

  @doc "The packet that shows it."
  def add(bar) do
    BossPackets.add(bar.uuid, bar.name, progress(bar), color(bar), overlay(bar), flags(bar))
  end

  @doc "The packet that takes it away."
  def remove(bar), do: BossPackets.remove(bar.uuid)

  @doc "What a client that sees `old` is sent to see `new`, both visible."
  def updates(old, new) do
    [
      progress(old) != progress(new) && BossPackets.progress(new.uuid, progress(new)),
      old.name != new.name && BossPackets.name(new.uuid, new.name),
      {old.color, old.overlay} != {new.color, new.overlay} &&
        BossPackets.style(new.uuid, color(new), overlay(new))
    ]
    |> Enum.filter(& &1)
  end

  defp color(bar), do: Enum.find_index(@colors, &(&1 == bar.color))
  defp overlay(bar), do: Enum.find_index(@overlays, &(&1 == bar.overlay))

  defp flags(bar) do
    for({true, bit} <- [{bar.darken, 1}, {bar.music, 2}, {bar.fog, 4}], do: bit) |> Enum.sum()
  end

  @doc "Its saved compound (`CustomBossEvent.Packed`), without what has its default."
  def to_nbt(bar) do
    players = bar.players |> Enum.sort() |> Enum.map(&{:int_array, &1})

    fields = [
      {"Visible", bar.visible, {:byte, 1}},
      {"Value", bar.value != 0, {:int, bar.value}},
      {"Max", bar.max != 100, {:int, bar.max}},
      {"Color", bar.color != "white", {:string, bar.color}},
      {"Overlay", bar.overlay != "progress", {:string, bar.overlay}},
      {"DarkenScreen", bar.darken, {:byte, 1}},
      {"PlayBossMusic", bar.music, {:byte, 1}},
      {"CreateWorldFog", bar.fog, {:byte, 1}},
      {"Players", players != [], NBT.list(players)}
    ]

    {:compound, for({name, true, tag} <- fields, into: %{"Name" => bar.name}, do: {name, tag})}
  end

  @doc "`{:ok, bar}` of a saved compound, or `:error`."
  def from_nbt(id, {:compound, %{"Name" => name} = fields}) do
    with {:ok, name} <- Text.Codec.decode(name) do
      {:ok,
       %{
         new(id, name)
         | color: one_of(fields["Color"], @colors, "white"),
           overlay: one_of(fields["Overlay"], @overlays, "progress"),
           visible: flag(fields["Visible"]),
           value: int(fields["Value"], 0),
           max: int(fields["Max"], 100),
           darken: flag(fields["DarkenScreen"]),
           music: flag(fields["PlayBossMusic"]),
           fog: flag(fields["CreateWorldFog"]),
           players: players(fields["Players"])
       }}
    else
      _ -> :error
    end
  end

  def from_nbt(_id, _tag), do: :error

  defp one_of({:string, name}, names, default), do: if(name in names, do: name, else: default)
  defp one_of(_none, _names, default), do: default

  defp flag({:byte, value}), do: value != 0
  defp flag(_none), do: false

  defp int({:int, value}, _default), do: value
  defp int(_none, default), do: default

  defp players({:list, _} = list),
    do: for({:int_array, <<uuid::binary-16>>} <- NBT.items(list), into: MapSet.new(), do: uuid)

  defp players(_none), do: MapSet.new()
end
