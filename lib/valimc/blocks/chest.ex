defmodule Valimc.Blocks.Chest do
  @moduledoc """
  Ordinary, copper and trapped chests (`ChestBlock`, `CopperChestBlock`,
  VMC-032c4; `TrappedChestBlock`, VMC-032c7, which gives a signal of its
  viewers, `Section.Rules.apply_container_viewers/3`):
  each block owns its 27 slots; a joined menu reads both halves, which are
  the same block. Copper chests weather in `Valimc.Blocks.CopperChest`.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.Blocks

  @names ["chest", "trapped_chest"] ++
           for(
             wax <- ["", "waxed_"],
             age <- ["", "exposed_", "weathered_", "oxidized_"],
             do: "#{wax}#{age}copper_chest"
           )
  # Each state with its block, facing and which part of a chest it is.
  @states for name <- @names,
              state <- Blocks.states(name),
              properties = Map.new(Blocks.properties(state)),
              into: %{},
              do:
                {state,
                 %{
                   "block" => name,
                   "facing" => properties["facing"],
                   "part" => properties["type"],
                   "waterlogged" => properties["waterlogged"] == "true"
                 }}
  @ordinary MapSet.new(Map.keys(@states))
  @single for {state, %{"part" => "single"}} <- @states, into: MapSet.new(), do: state
  @steps %{"north" => {0, -1}, "east" => {1, 0}, "south" => {0, 1}, "west" => {-1, 0}}
  @clockwise %{"north" => "east", "east" => "south", "south" => "west", "west" => "north"}
  @counter Map.new(@clockwise, fn {a, b} -> {b, a} end)

  @trapped MapSet.new(Blocks.states("trapped_chest"))

  @doc "Every state of a chest: its block, its facing and which part of a chest it is."
  def states, do: @states

  @doc "Whether a block state is a trapped chest."
  def trapped?(block), do: MapSet.member?(@trapped, block)

  @doc "Whether a block state is a chest of any kind, single or half of a double."
  def ordinary?(block), do: MapSet.member?(@ordinary, block)

  @doc "Whether a block state is a single ordinary chest (the ones that own a container)."
  def single?(block), do: MapSet.member?(@single, block)
  def single_states, do: @single

  @doc "The connected cell of a half, or nil for a single chest."
  def connected_position(state, {x, y, z}) do
    case @states[state] do
      %{"part" => part, "facing" => facing} when part != "single" ->
        direction = if part == "left", do: @clockwise[facing], else: @counter[facing]
        {dx, dz} = @steps[direction]
        {x + dx, y, z + dz}

      _ ->
        nil
    end
  end

  @doc "The sound's block coordinate: a joined chest sounds once at its center."
  def sound_position(state, {x, y, z} = position) do
    case @states[state] do
      %{"part" => "left"} ->
        nil

      %{"part" => "right"} ->
        {ox, _, oz} = connected_position(state, position)
        {(x + ox) / 2, y, (z + oz) / 2}

      _ ->
        position
    end
  end

  @doc "The positions of a chest's container, in vanilla's slot order (right half first)."
  def positions(state, position, read) do
    case @states[state] do
      %{"part" => part, "facing" => facing, "block" => block} when part != "single" ->
        other = connected_position(state, position)

        case @states[read.(other)] do
          # `DoubleBlockCombiner`: the partner is the same block.
          %{"part" => partner, "facing" => ^facing, "block" => ^block}
          when partner != "single" and partner != part ->
            if part == "right", do: [position, other], else: [other, position]

          _ ->
            [position]
        end

      _ ->
        [position]
    end
  end

  @doc "A chest state's part (`single`, `left`, `right`), or nil."
  def part(state), do: @states[state]["part"]

  @doc """
  Whether two chest states differ only in their block (a copper chest that
  weathered, was waxed or scraped): the same part, facing and water.
  """
  def same_shape?(a, b) do
    case {@states[a], @states[b]} do
      {%{} = x, %{} = y} -> Map.drop(x, ["block", "state"]) == Map.drop(y, ["block", "state"])
      _ -> false
    end
  end

  @doc "Whether a chest that turns from state `a` to `b` stays the same container."
  def same_entity?(a, b) do
    case {block_name(a), block_name(b)} do
      {nil, _} -> false
      {name, name} -> true
      _ -> copper_stage(a) != nil and copper_stage(b) != nil
    end
  end

  @doc "A chest state's block name (`chest`, `waxed_exposed_copper_chest`), or nil."
  def block_name(state), do: @states[state]["block"]

  @doc """
  A copper chest's weathering stage (`CopperChestBlock.getState`: 0 unaffected
  to 3 oxidized), waxed or not; nil for any other block.
  """
  def copper_stage(state) do
    case block_name(state) do
      "waxed_" <> name -> stage(name)
      name when is_binary(name) -> stage(name)
      nil -> nil
    end
  end

  defp stage("copper_chest"), do: 0
  defp stage("exposed_copper_chest"), do: 1
  defp stage("weathered_copper_chest"), do: 2
  defp stage("oxidized_copper_chest"), do: 3
  defp stage(_), do: nil

  @doc "The sound kind of a chest's lid (`Valimc.Protocol.ChestSounds.packet/5`)."
  def sound_kind(state) do
    case copper_stage(state) do
      nil -> :chest
      stage -> {:copper_chest, stage}
    end
  end

  @doc """
  A chest's lid event (`ChestBlockEntity.signalOpenCount`, block event 1) for
  its own block: a copper or trapped chest's names that (VMC-032c4).
  """
  def lid_event(state, position, open?) do
    if block_name(state) in [nil, "chest"],
      do: Valimc.Protocol.Packets.chest_lid(position, open?),
      else:
        Valimc.Protocol.Packets.block_event(
          position,
          1,
          if(open?, do: 1, else: 0),
          Valimc.Data.Blocks.block_id(state)
        )
  end

  @doc """
  A placement's writes with a copper chest half joining another copper chest
  made of the less oxidized of the two blocks, unwaxed when only one of them
  is waxed (`CopperChestBlock.getLeastOxidizedChestOfConnectedBlocks`);
  `read` gives the block at a position (nil when unknown).
  """
  def least_oxidized(writes, read) do
    Enum.map(writes, fn {position, placed} = write ->
      with stage when stage != nil <- copper_stage(placed),
           false <- part(placed) == "single",
           neighbour when is_integer(neighbour) <- read.(connected_position(placed, position)),
           other when other != nil <- copper_stage(neighbour) do
        {own, theirs} =
          if waxed?(placed) != waxed?(neighbour),
            do: {unwax(placed), unwax(neighbour)},
            else: {placed, neighbour}

        least = if stage <= other, do: own, else: theirs

        {position,
         Valimc.Data.Blocks.state(block_name(least), Map.new(Valimc.Data.Blocks.properties(own)))}
      else
        _ -> write
      end
    end)
  end

  defp unwax(state), do: Valimc.Blocks.Copper.unwaxed(state) || state

  @doc "Whether a chest state is waxed copper."
  def waxed?(state), do: match?("waxed_" <> _, block_name(state))

  @impl true
  def block_entity(state), do: if(ordinary?(state), do: :chest)
end
