defmodule Valimc.World.Section.Uses do
  @moduledoc """
  Item and empty-hand uses on this section's blocks that change the block or
  its entry: redstone, campfires, bells, harvests, item holders, shears.
  """
  use Valimc.Data.Tags
  import Bitwise, only: [<<<: 2]
  import Valimc.World.Section
  alias Valimc.Blocks.{Beehive, Lightable, Redstone}
  alias Valimc.Data.Grid
  alias Valimc.Player.Statistics
  alias Valimc.Protocol.Packets
  alias Valimc.World.{BlockBatch, BlockEntities, Blocks, ContainerSpills, Containers, GameEvents}
  alias Valimc.World.Section.{Hives, Machines, Menus, Rules}

  tagged(instruments(tags), do: ids(tags, "item", "noteblock_top_instruments"))
  @glass_bottle Valimc.Protocol.ItemTypes.id("glass_bottle")

  # A block menu's grant (VMC-077i3): opening, checking or refreshing a
  # chest, furnace or crafting table, decided at once by a plain call from the
  # player's group (`MenuAccess`). Container views subscribe their connection
  # (`viewer`) to changes.
  # A player's use of a redstone component (VMC-047a, `useWithoutItem`): a
  # lever, button, note block, daylight detector, or a door, trapdoor or
  # fence gate a hand opens, in reach, with the hand that may use it; the
  # rules decide whether it is used (an iron door passes the use on to
  # placement). A spectator uses none; one in adventure mode may not invert
  # a detector.
  def redstone_use(state, epoch, viewer, position, grant) do
    with true <- use_granted?(state, epoch, position, grant),
         true <- Redstone.usable?(Blocks.get(state.blocks, position)),
         note = Redstone.note_block?(Blocks.get(state.blocks, position)),
         # A mob head on its top is placed there (`NoteBlock.useItemOn`).
         false <- note and grant[:face] == 1 and grant[:item] in instruments() do
      facing = Enum.at([3, 4, 2, 5], Bitwise.band(floor((grant[:yaw] || 0.0) / 90.0 + 0.5), 3))
      action = {:use, position, facing, grant.mode != :adventure}

      case Rules.rule_run(state, %{actions: [action], actor: viewer}) do
        {state, %{results: [1]}} ->
          if note, do: Statistics.award(grant[:player], :tune_noteblock)
          {:used, state}

        _ ->
          :pass
      end
    else
      _ -> :pass
    end
  end

  # A campfire's use (VMC-032c6d, `CampfireBlock.useItemOn`): a campfire
  # input goes on the first empty slot, which the player's held stack pays
  # for (`:food`; a full campfire still takes the use); a douser puts a lit
  # campfire out with level event 1009 and wears (`:sheared`).
  def campfire_use(state, epoch, viewer, position, grant) do
    with true <- use_granted?(state, epoch, position, grant),
         block = Blocks.get(state.blocks, position),
         true <- Valimc.Blocks.Campfire.campfire?(block) do
      held = grant[:held]

      cond do
        Valimc.Blocks.Campfire.input?(held) ->
          place_food(Menus.ensure_container(state, position), position, held)

        Valimc.Blocks.Campfire.douser?(held) and Valimc.Blocks.Campfire.lit?(block) ->
          unlit = Lightable.with_lit(block, false)

          case Rules.rule_run(state, %{
                 actions: [{:edit, position, block, unlit, nil, [:updates]}],
                 actor: viewer
               }) do
            {state, %{results: [result]}} when result > 0 ->
              publish_level_events(state, [{position, 1009, 0}])
              {:sheared, state}

            _ ->
              :pass
          end

        true ->
          :pass
      end
    else
      _ -> :pass
    end
  end

  # An empty hand puts a lit candle or candle cake out (VMC-031c,
  # `CandleBlock` and `CandleCakeBlock.useItemOn`).
  def candle_use(state, epoch, viewer, position, grant) do
    with true <- use_granted?(state, epoch, position, grant),
         true <- grant[:held] == nil and grant.mode != :adventure,
         {_, y, _} <- grant[:cursor],
         block = Blocks.get(state.blocks, position),
         true <- Lightable.pinched?(block, y),
         edit = {:edit, position, block, Lightable.with_lit(block, false), nil, [:updates]},
         {state, %{results: [result]}} when result > 0 <-
           Rules.rule_run(state, %{actions: [edit], actor: viewer}) do
      Valimc.World.Sounds.play(position, "minecraft:block.candle.extinguish", :block)
      {:used, state}
    else
      _ -> :pass
    end
  end

  defp place_food(state, position, held) do
    with %{campfire: campfire} = entry <- state.containers.entries[position],
         {:ok, next} <- Valimc.Blocks.Campfire.place_food(campfire, held),
         {:ok, containers, _} <-
           Containers.replace_campfire(state.containers, position, entry.revision, next) do
      state = %{
        state
        | containers: containers,
          permits:
            Valimc.Txn.Permits.invalidate(state.permits, %{position => nil}, [
              :mining,
              :placement
            ])
      }

      GameEvents.emit_at(:block_change, position, &GameEvents.actor/0)
      {:food, state |> Rules.notify_container_changed(position) |> publish_campfires([position])}
    else
      _ -> {:used, state}
    end
  end

  # Campfires show their items (VMC-032c6d): a changed one sends its update
  # tag (`ClientboundBlockEntityDataPacket`) to the players that see its chunk.
  def publish_campfires(state, positions) do
    threshold = Valimc.config(:compression_threshold)

    frames =
      for {x, _, z} = position <- positions,
          %{campfire: campfire} <- [state.containers.entries[position]],
          type = Valimc.Blocks.BlockEntityTypes.type_id(Blocks.get(state.blocks, position)),
          type != nil do
        packet =
          Valimc.Blocks.ChestBlockEntity.data_packet(
            position,
            type,
            Valimc.Blocks.Campfire.update_tag(campfire)
          )

        {Grid.chunk_key(x, z), Packets.frame(packet, threshold)}
      end

    if frames != [], do: Valimc.World.publish(route_key(state), {:block_batch, frames})
    state
  end

  @spawner Valimc.Blocks.BlockEntityTypes.type_named("minecraft:mob_spawner")

  @trial Valimc.Blocks.BlockEntityTypes.type_named("minecraft:trial_spawner")

  # A spawn egg on a spawner (VMC-043f, `BaseSpawner.setEntityData`) or a
  # trial spawner (VMC-034u), which starts over with it.
  def set_spawner(state, position, mob, tags) do
    block = Blocks.get(state.blocks, position)

    if Valimc.Blocks.BlockEntityTypes.type_id(block) == @trial,
      do: Valimc.World.Trials.set(state, position, Map.put(tags, "id", {:string, mob})),
      else: set_mob_spawner(state, position, block, mob, tags)
  end

  defp set_mob_spawner(state, position, block, mob, tags) do
    with true <- Valimc.Blocks.BlockEntityTypes.type_id(block) == @spawner or {:error, :missing},
         {:ok, {:compound, fields}} <- spawner_fields(state, position, block),
         fields = Valimc.Blocks.Spawner.set(fields, mob, tags),
         {:ok, nbt} <- BlockEntities.encode_nbt({:compound, fields}),
         {:ok, entities, _} <-
           BlockEntities.put(state.block_entities, %{position => {@spawner, nbt}}, fn _ ->
             block
           end) do
      state = %{state | block_entities: entities}
      Rules.publish_block_entity(state, position)
      {:ok, state}
    end
  end

  # A spawner a player placed has no compound yet.
  defp spawner_fields(state, position, block) do
    case BlockEntities.live(state.block_entities, position, block) do
      %{nbt: nbt} -> Valimc.Data.NBT.read(nbt)
      nil -> {:ok, {:compound, Valimc.Blocks.Spawner.new()}}
    end
  end

  # A player's use of a bell (VMC-044e5, `BellBlock.useWithoutItem`): a hit
  # on a proper face and height rings it and succeeds; any other passes on.
  def bell_use(state, epoch, viewer, position, grant) do
    with true <- use_granted?(state, epoch, position, grant),
         block = Blocks.get(state.blocks, position),
         true <- Valimc.Blocks.Bell.bell?(block),
         {_, y, _} <- grant[:cursor],
         true <- Valimc.Blocks.Bell.proper_hit?(block, grant[:face], y) do
      Statistics.award(grant[:player], :bell_ring)

      {state, _} =
        Rules.rule_run(state, %{actions: [{:ring, position, grant.face}], actor: viewer})

      {:used, state}
    else
      _ -> :pass
    end
  end

  # Berries picked (VMC-039b, `Valimc.Blocks.Harvest`): the loot of the
  # berried state, then the rules pick them, then the sound for everyone.
  def harvest_use(state, epoch, viewer, position, grant) do
    with true <- use_granted?(state, epoch, position, grant),
         block = Blocks.get(state.blocks, position),
         {:ok, harvest} <- Valimc.Blocks.Harvest.of(block, grant[:main_item]),
         {:ok, state} <- harvest(state, position, block, harvest, viewer) do
      {:used, state}
    else
      _ -> :pass
    end
  end

  @doc "Picks what `harvest` says of `block` (a player, or a fox: VMC-043i)."
  def harvest(state, position, block, harvest, actor) do
    with {:ok, stacks} <-
           Valimc.Blocks.Loot.block_drops(harvest.table, :rand.uniform(1 <<< 62), position, %{
             state: block,
             entity: true
           }),
         {state, %{results: [1]}} <-
           Rules.rule_run(state, %{actions: [{:harvest, position}], actor: actor}) do
      {x, y, z} = position
      at = {x + 0.5, y + 0.5, z + 0.5}
      seed = :rand.uniform(1 <<< 62)
      sound = Valimc.World.Sounds.packet(harvest.sound, :block, at, seed, harvest.pitch)
      Valimc.World.publish(route_key(state), {:sound, at, 16.0, sound})
      {:ok, Rules.pop_items(state, stacks, &Valimc.Entity.ItemDrop.pop(position, &1))}
    else
      _ -> :pass
    end
  end

  # A use of an item holder (VMC-032c6): a decorated pot takes one of the
  # held stack or wobbles, a jukebox takes a disc or pops its disc out. The
  # entry, the block and any drop change here; the player's hand gives the
  # item in the same callback (`{:consumed, stack}`). Either hand reaches
  # it, as `useItemOn` does; sneaking with an item skips it.
  def holder_use(state, epoch, viewer, position, grant) do
    with true <- is_map(grant) and Map.has_key?(grant, :held),
         true <- use_granted?(state, epoch, position, %{grant | hand: :main}),
         block = Blocks.get(state.blocks, position),
         kind when kind != nil <- Valimc.Blocks.Holders.kind(block),
         state = Menus.read_container(state, position),
         %{kind: ^kind} = entry <- state.containers.entries[position] do
      holder_used(state, viewer, position, block, entry, grant)
    else
      _ -> :pass
    end
  end

  @doc """
  The use of the held stack on a vault (VMC-034v, `VaultBlock.useItemOn`), by
  either hand: `{{:key, taken}, state}`, or `:pass`.
  """
  def vault_use(state, epoch, position, grant) do
    with %{held: stack, player: player, luck: luck} when stack != nil <- grant,
         true <- use_granted?(state, epoch, position, %{grant | hand: :main}),
         use = %{player: player, stack: stack, luck: luck},
         {{:key, taken}, _} = used <-
           Valimc.World.Vaults.use(state, position, use, state.game_tick || 0) do
      if taken > 0, do: Statistics.award(player, {:used, stack.item_id})
      used
    else
      _ -> :pass
    end
  end

  defp holder_used(state, _viewer, position, block, %{kind: :decorated_pot} = entry, grant) do
    {item} = entry.slots
    {x, y, z} = position
    at = {x + 0.5, y + 0.5, z + 0.5}
    seed = :rand.uniform(1 <<< 62)

    case Valimc.Blocks.DecoratedPot.use(item, grant.held, grant.hand) do
      {:insert, next, pitch} ->
        case Containers.put_holder(state.containers, position, entry.revision, %{slots: {next}}) do
          {:ok, containers, _} ->
            state = Rules.notify_container_changed(%{state | containers: containers}, position)
            pot_wobble(state, position, block, :insert)
            GameEvents.emit_at(:block_change, position, &GameEvents.actor/0)

            sound =
              Valimc.World.Sounds.packet(
                "minecraft:block.decorated_pot.insert",
                :block,
                at,
                seed,
                pitch
              )

            plume =
              Valimc.Protocol.Particles.spread(
                "minecraft:dust_plume",
                {x + 0.5, y + 1.2, z + 0.5},
                {0.0, 0.0, 0.0},
                0.0,
                7
              )

            Valimc.World.publish(route_key(state), {:sound, at, 16.0, sound})
            Valimc.World.publish(route_key(state), {:sound, at, 32.0, plume})
            Statistics.award(grant[:player], {:used, grant.held.item_id})
            {{:consumed, grant.held}, state}

          _ ->
            :pass
        end

      :fail ->
        sound =
          Valimc.World.Sounds.packet(
            "minecraft:block.decorated_pot.insert_fail",
            :block,
            at,
            seed
          )

        Valimc.World.publish(route_key(state), {:sound, at, 16.0, sound})
        pot_wobble(state, position, block, :fail)
        GameEvents.emit_at(:block_change, position, &GameEvents.actor/0)
        {:used, state}

      :pass ->
        :pass
    end
  end

  defp holder_used(state, _viewer, position, block, %{kind: :jukebox} = entry, grant) do
    case Valimc.Blocks.Jukebox.use(block, grant.held, grant.hand) do
      {:insert, disc} ->
        case jukebox_disc(state, position, entry, disc) do
          {:ok, state} ->
            Statistics.award(grant[:player], :play_record)
            {{:consumed, grant.held}, state}

          :error ->
            :pass
        end

      :eject ->
        {disc} = entry.slots

        with {:ok, items} <-
               ContainerSpills.eject(state.entities.store, state.key, position, disc),
             {:ok, state} <-
               jukebox_disc(
                 %{state | entities: %{state.entities | store: items}},
                 position,
                 entry,
                 nil
               ) do
          {:used, publish_item_views(state)}
        else
          _ -> :pass
        end

      :pass ->
        :pass
    end
  end

  defp holder_used(state, _viewer, position, block, %{kind: :chiseled_bookshelf} = entry, grant) do
    alias Valimc.Blocks.ChiseledBookshelf
    slot = ChiseledBookshelf.hit(block, grant[:face], grant[:cursor])

    case ChiseledBookshelf.use(block, slot, grant.held, grant.hand) do
      {:insert, book} ->
        case bookshelf_set(state, position, entry, put_elem(entry.slots, slot, book), slot) do
          {:ok, state} ->
            holder_sound(state, position, ChiseledBookshelf.sound(:insert, book))
            Statistics.award(grant[:player], {:used, grant.held.item_id})
            {{:consumed, grant.held}, state}

          :error ->
            :pass
        end

      :take ->
        book = elem(entry.slots, slot)

        with %Valimc.Protocol.ItemStack{} <- book,
             {:ok, state} <-
               bookshelf_set(state, position, entry, put_elem(entry.slots, slot, nil), slot) do
          holder_sound(state, position, ChiseledBookshelf.sound(:pickup, book))
          {{:given, book}, state}
        else
          _ -> {:used, state}
        end

      :consume ->
        {:used, state}

      :pass ->
        :pass
    end
  end

  defp holder_used(state, _viewer, position, block, %{kind: :shelf} = entry, grant) do
    alias Valimc.Blocks.Shelf
    slot = Shelf.hit(block, grant[:face], grant[:cursor])

    cond do
      grant.hand != :main or slot == nil ->
        :pass

      not Shelf.powered?(block) ->
        with {:swap, slots, hand, sound} <-
               Shelf.swap(entry.slots, slot, grant.held, grant[:infinite] == true),
             {:ok, containers, _} <-
               Containers.put_holder(state.containers, position, entry.revision, %{slots: slots}) do
          state = Rules.notify_container_changed(%{state | containers: containers}, position)
          holder_sound(state, position, sound)
          GameEvents.emit_at(:item_interact_finish, position, nil, block)
          {{:hand, hand}, state}
        else
          _ -> :pass
        end

      true ->
        shelf_chain(state, position, block, grant)
    end
  end

  # A lectern (VMC-032c6c): a book goes on it (`placeBook`, `resetBookState`);
  # one with a book opens its menu through `menu_request`.
  defp holder_used(state, _viewer, position, block, %{kind: :lectern} = entry, grant) do
    case Valimc.Blocks.Lectern.use(block, grant.held, grant.hand) do
      :place ->
        with {nil} <- entry.slots,
             {:ok, containers, _} <-
               Containers.put_holder(state.containers, position, entry.revision, %{
                 slots: {%{grant.held | count: 1}},
                 page: 0
               }) do
          state = Rules.notify_container_changed(%{state | containers: containers}, position)
          state = lectern_state(state, position, true)
          holder_sound(state, position, "minecraft:item.book.put")
          GameEvents.emit_at(:block_change, position, &GameEvents.actor/0)
          {{:consumed, grant.held}, state}
        else
          _ -> {:used, state}
        end

      :consume ->
        {:used, state}

      open when open in [:open, :pass] ->
        :pass
    end
  end

  # `swapHotbar`: the chain's slots against the hotbar. A shelf of it may stand
  # in a section beside this one (VMC-097j); one there that holds no container
  # yet gets it now and takes part from the next use on.
  defp shelf_chain(state, position, block, grant) do
    alias Valimc.Blocks.Shelf
    chain = Shelf.chain(position, block, &Rules.hopper_block(state, &1))
    state = Enum.reduce(chain, state, &chain_container(&2, &1))
    entries = Enum.map(chain, &Rules.container_entry(state, &1))

    with true <- is_tuple(grant[:hotbar]) and tuple_size(grant.hotbar) == 9,
         true <- chain != [] and Enum.all?(entries, &match?(%{kind: :shelf}, &1)),
         {shelves, hotbar, true} <- Shelf.swap_hotbar(Enum.map(entries, & &1.slots), grant.hotbar),
         {own, foreign} =
           Enum.zip_with([chain, entries, shelves], fn [at, entry, slots] ->
             {at, %{entry | slots: slots}}
           end)
           |> Enum.split_with(fn {at, _} -> route_of(state, at) == state.key end),
         {:ok, containers, content} <-
           Rules.put_container_entries(state.containers, Map.new(own)),
         {:ok, state} <- Machines.foreign_containers(state, foreign) do
      state = Machines.containers_moved(%{state | containers: containers}, content)
      holder_sound(state, position, "minecraft:block.shelf.multi_swap")
      {{:hotbar, hotbar}, state}
    else
      _ -> {:used, state}
    end
  end

  defp chain_container(state, at) do
    key = route_of(state, at)

    cond do
      key == state.key -> Menus.ensure_container(state, at)
      Rules.container_entry(state, at) != nil -> state
      true -> sibling_effect(state, key, {:read_container, at})
    end
  end

  # A chiseled bookshelf's slots, its last slot and the `slot_N_occupied`
  # its state shows (`updateState`), together.
  defp bookshelf_set(state, position, entry, slots, slot) do
    with {:ok, containers, _} <-
           Containers.put_holder(state.containers, position, entry.revision, %{
             slots: slots,
             last: slot
           }) do
      state = Rules.notify_container_changed(%{state | containers: containers}, position)
      GameEvents.emit_at(:block_change, position, &GameEvents.actor/0)
      {:ok, Rules.bookshelf_state(state, position)}
    else
      _ -> :error
    end
  end

  # A lectern menu's button (VMC-032c6c, `LecternMenu.clickMenuButton`), from
  # a player whose open menu is that lectern's (not a spectator's,
  # `handleContainerButtonClick`): a page within the book, which pulses the
  # lectern when it moved (the rules' `{:page, position}`), or the book taken
  # by a player who may build (`{:given, book}`, the session's to keep).
  def lectern_button(state, epoch, position, %{button: button, menu: :lectern} = grant)
      when is_integer(button) do
    alias Valimc.Blocks.Lectern
    now = System.monotonic_time(:millisecond)

    with true <- epoch == state.epoch and valid_block_query?([position], :any),
         true <- in_region?(state, position) and grant[:mode] != :spectator,
         block = Blocks.get(state.blocks, position),
         %{kind: :lectern, slots: {book}} = entry <- state.containers.entries[position],
         decision when decision == :valid or elem(decision, 0) == :lectern <-
           Valimc.Menus.MenuAccess.authorize(:lectern, block, entry, nil, position, grant, now) do
      case Lectern.button(button, entry.page, Lectern.pages(book)) do
        {:page, page} when page != entry.page ->
          case Containers.put_holder(state.containers, position, entry.revision, %{page: page}) do
            {:ok, containers, _} ->
              state = Rules.notify_container_changed(%{state | containers: containers}, position)
              {:used, elem(Rules.rule_run(state, %{actions: [{:page, position}]}), 0)}

            _ ->
              {:used, state}
          end

        :take when grant.mode in [:survival, :creative] ->
          case Containers.put_holder(state.containers, position, entry.revision, %{
                 slots: {nil},
                 page: 0
               }) do
            {:ok, containers, _} ->
              state = Rules.notify_container_changed(%{state | containers: containers}, position)
              GameEvents.emit_at(:block_change, position, &GameEvents.actor/0)
              {{:given, book}, lectern_state(state, position, false)}

            _ ->
              {:used, state}
          end

        _ ->
          {:used, state}
      end
    else
      _ -> {:used, state}
    end
  end

  def lectern_button(_state, _epoch, _position, _grant), do: :pass

  @doc "The `book` on the lectern at `position` with its text `resolved`, if it is still there."
  def lectern_book(state, position, book, resolved) do
    with %{kind: :lectern, slots: {^book}} = entry <- state.containers.entries[position],
         {:ok, containers, _} <-
           Containers.put_holder(state.containers, position, entry.revision, %{slots: {resolved}}) do
      Rules.notify_container_changed(%{state | containers: containers}, position)
    else
      _ -> state
    end
  end

  # `resetBookState`: `has_book` follows the book, unpowered; the entry stays
  # through the state change.
  defp lectern_state(state, position, book) do
    block = Blocks.get(state.blocks, position)

    with true <- Valimc.Blocks.Lectern.lectern?(block),
         next when next != block <- Valimc.Blocks.Lectern.with_book(block, book),
         {:ok, batch} <- BlockBatch.prepare(%{position => next}),
         {:ok, proposal} <- Rules.block_proposal(state, batch) do
      {state, effects} = Rules.apply_blocks(state, batch, proposal, true)
      Rules.release_blocks(state, effects)
    else
      _ -> state
    end
  end

  # A holder's sound at its block's centre (`playSound(null, pos, ...)`).
  defp holder_sound(state, {x, y, z}, name) do
    at = {x + 0.5, y + 0.5, z + 0.5}
    packet = Valimc.World.Sounds.packet(name, :block, at, :rand.uniform(1 <<< 62))
    Valimc.World.publish(route_key(state), {:sound, at, 16.0, packet})
  end

  # A decorated pot's wobble (`wobble`): block event 1 to players within 64.
  defp pot_wobble(state, position, block, style) do
    {x, y, z} = position
    data = Valimc.Blocks.DecoratedPot.wobble(style)
    packet = Packets.block_event(position, 1, data, Valimc.Data.Blocks.block_id(block))
    Valimc.World.publish(route_key(state), {:sound, {x + 0.5, y + 0.5, z + 0.5}, 64.0, packet})
    state
  end

  # `JukeboxBlockEntity.setTheItem`: the disc, `has_record` and the song,
  # with its level events, in one step. `:error` changes nothing.
  def jukebox_disc(state, position, entry, disc) do
    {song, events} = Valimc.Blocks.Jukebox.set_disc(entry.song, disc)

    with {:ok, containers, _} <-
           Containers.put_holder(state.containers, position, entry.revision, %{
             slots: {disc},
             song: song
           }) do
      state = Rules.notify_container_changed(%{state | containers: containers}, position)
      state = jukebox_record(state, position, disc != nil)
      if disc != nil, do: GameEvents.emit_at(:block_change, position)

      # `JukeboxSongPlayer.stop`; a playing one sounds as it ticks.
      if List.keymember?(events, 1011, 0),
        do:
          GameEvents.emit_at(
            :jukebox_stop_play,
            position,
            nil,
            Blocks.get(state.blocks, position)
          )

      if events != [],
        do: publish_level_events(state, for({t, d} <- events, do: {position, t, d}))

      {:ok, state}
    else
      _ -> :error
    end
  end

  # `notifyItemChangedInJukebox`: `has_record` follows the disc, the entry
  # staying through the state change.
  defp jukebox_record(state, position, record) do
    block = Blocks.get(state.blocks, position)
    next = Valimc.Blocks.Jukebox.with_record(record)

    with true <- Valimc.Blocks.Jukebox.jukebox?(block) and next != block,
         {:ok, batch} <- BlockBatch.prepare(%{position => next}),
         {:ok, proposal} <- Rules.block_proposal(state, batch) do
      {state, effects} = Rules.apply_blocks(state, batch, proposal, true)
      Rules.release_blocks(state, effects)
    else
      _ -> state
    end
  end

  # Shears on a full beehive or a pumpkin (VMC-039c, `Valimc.Blocks.Shearing`):
  # the block's interaction loot, then the rules empty or carve it, then its
  # sound for everyone (a hive's at the player); the player wears the shears.
  # Either hand reaches it (`useItemOn`). A hive's bees come out (VMC-043j2).
  def shear_use(state, epoch, viewer, position, grant) do
    with true <- is_map(grant) and use_granted?(state, epoch, position, %{grant | hand: :main}),
         block = Blocks.get(state.blocks, position),
         {:ok, shear} <-
           Valimc.Blocks.Shearing.of(block, grant[:item], grant[:face], grant[:yaw]),
         {:ok, stacks} <-
           Valimc.Blocks.Loot.block_drops(shear.table, :rand.uniform(1 <<< 62), position, %{
             state: block,
             entity: true
           }),
         {state, %{results: [1]}} <-
           Rules.rule_run(state, %{actions: [{:shear, position, shear.facing}], actor: viewer}),
         true <- Blocks.get(state.blocks, position) != block do
      {x, y, z} = position
      at = if shear.carved, do: {x + 0.5, y + 0.5, z + 0.5}, else: grant[:feet] || {x, y, z}
      sound = Valimc.World.Sounds.packet(shear.sound, :block, at, :rand.uniform(1 <<< 62))
      Valimc.World.publish(route_key(state), {:sound, at, 16.0, sound})

      pop =
        if shear.carved,
          do: &Valimc.Entity.ItemDrop.carved(position, shear.facing, &1),
          else: &Valimc.Entity.ItemDrop.pop(position, &1)

      GameEvents.emit_at(:shear, position, &GameEvents.actor/0)
      state = Rules.pop_items(state, stacks, pop)

      if shear.carved,
        do: {:sheared, state},
        else: {:sheared, Hives.harvested(state, position, grant[:player])}
    else
      _ -> :pass
    end
  end

  # A glass bottle on a full hive takes its honey (VMC-043j2,
  # `BeehiveBlock.useItemOn`); its sound the player's client made.
  def bottle_use(state, epoch, viewer, position, grant) do
    with %{held: %{item_id: @glass_bottle}} <- grant,
         true <- use_granted?(state, epoch, position, %{grant | hand: :main}),
         true <- Beehive.full?(Blocks.get(state.blocks, position)),
         {state, %{results: [1]}} <-
           Rules.rule_run(state, %{actions: [{:shear, position, 0}], actor: viewer}) do
      {x, y, z} = position
      at = grant[:feet] || {x, y, z}
      seed = :rand.uniform(1 <<< 62)
      sound = Valimc.World.Sounds.packet("minecraft:item.bottle.fill", :block, at, seed)
      Valimc.World.publish(route_key(state), {:sound, at, 16.0, sound, viewer})
      GameEvents.emit_at(:fluid_pickup, position, &GameEvents.actor/0)
      Statistics.award(grant[:player], {:used, @glass_bottle})
      honey = Valimc.Protocol.ItemStack.new("honey_bottle")

      {{:hand_use, %{hand: {:spend, honey}, eat: false}},
       Hives.harvested(state, position, grant[:player])}
    else
      _ -> :pass
    end
  end

  # A player's use of a block reaches its owner in time, within reach, with
  # the main hand and not suppressed by sneaking with an item (`useItemOn`).
  @doc false
  def use_granted?(state, epoch, position, grant)

  def use_granted?(state, epoch, position, %{kind: :open} = grant) do
    now = System.monotonic_time(:millisecond)

    with true <- epoch == state.epoch and valid_block_query?([position], :any),
         true <- in_region?(state, position),
         %{mode: mode, eye: eye, expires: expires, hand: hand} <- grant,
         true <-
           mode in [:survival, :creative, :adventure] and is_integer(expires) and now < expires,
         true <-
           Valimc.Living.Interaction.opens_block_menu?(
             mode,
             hand,
             grant[:secondary] == true,
             grant[:main] == true,
             grant[:off] == true
           ),
         true <-
           Valimc.Living.Interaction.within_block?(
             Valimc.Menus.MenuAccess.reach(grant),
             eye,
             position
           ),
         nil <- write_busy(state) do
      true
    else
      _ -> false
    end
  end

  def use_granted?(_state, _epoch, _position, _grant), do: false
end
