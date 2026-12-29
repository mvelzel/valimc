defmodule Valimc.Player.Mining do
  @moduledoc """
  Block breaking (VMC-069, VMC-077i3): reach, creative breaks and survival
  mining. The block's owner is the player's own group: a survival attempt
  reads the block it mines from it, rereads it when blocks change, and on
  completion breaks it as `Valimc.Blocks.Breaking` plans (VMC-029e: every
  block, its drops and experience) in one plain call
  (`Region.mine_block/4`), wearing the tool in the same callback.
  """
  alias Valimc.Admin.Protection
  alias Valimc.Data.Grid
  alias Valimc.Protocol.{ItemStack, ItemTypes, Packets, Wire}
  alias Valimc.Player.{CreativeInventory, Items, ItemUse, Movement, Noise, Statistics}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Input, MiningSpeed, MiningAttempt}
  alias Valimc.World
  alias Valimc.World.{Hearts, Region}
  require Hearts

  import Valimc.Protocol.Codec, only: [send_packets: 2, reject: 2]

  def reachable?(state, {x, y, z}) do
    p = state.player

    World.Chunk.valid_y?(y) and
      Valimc.Living.Interaction.within_block?(
        Valimc.Living.Interaction.block_range(p),
        Valimc.Living.Interaction.eye(p),
        {x, y, z}
      )
  end

  def break_block(state, payload) do
    {action, payload} = Wire.take_varint(payload)
    {position, <<face, payload::binary>>} = Wire.take_position(payload)
    {sequence, <<>>} = Wire.take_varint(payload)
    if face not in 0..5, do: reject(state, "Invalid action face")

    cond do
      action == ItemTypes.action_id("release_use_item") ->
        Valimc.Player.Projectiles.release(state)

      # Put away without what letting go of it does.
      action == ItemTypes.action_id("cancel_use_item") ->
        ItemUse.stop_item_use(state)

      # A spear's jab (VMC-037q); no acknowledgement follows.
      action == ItemTypes.action_id("stab") ->
        Valimc.Player.Spear.jab(state)

      state.player.game_mode.current == :spectator and
          action in [
            ItemTypes.action_id("drop_item"),
            ItemTypes.action_id("drop_all_items"),
            ItemTypes.action_id("swap_item_with_offhand")
          ] ->
        state

      action in [ItemTypes.action_id("drop_item"), ItemTypes.action_id("drop_all_items")] ->
        drop_selected(state, action == ItemTypes.action_id("drop_all_items"))

      action == ItemTypes.action_id("swap_item_with_offhand") ->
        state = ItemUse.stop_item_use(state)
        inventory = Inventory.swap_hands(state.inventory)

        send_packets(state, [
          Packets.container_slot(
            inventory.state_id,
            36 + inventory.selected,
            Inventory.held(inventory, :main)
          ),
          Packets.container_slot(inventory.state_id, 45, Inventory.held(inventory, :off))
        ])

        %{state | inventory: inventory}

      true ->
        break_block_action(state, action, position, face, sequence)
    end
  end

  # Q and ctrl+Q: one or all of the held stack, thrown from the eyes.
  defp drop_selected(state, all) do
    with {:ok, inventory, stack} when stack != nil <-
           Inventory.drop_selected(state.inventory, all),
         {:ok, state} <- Items.drop(state, inventory, [stack]) do
      Statistics.threw(state, [stack])
      CreativeInventory.resync_inventory(state)
    else
      _ -> CreativeInventory.resync_inventory(state)
    end
  end

  def survival_mining_action(state, action, position, face) do
    cond do
      # The side dug at, where the dust comes off.
      action == ItemTypes.action_id("change_destroy_direction") ->
        if state.mining, do: %{state | mining: %{state.mining | face: face}}, else: state

      # What the client had done with goes on (`hasDelayedDestroy`).
      action == ItemTypes.action_id("abort_destroy_block") ->
        if match?(%{stopped: true}, state.mining), do: state, else: give_up(state)

      action == ItemTypes.action_id("start_destroy_block") ->
        {behind, state} = set_behind(state)
        state = state |> cancel_mining() |> ItemUse.stop_item_use()

        with true <- mining_allowed?(state, position),
             {:ok, owner, block} <- observe(state, position),
             # Vanilla starts no attempt on air.
             false <- Valimc.Data.BlockFacts.flag?(block, :air),
             {:ok, block} <- hit(state, owner, position, block) do
          mining = %{
            position: position,
            face: face,
            owner: owner,
            block: block,
            started: state.simulation_clock.tick,
            stopped: false,
            attempt: nil
          }

          %{state | mining: mining} |> tick_attempt() |> rejoin(behind)
        else
          _ -> state |> rejoin(behind) |> correct_mining(position)
        end

      action == ItemTypes.action_id("stop_destroy_block") ->
        case state.mining do
          %{position: ^position} = mining ->
            {behind, mining} = Map.pop(mining, :behind)
            state = %{state | mining: %{mining | stopped: true}}
            state |> tick_attempt() |> rejoin(behind)

          _ ->
            state |> give_up() |> correct_mining(position)
        end

      true ->
        state
    end
  end

  # A hit plays a note block, lights redstone ore and sends a dragon egg
  # away (VMC-005e, `BlockBehaviour.attack`); the attempt goes on at what is
  # there then.
  @reacts MapSet.new(~w(note_block redstone_ore deepslate_redstone_ore dragon_egg), fn name ->
            Valimc.Data.Blocks.id(name)
          end)
  defp hit(state, owner, position, block) do
    if MapSet.member?(@reacts, Valimc.Data.Blocks.block_id(block)) do
      Region.touch_block(owner, position, :punch, state.player.uuid)

      with {:ok, ^owner, block} <- observe(state, position),
           false <- Valimc.Data.BlockFacts.flag?(block, :air),
           do: {:ok, block}
    else
      {:ok, block}
    end
  end

  def mining_allowed?(state, position) do
    state.phase == :play and state.life_stage == :alive and
      state.player.game_mode.current == :survival and state.player.living.health.value > 0 and
      Input.loaded?(state.player.input) and not state.teleport_pending and
      reachable?(state, position) and
      Protection.may_interact?(state.player.uuid, position) and
      Valimc.Blocks.MiningTools.can_destroy?(Inventory.held(state.inventory, :main), false)
  end

  # A block the client thinks broken still breaks, in its own time, behind the
  # one dug at next, which waits for it (`hasDelayedDestroy`).
  defp set_behind(%{mining: %{behind: behind} = mining} = state) when behind != nil,
    do: {behind, %{state | mining: Map.delete(mining, :behind)}}

  defp set_behind(%{mining: %{stopped: true} = mining} = state),
    do: {mining, %{state | mining: nil}}

  defp set_behind(state), do: {nil, state}

  defp rejoin(state, nil), do: state
  defp rejoin(%{mining: nil} = state, behind), do: %{state | mining: behind}
  defp rejoin(state, behind), do: %{state | mining: Map.put(state.mining, :behind, behind)}

  defp give_up(state) do
    {behind, state} = set_behind(state)
    state |> cancel_mining() |> rejoin(behind)
  end

  def tick_mining(%{mining: %{behind: behind} = mining} = state) when behind != nil do
    case tick_attempt(%{state | mining: behind}) do
      %{mining: nil} = state -> %{state | mining: Map.delete(mining, :behind)}
      state -> rejoin(%{state | mining: mining}, state.mining)
    end
  end

  def tick_mining(state), do: tick_attempt(state)

  defp tick_attempt(%{mining: nil} = state), do: state

  defp tick_attempt(state) do
    mining = state.mining

    if mining_allowed?(state, mining.position) do
      case observe(state, mining.position) do
        {:ok, owner, block} when owner == mining.owner and block == mining.block ->
          if Movement.pose_current?(state),
            do: progress(state, mining),
            else: state

        {:ok, _, _} ->
          state |> cancel_mining() |> correct_mining(mining.position)

        # Its section cannot say now.
        _ ->
          state
      end
    else
      state |> cancel_mining() |> correct_mining(mining.position)
    end
  end

  # Digging throws dust off the side dug at each tick, and is heard each
  # fourth, for the digger too, until the block should have broken
  # (`ServerPlayerGameMode.tick`).
  @dust 2019
  @dust_and_sound 2020
  defp digging(state, %{attempt: %{phase: :active} = attempt, stopped: false} = mining, rate) do
    spent = state.simulation_clock.tick - attempt.started

    if state.simulation_clock.tick > attempt.observed and
         match?(
           {:ok, %{progress: done}} when done <= 1.0,
           Valimc.Blocks.Mining.advance(rate, spent)
         ) do
      event = if rem(spent, 4) == 0, do: @dust_and_sound, else: @dust
      publish(state, {:level_events, [{mining.position, event, mining.face}]}, mining.position)
    end
  end

  defp digging(_state, _mining, _rate), do: :ok

  @doc "Others near see and hear `block` break; the player's client did it itself."
  def broken(state, position, block),
    do: publish(state, {:level_events, [{position, 2001, block}], state.connection}, position)

  defp publish(state, message, {x, _, z}),
    do: World.publish(Grid.section(state.player.dimension, Grid.chunk_key(x, z)), message)

  defp progress(state, mining) do
    block = mining.block

    {:ok, rate} =
      MiningSpeed.rate(
        state.inventory,
        block,
        state.mining_water,
        state.player.motion.on_ground,
        state.player.living.effects,
        Valimc.Living.attributes(state.player.living)
      )

    digging(state, mining, rate)

    {:ok, attempt, events} =
      if mining.attempt == nil,
        do: MiningAttempt.start(mining.position, block, rate, mining.started),
        else: MiningAttempt.tick(mining.attempt, block, rate, state.simulation_clock.tick)

    {attempt, events} =
      if mining.stopped and attempt.phase == :active do
        {:ok, attempt, next} =
          MiningAttempt.stop(attempt, block, rate, state.simulation_clock.tick)

        {attempt, events ++ next}
      else
        {attempt, events}
      end

    state = %{state | mining: %{mining | attempt: attempt}}

    for {:crack, stage} <- events,
        do:
          Movement.broadcast_player_packet(
            state,
            Packets.block_destruction(state.player.entity_id, mining.position, stage)
          )

    if attempt.phase == :ready, do: commit_mining(state), else: state
  end

  # What a break reads around the block: the blocks above and below (from
  # the same owner, which holds whole columns) and whether water evaporates.
  defp around(owner, {x, y, z}, dimension) do
    cells = for dy <- [1, -1], World.Chunk.valid_y?(y + dy), do: {x, y + dy, z}

    blocks =
      case Region.observe_blocks(owner, cells) do
        {:ok, observed} -> observed.blocks
        _ -> %{}
      end

    %{
      above: blocks[{x, y + 1, z}],
      below: blocks[{x, y - 1, z}],
      evaporates: Valimc.World.Attributes.evaporates?(dimension, {x, y, z})
    }
  end

  # The block at `position` from its owner, the player's own group.
  defp observe(state, {x, _, z} = position) do
    with {:ok, owner} <-
           World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))),
         {:ok, observed} <- Region.observe_blocks(owner, [position]),
         do: {:ok, owner, Map.fetch!(observed.blocks, position)}
  end

  @doc false
  def cancel_mining(%{mining: nil} = state), do: state

  def cancel_mining(state) do
    Movement.broadcast_player_packet(
      state,
      Packets.block_destruction(state.player.entity_id, state.mining.position, -1)
    )

    %{state | mining: nil}
  end

  @doc """
  Send the block at `position` back to the client (with its preserved block
  entity data, which the client dropped when it predicted the break).
  """
  def correct_mining(state, {x, _, z} = position) do
    with true <- reachable?(state, position),
         {:ok, owner} <-
           World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))),
         {:ok, observed} <- Region.observe_blocks(owner, [position]) do
      block = Packets.block(position, observed.blocks[position])
      send_packets(state, [block | kept_data(state, position)])
    end

    state
  end

  @shears Valimc.Protocol.Data.item("shears")
  @tripwires MapSet.new(Valimc.Data.Blocks.states("tripwire"))

  @doc """
  The block `state`'s player is about to break at `position`: shears disarm a
  tripwire first, so that its hooks do not feel it go
  (`TripWireBlock.playerWillDestroy`).
  """
  def disarmed(state, owner, position, block) do
    with true <- MapSet.member?(@tripwires, block),
         %{item_id: @shears} <- Inventory.held(state.inventory, :main),
         {:ok, _} <- Region.bucket(owner, {:disarm, position}) do
      Noise.make_at(state.player, :shear, position)
      cut = block |> Valimc.Data.Blocks.properties() |> Map.new() |> Map.put("disarmed", "true")
      Valimc.Data.Blocks.state("tripwire", cut)
    else
      _ -> block
    end
  end

  # The attempt completed: the block breaks as planned with its drops and
  # experience, and the tool wears.
  defp commit_mining(state) do
    %{position: {x, y, z} = position, block: state_before, owner: owner} = state.mining
    before = Inventory.held(state.inventory, :main)
    block = disarmed(state, owner, position, state_before)
    around = around(owner, position, state.player.dimension)

    plan =
      Valimc.Blocks.Breaking.plan(
        block,
        position,
        before,
        MiningSpeed.harvest?(state.inventory, block),
        around
      )

    {after_tool, broken} = Valimc.Living.Durability.mine(before, block, false)

    # `block_drops` (VMC-006d) holds back the items, the experience and an
    # infested block's silverfish (`Block.popResource`, `popExperience`).
    records =
      if Valimc.World.GameRules.get(:block_drops) do
        Enum.map(plan.drops, &Valimc.Entity.ItemDrop.pop(position, &1)) ++
          Valimc.Entity.ExperienceOrbs.drop({x + 0.5, y + 0.5, z + 0.5}, plan.experience) ++
          if(plan.infestation, do: [Valimc.Entity.Body.infestation(position)], else: [])
      else
        []
      end

    state = %{state | mining: nil}
    breaker = %{uuid: state.player.uuid, tool: before}

    if Hearts.heart?(block), do: Region.heart_struck(owner, position, state.player.uuid)

    case Region.mine_block(owner, position, plan.writes, records, breaker) do
      :ok ->
        broken(state, position, state_before)
        Noise.make_at(state.player, :block_destroy, position, block)

        Valimc.Player.Placement.anger_guards(owner, block, state.player.uuid)

        state = ItemUse.broke(state, broken, :main)

        # `ItemStack.mineBlock`, then `Block.playerDestroy` of a harvest.
        if before != nil and ItemStack.has_component?(before, "minecraft:tool"),
          do: Statistics.used(state, before)

        if plan.harvest,
          do:
            Statistics.award(
              state.player.uuid,
              {:mined, Valimc.Data.Blocks.block_id(block)}
            )

        slot = 36 + state.inventory.selected

        slots =
          if after_tool,
            do: Map.put(state.inventory.slots, slot, after_tool),
            else: Map.delete(state.inventory.slots, slot)

        inventory =
          %{state.inventory | slots: slots} |> Inventory.cancel_drag() |> Inventory.advance()

        # A harvest (`Block.playerDestroy`) costs food.
        food =
          if plan.harvest,
            do: Valimc.Player.Food.exhaust(state.player.food, 0.005),
            else: state.player.food

        state = %{state | inventory: inventory, player: %{state.player | food: food}}
        CreativeInventory.resync_inventory(state)

      {:error, _} ->
        correct_mining(state, position)
    end
  end

  @start ItemTypes.action_id("start_destroy_block")

  @doc "A `player_action` that starts, stops or gives up breaking the block at `position`."
  def break_block_action(state, @start = action, position, face, sequence) do
    if state.life_stage == :alive and Protection.protected?(state.player.uuid, position) and
         reachable?(state, position) do
      send_packets(state, [Protection.message(position), Packets.ack(sequence)])
      state
    else
      act(state, action, position, face, sequence)
    end
  end

  def break_block_action(state, action, position, face, sequence),
    do: act(state, action, position, face, sequence)

  defp act(
         %{player: %{game_mode: %{current: :survival}}} = state,
         action,
         position,
         face,
         sequence
       ) do
    state = survival_mining_action(state, action, position, face)
    # After what the action changed (`ServerGamePacketListenerImpl.tick`): an
    # acknowledgement ahead of it puts the block back at the client first.
    kept = if state.mining == nil, do: kept_data(state, position), else: []
    send_packets(state, [Packets.ack(sequence) | kept])
    state
  end

  defp act(state, action, position, _face, sequence) do
    if action in [
         ItemTypes.action_id("start_destroy_block"),
         ItemTypes.action_id("stop_destroy_block")
       ] and
         state.player.game_mode.current == :creative and state.life_stage == :alive and
         reachable?(state, position) and Protection.may_interact?(state.player.uuid, position) and
         not state.teleport_pending do
      Valimc.Player.Placement.destroy(
        state,
        position,
        sequence,
        Valimc.Living.Interaction.eye(state.player)
      )
    else
      send_packets(state, [Packets.ack(sequence)])
      state
    end
  end

  # What the block entity still at `position` shows: the client dropped it when
  # it predicted the break, and takes it back only once acknowledged.
  defp kept_data(state, {x, _, z} = position) do
    with true <- reachable?(state, position),
         {:ok, owner} <-
           World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))),
         {:ok, update} <- Region.block_entity_update(owner, position),
         do: List.wrap(update),
         else: (_ -> [])
  end
end
