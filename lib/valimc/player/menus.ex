defmodule Valimc.Player.Menus do
  @moduledoc """
  A player's block menus (VMC-069, VMC-077i3): crafting tables, chests,
  barrels, furnaces, hoppers, droppers, dispensers and ender chests. The
  block's owner is the player's own group, so opening, every click and each
  refresh is a plain call to it (`Region.menu/4`,
  `Region.container_click/6`) answered at once; a crafting table's and an
  ender chest's clicks stay in the session (an ender chest's slots are the
  player's, `Valimc.Player.EnderChest`), and what a click or a close throws
  out drops at once (`Valimc.Player.Items`).

  An open container view is subscribed at its owner: another player's click,
  a furnace's progress or the block's removal arrive as events that mark the
  view for a refresh, check it, or close it.
  """
  alias Valimc.Data.{Blocks, Grid}
  alias Valimc.Protocol.{Data, Packets, Wire}

  alias Valimc.Player.{
    Books,
    CreativeInventory,
    EnderChest,
    Food,
    Hand,
    Items,
    ItemUse,
    Mining,
    Placement,
    RecipeBook,
    Signs,
    Statistics
  }

  alias Valimc.Player.Advancements.Events
  alias Valimc.Menus.{Click, Inventory, Menu, RecipePlacement, Recipes}
  alias Valimc.Player.Input
  alias Valimc.World
  alias Valimc.World.Region

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @containers Valimc.Menus.MenuAccess.containers()
  @openers Valimc.Menus.MenuAccess.openers()

  # A crafting gesture repeats while its result stays the same (vanilla's
  # `quickMoveStack` loop), at most this often per click.
  @repeats 64

  @doc "Use of the block at `position` (a `use_item_on`): open its menu, or place against it."
  def use_block(state, position, request) do
    # Beds and respawn anchors (VMC-040a) come first.
    case Valimc.Player.SpawnBlocks.use(state, position, request) do
      {:used, state} -> acknowledge_table_use(state, request)
      :pass -> use_menu(state, position, request)
    end
  end

  defp use_menu(state, {x, _, z} = position, request) do
    section = Grid.section(state.player.dimension, Grid.chunk_key(x, z))

    with {:ok, owner} <- World.existing_owner(section),
         decision when not is_tuple(decision) or elem(decision, 0) != :error <-
           Region.menu(
             owner,
             state.connection,
             position,
             grant(state, :open, request.hand)
             |> Map.put(:face, request.face)
             # Loot that has to be searched for opens the menu later.
             |> Map.put(:use, request)
             # Where on the face it hit: a bookshelf's or shelf's slot (VMC-032c6b).
             |> Map.put(:cursor, request.cursor)
           ) do
      used_on(state, position, request, decision)

      state =
        if foreseen?(state, decision),
          do: Valimc.Player.Swing.foreseen(state, request.hand),
          else: state

      case decision do
        :open ->
          Statistics.opened(state, Blocks.id("crafting_table"))
          open_table_menu(state, position, owner, request.sequence)

        # VMC-038: an enchanting table.
        {:open, :enchanting} ->
          Valimc.Player.Enchanting.open(state, position, owner, request.sequence)

        {:open, :beacon} ->
          Statistics.opened(state, Blocks.id("beacon"))
          Valimc.Player.Beacon.open(state, position, owner, request.sequence)

        {:open, kind}
        when kind in [:anvil, :grindstone, :smithing, :cartography, :loom, :stonecutter] ->
          table = kind in [:smithing, :cartography]
          Statistics.opened(state, Blocks.id("#{kind}#{if table, do: "_table"}"))
          Valimc.Player.Anvil.open(state, kind, position, owner, request.sequence)

        # Shears on a beehive or pumpkin, or a shovel on a campfire.
        :sheared ->
          Statistics.used(state, Inventory.held(state.inventory, request.hand))

          state
          |> Placement.wear_held(request.hand, 1)
          |> acknowledge_table_use(request)

        # Food on a campfire (VMC-032c6d): one of the held stack goes
        # (`consumeAndReturn`, kept with infinite materials) and the server
        # swings the arm (`SUCCESS_SERVER`).
        :food ->
          Statistics.award(state.player.uuid, :interact_with_campfire)

          state
          |> swing(request)
          |> Placement.use_one(request.hand)
          |> acknowledge_table_use(request)

        # A decorated pot or jukebox took one of the held stack (VMC-032c6a).
        {:consumed, stack} ->
          state
          |> Placement.use_one(request.hand)
          |> acknowledge_table_use(request)
          |> Books.on_lectern(position, stack)

        # A vault looked at it as a key (VMC-034v): the server swings.
        {:key, taken} ->
          state
          |> Placement.use_up(request.hand, taken)
          |> swing(request)
          |> acknowledge_table_use(request)

        # A sign was dyed, clicked or opened (VMC-051a).
        {:sign, reply} ->
          if reply.consume,
            do: Statistics.used(state, Inventory.held(state.inventory, request.hand))

          state = if reply.consume, do: Placement.use_one(state, request.hand), else: state
          state = if reply.swing, do: swing(state, request), else: state
          state |> acknowledge_table_use(request) |> Signs.used(position, reply)

        # An operator's command block (VMC-053r2): its screen is open already
        # and gets what it shows.
        {:command_block, packet} ->
          send_packets(state, [packet])
          acknowledge_table_use(state, request)

        # A chiseled bookshelf gave its book (VMC-032c6b): into the inventory,
        # what does not fit thrown (`Inventory.add`, else `drop`).
        {:given, stack} ->
          state
          |> Hand.give(stack)
          |> acknowledge_table_use(request)

        # Cake, a flower pot or a cauldron (VMC-005e).
        {:hand_use, use} ->
          state
          |> Hand.used(request.hand, use)
          |> acknowledge_table_use(request)

        # A shelf swapped the held stack or the hotbar (VMC-032c6b); the
        # server swings (`SUCCESS_SERVER`).
        {:hand, stack} ->
          state
          |> set_slots(%{(36 + state.inventory.selected) => stack})
          |> swing(request)
          |> acknowledge_table_use(request)

        {:hotbar, hotbar} ->
          slots = for slot <- 0..8, into: %{}, do: {36 + slot, elem(hotbar, slot)}

          state
          |> set_slots(slots)
          |> swing(request)
          |> acknowledge_table_use(request)

        # Loot that was never rolled stays shut to a spectator (VMC-016b2).
        :sealed ->
          state
          |> Valimc.Player.Spectating.refuse("container.spectatorCantOpen")
          |> acknowledge_table_use(request)

        :pass when state.player.game_mode.current == :spectator ->
          Valimc.Player.Spectating.use(state, position, request)

        :pass ->
          Placement.execute_placement(state, request)

        # A fence took the player's leashed mobs (VMC-043c3): the server swings.
        :swing ->
          state |> swing(request) |> acknowledge_table_use(request)

        {kind, block, view} when kind in @containers ->
          Statistics.opened(state, Blocks.block_id(block))
          open_container_menu(state, kind, position, owner, block, view, request.sequence)

        {:locked, block, entry, at} ->
          state |> refused(owner, block, entry, at) |> acknowledge_table_use(request)

        _ ->
          acknowledge_table_use(state, request)
      end
    else
      _ -> acknowledge_table_use(state, request)
    end
  end

  # What the block did, the client did too (`InteractionResult.SUCCESS`): only
  # others are to see the arm. Else the server swings it, or nobody.
  defp foreseen?(%{player: %{game_mode: %{current: :spectator}}}, _decision), do: false
  defp foreseen?(_state, decision) when decision in [:pass, :sealed, :food, :swing], do: false

  defp foreseen?(_state, decision) when is_tuple(decision),
    do: elem(decision, 0) not in [:key, :sign, :hand, :hotbar]

  defp foreseen?(_state, _decision), do: true

  # `BaseContainerBlockEntity.sendChestLockedNotifications` (VMC-051f2). As in
  # vanilla it counts as opened, and piglins mind.
  defp refused(state, owner, block, entry, at) do
    Statistics.opened(state, Blocks.block_id(block))
    kind = Valimc.Menus.MenuAccess.menu(block)
    if kind in @openers, do: Region.mob_event(owner, {:anger, {:player, state.player.uuid}, true})

    name = entry[:name] || Valimc.Menus.Packets.default_name(kind, entry)
    text = Valimc.Text.translatable("container.isLocked", [name])
    seed = :rand.uniform(Bitwise.bsl(1, 62))
    sound = Valimc.World.Sounds.packet("minecraft:block.chest.locked", :block, at, seed)
    Valimc.Player.Movement.broadcast_player_packet(state, sound)
    send_packets(state, [Packets.overlay(text), sound])
    state
  end

  @doc "The loot of the container at `position` a use waited for is there: its menu opens."
  def loot_ready(%{table_menu: nil} = state, {x, _, z} = position, request) do
    section = Grid.section(state.player.dimension, Grid.chunk_key(x, z))
    grant = grant(state, :open, request.hand)

    with true <- state.life_stage == :alive,
         {:ok, owner} <- World.existing_owner(section),
         {kind, block, view} when kind in @containers <-
           Region.menu(owner, state.connection, position, grant) do
      Statistics.opened(state, Blocks.block_id(block))
      open_container_menu(state, kind, position, owner, block, view, request.sequence)
    else
      _ -> state
    end
  end

  def loot_ready(state, _position, _request), do: state

  # The held stack did something to the block (`useItemOn` that consumes).
  defp used_on(state, position, request, decision) do
    used =
      case decision do
        used when used in [:sheared, :food] -> true
        {kind, _} when kind in [:consumed, :key, :hand, :hotbar] -> true
        {:sign, reply} -> reply.consume
        {:hand_use, %{hand: {:give, _}}} -> false
        {:hand_use, use} -> not use.eat and use[:produce] != true
        _ -> false
      end

    if used do
      held = Inventory.held(state.inventory, request.hand)
      Events.used_on_block(state.player.uuid, held, position)
    end
  end

  defp set_slots(state, slots) do
    inventory =
      Enum.reduce(slots, state.inventory, fn {slot, stack}, inventory ->
        {:ok, inventory} = Inventory.creative(inventory, slot, stack)
        inventory
      end)

    Valimc.Player.ItemUse.publish_equipment(%{state | inventory: inventory})
  end

  defp swing(state, request), do: Valimc.Player.Swing.used(state, request.hand)

  def acknowledge_table_use(state, request) do
    send_packets(state, [Packets.ack(request.sequence)])
    CreativeInventory.resync_inventory(state)
  end

  # What a grant tells the owner of the player (`Valimc.Menus.MenuAccess`).
  defp grant(state, kind, hand \\ :main) do
    grant = %{
      kind: kind,
      mode: state.player.game_mode.current,
      reach: Valimc.Living.Interaction.block_range(state.player),
      eye: Valimc.Living.Interaction.eye(state.player),
      expires: System.monotonic_time(:millisecond) + 250,
      hand: hand,
      yaw: state.player.yaw,
      # Whose leashed mobs a fence takes (VMC-043c3).
      player: state.player.uuid,
      secondary: Input.pressed?(state.player.input, :shift),
      main: Inventory.held(state.inventory, :main) != nil,
      off: Inventory.held(state.inventory, :off) != nil,
      main_item:
        case Inventory.held(state.inventory, :main) do
          %{item_id: id} -> id
          nil -> nil
        end,
      item:
        case Inventory.held(state.inventory, hand) do
          %{item_id: id} -> id
          nil -> nil
        end,
      # The used stack itself, which a campfire, pot or jukebox takes one of
      # (VMC-032c6).
      held: Inventory.held(state.inventory, hand),
      # What unlocks a container, whichever hand uses it (VMC-051f2).
      key: Inventory.held(state.inventory, :main),
      # A powered shelf swaps the hotbar (VMC-032c6b); a creative player's
      # swap keeps the stack.
      hotbar: List.to_tuple(for(slot <- 36..44, do: Inventory.get(state.inventory, slot))),
      infinite: state.inventory.infinite_materials,
      # Whether it may use operator blocks (VMC-053r2).
      operator: Valimc.Player.CommandBlocks.operator?(state),
      # Whether it can eat (`canEat(false)`): a cake (VMC-005e).
      hungry: state.player.abilities.invulnerable or Food.needs?(state.player.food),
      feet: {state.player.x, state.player.y, state.player.z},
      # The opener's luck, which loot an opened chest unpacks reads.
      luck:
        Valimc.Living.Attributes.luck(
          state.player.living.effects,
          Valimc.Living.attributes(state.player.living)
        )
    }

    case state.table_menu do
      nil ->
        grant

      menu ->
        Map.merge(grant, %{
          menu: menu.kind,
          view_ref: menu[:view_ref],
          revision:
            if(
              menu.kind in @containers and
                kind not in [:refresh, :subscribe],
              do: menu.view.revision
            )
        })
    end
  end

  defp open_table_menu(state, position, owner, sequence) do
    id = rem(state.table_counter, 127) + 1

    inventory =
      %{Inventory.cancel_drag(state.inventory) | table_inputs: Tuple.duplicate(nil, 9)}
      |> Inventory.advance()

    state = state |> ItemUse.stop_item_use() |> Mining.cancel_mining()

    send_packets(state, [
      Packets.ack(sequence),
      Valimc.Menus.Packets.open_table(id),
      Valimc.Menus.Packets.table_inventory(id, inventory),
      Packets.cursor(inventory.carried)
    ])

    %{
      state
      | inventory: inventory,
        table_menu: %{kind: :table, id: id, position: position, owner: owner},
        table_counter: id
    }
  end

  defp open_container_menu(state, kind, position, owner, block, view, sequence) do
    # Opening a chest, a barrel or an ender chest angers the piglins that see
    # it (VMC-043d, `PiglinAi.angerNearbyPiglins`), unless a spectator looks in.
    if kind in @openers and state.player.game_mode.current != :spectator,
      do: Region.mob_event(owner, {:anger, {:player, state.player.uuid}, true})

    id = rem(state.table_counter, 127) + 1
    inventory = state.inventory |> Inventory.cancel_drag() |> Inventory.advance()
    state = state |> ItemUse.stop_item_use() |> Mining.cancel_mining()

    {open, content, properties} =
      case kind do
        # A chest on a jukebox has its playlist's screen (VMC-110).
        :chest ->
          {if(view[:playlist],
             do: Valimc.Menus.Packets.open_jukebox(id, view[:name]),
             else: Valimc.Menus.Packets.open_chest(id, view.rows, view[:name])
           ), Valimc.Menus.Packets.chest_inventory(id, view.rows, view.slots, inventory),
           Valimc.Menus.Packets.playlist_property(id, view[:playlist])}

        :storage ->
          {Valimc.Menus.Packets.open_storage(id, view.kind, view[:name]),
           Valimc.Menus.Packets.storage_inventory(id, view.kind, view.slots, inventory), []}

        :ender_chest ->
          {Valimc.Menus.Packets.open_storage(id, :ender_chest),
           Valimc.Menus.Packets.storage_inventory(
             id,
             :ender_chest,
             EnderChest.slots(state.player),
             inventory
           ), []}

        machine when machine in [:hopper, :dispenser] ->
          {Valimc.Menus.Packets.open_machine(id, view.kind, view[:name]),
           Valimc.Menus.Packets.machine_inventory(id, view.kind, view.slots, inventory), []}

        :cooking ->
          {Valimc.Menus.Packets.open_cooking(id, view.kind, view[:name]),
           Valimc.Menus.Packets.cooking_inventory(id, view.cooking, inventory),
           Valimc.Menus.Packets.cooking_properties(id, view.cooking)}

        :brewing ->
          {Valimc.Menus.Packets.open_brewing(id, view[:name]),
           Valimc.Menus.Packets.brewing_inventory(id, view.brewing, inventory),
           Valimc.Menus.Packets.brewing_properties(id, view.brewing)}

        :crafter ->
          {Valimc.Menus.Packets.open_crafter(id, view[:name]),
           Valimc.Menus.Packets.crafter_inventory(id, view, inventory),
           Valimc.Menus.Packets.crafter_properties(id, view, block)}

        # A lectern's book at its page (VMC-032c6c).
        :lectern ->
          {Valimc.Menus.Packets.open_lectern(id),
           Valimc.Menus.Packets.lectern_inventory(id, view, inventory),
           Valimc.Menus.Packets.lectern_properties(id, view)}
      end

    send_packets(
      state,
      [Packets.ack(sequence), open, content, Packets.cursor(inventory.carried)] ++ properties
    )

    state = %{
      state
      | inventory: inventory,
        table_menu: %{
          kind: kind,
          id: id,
          position: position,
          owner: owner,
          block: block,
          view: view,
          view_ref: make_ref(),
          playlist: view[:playlist] != nil,
          dirty: false,
          progress_dirty: false,
          opener: kind in @openers and state.player.game_mode.current != :spectator
        },
        table_counter: id
    }

    subscribe(state)
  end

  # The view subscribes at the container's owner, which shows the chest open.
  defp subscribe(state) do
    menu = state.table_menu

    case Region.menu(menu.owner, state.connection, menu.position, grant(state, :subscribe)) do
      :valid -> refreshed(state, :valid)
      {kind, _, _} = decision when kind == menu.kind -> refreshed(state, decision)
      _ -> close(state)
    end
  end

  @doc "Whether the player may still use its open menu (vanilla's `stillValid`)."
  def table_player_valid?(%{table_menu: nil}), do: false

  def table_player_valid?(state) do
    menu = state.table_menu

    block =
      if menu.kind == :table, do: Data.item_block(Data.item("crafting_table")), else: menu.block

    state.life_stage == :alive and not state.teleport_pending and
      Input.loaded?(state.player.input) and
      Valimc.Menus.MenuAccess.valid_view?(
        menu.kind,
        block,
        Valimc.Living.Interaction.block_range(state.player),
        Valimc.Living.Interaction.eye(state.player),
        menu.position
      )
  end

  @doc """
  Check the open menu: close it once the player cannot use it or its block's
  owner changed; refresh a container view that changed.
  """
  def check_table_menu(%{table_menu: nil} = state), do: state

  def check_table_menu(%{table_menu: %{kind: :merchant}} = state),
    do: Valimc.Player.Merchant.check(state)

  def check_table_menu(%{table_menu: %{kind: :vehicle}} = state),
    do: Valimc.Player.Cargo.check(state)

  def check_table_menu(%{table_menu: %{kind: kind} = menu} = state)
      when kind in @containers do
    opener = kind in @openers and state.player.game_mode.current != :spectator

    cond do
      not table_player_valid?(state) or not current_owner?(state, menu) ->
        close(state)

      menu.opener != opener ->
        retire_container_view(state)
        subscribe(%{state | table_menu: %{menu | view_ref: make_ref(), opener: opener}})

      menu.dirty ->
        refresh(state, :refresh)

      menu.progress_dirty ->
        refresh(state, :progress)

      true ->
        state
    end
  end

  def check_table_menu(state) do
    cond do
      not table_player_valid?(state) or not current_owner?(state, state.table_menu) ->
        close(state)

      state.table_menu.kind == :beacon ->
        Valimc.Player.Beacon.check(state)

      true ->
        state
    end
  end

  defp current_owner?(state, %{position: {x, _, z}, owner: owner}),
    do:
      World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))) ==
        {:ok, owner}

  @doc "Another change to the open container (`container_changed`): it refreshes."
  def changed(%{table_menu: menu} = state, revision) do
    if is_map(menu.view.revision) or revision > menu.view.revision,
      do: check_table_menu(%{state | table_menu: %{menu | dirty: true}}),
      else: state
  end

  @doc "A furnace's progress moved (`container_progress`)."
  def progressed(%{table_menu: menu} = state, generation) do
    if generation > Map.get(menu.view, :generation, 0),
      do: check_table_menu(%{state | table_menu: %{menu | progress_dirty: true}}),
      else: state
  end

  defp refresh(state, kind) do
    menu = state.table_menu

    case Region.menu(menu.owner, state.connection, menu.position, grant(state, :refresh)) do
      {:cooking, _block, view} when kind == :progress and menu.kind == :cooking ->
        if view.revision == menu.view.revision and view.cooking.slots == menu.view.cooking.slots do
          send_packets(state, Valimc.Menus.Packets.cooking_properties(menu.id, view.cooking))
          %{state | table_menu: %{menu | view: view, progress_dirty: false}}
        else
          refreshed(state, {:cooking, menu.block, view})
        end

      {:brewing, _block, view} when kind == :progress and menu.kind == :brewing ->
        if view.revision == menu.view.revision and
             view.brewing.slots == menu.view.brewing.slots do
          send_packets(state, Valimc.Menus.Packets.brewing_properties(menu.id, view.brewing))
          %{state | table_menu: %{menu | view: view, progress_dirty: false}}
        else
          refreshed(state, {:brewing, menu.block, view})
        end

      # The playlist of the jukebox below went on (VMC-110).
      {:chest, block, view} when kind == :progress and menu.kind == :chest ->
        if view.revision == menu.view.revision do
          if menu.playlist,
            do:
              send_packets(
                state,
                Valimc.Menus.Packets.playlist_property(menu.id, view[:playlist])
              )

          %{state | table_menu: %{menu | view: view, progress_dirty: false}}
        else
          refreshed(state, {:chest, block, view})
        end

      # A crafter whose `triggered` changed (VMC-032c6e) shows it.
      {:crafter, block, view} when kind == :progress and menu.kind == :crafter ->
        if view.revision == menu.view.revision do
          send_packets(state, Valimc.Menus.Packets.crafter_properties(menu.id, view, block))
          %{state | table_menu: %{menu | block: block, view: view, progress_dirty: false}}
        else
          refreshed(state, {:crafter, block, view})
        end

      :valid ->
        refreshed(state, :valid)

      {menu_kind, _, _} = decision when menu_kind == menu.kind ->
        refreshed(state, decision)

      {:error, {:retry, _}} ->
        # A joined half may be planning a write while redstone or another
        # viewer changes its contents. Keep the subscription and refresh on
        # the next player tick, including after a click that could not run.
        %{state | table_menu: %{menu | dirty: true}}

      _ ->
        close(state)
    end
  end

  defp refreshed(state, :valid),
    do: %{state | table_menu: %{state.table_menu | dirty: false, progress_dirty: false}}

  defp refreshed(state, {_kind, block, view}, opts \\ []) do
    menu = %{state.table_menu | block: block, view: view, dirty: false, progress_dirty: false}
    CreativeInventory.resync_inventory(%{state | table_menu: menu}, opts)
  end

  @doc """
  A crafter's slot toggle (`container_slot_state_changed`, VMC-032c6e):
  window slot, window and the new state; a spectator's, or one for another
  window, does nothing (`handleContainerSlotStateChanged`).
  """
  def slot_state(state, payload) do
    {slot, rest} = Valimc.Protocol.Wire.take_varint(payload)
    # `readBoolean`: any byte but zero is true.
    {container, <<flag>>} = Valimc.Protocol.Wire.take_varint(rest)

    case state.table_menu do
      %{kind: :crafter, id: ^container} when state.player.game_mode.current != :spectator ->
        click(state, %{action: :slot_state, slot: slot, enabled: flag != 0, button: 0})

      _ ->
        state
    end
  end

  @doc "A click in the open menu (`container_click` for its window)."
  def click(%{player: %{game_mode: %{current: :spectator}}} = state, _click),
    do: CreativeInventory.resync_inventory(state)

  def click(%{table_menu: %{kind: :merchant}} = state, click),
    do: Valimc.Player.Merchant.click(state, click)

  def click(%{table_menu: %{kind: :vehicle}} = state, click),
    do: Valimc.Player.Cargo.click(state, click)

  def click(%{table_menu: %{kind: kind}} = state, click)
      when kind in [:anvil, :grindstone, :smithing, :cartography, :loom, :stonecutter] do
    if table_player_valid?(state) and current_owner?(state, state.table_menu),
      do: Valimc.Player.Anvil.click(state, click),
      else: close(state)
  end

  # A lectern's book slot takes no clicks: its buttons move the page and
  # take the book (VMC-032c6c).
  def click(%{table_menu: %{kind: :lectern}} = state, _click),
    do: CreativeInventory.resync_inventory(state)

  def click(%{table_menu: %{kind: :enchanting}} = state, click) do
    if table_player_valid?(state) and current_owner?(state, state.table_menu),
      do: Valimc.Player.Enchanting.click(state, click),
      else: close(state)
  end

  def click(%{table_menu: %{kind: :beacon}} = state, click) do
    if table_player_valid?(state) and current_owner?(state, state.table_menu),
      do: Valimc.Player.Beacon.click(state, click),
      else: close(state)
  end

  def click(state, click) do
    if table_player_valid?(state) and current_owner?(state, state.table_menu),
      do: menu_click(state, click),
      else: close(state)
  end

  defp menu_click(%{table_menu: %{kind: :table}} = state, click) do
    case Click.plan(
           Menu.table(),
           nil,
           state.inventory,
           click.action,
           click.slot,
           click.button
         ) do
      {:ok, nil, inventory, []} ->
        Statistics.clicked(state, click, inventory, [])

        send_packets(state, [
          Valimc.Menus.Packets.table_inventory(state.table_menu.id, inventory),
          Packets.cursor(inventory.carried)
        ])

        RecipeBook.crafted(%{state | inventory: inventory}, click, state.inventory, inventory)

      {:ok, nil, inventory, stacks} ->
        thrown(state, inventory, stacks, click)

      {:error, _} ->
        CreativeInventory.resync_inventory(state)
    end
  end

  # An ender chest's click (VMC-032c3) changes the player's own slots and
  # inventory together, once its owner confirms the chest and the view.
  defp menu_click(%{table_menu: %{kind: :ender_chest} = menu} = state, click) do
    case Region.menu(menu.owner, state.connection, menu.position, grant(state, :check)) do
      :valid ->
        with {:ok, player, inventory, drops} <-
               EnderChest.click(state.player, state.inventory, click),
             {:ok, next} <- Items.drop(%{state | player: player}, inventory, drops) do
          Statistics.threw(state, drops)
          CreativeInventory.resync_inventory(next, drag: :keep)
        else
          _ -> CreativeInventory.resync_inventory(state)
        end

      _ ->
        refresh(state, :refresh)
    end
  end

  defp menu_click(%{table_menu: menu} = state, click) do
    case container_click(state, click) do
      # A recipe whose items lack (VMC-033i).
      {:ok, inventory, view, :ghost, drops} ->
        send_packets(state, [RecipeBook.ghost(menu.id, click.display)])
        placed(state, inventory, drops, &refreshed(&1, {menu.kind, menu.block, view}))

      {:ok, inventory, view, learned, drops} ->
        # A furnace's earned output teaches its recipes.
        state =
          Enum.reduce(learned, %{state | inventory: inventory}, &RecipeBook.used(&2, &1, []))

        state =
          case Items.drop(state, inventory, drops) do
            {:ok, state} ->
              Statistics.threw(state, drops)
              state

            :error ->
              state
          end

        refreshed(state, {menu.kind, menu.block, view}, drag: :keep)

      {:error, _} ->
        refresh(state, :refresh)
    end
  end

  defp container_click(%{table_menu: menu} = state, click) do
    actor = %{
      mode: state.player.game_mode.current,
      reach: Valimc.Living.Interaction.block_range(state.player),
      eye: Valimc.Living.Interaction.eye(state.player),
      position: {state.player.x, state.player.y, state.player.z},
      health: state.player.living.health.value,
      expires: System.monotonic_time(:millisecond) + 250
    }

    # Throws drop where the player stands, from its own group (VMC-077i3).
    click =
      Map.merge(click, %{
        inventory: state.inventory,
        drops: Items.local?(state),
        player: state.player.uuid
      })

    Region.container_click(
      menu.owner,
      state.connection,
      menu.view_ref,
      menu.position,
      actor,
      click
    )
  end

  @doc """
  A click on a recipe in the book (`place_recipe`, `handlePlaceRecipe`,
  VMC-033i): one the player knows goes into the grid of the open menu, its own
  or a crafting table's, or a furnace's, which that block's owner changes.
  """
  def place_recipe(state, payload) do
    {container, rest} = Wire.take_varint(payload)
    {number, <<all>>} = Wire.take_varint(rest)
    open = if state.table_menu, do: state.table_menu.id, else: 0

    with true <- container == open and state.player.game_mode.current != :spectator,
         true <- state.table_menu == nil or usable?(state),
         {name, display} <- Recipes.shown(number),
         true <- MapSet.member?(RecipeBook.known(state), name) do
      place(state, Recipes.get(name), display, all != 0)
    else
      _ -> state
    end
  end

  defp usable?(%{table_menu: menu} = state),
    do: table_player_valid?(state) and current_owner?(state, menu)

  defp place(%{table_menu: %{kind: :cooking}} = state, %{kind: :cooking} = recipe, display, all) do
    menu_click(state, %{
      action: :place_recipe,
      recipe: recipe.name,
      display: display,
      all: all,
      creative: state.player.game_mode.current == :creative,
      slot: 0,
      button: 0
    })
  end

  defp place(%{table_menu: menu} = state, %{type: :crafting} = recipe, display, all)
       when menu == nil or menu.kind == :table do
    {kind, id} = if menu, do: {:table, menu.id}, else: {:inventory, 0}
    creative = state.player.game_mode.current == :creative

    case RecipePlacement.plan(kind, nil, state.inventory, recipe, all, creative) do
      :unchanged ->
        CreativeInventory.resync_inventory(state)

      {placed, nil, inventory, drops} ->
        if placed == :ghost, do: send_packets(state, [RecipeBook.ghost(id, display)])
        placed(state, inventory, drops, &CreativeInventory.resync_inventory/1)
    end
  end

  defp place(state, _recipe, _display, _all), do: state

  # The planned inventory, with what a creative player's no longer held thrown out.
  defp placed(state, inventory, drops, show) do
    case Items.drop(state, inventory, drops) do
      {:ok, state} -> show.(state)
      :error -> CreativeInventory.resync_inventory(state)
    end
  end

  @doc """
  An inventory or table click that throws `stacks` out, `inventory` being
  what is left; a crafting gesture that keeps its result repeats.
  """
  def thrown(state, inventory, stacks, click, repeats \\ @repeats) do
    original = Inventory.crafting_result(state.inventory)

    case Items.drop(state, inventory, stacks) do
      {:ok, dropped} ->
        Statistics.clicked(state, click, inventory, stacks)
        state = RecipeBook.crafted(dropped, click, state.inventory, inventory)
        remaining = Inventory.crafting_result(inventory)

        repeating =
          click.slot == 0 and
            {click.action, click.button} in [{:throw, 1}, {:quick_move, 0}, {:quick_move, 1}]

        if repeating and repeats > 0 and original != nil and remaining != nil and
             remaining.item_id == original.item_id,
           do: repeat(state, click, repeats - 1),
           else: CreativeInventory.resync_inventory(state)

      :error ->
        CreativeInventory.resync_inventory(state)
    end
  end

  defp repeat(state, click, repeats) do
    menu = if state.table_menu, do: Menu.table(), else: Menu.inventory()

    case Click.plan(menu, nil, state.inventory, click.action, 0, click.button) do
      {:ok, nil, inventory, []} ->
        Statistics.clicked(state, %{click | slot: 0}, inventory, [])

        %{state | inventory: inventory}
        |> RecipeBook.crafted(%{click | slot: 0}, state.inventory, inventory)
        |> CreativeInventory.resync_inventory()

      {:ok, nil, inventory, stacks} ->
        thrown(state, inventory, stacks, click, repeats)

      {:error, _} ->
        CreativeInventory.resync_inventory(state)
    end
  end

  @doc "Release the open container view at its owner."
  def retire_container_view(%{table_menu: %{kind: kind} = menu} = state)
      when kind in @containers,
      do:
        Enum.each(Map.get(menu.view, :owners, [menu.owner]), fn owner ->
          Region.unsubscribe_container(owner, state.connection, menu.view_ref)
        end)

  def retire_container_view(_), do: :ok

  @doc """
  A menu button (`container_button_click`): an enchanting table's
  (VMC-038a), a loom's (a pattern, VMC-051f1) or a lectern's (VMC-032c6c),
  which its owner applies: a page turns (the views refresh), or the book comes
  into the inventory, thrown when it does not fit, and the menu closes. A
  spectator's do nothing.
  """
  def button(%{player: %{game_mode: %{current: :spectator}}} = state, _payload), do: state

  def button(%{table_menu: %{kind: :lectern, id: id} = menu} = state, payload) do
    with {container, rest} <- Wire.take_varint(payload),
         {button, <<>>} <- Wire.take_varint(rest),
         true <- container == id and table_player_valid?(state) and current_owner?(state, menu) do
      grant = state |> grant(:click) |> Map.put(:button, button)

      case Region.menu(menu.owner, state.connection, menu.position, grant) do
        {:given, book} -> state |> Hand.give(book) |> close()
        _ -> state
      end
    else
      _ -> state
    end
  end

  def button(%{table_menu: %{kind: kind, id: id} = menu} = state, payload)
      when kind in [:loom, :stonecutter] do
    with {container, rest} <- Wire.take_varint(payload),
         {button, <<>>} <- Wire.take_varint(rest),
         true <- container == id and table_player_valid?(state) and current_owner?(state, menu) do
      Valimc.Player.Anvil.choose(state, button)
    else
      _ -> state
    end
  end

  def button(state, payload), do: Valimc.Player.Enchanting.button(state, payload)

  @doc "The effects chosen in a beacon's menu (`set_beacon`, VMC-045b1)."
  def beacon(%{table_menu: %{kind: :beacon} = menu} = state, payload) do
    if table_player_valid?(state) and current_owner?(state, menu),
      do: Valimc.Player.Beacon.choose(state, payload),
      else: state
  end

  def beacon(state, _payload), do: state

  @doc """
  Close the open menu (it tells the client) and return the cursor and grid to
  the inventory; what does not fit drops. Without a menu nothing happens.
  """
  def close(%{table_menu: nil} = state), do: state

  def close(state) do
    send_packets(state, [Packets.packet("container_close", Wire.varint(state.table_menu.id))])
    closed(state)
  end

  @doc "The client closed its own inventory screen or the menu (after `close/1`)."
  def closed(state) do
    state = state |> Valimc.Player.Merchant.stop() |> Valimc.Player.Beacon.stop()
    Valimc.Player.Cargo.closed(state)
    retire_container_view(state)
    return(%{state | table_menu: nil})
  end

  defp return(%{life_stage: stage} = state) when stage != :alive, do: state

  defp return(state) do
    case Inventory.close(state.inventory) do
      {:ok, inventory, []} ->
        CreativeInventory.resync_inventory(%{state | inventory: inventory})

      {:ok, inventory, stacks} ->
        case Items.drop(state, inventory, stacks) do
          {:ok, state} -> CreativeInventory.resync_inventory(state)
          :error -> CreativeInventory.resync_inventory(state)
        end

      {:error, _} ->
        send_packets(state, [
          Packets.chat("Menu return exceeds inventory limits; inventory restored")
        ])

        CreativeInventory.resync_inventory(state)
    end
  end
end
