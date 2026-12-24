defmodule Valimc.Blocks.Brushable do
  @moduledoc """
  Suspicious sand and gravel under a brush (VMC-034t, vanilla's
  `BrushableBlockEntity`): ten brushes uncover what the block hides, one in
  ten ticks counts, and forty ticks after the last it covers itself up again,
  two brushes in four ticks. `%Brushable{}` is one block's progress, which
  lives only in memory; `scripts/check_brushing.exs` checks it against vanilla.
  The blocks and their sounds are `priv/physics/brushing.json`
  (`BrushOracle facts`).
  """
  use Valimc.Data.Facts, "physics/brushing.json"
  alias Valimc.Data.Blocks

  @enough 10
  @wait 10
  @reset 40
  @again 4
  # How long after a brush its block looks again.
  @look 2

  @into Map.new(@facts["blocks"], fn {name, b} ->
          {Blocks.id(name), Blocks.default_state(b["into"])}
        end)
  @sounds Map.new(@facts["blocks"], fn {name, b} -> {Blocks.id(name), b["sound"]} end)
  @sound @facts["sound"]
  @ticks @facts["ticks"]
  @type_id Valimc.Blocks.BlockEntityTypes.type_named("minecraft:brushable_block")

  defstruct count: 0, resets: 0, waits: 0, face: nil, look: nil

  @doc "Whether block state `state` hides something under a brush."
  def brushable?(state), do: is_map_key(@into, Blocks.block_id(state))

  @doc "What `state` is once it is brushed out."
  def into(state), do: Map.fetch!(@into, Blocks.block_id(state))

  @doc "The sound of a brush on `state`."
  def sound(state), do: Map.get(@sounds, Blocks.block_id(state), @sound)

  @doc "How many ticks a brush is used at most."
  def ticks, do: @ticks

  @doc "Whether the tick with `left` ticks of the use left is one that brushes."
  def stroke?(left), do: rem(@ticks - left + 1, 10) == 5

  @doc "The block entity type of a brushable block."
  def type_id, do: @type_id

  @doc """
  A brush from side `face` at game tick `now`: `{:waits, block}` too soon after
  another, `{:brushed, block}`, or `:done` when it was the last.
  """
  def brush(%__MODULE__{} = block, now, face) do
    block = %{block | face: block.face || face, resets: now + @reset}

    cond do
      now < block.waits -> {:waits, block}
      block.count + 1 >= @enough -> {:done, block}
      true -> {:brushed, look(%{block | count: block.count + 1, waits: now + @wait}, now)}
    end
  end

  @doc "The block at its own tick `now` (`checkReset`), or nil when nothing is left of the brushes."
  def check(%__MODULE__{} = block, now) do
    count = if now >= block.resets, do: max(0, block.count - 2), else: block.count

    cond do
      block.count == 0 -> nil
      # It is as new, but looks once more, which a brush until then does not move.
      count == 0 -> look(%__MODULE__{}, now)
      count == block.count -> look(%{block | look: nil}, now)
      true -> look(%{block | look: nil, count: count, resets: now + @again}, now)
    end
  end

  defp look(block, now), do: %{block | look: block.look || now + @look}

  @doc "`state` as dusted as the progress `block` (nil for none) has it."
  def dusted(state, block) do
    dusted =
      case block do
        nil -> 0
        %{count: 0} -> 0
        %{count: n} when n < 3 -> 1
        %{count: n} when n < 6 -> 2
        _ -> 3
      end

    Blocks.state(Blocks.name(Blocks.block_id(state)), %{"dusted" => Integer.to_string(dusted)})
  end

  @doc "Where what a block at `{x, y, z}` hid comes out, brushed from side `face`."
  def out({x, y, z}, face) do
    {dx, dy, dz} =
      elem({{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}}, face || 1)

    {x + dx + 0.5, y + dy + 0.625, z + dz + 0.5}
  end

  @doc "`stack` as it comes out: at most `most`, ten to thirty of it."
  def split(stack, most), do: %{stack | count: min(stack.count, most)}
end
