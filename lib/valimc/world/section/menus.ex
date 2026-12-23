defmodule Valimc.World.Section.Menus do
  @moduledoc """
  The menus a player opens at a block: which container, whose loot it unpacks
  first and the revision the view starts from.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.Loot
  alias Valimc.Data.{Error, Grid}
  alias Valimc.Player.PlayerList

  alias Valimc.World.{
    BlockEntities,
    Blocks,
    Chunk,
    ContainerLifecycle,
    ContainerViewers,
    Containers,
    Jobs,
    StoredContainers
  }

  alias Valimc.World.Maps.Explorer

  alias Valimc.World.Section.Rules

  @menu_containers Valimc.Menus.MenuAccess.containers()

  # Searches for explorer maps' targets that containers may wait for.
  @most_waiting 64

  # Unrolled loot becomes the chest's contents before anything reads or removes
  # them (VMC-072b): the containers and the preserved entry's removal commit in
  # one frame, queued ahead of whatever follows, so replies wait for it.
  #
  # An explorer map among it needs a structure found (VMC-051d4). With `:wait`
  # the container stays unrolled until a job found it, and whoever opened it is
  # told (`loot_waiting`); otherwise it is as in a world without the structure.
  def unpack_loot(state, position, luck, wait \\ :now) do
    case state.loot_waiting do
      %{^position => %{search: search}} when search != nil and wait == :wait -> state
      %{^position => waiting} -> unpack(state, position, waiting, wait)
      _ -> unpack(state, position, waiting(luck), wait)
    end
  end

  # The draws repeat with what was found, so their seed stays.
  defp waiting(luck),
    do: %{luck: luck, fresh: Loot.seed(0), answers: [], search: nil, viewers: []}

  defp unpack(state, position, waiting, wait) do
    block = Blocks.get(state.blocks, position)

    biome = fn ->
      {zoom_seed, _} = Valimc.Worldgen.Generator.client_info()
      Blocks.biome(state.blocks, zoom_seed, position)
    end

    wait = wait == :wait and map_size(state.loot_waiting) < @most_waiting
    nowhere = if wait, do: [], else: [{"*", nil}]

    case StoredContainers.unpack(
           state.containers,
           state.block_entities,
           state.key,
           position,
           block,
           luck: waiting.luck,
           biome: biome,
           dimension: state.dimension,
           fresh: waiting.fresh,
           structures: waiting.answers ++ nowhere
         ) do
      {:ok, containers, entities, _entry} ->
        Valimc.Data.Metrics.add(:loot_unpacks)
        unpacked(%{state | containers: containers, block_entities: entities}, position)

      {:locate, _, _, _} = search ->
        waiting = %{waiting | search: search}
        start_loot_locate(put_in(state.loot_waiting[position], waiting))

      :error ->
        unpacked(state, position)
    end
  end

  # Whoever waits to see the loot asks again.
  defp unpacked(state, position) do
    case state.loot_waiting do
      %{^position => %{viewers: viewers}} ->
        for {viewer, request} <- viewers,
            do: PlayerList.deliver(viewer, {:loot_ready, position, request})

        %{state | loot_waiting: Map.delete(state.loot_waiting, position)}

      _ ->
        state
    end
  end

  # What is on a single chest: a sitting cat (VMC-043h), else the block above.
  defp chest_cover(state, position, above),
    do: if(Valimc.World.ChestMenus.cat_on?(state, position), do: :cat, else: above)

  # One search at a time. One the workers had no room for starts in a later tick.
  defp start_loot_locate(state) do
    with false <- Jobs.running?(state.jobs, :loot_locate),
         {position, %{search: {:locate, tag, radius, skip}}} <-
           Enum.find(state.loot_waiting, fn {_, waiting} -> waiting.search != nil end),
         dimension = state.dimension,
         work = fn -> Explorer.find(dimension, tag, position, radius, skip) end,
         {:ok, state} <-
           start_job(state, :loot_locate, work,
             supervisor: Valimc.TransferWorkers,
             deadline: 60_000,
             data: %{position: position}
           ) do
      state
    else
      _ -> state
    end
  end

  @doc "The search for the loot at `position` ended with `result`."
  def loot_located(state, position, result) do
    found = with({:ok, found} <- result, do: found, else: (_ -> nil))

    case state.loot_waiting do
      %{^position => %{search: {_, tag, _, _}} = waiting} ->
        waiting = %{waiting | answers: [{tag, found} | waiting.answers], search: nil}
        settle_loot(put_in(state.loot_waiting[position], waiting))

      _ ->
        settle_loot(state)
    end
  end

  @doc "Loot whose searches ended is rolled, and the next search starts."
  def settle_loot(%{loot_waiting: waiting} = state) when map_size(waiting) == 0, do: state

  def settle_loot(state) do
    if write_busy(state) == nil do
      ready = for {position, %{search: nil}} <- state.loot_waiting, do: position

      ready
      |> Enum.reduce(state, &unpack_loot(&2, &1, 0.0, :wait))
      |> start_loot_locate()
    else
      state
    end
  end

  # Vanilla unpacks when a player who may open the chest or barrel opens it:
  # not a spectator, and only where the open itself succeeds (`createMenu`),
  # with the opener's luck (`unpackLootTable(player)`: Luck and Bad Luck).
  defp unpack_to_open(state, {x, y, z} = position, %{kind: :open, mode: mode} = grant)
       when mode != :spectator do
    block = Blocks.get(state.blocks, position)

    if write_busy(state) == nil and
         StoredContainers.unrolled?(state.containers, state.block_entities, position, block) do
      menu = Valimc.Menus.MenuAccess.menu(block)

      {:ok, _, provisional} =
        Containers.create_owned(
          %Containers{},
          state.key,
          position,
          Valimc.Blocks.block_entity(block)
        )

      above = Blocks.get(state.blocks, {x, y + 1, z})
      now = System.monotonic_time(:millisecond)

      above =
        case menu do
          :storage -> shulker_room(state, position, block)
          :chest -> chest_cover(state, position, above)
          _ -> above
        end

      case Valimc.Menus.MenuAccess.authorize(
             menu,
             block,
             provisional,
             above,
             position,
             grant,
             now
           ) do
        {^menu, _, _} ->
          table = StoredContainers.table(state.containers, state.block_entities, position, block)

          Valimc.Player.Advancements.trigger(
            grant[:player],
            :player_generates_container_loot,
            %{loot_tables: table}
          )

          unpack_loot(state, position, Map.get(grant, :luck, 0.0), :wait)

        _ ->
          state
      end
    else
      state
    end
  end

  defp unpack_to_open(state, _, _), do: state

  # A container set without its entry (`/setblock`, `/fill`, `/clone`, `/place`
  # without loot) gets an empty one when first used, as its block entity
  # exists in vanilla; loot still unpacks first.
  def ensure_container(state, position) do
    with nil <- write_busy(state),
         block = Blocks.get(state.blocks, position),
         false <-
           StoredContainers.unrolled?(state.containers, state.block_entities, position, block),
         # Names, locks and other unowned data stay preserved, in either half.
         nil <- BlockEntities.live(state.block_entities, position, block),
         {:ok, containers} <-
           ContainerLifecycle.ensure(state.containers, state.key, position, block) do
      %{state | containers: containers}
    else
      _ -> state
    end
  end

  # A container something without a player reads (a dispenser firing, a pot
  # taking an item): its loot rolls first, without luck.
  def read_container(state, position) do
    if write_busy(state) == nil,
      do: state |> unpack_loot(position, 0.0) |> ensure_container(position),
      else: state
  end

  # `ShulkerBoxBlock.canOpen`: a box nobody holds open (its lid closed)
  # opens only when the half block in front of its lid is clear; `:blocked`
  # otherwise. A front cell in another section is read from its published
  # blocks. ValiMC does not run the lid's ten closing ticks, so a box counts
  # as closed as soon as its last viewer leaves.
  defp shulker_room(state, position, block) do
    if Valimc.Blocks.ShulkerBox.shulker_box?(block) and
         ContainerViewers.open_count(state.container_viewers, position) == 0 do
      {_, y, _} = front = Valimc.Blocks.ShulkerBox.front(block, position)

      neighbour =
        cond do
          not Chunk.valid_y?(y) ->
            nil

          in_region?(state, front) ->
            Blocks.get(state.blocks, front)

          true ->
            state.dimension
            |> Valimc.World.View.new()
            |> Valimc.World.View.blocks([front])
            |> hd()
        end

      if Valimc.Blocks.ShulkerBox.lid_clear?(block, position, neighbour),
        do: :clear,
        else: :blocked
    else
      :clear
    end
  end

  # Vanilla may consume a use of an imported block entity's block (beds,
  # lecterns, locked chests...); ValiMC cannot perform it, so it refuses rather
  # than placing against the block (VMC-021e1). A sign's use is done by now.
  defp preserved_use?(state, position, block),
    do:
      Valimc.Blocks.BlockEntityTypes.interactive?(block) and
        not Valimc.Blocks.Sign.sign?(block) and
        not (Valimc.Blocks.Beacon.beacon?(block) and not locked?(state, position, block)) and
        BlockEntities.live(state.block_entities, position, block) != nil

  defp locked?(state, position, block) do
    match?(
      {:compound, %{"lock" => _}},
      BlockEntities.tag(state.block_entities, position, block)
    )
  end

  # An opened container that waits for its loot opens once it is there.
  defp await_loot(state, viewer, position, %{kind: :open, use: use}) do
    case state.loot_waiting do
      %{^position => %{viewers: viewers} = waiting} ->
        viewers = List.keystore(viewers, viewer, 0, {viewer, use})
        {true, put_in(state.loot_waiting[position], %{waiting | viewers: viewers})}

      _ ->
        {false, state}
    end
  end

  defp await_loot(state, _viewer, _position, _grant), do: {false, state}

  def menu_request(state, epoch, viewer, position, grant) do
    state =
      if epoch == state.epoch and valid_block_query?([position], :any) and
           in_region?(state, position),
         do: state |> unpack_to_open(position, grant) |> ensure_container(position),
         else: state

    {searching, state} = await_loot(state, viewer, position, grant)

    decision =
      cond do
        epoch != state.epoch ->
          Error.retry(:stale_owner)

        searching ->
          :searching

        not valid_block_query?([position], :any) ->
          {:error, :invalid_block_query}

        Grid.region_key(Grid.chunk_key(elem(position, 0), elem(position, 2))) !=
            state.key ->
          {:error, :wrong_region}

        true ->
          block = Blocks.get(state.blocks, position)
          now = System.monotonic_time(:millisecond)

          cond do
            Valimc.Blocks.CookingBlocks.kind(block) != nil or
                (is_map(grant) and grant[:menu] == :cooking) ->
              Valimc.Menus.MenuAccess.authorize(
                :cooking,
                block,
                state.containers.entries[position],
                nil,
                position,
                grant,
                now
              )

            Valimc.Blocks.Chest.ordinary?(block) or (is_map(grant) and grant[:menu] == :chest) ->
              {x, y, z} = position

              Valimc.Menus.MenuAccess.authorize(
                :chest,
                block,
                state.containers.entries[position],
                chest_cover(state, position, Blocks.get(state.blocks, {x, y + 1, z})),
                position,
                grant,
                now
              )

            # An ender chest (VMC-032c3) holds no entry: its menu shows the
            # player's own slots, and its owner only counts the viewers.
            Valimc.Blocks.EnderChest.ender_chest?(block) or
                (is_map(grant) and grant[:menu] == :ender_chest) ->
              {x, y, z} = position

              Valimc.Menus.MenuAccess.authorize(
                :ender_chest,
                block,
                Valimc.Blocks.EnderChest.view(),
                Blocks.get(state.blocks, {x, y + 1, z}),
                position,
                grant,
                now
              )

            preserved_use?(state, position, block) ->
              Valimc.Menus.MenuAccess.refuse_use(block, position, grant, now)

            # Lecterns (VMC-032c6c): the menu of the book on one, which only
            # the main hand opens (`useWithoutItem`); a use of one without a
            # book passes on as vanilla's `PASS`.
            Valimc.Blocks.Lectern.lectern?(block) and is_map(grant) and grant[:kind] == :open and
                (not Valimc.Blocks.Lectern.has_book?(block) or grant[:hand] != :main) ->
              :pass

            Valimc.Blocks.Lectern.lectern?(block) or
                (is_map(grant) and grant[:menu] == :lectern) ->
              Valimc.Menus.MenuAccess.authorize(
                :lectern,
                block,
                state.containers.entries[position],
                nil,
                position,
                grant,
                now
              )

            # Brewing stands (VMC-034o); a generated one holding potions is preserved.
            Valimc.Blocks.BrewingStand.stand?(block) or
                (is_map(grant) and grant[:menu] == :brewing) ->
              Valimc.Menus.MenuAccess.authorize(
                :brewing,
                block,
                state.containers.entries[position],
                nil,
                position,
                grant,
                now
              )

            # Hoppers, droppers and dispensers (VMC-049a), barrels (VMC-032c1),
            # shulker boxes (VMC-032c2) and crafters (VMC-032c6e).
            Valimc.Menus.MenuAccess.menu(block) in [:hopper, :dispenser, :storage, :crafter] or
                (is_map(grant) and grant[:menu] in [:hopper, :dispenser, :storage, :crafter]) ->
              Valimc.Menus.MenuAccess.authorize(
                Valimc.Menus.MenuAccess.menu(block) || grant[:menu],
                block,
                state.containers.entries[position],
                shulker_room(state, position, block),
                position,
                grant,
                now
              )

            # A crafting table, or a block menu without a block entity
            # (VMC-038: an enchanting table).
            true ->
              blockless = Valimc.Menus.MenuAccess.blockless()

              menu =
                cond do
                  Valimc.Menus.MenuAccess.menu(block) in blockless ->
                    Valimc.Menus.MenuAccess.menu(block)

                  is_map(grant) and grant[:menu] in blockless ->
                    grant[:menu]

                  true ->
                    :table
                end

              Valimc.Menus.MenuAccess.authorize(menu, block, nil, nil, position, grant, now)
          end
      end

    container_view_decision(state, viewer, position, grant, decision)
  end

  defp container_view_decision(state, connection, position, grant, decision) do
    generation = Map.get(state.cooking_progress, position, 0)

    decision =
      case decision do
        {kind, block, entry} when kind in [:cooking, :brewing] ->
          {kind, block, Map.put(entry, :generation, generation)}

        _ ->
          decision
      end

    if is_map(grant) and grant[:menu] in Valimc.Menus.MenuAccess.containers() and
         (decision == :valid or
            match?({kind, _, _} when kind in @menu_containers, decision)) do
      ref = grant[:view_ref]
      view = state.container_viewers.views[connection]
      opener = grant.menu in Valimc.Menus.MenuAccess.openers() and grant.mode != :spectator

      cond do
        grant.kind == :subscribe and is_reference(ref) ->
          monitor =
            if view && view.ref == ref, do: view.monitor, else: Process.monitor(connection)

          case ContainerViewers.register(
                 state.container_viewers,
                 connection,
                 ref,
                 monitor,
                 position,
                 opener,
                 viewed_revision(state, position, grant)
               ) do
            {:ok, viewers, retired, lids} ->
              viewers =
                if grant.menu in [:cooking, :brewing],
                  do: ContainerViewers.observed_progress(viewers, connection, ref, generation),
                  else: viewers

              state = Rules.apply_container_viewers(state, {viewers, retired, lids})
              {decision, state}

            {:error, _} = error ->
              if view == nil or view.monitor != monitor, do: Process.demonitor(monitor, [:flush])
              {error, state}
          end

        view != nil and view.ref == ref and view.position == position and
            view.opener == opener ->
          viewers =
            ContainerViewers.observed(
              state.container_viewers,
              connection,
              ref,
              viewed_revision(state, position, grant)
            )

          viewers =
            if grant.menu in [:cooking, :brewing],
              do: ContainerViewers.observed_progress(viewers, connection, ref, generation),
              else: viewers

          {decision, %{state | container_viewers: viewers}}

        true ->
          {{:error, :stale_container_view}, state}
      end
    else
      {decision, state}
    end
  end

  # The revision a view sees: its entry's; an ender chest's never moves.
  defp viewed_revision(_state, _position, %{menu: :ender_chest}),
    do: Valimc.Blocks.EnderChest.view().revision

  defp viewed_revision(state, position, _grant), do: state.containers.entries[position].revision
end
