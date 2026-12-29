defmodule Valimc.World.Section.Hands do
  @moduledoc """
  What a player's bare touch does to this section's blocks (VMC-005e): the
  uses `Valimc.Blocks.HandUse` decides, a dragon egg that jumps away
  (`DragonEggBlock.teleport`), a statue that wakes, and the hits and steps that play a note block
  or light redstone ore (`BlockBehaviour.attack`, `RedStoneOreBlock.stepOn`).
  """
  import Bitwise
  import Valimc.World.Section, only: [adopt_drops: 2, publish_level_events: 2]
  alias Valimc.Blocks.BlockData, as: ItemBlock
  alias Valimc.Blocks.{HandUse, MiningLoot, Redstone, RedstoneOre}
  alias Valimc.Data.BlockFacts
  alias Valimc.Data.Blocks, as: States
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Player.Statistics
  alias Valimc.World.{Blocks, Border, Chunk, Clock, GameEvents, Sounds}
  alias Valimc.World.Section.{BlockData, Composters, Mobs, Rules, Uses}

  @egg States.default_state("dragon_egg")
  @brittle_ice States.id("brittle_ice")
  @tries 1000
  @air States.default_state("air")
  @potion Valimc.Protocol.ItemTypes.id("potion")
  @emptied [Valimc.Protocol.ItemTypes.id("bucket"), Valimc.Protocol.ItemTypes.id("glass_bottle")]

  @doc """
  A use of `position` by either hand: `{{:hand_use, use}, state}` for the
  session to change the hand by, `{:used, state}` or `:pass`.
  """
  def hand_use(state, epoch, viewer, position, grant) do
    with true <- is_map(grant) and Map.has_key?(grant, :held),
         block = Blocks.get(state.blocks, position),
         true <- block == @egg or HandUse.usable?(block),
         true <- Uses.use_granted?(state, epoch, position, %{grant | hand: :main}) do
      if block == @egg,
        do: egg_use(state, position, grant),
        else:
          decided(state, viewer, position, block, grant, use_of(state, block, position, grant))
    else
      _ -> :pass
    end
  end

  defp use_of(state, block, {x, y, z}, grant) do
    above = if Chunk.valid_y?(y + 1), do: Blocks.get(state.blocks, {x, y + 1, z}), else: 0

    HandUse.use(block, grant.held, %{
      hand: grant.hand,
      hungry: grant[:hungry] == true,
      submerged: HandUse.water?(above),
      roll: Rules.random(100)
    })
  end

  defp decided(_state, _viewer, _position, _block, _grant, :pass), do: :pass
  defp decided(state, _viewer, _position, _block, _grant, :consume), do: {:used, state}

  # The golem wakes facing as its statue did, before the block goes
  # (`CopperGolemStatueBlockEntity.removeStatue`).
  defp decided(state, viewer, position, block, _grant, %{golem: true} = use) do
    statue = BlockData.tag(state, position)

    case change(state, viewer, position, block, use.to) do
      {:ok, state} -> {{:hand_use, use}, wake(state, position, block, statue)}
      :error -> :pass
    end
  end

  defp decided(state, viewer, position, block, grant, use) do
    case change(state, viewer, position, block, use.to) do
      {:ok, state} ->
        if use.sound, do: Sounds.play(position, use.sound, :block)
        Enum.each(use.stats, &Statistics.award(grant[:player], &1))
        state = if use.spill, do: spill(state, position, block), else: state
        if use.compost, do: Composters.filled(state, position, use.compost)
        state = if use.produce, do: Composters.produce(state, position), else: state
        for event <- noises(block, use), do: GameEvents.emit_at(event, position, noise_by(event))
        if use.pass, do: {:passed, state}, else: {{:hand_use, use}, state}

      :error ->
        :pass
    end
  end

  @yaws %{"south" => 0.0, "west" => 90.0, "north" => 180.0, "east" => 270.0}

  defp wake(state, {x, y, z}, block, tag) do
    at = {x + 0.5, y * 1.0, z + 0.5}
    yaw = @yaws[Map.new(States.properties(block))["facing"]]
    name = ItemBlock.picked(block, tag, true).components["minecraft:custom_name"]
    {:ok, golem} = Body.new("minecraft:copper_golem")
    golem = %{golem | yaw: yaw, head_yaw: yaw, custom_name: name}
    Sounds.play_at(at, "minecraft:entity.copper_golem.spawn", :neutral)
    adopt_drops(state, [Store.body_record(golem, :crypto.strong_rand_bytes(16), at)])
  end

  # What it sounds like: a cauldron's own events have no source.
  defp noises(_block, %{eat: true, to: @air}), do: [:eat, :block_destroy]
  defp noises(_block, %{eat: true}), do: [:eat]

  defp noises(_block, %{hand: {:fill, %{item_id: filled}}}) do
    # Emptied into it, or filled from it: a bottle leaves less in it.
    cond do
      filled in @emptied -> [:fluid_place]
      filled == @potion -> [:block_change, :fluid_pickup]
      true -> [:fluid_pickup]
    end
  end

  defp noises(_block, %{pass: true}), do: []
  defp noises(block, %{to: to}) when block != to, do: [:block_change]
  defp noises(_block, _use), do: []

  defp noise_by(event) when event in [:fluid_place, :fluid_pickup], do: nil
  defp noise_by(_event), do: &GameEvents.actor/0

  # A cauldron already as it will be, or a lit ore, changes nothing.
  defp change(state, _viewer, _position, block, block), do: {:ok, state}

  defp change(state, viewer, position, block, to) do
    case Rules.rule_run(state, %{
           actions: [{:edit, position, block, to, nil, [:updates]}],
           actor: viewer
         }) do
      {state, %{results: [result]}} when result > 0 -> {:ok, state}
      _ -> :error
    end
  end

  # The candle of a candle cake that is eaten (`dropResources`).
  defp spill(state, position, block) do
    case MiningLoot.drops(block, position) do
      {:ok, stacks} ->
        Rules.pop_items(state, stacks, &Valimc.Entity.ItemDrop.pop(position, &1))

      _ ->
        state
    end
  end

  # `useWithoutItem` is the main hand's; the use succeeds even where the egg
  # finds no place.
  defp egg_use(state, position, %{hand: :main}), do: {:used, teleport(state, position)}
  defp egg_use(_state, _position, _grant), do: :pass

  @doc """
  A player hit (`:punch`) or stood on (`:step`) the block at `position`: a
  note block plays, ore lights up, a hit dragon egg jumps away, brittle ice cracks.
  """
  def touch(state, position, how, player) do
    block = Blocks.get(state.blocks, position)

    cond do
      lit = RedstoneOre.lights(block) ->
        case change(state, nil, position, block, lit) do
          {:ok, state} -> state
          :error -> state
        end

      how == :step and States.block_id(block) == @brittle_ice ->
        if Rules.rests?(state, position),
          do: state,
          else: elem(Rules.rule_run(state, %{actions: [{:crack, position}]}), 0)

      how == :punch and block == @egg ->
        teleport(state, position)

      how == :punch and Redstone.note_block?(block) ->
        {state, _} = Rules.rule_run(state, %{actions: [{:punch, position}]})
        Statistics.award(player, :play_noteblock)
        state

      true ->
        state
    end
  end

  # Up to a thousand draws for an air block that stands on something, inside
  # the border and the world.
  defp teleport(state, position) do
    border = Clock.border_physics()

    case Enum.find_value(1..@tries, fn _ -> landing(state, position, border) end) do
      nil ->
        state

      {target, air} ->
        publish_level_events(state, [{position, 2015, packed(position, target)}])

        actions = [
          {:edit, target, air, @egg, nil},
          {:edit, position, @egg, BlockFacts.fluid_remains(@egg), nil, [:updates]}
        ]

        elem(Rules.rule_run(state, %{actions: actions}), 0)
    end
  end

  defp landing(state, {x, y, z}, border) do
    {tx, ty, tz} = target = {x + spread(16), y + spread(8), z + spread(16)}

    with true <- Chunk.valid_y?(ty) and Chunk.valid_y?(ty - 1),
         air when air != nil <- Mobs.local_or_sibling_block(state, target),
         below when below != nil <- Mobs.local_or_sibling_block(state, {tx, ty - 1, tz}),
         true <- BlockFacts.air?(air) and not BlockFacts.air?(below),
         true <- Border.interactable?(border, target) do
      {target, air}
    else
      _ -> nil
    end
  end

  defp spread(n), do: Rules.random(n) - Rules.random(n)

  # `BlockUtil.packDifferenceInPosition(pos, target, 16, 8, 16)`.
  defp packed({x, y, z}, {tx, ty, tz}) do
    (tx - x + 16 &&& 255) <<< 16 ||| (ty - y + 8 &&& 255) <<< 8 ||| (tz - z + 16 &&& 255)
  end
end
