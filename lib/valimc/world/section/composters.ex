defmodule Valimc.World.Section.Composters do
  @moduledoc """
  What items do to this section's composters, and to those of its group next
  to it (`Valimc.Blocks.Composter`, VMC-043n2): each change is an edit of
  the block rules, as a player's is, so neighbours, comparators and the tick
  that makes a full one ready follow. A fill sends its event (1500) whether
  or not a layer came, and a change is a game event of nobody's.
  """
  import Valimc.World.Section, only: [mob_drops: 2, publish_level_events: 2]
  alias Valimc.Blocks.Composter
  alias Valimc.World.{GameEvents, Sounds}
  alias Valimc.World.Section.Rules

  @fill 1500

  @doc """
  One of `stack` from a dropper or crafter goes in at `position` by `side`:
  `{:ok, state}`, or `:full` where it takes none or the rules run cannot
  write now.
  """
  def insert(state, position, block, stack, side) do
    entry = Composter.container(block)

    with {%{steps: [_ | _] = steps}, _, _} <-
           Valimc.Blocks.ItemTransfer.add(entry, %{stack | count: 1}, side),
         {:ok, state} <- steps(state, %{position => steps}) do
      {:ok, state}
    else
      _ -> :full
    end
  end

  @doc "Apply what a tick's hoppers did, `steps` by position: `{:ok, state}`, or `:error` whole."
  def steps(state, by_position) when by_position == %{}, do: {:ok, state}

  def steps(state, by_position) do
    edits =
      for {position, steps} <- by_position,
          {from, to, _} when from != to <- steps,
          do: {:edit, position, from, to, nil, [:updates]}

    with {:ok, state} <- edit(state, edits) do
      publish_level_events(
        state,
        for(
          {at, steps} <- by_position,
          {_, _, data} when data != nil <- steps,
          do: {at, @fill, data}
        )
      )

      for {:edit, at, _, to, _, _} <- edits, do: GameEvents.emit_at(:block_change, at, nil, to)
      {:ok, state}
    end
  end

  defp edit(state, []), do: {:ok, state}

  defp edit(state, edits) do
    case Rules.rule_run(state, %{actions: edits}) do
      {state, %{results: results}} -> if 0 in results, do: :error, else: {:ok, state}
      _ -> :error
    end
  end

  @doc "A player filled it: the event, with `data` 1 for a layer more."
  def filled(state, position, data), do: publish_level_events(state, [{position, @fill, data}])

  @doc "`extractProduce`: its bone meal lies a little beside its top's middle, and its sound."
  def produce(state, {x, y, z} = position) do
    aside = fn -> (:rand.uniform_real() - 0.5) * 0.7 end
    at = {x + 0.5 + aside.(), y + 1.01, z + 0.5 + aside.()}
    Sounds.play(position, "minecraft:block.composter.empty", :block)
    mob_drops(state, [{at, Composter.produce()}])
  end
end
