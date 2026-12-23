defmodule Valimc.Player.Advancements.Packets do
  @moduledoc "The packets of a player's advancements (VMC-052c)."
  alias Valimc.Player.Advancements.{Facts, Progress}
  alias Valimc.Protocol.{Packets, Wire}

  @doc """
  `ClientboundUpdateAdvancementsPacket`: the advancements `added` and `removed`
  (ids), and the progress of those `told`; `reset` clears what the client had,
  `toasts` is whether it shows them.
  """
  def update(reset, added, removed, told, progress, toasts) do
    Packets.packet("update_advancements", [
      flag(reset),
      Wire.varint(length(added)),
      Enum.map(added, &Facts.fetch!(&1).entry),
      Wire.varint(length(removed)),
      Enum.map(removed, &Wire.string/1),
      Wire.varint(length(told)),
      Enum.map(told, &progress(&1, Progress.criteria(progress, &1))),
      flag(toasts)
    ])
  end

  defp progress(id, obtained) do
    criteria = Facts.fetch!(id).criteria

    [
      Wire.string(id),
      Wire.varint(length(criteria)),
      for name <- criteria do
        case obtained do
          %{^name => at} -> [Wire.string(name), 1, <<at * 1000::signed-64>>]
          _ -> [Wire.string(name), 0]
        end
      end
    ]
  end

  @doc "`ClientboundSelectAdvancementsTabPacket`: the tab of a root, or none."
  def tab(nil), do: Packets.packet("select_advancements_tab", [0])
  def tab(id), do: Packets.packet("select_advancements_tab", [1, Wire.string(id)])

  defp flag(true), do: 1
  defp flag(false), do: 0
end
