defmodule Valimc.World.Section.Rules do
  @moduledoc """
  Block changes in a section: the block rules' runs over the group's stores
  (`rule_run/2`: shape updates, redstone, pistons, scheduled ticks), a change's
  proposal and commit with its light, containers and published frames, and the
  effects released once a change stands (`release_effect/2`).
  """
  import Bitwise, only: [|||: 2]
  import Valimc.World.Section
  alias Valimc.Native
  alias Valimc.Blocks.{Leaves, Noises, PortalBlocks, Redstone}
  alias Valimc.Data.{Box, Error, Float32, Grid}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Player.Advancements
  alias Valimc.Protocol.Packets
  alias Valimc.Txn.Permits

  alias Valimc.World.{
    Attributes,
    BlockBatch,
    BlockEntities,
    BlockRules,
    BlockSnapshot,
    Blocks,
    Chunk,
    Clock,
    ContainerLifecycle,
    ContainerSpills,
    ContainerViewers,
    Containers,
    GameEvents,
    Hearts,
    Jobs,
    RegionGeneration,
    RegionStorage,
    ScheduledTicks,
    StoredContainers,
    Trials,
    Vaults
  }

  alias Valimc.Blocks.Lightable

  alias Valimc.World.Section.{
    Beacons,
    Carts,
    BuilderBlocks,
    CommandBlocks,
    Hives,
    Machines,
    Menus,
    Sculk,
    Springs,
    Vehicles
  }

  @note_block Valimc.Data.Blocks.id("note_block")
  @bell Valimc.Data.Blocks.id("bell")
  @wither_rose Valimc.Data.Blocks.default_state("wither_rose")
  @snow Valimc.Data.Blocks.id("snow")
  @pistons [Valimc.Data.Blocks.id("piston"), Valimc.Data.Blocks.id("sticky_piston")]

  # A container's viewers see its data slots again (`container_progress`):
  # a furnace's progress, a crafter's `triggered` (VMC-032c6e).
  def container_progressed(state, position) do
    generation = Map.get(state.cooking_progress, position, 0) + 1

    {viewers, notices} =
      ContainerViewers.progressed(state.container_viewers, position, generation)

    deliveries =
      for {pid, ref, progress} <- notices,
          do:
            {:deliver, pid, {:container_progress, {self(), state.epoch}, ref, position, progress}}

    %{
      state
      | container_viewers: viewers,
        cooking_progress: Map.put(state.cooking_progress, position, generation)
    }
    |> release_now(deliveries)
  end

  def release_now(state, effects), do: Enum.reduce(effects, state, &release_effect(&2, &1))

  # The redstone context of a run (`BlockRules.run/4`): the game time, the
  # torches' toggles, the entities checks see, and the owner's pending ticks
  # at the cells its actions name (a target's: a hit waits for its tick).
  def redstone_context(state, actions, entities) do
    pending =
      for {:hit, position, _, _} <- actions,
          current = read_block(state, position),
          current != nil,
          key =
            Valimc.Data.Blocks.default_state(
              Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(current))
            ),
          ScheduledTicks.scheduled?(state.scheduled_ticks, position, key),
          do: {position, Valimc.Data.Blocks.block_id(current)}

    # Toggles older than 60 ticks count for nothing (a torch's tick drops
    # them first), so they need not be kept.
    toggles = Enum.filter(state.torch_toggles, fn {_, at} -> state.game_tick - at <= 60 end)
    {outputs, containers, frames} = comparator_context(state)

    %{
      time: state.game_tick,
      toggles: toggles,
      entities: entities,
      pending: pending,
      outputs: outputs ++ trapped_chests(state),
      containers: containers,
      frames: frames
    }
  end

  @doc "What a placement reads of the comparators and trapped chests within reach."
  def outputs(state), do: elem(comparator_context(state), 0) ++ trapped_chests(state)

  # How many have each trapped chest within the rules' reach open, its signal
  # (VMC-032c7, `TrappedChestBlock.ownSignal`).
  defp trapped_chests(state) do
    for {_, viewers} <- [
          {state.key, state.container_viewers}
          | for({key, %{container_viewers: viewers}} <- neighbours(state), do: {key, viewers})
        ],
        ContainerViewers.any?(viewers),
        position <- ContainerViewers.open(viewers),
        Valimc.Blocks.Chest.trapped?(read_block(state, position)),
        do: {position, ContainerViewers.open_count(viewers, position)}
  end

  # The comparators' outputs within the rules' reach (this section and those
  # beside it), and the signals of the containers one or two cells beside
  # them (VMC-048a: what a comparator reads, also through a conductor), a
  # sculk sensor's last frequency among them (VMC-051e).
  defp comparator_context(state) do
    sections =
      [
        {state.key, state.comparators, state.containers, signals(state), state.block_entities}
      ] ++
        for {key, peer} <- neighbours(state),
            comparators = Map.get(peer, :comparators, %{}),
            containers = Map.get(peer, :containers, %Valimc.World.Containers{}),
            sensors = Map.get(peer, :sensors, %{}),
            kept = Map.get(peer, :block_entities, %BlockEntities{}),
            map_size(comparators) > 0 or map_size(containers.entries) > 0 or
              map_size(sensors) > 0 or map_size(kept.entries) > 0,
            do: {key, comparators, containers, sensors, kept}

    case Enum.flat_map(sections, fn {_, comparators, _, _, _} -> Map.to_list(comparators) end) do
      [] ->
        {[], [], []}

      outputs ->
        sections =
          Map.new(sections, fn {key, _, held, heard, kept} -> {key, {held, heard, kept}} end)

        containers =
          for {{x, y, z}, _} <- outputs,
              {dx, dz} <- [{1, 0}, {2, 0}, {-1, 0}, {-2, 0}, {0, 1}, {0, 2}, {0, -1}, {0, -2}],
              position = {x + dx, y, z + dz},
              section = sections[Grid.region_key(Grid.chunk_key(x + dx, z + dz))],
              section != nil,
              signal = read_signal(state, position, section),
              signal != nil,
              uniq: true,
              do: {position, signal}

        {outputs, containers ++ rail_signals(state, outputs), comparator_frames(state, outputs)}
    end
  end

  @doc "What comparators read of a section's sculk sensors and creaking hearts."
  def signals(%{sculk: %{frequencies: frequencies}, hearts: %{outputs: outputs}}),
    do: if(outputs == %{}, do: frequencies, else: Map.merge(frequencies, outputs))

  # The item frames comparators may read (VMC-051c1, `ComparatorBlock.getItemFrame`):
  # two cells along, on the far side of the block between, where one frame
  # alone faces away.
  defp comparator_frames(state, outputs) do
    framed =
      for {key, %{spatial: %{frames: frames}}} <-
            [
              {state.key, state.entities.store}
              | for({key, %{entities: store}} <- neighbours(state), do: {key, store})
            ],
          frames != %{},
          into: %{},
          do: {key, frames}

    if framed == %{} do
      []
    else
      for {{x, y, z}, _} <- outputs,
          {dx, dz, facing} <- [{2, 0, 5}, {-2, 0, 4}, {0, 2, 3}, {0, -2, 2}],
          cell = {x + dx, y, z + dz},
          frames = framed[Grid.region_key(Grid.chunk_key(x + dx, z + dz))][cell],
          frames != nil,
          [signal] <- [for({_, {^facing, signal, _, _}} <- frames, do: signal)],
          uniq: true,
          do: {cell, facing, signal}
    end
  end

  # What minecarts carry over the detector rails beside comparators (VMC-046b2).
  defp rail_signals(state, outputs) do
    case Carts.contacts(state, {:near, for({cell, _} <- outputs, do: cell)}) do
      [] ->
        []

      carts ->
        for {{x, y, z}, _} <- outputs,
            {dx, dz} <- [{1, 0}, {2, 0}, {-1, 0}, {-2, 0}, {0, 1}, {0, 2}, {0, -1}, {0, -2}],
            position = {x + dx, y, z + dz},
            signal = Carts.signal_at(carts, position),
            block = read_block(state, position),
            block != nil and Valimc.Data.Blocks.class(block) == "DetectorRailBlock",
            uniq: true,
            do: {position, signal}
    end
  end

  @doc """
  The detector rails comparators within the rules' reach read, straight
  behind them or behind the block there.
  """
  def compared_rails(state) do
    comparators =
      Map.keys(state.comparators) ++
        for {_, peer} <- neighbours(state),
            {cell, _} <- Map.get(peer, :comparators, %{}),
            do: cell

    for {x, y, z} <- comparators,
        block = read_block(state, {x, y, z}),
        block != nil,
        {dx, dz} <- List.wrap(behind(Valimc.Data.Blocks.properties(block))),
        steps <- 1..2,
        rail = {x + dx * steps, y, z + dz * steps},
        block = read_block(state, rail),
        block != nil and Valimc.Data.Blocks.class(block) == "DetectorRailBlock",
        do: rail
  end

  # Where a comparator's input is: it faces it.
  defp behind(properties) do
    case Map.new(properties) do
      %{"mode" => _, "facing" => "north"} -> {0, -1}
      %{"mode" => _, "facing" => "south"} -> {0, 1}
      %{"mode" => _, "facing" => "west"} -> {-1, 0}
      %{"mode" => _, "facing" => "east"} -> {1, 0}
      _ -> []
    end
  end

  # What a comparator reads at `position`: a sculk sensor's or heart's signal, a
  # container's fullness or a command block's successes (VMC-053r2).
  defp read_signal(state, position, {containers, sensors, kept}) do
    case {sensors, containers.entries, kept.entries} do
      {%{^position => frequency}, _, _} -> frequency
      {_, %{^position => entry}, _} -> chest_signal(state, position, entry)
      {_, _, %{^position => _}} -> CommandBlocks.signal(kept, position)
      _ -> nil
    end
  end

  defp chest_signal(state, position, entry) do
    case Machines.joined_chest(state, position) do
      {:ok, view} -> Redstone.entry_signal(view)
      _ -> Redstone.entry_signal(entry)
    end
  end

  # The owner's pending ticks at the cells a run's changes name, for the old
  # and new block there (an observer's onPlace and removal ask).
  defp change_pending(_state, changes) when map_size(changes) == 0, do: []

  defp change_pending(state, changes) do
    for {position, old} <- changes,
        state_id <- Enum.uniq([old, read_block(state, position)]),
        state_id != nil,
        pending <- pending_tick(state, position, state_id),
        do: pending
  end

  # Likewise at the cells a command's steps set, and of brittle ice stepped on.
  defp step_pending(state, actions) do
    cracked =
      for {:crack, position} <- actions,
          in_region?(state, position),
          pending <- pending_tick(state, position, read_block(state, position)),
          do: pending

    for {:step, position, new, old, _, _} <- actions,
        in_region?(state, position),
        state_id <- Enum.uniq([old, new]),
        pending <- pending_tick(state, position, state_id),
        into: cracked,
        do: pending
  end

  @doc "Whether the brittle ice at `position` was cracked just now, or is out of reach."
  def rests?(state, position),
    do:
      not in_region?(state, position) or
        pending_tick(state, position, read_block(state, position)) != []

  defp pending_tick(state, position, state_id) do
    block = Valimc.Data.Blocks.block_id(state_id)
    key = Valimc.Data.Blocks.default_state(Valimc.Data.Blocks.name(block))

    if ScheduledTicks.scheduled?(state.scheduled_ticks, position, key),
      do: [{position, block}],
      else: []
  end

  def random(bound), do: :rand.uniform(bound) - 1

  # Vanilla's updates after a block commit (VMC-077m), the block rules'.
  # `previous` holds the changed cells' old states.
  def shape_updates(state, previous), do: rule_updates(state, previous, [])

  # What the changed blocks do as they are placed, with no word to those around
  # (`UPDATE_KNOWN_SHAPE`): a jigsaw's pieces.
  defp known_updates(state, previous) when map_size(previous) == 0, do: state

  defp known_updates(state, previous),
    do: elem(rule_run(state, %{changes: previous, known: true}), 0)

  # The block rules after `previous` (cell => old state) changed and at
  # dependent blocks' due `ticks`, across the group's sections (VMC-077j):
  # the run stops only at the group's edge. Each section's writes commit as
  # one batch, with the loot of the blocks they destroyed, in the group's next
  # frame; that batch starts no updates of its own. Behind a running item
  # plan in a section the run drops loot in, it waits for the next tick,
  # whole.
  defp rule_updates(state, previous, []) when map_size(previous) == 0, do: state

  defp rule_updates(state, previous, ticks),
    do: elem(rule_run(state, %{changes: previous, ticks: ticks}), 0)

  @doc """
  What redstone sees of the section's entities and the players standing in
  it: their boxes and kinds, in that order. Spectators are not among the
  targets.
  """
  def contact_entities(state) do
    # What hangs or stands still never enters a block (VMC-051c).
    passing =
      for {_, entry} <- state.entities.store.entries,
          not Store.native_entry?(entry),
          not (entry.kind == :object and Body.still?(entry.body.type)),
          do: entry

    contact_boxes(state, passing, :own) ++ contact_mobs(state, state.key, :before)
  end

  @doc """
  Those of `contact_entities/1` whose cells reach a chunk that holds a contact
  block, in this section or one beside it: only they can touch one. Minecarts that rest
  touched what they do before.
  """
  def contacting(state) do
    %{entries: entries} = store = state.entities.store
    passing = for id <- loose_contacts(state, store), do: Map.fetch!(entries, id)

    boxes =
      with [_ | _] = boxes <- contact_boxes(state, passing, :unsettled),
           chunks when chunks != :all <- contact_chunks(state) do
        chunks = MapSet.new(chunks)
        Enum.filter(boxes, &reaches?(&1, chunks))
      end

    boxes ++ contact_mobs(state, state.key, :after)
  end

  @doc """
  Whether `contacting/1` of `section`, of key `key`, may find anybody, asked of any
  section of the group.
  """
  def contacting?(state, key, section) do
    standing(state, key) != [] or Vehicles.unsettled?(section) or
      contact_mobs(state, key, :after) != [] or
      loose_contacts(state, section.entities.store) != []
  end

  @around_contacts {__MODULE__, :around_contacts}

  # What moves in `store` in a chunk an entity can touch a contact block from:
  # it reaches a chunk beside its own at most.
  defp loose_contacts(state, store) do
    around =
      once(:around_contacts, fn ->
        by_section = once(:contact_chunks, fn -> group_contact_chunks(state) end)

        # They seldom change, and are many.
        case Process.get(@around_contacts) do
          {^by_section, around} ->
            around

          _ ->
            around = around(by_section)
            Process.put(@around_contacts, {by_section, around})
            around
        end
      end)

    near? = if around == :all, do: fn _ -> true end, else: &is_map_key(around, &1)
    Valimc.Entity.Spatial.loose(store.spatial, near?)
  end

  defp around(by_section) do
    if Enum.any?(by_section, fn {_, chunks} -> chunks == :all end),
      do: :all,
      else:
        for(
          {_, chunks} <- by_section,
          {cx, cz} <- chunks,
          dx <- -1..1,
          dz <- -1..1,
          into: %{},
          do: {{cx + dx, cz + dz}, true}
        )
  end

  defp contact_boxes(state, passing, carts) do
    players =
      for %{box: {x0, y0, z0, x1, y1, z1}} <- standing(state, state.key),
          do: {{x0, y0, z0}, {x1, y1, z1}, :living}

    # Minecarts press detector rails too, and say what they carry (VMC-046b2).
    carts = Carts.contacts(state, carts)
    players ++ carts ++ for(entry <- passing, box = Redstone.entity_box(entry), do: box)
  end

  # Asked once before the group's mobs move, for the ticks of blocks, and once
  # after.
  defp contact_mobs(state, key, moved) do
    case once({:contact_mobs, moved}, fn -> group_contact_mobs(state) end)[key] do
      {n, packed} when n > 0 -> [{:packed, n, packed}]
      _ -> []
    end
  end

  # The native mobs of the group's sections that touch a contact block, packed
  # by their section, all in one call (VMC-100).
  defp group_contact_mobs(state) do
    siblings = Map.delete(state.siblings, state.key)

    sections = [
      {state.key, state.entities.store, state.blocks}
      | for({key, peer} <- siblings, do: {key, peer.entities, peer.blocks})
    ]

    met =
      Native.mobs_contacts(
        for {_, store, blocks} <- sections, do: {store.native && store.native.ref, blocks.ref}
      )

    for {{key, _, _}, {n, _} = mobs} <- Enum.zip(sections, met), n > 0, into: %{}, do: {key, mobs}
  end

  @doc """
  The sections of the group an entity may touch a contact block from: those
  that hold one and those beside them, or `:all`.
  """
  def contact_sections(state) do
    by_section = once(:contact_chunks, fn -> group_contact_chunks(state) end)

    if Enum.any?(by_section, fn {_, chunks} -> chunks == :all end),
      do: :all,
      else:
        for(
          {{x, z}, _} <- by_section,
          dx <- -1..1,
          dz <- -1..1,
          into: MapSet.new(),
          do: {x + dx, z + dz}
        )
  end

  # Whether the cells a box touches (less 1e-5 each way, as the contacts
  # read them) reach one of `chunks`.
  defp reaches?({{x0, _, z0}, {x1, _, z1}, _}, chunks) do
    chunk = fn v -> Bitwise.bsr(floor(v), 4) end
    {cx0, cx1} = {chunk.(x0 + 1.0e-5), chunk.(x1 - 1.0e-5)}
    {cz0, cz1} = {chunk.(z0 + 1.0e-5), chunk.(z1 - 1.0e-5)}
    Enum.any?(cx0..cx1//1, fn cx -> Enum.any?(cz0..cz1//1, &MapSet.member?(chunks, {cx, &1})) end)
  end

  # One block-rule run (`BlockRules.run/4`) over this section and its
  # siblings with the dimension's fluid settings: the state with its outcome
  # applied, and the outcome (nil when it waits in the backlog, and for a run
  # with nothing to do). `lit_by`: who lit what it primes; `discard`: what the
  # block entities it replaces hold goes with them (a command's steps).
  def rule_run(state, input) do
    {by, input} = Map.split(input, [:lit_by, :discard])
    work = Map.drop(input, [:redstone, :actor, :handling_tick, :known, :seed])

    if Enum.all?(work, fn {_, value} -> value == [] or value == %{} end) do
      {state, nil}
    else
      state = open_read_loot(state)
      siblings = Map.delete(state.siblings, state.key)
      {stores, absent} = rule_reach(state)

      input =
        input
        |> Map.put(:options, fluid_options(state) ||| if(input[:known], do: 16, else: 0))
        |> Map.put(:level, level(state))
        |> Map.put_new_lazy(:redstone, fn ->
          redstone_context(state, Map.get(input, :actions, []), [])
        end)
        |> Map.update!(:redstone, fn context ->
          context
          |> Map.update(
            :pending,
            [],
            &(&1 ++
                change_pending(state, Map.get(input, :changes, %{})) ++
                step_pending(state, Map.get(input, :actions, [])))
          )
          |> Map.put(:pistons, piston_context(state, input))
        end)

      outcome = BlockRules.run(state.blocks, stores, input, absent)

      if outcome.quiet,
        do: {%{state | torch_toggles: outcome.toggles, block_events: []}, outcome},
        else: ran(state, input, outcome, siblings, by)
    end
  end

  # A run's outcome, written to the sections it reached.
  defp ran(state, input, outcome, siblings, by) do
    parts = Map.new(by_section(outcome, state), fn {key, part} -> {key, Map.merge(part, by)} end)

    busy =
      Enum.any?(parts, fn {key, part} ->
        own = key == state.key
        containers = if own, do: state.containers, else: siblings[key].containers

        (Enum.any?(part.destroyed, &elem(&1, 2)) or
           ContainerLifecycle.replaced(containers, part.changes) != []) and
          if(own, do: write_busy(state) != nil, else: siblings[key].busy)
      end)

    cond do
      busy and Map.get(input, :actions, []) != [] ->
        {state, nil}

      # A random phase is not retried: its draws are this tick's.
      busy ->
        {%{state | rule_backlog: [Map.delete(input, :random) | state.rule_backlog]}, nil}

      true ->
        {own, theirs} = Map.pop(parts, state.key)
        if GameEvents.listening?(), do: noises(state, outcome, input)

        state = %{
          state
          | torch_toggles: outcome.toggles,
            block_events: outcome.pending_events,
            piston_order: next_piston_order(outcome.pistons, state.piston_order)
        }

        state = play_redstone(state, outcome, input)
        trail(state, outcome.trails)
        warm_portal(outcome.changes)
        state = if own, do: apply_rules(state, own), else: state
        effects = for {key, part} <- theirs, do: {key, {:rules, part}}
        {%{state | sibling_effects: state.sibling_effects ++ effects}, outcome}
    end
  end

  @reads {__MODULE__, :reads}

  @doc """
  A group's tick, in which its sections read the level (its rules, weather,
  border and players) once and not each: they do not change under it.
  """
  def ticking(fun) do
    Process.put(@reads, %{})

    try do
      fun.()
    after
      Process.delete(@reads)
    end
  end

  @doc "Those of the group's players' bodies (`player_bodies`) that stand in section `key`."
  def standing(state, key) do
    # Every section of the group has the same players.
    once(:standing, fn ->
      Enum.group_by(state.player_bodies, fn %{position: {x, _, z}} ->
        Grid.region_key(Grid.chunk_key(floor(x), floor(z)))
      end)
    end)
    |> Map.get(key, [])
  end

  @doc "What `fun` gives, read once in a group's tick (`ticking/1`) and each time elsewhere."
  def once(key, fun) do
    case Process.get(@reads) do
      nil ->
        fun.()

      %{^key => value} ->
        value

      reads ->
        value = fun.()
        Process.put(@reads, Map.put(reads, key, value))
        value
    end
  end

  # A container whose loot is not rolled is rolled once a comparator reads it
  # (`RandomizableContainerBlockEntity.getItem`, VMC-097j). One in a section
  # beside this one rolls as the run's effects arrive there and tells the
  # comparator then.
  defp open_read_loot(state) do
    sections = [{state.key, state} | neighbours(state)]
    reading = for {_, %{comparators: read}} <- sections, read != %{}, do: read
    if reading == [], do: state, else: open_read_loot(state, sections, reading)
  end

  defp open_read_loot(state, sections, reading) do
    for comparators <- reading,
        {position, _} <- comparators,
        at <- read_cells(state, position),
        key = Grid.region_key(Grid.chunk_key(elem(at, 0), elem(at, 2))),
        {_, held} <- [List.keyfind(sections, key, 0)],
        is_map_key(held.block_entities.entries, at),
        StoredContainers.unrolled?(
          held.containers,
          held.block_entities,
          at,
          hopper_block(state, at)
        ),
        reduce: state do
      state ->
        cond do
          key != state.key -> sibling_effect(state, key, {:open_loot, at})
          write_busy(state) == nil -> Menus.unpack_loot(state, at, 0.0, :wait)
          true -> state
        end
    end
  end

  # The cells a comparator reads (`ComparatorBlock.getInputSignal`): the one it
  # faces, or the one behind that through a conductor; a chest's other half too.
  @steps %{"north" => {0, -1}, "south" => {0, 1}, "west" => {-1, 0}, "east" => {1, 0}}
  @comparator Valimc.Data.Blocks.id("comparator")
  # The blocks whose own signal is kept among the comparators' outputs.
  @signalling for name <- ~w(comparator jukebox test_block), do: Valimc.Data.Blocks.id(name)
  @moving Valimc.Data.Blocks.id("moving_piston")
  defp read_cells(state, {x, y, z} = position) do
    with block when is_integer(block) <- hopper_block(state, position),
         @comparator <- Valimc.Data.Blocks.block_id(block) do
      {_, facing} = List.keyfind(Valimc.Data.Blocks.properties(block), "facing", 0)
      {dx, dz} = @steps[facing]
      at = {x + dx, y, z + dz}
      before = hopper_block(state, at)

      if before != nil and Valimc.Data.BlockFacts.flag?(before, :redstone_conductor),
        do: chest_cells(state, {x + 2 * dx, y, z + 2 * dz}),
        else: chest_cells(state, at)
    else
      _ -> []
    end
  end

  defp chest_cells(state, position) do
    block = hopper_block(state, position)

    if block != nil and Valimc.Blocks.Chest.ordinary?(block),
      do: Valimc.Blocks.Chest.positions(block, position, &hopper_block(state, &1)),
      else: [position]
  end

  # What a wind charge's burst does to the blocks at `positions` (VMC-043m5):
  # the rules' `:gust`, and lit candles go out.
  def gust(state, positions) do
    Enum.reduce(positions, state, fn position, state ->
      block = read_block(state, position)

      action =
        if is_integer(block) and Lightable.candle?(block) and Lightable.lit?(block) do
          Valimc.World.Sounds.play(position, "minecraft:block.candle.extinguish", :block)
          {:edit, position, block, Lightable.with_lit(block, false), nil, [:updates]}
        else
          {:gust, position}
        end

      {state, _} = rule_run(state, %{actions: [action]})
      state
    end)
  end

  # The game events of a run (VMC-051e), read from what it did before it is
  # written: of the cells someone acted on theirs, of the others nobody's.
  defp noises(state, outcome, input) do
    acted =
      for action <- Map.get(input, :actions, []),
          is_tuple(action),
          elem(action, 0) not in [:step, :crack, :settle],
          do: elem(action, 1)

    # A hand's edits, not the rain's or a drip's.
    edited =
      if input[:actor],
        do: acted,
        else: for({:use, position, _, _} <- Map.get(input, :actions, []), do: position)

    source = fn position -> if position in acted, do: &GameEvents.actor/0 end
    pushed = Map.has_key?(input, :block_events)
    destroyed = MapSet.new(outcome.destroyed, &elem(&1, 0))

    for {position, block, _, effects} <- outcome.destroyed,
        effects or pushed or Valimc.Data.Blocks.block_id(block) == @snow,
        do: GameEvents.emit_at(:block_destroy, position, source.(position), block)

    for {position, new} <- outcome.changes,
        GameEvents.near?(position),
        not MapSet.member?(destroyed, position),
        old = hopper_block(state, position),
        event = Noises.of(old, new, position in edited),
        do: GameEvents.emit_at(event, position, source.(position), new)

    # A piston's move, and the note blocks and bells that were struck now.
    for {position, block, b0, _} <- outcome.executed, block in @pistons do
      event = if b0 == 0, do: :block_activate, else: :block_deactivate
      GameEvents.emit_at(event, position)
    end

    for {position, block, _, _} <-
          (outcome.executed ++ outcome.pending_events) -- state.block_events do
      cond do
        block == @note_block -> GameEvents.emit_at(:note_block_play, position, source.(position))
        block == @bell -> GameEvents.emit_at(:block_change, position, source.(position))
        true -> :ok
      end
    end

    for position <- outcome.primed,
        do: GameEvents.emit_at(:prime_fuse, position, source.(position))

    :ok
  end

  # A fire in the run opened a nether portal (VMC-031c): its destination loads.
  defp warm_portal(changes) do
    case Enum.find(changes, &PortalBlocks.portal?(elem(&1, 1))) do
      {position, _} -> Valimc.World.Portal.Warm.start(:nether_portal, position)
      nil -> :ok
    end
  end

  # What pistons read in a run (VMC-048b): the section's pending block events,
  # whether the run is the tick's block event phase and in its first part
  # (`isHandlingTick`: block, random and chunk ticks and block events), the
  # tick order its new moving pistons take, the border and build height.
  defp piston_context(state, input) do
    {border, build} = once(:bounds, fn -> bounds(state.dimension) end)

    %{
      events: state.block_events,
      run_events: Map.has_key?(input, :block_events),
      handling_tick: Map.get(input, :handling_tick, false),
      order: state.piston_order,
      border: border,
      build: build
    }
  end

  # The world border and the build height of `dimension`.
  defp bounds(dimension) do
    {min_y, height} = Valimc.World.Dimension.bounds(dimension)

    border =
      case Valimc.Physics.BorderSnapshot.bounds(Clock.border_snapshot(dimension)) do
        {:ok, bounds} -> bounds
        {:error, _} -> {-3.0e7, -3.0e7, 3.0e7, 3.0e7}
      end

    {border, {min_y, min_y + height - 1}}
  end

  # The next tick order after the moving pistons `pistons` and `from`.
  def next_piston_order(pistons, from \\ 0) do
    Enum.reduce(pistons, from, fn
      {_, {_, _, _, _, _, _, _, order}}, acc -> max(acc, order + 1)
      _, acc -> acc
    end)
  end

  # The bells whose ring events ran (`BellBlockEntity.triggerEvent`): each
  # caches and tells the mobs around it and shakes again.
  defp ring_bells(state, []), do: state
  defp ring_bells(%{mob_world: nil} = state, _positions), do: state

  defp ring_bells(state, positions) do
    bells =
      Enum.reduce(positions, state.bells, fn position, acc ->
        bell = Map.get(acc, position)
        rung = Native.mob_world_bell_ring(state.mob_world, bell, position, state.game_tick)
        Map.put(acc, position, rung)
      end)

    %{state | bells: bells}
  end

  # The block at a position for the hoppers: this section's or a sibling's,
  # nil where not generated or outside the group.
  def hopper_block(state, {x, y, z} = position) do
    chunk = Grid.chunk_key(x, z)

    case Grid.region_key(chunk) do
      key when key == state.key ->
        read_block(state, position)

      key ->
        with %{blocks: blocks, absent_set: absent} <- state.siblings[key],
             false <- MapSet.member?(absent, chunk),
             true <- Chunk.valid_y?(y),
             do: Blocks.get(blocks, position),
             else: (_ -> nil)
    end
  end

  def container_entry(state, at) do
    case route_of(state, at) do
      key when key == state.key ->
        state.containers.entries[at]

      key ->
        with %{containers: containers} <- state.siblings[key],
             do: containers.entries[at],
             else: (_ -> nil)
    end
  end

  # Container entries a tick moved items through, against the owner's: their
  # slots under a new revision, a hopper's cooldown alone under the same.
  # Returns the positions whose contents changed.
  def put_container_entries(containers, entries) do
    Enum.reduce_while(entries, {:ok, containers, []}, fn {position, entry}, {:ok, acc, content} ->
      old = acc.entries[position]

      result =
        cond do
          entry == old ->
            {:ok, acc, content}

          match?(%{cooking: _}, entry) ->
            with {:ok, next, _} <-
                   Containers.replace_cooking(
                     acc,
                     position,
                     old.revision,
                     entry.cooking,
                     entry.recipes
                   ),
                 do: {:ok, next, [position | content]}

          match?(%{brewing: _}, entry) ->
            with {:ok, next, _} <-
                   Containers.replace_brewing(acc, position, old.revision, entry.brewing),
                 do: {:ok, next, [position | content]}

          # A crafter's slots, disabled slots and crafting ticks (VMC-032c6e).
          match?(%{kind: :crafter}, entry) ->
            with {:ok, next, _} <- Containers.replace_crafter(acc, position, old.revision, entry),
                 do:
                   {:ok, next,
                    if(Map.delete(entry, :ticks) == Map.delete(old, :ticks),
                      do: content,
                      else: [position | content]
                    )}

          # An item holder's own fields move with its slots (VMC-032c6).
          Valimc.Blocks.Holders.holder?(entry) ->
            with {:ok, next, _} <- Containers.put_holder(acc, position, old.revision, entry),
                 do: {:ok, next, [position | content]}

          entry.slots != old.slots ->
            with {:ok, next, replaced} <-
                   Containers.replace(acc, position, old.revision, entry.slots),
                 {:ok, next} <- put_cooldown(next, position, replaced.revision, entry),
                 do: {:ok, next, [position | content]}

          true ->
            with {:ok, next} <- put_cooldown(acc, position, old.revision, entry),
                 do: {:ok, next, content}
        end

      case result do
        {:ok, _, _} = ok -> {:cont, ok}
        error -> {:halt, error}
      end
    end)
  end

  defp put_cooldown(containers, position, revision, %{cooldown: cooldown}),
    do: Containers.put_cooldown(containers, position, revision, cooldown)

  defp put_cooldown(containers, _position, _revision, _entry), do: {:ok, containers}

  # The rules' level settings: how lava flows in the dimension, the source
  # conversion game rules and whether TNT explodes (VMC-047a).
  defp fluid_options(state), do: once(:fluids, fn -> read_fluid_options(state) end)

  defp read_fluid_options(state) do
    Valimc.Blocks.Fluids.options(
      Attributes.fast_lava?(state.dimension),
      Valimc.World.GameRules.get(:water_source_conversion),
      Valimc.World.GameRules.get(:lava_source_conversion)
    ) ||| if(Valimc.World.GameRules.get(:tnt_explodes), do: 8, else: 0)
  end

  # The level around a run (`BlockRules.level/1`, VMC-031c).
  defp level(state), do: once(:level, fn -> read_level(state) end)

  defp read_level(state) do
    {difficulty, _} = Clock.difficulty()
    raining = Attributes.weather?(state.dimension) and Clock.overworld_weather().wet

    %{
      raining: raining,
      thundering: thundering?(state),
      snow_height: Valimc.World.GameRules.get(:max_snow_accumulation_height),
      difficulty: difficulty.level,
      dimension: state.dimension,
      fire_radius: Valimc.World.GameRules.get(:fire_spread_radius_around_player),
      spread_vines: Valimc.World.GameRules.get(:spread_vines),
      players: positions(state.player_targets),
      attributes:
        state.dimension
        |> Attributes.for_blocks(Attributes.moment(state.dimension))
        |> BlockRules.attributes()
    }
  end

  @positions {__MODULE__, :positions}

  # Every run of a tick reads the same players: they are packed once.
  defp positions([]), do: <<>>

  defp positions(targets) do
    case Process.get(@positions) do
      {^targets, packed} ->
        packed

      _ ->
        packed = BlockRules.positions(for {position, _} <- targets, do: position)
        Process.put(@positions, {targets, packed})
        packed
    end
  end

  @doc "Whether it thunders in the section's dimension (`Level.isThundering`)."
  def thundering?(state) do
    Attributes.moment(state.dimension).thunder > 0.9
  end

  # A run's sounds and the block events it ran (VMC-047a, VMC-048b), to the
  # players near them; a sound the acting player already played (its
  # client's) skips that player's connection. A note block's event plays its
  # instrument, a piston's moves the blocks on the clients within 64 blocks
  # (`runBlockEvents`' broadcast), whose own pistons move them.
  defp play_redstone(state, %{sounds: [], executed: []}, _input), do: state

  defp play_redstone(state, outcome, input) do
    actor = Map.get(input, :actor)

    for {{x, _, z} = at, index, volume, pitch, by_actor} <- outcome.sounds do
      packet = Redstone.sound_packet(Redstone.sound(index), "block", at, volume, pitch)

      key = Grid.section(state.dimension, Grid.chunk_key(floor(x), floor(z)))
      except = if by_actor, do: actor
      Valimc.World.publish(key, {:sound, at, max(volume, 1.0) * 16.0, packet, except})
    end

    changes = Map.new(outcome.changes)

    for {{x, y, z} = position, block, b0, b1} <- outcome.executed do
      at = {x + 0.5, y + 0.5, z + 0.5}
      key = Grid.section(state.dimension, Grid.chunk_key(x, z))
      event = Valimc.Protocol.Packets.block_event(position, b0, b1, block)
      Valimc.World.publish(key, {:sound, at, 64.0, event, nil})

      # A note block's sound is the instrument its state names at the event.
      current = Map.get(changes, position) || read_block(state, position)

      for {sound, pitch} <- List.wrap(current && Redstone.note_sound(current)),
          do:
            Valimc.World.publish(
              key,
              {:sound, at, 48.0, Redstone.sound_packet(sound, "record", at, 3.0, pitch), nil}
            )
    end

    # A bell's ring event shakes its block entity (VMC-044e5).
    bell = Valimc.Blocks.Bell.id()
    ring_bells(state, for({position, ^bell, 1, _} <- outcome.executed, do: position))
  end

  # The particle an eyeblossom sends off as it opens or closes (VMC-031d,
  # `EyeblossomBlock.Type.spawnTransformParticle`).
  defp trail(state, trails) do
    for {{x, y, z}, {vx, vy, vz}, seconds, open?} <- trails do
      {ax, ay, az} = at = {x + 0.5, y + 0.5, z + 0.5}
      target = {ax + vx * seconds, ay + vy * seconds, az + vz * seconds}
      color = if open?, do: 16_545_810, else: 6_250_335
      packet = Valimc.Protocol.Particles.trail(at, target, color, trunc(20.0 * seconds))
      key = Grid.section(state.dimension, Grid.chunk_key(x, z))
      Valimc.World.publish(key, {:sound, at, 32.0, packet})
    end
  end

  # What the block rules read beyond this section: the stores of the group's
  # sections beside it (at least 128 blocks of reach on every side, beyond any
  # one run's cascade), and their chunks not generated yet. Passing the whole
  # group made every run lock and list every section of a wide view.
  def rule_reach(state) do
    near = for {_, sibling} <- neighbours(state), do: sibling
    own = MapSet.to_list(state.generation.absent)
    absent = Enum.reduce(near, own, fn sibling, acc -> sibling.absent ++ acc end)
    {for(sibling <- near, do: sibling.blocks), absent}
  end

  # The group's other sections beside this one (`{key, peer}`), by key
  # rather than by walking every section of the group.
  def neighbours(%{siblings: siblings}) when siblings == %{}, do: []

  def neighbours(%{key: {x, z}, siblings: siblings}) do
    []
    |> beside(siblings, {x + 1, z + 1})
    |> beside(siblings, {x + 1, z})
    |> beside(siblings, {x + 1, z - 1})
    |> beside(siblings, {x, z + 1})
    |> beside(siblings, {x, z - 1})
    |> beside(siblings, {x - 1, z + 1})
    |> beside(siblings, {x - 1, z})
    |> beside(siblings, {x - 1, z - 1})
  end

  defp beside(found, siblings, key) do
    case siblings do
      %{^key => peer} -> [{key, peer} | found]
      _ -> found
    end
  end

  # The chunks of this section and those beside it that hold a block an entity
  # standing in it reaches, or `:all` where that is not counted.
  defp contact_chunks(state) do
    by_section = once(:contact_chunks, fn -> group_contact_chunks(state) end)

    if by_section == %{} do
      []
    else
      {x, z} = state.key
      own = Map.get(by_section, state.key, [])

      near = [
        own
        | for dx <- -1..1,
              dz <- -1..1,
              {dx, dz} != {0, 0},
              key = {x + dx, z + dz},
              is_map_key(by_section, key) do
            Map.fetch!(by_section, key)
          end
      ]

      if :all in near, do: :all, else: Enum.concat(near)
    end
  end

  # A tick asks for all its sections at once, and once: a block placed on the
  # way is heard of in the next.
  defp group_contact_chunks(state) do
    siblings = Map.delete(state.siblings, state.key)
    sections = [{state.key, state.blocks} | for({key, s} <- siblings, do: {key, s.blocks})]
    chunks = Blocks.counted_chunks(Enum.map(sections, &elem(&1, 1)), :contact)

    for {{key, _}, chunks} <- Enum.zip(sections, chunks),
        chunks != [],
        into: %{},
        do: {key, chunks}
  end

  @doc "What every section's random ticks read of the level (`BlockRules.random_ticks/2`)."
  def drawing_input(state) do
    pistons = piston_context(%{state | block_events: []}, %{handling_tick: true})

    %{
      options: fluid_options(state),
      level: level(state),
      redstone: %{time: state.game_tick, pistons: pistons}
    }
  end

  # The run's outcome split by the section of each cell; cells outside the
  # group (ticks only) are dropped.
  defp by_section(outcome, state) do
    key = fn {x, _, z} -> Grid.region_key(Grid.chunk_key(x, z)) end

    empty = %{
      changes: [],
      destroyed: [],
      ticks: [],
      fluid_ticks: [],
      events: [],
      primed: [],
      golems: [],
      fallen: [],
      dispensed: [],
      signals: [],
      outputs: [],
      pistons: [],
      hidden: []
    }

    [
      changes: outcome.changes,
      destroyed: outcome.destroyed,
      ticks: outcome.ticks,
      fluid_ticks: outcome.fluid_ticks,
      events: outcome.events,
      primed: for(cell <- outcome.primed, do: {cell}),
      golems: outcome.golems,
      fallen: outcome.fallen,
      dispensed: for(cell <- outcome.dispensed, do: {cell}),
      signals: outcome.signals,
      outputs: outcome.outputs,
      pistons: outcome.pistons,
      hidden: for(cell <- outcome.hidden, do: {cell})
    ]
    |> Enum.reduce(%{}, fn {field, records}, acc ->
      Enum.reduce(Enum.reverse(records), acc, fn record, acc ->
        section = key.(elem(record, 0))

        if section == state.key or is_map_key(state.siblings, section),
          do:
            Map.update(
              acc,
              section,
              %{empty | field => [record]},
              &Map.update!(&1, field, fn l -> [record | l] end)
            ),
          else: acc
      end)
    end)
  end

  @doc """
  Apply the block rules' changes, destroyed blocks and ticks in this section
  (`rule_run/2`'s, here or from a sibling section's run, VMC-077j).
  """
  def apply_rules(state, %{changes: changes, destroyed: destroyed, ticks: ticks} = part) do
    drops = for {position, block, true, _} <- destroyed, do: {position, block}
    breaks = for {position, block, _, true} <- destroyed, do: {position, block}
    changes = Map.new(changes)

    fluid_ticks =
      for {position, kind, delay} <- part.fluid_ticks,
          in_region?(state, position),
          do: {:schedule, position, {:fluid, kind}, delay, 0}

    hidden = for {cell} <- Map.get(part, :hidden, []), into: MapSet.new(), do: cell

    state
    |> schedule_ticks(rule_ticks(state, changes, ticks) ++ fluid_ticks)
    |> put_pistons(Map.get(part, :pistons, []))
    |> forget_fallen(Map.get(part, :fallen, []))
    |> commit_rule_changes(changes, drops, breaks, hidden, Map.get(part, :discard, false))
    |> rule_events(part.events)
    |> prime_tnt(for({cell} <- Map.get(part, :primed, []), do: cell), part[:lit_by])
    |> fall(Map.get(part, :fallen, []))
    |> golems(Map.get(part, :golems, []))
    |> put_outputs(Map.get(part, :outputs, []))
    |> Machines.dispense(for({cell} <- Map.get(part, :dispensed, []), do: cell))
    |> CommandBlocks.powered(Map.get(part, :signals, []))
    |> BuilderBlocks.powered(Map.get(part, :signals, []))
  end

  # Moving pistons' block entities the rules changed (VMC-048b): nil for one
  # gone. The store keeps them beside the cells, its snapshots publish them
  # (their shapes), and the chunks' packets list them.
  defp put_pistons(state, []), do: state

  defp put_pistons(state, pistons) do
    kept =
      Enum.reduce(pistons, state.pistons, fn
        {position, nil}, acc -> Map.delete(acc, position)
        {position, moving}, acc -> Map.put(acc, position, moving)
      end)

    chunks = Blocks.put_pistons(state.blocks, Map.new(pistons))

    %{state | pistons: kept, piston_order: next_piston_order(pistons, state.piston_order)}
    |> light_changed(chunks)
    |> publish_block_snapshots(chunks)
  end

  # Without a rule run nothing else drops what is kept of a comparator or a
  # moving piston another block took the place of.
  defp forget_replaced(%{comparators: none, pistons: none} = state, _changes)
       when none == %{},
       do: state

  defp forget_replaced(state, changes) do
    gone = fn kept, blocks ->
      for {position, _} <- kept,
          new = changes[position],
          Valimc.Data.Blocks.block_id(new) not in blocks,
          do: {position, nil}
    end

    state
    |> put_pistons(gone.(state.pistons, [@moving]))
    |> put_outputs(gone.(state.comparators, @signalling))
  end

  # Comparators' outputs the rules changed (VMC-048a): nil for one gone.
  defp put_outputs(state, []), do: state

  defp put_outputs(state, outputs) do
    comparators =
      Enum.reduce(outputs, state.comparators, fn
        {position, nil}, acc -> Map.delete(acc, position)
        {position, output}, acc -> Map.put(acc, position, output)
      end)

    %{state | comparators: comparators}
  end

  # TNT that power primed (VMC-047a, `TntBlock.prime`): a primed TNT with
  # vanilla's 80-tick fuse at each cell's bottom centre, in this frame.
  defp prime_tnt(state, [], _by), do: state

  defp prime_tnt(state, cells, by) do
    records = for cell <- cells, do: Valimc.World.Explosion.primed_record(cell, 80, by)
    add_records(state, records)
  end

  # What falls leaves its block entity behind: suspicious sand loses what it
  # hides (`FallingBlockEntity.fall`).
  defp forget_fallen(state, []), do: state

  defp forget_fallen(state, fallen) do
    cells = for {position, _, _} <- fallen, do: position
    %{state | block_entities: BlockEntities.forget(state.block_entities, cells)}
  end

  # Blocks the rules let fall (VMC-031d): stalactites, scaffolding and
  # suspicious sand, as falling blocks at their cells' bottom centres.
  defp fall(state, []), do: state

  defp fall(state, fallen) do
    add_records(
      state,
      for {{x, y, z} = position, block, damage} <- fallen do
        body = Body.falling_block(block, position, damage)
        Store.body_record(body, :crypto.strong_rand_bytes(16), {x + 0.5, y * 1.0, z + 0.5})
      end
    )
  end

  # Golems and withers built of blocks (VMC-043m, VMC-045b2b), which the
  # players about them made (`SUMMONED_ENTITY`).
  defp golems(state, []), do: state

  defp golems(state, built) do
    add_records(
      state,
      for {{x, y, z}, {type, made}} <- built do
        {:ok, body} = Body.new(type)
        {body, lift, near} = built(body, made)
        at = {x + 0.5, y + lift, z + 0.5}
        summoned(state, type, at, Box.inflate(Body.box(body, at), near))

        if type == "minecraft:copper_golem",
          do: Valimc.World.Sounds.play_at(at, "minecraft:entity.copper_golem.spawn", :neutral)

        Store.body_record(body, :crypto.strong_rand_bytes(16), at)
      end
    )
  end

  # A wither starts to charge at a third of its health
  # (`WitherBoss.makeInvulnerable`), facing across its pattern.
  defp built(body, yaw) when is_float(yaw) do
    body = put_in(body.data.invul, 220)
    body = update_in(body.mob.living.health, &%{&1 | value: Float32.round(&1.maximum / 3.0)})
    {%{body | yaw: yaw, head_yaw: yaw}, 0.55, 50.0}
  end

  defp built(body, data), do: {%{body | data: Map.merge(body.data, data)}, 0.05, 5.0}

  @doc """
  What a wither killed at `at` leaves a wither rose (VMC-045b2b,
  `LivingEntity.createWitherRose`): in the cell it died in where mobs may
  grief, that is air and the rose survives there, else as an item.
  """
  def wither_rose(state, {x, y, z} = at) do
    cell = {floor(x), floor(y), floor(z)}
    block = read_block(state, cell)

    planted =
      Valimc.World.GameRules.get(:mob_griefing) and block != nil and
        Valimc.Data.BlockFacts.air?(block)

    edit = {:edit, cell, block, @wither_rose, nil, [:updates, :survives]}

    case planted && rule_run(state, %{actions: [edit]}) do
      {state, %{results: [0]}} -> add_records(state, [rose(at)])
      {state, _} -> state
      false -> add_records(state, [rose(at)])
    end
  end

  defp rose({x, y, z}) do
    [vx, vz] = for _ <- 1..2, do: :rand.uniform_real()

    %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: Valimc.Protocol.ItemStack.new("wither_rose"),
      motion: %Valimc.Entity.ItemMotionState{velocity: {vx * 0.2 - 0.1, 0.2, vz * 0.2 - 0.1}}
    }
  end

  defp summoned(state, type, at, near) do
    entity = %{type: type, position: at}

    for %{uuid: uuid, box: box} <- state.player_bodies,
        Box.intersects?(near, box),
        do: Advancements.trigger(uuid, :summoned_entity, %{entity: entity})
  end

  defp add_records(state, records) do
    if planning?(state),
      do: %{state | entities: %{state.entities | dropped: state.entities.dropped ++ records}},
      else: adopt_drops(state, records)
  end

  # The level events a run raised (lava fizzing, VMC-031a).
  def rule_events(state, []), do: state
  def rule_events(state, events), do: release_effect(state, {:level_events, events})

  # The rules schedule a block's tick, as vanilla does: keyed by its block's
  # default state (a cell and block pending once), it runs while the cell
  # holds that block, with the cell's state then (VMC-047a).
  defp rule_ticks(_state, _changes, []), do: []

  defp rule_ticks(state, _changes, ticks) do
    for {position, block, delay, priority} <- ticks,
        in_region?(state, position),
        do:
          {:schedule, position, Valimc.Data.Blocks.default_state(Valimc.Data.Blocks.name(block)),
           delay, priority}
  end

  defp commit_rule_changes(state, edits, [], [], _hidden, _discard) when map_size(edits) == 0,
    do: state

  # Destroyed blocks break like vanilla `destroyBlock` (or, with no particles
  # and sound, `removeBlock` after `dropResources`): they leave their fluid and
  # drop their tool-less loot, in the frame that writes the rules' changes, as
  # do the containers the rules end (a burnt lectern's book, VMC-031c). An
  # imported block entity whose data ValiMC cannot drop keeps its block.
  # `discard`: only what was destroyed drops, the rest goes with its contents.
  # A destroyed block may leave its cell as it was (a command set it again).
  defp commit_rule_changes(state, edits, drops, breaks, hidden, discard) do
    dropped = if discard, do: MapSet.new(drops, &elem(&1, 0))
    drops? = &(not discard or MapSet.member?(dropped, &1))
    edits = Map.reject(edits, &(drops?.(elem(&1, 0)) and preserved_change?(state, [&1])))

    removed =
      for {position, entry} <- ContainerLifecycle.replaced(state.containers, edits),
          drops?.(position),
          do: %{position: position, entry: entry, block: read_block(state, position)}

    with {:ok, items} <- ContainerSpills.add(state.entities.store, state.key, removed),
         # A shulker box's item came with its contents.
         boxes = for(%{entry: %{kind: :shulker_box}, position: p} <- removed, do: p),
         items = rule_drops(state, items, edits, Enum.reject(drops, &(elem(&1, 0) in boxes))),
         {:ok, state, effects} <- adopt_rule_changes(state, edits, removed, hidden, discard) do
      state =
        if items == state.entities.store,
          do: state,
          else: publish_item_views(%{state | entities: %{state.entities | store: items}})

      state = if effects, do: release_blocks(state, effects), else: state

      if breaks == [],
        do: state,
        else: release_effect(state, {:level_events, for({p, b} <- breaks, do: {p, broken(b), b})})
    else
      _ -> state
    end
  end

  defp adopt_rule_changes(state, edits, _removed, _hidden, _discard) when map_size(edits) == 0,
    do: {:ok, state, nil}

  defp adopt_rule_changes(state, edits, removed, hidden, discard) do
    with {:ok, batch} <- BlockBatch.prepare(edits),
         {:ok, proposal} <- block_proposal(state, batch, removed, MapSet.new(), discard) do
      batch = client_frames(batch, edits, hidden)
      {state, effects} = apply_blocks(state, batch, proposal, false, false)
      {:ok, state, effects}
    end
  end

  # `Block.spawnDestroyParticles`: a straw bed goes quietly.
  @straw MapSet.new(Valimc.Data.Blocks.states("straw_bed"))
  defp broken(block), do: if(MapSet.member?(@straw, block), do: 2014, else: 2001)

  # Each destroyed block's loot reads its neighbours as vanilla destroys them
  # in order: the ones destroyed before it already gone.
  defp rule_drops(state, items, edits, drops) do
    {items, _} =
      Enum.reduce(drops, {items, %{}}, fn {position, _} = drop, {items, gone} ->
        read = fn cell -> Map.get(gone, cell) || read_block(state, cell) end
        items = add_support_drops(state, items, drop, read)
        {items, Map.put(gone, position, Map.get(edits, position))}
      end)

    items
  end

  # Bone meal on a tall flower or a full flower bed drops a copy
  # (`Block.popResource(level, pos, new ItemStack(this))`, VMC-039b).
  def pop_block_item(state, position, block) do
    name = Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(block))
    stack = Valimc.Protocol.ItemStack.new(name)
    pop_items(state, [stack], &Valimc.Entity.ItemDrop.pop(position, &1))
  end

  # Stacks popped, each record made by `pop`; none without `block_drops`
  # (`Block.popResource`, VMC-006d).
  def pop_items(state, [], _pop), do: state

  def pop_items(state, stacks, pop) do
    if Valimc.World.GameRules.get(:block_drops), do: pop_stacks(state, stacks, pop), else: state
  end

  defp pop_stacks(state, stacks, pop) do
    items =
      Enum.reduce(stacks, state.entities.store, fn stack, acc ->
        case Store.create_record(acc, state.key, pop.(stack)) do
          {:ok, next, _} -> next
          {:error, _} -> acc
        end
      end)

    publish_item_views(%{state | entities: %{state.entities | store: items}})
  end

  # What clients hear of a commit: no write of a moving piston's cells told
  # them (VMC-048b, `UPDATE_CLIENTS` off), which their own piston makes from
  # the block event, so those cells stay out of its frames.
  defp client_frames(batch, edits, hidden) do
    if MapSet.size(hidden) == 0 do
      batch
    else
      case BlockBatch.prepare(Map.drop(edits, MapSet.to_list(hidden))) do
        {:ok, visible} -> %{batch | frames: visible.frames}
        {:error, _} -> %{batch | frames: []}
      end
    end
  end

  # A tool-less break's loot (VMC-029e), each stack popping like vanilla
  # `Block.popResource` (`Valimc.Entity.ItemDrop.pop/2`), unless `block_drops`
  # is off (VMC-006d).
  defp add_support_drops(state, items, {{x, y, z} = position, block}, read) do
    stacks =
      with true <- Valimc.World.GameRules.get(:block_drops),
           {:ok, stacks} <-
             Valimc.Blocks.MiningLoot.drops(block, position,
               above: read.({x, y + 1, z}),
               below: read.({x, y - 1, z})
             ) do
        stacks
      else
        _ -> []
      end

    # A banner that lost its support drops with its patterns (VMC-005d).
    stacks
    |> Enum.map(&%{stack: &1})
    |> Valimc.World.ContainerSpills.loot(Valimc.World.Section.BlockData.kept(state, [position]))
    |> Enum.reduce(items, fn %{stack: stack}, acc ->
      record = Valimc.Entity.ItemDrop.pop(position, stack)

      case Store.create_record(acc, state.key, record) do
        {:ok, next, _} -> next
        {:error, _} -> acc
      end
    end)
  end

  def schedule_ticks(state, effects) do
    entries =
      for {:schedule, position, block, delay, priority} <- effects,
          do: {position, block, state.game_tick + delay, priority}

    if entries == [],
      do: state,
      else: %{
        state
        | scheduled_ticks: ScheduledTicks.schedule_all(state.scheduled_ticks, entries)
      }
  end

  def release_effect(state, {:blocks, effects}), do: release_blocks(state, effects)
  # Only the resume registered with the current outgoing record acts: a newer
  # record has its own, released once that record is durable.
  def release_effect(state, {:resume_item_handoff, outgoing}) do
    if state.entities.store.ledger.outgoing == outgoing,
      do: resume_item_handoff(state),
      else: state
  end

  def release_effect(state, {:generation_handed_over, chunks}),
    do: RegionGeneration.handed_over(state, chunks)

  # A message for a player, wherever it is hosted (VMC-044e2: a raid's
  # heroes after its victory's frame).
  def release_effect(state, {:player_message, player, message}) do
    send(self(), {:player, player, message})
    state
  end

  def release_effect(state, {:deliver, pid, message}) do
    Valimc.Player.PlayerList.deliver(pid, message)
    state
  end

  def release_effect(state, {:level_events, events}) do
    Valimc.World.publish(route_key(state), {:level_events, events})
    state
  end

  def release_effect(state, {:raw_block, position, block, previous, lit}) do
    state = retire_container_changes(state, %{position => block}, previous)
    Valimc.World.publish(route_key(state), {:block, position, block})
    Valimc.World.Changes.note([position])

    if lit != [],
      do:
        Valimc.World.publish(
          route_key(state),
          {:block_batch, Valimc.World.LightHalo.frames(state, lit, :border)}
        )

    Valimc.World.LightHalo.forward(state, %{position => block})
    Valimc.Data.Metrics.add(:block_edits)
    Hives.burnt(state, %{position => block})
  end

  def release_effect(state, {:container_changed, position}),
    do: notify_container_changed(state, position)

  # `discard`: what the edits' block entities hold goes with them, and those
  # ValiMC keeps no record of begin as fresh ones (`Section.BlockData.load_all/3`).
  def block_proposal(state, batch, removed \\ [], entities \\ MapSet.new(), discard \\ false) do
    cond do
      Permits.locked?(state.permits, Map.keys(batch.edits), System.monotonic_time(:millisecond)) ->
        {:error, :box_edit_pending}

      discard ->
        build_block_proposal(state, batch)

      protected_container_change?(state, batch.edits, removed) ->
        {:error, :occupied_container}

      preserved_change?(state, batch.edits) ->
        {:error, :unsupported_block_entity}

      # Without an owned record the block would be an empty, invisible shell,
      # unless the caller writes its record next.
      Enum.any?(batch.edits, fn {position, block} ->
        Valimc.Blocks.BlockEntityTypes.unsupported?(block) and
          not MapSet.member?(entities, position) and
            BlockEntities.live(state.block_entities, position, block) == nil
      end) ->
        {:error, :unsupported_block_entity}

      true ->
        build_block_proposal(state, batch)
    end
  end

  # A container block set without a container plan (a command, a raw set)
  # gets its empty entry, as vanilla's block entity comes with the block
  # (VMC-049a: a hopper reaches it at once); a preserved one stays preserved.
  defp ensure_containers(containers, state, changes) do
    Enum.reduce(changes, containers, fn {position, block}, acc ->
      with true <- Valimc.Blocks.block_entity(block) != nil,
           nil <- BlockEntities.live(state.block_entities, position, block),
           {:ok, next} <- ContainerLifecycle.ensure(acc, state.key, position, block) do
        next
      else
        _ -> acc
      end
    end)
  end

  # An imported block entity holding data ValiMC cannot drop or spill keeps its
  # block (VMC-021e1).
  def preserved_change?(state, changes),
    do: BlockEntities.protected?(state.block_entities, changes, &Blocks.get(state.blocks, &1))

  # The update packet of a live imported block entity or an owned one whose
  # clients see its contents (`Containers.update/2`), or nil.
  def preserved_update(state, {x, _, z} = position) do
    block = Blocks.get(state.blocks, position)

    with true <- Grid.region_key(Grid.chunk_key(x, z)) == state.key,
         {type, update} when update != nil <-
           (case BlockEntities.live(state.block_entities, position, block) do
              %{type: type, update: update} -> {type, update}
              nil -> Containers.update(state.containers.entries[position], block)
            end) do
      Valimc.Blocks.ChestBlockEntity.data_packet(position, type, update)
    else
      _ -> nil
    end
  end

  # Campfires with their items (VMC-032c6d), as their update tags show them.
  def build_block_proposal(state, batch) do
    if RegionGeneration.any_absent?(state.generation, batch.chunks),
      do: Error.retry(:chunk_generating),
      else: build_present_proposal(state, batch)
  end

  defp build_present_proposal(state, batch) do
    versions =
      Enum.reduce(batch.chunks, state.versions, &Map.update(&2, &1, 1, fn n -> n + 1 end))

    {:ok,
     %{
       changes: batch.edits,
       versions: versions,
       revision: state.revision + 1
     }}
  end

  # Raw edits cannot orphan contents. Only a fully admitted spill proposal may
  # retire the exact owned entry in its joint block/item/container WAL.
  def protected_container_change?(state, changes, removed \\ []) do
    retired = Map.new(removed, fn %{position: position, entry: entry} -> {position, entry} end)

    Enum.any?(changes, fn {position, block} ->
      case state.containers.entries[position] do
        %{cooking: _} = entry ->
          original = Blocks.get(state.blocks, position)

          # Like an empty chest, an empty cooking block may be replaced by
          # another kind of block; its entry goes with it. An occupied one
          # only with the spill that retires it (VMC-032c5).
          block != original and
            not ((Valimc.World.CookingEntry.empty?(entry) or retired[position] == entry) and
                   Valimc.Blocks.CookingBlocks.kind(original) == entry.kind and
                   Valimc.Blocks.CookingBlocks.kind(block) != entry.kind)

        # A brewing stand's bottles keep its entry; ending it with contents
        # spills them in the same commit.
        %{brewing: brewing} = entry ->
          original = Blocks.get(state.blocks, position)

          block != original and Enum.any?(Tuple.to_list(brewing.slots), &(&1 != nil)) and
            Valimc.Blocks.block_entity(block) != :brewing_stand and retired[position] != entry

        # A campfire lit, put out or waterlogged keeps its entry (VMC-032c6d);
        # ending it with food spills that in the same commit.
        %{campfire: campfire} = entry ->
          original = Blocks.get(state.blocks, position)

          block != original and Enum.any?(Tuple.to_list(campfire.slots), &(&1 != nil)) and
            Valimc.Blocks.block_entity(block) != :campfire and retired[position] != entry

        # A chest's or a machine's state that keeps its container (a hopper's
        # `enabled`, a dispenser's `triggered`) keeps its entry; one that
        # ends it with contents must spill them in the same commit.
        %{slots: slots} = entry ->
          original = Blocks.get(state.blocks, position)

          block != original and Enum.any?(Tuple.to_list(slots), &(&1 != nil)) and
            Valimc.Blocks.block_entity(block) != Valimc.Blocks.block_entity(original) and
            retired[position] != entry

        nil ->
          false
      end
    end)
  end

  # A block commit: adopted, logged in the next frame and sent to clients now.
  # `updates: false` (the block rules' own writes) starts no shape updates, `:known`
  # only what the blocks do themselves.
  def publish_blocks(state, batch, proposal, cooking \\ false, updates \\ true) do
    {state, effects} = apply_blocks(state, batch, proposal, cooking, updates)
    release_blocks(state, effects)
  end

  # Memory side of a block commit: storage, fences, permits and caches, and the
  # cells for the next frame. External effects are returned for `release_blocks/2`.
  def apply_blocks(state, batch, proposal, cooking, updates \\ true) do
    previous = Blocks.get_many(state.blocks, Map.keys(proposal.changes))
    :ok = Blocks.put(state.blocks, proposal.changes)

    entities =
      state.block_entities
      |> BlockEntities.changed(proposal.changes, previous)
      |> Sculk.born(proposal.changes)
      |> Hearts.born(proposal.changes)
      |> Trials.born(proposal.changes)
      |> Vaults.born(proposal.changes)

    state =
      %{state | block_entities: entities}
      |> Sculk.stopped(proposal.changes, previous)
      |> Springs.changed(proposal.changes, previous)
      |> BuilderBlocks.changed(proposal.changes)

    state = %{
      state
      | containers:
          state.containers
          |> ContainerLifecycle.retire_replaced(proposal.changes, previous)
          |> ensure_containers(state, proposal.changes)
    }

    chunks =
      Enum.uniq(Enum.map(Map.keys(proposal.changes), fn {x, _, z} -> Grid.chunk_key(x, z) end))

    state =
      state
      |> struct!(Map.take(proposal, [:versions, :revision]))
      |> then(
        &%{
          &1
          | section_revisions: touch_sections(&1, Map.keys(proposal.changes), proposal.revision)
        }
      )
      |> uncache(batch.chunks)
      |> unseen(state.versions, proposal.changes, previous)
      |> Map.merge(%{
        storage: RegionStorage.cells(state.storage, proposal.changes),
        # Lit changes keep container grants: cooking does not change what a viewer sees.
        permits:
          Valimc.Txn.Permits.invalidate(
            state.permits,
            batch.edits,
            if(cooking, do: [:container], else: [])
          )
      })

    state =
      cond do
        cooking -> state
        updates == :known -> known_updates(state, previous)
        updates -> shape_updates(state, previous)
        true -> forget_replaced(state, proposal.changes)
      end

    # Light follows every change, cooking too (a lit furnace emits light), but
    # not a leaf's distance.
    relit =
      for {position, block} <- proposal.changes,
          not Leaves.counted?(previous[position], block),
          do: position

    lit = Blocks.light_update(state.blocks, relit)
    # Edited chunks were invalidated with their blocks above; others only lit.
    state = light_changed(state, Blocks.changed_chunks(lit) -- batch.chunks)

    {state, %{batch: batch, previous: previous, chunks: chunks, cooking: cooking, light: lit}}
  end

  @doc """
  Chunks whose light changed without (necessarily) a block change: their cached
  packets are dropped and their version moves on, so an encode already running
  is discarded as stale (VMC-022c).
  """
  def light_changed(state, []), do: state

  def light_changed(state, chunks) do
    uncache(
      %{
        state
        | versions: Enum.reduce(chunks, state.versions, &Map.update(&2, &1, 1, fn n -> n + 1 end))
      },
      chunks
    )
  end

  # A chunk's packet changed (VMC-077e): its cached frame goes, and so does the
  # copy published for connections, in the same step that adopts the change.
  def uncache(state, chunks) do
    for chunk <- chunks, do: :ets.delete(state.publication, {:frame, chunk})
    %{state | cache: Map.drop(state.cache, chunks)}
  end

  # Chunks in which only leaves counted their distance anew keep their version:
  # a packet being encoded still goes to those who wait for it, as no client
  # shows the difference, but is not kept. A fresh forest changes in each of its
  # first ticks and would be encoded again after each (VMC-096).
  defp unseen(state, versions, changes, previous) do
    counted =
      Enum.reduce(changes, %{}, fn {{x, _, z} = position, block}, acc ->
        only = Leaves.counted?(previous[position], block)
        Map.update(acc, Grid.chunk_key(x, z), only, &(&1 and only))
      end)

    for {chunk, true} <- counted, reduce: state do
      state ->
        %{
          state
          | versions: Map.replace(state.versions, chunk, Map.get(versions, chunk, 0)),
            jobs: Jobs.note(state.jobs, {:encode, chunk}, %{dated: true})
        }
    end
  end

  def release_blocks(state, effects) do
    state =
      if effects.cooking,
        do: state,
        else: retire_container_changes(state, effects.batch.edits, effects.previous)

    state = publish_block_snapshots(state, effects.chunks)

    # Clients relight from the light packets after the block updates, made and
    # compressed off the group (`LightUpdates`); neighbours relight their ring
    # from the changed blocks.
    if effects.batch.frames != [],
      do: Valimc.World.publish(route_key(state), {:block_batch, effects.batch.frames})

    state = Valimc.World.LightUpdates.queue(state, Map.get(effects, :light, []), :border)
    Valimc.World.Changes.note(Map.keys(effects.batch.edits))
    Valimc.World.LightHalo.forward(state, effects.batch.edits)
    Valimc.Data.Metrics.add(:block_edits, map_size(effects.batch.edits))
    holders_placed(state, effects.batch.edits)
    Beacons.removed(effects.batch.edits, effects.previous)
    Springs.erupted(state, effects.batch.edits, effects.previous)

    state
    |> jukeboxes_removed(effects.batch.edits, effects.previous)
    |> Hives.burnt(effects.batch.edits)
  end

  # A placed decorated pot's sides and stack reach the players who see it
  # (VMC-032c6, the block entity's update after `setPlacedBy`).
  defp holders_placed(state, edits) do
    for {position, block} <- edits,
        Valimc.Blocks.DecoratedPot.pot?(block) or Valimc.Blocks.Shelf.shelf?(block),
        do: publish_block_entity(state, position)

    :ok
  end

  # A removed jukebox stops its song for everyone (VMC-032c6, `JukeboxBlockEntity.
  # setRemoved`: level event 1011).
  defp jukeboxes_removed(state, edits, previous) do
    events =
      for {position, block} <- edits,
          Valimc.Blocks.Jukebox.jukebox?(previous[position]),
          not Valimc.Blocks.Jukebox.jukebox?(block),
          do: {position, 1011, 0}

    if events != [] do
      for {position, _, _} <- events,
          do: GameEvents.emit_at(:jukebox_stop_play, position, nil, previous[position])

      publish_level_events(state, events)
    end

    state
  end

  # Readers see changed chunks as soon as the owner adopts them (D2), before
  # any client hears of the change: a client may act on an update at once, and
  # its moves are checked against these snapshots, not the owner's blocks.
  def publish_block_snapshots(state, chunks) do
    :ok =
      BlockSnapshot.publish_chunks(state.publication, state.blocks, chunks, state.revision)

    state
  end

  # The bookshelf's state follows its slots, the entry staying through it.
  def bookshelf_state(state, position) do
    block = Blocks.get(state.blocks, position)

    with %{kind: :chiseled_bookshelf, slots: slots} <- state.containers.entries[position],
         true <- Valimc.Blocks.ChiseledBookshelf.bookshelf?(block),
         next when next != block <- Valimc.Blocks.ChiseledBookshelf.with_slots(block, slots),
         {:ok, batch} <- BlockBatch.prepare(%{position => next}),
         {:ok, proposal} <- block_proposal(state, batch) do
      {state, effects} = apply_blocks(state, batch, proposal, true)
      release_blocks(state, effects)
    else
      _ -> state
    end
  end

  def notify_container_changed(state, position) do
    case state.containers.entries[position] do
      # A shelf shows its items: its update goes to every viewer
      # (`ShelfBlockEntity.setChanged`, VMC-032c6b).
      %{kind: :shelf} ->
        publish_block_entity(state, position)
        notify_viewers(state, position)

      _ ->
        notify_viewers(state, position)
    end
  end

  @doc "The update tag of the block entity at `position`, to every viewer."
  def publish_block_entity(state, {x, y, z} = position) do
    case preserved_update(state, position) do
      nil ->
        :ok

      packet ->
        at = {x + 0.5, y + 0.5, z + 0.5}
        Valimc.World.publish(route_key(state), {:sound, at, 1.0e6, packet})
    end
  end

  defp notify_viewers(state, position) do
    case state.containers.entries[position] do
      %{revision: revision} ->
        {viewers, notices} = ContainerViewers.changed(state.container_viewers, position, revision)

        for {pid, ref, revision} <- notices do
          view = viewers.views[pid]
          owner = view.origin || {self(), state.epoch}

          Valimc.Player.PlayerList.deliver(
            pid,
            {:container_changed, owner, ref, view.position, revision}
          )
        end

        %{state | container_viewers: viewers}

      _ ->
        state
    end
  end

  # `previous` holds the blocks before `edits`; storage may already hold `edits`.
  # A chest that is turned or joined to another keeps its views, as does a
  # copper one that weathered, was waxed or scraped (VMC-032c4, VMC-060a,
  # `shouldChangedStateKeepBlockEntity`); an open one's lid is published again
  # for its new block. Those of a joined chest hold while its halves stay so. A lectern keeps its
  # readers through its `powered` and `has_book` (VMC-032c6c).
  defp retire_container_changes(state, edits, previous) do
    changed =
      Enum.filter(edits, fn {position, block} -> Map.fetch!(previous, position) != block end)

    # A crafter whose `triggered` or `crafting` changed keeps its views, which
    # see the new `triggered` (VMC-032c6e).
    {crafters, changed} =
      Enum.split_with(changed, fn {position, block} ->
        Valimc.Blocks.Crafter.crafter?(Map.fetch!(previous, position)) and
          Valimc.Blocks.Crafter.crafter?(block)
      end)

    state =
      Enum.reduce(crafters, state, fn {position, block}, state ->
        if Valimc.Blocks.Crafter.triggered?(Map.fetch!(previous, position)) !=
             Valimc.Blocks.Crafter.triggered?(block),
           do: container_progressed(state, position),
           else: state
      end)

    {kept, gone} =
      changed
      |> Enum.reject(fn {position, block} ->
        Valimc.Blocks.Lectern.lectern?(Map.fetch!(previous, position)) and
          Valimc.Blocks.Lectern.lectern?(block)
      end)
      |> Enum.split_with(fn {position, block} ->
        Valimc.Blocks.Chest.same_entity?(Map.fetch!(previous, position), block)
      end)

    reopened =
      for {position, _} <- kept,
          ContainerViewers.open_count(state.container_viewers, position) > 0,
          do: position

    reshaped =
      for {position, block} <- kept,
          not Valimc.Blocks.Chest.same_shape?(Map.fetch!(previous, position), block),
          do: position

    close_views(state, Enum.map(gone, &elem(&1, 0)), reopened, reshaped)
  end

  @doc "The containers at `positions` no longer shown to those who have them open."
  def close_views(state, positions, reopened \\ [], reshaped \\ []) do
    {viewers, retired, lids} =
      ContainerViewers.invalidate(state.container_viewers, positions, reshaped)

    lids =
      lids ++
        for at <- reopened,
            not List.keymember?(lids, at, 0),
            ContainerViewers.open_count(viewers, at) > 0,
            do: {at, true}

    for view <- retired,
        do:
          Valimc.Player.PlayerList.deliver(
            view.pid,
            {:container_closed, view.origin || {self(), state.epoch}, view.ref}
          )

    apply_container_viewers(state, {viewers, retired, lids}, false)
  end

  def apply_container_viewers(state, {viewers, retired, lids}, sound? \\ true) do
    for view <- retired, do: Process.demonitor(view.monitor, [:flush])
    recounted = ContainerViewers.recounted(state.container_viewers, viewers)
    state = %{state | container_viewers: viewers}
    threshold = Valimc.config(:compression_threshold)

    # A barrel shows its viewers by its `open` state, not by a lid event.
    {barrels, lids} =
      Enum.split_with(lids, fn {position, _} ->
        Valimc.Blocks.Barrel.barrel?(Blocks.get(state.blocks, position))
      end)

    for chunk <-
          lids
          |> Enum.map(fn {{x, _, z}, _} -> Grid.chunk_key(x, z) end)
          |> Enum.uniq() do
      positions =
        for {x, _, z} = position <- ContainerViewers.open(viewers),
            Grid.chunk_key(x, z) == chunk,
            not Valimc.Blocks.Barrel.barrel?(Blocks.get(state.blocks, position)),
            do: position

      positions = Enum.sort(positions)

      if positions == [] do
        :ets.delete(state.publication, {:container_lids, chunk})
      else
        frame =
          positions
          |> Enum.map(&Packets.frame(lid_packet(state, &1, true), threshold))
          |> IO.iodata_to_binary()

        :ets.insert(
          state.publication,
          {{:container_lids, chunk}, state.epoch, positions, frame}
        )
      end
    end

    for {position, open} <- lids do
      GameEvents.emit_at(
        if(open, do: :container_open, else: :container_close),
        position,
        &GameEvents.actor/0
      )

      frame = Packets.frame(lid_packet(state, position, open), threshold)
      block = Blocks.get(state.blocks, position)

      # A shulker box and an ender chest sound at their own centre
      # (`ShulkerBoxBlockEntity.startOpen`, `EnderChestBlockEntity.onOpen`).
      {sound_position, kind} =
        cond do
          Valimc.Blocks.ShulkerBox.shulker_box?(block) ->
            {position, :shulker_box}

          Valimc.Blocks.EnderChest.ender_chest?(block) ->
            {position, :ender_chest}

          true ->
            {Valimc.Blocks.Chest.sound_position(block, position),
             Valimc.Blocks.Chest.sound_kind(block)}
        end

      sound =
        if sound? and sound_position != nil do
          <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
          draw = (:rand.uniform(16_777_216) - 1) / 16_777_216

          {:ok, packet} =
            Valimc.Protocol.ChestSounds.packet(open, sound_position, draw, seed, kind)

          Packets.frame(packet, threshold)
        end

      Valimc.World.publish(
        route_key(state),
        {:chest_lid, {self(), state.epoch}, position, open, frame, sound}
      )
    end

    state = %{state | shulker_lids: move_lids(state, lids)}

    # A removed barrel's viewers leave silently (`stopOpen` of a removed entity).
    state = if sound?, do: Enum.reduce(barrels, state, &barrel_opened/2), else: state

    # A trapped chest's signal follows its viewers (VMC-032c7).
    case for position <- recounted,
             Valimc.Blocks.Chest.trapped?(Blocks.get(state.blocks, position)),
             do: {:opened, position} do
      [] ->
        state

      actions ->
        case rule_run(state, %{actions: actions}) do
          {state, nil} -> %{state | rule_backlog: [%{actions: actions} | state.rule_backlog]}
          {state, _} -> state
        end
    end
  end

  # The shulker boxes' lids that move from now on, without those that closed.
  defp move_lids(state, moved) do
    tick = state.game_tick || 0

    kept =
      Map.reject(state.shulker_lids, fn {_, lid} ->
        Valimc.Blocks.ShulkerBox.lid_closed?(lid, tick)
      end)

    for {position, open} <- moved,
        Valimc.Blocks.ShulkerBox.shulker_box?(Blocks.get(state.blocks, position)),
        reduce: kept do
      lids ->
        lid = Valimc.Blocks.ShulkerBox.lid_moved(lids[position], open, tick)
        Map.put(lids, position, lid)
    end
  end

  # A container's lid event: a chest's, or a shulker box's or an ender
  # chest's for its own block (all block event 1, VMC-032c2, VMC-032c3).
  defp lid_packet(state, position, open) do
    block = Blocks.get(state.blocks, position)

    cond do
      Valimc.Blocks.ShulkerBox.shulker_box?(block) ->
        Valimc.Blocks.ShulkerBox.lid_event(block, position, open)

      Valimc.Blocks.EnderChest.ender_chest?(block) ->
        Valimc.Blocks.EnderChest.lid_event(position, open)

      true ->
        Valimc.Blocks.Chest.lid_event(block, position, open)
    end
  end

  # The first viewer opens a barrel and the last one leaving closes it
  # (`BarrelBlockEntity`'s `onOpen`/`onClose`): its sound, and its `open`
  # state written as a furnace's `lit` is, keeping its entry, viewers and
  # grants. A refused write leaves the state for the next transition.
  defp barrel_opened({position, open}, state) do
    block = Blocks.get(state.blocks, position)
    next = Valimc.Blocks.Barrel.with_open(block, open)

    state =
      with true <- next != block,
           {:ok, batch} <- BlockBatch.prepare(%{position => next}),
           {:ok, proposal} <- block_proposal(state, batch) do
        {state, effects} = apply_blocks(state, batch, proposal, true)
        release_blocks(state, effects)
      else
        _ -> state
      end

    at = Valimc.Blocks.Barrel.sound_at(block, position)
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    draw = (:rand.uniform(16_777_216) - 1) / 16_777_216
    {:ok, packet} = Valimc.Protocol.ChestSounds.barrel_packet(open, at, draw, seed)
    Valimc.World.publish(route_key(state), {:sound, at, 16.0, packet})
    state
  end

  def touch_sections(state, positions, revision),
    do: Enum.reduce(positions, state.section_revisions, &Map.put(&2, section(&1), revision))
end
