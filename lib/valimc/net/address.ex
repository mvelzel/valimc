defmodule Valimc.Net.Address do
  @moduledoc """
  The address a client says it was given (vanilla's `ServerConnectionDetails`): a host
  that may be followed by properties, `play.example.com?_id=friends&_o=example.com:25565`.
  `allowed-connection-ids` lets in only who names one of its ids.
  """

  @doc "Whether a client that was given `host` may come in."
  def accepted?(host) do
    case Valimc.config(:allowed_connection_ids) do
      "" -> true
      ids -> properties(host)["_id"] in names(ids)
    end
  end

  defp names(ids), do: for(id <- String.split(ids, ","), id = String.trim(id), id != "", do: id)

  @doc "The properties behind `host`'s question mark; none of them when they do not read."
  def properties(host) do
    case String.split(host, "?", parts: 2) do
      [_, query] ->
        for part <- String.split(query, "&"), into: %{} do
          [name | value] = String.split(part, "=", parts: 2)
          {URI.decode_www_form(name), URI.decode_www_form(Enum.join(value))}
        end

      [_] ->
        %{}
    end
  rescue
    ArgumentError -> %{}
  end
end
