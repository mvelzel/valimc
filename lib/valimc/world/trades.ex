defmodule Valimc.World.Trades do
  @moduledoc """
  A merchant's offers made in its group (VMC-044b1): `updateTrades` draws
  each trade set the merchant's profession has at its level (a wandering
  trader's three sets) from the set's server-wide random sequence, borrowed
  from `Valimc.World.RandomSequences` for the one native draw.

  An exploration map needs the structure its search finds; `structures`
  answers known searches (`{tag, {x, y, z} | nil}`). One it lacks stops the
  draw before it takes anything from the sequence and answers `{:locate,
  tag, radius, skip_known}`: the group searches as a job
  (`Valimc.World.Maps.Explorer.find/5`) and draws again with the answer. The
  maps are made when the offers are.
  """
  alias Valimc.Menus.Offers
  alias Valimc.World.Maps.Explorer
  alias Valimc.World.RandomSequences

  @doc """
  The offers `updateTrades` adds for a merchant: `%{profession: name | nil
  (a wandering trader), level: n, villager_type: name, position: {x, y,
  z}, dimension: dimension}`. `{:ok, offers}`, `{:locate, tag, radius,
  skip_known}` or `{:error, reason}`.
  """
  def draw(merchant, structures \\ [], server \\ RandomSequences) do
    drawn =
      Enum.reduce_while(Offers.sets(merchant.profession, merchant.level), {:ok, []}, fn
        {set, sequence}, {:ok, offers} ->
          case draw_set(set, sequence, merchant, structures, server) do
            {:ok, more} -> {:cont, {:ok, offers ++ more}}
            other -> {:halt, other}
          end
      end)

    with {:ok, offers} <- drawn, do: {:ok, charted(offers, merchant)}
  end

  defp charted(offers, merchant) do
    sold = Explorer.chart(Enum.map(offers, & &1.sell), merchant.dimension)
    for {offer, sell} <- Enum.zip(offers, sold), do: %{offer | sell: sell}
  end

  defp draw_set(set, nil, _merchant, _structures, _server),
    do: {:error, {:invalid, {:trade_set_without_sequence, set}}}

  defp draw_set(set, sequence, merchant, structures, server) do
    result =
      RandomSequences.with(server, sequence, fn state ->
        case Offers.draw(set, state, merchant.villager_type, merchant.position, structures, nil) do
          {:ok, offers, state, _next_map} -> {{:ok, offers}, state}
          other -> {other, :unchanged}
        end
      end)

    case result do
      {:ok, answer} -> answer
      {:error, _} = error -> error
    end
  end
end
