defmodule Valimc.Text.SavedData do
  @moduledoc """
  What vanilla saves of each entity and block entity type (VMC-053q1), from
  `priv/registry/saved_data.json` (`SavedDataOracle`): the compound of a fresh
  one, and every name its loading reads. Commands that read data begin with the
  first, so that what ValiMC does not model shows vanilla's default; commands
  that write data drop the names not among the second, as loading does.
  """
  alias Valimc.Data.Facts
  alias Valimc.Text.{Reader, Snbt}

  # Read only behind another name, or by what ValiMC reads of its own accord.
  @behind ~w(home_pos ConversionPlayer)

  @doc "`%{saved: fields, names: names}` of entity type `type`."
  def entity(type), do: type("entities", type)

  @doc "`%{saved: fields, names: names}` of block entity type `type`."
  def block_entity(type), do: type("block_entities", type)

  defp type(kind, type) do
    key = {__MODULE__, kind, type}

    with nil <- :persistent_term.get(key, nil) do
      facts = Facts.read!("registry/saved_data.json")[kind][type]

      {{:compound, saved}, _} =
        Snbt.parse_compound(Reader.new((facts && facts["saved"]) || "{}"))

      row = %{saved: saved, names: MapSet.new(((facts && facts["names"]) || []) ++ @behind)}
      :persistent_term.put(key, row)
      row
    end
  end
end
