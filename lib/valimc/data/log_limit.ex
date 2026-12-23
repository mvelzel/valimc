defmodule Valimc.Data.LogLimit do
  @moduledoc """
  Warnings a client can cause (a malformed packet's exception with its stack)
  are logged at most 20 times a minute (VMC-057a): a client that reconnects
  without end must not fill the disk. `Valimc.Data.Metrics` counts them all.
  """
  require Logger
  @per_minute 20

  @doc "Create the table; the application owns it (`Valimc.Application`)."
  def init! do
    :ets.new(__MODULE__, [:named_table, :public, :set, write_concurrency: true])
    :ok
  end

  @doc "Log `text.()` as a warning of `kind`, unless this minute had too many."
  def warning(kind, text) when is_function(text, 0) do
    case count(kind, div(System.system_time(:second), 60)) do
      n when n < @per_minute -> Logger.warning(text)
      @per_minute -> Logger.warning([text.(), "\nMore of these are not logged this minute."])
      _ -> :ok
    end
  end

  @doc false
  def count(kind, minute) do
    case :ets.lookup(__MODULE__, kind) do
      [{_, ^minute, _}] -> :ets.update_counter(__MODULE__, kind, {3, 1})
      _ -> :ets.insert(__MODULE__, {kind, minute, 1}) && 1
    end
  end
end
