defmodule Valimc.Protocol.RegistryFormats.Dialog do
  @moduledoc """
  A dialog's file (VMC-008c6). `Valimc.Text.Dialog` reads it as the tag a command would
  write; what JSON tells apart and a tag does not, true and false from numbers, is
  looked at here.
  """
  import Valimc.Protocol.RegistryFormats.Reader
  alias Valimc.Text

  @flags ~w(can_close_with_escape pause show_decorations show_tooltip label_visible)
  @numbers ~w(width height columns button_width max_length max_lines start end step)
  @texts ~w(title external_title label tooltip contents display)
  # Read by codecs of their own, or by none.
  @others ~w(item additions payload)

  @doc "`Dialog.DIRECT_CODEC`"
  def read(json) do
    plainly(json)

    case Text.Dialog.canonical(Text.from_json(json)) do
      {:ok, dialog} -> dialog
      {:error, reason} -> refuse(reason)
    end
  end

  defp plainly(%{} = json) do
    for {key, value} <- json, value != nil do
      cond do
        key in @flags -> flag(value)
        key in @numbers -> number!(value)
        key == "initial" and kind(json) == "number_range" -> number!(value)
        key == "initial" -> if not is_binary(value), do: flag(value)
        key in @texts -> flags(value)
        key in @others -> :ok
        true -> plainly(value)
      end
    end
  end

  defp plainly(list) when is_list(list), do: Enum.each(list, &plainly/1)
  defp plainly(_json), do: :ok

  defp kind(%{"type" => "minecraft:" <> name}), do: name
  defp kind(json), do: json["type"]

  defp number!(flag) when is_boolean(flag), do: refuse("Not a number: #{flag}")
  defp number!(_json), do: :ok
end
