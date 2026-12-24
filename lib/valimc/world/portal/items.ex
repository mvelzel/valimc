defmodule Valimc.World.Portal.Items do
  @moduledoc """
  Items that make portals, used on a block (VMC-026b2, VMC-026b3):

  - Flint and steel and fire charges, as vanilla's `FlintAndSteelItem.useOn`
    and `FireChargeItem.useOn`: fire goes on the clicked face where
    `BaseFireBlock.canBePlacedAt` allows it, and in an empty nether portal
    frame of the overworld or the Nether the portal opens instead
    (`Valimc.World.Portal.Fire.ignite/4`). In survival a flint and steel wears by
    one and a fire charge is used up.
  - Eyes of ender, as `EnderEyeItem.useOn`: one fills an end portal frame
    without an eye, and a completed frame opens the end portal
    (`Valimc.World.Portal.EndPortal`). In survival the eye is used up.

  - TNT clicked with either primes (`TntBlock.useItemOn`, VMC-050a): the
    block gives way to a primed TNT with an 80-tick fuse, in one box edit,
    when the TNT game rule allows it.

  - An unlit campfire, candle or candle cake that is not waterlogged lights
    instead (`Valimc.Blocks.Lightable`).

  An eye used in the air flies
  to a stronghold (`Valimc.Player.Projectiles`, VMC-026d).

  The use runs as the connection's placement job: a task reads the clicked
  neighbourhood, commits per region owner, then has the owners resend the
  clicked blocks before the acknowledgement.
  """
  alias Valimc.Data.Grid
  import Bitwise, only: [<<<: 2]
  alias Valimc.World.Portal.{Access, EndPortal, Fire}
  alias Valimc.Blocks.{Lightable, PortalBlocks, PortalShape}
  alias Valimc.Player.Statistics
  alias Valimc.Protocol.{Data, ItemStack}
  alias Valimc.World
  alias Valimc.World.Region

  @flint Data.item("flint_and_steel")
  @charge Data.item("fire_charge")
  @eye Data.item("ender_eye")

  @doc "Whether a held stack makes portals."
  def item?(%ItemStack{item_id: id}), do: id in [@flint, @charge, @eye]
  def item?(_), do: false

  @doc "Start the use of `command` (from `Valimc.Player.Placement`) in a task."
  def start(command, connection) do
    {:ok,
     Task.Supervisor.async_nolink(
       Valimc.TransferWorkers,
       Valimc.World.Dimension.bind(fn ->
         outcome =
           if command.body,
             do: light(Map.put(command, :connection, connection)),
             else: {:refused, :player_admission}

         with {:ok, after_ack} <- correct(command.request, connection),
              do: {:ok, outcome, after_ack}
       end)
     )}
  rescue
    RuntimeError -> {:error, :placement_workers_busy}
  catch
    :exit, _ -> {:error, :placement_workers_busy}
  end

  defp light(%{item: @eye, request: request} = command) do
    read = Access.reader()
    frame = read.(request.position)

    cond do
      System.monotonic_time(:millisecond) > command.expires ->
        {:refused, :expired}

      not EndPortal.frame?(frame) or EndPortal.eye?(frame) ->
        {:refused, :not_an_empty_frame}

      true ->
        with :ok <- Access.commit([{request.position, EndPortal.with_eye(frame)}]) do
          {x, _, z} = request.position

          key =
            Grid.section(
              Valimc.World.Dimension.current(),
              Grid.chunk_key(x, z)
            )

          World.publish(key, {:level_events, [{request.position, 1503, 0}]})

          opened =
            case EndPortal.opening(Access.reader(), request.position) do
              nil ->
                false

              cells ->
                edits = EndPortal.portal_edits(cells)
                :ok = Access.destroy(edits)
                :ok = Access.commit(edits)
                {cx, cy, cz} = Enum.at(cells, 4)
                World.global_level_event(key, 1038, {cx, cy, cz}, 0)
                Valimc.World.Portal.Warm.start(:end_portal, {cx, cy, cz})
                true
            end

          {:ignited, %{item: @eye, portal: opened}}
        else
          error -> {:refused, error}
        end
    end
  catch
    :exit, _ -> {:refused, :region_unavailable}
  end

  defp light(%{request: request} = command) do
    dimension = Valimc.World.Dimension.current()
    {min_y, _height} = Valimc.World.Dimension.bounds()
    position = Valimc.Blocks.Placement.adjacent(request)
    read = Access.reader()
    clicked = read.(request.position)

    cond do
      System.monotonic_time(:millisecond) > command.expires ->
        {:refused, :expired}

      clicked != nil and Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(clicked)) == "tnt" ->
        prime(dimension, request.position, clicked, command)

      Lightable.can_light?(clicked) ->
        lit = Lightable.with_lit(clicked, true)

        case Access.commit([{request.position, lit}]) do
          :ok -> ignited(dimension, request.position, command, false, :block_change)
          error -> {:refused, error}
        end

      not World.Chunk.valid_y?(elem(position, 1)) ->
        {:refused, :outside_build_height}

      not Fire.placeable?(read, position, facing(request.yaw), dimension, min_y) ->
        {:refused, :fire_not_placeable}

      true ->
        edits =
          case Fire.ignite(read, position, dimension, min_y) do
            {:portal, shape} ->
              state = PortalBlocks.portal(shape.axis)
              for cell <- PortalShape.positions(shape), do: {cell, state}

            {:fire, state} ->
              [{position, state}]

            :none ->
              []
          end

        portal = match?([_, _ | _], edits)

        case Access.commit(edits) do
          :ok ->
            if portal, do: Valimc.World.Portal.Warm.start(:nether_portal, elem(hd(edits), 0))
            ignited(dimension, position, command, portal, :block_place)

          error ->
            {:refused, error}
        end
    end
  catch
    :exit, _ -> {:refused, :region_unavailable}
  end

  # The item's sound at what it lit. Flint and steel's reaches everyone but
  # its user, whose client played it; a fire charge's reaches everyone.
  defp ignited(dimension, {x, y, z} = position, command, portal, event) do
    at = {x + 0.5, y + 0.5, z + 0.5}
    key = Grid.section(dimension, Grid.chunk_key(x, z))

    {sound, pitch, except} =
      if command.item == @flint,
        do: {"minecraft:item.flintandsteel.use", float() * 0.4 + 0.8, command[:connection]},
        else: {"minecraft:item.firecharge.use", (float() - float()) * 0.2 + 1.0, nil}

    packet = Valimc.World.Sounds.packet(sound, :block, at, :rand.uniform(1 <<< 62), pitch)
    World.publish(key, {:sound, at, 16.0, packet, except})
    {:ignited, %{item: command.item, portal: portal, noise: {event, position}}}
  end

  defp float, do: :rand.uniform(16_777_216) / 16_777_216 - 1 / 16_777_216

  defp prime(dimension, {x, _, z} = position, state, command) do
    if Valimc.World.GameRules.get(:tnt_explodes) do
      part = %{
        edits: %{position => Valimc.Data.Blocks.default_state("air")},
        expected: %{position => state},
        entities: [Valimc.World.Explosion.primed_record(position, 80, command.by)]
      }

      case Valimc.World.BoxEdit.commit(dimension, %{Grid.region_key(Grid.chunk_key(x, z)) => part}) do
        :ok ->
          Valimc.World.Sounds.play(position, "minecraft:entity.tnt.primed", :block)
          {:ignited, %{item: command.item, portal: false, noise: {:prime_fuse, position}}}

        error ->
          {:refused, error}
      end
    else
      {:refused, :tnt_disabled}
    end
  end

  # `Direction.fromYRot`: the horizontal direction a player with `yaw` faces.
  defp facing(yaw) do
    case Bitwise.band(floor(yaw / 90.0 + 0.5), 3) do
      0 -> :south
      1 -> :west
      2 -> :north
      3 -> :east
    end
  end

  # The client predicted fire on the clicked face; the owners resend both blocks.
  defp correct(request, connection) do
    [request.position, Valimc.Blocks.Placement.adjacent(request)]
    |> Enum.uniq()
    |> Enum.group_by(fn {x, _, z} ->
      Grid.region_key(Grid.chunk_key(x, z))
    end)
    |> Enum.reduce_while({:ok, []}, fn {key, positions}, {:ok, packets} ->
      with {:ok, owner} <-
             World.existing_owner(Grid.section(Valimc.World.Dimension.current(), key, :section)),
           :ok <- Region.correct_blocks(owner, positions, connection) do
        {:cont, {:ok, packets}}
      else
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  The item's wear after a lit fire (`hurtAndBreak(1)`, `consume(1)`); creative
  players keep it.
  """
  def used(state, command, {:ignited, lit}) do
    with %{noise: {event, position}} <- lit,
         do: Valimc.Player.Noise.make_at(state.player, event, position)

    Statistics.used(state, command.item)
    inventory = state.inventory
    slot = if command.request.hand == :off, do: 45, else: 36 + inventory.selected
    stack = Valimc.Menus.Inventory.get(inventory, slot)

    if inventory.infinite_materials or stack == nil or stack.item_id != command.item do
      state
    else
      {next, broken} =
        if stack.item_id == @flint,
          do: Valimc.Living.Durability.hurt_and_break(stack, 1, false),
          else: {if(stack.count > 1, do: %{stack | count: stack.count - 1}), nil}

      {:ok, inventory} = Valimc.Menus.Inventory.creative(inventory, slot, next)

      state =
        %{state | inventory: inventory} |> Valimc.Player.CreativeInventory.resync_inventory()

      Statistics.broke(state, broken)

      if broken do
        packet = Valimc.Protocol.Packets.item_break(state.player.entity_id, command.request.hand)
        Valimc.Protocol.Codec.send_packets(state, [packet])
        Valimc.Player.Movement.broadcast_player_packet(state, packet)
      end

      Valimc.Player.ItemUse.publish_equipment(state)
    end
  end

  def used(state, _command, _outcome), do: state
end
