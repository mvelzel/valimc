defmodule Valimc.Data.BlockChange do
  @moduledoc "A block state with some of its properties changed."
  alias Valimc.Data.Blocks

  @doc "`state` with `changes` (property name to value) applied."
  def changed(state, changes) when is_map(changes) do
    Blocks.state(
      Blocks.name(Blocks.block_id(state)),
      Map.merge(Map.new(Blocks.properties(state)), changes)
    )
  end
end
