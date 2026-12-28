defmodule Valimc.Player.Placement do
  @moduledoc """
  Block placement (VMC-069, VMC-077i3): a `use_item_on` that does not open a
  menu places the held block, as vanilla's `BlockItem.useOn`. The block's
  owner is the player's own group, so the plan (the clicked neighbourhood, the
  candidate state, survival and obstruction) and the placement are plain calls
  to it, and a survival player's item is used up in the same callback. The
  clicked and adjacent blocks are then resent before the acknowledgement, as
  the client predicted them.

  Creative players also destroy blocks at once (`destroy/4`). Items that make
  portals light them in a task (`Valimc.World.Portal.Items`), since a portal's
  frame may span sections.
  """
  use Valimc.Data.Tags
  alias Valimc.Admin.Protection
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Cushion, Hanging}
  alias Valimc.Physics.{CollisionContext, Kernel}
  alias Valimc.Blocks.Placement, as: Rules
  alias Valimc.Blocks.{Jigsaw, StructureBlock, TestBlock, TestInstance}
  alias Valimc.Protocol.{Packets, UseItemOn}
  alias Valimc.Player.Advancements.Events
  alias Valimc.Player.Jobs
  alias Valimc.Player.DebugStick

  alias Valimc.Player.{
    Buckets,
    CreativeInventory,
    Gliding,
    ItemUse,
    Menus,
    Mining,
    Noise,
    Signs,
    Swing
  }

  alias Valimc.Player.Statistics
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Input
  alias Valimc.World
  alias Valimc.World.{BlockBatch, GameEvents, Hearts, Region}
  require Hearts

  import Bitwise, only: [<<<: 2]
  import Valimc.Protocol.Codec, only: [send_packets: 2, reject: 2]

  @placement %CollisionContext{kind: :entity, placement: true}
  @bone_meal Valimc.Protocol.Data.item("bone_meal")
  @honeycomb Valimc.Protocol.Data.item("honeycomb")
  @empty_bucket Valimc.Protocol.Data.item("bucket")
  @end_crystal Valimc.Protocol.Data.item("end_crystal")
  @armor_stand Valimc.Protocol.Data.item("armor_stand")
  @mud Valimc.Data.Blocks.default_state("mud")
  tagged(muddies(tags), do: MapSet.new(block_states(tags, "convertible_to_mud")))

  @shears Valimc.Protocol.Data.item("shears")
  @cropped "minecraft:block.growing_plant.crop"
  # A tip that still grows, and the same one at its last age.
  @tips for name <- ~w(kelp cave_vines weeping_vines twisting_vines),
            state <- Valimc.Data.Blocks.states(name),
            grown = Valimc.Data.BlockChange.changed(state, %{"age" => "25"}),
            grown != state,
            into: %{},
            do: {state, grown}

  def place_block(state, payload) do
    case UseItemOn.decode(payload) do
      {:ok, request} ->
        cond do
          protected?(state, request) ->
            send_packets(state, [Protection.message(request.position)])
            Menus.acknowledge_table_use(state, request)

          state.table_menu != nil or
              not Protection.may_interact?(state.player.uuid, request.position) ->
            Menus.acknowledge_table_use(state, request)

          state.life_stage == :alive and Input.loaded?(state.player.input) and
            not state.teleport_pending and
            MapSet.member?(
              near_chunks(state.player),
              Grid.chunk_key(elem(request.position, 0), elem(request.position, 2))
            ) and
            Mining.reachable?(state, request.position) and
              Valimc.Living.Interaction.valid_hit?(request.position, request.cursor) ->
            Menus.use_block(state, request.position, request)

          true ->
            execute_placement(state, request)
        end

      {:error, _} ->
        reject(state, "Malformed block interaction")
    end
  end

  defp protected?(state, %{position: position, cursor: cursor}) do
    state.life_stage == :alive and Protection.protected?(state.player.uuid, position) and
      Mining.reachable?(state, position) and
      Valimc.Living.Interaction.valid_hit?(position, cursor)
  end

  # What would have built past the world's top or bottom, and did not, is told
  # why (`wasBlockPlacementAttempt`).
  defp limited(state, %{face: face, position: {_, y, _}}, stack) when face in 0..1 do
    {low, height} = Valimc.World.Dimension.bounds(state.player.dimension)
    top = low + height - 1

    message =
      cond do
        face == 1 and y >= top -> Protection.limit_message(:above, top)
        face == 0 and y <= low -> Protection.limit_message(:below, low)
        true -> nil
      end

    if message != nil and builds?(stack) and not Valimc.Player.Cooldowns.active?(state, stack),
      do: send_packets(state, [message])
  end

  defp limited(_state, _request, _stack), do: :ok

  defp builds?(nil), do: false

  defp builds?(stack) do
    Rules.block_item?(stack.item_id) or Valimc.World.Portal.Items.lighter?(stack) or
      (Buckets.bucket?(stack) and stack.item_id != @empty_bucket)
  end

  # What transforms a block counts on the block as it was too, `state`.
  defp counted(session, %{request: request, stack: stack} = command, state) do
    Events.used_on_block(session.player.uuid, stack, request.position, state)
    counted(session, command)
  end

  # The held stack did something to the clicked block: it counts as used, and
  # others see the arm swing.
  defp counted(state, %{request: request, stack: stack}) do
    Statistics.used(state, stack)
    Events.used_on_block(state.player.uuid, stack, request.position)
    Swing.foreseen(state, request.hand)
  end

  @doc "Place the held item against `request`'s block (no menu opened there)."
  def execute_placement(state, request) do
    cond do
      not Valimc.Living.Interaction.valid_hit?(request.position, request.cursor) or
          not Mining.reachable?(state, request.position) ->
        send_packets(state, [Packets.ack(request.sequence)])
        CreativeInventory.resync_inventory(state)

      Jobs.active?(state.jobs, :placement) ->
        Menus.acknowledge_table_use(state, request)

      true ->
        run(state, command(state, request))
    end
  end

  # What the held stack does against the clicked block.
  defp command(state, request) do
    stack = Inventory.held(state.inventory, request.hand)
    slot = if request.hand == :off, do: 45, else: 36 + state.inventory.selected

    cond do
      # A debug stick (VMC-054d).
      DebugStick.stick?(stack) ->
        %{kind: :debug, request: request, stack: stack, body: body(state, request)}

      stack != nil and stack.item_id == @end_crystal ->
        %{
          kind: :crystal,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # A painting or an item frame (VMC-051c1).
      stack != nil and Hanging.of_item(stack) != nil ->
        %{
          kind: :hang,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # A cushion (VMC-034r).
      Cushion.item?(stack) ->
        %{
          kind: :cushion,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # A map used on a banner (VMC-051d3); on anything else it does nothing here.
      Valimc.Menus.MapItems.id(stack) != nil ->
        %{kind: :mark, request: request, stack: stack, body: body(state, request)}

      # An armour stand (VMC-051c2).
      stack != nil and stack.item_id == @armor_stand ->
        %{
          kind: :stand,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # A spawn egg's mob, or a spawner's (VMC-043f).
      Valimc.Player.SpawnEggs.egg?(stack) ->
        %{
          kind: :spawn_egg,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # A firework rocket goes up from the point clicked (VMC-046e); a
      # glider's use of it is not the block's.
      Gliding.rocket?(stack) and not Gliding.gliding?(state.player) ->
        %{
          kind: :rocket,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # A minecart on a rail (VMC-046b2).
      Valimc.Player.Carts.handles?(stack) ->
        %{
          kind: :cart,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # Flint and steel and fire charges set fire or open portals (VMC-026b2).
      Valimc.World.Portal.Items.item?(stack) ->
        %{
          kind: :ignite,
          request: Map.put(request, :yaw, state.player.yaw),
          by: Valimc.Player.Attack.attacker(state, nil),
          item: stack.item_id,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request),
          expires: System.monotonic_time(:millisecond) + 250
        }

      # Hoes, shovels and axes transform blocks (VMC-039a), unless the main
      # hand's use gives way to a shield's (`playerHasBlockingItemUseIntent`).
      tool = Valimc.Blocks.Transformers.tool(stack) ->
        %{
          kind: :transform,
          tool: tool,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body:
            unless(
              request.hand == :main and
                Valimc.Living.Weapons.blocks_attacks(Inventory.held(state.inventory, :off)) !=
                  nil and not Valimc.Player.Input.pressed?(state.player.input, :shift),
              do: body(state, request)
            )
        }

      # A water bottle on dirt, not from below (VMC-005e, `PotionItem.useOn`).
      request.face != 0 and Valimc.Blocks.HandUse.water_bottle?(stack) ->
        %{kind: :mud, request: request, stack: stack, body: body(state, request)}

      # Shears on the tip of a vine or kelp (VMC-097b, `ShearsItem.useOn`).
      stack != nil and stack.item_id == @shears ->
        %{
          kind: :crop,
          request: request,
          stack: stack,
          body: body(state, request)
        }

      # A compass on a lodestone (VMC-097b, `CompassItem.useOn`).
      Valimc.Player.Compasses.compass?(stack) ->
        %{kind: :lodestone, request: request, stack: stack, body: body(state, request)}

      # A brush (VMC-034t).
      Valimc.Player.Brushing.brush?(stack) ->
        %{kind: :brush, request: request, stack: stack, body: body(state, request)}

      # Bone meal grows what takes it (VMC-039a).
      stack != nil and stack.item_id == @bone_meal ->
        %{
          kind: :bone_meal,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # Honeycomb waxes copper (VMC-032c4, `HoneycombItem.useOn`).
      stack != nil and stack.item_id == @honeycomb ->
        %{
          kind: :wax,
          request: request,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      placeable?(state, request, stack) ->
        %{
          kind: :place,
          request: aimed(state, request),
          item: stack.item_id,
          stack: stack,
          slot: slot,
          mode: state.player.game_mode.current,
          body: body(state, request)
        }

      # Anything else changes no block: vanilla still sends both blocks back.
      true ->
        %{kind: :correction, request: request}
    end
  end

  # Five drops on the block, its splash and the bottle's, for everyone.
  defp splash(state, {x, y, z}) do
    key = Grid.section(state.player.dimension, Grid.chunk_key(x, z))
    at = {x + 0.5, y + 0.5, z + 0.5}

    for _ <- 1..5 do
      drop = {x + :rand.uniform_real(), y + 1.0, z + :rand.uniform_real()}

      packet =
        Valimc.Protocol.Particles.spread("minecraft:splash", drop, {0.0, 0.0, 0.0}, 1.0, 1)

      World.publish(key, {:sound, at, 32.0, packet})
    end

    for name <- ["minecraft:entity.generic.splash", "minecraft:item.bottle.empty"] do
      packet = Valimc.World.Sounds.packet(name, :block, at, :rand.uniform(1 <<< 62))
      World.publish(key, {:sound, at, 16.0, packet})
    end
  end

  @doc """
  A lily pad or frogspawn used from `hand` (`PlaceOnWaterBlockItem.use`): the
  player's ray through water sources finds the source looked at, and the item
  places as a click on the cell above it, without the checks a client's click
  takes (vanilla's ray stays within reach).
  """
  def place_on_water(state, hand, sequence) do
    case Valimc.Player.Buckets.aim(state.player, :empty) do
      %{miss: false, position: {x, y, z}, face: face, location: {lx, ly, lz}} ->
        request = %{
          hand: hand,
          position: {x, y + 1, z},
          face: face,
          cursor: {lx - x, ly - (y + 1), lz - z},
          inside: false,
          sequence: sequence,
          on_water: true
        }

        if Jobs.active?(state.jobs, :placement),
          do: CreativeInventory.resync_inventory(state),
          else: run(state, command(state, request))

      _ ->
        CreativeInventory.resync_inventory(state)
    end
  end

  # Operator blocks place only for creative operators (`GameMasterBlockItem`);
  # lily pads and frogspawn only by use (`place_on_water/3`).
  defp placeable?(state, request, stack) do
    stack != nil and Rules.placeable?(stack.item_id) and
      Rules.on_water?(stack.item_id) == Map.get(request, :on_water, false) and
      (not Rules.operator?(stack.item_id) or Valimc.Player.CommandBlocks.operator?(state))
  end

  # The bodies a placement must not enter, when the player may place at all.
  defp body(state, request) do
    mode = state.player.game_mode.current

    if state.life_stage == :alive and state.player.living.health.value > 0 and
         ((mode == :creative and state.inventory.infinite_materials) or
            (mode == :survival and not state.inventory.infinite_materials)) and
         Input.loaded?(state.player.input) and not state.teleport_pending and
         (Map.get(request, :on_water, false) or
            (Mining.reachable?(state, request.position) and
               Valimc.Living.Interaction.valid_hit?(request.position, request.cursor))) do
      %{
        boxes: [box(state.player) | peer_boxes(state, request.position)],
        chunks: near_chunks(state.player)
      }
    end
  end

  # The chunks around the player: a reachable block is in one of them, and its
  # client has them once it confirmed its position.
  defp near_chunks(%{x: x, z: z}) do
    {cx, cz} = Grid.chunk_key(x, z)
    MapSet.new(for dx <- -1..1, dz <- -1..1, do: {cx + dx, cz + dz})
  end

  # Placement is obstructed by every nearby living player that is not a
  # spectator (vanilla's `isUnobstructed`), the placing player included: the
  # group hosts all who stand there. What is placed is at most two blocks from
  # the block clicked, and an unscaled player not a block wide or two high.
  defp peer_boxes(%{player: %{uuid: own, dimension: dimension}}, {x, y, z}) do
    boxes = fn group ->
      {for(
         {uuid, %{session: %{player: peer}}} <- group.players,
         uuid != own and peer.dimension == dimension,
         (abs(peer.x - x) < 5 and abs(peer.y - y) < 5 and abs(peer.z - z) < 5) or
           Valimc.Living.PlayerBody.scale(peer) != 1.0,
         peer.game_mode.current != :spectator and peer.living.health.value > 0,
         do: box(peer)
       ), group}
    end

    case Valimc.Player.Host.inline(boxes) do
      {:ok, boxes} -> boxes
      :none -> []
    end
  end

  defp box(player) do
    {:ok, geometry} =
      Valimc.Living.PlayerBody.geometry(player)

    geometry.box
  end

  # The click with where its player looks (`Rules.target/3`).
  defp aimed(state, request) do
    Map.merge(request, %{
      yaw: state.player.yaw,
      pitch: state.player.pitch,
      secondary: Valimc.Player.Input.pressed?(state.player.input, :shift)
    })
  end

  defp run(state, %{kind: :mud, request: request} = command) do
    block = World.View.block(World.View.new(state.player.dimension), request.position)

    state =
      with %{} <- command.body,
           true <- block != nil and MapSet.member?(muddies(), block),
           {:ok, owner} <- owner(request.position),
           {:ok, result} when result > 0 <-
             Region.bucket(owner, {:edit, request.position, block, @mud, nil, [:updates]}) do
        state = counted(state, command)
        splash(state, request.position)
        GameEvents.emit_at(:fluid_place, request.position)
        Valimc.Player.Hand.consume(state, request.hand)
      else
        _ -> CreativeInventory.resync_inventory(state)
      end

    acknowledge(state, request)
  end

  # The tip stops growing; the shears wear and the others near it hear them.
  defp run(state, %{kind: :crop, request: request} = command) do
    block = World.View.block(World.View.new(state.player.dimension), request.position)

    state =
      with %{} <- command.body,
           %{^block => grown} <- @tips,
           {:ok, owner} <- owner(request.position),
           {:ok, result} when result > 0 <-
             Region.bucket(owner, {:edit, request.position, block, grown, nil, [:updates]}) do
        state = counted(state, command)
        transformed(state, request.position, %{sound: @cropped, particle: 0})
        Noise.make_at(state.player, :block_change, request.position, grown)
        wear_held(state, request.hand, 1)
      else
        _ -> CreativeInventory.resync_inventory(state)
      end

    acknowledge(state, request)
  end

  defp run(state, %{kind: :lodestone, request: request} = command) do
    block = World.View.block(World.View.new(state.player.dimension), request.position)

    state =
      if command.body != nil and Valimc.Player.Compasses.lodestone?(block) do
        state = Valimc.Player.Compasses.set(state, request.hand, request.position)
        counted(state, command)
      else
        CreativeInventory.resync_inventory(state)
      end

    acknowledge(state, request)
  end

  defp run(state, %{kind: :brush, request: request} = command) do
    state =
      if command.body do
        state = counted(state, command)
        Valimc.Player.Brushing.begin(state, request.hand, command.stack)
      else
        state
      end

    acknowledge(state, request)
  end

  defp run(state, %{kind: :debug, request: request} = command) do
    with %{} <- command.body,
         {:ok, owner} <- owner(request.position),
         true <- DebugStick.cycle(state, owner, request.position, command.stack) do
      state |> counted(command) |> acknowledge(request)
    else
      _ -> state |> CreativeInventory.resync_inventory() |> acknowledge(request)
    end
  end

  defp run(state, %{kind: :correction, request: request}) do
    limited(state, request, Inventory.held(state.inventory, request.hand))
    state = CreativeInventory.resync_inventory(state)
    acknowledge(state, request)
  end

  defp run(state, %{kind: :crystal, request: request} = command) do
    placed =
      with %{} <- command.body,
           {:ok, owner} <- owner(request.position),
           :ok <- Region.place_crystal(owner, request.position, [box(state.player)]),
           do: true,
           else: (_ -> false)

    state =
      if placed do
        {x, y, z} = request.position
        Noise.make_at(state.player, :entity_place, {x, y + 1, z})
        counted(state, command)
      else
        state
      end

    state =
      if placed and command.mode == :survival,
        do: use_up(state, command),
        else: CreativeInventory.resync_inventory(state)

    acknowledge(state, request)
  end

  # `MapItem.useOn`: the banner goes on the map, or comes off it.
  defp run(state, %{kind: :mark, request: request} = command) do
    block = World.View.block(World.View.new(state.player.dimension), request.position)

    marked =
      with %{} <- command.body,
           colour when colour != nil <- Valimc.World.Maps.Banners.colour(block),
           {:ok, owner} <- owner(request.position),
           {:ok, entry} <- Region.block_entity(owner, request.position),
           banner = {colour, Valimc.World.Maps.Banners.name(entry)},
           id = Valimc.Menus.MapItems.id(command.stack),
           true <- Valimc.World.Maps.toggle_banner(id, request.position, banner),
           do: counted(state, command),
           else: (_ -> state)

    marked |> CreativeInventory.resync_inventory() |> acknowledge(request)
  end

  # `ArmorStandItem.useOn`: in the cell the click places in, not from below,
  # facing the player by eighths of a turn.
  defp run(state, %{kind: :stand, request: request} = command) do
    at = request.position

    placed =
      with true <- request.face != 0,
           %{} <- command.body,
           %{^at => block} <- Valimc.Player.Buckets.read(state.player.dimension, [at]),
           {:ok, %{position: cell}} <-
             Rules.target(command.stack.item_id, block, aimed(state, request)),
           {:ok, owner} <- owner(cell),
           :ok <-
             Region.place_stand(owner, %{
               cell: cell,
               stack: command.stack,
               yaw: Valimc.Entity.Creation.stand_yaw(state.player.yaw),
               operator: Valimc.Admin.Permissions.operator?(state.player)
             }),
           do: true,
           else: (_ -> false)

    state = if placed, do: counted(state, command), else: state

    state =
      if placed and command.mode == :survival,
        do: use_up(state, command),
        else: CreativeInventory.resync_inventory(state)

    acknowledge(state, request)
  end

  # `CushionItem.useOn`: on top of what was clicked, in the middle of its cell.
  defp run(state, %{kind: :cushion, request: request} = command) do
    {ex, ey, ez} = Valimc.Living.Interaction.eye(state.player)
    view = World.View.new(state.player.dimension)

    placed =
      with %{} <- command.body,
           block when block != nil <- World.View.block(view, request.position),
           {:ok, cell, position} <-
             Cushion.spot(block, aimed(state, request), {ex * 1.0, ey * 1.0, ez * 1.0}),
           {:ok, owner} <- owner(cell),
           do:
             Region.lay_cushion(owner, %{
               cell: cell,
               position: position,
               yaw: Cushion.yaw(state.player.yaw),
               stack: command.stack,
               operator: Valimc.Admin.Permissions.operator?(state.player)
             }),
           else: (_ -> :refused)

    state = if placed == :ok, do: counted(state, command), else: state

    state =
      if placed == :ok and command.mode == :survival,
        do: use_up(state, command),
        else: CreativeInventory.resync_inventory(state)

    acknowledge(state, request)
  end

  # `HangingEntityItem.useOn`: on the face clicked, a painting on a wall
  # only. Where it does not fit the item stays, but was used.
  defp run(state, %{kind: :hang, request: request} = command) do
    type = Hanging.of_item(command.stack)
    {_, y, _} = cell = Rules.adjacent(request)

    placed =
      with %{} <- command.body,
           true <-
             if(Hanging.frame?(type),
               do: World.Dimension.in_height?(y, state.player.dimension),
               else: Hanging.horizontal?(request.face)
             ),
           {:ok, owner} <- owner(cell),
           do:
             Region.hang(owner, %{
               type: type,
               cell: cell,
               facing: request.face,
               stack: command.stack,
               operator: Valimc.Admin.Permissions.operator?(state.player)
             }),
           else: (_ -> :refused)

    state = if placed in [:ok, :consumed], do: counted(state, command), else: state

    state =
      if placed == :ok and command.mode == :survival,
        do: use_up(state, command),
        else: CreativeInventory.resync_inventory(state)

    acknowledge(state, request)
  end

  defp run(state, %{kind: kind, request: request} = command) when kind in [:spawn_egg, :cart] do
    used =
      command.body != nil and
        if kind == :cart,
          do: Valimc.Player.Carts.place(state, request.position, command.stack),
          else: Valimc.Player.SpawnEggs.use_on(state, request, command.stack)

    state = if used, do: counted(state, command), else: state

    state =
      if used and command.mode == :survival,
        do: use_up(state, command),
        else: CreativeInventory.resync_inventory(state)

    acknowledge(state, request)
  end

  defp run(state, %{kind: :rocket, request: request} = command) do
    launched = command.body != nil and Gliding.set_off(state, request, command.stack)
    state = if launched, do: counted(state, command), else: state

    state =
      if launched and command.mode == :survival,
        do: use_up(state, command),
        else: CreativeInventory.resync_inventory(state)

    acknowledge(state, request)
  end

  defp run(state, %{kind: :ignite} = command) do
    case Valimc.World.Portal.Items.start(command, state.connection) do
      {:ok, task} ->
        {jobs, _job} =
          Jobs.track(state.jobs, :placement, task, timeout: 750, data: %{command: command})

        %{state | jobs: jobs}

      {:error, _} ->
        Menus.acknowledge_table_use(state, command.request)
    end
  end

  defp run(state, %{kind: :place} = command) do
    placed =
      with %{} = body <- command.body,
           {:ok, plan} <- plan(command.stack, command.request),
           true <- admitted?(plan, body),
           {:ok, _} <- commit(plan, data(state, command.stack, plan.candidate)),
           do: plan,
           else: (_ -> nil)

    state =
      if placed do
        %{position: position, state: block} = placed.candidate
        Events.placed(state.player.uuid, command.stack, position, block)
        heard(state, command.stack, position, block)
        Noise.make_at(state.player, :block_place, position, block)
        counted(state, command)
      else
        limited(state, command.request, command.stack)
        state
      end

    state =
      cond do
        placed == nil -> CreativeInventory.resync_inventory(state)
        command.mode == :survival -> use_up(state, command)
        true -> state
      end

    state = acknowledge(state, command.request)

    if placed != nil and Valimc.Blocks.Sign.sign?(placed.candidate.state),
      do: Signs.placed(state, placed.owner, placed.candidate.position, command.stack)

    state
  end

  # `BoneMealItem.useOn` on the clicked block, in its owner: used up in
  # survival when the block took it; what the generator grows (a sapling's
  # tree, a grass block's flowers) grows in a task.
  defp run(state, %{kind: :bone_meal, request: request} = command) do
    used =
      with %{} <- command.body,
           {:ok, owner} <- owner(request.position),
           corals = Valimc.World.Growth.corals?(state.player.dimension, Rules.adjacent(request)),
           {:ok, result} when result > 0 <-
             Region.bucket(owner, {:bone_meal, request.position, request.face, corals}) do
        if result == 2,
          do: Valimc.World.Growth.start(state.player.dimension, request.position)

        true
      else
        _ -> false
      end

    state =
      if used do
        Noise.use_item(state.player, command.stack, :item_interact_finish)
        counted(state, command)
      else
        state
      end

    state =
      if used and command.mode == :survival,
        do: use_up(state, command),
        else: CreativeInventory.resync_inventory(state)

    acknowledge(state, request)
  end

  # `HoneycombItem.useOn`: the clicked copper waxed in its owner, with the
  # wax particles (level event 3003) at it and a joined chest's other half,
  # and the wax sound once for each, to the others near it; one honeycomb is
  # used up in survival.
  defp run(state, %{kind: :wax, request: request} = command) do
    block = World.View.block(World.View.new(state.player.dimension), request.position)

    waxed =
      with %{} <- command.body,
           {:ok, owner} <- owner(request.position),
           {:ok, [_ | _] = positions} <- Region.wax(owner, request.position) do
        positions
      else
        _ -> nil
      end

    state =
      case waxed do
        nil ->
          CreativeInventory.resync_inventory(state)

        positions ->
          state = counted(state, command, block)
          for at <- positions, do: Noise.make_at(state.player, :block_change, at)
          {x, y, z} = request.position
          key = Grid.section(state.player.dimension, Grid.chunk_key(x, z))
          at = {x + 0.5, y + 0.5, z + 0.5}
          events = for position <- positions, do: {position, 3003, 0}
          World.publish(key, {:level_events, events, state.connection})

          for _ <- positions do
            packet =
              Valimc.World.Sounds.packet(
                "minecraft:item.honeycomb.wax_on",
                :block,
                at,
                :rand.uniform(1 <<< 62)
              )

            World.publish(key, {:sound, at, 16.0, packet, state.connection})
          end

          if command.mode == :survival,
            do: use_up(state, Map.put(command, :item, command.stack.item_id)),
            else: CreativeInventory.resync_inventory(state)
      end

    acknowledge(state, request)
  end

  # `BlockTransformer.transformBlock` on the clicked block, in its owner:
  # the entry's sound to the others near it and its particles, and the
  # tool's wear in survival.
  defp run(state, %{kind: :transform, request: request} = command) do
    block = World.View.block(World.View.new(state.player.dimension), request.position)

    applied =
      with %{} <- command.body,
           {:ok, owner} <- owner(request.position),
           {:ok, index} when index > 0 <-
             Region.bucket(owner, {:transform, request.position, command.tool, request.face}) do
        Valimc.Blocks.Transformers.entry(command.tool, index - 1)
      else
        _ -> nil
      end

    state =
      case applied do
        nil ->
          CreativeInventory.resync_inventory(state)

        entry ->
          state = counted(state, command, block)
          Noise.make_at(state.player, :block_change, request.position)
          transformed(state, request.position, entry)

          # A joined copper chest's other half sends the particles too (VMC-032c4).
          if entry.type == "copper_chest" and entry.particle != 0 and is_integer(block) and
               Valimc.Blocks.Chest.copper_stage(block) != nil and
               Valimc.Blocks.Chest.part(block) != "single" do
            {x, _, z} = request.position
            other = Valimc.Blocks.Chest.connected_position(block, request.position)
            Noise.make_at(state.player, :block_change, other)
            key = Grid.section(state.player.dimension, Grid.chunk_key(x, z))
            World.publish(key, {:level_events, [{other, entry.particle, 0}], state.connection})
          end

          if command.mode == :survival, do: wear(state, command, entry), else: state
      end

    acknowledge(state, request)
  end

  # Others hear `block` placed (`BlockItem.place`), a bucket's snow by the
  # bucket (`SolidBucketItem`).
  defp heard(state, stack, at, block) do
    case Valimc.Data.AiFacts.place_sound(block) do
      nil -> :ok
      sound -> publish_placed(state, stack, at, sound)
    end
  end

  defp publish_placed(state, stack, {x, y, z}, {sound, volume, pitch}) do
    sound =
      if Rules.bucket?(stack.item_id), do: "minecraft:item.bucket.empty_powder_snow", else: sound

    at = {x + 0.5, y + 0.5, z + 0.5}
    {volume, seed} = {(volume + 1.0) / 2.0, :rand.uniform(1 <<< 62)}

    packet =
      Valimc.Protocol.CombatPackets.sound(sound, "block", at, volume, pitch * 0.8, seed)

    key = Grid.section(state.player.dimension, Grid.chunk_key(x, z))
    World.publish(key, {:sound, at, 16.0, packet, state.connection})
  end

  defp transformed(state, {x, y, z} = position, entry) do
    key = Grid.section(state.player.dimension, Grid.chunk_key(x, z))
    at = {x + 0.5, y + 0.5, z + 0.5}

    if entry.sound do
      packet = Valimc.World.Sounds.packet(entry.sound, :block, at, :rand.uniform(1 <<< 62))
      World.publish(key, {:sound, at, 16.0, packet, state.connection})
    end

    if entry.particle != 0,
      do: World.publish(key, {:level_events, [{position, entry.particle, 0}], state.connection})
  end

  # A tool wears by the entry's damage (`hurtAndBreak`); a stackable item is
  # used up instead, when the entry consumes it.
  defp wear(state, command, entry) do
    stack = Inventory.get(state.inventory, command.slot)

    if stack != command.stack do
      CreativeInventory.resync_inventory(state)
    else
      {next, broken} =
        if Valimc.Protocol.ItemStack.max_stack_size(stack) > 1,
          do: {used(stack, not entry.consume), nil},
          else: Valimc.Living.Durability.hurt_and_break(stack, entry.damage, false)

      worn(state, command.slot, command.request.hand, next, broken)
    end
  end

  @doc """
  The item held in `hand` wears by `cost` (`hurtAndBreak`; VMC-039c: shears
  on a beehive or pumpkin), unless the player has infinite materials. What
  breaks becomes the item `left`, if given (`hurtAndConvertOnBreak`).
  """
  def wear_held(state, hand, cost, left \\ nil) do
    slot = if hand == :off, do: 45, else: 36 + state.inventory.selected
    stack = Inventory.get(state.inventory, slot)
    infinite = state.inventory.infinite_materials

    case Valimc.Living.Durability.hurt_and_break(stack, cost, infinite) do
      {^stack, nil} -> state
      {nil, broken} -> worn(state, slot, hand, left && converted(broken, left), broken)
      {next, nil} -> worn(state, slot, hand, next, nil)
    end
  end

  # `transmuteCopy`, whole again.
  defp converted(broken, item) do
    id = Valimc.Protocol.ItemTypes.id(item)
    %{broken | item_id: id, components: Map.delete(broken.components, "minecraft:damage")}
  end

  @doc """
  One of the stack in `hand` used up (`ItemStack.consume(1, player)`): kept
  by a player with infinite materials.
  """
  def use_one(state, hand), do: use_up(state, hand, 1)

  @doc "`use_one/2` of `taken` of it."
  def use_up(state, _hand, 0), do: state

  def use_up(state, hand, taken) do
    slot = if hand == :off, do: 45, else: 36 + state.inventory.selected

    case Inventory.get(state.inventory, slot) do
      %{count: count} = stack when not state.inventory.infinite_materials ->
        next = if count > taken, do: %{stack | count: count - taken}
        {:ok, inventory} = Inventory.creative(state.inventory, slot, next)
        state = %{state | inventory: inventory} |> CreativeInventory.resync_inventory()
        Valimc.Player.ItemUse.publish_equipment(state)

      _ ->
        state
    end
  end

  defp worn(state, slot, hand, next, broken) do
    state = Valimc.Player.ItemUse.broke(state, broken, hand)
    {:ok, inventory} = Inventory.creative(state.inventory, slot, next)

    %{state | inventory: inventory}
    |> CreativeInventory.resync_inventory()
    |> Valimc.Player.ItemUse.publish_equipment()
  end

  @doc "The portal item's use ended (`Valimc.World.Portal.Items`): it wears and is acknowledged."
  def ignited(state, command, outcome, after_ack) do
    if match?({:refused, _}, outcome), do: limited(state, command.request, command.stack)
    state = Valimc.World.Portal.Items.used(state, command, outcome)
    send_packets(state, [Packets.ack(command.request.sequence) | after_ack])
    state
  end

  @doc """
  What is left of the held `stack` after it placed a block: one fewer, nil
  when that was the last; creative players (`infinite`) keep it whole.
  """
  def used(stack, true), do: stack
  def used(%{count: 1}, false), do: nil
  def used(stack, false), do: %{stack | count: stack.count - 1}

  # A survival placement uses up one of the held stack, as the client
  # predicted; a solid bucket leaves an empty bucket (`SolidBucketItem`).
  defp use_up(state, command) do
    stack = command.stack

    if Inventory.get(state.inventory, command.slot) == stack do
      left =
        if Rules.bucket?(stack.item_id) and not state.inventory.infinite_materials,
          do: Valimc.Protocol.ItemStack.new("bucket"),
          else: used(stack, state.inventory.infinite_materials)

      slots =
        case left do
          nil -> Map.delete(state.inventory.slots, command.slot)
          left -> Map.put(state.inventory.slots, command.slot, left)
        end

      inventory =
        %{state.inventory | slots: slots} |> Inventory.cancel_drag() |> Inventory.advance()

      %{state | inventory: inventory}
      |> Mining.cancel_mining()
      |> ItemUse.stop_item_use()
      |> CreativeInventory.resync_inventory()
    else
      CreativeInventory.resync_inventory(state)
    end
  end

  @doc """
  A creative player's break at `position` (`start_destroy_block`): the
  block goes at once, then both are resent before the acknowledgement.
  """
  def destroy(state, position, sequence, eye) do
    held = Inventory.held(state.inventory, :main)

    cond do
      DebugStick.stick?(held) ->
        state |> DebugStick.select(position, held) |> untouched(position, sequence)

      # A sword, a mace or a trident (`Item.canDestroyBlock`).
      not Valimc.Blocks.MiningTools.can_destroy?(held, true) ->
        untouched(state, position, sequence)

      true ->
        remove(state, position, sequence, eye)
    end
  end

  defp untouched(state, position, sequence),
    do: acknowledge(state, %{position: position, sequence: sequence}, [position])

  defp remove(state, position, sequence, eye) do
    with {:ok, owner} <- owner(position),
         {:ok, observed} <- Region.observe_blocks(owner, [position]),
         true <-
           Valimc.Living.Interaction.within_block?(
             Valimc.Living.Interaction.block_range(state.player),
             eye,
             position
           ),
         # Operator blocks stay for others (`ServerPlayerGameMode.destroyBlock`).
         true <-
           not Valimc.Blocks.Placement.operator_block?(observed.blocks[position]) or
             Valimc.Player.CommandBlocks.operator?(state) do
      block = observed.blocks[position]
      if Hearts.heart?(block), do: Region.heart_struck(owner, position, state.player.uuid)

      # Cutting a tripwire and taking the other half changed what the fence
      # covers.
      changed =
        Mining.disarmed(state, owner, position, block) != block or halved(state, position, block)

      again = if changed, do: Region.observe_blocks(owner, [position]), else: {:ok, observed}

      # The other half may have taken this one with it.
      done =
        with {:ok, again} <- again do
          if again.blocks[position] == Valimc.Blocks.after_removal(block),
            do: :ok,
            else: Region.destroy_block(owner, again.fence, position, deadline())
        end

      if done == :ok or match?({:ok, _}, done) do
        Mining.broken(state, position, block)
        Noise.make_at(state.player, :block_destroy, position, block)
        anger_guards(owner, block, state.player.uuid)
      end
    end

    acknowledge(state, %{position: position, sequence: sequence}, [position])
  end

  # The half that would drop its loot goes first, with none
  # (`Breaking.paying_half/2`). Whether there was one.
  defp halved(state, position, block) do
    with {_, _, _} = at <- Valimc.Blocks.Breaking.paying_half(block, position),
         {:ok, owner} <- owner(at),
         {:ok, observed} <- Region.observe_blocks(owner, [at]),
         other = observed.blocks[at],
         true <- Valimc.Blocks.Breaking.halves?(block, other),
         :ok <- Region.destroy_block(owner, observed.fence, at, deadline()) do
      Mining.broken(state, at, other)
      true
    else
      _ -> false
    end
  end

  tagged(guarded(tags), do: MapSet.new(ids(tags, "block", "guarded_by_piglins")))

  @doc """
  Breaking what piglins guard angers those around, whoever breaks it
  (`Block.playerWillDestroy`).
  """
  def anger_guards(owner, block, player) do
    if MapSet.member?(guarded(), Valimc.Data.Blocks.block_id(block)),
      do: Region.mob_event(owner, {:anger, {:player, player}, false})
  end

  # The clicked and adjacent blocks go back to the client (with preserved
  # block entity data after the acknowledgement, which the client otherwise
  # drops while its prediction is pending).
  defp acknowledge(state, request, positions \\ nil) do
    positions = positions || Enum.uniq([request.position, Rules.adjacent(request)])

    updates =
      positions
      |> Enum.group_by(fn {x, _, z} ->
        Grid.region_key(Grid.chunk_key(x, z))
      end)
      |> Enum.flat_map(fn {key, positions} ->
        with {:ok, owner} <-
               World.existing_owner(Grid.section(state.player.dimension, key, :section)),
             :ok <- Region.correct_blocks(owner, positions, state.connection) do
          for position <- positions,
              {:ok, update} <- [Region.block_entity_update(owner, position)],
              update != nil,
              do: update
        else
          _ -> []
        end
      end)

    send_packets(state, [Packets.ack(request.sequence) | updates])
    state
  end

  # What the item gives the placed block (VMC-005d); a sign's text follows it
  # (`Signs.placed/4`).
  defp data(state, stack, %{position: position, state: block}) do
    operator = Valimc.Player.CommandBlocks.operator?(state)

    with false <- Valimc.Blocks.Sign.sign?(block),
         compound = Valimc.Blocks.BlockData.compound(stack, block, position, operator),
         compound when compound != nil <- built(compound, block, position, state.player.name),
         do: {position, compound},
         else: (_ -> nil)
  end

  # A structure block or jigsaw block takes its item's data over what a new one
  # holds, and a structure block who placed it (`createdBy`).
  defp built(compound, block, position, name) do
    cond do
      StructureBlock.structure_block?(block) ->
        {:compound, fields} = StructureBlock.write(StructureBlock.read(nil, block), position)
        {:compound, fields |> over(compound) |> Map.put("author", {:string, name})}

      compound != nil and Jigsaw.jigsaw?(block) ->
        {:compound, fields} = Jigsaw.write(Jigsaw.read(nil, block), position)
        {:compound, over(fields, compound)}

      # What `Section.BuilderBlocks` asks its test blocks about is kept from the start.
      TestBlock.test_block?(block) ->
        {:compound, fields} = TestBlock.write(TestBlock.read(nil, block), position)
        {:compound, over(fields, compound)}

      compound != nil and TestInstance.instance?(block) ->
        {:compound, fields} = TestInstance.write(TestInstance.read(nil, block), position)
        {:compound, over(fields, compound)}

      true ->
        compound
    end
  end

  defp over(fields, {:compound, given}), do: Map.merge(fields, given)
  defp over(fields, nil), do: fields

  defp owner({x, _, z}),
    do:
      World.existing_owner(
        Grid.section(
          Valimc.World.Dimension.current(),
          Grid.chunk_key(x, z)
        )
      )

  defp deadline, do: System.monotonic_time(:millisecond) + 250

  defp admitted?(plan, body) do
    {x, _, z} = plan.candidate.position

    MapSet.member?(body.chunks, Grid.chunk_key(x, z)) and
      not Kernel.obstructs?(plan.candidate.state, plan.candidate.position, @placement, body.boxes)
  end

  # The click's target (the clicked block, when the held item replaces it,
  # else the cell beside the clicked face) and what vanilla writes there,
  # which the owner's placement rules decide from the cells around it
  # (VMC-029d): the placed block and a door's, bed's or tall plant's other
  # half. The two cells may lie in different sections of the group
  # (VMC-077z); the writes go to the target's, all of them in it. Cells in
  # two groups are refused.
  defp plan(%{item_id: item} = stack, request) do
    adjacent = Rules.adjacent(request)

    with {:ok, sections} <- observe([request.position, adjacent]),
         blocks = sections |> Map.values() |> Enum.map(& &1.blocks) |> Enum.reduce(&Map.merge/2),
         {:ok, %{position: target, values: values}} <-
           Rules.target(item, blocks[request.position], request),
         key = section_key(target),
         %{owner: owner, fence: fence} = sections[key],
         {:ok, writes} <- Region.placement(owner, item, values, target),
         candidate = main_write(writes, target),
         candidate = %{
           candidate
           | state: Valimc.Blocks.BlockData.placed_state(stack, candidate.state)
         },
         {:ok, batch} <-
           batch(writes, key, candidate, {item, values, target}) do
      {:ok, %{owner: owner, revision: fence, candidate: candidate, batch: batch}}
    end
  end

  # A bed whose head lies over the section's line is placed by the rules'
  # run (`Region.place_pair/5`), which writes in both sections.
  defp batch(writes, key, candidate, click) do
    if Enum.all?(writes, fn {position, _} -> section_key(position) == key end),
      do: BlockBatch.prepare(Map.put(Map.new(writes), candidate.position, candidate.state)),
      else: {:ok, {:pair, click, writes}}
  end

  defp commit(%{batch: {:pair, click, writes}} = plan, _data),
    do: Region.place_pair(plan.owner, plan.revision, click, writes, deadline())

  defp commit(%{batch: %BlockBatch{}} = plan, data),
    do: Region.place_block(plan.owner, plan.revision, plan.batch, deadline(), data)

  # The placed block: the one at the target, or the only one written (a
  # scaffolding placed along a column).
  defp main_write(writes, target) do
    {position, state} = List.keyfind(writes, target, 0) || hd(writes)
    %{position: position, state: state}
  end

  # `positions` read at their sections' owners, by section key, when one
  # group holds them all.
  defp observe(positions) do
    owners =
      positions
      |> Enum.uniq()
      |> Enum.group_by(&section_key/1)
      |> Enum.reduce_while(%{}, fn {key, positions}, acc ->
        case owner(hd(positions)) do
          {:ok, owner} -> {:cont, Map.put(acc, key, {owner, positions})}
          error -> {:halt, error}
        end
      end)

    with %{} <- owners,
         [_] <- owners |> Map.values() |> Enum.uniq_by(fn {{pid, _}, _} -> pid end) do
      Enum.reduce_while(owners, {:ok, %{}}, fn {key, {owner, positions}}, {:ok, acc} ->
        case Region.observe_blocks(owner, positions) do
          {:ok, observed} ->
            {:cont,
             {:ok,
              Map.put(acc, key, %{owner: owner, fence: observed.fence, blocks: observed.blocks})}}

          error ->
            {:halt, error}
        end
      end)
    else
      [_, _ | _] -> {:error, :cross_owner_placement}
      error -> error
    end
  end

  defp section_key({x, _, z}), do: Grid.region_key(Grid.chunk_key(x, z))
end
