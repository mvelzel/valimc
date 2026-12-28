defmodule Valimc.World.RegionData do
  @moduledoc "One storage resource's data and operations, executed by its owning process."

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  alias Valimc.Data.Grid

  alias Valimc.World.{
    Attributes,
    BlockBodies,
    BlockEntities,
    Clock,
    Explosion,
    ScheduledTicks,
    TickBehaviours,
    BlockBatch,
    Blocks,
    BlockSnapshot,
    Chunk,
    CookingRuntime,
    ContainerViewers,
    ContainerClicks,
    ContainerLifecycle,
    Containers,
    Jobs,
    RegionEntities,
    EntityHandoffDelivery,
    EntityPortals,
    ItemCrossMergeQuery,
    RegionGeneration,
    RegionStorage,
    StoredContainers,
    Tickets
  }

  alias Valimc.Entity.{Body, Publication, Store, ExperienceOrbs, Tracking, ItemMerges}
  alias Valimc.Entity.{Display, EntityData, NativeBody, Projectile, Shared, Spatial, Tags}
  alias Valimc.Native
  alias Valimc.World.ContainerSpills

  alias Valimc.Data.Error
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Advancements
  alias Valimc.Protocol.Packets
  alias Valimc.Txn.Permits
  alias Valimc.World.{BlockRules, GameEvents, MobTurns}
  alias Valimc.Blocks.{Beehive, Breaking, Redstone}
  import Bitwise, only: [<<<: 2]
  import Valimc.World.Section

  alias Valimc.World.Section.{
    Beacons,
    BlockData,
    BoatLeads,
    Arena,
    Brushing,
    Couriers,
    Cargo,
    CarriedBoats,
    Carts,
    BuilderBlocks,
    CommandBlocks,
    Composters,
    Cubes,
    Enchanted,
    Fishing,
    Hands,
    Hangings,
    Hives,
    Items,
    Leashes,
    Machines,
    Menus,
    Merchants,
    Mobs,
    Mounts,
    Plans,
    Riding,
    Rules,
    Sculk,
    Shots,
    Signs,
    Slots,
    Springs,
    Stands,
    Storms,
    Uses,
    Vehicles,
    Waypoints
  }

  defstruct [
    # The section's dimension and coordinates `{sx, sz}`; its routing key is
    # `{dimension, sx, sz}` (`route_key/1`, VMC-077j).
    :dimension,
    :key,
    # The owner's incarnation: handles and messages of an older one are stale.
    :epoch,
    # What readers see without asking: chunk rows, packets, entity views.
    :publication,
    :block_entities,
    :containers,
    :container_viewers,
    # Shulker boxes whose lids move or are open (`ShulkerBox.lid_moved/3`).
    :shulker_lids,
    :cooking_progress,
    :cooking,
    # Store and the item work the owner schedules (`RegionEntities`).
    :entities,
    :permits,
    :blocks,
    :cache,
    # Chunk packet encodes in flight, by chunk.
    :encodes,
    {:light_pending, %{}},
    {:light_retry, false},
    # Background work: one job per kind (`Valimc.World.Jobs`, VMC-077g).
    :jobs,
    :versions,
    # Chunks a client has asked for since load: only their light changes are
    # published (VMC-071); a later request carries the current light.
    :served,
    # Chunks not generated yet and their generation (VMC-075).
    :generation,
    # Chunk tickets, since when (monotonic ms) the owner has been idle (VMC-077e)
    # and whether it was loaded for the log alone (`Region.unwanted/2`).
    :tickets,
    :idle_since,
    :unwanted,
    :revision,
    :section_revisions,
    :game_tick,
    :scheduled_ticks,
    :tick_index,
    :rule_backlog,
    # Generated chunks' post-processing (VMC-031a): `chunk => {marks, fluid
    # ticks}`, settled when the chunk first ticks with its neighbours present.
    {:post, %{}},
    # What `post_process/1` looked at when it last found none of them ready.
    :post_waits,
    # Generated chunks' kept starts of the structures that override spawns
    # (VMC-042b) or that an advancement asks for (VMC-052c): `chunk =>
    # [{structure, box, pieces}]`.
    {:structures, %{}},
    # Only the End origin section owns the durable fight; the bar and
    # generated spike descriptions are transient and move with that section.
    {:arena, nil},
    {:arena_view, nil},
    {:arena_spikes, []},
    {:arena_pillars, nil},
    {:arena_retry, 0},
    # The raids whose centre the section holds (VMC-044e1), by id.
    {:raids, %{}},
    # By turn, the snapshots each hanging entity last hung by (`Section.Hangings`).
    {:hangings_held, %{}},
    # The rows it wrote of its mobs on the locator bar (`Section.Waypoints`).
    {:waypoints, %{}},
    # The receipts of the Raid Omens delivered here from other groups
    # (VMC-044e2, `Txn.Receipts`), by the player's uuid.
    {:omen_receipts, %{}},
    # The group's other sections (VMC-077j), as the group hands them in
    # (`Region`): what the block rules read across and whether a plan holds
    # each; and what this section's call did to them (block-rule changes,
    # entities moved there), which the group applies once the call returns.
    {:siblings, %{}},
    # The group's sections whose stores hold a leash knot, as the group
    # hands them in (VMC-081j); nil outside a group's call.
    {:knotted, nil},
    # Likewise those that hold a vehicle or a solid body (`Section.fleet/1`).
    {:fleet, nil},
    # And those whose stores a plan holds (`Section.busy_siblings/1`).
    {:busy, nil},
    # `{ids by chunk, simulated chunks, how many}`: the mobs that take turns,
    # as last counted.
    {:turning, nil},
    {:sibling_effects, []},
    # Whether the section's mobs were last given a vehicle (VMC-046a2,
    # `Section.Riding.sync/2`).
    {:mounted, false},
    # Its minecarts whose next tick would do nothing (`Section.Vehicles`).
    {:resting_carts, %{}},
    # How often its mobs were given its vehicles since those all rest, up to 2,
    # with the vehicles and the mobs there were.
    {:mounts_known, nil},
    # The cushions the mobs' section was last given (`Section.Riding.sync/3`).
    {:cushions_seen, %{}},
    # The group's native mob world (VMC-081d, `Native.mob_world_set/2`): its
    # level, players and sections, as the group hands it in.
    {:mob_world, nil},
    # The masks of its simulated chunks and what they were made of
    # (`Section.mask/2`).
    {:masks, nil},
    # The players standing in the section, as their group's trackers last
    # published them (`Valimc.Player.Host.track/1`): their rows, and the
    # packets not yet in a frame.
    {:player_views, %{}},
    {:player_frame, %{}},
    # The playing players of the group the orbs follow: `{feet, aim}`; and
    # what mobs' AI senses of them (`Player.Host.sensed/1`, VMC-041a).
    {:player_targets, []},
    # The same players as projectiles hit them (VMC-037o): `%{uuid, id,
    # position, box}`.
    {:player_bodies, []},
    {:player_sensed, []},
    # The level random mobs' brains draw on (VMC-041a2), the section's own.
    {:ai_random, nil},
    # What players did that this section's mobs react to before they next
    # think (VMC-043d, the tick's `events`): at most 64.
    {:mob_events, []},
    # The POI tickets this section's villagers hold (VMC-044a1), for its siblings.
    {:poi_claims, %{}},
    # One completed structure search, consumed at the next accepted mob tick.
    {:mob_located, nil},
    # Merchants whose offers wait for an exploration map's structure search
    # (VMC-044b2): `[%{uuid, merchant, answers, append}]`, at most 64, the
    # first searching.
    {:trade_waiting, []},
    # Containers whose loot waits for an explorer map's structure search
    # (VMC-051d4): `position => %{luck, fresh, answers, search, viewers}`, at
    # most 64, one searching.
    {:loot_waiting, %{}},
    # Explosions whose craters wait for the crater job (VMC-050a):
    # `[{explosion, cells}]`, at most 64.
    {:explosions, []},
    # Redstone torches' recent toggles (VMC-047a, `RECENT_TOGGLES`, which
    # vanilla keeps per level in memory): `[{position, game tick}]`.
    {:torch_toggles, []},
    # Comparators' outputs (VMC-048a, their block entities'): `position =>
    # output`, persisted; the block rules keep it. A test's start block that
    # gives power is among them (VMC-053r7).
    {:comparators, %{}},
    # Moving pistons' block entities (VMC-048b): `position => {moved,
    # direction, extending?, source?, progress, progress_o, last_ticked,
    # order}`, persisted, and in the section's store beside the cells; the
    # order they tick in counts on from `piston_order`.
    {:pistons, %{}},
    {:piston_order, 0},
    # Block events raised and not yet run (`ServerLevel.blockEvents`, as
    # vanilla keeps them in memory): `[{position, block, b0, b1}]`.
    {:block_events, []},
    # Bells' block entities while they shake, resonate or keep their cache
    # (VMC-044e5, `BellBlockEntity`, which vanilla does not save):
    # `position => Native.mob_world_bell_ring/4`'s state.
    {:bells, %{}},
    # The sculk that listens (VMC-051e, `Section.Sculk`): each block's
    # listener, charges and warning as its block entity has them, which have
    # something to do, the frequencies comparators read, and the shriekers
    # that stopped since the group's last tick.
    {:sculk,
     %{
       seen: %{},
       blocks: %{},
       ears: %{},
       frequencies: %{},
       busy: MapSet.new(),
       stopped: []
     }},
    # The creaking hearts (VMC-043m4, `Valimc.World.Hearts`).
    {:hearts, Valimc.World.Hearts.new()},
    # The trial spawners (VMC-034u, `Valimc.World.Trials`).
    {:trials, Valimc.World.Trials.new()},
    # The vaults (VMC-034v, `Valimc.World.Vaults`).
    {:vaults, Valimc.World.Vaults.new()},
    # The conduits and potent sulfur its block entities tick (VMC-045d).
    {:springs, Valimc.World.Section.Springs.new()},
    # The beehives and nests with their bees (VMC-043j2).
    {:hives, Valimc.World.Section.Hives.new()},
    # Its test blocks that power triggered (VMC-053r7), in memory as in vanilla.
    {:triggered, MapSet.new()},
    # How far brushes are with its suspicious blocks (VMC-034t), in memory as
    # in vanilla: `position => %Valimc.Blocks.Brushable{}`.
    {:brushing, %{}},
    # When each hopper last ticked (VMC-049a, `tickedGameTime`, which vanilla
    # keeps in memory): `position => game tick`.
    {:hopper_ticked, %{}},
    # The chests copper golems are at (`Section.Couriers`).
    {:golem_chests, %{}},
    # Dispensers and droppers that fired while a plan held the item store
    # (VMC-049a): they dispense at the next block phase.
    {:dispense_backlog, []},
    # The containers as comparators last heard of them: a change of a
    # container's signal reaches them at the next block phase.
    :containers_seen,
    # The section's item frames as comparators last heard of them (VMC-051c1).
    :frames_seen,
    # Native mobs an outgoing handoff carries (VMC-081d): their section keeps
    # their state before the tick until the handoff's plan ends.
    {:native_departing, []},
    # A test scope's fixed random tick speed; nil reads the game rule.
    :random_tick_speed,
    # Durability: keyed change records on the shared log (VMC-077f).
    :storage
  ]

  # A generated world's region loads without generating: chunks its log has no
  # column for are absent until they are wanted and generated (VMC-075,
  # `RegionGeneration`).
  def load(dimension, key) do
    {storage, loaded} =
      case RegionStorage.open(dimension, key) do
        {:ok, storage, loaded} -> {storage, loaded}
        {:error, reason} -> exit({:shutdown, {:region_storage_unavailable, reason}})
      end

    images = loaded.columns
    generation = RegionGeneration.new(dimension, key, images)

    blocks =
      case Blocks.new(key, loaded.cells, images, generation.absent) do
        {:ok, blocks} ->
          blocks

        {:error, reason} ->
          exit({:block_load_failed, reason})
      end

    block_entities =
      case BlockEntities.new(loaded.block_entities) do
        {:ok, block_entities} -> block_entities
        {:error, reason} -> exit({:block_entity_load_failed, reason})
      end

    # The section's native mobs (VMC-081d) live in Rust beside its blocks.
    native = Valimc.Entity.NativeMobs.new(key)

    # An entity that can't be read is set aside in a file of its own, so it
    # keeps neither the section nor the others from loading (VMC-092).
    {items, storage} =
      with {:ok, items, unreadable} <-
             Store.restore_readable(key, loaded.items, loaded.ledger, native),
           {:ok, storage} <- RegionStorage.set_aside(storage, unreadable) do
        {items, storage}
      else
        {:error, reason} -> exit({:item_load_failed, reason})
      end

    tick_index = TickBehaviours.index(TickBehaviours.modules(key))
    # Moving pistons' block entities go beside their cells before any snapshot.
    Blocks.put_pistons(blocks, loaded.pistons)

    Blocks.put_inhabited(blocks, loaded.inhabited)

    # Random draws of lava and growing plants run in the block rules, those
    # of the behaviours' states here (VMC-081g1).
    :ok =
      Blocks.random_ticking(
        blocks,
        Enum.to_list(Valimc.Data.Blocks.states("lava")) ++ Valimc.World.Growth.states(),
        TickBehaviours.random(tick_index, TickBehaviours.modules(key))
      )

    # Entities' redstone contacts and mobs' portal sweeps run only where
    # their blocks are (VMC-081j).
    :ok =
      Blocks.counted_states(blocks, %{
        contact: Redstone.contact_states(),
        portal:
          Enum.flat_map(
            ~w(nether_portal end_portal end_gateway),
            &Enum.to_list(Valimc.Data.Blocks.states(&1))
          ),
        daylight: Redstone.detectors(),
        beacon: Valimc.Blocks.Beacon.states()
      })

    publication = :ets.new(:region_publication, [:set, :protected, read_concurrency: true])
    :ok = Publication.init(publication, items.epoch)
    # Every generated chunk has a row, with its heightmaps and biomes (VMC-077e).
    present =
      for chunk <- RegionGeneration.chunks_of(key),
          not RegionGeneration.absent?(generation, chunk),
          do: chunk

    :ok = BlockSnapshot.publish_chunks(publication, blocks, present, 0)
    :ok = BlockSnapshot.publish_absent(publication, MapSet.to_list(generation.absent))

    arena =
      if dimension == :the_end and key == {0, 0} do
        seed = Valimc.World.Spec.fetch(Valimc.config(:world_path, key)).seed

        {loaded.arena || Valimc.World.Dragon.Arena.new(dimension, key, seed),
         Valimc.World.Dragon.Fight.spikes(seed)}
      else
        {nil, []}
      end

    %__MODULE__{
      dimension: dimension,
      key: key,
      epoch: items.epoch,
      publication: publication,
      entities: %RegionEntities{
        store: items,
        tracking: %Tracking{tick: loaded.game_tick},
        persistent: loaded.persistent,
        simulate: Valimc.config(:item_simulation, key)
      },
      containers: loaded.containers,
      containers_seen: loaded.containers,
      frames_seen: %{},
      comparators: loaded.comparators,
      pistons: loaded.pistons,
      piston_order: Rules.next_piston_order(loaded.pistons),
      block_entities: block_entities,
      container_viewers: %ContainerViewers{},
      shulker_lids: %{},
      cooking_progress: %{},
      cooking: %CookingRuntime{enabled: Valimc.config(:cooking_simulation, key)},
      permits: Valimc.Txn.Permits.new(),
      blocks: blocks,
      cache: %{},
      encodes: %{},
      jobs: %Jobs{},
      versions: %{},
      served: MapSet.new(),
      generation: generation,
      tickets: Tickets.new(0),
      idle_since: nil,
      unwanted: false,
      revision: 0,
      section_revisions: %{},
      game_tick: loaded.game_tick,
      scheduled_ticks: loaded.ticks,
      tick_index: tick_index,
      rule_backlog: [],
      post: loaded.post_processing,
      structures: loaded.structures,
      arena: elem(arena, 0),
      arena_spikes: elem(arena, 1),
      raids: Valimc.World.Raids.loaded(Map.get(loaded, :raids, %{})),
      omen_receipts: Map.get(loaded, :omen_receipts, %{}),
      random_tick_speed: Valimc.config(:random_tick_speed, key),
      storage: storage
    }
    |> publish_item_views()
    |> baseline_storage()
    |> adopt_containers()
    |> resume_item_handoff()
  end

  # Containers a section kept as compounds from before ValiMC owned their kind
  # become its own, in its next frame (VMC-094).
  defp adopt_containers(state),
    do: adopt_containers(state, Map.keys(state.block_entities.entries))

  defp adopt_containers(state, positions) do
    {containers, entities} =
      StoredContainers.adopt(
        state.containers,
        state.block_entities,
        state.key,
        positions,
        &Blocks.get(state.blocks, &1)
      )

    %{state | containers: containers, block_entities: entities}
  end

  @doc "The owner's keyed parts that `RegionStorage` diffs into frames and checkpoints."
  def parts(state),
    do: %{
      items: state.entities.store,
      containers: state.containers,
      ticks: state.scheduled_ticks,
      block_entities: state.block_entities,
      comparators: state.comparators,
      pistons: state.pistons,
      post: state.post,
      structures: state.structures,
      arena: state.arena,
      raids: state.raids,
      omen_receipts: state.omen_receipts,
      game_tick: state.game_tick,
      inhabited: Blocks.inhabited(state.blocks)
    }

  defp baseline_storage(state) do
    {parts, state} = take_parts(state)
    %{state | storage: RegionStorage.baseline(state.storage, parts)}
  end

  # The parts with their journals (`Store` and `ScheduledTicks`'s `dirty`),
  # and the state without them: the storage that takes them writes what
  # they name (VMC-081h).
  defp take_parts(state) do
    parts = parts(state)
    {_, store} = Store.take_dirty(state.entities.store)
    {_, ticks} = ScheduledTicks.take_dirty(state.scheduled_ticks)

    {parts, %{state | entities: %{state.entities | store: store}, scheduled_ticks: ticks}}
  end

  def item_tick(state, now) do
    {state, step} = before_mobs(state, now)
    {state, call} = if match?({:moving, _}, step), do: mob_turns(state), else: {state, nil}

    state
    |> after_mobs(step, call && MobTurns.take(call), now)
    |> then(&if(step == :idle, do: &1, else: redstone_contacts(&1)))
    |> track_entities()
  end

  @doc """
  The entity phase (`item_tick/2`) up to the mobs' turns: `{state, step}`,
  with `step` `{:moving, left}` where the entities move; `mob_turns/1` and
  `after_mobs/4` go on from there. `aged` is what the mobs' timers told where
  they ran already (`ageing/1`), else nil.
  """
  def before_mobs(state, now, aged \\ nil) do
    state = travel_item(state)

    state =
      if state.entities.dropped != [] and not planning?(state),
        do:
          adopt_drops(
            %{state | entities: %{state.entities | dropped: []}},
            state.entities.dropped
          ),
        else: state

    cond do
      not Tickets.simulating?(state.tickets) -> {state, :idle}
      only_mobs?(state, aged) -> {start_searches(state), {:moving, {[], []}}}
      true -> simulate_items(state, now, aged)
    end
  end

  # Nothing but mobs, whose timers told nothing: no other entity to age or move.
  defp only_mobs?(%{mounted: false, entities: %{age_debt: debt} = entities} = state, aged)
       when debt == %{} do
    nothing_told =
      aged == [] or
        (aged == nil and entities.store.native == nil and entities.simulate and
           not planning?(state))

    nothing_told and Spatial.only_mobs?(entities.store.spatial)
  end

  defp only_mobs?(_state, _aged), do: false

  @doc """
  The native mobs whose timers run this tick with the mask of their chunks,
  for `NativeMobs.age_all/3`, or nil: there are none, they wait or may yet, or
  their chunks owe more than this tick.
  """
  def ageing(%{entities: entities} = state) do
    native = entities.store.native

    if native != nil and entities.simulate and entities.age_debt == %{} and
         entities.dropped == [] and entities.portal == nil and
         Tickets.simulating?(state.tickets) and not planning?(state),
       do: {state.key, native, mask(state, :simulated)}
  end

  @doc "`{state, call | nil}`: the mobs' turns this tick, for `Valimc.World.MobTurns`."
  def mob_turns(state), do: Mobs.turns(state)

  @doc """
  The entity phase from the mobs' turns on, `did` what they did (nil: they took
  none). `redstone_contacts/1` and `track_entities/1` end it, once every
  section of the group is here.
  """
  def after_mobs(state, :idle, _did, _now), do: state

  def after_mobs(state, step, did, now),
    do: state |> finish_moves(step, did, now) |> drop_deaths()

  # The entities waited (`simulate_items/2`).
  defp finish_moves(state, :waited, _did, _now), do: state

  defp finish_moves(state, {:moving, left}, did, now) do
    state = if did, do: Mobs.turned(state, did), else: state
    state |> Mounts.tick() |> leave_behind(left) |> move_items(now)
  end

  @doc """
  Whether the entity phase (`item_tick/2`) would change nothing: the section
  simulates nothing, no drop or portal arrival waits, and its tracking is
  idle over the very terms it last passed (`Tracking.same/3`).
  """
  def entities_idle?(state) do
    store = state.entities.store
    tracking = state.entities.tracking

    not Tickets.simulating?(state.tickets) and state.entities.dropped == [] and
      state.entities.portal == nil and
      Tracking.same(tracking, store.views, state.player_views) == :same and
      Tracking.idle?(
        tracking,
        store.views,
        {state.player_views, state.player_frame},
        MapSet.new()
      )
  end

  defp simulate_items(state, now, aged) do
    # A planning worker's result replaces the item map, so ageing waits while one
    # runs; the skipped ticks are owed and applied at once, so despawn timing
    # never stalls.
    # Without debts (most ticks) every simulated chunk owes this tick alone.
    {owed, ready} =
      if state.entities.age_debt == %{} do
        ready = owing(state)
        {ready, ready}
      else
        owed =
          Enum.reduce(state.tickets.simulated, state.entities.age_debt, fn chunk, debt ->
            Map.update(debt, chunk, 1, &min(&1 + 1, 6000))
          end)

        {owed, Map.take(owed, MapSet.to_list(state.tickets.simulated))}
      end

    {items, expired} =
      if state.entities.simulate and not planning?(state),
        do:
          Store.age_chunks(
            wake_resting(state),
            ready,
            elem(Valimc.World.Dimension.bounds(state.dimension), 0),
            state.game_tick,
            aged || if(owed === ready, do: mask(state, :simulated))
          ),
        else: {nil, []}

    if items != nil and (expired == [] or write_busy(state) == nil) do
      debt = if owed === ready, do: %{}, else: Map.drop(owed, Map.keys(ready))

      state =
        remember_item_counters(%{state | entities: %{state.entities | age_debt: debt}}, items)

      # What ends goes first and the others move in the same tick; what it
      # leaves behind starts with the next.
      {state, left} = expire(state, items, expired)

      state =
        state
        |> tick_block_bodies()
        |> tick_crystals()
        |> Shots.tick_projectiles()
        |> Leashes.tick_knots()
        |> Hangings.tick()
        |> start_item_cross_merging(now)
        |> Vehicles.tick()

      {state, {:moving, left}}
    else
      # What the mobs' timers told already holds, whatever waits.
      store = Store.aged(state.entities.store, aged || [])
      debt = if state.entities.simulate, do: owed, else: state.entities.age_debt
      {%{state | entities: %{state.entities | store: store, age_debt: debt}}, :waited}
    end
  end

  # The entities that end this tick go: the state, and what they leave.
  defp expire(state, _items, []), do: {state, {[], []}}

  defp expire(state, items, expired) do
    # A dead cube splits as it is removed (VMC-043d, `AbstractCubeMob.remove`).
    splits =
      for {_epoch, id, _revision} <- expired,
          entry <- [items.entries[id]],
          split <- cube_split(id, entry),
          do: {entry.entity.uuid, split}

    # A creaking whose heart broke crumbles (VMC-043m4).
    for {_epoch, id, _revision} <- expired,
        %{body: %{type: "minecraft:creaking", data: %{tearing_down: true}}} = entry <-
          [items.entries[id]],
        do: Valimc.World.Hearts.crumble(entry)

    # What their effects do as they go (VMC-037p, `triggerOnDeathMobEffects`).
    removals =
      for {_epoch, id, _revision} <- expired, r <- Mobs.removed(id, items.entries[id]), do: r

    # Removing one can change another of them: a vehicle's removal puts
    # its rider down (VMC-044e4), a new revision of the rider's entry.
    # Each goes as it stands after those before it.
    items =
      Enum.reduce(expired, items, fn {epoch, id, _revision}, acc ->
        case acc.entries[id] do
          nil ->
            acc

          %{revision: revision} ->
            {:ok, next} = Store.remove(acc, epoch, id, revision)
            next
        end
      end)

    {:noreply, state} = commit_items(items, :ok, nil, state)
    {state, {splits, removals}}
  end

  defp leave_behind(state, {splits, removals}) do
    state =
      Enum.reduce(splits, state, fn
        {parent, split}, state ->
          uuid = :crypto.strong_rand_bytes(16)
          Valimc.World.Scoreboard.Feed.inherit(uuid, parent)

          case split do
            {%Body{} = body, position} ->
              create_body(state, Store.body_record(body, uuid, position))

            {record, _position} ->
              create_body(state, %{record | uuid: uuid})
          end
      end)

    Enum.reduce(removals, state, fn {at, height, actions}, state ->
      Mobs.removal_effects(state, at, height, actions)
    end)
  end

  # Resting items wake when their tick may change something again: a chunk
  # it reads was published anew, or the world border changed (VMC-081l).
  # Changes published during this tick before the items phase wake them for
  # it, as every tick's steps read the publications as they are.
  defp wake_resting(state) do
    Store.wake_stale(
      state.entities.store,
      Valimc.World.Clock.border_snapshot(),
      &Items.chunk_publication(state, &1)
    )
  end

  def cooking_tick(%{cooking: runtime} = state, now) do
    cond do
      not runtime.enabled or not state.entities.persistent or
        Jobs.running?(state.jobs, :cooking) or write_busy(state) != nil ->
        state

      is_integer(runtime.retry_at) and now < runtime.retry_at and runtime.seen == nil ->
        state

      CookingRuntime.due?(
        runtime,
        state.containers,
        state.revision,
        state.entities.store,
        now,
        state.tickets.simulated
      ) ->
        start_cooking_plan(state, now)

      true ->
        state
    end
  end

  defp start_cooking_plan(state, now) do
    containers = state.containers
    items = state.entities.store
    chunks = state.tickets.simulated

    selection =
      CookingRuntime.selection(state.cooking, containers, state.revision, items, now, chunks)

    # Workers get values under selected processors, never the storage handle.
    edits = Blocks.get_many(state.blocks, MapSet.to_list(selection))
    selection = CookingRuntime.working(state.cooking, containers, edits, selection)

    if selection == MapSet.new() do
      %{
        state
        | cooking: CookingRuntime.observed(state.cooking, containers, state.revision, chunks)
      }
    else
      start_selected_cooking(state, {containers, items, edits, chunks}, selection, now)
    end
  end

  defp start_selected_cooking(state, {containers, items, edits, chunks}, selection, now) do
    key = state.key
    blocked = state.cooking.blocked

    case start_job(
           state,
           :cooking,
           fn -> CookingRuntime.plan(containers, items, key, edits, selection, blocked) end,
           supervisor: Valimc.ItemWorkers,
           deadline: 500,
           data: %{containers: containers, items: items, simulated: chunks}
         ) do
      {:ok, state} ->
        Valimc.Data.Metrics.add(:cooking_batches)
        state

      {:error, _} ->
        Valimc.Data.Metrics.add(:cooking_busy)
        %{state | cooking: %{state.cooking | seen: nil, retry_at: now + 100}}
    end
  end

  defp accept_cooking_plan(state, job, plan) do
    current =
      not planning?(state) and state.containers == job.containers and
        Enum.all?(plan.expected, fn {position, _} ->
          CookingRuntime.eligible?(position, state.tickets.simulated)
        end) and
        Enum.all?(plan.expected, fn {position, block} ->
          Blocks.get(state.blocks, position) == block
        end)

    with true <- current,
         {:ok, items} <- Store.merge_created(state.entities.store, job.items, plan.items) do
      plan = Map.put(%{plan | items: items}, :simulated, job.simulated)

      if plan.changes == %{},
        do: finish_cooking(state, plan),
        else: commit_cooking(state, plan)
    else
      _ ->
        Valimc.Data.Metrics.add(:cooking_stale)
        state
    end
  end

  defp commit_cooking(state, plan) do
    result =
      if plan.batch do
        if Enum.all?(plan.batch.edits, fn {position, block} ->
             CookingRuntime.lit_change?(Blocks.get(state.blocks, position), block)
           end),
           do: Rules.build_block_proposal(state, plan.batch),
           else: {:error, :invalid_cooking_lit}
      else
        {:ok, nil}
      end

    case result do
      {:ok, proposal} ->
        Valimc.Data.Metrics.add(:cooking_commits)

        # Lit blocks, items and containers are adopted together; the next frame
        # holds them (VMC-077f).
        state =
          if plan.batch do
            {state, effects} = Rules.apply_blocks(state, plan.batch, proposal, true)
            Rules.release_blocks(state, effects)
          else
            state
          end

        finish_cooking(state, plan)

      {:error, _} ->
        Valimc.Data.Metrics.add(:cooking_plan_failures)

        %{
          state
          | cooking: %{
              state.cooking
              | seen: nil,
                retry_at: System.monotonic_time(:millisecond) + 1000
            }
        }
    end
  end

  # Viewers learn of progress at once; the next frame holds it.
  defp finish_cooking(state, plan) do
    now = System.monotonic_time(:millisecond)

    runtime =
      CookingRuntime.accepted(
        state.cooking,
        plan,
        plan.containers,
        state.revision,
        plan.items,
        now,
        plan.simulated
      )

    state = publish_item_views(%{state | entities: %{state.entities | store: plan.items}})

    state = %{
      state
      | containers: plan.containers,
        cooking: runtime,
        cooking_progress: Map.take(state.cooking_progress, Map.keys(plan.containers.entries)),
        permits:
          Valimc.Txn.Permits.invalidate(state.permits, Map.new(plan.content, &{&1, nil}), [
            :mining,
            :placement
          ]),
        entities: %{state.entities | store: plan.items}
    }

    state = Rules.release_now(state, Enum.map(plan.content, &{:container_changed, &1}))

    # A finished brew's sound and particles (level event 1035, VMC-034o).
    events = Map.get(plan, :level_events, [])
    if events != [], do: publish_level_events(state, events)

    # A campfire that dropped what it cooked shows its slots again.
    state = Uses.publish_campfires(state, plan.content)

    for position <- plan.content, is_map_key(plan.containers.entries[position], :campfire) do
      Valimc.World.GameEvents.emit_at(:block_change, position, nil, plan.expected[position])
    end

    Enum.reduce(plan.changed, state, &Rules.container_progressed(&2, &1))
  end

  # A border item that can merge into a neighbour's is handed over to merge
  # there (VMC-077h); the neighbour decides, and a rejected donor comes back.
  defp start_item_cross_merging(state, now) do
    entities = state.entities

    if entities.persistent and entities.store.ledger.outgoing == nil and not planning?(state) and
         (entities.cross_next == nil or now >= entities.cross_next) do
      state = %{state | entities: %{entities | cross_next: now + 200}}

      case ItemCrossMergeQuery.scene(state.dimension, state.key, entities.store) do
        nil ->
          %{state | entities: %{state.entities | cross_stamp: nil}}

        %{stamp: stamp} when stamp == entities.cross_stamp ->
          state

        scene ->
          with {id, destination, target} <- ItemCrossMergeQuery.pick(route_key(state), scene),
               %{revision: revision} <- entities.store.entries[id] do
            request = {{id, revision}, destination, target, now + 250}

            if local_destination?(state, destination) do
              merge_into_sibling(state, destination, {id, revision}, target)
            else
              case Plans.plan_item_change(:item_merge_out, request, nil, state) do
                {:noreply, next} ->
                  Valimc.Data.Metrics.add(:item_cross_merges)
                  next

                {:reply, _, next} ->
                  next
              end
            end
          else
            _ -> %{state | entities: %{state.entities | cross_stamp: scene.stamp}}
          end
      end
    else
      state
    end
  end

  # Primed TNT (VMC-050a): its motion and fuse each tick, through the physics
  # kernel like items, and its explosion once the fuse runs out. Bodies move
  # while no write is in flight; a crater waiting for its job starts here.
  defp tick_block_bodies(state) do
    # The simulated chunks' objects by the spatial index, in id order (as a
    # small store's map walk gave them), not every entity (VMC-081l).
    bodies =
      for {id, %{body: %{type: type}} = entry} <-
            Enum.sort(Store.in_chunks(state.entities.store, state.tickets.simulated, :object)),
          BlockBodies.ticks?(type),
          not Store.simulated?(entry, state.game_tick),
          do: {id, entry}

    state =
      if bodies == [] or write_busy(state) != nil,
        do: state,
        else:
          step_block_bodies(
            state,
            BlockBodies.tick(bodies, Clock.border_snapshot(), &read_block(state, &1))
          )

    start_searches(state)
  end

  # What waits for a job of the section's starts one.
  defp start_searches(state),
    do: state |> Shots.start_craters() |> Merchants.start_trade_locate() |> Menus.settle_loot()

  # Crystals in a dimension with a dragon fight keep fire at their feet.
  defp tick_crystals(state) do
    store = state.entities.store

    if Valimc.World.Dimension.facts(state.dimension).dragon_fight and write_busy(state) == nil and
         Store.has_type?(store, "minecraft:end_crystal") do
      Enum.reduce(Store.in_chunks(store, state.tickets.simulated, :object), state, fn
        {_, %{body: %{type: "minecraft:end_crystal"}, entity: e}}, acc ->
          cell = {floor(e.x), floor(e.y), floor(e.z)}
          below = {floor(e.x), floor(e.y) - 1, floor(e.z)}

          if Valimc.World.Dimension.in_height?(elem(cell, 1), acc.dimension) and
               Valimc.Data.BlockFacts.air?(Blocks.get(acc.blocks, cell)),
             do:
               Shots.commit_landings(
                 acc,
                 %{cell => Explosion.fire_state(Blocks.get(acc.blocks, below))},
                 []
               ),
             else: acc

        _, acc ->
          acc
      end)
    else
      state
    end
  end

  defp step_block_bodies(state, steps) do
    route = route_key(state)

    start = %{
      store: state.entities.store,
      moves: [],
      explosions: [],
      edits: %{},
      records: [],
      events: [],
      hurts: [],
      met: [],
      stood: [],
      landed: []
    }

    acc = Enum.reduce(steps, start, &block_body_step(&1, &2, state.dimension, route, state.key))
    moved = for {:moved, id, _, _, _} <- steps, do: id
    state = put_entities(state, Store.mark_simulated(acc.store, moved, state.game_tick))

    # A body that crossed into a sibling section goes there in this commit;
    # one bound for another group stays (groups keep loaded chunks apart).
    state =
      Enum.reduce(Enum.reverse(acc.moves), state, fn {destination, step}, next ->
        if local_destination?(next, destination),
          do: Plans.move_to_sibling(next, destination, [step]),
          else: next
      end)

    state =
      state
      |> Shots.commit_landings(acc.edits, Enum.reverse(acc.records))
      |> Rules.rule_events(Enum.reverse(acc.events))

    state = Enum.reduce(Enum.reverse(acc.hurts), state, &Shots.falling_hit(&2, &1))

    state =
      Enum.reduce(Enum.reverse(acc.met), state, fn {entry, position, met}, next ->
        Items.show_met(next, entry, position, met)
      end)

    state = Enum.reduce(acc.stood, state, &Items.light_ore(&2, &1))
    for {cell, block} <- acc.landed, do: show_landed(state, cell, block)

    Enum.reduce(Enum.reverse(acc.explosions), state, &Shots.explode(&2, &1))
  end

  defp block_body_step(
         {:moved, id, revision, {x, _, z} = position, body},
         acc,
         dimension,
         route,
         key
       ) do
    destination = Grid.section(dimension, Grid.chunk_key(x, z))
    %{x: ox, y: oy, z: oz} = acc.store.entries[id].entity
    here = if destination == route, do: position, else: {ox, oy, oz}

    case Store.step_body(acc.store, key, id, revision, here, body) do
      {:ok, next, {_, _, next_revision}} when destination != route ->
        move = {destination, %{id: id, revision: next_revision, position: position}}
        %{acc | store: next, moves: [move | acc.moves]}

      {:ok, next, _} ->
        %{acc | store: next}

      _ ->
        acc
    end
  end

  defp block_body_step({:met, id, position, met}, acc, _, _, _),
    do: %{acc | met: [{acc.store.entries[id], position, met} | acc.met]}

  defp block_body_step({:stood, position}, acc, _, _, _),
    do: %{acc | stood: [position | acc.stood]}

  defp block_body_step({:hurt, box, amount, source}, acc, _, _, _),
    do: %{acc | hurts: [{box, amount, source} | acc.hurts]}

  defp block_body_step({:break, cell, block}, acc, _, _, _),
    do: %{
      acc
      | edits: Map.put(acc.edits, cell, Valimc.Data.BlockFacts.fluid_remains(block)),
        events: level_events(cell, [{2001, block}]) ++ acc.events
    }

  defp block_body_step(step, acc, _, _, _) do
    {id, revision} = {elem(step, 1), elem(step, 2)}

    case Store.remove(acc.store, acc.store.epoch, id, revision) do
      {:ok, store} -> gone(step, %{acc | store: store})
      _ -> acc
    end
  end

  # How far a falling block is seen (its type's 10 chunks).
  @falling_seen 160.0

  # Who saw it fall is shown the block at once, before its section is drawn.
  defp show_landed(state, {x, y, z} = cell, block) do
    at = {x + 0.5, y + 0.5, z + 0.5}

    for {id, payload} <- [Packets.block(cell, block), Packets.transient_block(cell, block)] do
      packet = {id, IO.iodata_to_binary(payload)}
      Valimc.World.publish(route_key(state), {:sound, at, @falling_seen, packet})
    end
  end

  defp gone({:explode, _, _, position, lit_by}, acc) do
    explosion = %{Explosion.tnt(position, lit_by) | wet: wet?(position)}
    %{acc | explosions: [explosion | acc.explosions]}
  end

  defp gone({:land, _, _, cell, block, events}, acc),
    do: %{
      acc
      | landed: [{cell, block} | acc.landed],
        edits: Map.put(acc.edits, cell, block),
        events: level_events(cell, events) ++ acc.events
    }

  defp gone({:drop, _, _, {x, y, z}, block, events}, acc) do
    stack =
      Valimc.Protocol.ItemStack.new(Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(block)))

    [vx, vz] = for _ <- 1..2, do: :rand.uniform_real() * 0.2 - 0.1

    # `spawnAtLocation`: at the body, launched as a new item entity is.
    record = %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: stack,
      motion: %Valimc.Entity.ItemMotionState{velocity: {vx, 0.2, vz}, pickup_delay: 10}
    }

    cell = {floor(x), floor(y), floor(z)}
    %{acc | records: [record | acc.records], events: level_events(cell, events) ++ acc.events}
  end

  defp gone({:discard, _, _, {x, y, z}, events}, acc),
    do: %{acc | events: level_events({floor(x), floor(y), floor(z)}, events) ++ acc.events}

  defp level_events(cell, events) do
    Enum.reverse(
      for event <- events do
        {type, data} = if is_tuple(event), do: event, else: {event, 0}
        {cell, type, data}
      end
    )
  end

  defp remember_item_counters(state, items) do
    if items == state.entities.store do
      state
    else
      %{state | entities: %{state.entities | store: items}}
    end
  end

  # Store move in the items phase, all at once through the physics kernel over
  # published rows (VMC-077l); publishing the steps then starts merging.
  defp move_items(state, now) do
    # Cross-owner merging may have taken the planning slot earlier this tick.
    # Even the unsaved simulation marker would invalidate that plan's store fence.
    if planning?(state), do: state, else: move_unplanned_items(state, now)
  end

  defp move_unplanned_items(state, now) do
    # The awake items and the orbs of the simulated chunks, by the spatial
    # index: resting items and the other chunks' entities are not visited
    # (VMC-081l).
    store = state.entities.store
    chunks = state.tickets.simulated

    items =
      for id <- Enum.sort(Valimc.Entity.Spatial.awake(store.spatial, chunks)),
          entry = store.entries[id],
          not Store.simulated?(entry, state.game_tick),
          do: {id, entry}

    orbs =
      for {id, entry} <- Store.in_chunks(store, chunks, :orb),
          not Store.simulated?(entry, state.game_tick),
          do: {id, entry}

    # Fire cannot hurt some stacks (netherite, VMC-034n4d).
    inputs =
      Enum.map(items, fn {id, entry} ->
        step_input(id, entry)
        |> Map.put(:fire_immune, Valimc.Living.Armor.resists?(entry.stack, :in_fire))
      end)

    # An orb follows the nearest playing player within eight blocks
    # (`ExperienceOrb.followNearbyPlayer`), toward half its eye height.
    orbs =
      Enum.map(orbs, fn {id, entry} ->
        step_input(id, entry)
        |> Map.merge(%{
          target: follow(state.player_targets, entry.entity),
          first: entry.age == 0
        })
      end)

    if inputs == [] and orbs == [] do
      Items.start_item_merging(state, now)
    else
      steps =
        Enum.map(Valimc.World.ItemStep.steps(inputs), &come_to_rest/1) ++
          Valimc.World.ItemStep.orb_steps(orbs)

      state =
        put_in(
          state.entities.store,
          Store.mark_simulated(state.entities.store, Enum.map(steps, & &1.id), state.game_tick)
        )

      {:noreply, state} = Items.commit_simulated_items(state, steps, true)
      state
    end
  end

  # What is left of a slide halves each tick for a minute before it is nothing. Of
  # this much an item goes no further than three millionths of a block, on ice; without
  # it the next tick lets it rest.
  @slide 1.0e-7

  defp come_to_rest(%{motion: %{on_ground: true, velocity: {vx, vy, vz}} = motion} = step)
       when abs(vx) < @slide and abs(vz) < @slide,
       do: %{step | motion: %{motion | velocity: {0.0, vy, 0.0}}}

  defp come_to_rest(step), do: step

  # A mob's interaction (VMC-081d): its section's (`kinds::interact`) with
  # the shearing tables rolled here; `{:ok, {:native, position, row,
  # events}, outcome}` in `Leashes.outcome/1`'s shape, `:pass` or
  # `:consume`.
  defp bucket(%{body: %{type: type}} = entry, request) do
    if Valimc.Entity.Bucketable.bucketable?(type) do
      {:ok, body} = Body.restore(Store.record(entry))
      Valimc.Entity.Bucketable.interact(body, request)
    else
      :pass
    end
  end

  # What a mob's bucket pours before it: a cube's nothing (VMC-043m6).
  defp emptied(state, nil), do: {state, 1}

  defp emptied(state, empty) do
    case Rules.rule_run(state, %{actions: [empty]}) do
      {next, %{results: [result]}} -> {next, result}
      {next, nil} -> {next, nil}
    end
  end

  @knot "minecraft:leash_knot"

  # The halves a dead cube becomes as it is removed: `{body, position}`, a
  # native one's `{record, position}` (VMC-081d, `Kind::split`).
  defp cube_split(id, %{native: ref, body: %NativeBody{alive: false}}) when ref != nil,
    do: Native.mob_section_split(ref, id)

  defp cube_split(_id, _entry), do: []

  @doc "The origin section's fight before the group's entity phase."
  def dragon_arena_tick(state, players \\ []),
    do: Valimc.World.Dragon.Arena.tick(state, Arena.arena_ops(), players)

  defp step_input(id, entry) do
    %{
      id: id,
      revision: entry.revision,
      position: {entry.entity.x, entry.entity.y, entry.entity.z},
      motion: entry.motion,
      physical_revision: entry.physical_revision,
      invulnerable: Tags.invulnerable?(entry[:preserved])
    }
  end

  defp follow(targets, %{x: x, y: y, z: z}) do
    targets
    |> Enum.map(fn {{px, py, pz}, aim} ->
      {(px - x) * (px - x) + (py - y) * (py - y) + (pz - z) * (pz - z), aim}
    end)
    |> Enum.filter(fn {distance, _} -> distance <= 64.0 end)
    |> Enum.min_by(&elem(&1, 0), fn -> {nil, nil} end)
    |> elem(1)
  end

  def handle_call({:create_item, epoch, stack, position}, from, state) do
    item_request(epoch, from, state, fn ->
      Store.create(state.entities.store, state.key, stack, position)
    end)
  end

  def handle_call({:replace_item, epoch, id, revision, stack}, from, state),
    do:
      item_request(epoch, from, state, fn ->
        Store.replace(state.entities.store, epoch, id, revision, stack)
      end)

  def handle_call({:remove_item, epoch, id, revision}, from, state),
    do:
      item_request(epoch, from, state, fn ->
        Store.remove(state.entities.store, epoch, id, revision)
      end)

  def handle_call({:menu, epoch, viewer, position, grant}, _from, state)
      when is_pid(viewer) do
    with :pass <- Uses.lectern_button(state, epoch, position, grant),
         :pass <- Uses.shear_use(state, epoch, viewer, position, grant),
         :pass <- Uses.bottle_use(state, epoch, viewer, position, grant),
         :pass <- Uses.campfire_use(state, epoch, viewer, position, grant),
         :pass <- Uses.candle_use(state, epoch, viewer, position, grant),
         :pass <- Uses.holder_use(state, epoch, viewer, position, grant),
         :pass <- Uses.vault_use(state, epoch, position, grant),
         :pass <- Signs.use(state, epoch, position, grant),
         :pass <- CommandBlocks.use(state, epoch, position, grant),
         :pass <- BuilderBlocks.use(state, epoch, position, grant),
         :pass <- Uses.harvest_use(state, epoch, viewer, position, grant),
         :pass <- Uses.bell_use(state, epoch, viewer, position, grant),
         :pass <- Hands.hand_use(state, epoch, viewer, position, grant),
         :pass <- Uses.redstone_use(state, epoch, viewer, position, grant),
         :pass <- Leashes.fence_use(state, epoch, position, grant) do
      {decision, state} = Menus.menu_request(state, epoch, viewer, position, grant)
      {:reply, decision, state}
    else
      {:used, state} -> {:reply, :used, state}
      # `SUCCESS_SERVER`: the server swings the player's arm.
      {:swing, state} -> {:reply, :swing, state}
      {:sheared, state} -> {:reply, :sheared, state}
      {:food, state} -> {:reply, :food, state}
      # An item holder took one of the held stack (VMC-032c6a).
      {{:consumed, _} = consumed, state} -> {:reply, consumed, state}
      # A vault took so many of it, or none (VMC-034v).
      {{:key, _} = key, state} -> {:reply, key, state}
      # A hand fed, washed or took something (VMC-005e).
      {{:hand_use, _} = use, state} -> {:reply, use, state}
      # Lit redstone ore still has blocks placed against it.
      {:passed, state} -> {:reply, :pass, state}
      # A sign was written on, dyed or clicked (VMC-051a).
      {{:sign, _} = sign, state} -> {:reply, sign, state}
      # An operator opens a command block (VMC-053r2).
      {{:command_block, _} = shown, state} -> {:reply, shown, state}
      # A chiseled bookshelf gave a book; a shelf swapped the hand or the
      # hotbar (VMC-032c6b).
      {{:given, _} = given, state} -> {:reply, given, state}
      {{:hand, _} = hand, state} -> {:reply, hand, state}
      {{:hotbar, _} = hotbar, state} -> {:reply, hotbar, state}
    end
  end

  # A click in a container menu (VMC-077i3), from the player's group: applied
  # to the container and `inventory` at once; an earned furnace output spawns
  # its orbs. The clicking view has seen the new revision; other viewers learn
  # of it. `{:ok, inventory, entry, learned}` or `{:error, reason}`.
  def handle_call({:container_click, epoch, viewer, ref, position, actor, click}, _from, state) do
    now = System.monotonic_time(:millisecond)
    block = if valid_block_query?([position], :any), do: Blocks.get(state.blocks, position)
    menu = Valimc.Menus.MenuAccess.menu(block)

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- in_region?(state, position) or {:error, :wrong_region},
         nil <- write_busy(state),
         true <- menu in Valimc.Menus.MenuAccess.containers() or {:error, :missing_container},
         :ok <- Valimc.Menus.MenuAccess.authorize_action(menu, block, position, actor, now),
         {:ok, containers, inventory, orbs, learned, drops} <-
           ContainerClicks.apply(
             state.containers,
             position,
             click.inventory,
             click,
             actor.position
           ) do
      state = %{state | containers: containers}
      state = if orbs == [], do: state, else: adopt_drops(state, orbs)
      entry = state.containers.entries[position]

      viewers =
        ContainerViewers.observed(state.container_viewers, viewer, ref, entry.revision)

      state = Rules.notify_container_changed(%{state | container_viewers: viewers}, position)
      entry = Map.put(entry, :generation, Map.get(state.cooking_progress, position, 0))
      {:reply, {:ok, inventory, entry, learned, drops}, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:heart_struck, _epoch, position, uuid}, _from, state) do
    Valimc.World.Hearts.blame(position, uuid)
    {:reply, :ok, state}
  end

  # A survival player breaks the block at `position` it mined (VMC-077i3,
  # VMC-029e): each cell of `writes` is still its expected block and becomes
  # the new one (a container's contents spill), and the drops and orbs
  # `records` are adopted, in one plain call from its group. `breaker` is the
  # player's uuid and tool, whom a hive's bees turn on.
  def handle_call({:mine_block, epoch, position, writes, records, breaker}, _from, state) do
    expected = Map.new(writes, fn {cell, {block, _}} -> {cell, block} end)
    cells = Map.keys(writes)

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <-
           (valid_block_query?(cells, :any) and Enum.all?(cells, &in_region?(state, &1))) or
             {:error, :wrong_region},
         nil <- write_busy(state),
         true <- Blocks.get_many(state.blocks, cells) == expected or {:error, :stale_block},
         # Breaking a chest drops its contents, which unpacks loot with no
         # player (luck 0), as `Containers.dropContents` does.
         state = unpack_to_break(state, position, expected[position]),
         {:ok, batch} <-
           BlockBatch.prepare(Map.new(writes, fn {cell, {_, new}} -> {cell, new} end)),
         {:ok, plan} <-
           block_container_metadata(
             %{expected: expected, batch: batch, items: state.entities.store},
             state.containers,
             state.key
           ),
         {:ok, proposal} <- Rules.block_proposal(state, batch, Map.get(plan, :removed, [])) do
      # A shulker box drops with its contents from its entry's retirement.
      # A named container's own item carries its name (VMC-032c5), a banner's
      # its patterns (VMC-005d).
      removed = Map.get(plan, :removed, []) ++ BlockData.kept(state, cells)
      block = expected[position]
      hive = Hives.standing(state, position, block)
      state = publish_spilling(state, batch, proposal, plan, true)
      records = ContainerSpills.loot(records, removed, Breaking.keeps_bees?(breaker.tool))
      state = adopt_drops(state, records)
      {:reply, :ok, Hives.mined(state, position, block, hive, breaker)}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # A player's item interactions (VMC-077i3) are plain calls from its group:
  # a drop adopts its records (after a running plan, whose result replaces the
  # store), a pickup takes what fits `inventory` of an item the player touches,
  # an XP pickup one unit of an orb. Each change is in the section's next frame.
  def handle_call({:drop_items, epoch, records}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      planning?(state) ->
        entities = %{state.entities | dropped: state.entities.dropped ++ records}
        {:reply, :ok, %{state | entities: entities}}

      true ->
        {:reply, :ok, adopt_drops(state, records)}
    end
  end

  def handle_call({:add_entities, epoch, records}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state) do
      {:reply, :ok, state |> adopt_drops(records) |> show_riders(records)}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
    end
  end

  # Crystal placement and the hosted player's item use share this group frame.
  def handle_call({:place_crystal, epoch, {x, y, z} = position, player_boxes}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <-
           valid_block_query?([position, {x, y + 1, z}], :any) or {:error, :invalid_block_query},
         true <- in_region?(state, position) or {:error, :wrong_region},
         nil <- write_busy(state),
         {:ok, point} <-
           Valimc.Entity.EndCrystal.placement(position, &read_block(state, &1), player_boxes),
         {:ok, body} <- Body.new("minecraft:end_crystal"),
         body = put_in(body.data.bottom, false),
         record = Store.body_record(body, :crypto.strong_rand_bytes(16), point),
         {:ok, store, _} <- Store.create_record(state.entities.store, state.key, record) do
      state = put_entities(state, store)

      state =
        if state.arena,
          do: Valimc.World.Dragon.Ritual.try_respawn(state, Arena.arena_ops()),
          else: sibling_effect(state, {0, 0}, :arena_try_respawn)

      {:reply, :ok, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:place_vehicle, epoch, %{x: x, z: z} = record, players}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- in_region?(state, {floor(x), 0, floor(z)}) or {:error, :wrong_region},
         nil <- write_busy(state),
         {:ok, state} <- Vehicles.place(%{state | player_bodies: players}, record) do
      {:reply, :ok, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # An armour stand (VMC-051c2, `Section.Stands.place/3`).
  def handle_call({:place_stand, epoch, %{cell: cell} = request, players}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- in_region?(state, cell) or {:error, :wrong_region},
         nil <- write_busy(state),
         {:ok, state} <- Stands.place(state, request, players) do
      {:reply, :ok, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # A painting or an item frame (VMC-051c1, `Section.Hangings.place/2`).
  def handle_call({:hang, epoch, %{cell: cell} = request}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- in_region?(state, cell) or {:error, :wrong_region},
         nil <- write_busy(state),
         {placed, state} when placed in [:ok, :consumed] <- Hangings.place(state, request) do
      {:reply, placed, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # A cushion (VMC-034r, `Section.Hangings.lay/2`).
  def handle_call({:lay_cushion, epoch, %{cell: cell} = request}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- in_region?(state, cell) or {:error, :wrong_region},
         nil <- write_busy(state),
         {:ok, state} <- Hangings.lay(state, request) do
      {:reply, :ok, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # A player's use of an item frame.
  def handle_call({:use_frame, epoch, uuid, item}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state) do
      {reply, state} = Hangings.use(state, uuid, item)
      {:reply, reply, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # What the pick button gives of an object whose data says (VMC-051c1).
  def handle_call({:picked_entity, epoch, uuid}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         {:ok, {_, id, _}} <- Store.find(state.entities.store, uuid),
         %{body: %Body{type: type} = body} <- state.entities.store.entries[id],
         true <- Valimc.Entity.Attached.attached?(type) do
      {:reply, {:ok, Valimc.Entity.Attached.pick(body)}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :no_pick}, state}
    end
  end

  # A player's attack or use of an interaction (VMC-051c3). It is remembered
  # with the entity, in no log of its own.
  def handle_call({:touch_entity, epoch, uuid, how, player}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         store = state.entities.store,
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{body: %Body{type: "minecraft:interaction"} = body} <- store.entries[id] do
      body = Display.touched(body, how, player, Valimc.World.GameTick.current())
      state = change_group_entry(state, state.key, store, id, {:body, body, []})
      {:reply, {:ok, body.data.response}, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :no_entity}, state}
    end
  end

  # A player and a vehicle of this section (VMC-046a2, `Section.Riding`).
  def handle_call({:ride, epoch, uuid, action}, _from, state) do
    if epoch == state.epoch do
      {reply, state} = Riding.handle(state, uuid, action)
      {:reply, reply, state}
    else
      {:reply, :gone, state}
    end
  end

  def handle_call({:cargo, epoch, uuid, action}, _from, state) do
    if epoch == state.epoch do
      {reply, state} = Cargo.handle(state, uuid, action)
      {:reply, reply, state}
    else
      {:reply, :gone, state}
    end
  end

  def handle_call({:take_item, epoch, actor, uuid, inventory}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {epoch, id, revision}} <- Store.find(store, uuid),
         %{kind: :item, stack: stack} = entry <- store.entries[id],
         true <- Valimc.Entity.ItemPickup.eligible?(actor, entry) or {:error, :not_eligible},
         {:ok, inventory, remainder, _} <- Inventory.pickup_stack(inventory, stack),
         true <- remainder != stack or {:error, :inventory_full},
         {:ok, items} <- take(store, epoch, id, revision, remainder) do
      taken = stack.count - if(remainder, do: remainder.count, else: 0)

      # Before the item leaves the views: who sees it gone has the pickup.
      if remainder == nil,
        do:
          Valimc.World.publish(
            route_key(state),
            {:item_pickup, epoch, id, actor.entity_id, taken}
          )

      # What a mob threw to the player (`onItemPickup`).
      with %{motion: %{thrower: <<_::128>> = thrower}} <- entry,
           {:ok, {_, thrower, _}} <- Store.find(store, thrower),
           %{kind: :mob} = mob <- store.entries[thrower],
           do:
             Advancements.trigger(actor.uuid, :thrown_item_picked_up_by_player, %{
               item: stack,
               entity: Advancements.Events.mob(mob, state.dimension)
             })

      state = publish_item_views(%{state | entities: %{state.entities | store: items}})
      # Vanilla counts the whole stack touched, however much of it fitted.
      {:reply, {:ok, inventory, {stack.item_id, stack.count}}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      _ -> {:reply, {:error, :pickup_not_available}, state}
    end
  end

  # `AbstractArrow.playerTouch` (VMC-037o): a stuck arrow whose shake is
  # over goes to the player that touches it as its pickup rule allows, with
  # the pickup animation.
  def handle_call({:take_arrow, epoch, actor, uuid, inventory}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {epoch, id, revision}} <- Store.find(store, uuid),
         %{body: %Body{} = body} <- store.entries[id],
         true <- takeable?(body, actor),
         {:ok, inventory} <- Valimc.Player.Projectiles.try_pickup(body, inventory),
         {:ok, store} <- Store.remove(store, epoch, id, revision) do
      Valimc.World.publish(route_key(state), {:item_pickup, epoch, id, actor.entity_id, 1})
      state = put_entities(state, store)
      {:reply, {:ok, inventory}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      _ -> {:reply, {:error, :pickup_not_available}, state}
    end
  end

  # A parrot goes onto its owner's shoulder and comes back (VMC-043h,
  # `Valimc.Player.Shoulders`).
  def handle_call({:take_parrot, epoch, actor, uuid}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {epoch, id, revision}} <- Store.find(store, uuid),
         %{native: ref, body: %{type: "minecraft:parrot", alive: true}} = entry when ref != nil <-
           store.entries[id],
         %{data: %{tame: true, owner: ^actor}} = record <- Store.record(entry),
         {:ok, store} <- Store.remove(store, epoch, id, revision) do
      {:reply, {:ok, record}, put_entities(state, store)}
    else
      {:error, _} = error -> {:reply, error, state}
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      _ -> {:reply, {:error, :not_available}, state}
    end
  end

  def handle_call({:release_parrot, epoch, record}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, store, _} <- Store.create_record(state.entities.store, state.key, record) do
      {:reply, :ok, put_entities(state, store)}
    else
      {:error, _} = error -> {:reply, error, state}
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
    end
  end

  # A player's attack turns a fireball back (`ProjectileDeflection.AIM_DEFLECT`
  # by attack, VMC-037o): along the player's look, its acceleration reset.
  def handle_call({:deflect_projectile, epoch, uuid, look, owner}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{body: %Body{} = body} <- store.entries[id],
         true <- Projectile.projectile?(body.type),
         %Body{} = body <- Projectile.turned(body, look, owner) do
      {:reply, :ok, put_entities(state, Store.change_body(store, id, body))}
    else
      {:error, _} = error -> {:reply, error, state}
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      _ -> {:reply, {:error, :not_deflectable}, state}
    end
  end

  # `/kill` over this section's entities (VMC-043a): a mob starts dying, any
  # other entity is removed. A killed dragon completes its fight at once, as
  # `EnderDragon.kill` calls `setDragonKilled`: the exit portal and the egg,
  # without the death animation. The reply counts the entities killed.
  def handle_call({:kill_entities, epoch, uuids}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state) do
      {store, killed, dragons} =
        Enum.reduce(uuids, {state.entities.store, 0, []}, fn uuid, {store, killed, dragons} ->
          with {:ok, {_, id, _}} <- Store.find(store, uuid),
               dragon? = match?(%{body: %{type: "minecraft:ender_dragon"}}, store.entries[id]),
               {:ok, next} <- Store.kill(store, id) do
            dragons = if dragon?, do: [uuid | dragons], else: dragons
            {next, killed + 1, dragons}
          else
            _ -> {store, killed, dragons}
          end
        end)

      state =
        Enum.reduce(
          dragons,
          put_entities(state, store),
          &Arena.dragon_effect({%{uuid: &1}, nil, :dragon_killed}, &2)
        )

      {:reply, {:ok, killed}, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # Entities taken away without a death (`Entity.discard`, VMC-053r7).
  def handle_call({:discard_entities, epoch, uuids}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state) do
      {store, gone} =
        Enum.reduce(uuids, {state.entities.store, 0}, fn uuid, {store, gone} ->
          with {:ok, {_, id, _}} <- Store.find(store, uuid),
               %{revision: revision} <- store.entries[id],
               {:ok, next} <- Store.remove(store, store.epoch, id, revision),
               do: {next, gone + 1},
               else: (_ -> {store, gone})
        end)

      {:reply, {:ok, gone}, put_entities(state, store)}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # `/effect` over this section's mobs (VMC-037p): each mob's section
  # applies `{:add, id, rung}`, `{:remove, id}` or `{:clear}`. The reply
  # holds the uuids it changed.
  def handle_call({:effect_entities, epoch, uuids, action}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state) do
      {changed, state} =
        Enum.reduce(uuids, {[], state}, fn uuid, {changed, acc} ->
          with {:ok, {_, sid, _}} <- Store.find(acc.entities.store, uuid),
               {true, next} <- Shots.native_effect_result(acc, sid, action) do
            {[uuid | changed], next}
          else
            {false, next} -> {changed, next}
            _ -> {changed, acc}
          end
        end)

      {:reply, {:ok, changed}, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # A shield's block (VMC-044d5, `Region.blocked_by_item/4`), a sting that
  # took (`Region.hit_taken/2`) or a skull's kill (`Region.feed/3`) handed
  # back to the mob that struck, wherever in the group it is: its section
  # draws what it does.
  def handle_call({:hit_answer, epoch, uuid, answer}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         sid when sid != nil <- group_id(state, uuid),
         {push, state} <- Shots.native_effect_value(state, sid, answer) do
      {:reply, {:ok, push}, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :not_native}, state}
    end
  end

  # A hit on a body of this section (VMC-037n), as `hurt_entity/3`.
  def handle_call({:hurt_entity, epoch, uuid, hit}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state) do
      {reply, state} = hurt_entity(state, uuid, hit)
      {:reply, reply, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # A player's use of an item on a mob (VMC-043c): a bucket's catch, else
  # its section's (`kinds::interact`: the lead part, then its family's). Its
  # change (or the mob it becomes, a new entity), its events and drops
  # apply here; the reply tells the session how its hand changes.
  def handle_call({:interact_entity, epoch, uuid, request}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, revision}} <- Store.find(store, uuid),
         %{kind: :mob, native: ref, entity: e} = entry when ref != nil <-
           store.entries[id] || {:error, :missing_item} do
      at = {e.x, e.y, e.z}

      # Its type's spawn egg makes a baby (VMC-043f); a merchant trades
      # (VMC-044b2); a bucket takes a mob over its body as
      # its record holds it.
      result =
        with :pass <- Mobs.egg_interaction(state, entry, id, request),
             :pass <- Leashes.mob_use(state, id, entry, request),
             :pass <- Merchants.merchant_interact(state, entry, id, request),
             :pass <- bucket(entry, request),
             do: Mobs.native_interaction(entry, id, request)

      case result do
        {taken, reply, state} when taken in [:egg, :merchant] ->
          {:reply, reply, state}

        # Other mobs' leads (VMC-043n4).
        {:ok, %{hand: _} = reply, state} ->
          {:reply, {:ok, reply}, state}

        {:ok, next, outcome} ->
          before = Advancements.Events.mob(entry, state.dimension)

          now =
            case next do
              {:native, _, row, _} ->
                body = Valimc.Entity.NativeBody.merge(row, entry.body)
                Advancements.Events.mob(%{entry | body: body}, state.dimension)

              _ ->
                before
            end

          events = Map.get(outcome, :events, [])
          Advancements.Events.interacted(request.player, request.item, before, now, events)
          state = Mobs.interacted(state, id, revision, at, next, outcome)
          state = Leashes.free_knots(state, outcome.free)
          state = Riding.led(state, state.key, id)
          state = if outcome[:slain], do: slay(state, uuid, request), else: state
          {:reply, {:ok, Map.take(outcome, [:hand, :swing, :others, :ride, :open])}, state}

        other ->
          {:reply, other, state}
      end
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
      :pass -> {:reply, :pass, state}
      _ -> {:reply, {:error, :not_living}, state}
    end
  end

  # A merchant's trading, asked by its trading player's session (VMC-044b2,
  # `Region.merchant/3`): `:view`, `:stop`, `{:updated, valid}` and
  # `{:trade, index, player}`. A trade's level-up draws the next level's
  # offers; its orb drops at the merchant.
  def handle_call({:merchant, epoch, uuid, action}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{kind: :mob, native: ref, entity: e} when ref != nil <-
           store.entries[id] || {:error, :missing_item} do
      at = {e.x, e.y, e.z}

      case action do
        :view ->
          {result, state} = Merchants.merchant_act(state, ref, id, :view)
          box = Valimc.Entity.NativeBody.box(store.entries[id].body, at)
          {:reply, {:ok, Map.merge(result, %{position: at, box: box})}, state}

        {:trade, index, player} ->
          case Merchants.merchant_act(state, ref, id, {:trade, index, player}) do
            {%{} = traded, state} ->
              state = Merchants.traded_orb(state, at, traded.pop)

              {offers, state} =
                if traded.leveled,
                  do: Merchants.level_up_offers(state, ref, id, uuid, at, traded),
                  else: {traded.offers, state}

              {:reply, {:ok, %{traded | offers: offers}}, state}

            {{:error, reason}, state} ->
              {:reply, {:error, {:invalid, reason}}, state}
          end

        action when action == :stop or (is_tuple(action) and elem(action, 0) == :updated) ->
          {result, state} = Merchants.merchant_act(state, ref, id, action)
          {:reply, {:ok, result}, state}
      end
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :not_merchant}, state}
    end
  end

  # A player's use of a fence knot (VMC-043c3, `LeashFenceKnotEntity.interact`):
  # shears snip its leads; else the player's mobs move to it, or its mobs to
  # the player; its sound plays. `{:ok, %{hand, swing, others}}` or `:pass`.
  def handle_call({:interact_knot, epoch, uuid, request}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{body: %Body{type: @knot}, entity: e} <- store.entries[id] || {:error, :missing_item} do
      pos = {floor(e.x), floor(e.y), floor(e.z)}
      mobs = Leashes.leash_mobs(state)
      knot = Valimc.Entity.Leashes.knot_holder(pos, id)

      snipped =
        if Valimc.Entity.Leashes.tool(request.item) == :shears,
          do: Valimc.Entity.Leashes.snip(mobs, pos, {knot.x, knot.y + 0.25, knot.z}),
          else: []

      cond do
        not Leashes.leash_ready?(state, snipped) ->
          {:reply, :pass, state}

        snipped != [] ->
          state = Leashes.cut(state, snipped)
          state = Leashes.free_knots(state, [pos])
          Valimc.World.Sounds.play(pos, "minecraft:item.shears.snip", :player)
          {:reply, {:ok, %{hand: {:wear, 1}, swing: false, others: nil}}, state}

        true ->
          case Valimc.Entity.Leashes.knot(Leashes.willing(state, mobs), {pos, id}, request) do
            [] ->
              {:reply, :pass, state}

            moved ->
              if Leashes.leash_ready?(state, moved) do
                state =
                  state
                  |> Leashes.releash(moved)
                  |> Leashes.knot_sound(pos, "minecraft:item.lead.tied")

                {:reply, {:ok, %{hand: :keep, swing: false, others: nil}},
                 Leashes.free_knots(state, [pos])}
              else
                {:reply, :pass, state}
              end
          end
      end
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :not_knot}, state}
    end
  end

  # A player's use of a boat as far as leads go (VMC-097b): `{:ok, %{hand,
  # swing, others}}`, or `:pass` where it may get in.
  def handle_call({:interact_boat, epoch, uuid, request}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{body: %Body{data: %{paddles: _}}} = entry <- store.entries[id] do
      case BoatLeads.use(state, id, entry, request) do
        {:ok, reply, state} -> {:reply, {:ok, reply}, state}
        :pass -> {:reply, :pass, state}
      end
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :not_boat}, state}
    end
  end

  # A name tag on a living body (VMC-042a): named and persistent.
  def handle_call({:name_entity, epoch, uuid, name}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{kind: :mob, body: body} = entry <- store.entries[id] || {:error, :missing_item},
         true <- Valimc.Entity.Body.alive?(body) or {:error, :not_alive} do
      if Store.native_entry?(entry) do
        case Native.mob_section_name(entry.native, id, name) do
          {:ok, {_, events, {position, row}}} ->
            {:reply, :ok,
             put_entities(state, Store.native_change(store, id, position, row, events))}

          {:error, _} ->
            {:reply, {:error, :missing_item}, state}
        end
      else
        {:reply, :ok,
         put_entities(state, Store.change_body(store, id, Valimc.Entity.Body.name(body, name)))}
      end
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :not_living}, state}
    end
  end

  def handle_call({:ticks_chunk, epoch, {cx, cz} = chunk}, _from, state) do
    if epoch == state.epoch do
      corner = {cx * 16, 0, cz * 16}
      here = not absent_positions?(state, [corner])
      {:reply, {:ok, here and Tickets.simulated?(state.tickets, chunk)}, state}
    else
      {:reply, Error.retry(:stale_owner), state}
    end
  end

  # What a predicate asks of a place (VMC-053r4b).
  def handle_call({:place, epoch, cell}, _from, state) do
    if epoch == state.epoch,
      do: {:reply, {:ok, place(state, cell)}, state},
      else: {:reply, Error.retry(:stale_owner), state}
  end

  def handle_call({:entity_data, epoch, uuids}, _from, state) do
    if epoch == state.epoch,
      do: {:reply, {:ok, EntityData.read_all(state.entities.store, uuids)}, state},
      else: {:reply, Error.retry(:stale_owner), state}
  end

  def handle_call({:lightning, epoch, uuid}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         {:ok, {_, id, _}} <- Store.find(state.entities.store, uuid),
         %{body: %Body{data: %{fires: fires, struck: struck}}} <- state.entities.store.entries[id] do
      {:reply, {:ok, {fires, struck}}, state}
    else
      {:retry, _} = busy -> {:reply, busy, state}
      _ -> {:reply, :gone, state}
    end
  end

  def handle_call({:put_entity_data, epoch, uuid, old, fields}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         {:ok, store, position} <- EntityData.load(store, id, old, fields) do
      {:reply, {:ok, position}, put_entities(state, store)}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:tag_entities, epoch, uuids, action}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state) do
      {store, changed} =
        Enum.reduce(uuids, {state.entities.store, []}, fn uuid, {store, changed} ->
          with {:ok, {_, id, _}} <- Store.find(store, uuid),
               {:ok, store} <- EntityData.tag(store, id, action) do
            {store, [uuid | changed]}
          else
            _ -> {store, changed}
          end
        end)

      {:reply, {:ok, changed}, if(changed == [], do: state, else: put_entities(state, store))}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
    end
  end

  # A command on the slots of a block or an entity (VMC-053q5).
  def handle_call({:slots, epoch, target, operation}, _from, state) do
    there =
      case target do
        {:block, position} -> block_data_call(state, epoch, [position])
        _ when epoch == state.epoch -> :ok
        _ -> Error.retry(:stale_owner)
      end

    with :ok <- there, nil <- write_busy(state) do
      {reply, state} = Slots.run(state, target, operation)
      {:reply, reply, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      error -> {:reply, error, state}
    end
  end

  # The slot's item as `fun` changes it (VMC-053q4), read and written at once.
  def handle_call({:change_entity_slot, epoch, uuid, slot, fun}, _from, state) do
    with {:ok, _, id, entry} <- living_mob(state, epoch, uuid),
         {:ok, stack, reply} <- fun.(NativeBody.equipment(entry.body)[slot]),
         {:ok, state} <- Slots.equip(state, id, slot, stack) do
      {:reply, {:ok, reply}, state}
    else
      :refused -> {:reply, {:error, :not_alive}, state}
      error -> {:reply, error, state}
    end
  end

  # `/attribute` on a mob (VMC-053q6, `OwnAttributes.run/5`).
  def handle_call({:attribute, epoch, uuid, name, op}, _from, state) do
    with {:ok, _store, id, entry} <- living_mob(state, epoch, uuid),
         {:changed, patch} <- Valimc.Entity.Mob.attribute(Store.record(entry), name, op) do
      {:reply, {:ok, nil}, patch_mob(state, id, patch)}
    else
      answer -> {:reply, answer, state}
    end
  end

  # `/waypoint modify` on a mob (VMC-097g).
  def handle_call({:waypoint_icon, epoch, uuid, change}, _from, state) do
    case living_mob(state, epoch, uuid) do
      {:ok, _store, id, entry} ->
        {:reply, {:ok, nil}, patch_mob(state, id, Waypoints.patch(entry.body, change))}

      error ->
        {:reply, error, state}
    end
  end

  # What a mob's loot tables read of it (VMC-053q5: `/loot … kill`).
  def handle_call({:loot_properties, epoch, uuid}, _from, state) do
    with {:ok, store, id, _entry} <- living_mob(state, epoch, uuid) do
      entry = store.entries[id]

      {:reply,
       {:ok,
        if(Store.native_entry?(entry),
          do: Native.mob_section_properties(entry.native, id),
          else: []
        )}, state}
    else
      error -> {:reply, error, state}
    end
  end

  # An event of a living body its trackers see (VMC-053q4: `/swing`).
  def handle_call({:entity_event, epoch, uuid, event}, _from, state) do
    with {:ok, store, id, entry} <- living_mob(state, epoch, uuid) do
      {:reply, :ok, put_entities(state, Store.change_body(store, id, entry.body, [event]))}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:let_go, epoch, uuid, position, center}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state) do
      {:reply, :ok, Leashes.let_go(state, uuid, position, center)}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # A teleported entity (VMC-043a): it moves here, to a sibling section in
  # the same group commit, or to another group by the durable handoff.
  def handle_call({:move_entity, epoch, uuid, position, rotation, kept}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, revision}} <- Store.find(store, uuid),
         %{kind: kind, entity: %{x: x, y: y, z: z}} = store.entries[id],
         # Turned in place (`/rotate`): an item or an orb faces nowhere.
         false <- position == nil and kind in [:item, :orb] and :faceless,
         position = position || {x, y, z},
         true <- Store.valid_position?(position) or {:error, :invalid_item_position} do
      {reply, state} =
        Plans.teleport(state, Store.teleport_step(store, id, revision, position, rotation, kept))

      {:reply, reply, state}
    else
      :faceless -> {:reply, :ok, state}
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:take_orb, epoch, actor, uuid, value}, _from, state) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{kind: :orb, value: ^value, entity: %{x: x, y: y, z: z}} <- store.entries[id],
         true <- ExperienceOrbs.contact?(actor.box, {x, y, z}) or {:error, :not_eligible},
         {:ok, items, id} <- Store.take_orb(store, uuid, value) do
      Valimc.World.publish(
        route_key(state),
        {:experience_pickup, state.epoch, id, actor.entity_id}
      )

      state = publish_item_views(%{state | entities: %{state.entities | store: items}})
      {:reply, :ok, state}
    else
      {:error, _} = error -> {:reply, error, state}
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      _ -> {:reply, {:error, :pickup_not_available}, state}
    end
  end

  def handle_call({:merge_items, epoch, pairs, deadline}, from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not state.entities.persistent ->
        {:reply, {:error, :transfer_storage_disabled}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      not is_integer(deadline) or System.monotonic_time(:millisecond) >= deadline ->
        {:reply, {:error, :expired_item_step}, state}

      true ->
        Plans.plan_item_change(:item_merge, {pairs, deadline}, from, state)
    end
  end

  def handle_call({:advance_items, epoch, steps, deadline}, from, state) do
    item_request(epoch, from, state, fn ->
      if is_integer(deadline) and System.monotonic_time(:millisecond) < deadline,
        do: Store.advance(state.entities.store, state.key, epoch, steps),
        else: {:error, :expired_item_step}
    end)
  end

  def handle_call({:publish_item_motion, epoch, steps, deadline}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      not is_integer(deadline) or System.monotonic_time(:millisecond) >= deadline ->
        {:reply, {:error, :expired_item_step}, state}

      true ->
        case Store.advance(state.entities.store, state.key, epoch, steps) do
          {:ok, items, handles} ->
            handles =
              Enum.map(handles, fn {epoch, id, revision} -> {self(), epoch, id, revision} end)

            if items == state.entities.store do
              {:reply, {:ok, handles}, state}
            else
              state = publish_item_views(%{state | entities: %{state.entities | store: items}})
              {:reply, {:ok, handles}, state}
            end

          error ->
            {:reply, error, state}
        end
    end
  end

  def handle_call({:handoff_items, epoch, destination, steps, deadline}, from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not state.entities.persistent ->
        {:reply, {:error, :transfer_storage_disabled}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      state.entities.store.ledger.outgoing != nil ->
        {:reply, {:error, :item_handoff_busy}, state}

      not is_integer(deadline) or System.monotonic_time(:millisecond) >= deadline ->
        {:reply, {:error, :expired_item_step}, state}

      true ->
        Plans.plan_item_change(:item_handoff_out, {destination, steps, deadline}, from, state)
    end
  end

  def handle_call({:entity_handoff, epoch, transfer}, from, state) do
    cond do
      epoch != state.epoch -> {:reply, Error.retry(:stale_owner), state}
      not state.entities.persistent -> {:reply, {:error, :transfer_storage_disabled}, state}
      busy = write_busy(state) -> {:reply, {:error, busy}, state}
      true -> Plans.plan_item_change(:item_handoff_in, transfer, from, state)
    end
  end

  def handle_call({:find_item, epoch, uuid}, _from, state) do
    result =
      if epoch == state.epoch,
        do: Store.find(state.entities.store, uuid),
        else: Error.retry(:stale_owner)

    reply =
      case result do
        {:ok, {epoch, id, revision}} -> {:ok, {self(), epoch, id, revision}}
        error -> error
      end

    {:reply, reply, state}
  end

  def handle_call({:chunk, key} = message, from, state) do
    cond do
      Grid.region_key(key) != state.key ->
        {:reply, {:error, :wrong_region}, state}

      RegionGeneration.absent?(state.generation, key) ->
        RegionGeneration.defer(state, key, message, from)

      true ->
        serve_chunk(%{state | served: MapSet.put(state.served, key)}, key, from)
    end
  end

  # Readers of published snapshots await generation instead of polling
  # (VMC-077e): the reply comes once every chunk of `chunks` is installed.
  def handle_call({:await_chunks, chunks} = message, from, state) do
    cond do
      Enum.any?(chunks, &(Grid.region_key(&1) != state.key)) ->
        {:reply, {:error, :wrong_region}, state}

      chunk = Enum.find(chunks, &RegionGeneration.absent?(state.generation, &1)) ->
        RegionGeneration.defer(RegionGeneration.urgent(state, chunks), chunk, message, from)

      true ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:observe_blocks, epoch, positions, expected_revision}, _from, state) do
    result =
      cond do
        not valid_block_query?(positions, expected_revision) ->
          {:error, :invalid_block_query}

        epoch != state.epoch ->
          Error.retry(:stale_owner)

        not fence_current?(state, expected_revision) ->
          {:error, :stale_revision}

        Enum.any?(positions, fn {x, _, z} ->
          Grid.region_key(Grid.chunk_key(x, z)) != state.key
        end) ->
          {:error, :wrong_region}

        absent_positions?(state, positions) ->
          Error.retry(:chunk_generating)

        true ->
          {:ok,
           %{
             owner: {self(), state.epoch},
             region: state.key,
             revision: state.revision,
             # The sections read: edits elsewhere in the region do not stale it.
             fence: fence(state, positions),
             blocks: Map.new(positions, &{&1, Blocks.get(state.blocks, &1)})
           }}
      end

    if result == Error.retry(:chunk_generating),
      do: {:reply, result, want_positions(state, positions)},
      else: {:reply, result, state}
  end

  # `/fillbiome` (VMC-053j4): the biome change applies at once and its column
  # images join the next frame like generated ones; viewers get `chunks_biomes`.
  def handle_call({:fill_biomes, epoch, chunks, box, biome, filter}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      Enum.any?(chunks, fn chunk -> Grid.region_key(chunk) != state.key end) ->
        {:reply, {:error, :wrong_region}, state}

      absent_positions?(state, for({cx, cz} <- chunks, do: {cx * 16, 0, cz * 16})) ->
        {:reply, Error.retry(:chunk_generating), state}

      true ->
        case Blocks.fill_biomes(state.blocks, chunks, box, biome, filter) do
          {:ok, {count, []}} ->
            {:reply, {:ok, count}, state}

          {:ok, {count, images}} ->
            columns = Map.new(images, fn {cx, cz, image} -> {{cx, cz}, image} end)
            state = %{state | storage: RegionStorage.columns(state.storage, columns)}
            changed = Map.keys(columns)
            biomes = Map.new(changed, &{&1, Blocks.encode_biomes(state.blocks, &1)})

            # Readers see the new biomes (rain) before clients do.
            state = Rules.publish_block_snapshots(state, changed)

            for {chunk, {:ok, bytes}} <- biomes,
                do: Valimc.World.publish(route_key(state), {:chunks_biomes, [{chunk, bytes}]})

            {:reply, {:ok, count}, Rules.light_changed(state, changed)}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  # `/place` (VMC-053): the column images of chunks of this region (`nil`
  # for the flat base profile), at the current revision; a chunk still
  # generating is not loaded.
  def handle_call({:column_images, epoch, chunks}, _from, state) do
    result =
      cond do
        epoch != state.epoch ->
          Error.retry(:stale_owner)

        Enum.any?(chunks, fn {cx, cz} -> Grid.region_key({cx, cz}) != state.key end) ->
          {:error, :wrong_region}

        absent_positions?(state, for({cx, cz} <- chunks, do: {cx * 16, 0, cz * 16})) ->
          Error.retry(:chunk_generating)

        true ->
          images =
            Map.new(chunks, fn chunk ->
              case Blocks.column_image(state.blocks, chunk) do
                {:ok, image} when is_binary(image) -> {chunk, image}
                _ -> {chunk, nil}
              end
            end)

          {:ok, %{revision: state.revision, images: images}}
      end

    {:reply, result, state}
  end

  def handle_call({:light_image, epoch, chunk}, _from, %{epoch: epoch} = state),
    do: {:reply, Blocks.light_image(state.blocks, chunk), state}

  def handle_call({:destroy_block, epoch, revision, position, deadline}, from, state) do
    now = System.monotonic_time(:millisecond)

    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not fence_current?(state, revision) ->
        {:reply, {:error, :stale_revision}, state}

      not (is_integer(deadline) and now < deadline and
               deadline <= now + Valimc.Txn.Permits.window(250)) ->
        {:reply, {:error, :expired_destruction}, state}

      absent_positions?(state, [position]) ->
        {:reply, Error.retry(:chunk_generating), want_positions(state, [position])}

      true ->
        remove_block(state, position, from)
    end
  end

  def handle_call({:block_entity, epoch, position}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not valid_block_query?([position], :any) or not in_region?(state, position) ->
        {:reply, {:error, :invalid_block_query}, state}

      true ->
        entry =
          BlockEntities.live(state.block_entities, position, Blocks.get(state.blocks, position))

        {:reply, {:ok, entry && Map.take(entry, [:type, :nbt])}, state}
    end
  end

  # `/save-all flush`, tools and tests: everything adopted is durable and in
  # the checkpoint file when this returns.
  def handle_call(:flush, _from, state) do
    state = save_now(state)
    {:reply, :ok, state}
  end

  # Gateway exits (VMC-026b4) and what `/place` and growth wrote: containers
  # become owned, the other compounds join the preserved set.
  # The item a pick of the block at `position` gives (VMC-005d).
  def handle_call({:picked_block, epoch, position, data}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not valid_block_query?([position], :any) or not in_region?(state, position) or
          absent_positions?(state, [position]) ->
        {:reply, {:error, :invalid_block_query}, state}

      true ->
        {:reply, {:ok, BlockData.picked(state, position, data)}, state}
    end
  end

  # `/data` of a block (VMC-053q1): its whole compound, read and loaded.
  def handle_call({:block_data, epoch, positions}, _from, state) do
    case block_data_call(state, epoch, positions) do
      :ok ->
        data =
          for position <- positions,
              tag = BlockData.whole(state, position),
              tag != nil,
              into: %{},
              do: {position, tag}

        {:reply, {:ok, data}, state}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:put_block_data, epoch, position, compound}, _from, state) do
    with :ok <- block_data_call(state, epoch, [position]),
         nil <- write_busy(state),
         {:ok, state} <- BlockData.replace(state, position, compound) do
      {:reply, :ok, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:put_block_entities, epoch, entries}, _from, state) do
    positions = Map.keys(entries)

    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not valid_block_query?(positions, :any) or not Enum.all?(positions, &in_region?(state, &1)) ->
        {:reply, {:error, :invalid_block_query}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      true ->
        case BlockEntities.put(state.block_entities, entries, &Blocks.get(state.blocks, &1)) do
          {:ok, entities, _stored} ->
            # The compound replaces what its block began with.
            containers = Map.update!(state.containers, :entries, &Map.drop(&1, positions))
            state = %{state | containers: containers, block_entities: entities}
            {:reply, {:ok, :applied}, adopt_containers(state, positions)}

          error ->
            {:reply, error, state}
        end
    end
  end

  # A spawn egg on a spawner (VMC-043f): its compound names the new mob, and
  # the players who see it get its update tag.
  def handle_call({:set_spawner, epoch, position, mob, tags}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- valid_block_query?([position], :any) or {:error, :invalid_block_query},
         true <- in_region?(state, position) or {:error, :wrong_region},
         nil <- write_busy(state),
         {:ok, state} <- Uses.set_spawner(state, position, mob, tags) do
      {:reply, :ok, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # A brush on a suspicious block (VMC-034t).
  def handle_call({:brush, epoch, position, face, luck}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- valid_block_query?([position], :any) or {:error, :invalid_block_query},
         true <- in_region?(state, position) or {:error, :wrong_region},
         nil <- write_busy(state) do
      {brushed, state} = Brushing.brush(state, position, face, luck)
      {:reply, brushed, state}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:set_beacon, epoch, position, primary, secondary}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- valid_block_query?([position], :any) or {:error, :invalid_block_query},
         true <- in_region?(state, position) or {:error, :wrong_region},
         {:ok, state} <- Beacons.choose(state, position, primary, secondary) do
      {:reply, :ok, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:block_entity_update, epoch, position}, _from, state) do
    cond do
      epoch != state.epoch -> {:reply, Error.retry(:stale_owner), state}
      not valid_block_query?([position], :any) -> {:reply, {:error, :invalid_block_query}, state}
      true -> {:reply, {:ok, Rules.preserved_update(state, position)}, state}
    end
  end

  def handle_call({:correct_blocks, epoch, positions, connection}, from, state) do
    if is_pid(connection) and valid_block_query?(positions, :any) and length(positions) <= 2 do
      case handle_call({:observe_blocks, epoch, positions, :any}, from, state) do
        {:reply, {:ok, observed}, state} ->
          for {position, block} <- observed.blocks,
              do: Valimc.Player.PlayerList.deliver(connection, {:block, position, block})

          {:reply, :ok, state}

        error ->
          error
      end
    else
      {:reply, {:error, :invalid_block_query}, state}
    end
  end

  def handle_call({:set_blocks, epoch, revision, %BlockBatch{} = batch}, from, state),
    do: handle_call({:set_blocks, epoch, revision, batch, MapSet.new()}, from, state)

  def handle_call({:set_blocks, epoch, revision, %BlockBatch{} = batch, entities}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      batch.region != state.key ->
        {:reply, {:error, :wrong_region}, state}

      not fence_current?(state, revision) ->
        {:reply, {:error, :stale_revision}, state}

      true ->
        case Rules.block_proposal(state, batch, [], entities) do
          {:ok, proposal} ->
            next = Rules.publish_blocks(state, batch, proposal)
            {:reply, {:ok, next.revision}, next}

          error ->
            {:reply, error, state}
        end
    end
  end

  # ---- box edits (VMC-077o) ----
  #
  # `/setblock`, `/fill`, `/clone` and `/place` read boxes (`:read_box`, never
  # generating an absent chunk: that is an unloaded position) and commit their
  # edits in every owner they touch all or nothing (`Valimc.World.BoxEdit`):
  # each owner first checks that the cells it was planned on still hold the
  # states read, that it can commit the edits (and block entity records), and
  # locks the cells (`Txn.Permits` `:box_edit`); the commit follows once every
  # owner prepared, and an abort releases the lock.
  def handle_call({:read_box, epoch, min, max}, _from, state) do
    cond do
      epoch != state.epoch -> {:reply, Error.retry(:stale_owner), state}
      not box_in_region?(state, min, max) -> {:reply, {:error, :wrong_region}, state}
      box_absent?(state, min, max) -> {:reply, Error.retry(:chunk_generating), state}
      true -> {:reply, Blocks.read_box(state.blocks, min, max), state}
    end
  end

  # What an explosion finds in its block entities (VMC-095): each position's
  # container entry, its loot rolled, `%{moved: state}` for a block a piston
  # moves (VMC-097d), or `%{}`; without those whose blocks stay
  # (`BlockEntities.protected?/3`).
  def handle_call({:gust, epoch, positions}, _from, state) do
    cond do
      epoch != state.epoch -> {:reply, Error.retry(:stale_owner), state}
      not Enum.all?(positions, &owns?(state, &1)) -> {:reply, {:error, :wrong_region}, state}
      busy = write_busy(state) -> {:reply, {:error, busy}, state}
      true -> {:reply, :ok, Rules.gust(state, positions)}
    end
  end

  def handle_call({:blown_contents, epoch, positions, frees_bees}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not Enum.all?(positions, &owns?(state, &1)) ->
        {:reply, {:error, :wrong_region}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      true ->
        state =
          Enum.reduce(
            positions,
            state,
            &(&2 |> Menus.unpack_loot(&1, 0.0) |> BlockData.release(&1))
          )

        # Some explosions free a hive's bees, and each angers those around it.
        state =
          for position <- positions,
              Beehive.hive?(Blocks.get(state.blocks, position)),
              reduce: state do
            state ->
              state = if frees_bees, do: Hives.empty(state, position), else: state
              Hives.anger(state, position)
          end

        kept = Map.new(BlockData.kept(state, positions), &{&1.position, &1.entry})

        contents =
          for position <- positions,
              not Rules.preserved_change?(state, %{position => 0}),
              into: %{},
              do: {position, blown(state, position) || Map.get(kept, position, %{})}

        {:reply, {:ok, contents}, state}
    end
  end

  # `spill`: containers among the edits go with their contents dropped (an
  # explosion's), or with `:discard` without them (a command's); without it a
  # container holding anything refuses its edit. `data` is the compounds the
  # edit's block entities are loaded from, and those the plan read. A `strict`
  # edit starts no updates.
  def handle_call(
        {:prepare_box, epoch, token, edits, expected, entries, records, spill,
         {data, read, strict}},
        _from,
        state
      ) do
    now = System.monotonic_time(:millisecond)

    positions =
      Enum.uniq(Map.keys(edits) ++ Map.keys(expected) ++ Map.keys(data) ++ Map.keys(read))

    entities = MapSet.new(Map.keys(entries))

    planned = fn position ->
      Map.get_lazy(edits, position, fn -> Blocks.get(state.blocks, position) end)
    end

    result =
      cond do
        epoch != state.epoch ->
          Error.retry(:stale_owner)

        not Enum.all?(positions, &owns?(state, &1)) ->
          {:error, :wrong_region}

        absent_positions?(state, positions) ->
          Error.retry(:chunk_generating)

        Blocks.get_many(state.blocks, Map.keys(expected)) != expected or
            Enum.any?(read, fn {position, tag} -> BlockData.whole(state, position) != tag end) ->
          {:error, :stale_revision}

        not Enum.all?(records, &Store.valid_record?(state.key, &1)) ->
          {:error, :invalid_item}

        true ->
          with {:ok, batch} <- box_batch(state, edits),
               {:ok, plan} <- box_plan(state, batch, expected, spill),
               {:ok, _proposal} <- box_proposal(state, batch, plan, entities, spill),
               {:ok, _, _} <- BlockEntities.put(state.block_entities, entries, planned) do
            grant = %{
              batch: batch,
              expected: expected,
              spill: spill,
              entities: entities,
              cells: MapSet.new(Map.keys(edits)),
              records: records,
              data: data,
              strict: strict
            }

            Permits.issue(state.permits, :box_edit, token, self(), [], grant, now)
          end
      end

    case result do
      {:ok, permits, ^token} -> {:reply, :ok, %{state | permits: permits}}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :unsupported_block_entity}, state}
    end
  end

  # A transient write in flight answers `:retry` and keeps the lock.
  def handle_call({:commit_box, epoch, token, entries}, from, state) do
    now = System.monotonic_time(:millisecond)

    case Permits.lookup(state.permits, :box_edit, token, now) do
      {:ok, grant} when epoch == state.epoch ->
        if (entries != %{} or grant.data != %{} or grant.spill != false) and
             write_busy(state) != nil do
          {:reply, Error.retry(:box_edit_busy), state}
        else
          state = %{state | permits: Permits.release(state.permits, token)}

          with {:ok, plan} <- box_plan(state, grant.batch, grant.expected, grant.spill),
               {:ok, proposal} <-
                 box_proposal(state, grant.batch, plan, grant.entities, grant.spill) do
            next =
              if grant.batch.edits == %{},
                do: state,
                else: publish_spilling(state, grant.batch, proposal, plan, updates(grant.strict))

            next = adopt_box_records(next, grant)

            {next, loaded} =
              if grant.spill == :discard,
                do: BlockData.load_all(next, Map.keys(grant.batch.edits), grant.data),
                else: {next, []}

            if entries == %{},
              do: {:reply, {:ok, loaded}, next},
              else: handle_call({:put_block_entities, epoch, entries}, from, next)
          else
            error -> {:reply, error, state}
          end
        end

      _ ->
        {:reply, {:error, :box_edit_expired}, state}
    end
  end

  # The steps of a prepared box edit (`Region.run_box/3`), one after another in
  # one rule run over the group; the parts of its other sections, prepared
  # too, end with it.
  def handle_call({:run_box, epoch, token, steps}, _from, state) do
    now = System.monotonic_time(:millisecond)

    case Permits.lookup(state.permits, :box_edit, token, now) do
      {:ok, grant} when epoch == state.epoch ->
        siblings = Map.keys(state.siblings) -- [state.key]
        run = %{state | permits: Permits.release(state.permits, token)}
        run = Enum.reduce(siblings, run, &sibling_effect(&2, &1, {:end_box, token}))
        input = %{actions: steps, redstone: Rules.redstone_context(state, [], []), discard: true}

        with nil <- write_busy(state),
             {next, %{results: results}} <- Rules.rule_run(run, input) do
          {next, loaded} = BlockData.load_all(next, Map.keys(grant.batch.edits), grant.data)
          {:reply, {:ok, [state.key | siblings], results, loaded}, next}
        else
          _ -> {:reply, Error.retry(:box_edit_busy), state}
        end

      _ ->
        {:reply, {:error, :box_edit_expired}, state}
    end
  end

  # The block entities of a part another section of its group ran.
  def handle_call({:load_box, epoch, edited, data}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      write_busy(state) != nil ->
        {:reply, Error.retry(:box_edit_busy), state}

      true ->
        {state, loaded} = BlockData.load_all(state, edited, data)
        {:reply, {:ok, loaded}, state}
    end
  end

  # A box edit part ends by its token, in whichever incarnation holds it.
  def handle_call({:abort_box, _epoch, token}, _from, state),
    do: {:reply, :ok, %{state | permits: Permits.release(state.permits, token)}}

  # The block edits of a command, a debug stick or a portal
  # (`Region.edit_blocks/2`), in one rule run.
  def handle_call({:edit_blocks, epoch, edits}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not Enum.all?(edits, &match?({:edit, _, _, _, _, _}, &1)) or
          not Enum.all?(edits, &in_region?(state, elem(&1, 1))) ->
        {:reply, {:error, :invalid_edit}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      true ->
        input = %{actions: edits, redstone: Rules.redstone_context(state, [], [])}

        case Rules.rule_run(state, input) do
          {state, %{results: results}} -> {:reply, {:ok, results}, state}
          {state, nil} -> {:reply, Error.retry(:region_busy), state}
        end
    end
  end

  # A bottle at a dragon's breath (VMC-005e, `Region.breathe/2`).
  def handle_call({:breathe, epoch, box}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      true ->
        {taken, state} = Shots.breathe(state, box)
        {:reply, {:ok, taken}, state}
    end
  end

  # A fishing hook reeled in (VMC-034q, `Region.reel/3`), wherever in the
  # group it is.
  def handle_call({:reel, epoch, uuid, angler}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      busy_siblings(state) != [] ->
        {:reply, Error.retry(:region_busy), state}

      true ->
        {result, state} = Fishing.reel(state, uuid, angler)
        {:reply, result, state}
    end
  end

  # A block a player hit or stood on (VMC-005e, `Region.touch_block/4`).
  def handle_call({:touch, epoch, position, how, player}, _from, state) do
    cond do
      epoch != state.epoch -> {:reply, Error.retry(:stale_owner), state}
      not in_region?(state, position) -> {:reply, :ok, state}
      busy = write_busy(state) -> {:reply, {:error, busy}, state}
      true -> {:reply, :ok, Hands.touch(state, position, how, player)}
    end
  end

  # Turtle eggs a player crushed (VMC-043e, `Region.crush_egg/3`).
  def handle_call({:crush_egg, epoch, cell, odds}, _from, state) do
    cond do
      epoch != state.epoch -> {:reply, Error.retry(:stale_owner), state}
      not in_region?(state, cell) -> {:reply, :ok, state}
      busy = write_busy(state) -> {:reply, {:error, busy}, state}
      true -> {:reply, :ok, Mobs.crush_eggs(state, [{cell, odds}])}
    end
  end

  def handle_call({:bucket, epoch, {:release, position, empty, stack}}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- in_region?(state, position) or {:error, :invalid_bucket},
         nil <- write_busy(state),
         {:ok, result, next} <-
           Cubes.let_out(state, stack, position, &emptied(&1, empty)) do
      if result,
        do: {:reply, {:ok, result}, next},
        else: {:reply, Error.retry(:region_busy), next}
    else
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # Honeycomb on copper (VMC-032c4): the waxed block set with updates, so a
  # joined copper chest's other half follows by its shape update; a chest
  # entry stays with both.
  def handle_call({:wax, epoch, position}, _from, state) do
    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         true <- in_region?(state, position) or {:error, :invalid_wax},
         nil <- write_busy(state),
         block = Blocks.get(state.blocks, position),
         next when is_integer(next) <- Valimc.Blocks.Copper.waxed(block) do
      case Rules.rule_run(state, %{actions: [{:edit, position, block, next, nil, [:updates]}]}) do
        {next_state, %{results: [result]}} when result > 0 ->
          other =
            if Valimc.Blocks.Chest.ordinary?(block) and
                 Valimc.Blocks.Chest.part(block) != "single",
               do: [Valimc.Blocks.Chest.connected_position(block, position)],
               else: []

          {:reply, {:ok, [position | other]}, next_state}

        {next_state, _} ->
          {:reply, {:ok, []}, next_state}
      end
    else
      nil -> {:reply, {:ok, []}, state}
      {:retry, _} = busy -> {:reply, {:error, busy}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:sign_placed, epoch, position, sign, player}, _from, state) do
    if epoch == state.epoch and in_region?(state, position) do
      {edit?, state} = Signs.placed(state, position, sign, player)
      {:reply, {:ok, edit?}, state}
    else
      {:reply, Error.retry(:stale_owner), state}
    end
  end

  def handle_call({:edit_sign, epoch, position, side, lines, player}, _from, state) do
    if epoch == state.epoch and in_region?(state, position) and
         valid_block_query?([position], :any) do
      {edited?, state} = Signs.edit(state, position, side, lines, player)
      {:reply, {:ok, edited?}, state}
    else
      {:reply, Error.retry(:stale_owner), state}
    end
  end

  # A command block's edit, or a step of its runner (VMC-053r2).
  def handle_call({:command_block, epoch, position, request}, _from, state) do
    cond do
      epoch != state.epoch or not in_region?(state, position) ->
        {:reply, Error.retry(:stale_owner), state}

      match?({:edit, _}, request) ->
        case CommandBlocks.edit(state, position, elem(request, 1)) do
          {:ok, works?, state} -> {:reply, {:ok, works?}, state}
          {:error, _} = error -> {:reply, error, state}
        end

      true ->
        {next, state} = CommandBlocks.step(state, position, request)
        {:reply, {:ok, next}, state}
    end
  end

  # A block of builders or testers, this section's corners (VMC-054c) or its test blocks.
  def handle_call({:builder_blocks, epoch, _request}, _from, state) when epoch != state.epoch,
    do: {:reply, Error.retry(:stale_owner), state}

  def handle_call({:builder_blocks, _epoch, {:corners, min, max, name}}, _from, state),
    do: {:reply, {:ok, BuilderBlocks.corners(state, min, max, name)}, state}

  def handle_call({:builder_blocks, _epoch, {:tested, _, tick}}, _from, state)
      when state.game_tick < tick,
      do: {:reply, Error.retry(:region_busy), state}

  def handle_call({:builder_blocks, _epoch, {:tested, boxes, _}}, _from, state) do
    {found, state} = BuilderBlocks.tested(state, boxes)
    {:reply, {:ok, found}, state}
  end

  def handle_call({:builder_blocks, _epoch, request}, _from, state) do
    position = elem(request, 1)

    cond do
      not in_region?(state, position) or not valid_block_query?([position], :any) ->
        {:reply, {:error, :invalid_block_query}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      true ->
        case request do
          {:at, position} ->
            {:reply, {:ok, BuilderBlocks.at(state, position)}, state}

          {:edit, position, kind, fields} ->
            {:ok, record, state} = BuilderBlocks.edit(state, position, kind, fields)
            {:reply, {:ok, record}, state}

          {:start, position} ->
            {found, state} = BuilderBlocks.start(state, position)
            {:reply, {:ok, found}, state}
        end
    end
  end

  def handle_call({:lectern_book, epoch, position, book, resolved}, _from, state) do
    if epoch == state.epoch and in_region?(state, position),
      do: {:reply, :ok, Uses.lectern_book(state, position, book, resolved)},
      else: {:reply, Error.retry(:stale_owner), state}
  end

  def handle_call({:bucket, epoch, action}, _from, state) do
    position = elem(action, 1)

    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not in_region?(state, position) ->
        {:reply, {:error, :invalid_bucket}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      true ->
        block = Blocks.get(state.blocks, position)

        case Rules.rule_run(state, %{actions: [action]}) do
          {state, %{results: [3]}} when elem(action, 0) == :bone_meal ->
            {:reply, {:ok, 3}, Rules.pop_block_item(state, position, block)}

          {state, %{results: [index]}} when elem(action, 0) == :transform and index > 0 ->
            {:reply, {:ok, index}, transform_loot(state, action, index, block)}

          {state, %{results: [result]}} ->
            {:reply, {:ok, result}, extinguished(state, position, block)}

          {state, nil} ->
            {:reply, Error.retry(:region_busy), state}
        end
    end
  end

  # A bed over the section's line (`Region.place_pair/5`): what the placement
  # rules still write there, its foot and then its head, in one rule run over
  # both sections.
  def handle_call(
        {:place_pair, epoch, revision, {item, values, target}, writes, deadline},
        _from,
        state
      ) do
    {stores, absent} = Rules.rule_reach(state)

    planned = fn ->
      BlockRules.place(
        state.blocks,
        stores,
        item,
        values,
        target,
        absent,
        Rules.outputs(state)
      )
    end

    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      deadline <= System.monotonic_time(:millisecond) or not in_region?(state, target) ->
        {:reply, {:error, :invalid_or_expired_placement}, state}

      not fence_current?(state, revision) or planned.() != writes ->
        {:reply, {:error, :stale_revision}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      true ->
        edits =
          for {cell, block} <- Enum.sort_by(writes, &(elem(&1, 0) != target)),
              do: {:edit, cell, Mobs.local_or_sibling_block(state, cell), block, nil, [:updates]}

        with true <- Enum.all?(edits, &is_integer(elem(&1, 2))),
             {state, %{results: results}} <- Rules.rule_run(state, %{actions: edits}) do
          {:reply, {:ok, results}, state}
        else
          false -> {:reply, Error.retry(:chunk_generating), state}
          {state, nil} -> {:reply, Error.retry(:region_busy), state}
        end
    end
  end

  def handle_call({:placement, epoch, item, values, {_, y, _} = position}, _from, state) do
    cond do
      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not (in_region?(state, position) and Chunk.valid_y?(y) and length(values) == 13 and
             Enum.all?(values, &(&1 in 0..255)) and Valimc.Blocks.Placement.placeable?(item)) ->
        {:reply, {:error, :invalid_placement}, state}

      true ->
        {stores, absent} = Rules.rule_reach(state)
        outputs = Rules.outputs(state)

        case BlockRules.place(state.blocks, stores, item, values, position, absent, outputs) do
          nil ->
            {:reply, {:error, :refused}, state}

          # A copper chest joins as the less oxidized half (VMC-032c4).
          writes ->
            read = &Mobs.local_or_sibling_block(state, &1)
            {at, block} = List.keyfind(writes, position, 0) || hd(writes)

            if obstructed?(state, at, block),
              do: {:reply, {:error, :obstructed}, state},
              else: {:reply, {:ok, Valimc.Blocks.Chest.least_oxidized(writes, read)}, state}
        end
    end
  end

  def handle_call({:place_block, epoch, revision, %BlockBatch{} = batch, deadline}, from, state),
    do: handle_call({:place_block, epoch, revision, batch, deadline, nil}, from, state)

  def handle_call(
        {:place_block, epoch, revision, %BlockBatch{} = batch, deadline, data},
        from,
        state
      ) do
    now = System.monotonic_time(:millisecond)

    expected =
      Map.new(batch.edits, fn {position, _} ->
        {position, Blocks.get(state.blocks, position)}
      end)

    cond do
      # The placed block and at most its other half or the water above it,
      # which the placement rules decided at this revision (`:placement`).
      not (is_integer(deadline) and deadline > now and
             deadline <= now + Valimc.Txn.Permits.window(250) and
               map_size(batch.edits) in 1..3) ->
        {:reply, {:error, :invalid_or_expired_placement}, state}

      not container_metadata_affected?(state.containers, expected, batch.edits) ->
        # A spawner or creaking heart begins with the record of a fresh one.
        placed = Map.keys(batch.edits)
        set = {:set_blocks, epoch, revision, batch, MapSet.new(placed)}

        case handle_call(set, from, state) do
          {:reply, {:ok, _} = reply, next} ->
            {next, []} = BlockData.load_all(next, placed, [])

            {:reply, reply,
             next
             |> BlockData.put(data)
             |> CommandBlocks.placed(batch.edits, data)
             |> hooks_placed(batch)}

          other ->
            other
        end

      epoch != state.epoch ->
        {:reply, Error.retry(:stale_owner), state}

      not fence_current?(state, revision) ->
        {:reply, {:error, :stale_revision}, state}

      batch.region != state.key ->
        {:reply, {:error, :wrong_region}, state}

      not state.entities.persistent ->
        {:reply, {:error, :transfer_storage_disabled}, state}

      busy = write_busy(state) ->
        {:reply, {:error, busy}, state}

      true ->
        start_container_blocks(state, from, batch, expected, :revision, data: data)
    end
  end

  # A placed tripwire hook calculates its line, a diode checks its input
  # (`setPlacedBy`, VMC-047a, VMC-048a).
  defp hooks_placed(state, batch) do
    # A dried ghast's own sound (`DriedGhastBlock.setPlacedBy`, VMC-031d).
    for {position, block} <- batch.edits,
        sound = Valimc.Blocks.DriedGhast.placed_sound(block),
        do: Valimc.World.Sounds.play(position, sound, :block)

    case for(
           {position, block} <- batch.edits,
           Redstone.placed_by?(block),
           do: {:placed, position}
         ) do
      [] -> state
      actions -> elem(Rules.rule_run(state, %{actions: actions}), 0)
    end
  end

  # One block set inside a fenced destruction (`remove_block/3`).
  defp set_block(state, {x, y, z} = position, block) do
    key = Grid.chunk_key(x, z)

    cond do
      Permits.locked?(state.permits, [position], System.monotonic_time(:millisecond)) ->
        {:reply, {:error, :box_edit_pending}, state}

      Rules.protected_container_change?(state, %{position => block}) ->
        {:reply, {:error, :occupied_container}, state}

      Rules.preserved_change?(state, %{position => block}) ->
        {:reply, {:error, :unsupported_block_entity}, state}

      true ->
        previous_blocks = Blocks.get_many(state.blocks, [position])

        if Grid.region_key(key) == state.key and Chunk.valid_y?(y) and block >= 0 and
             block < Valimc.Protocol.Data.block_state_count() and
             Blocks.put(state.blocks, %{position => block}) == :ok do
          lit = Blocks.light_update(state.blocks, [position])
          state = Rules.light_changed(state, Blocks.changed_chunks(lit) -- [key])

          next =
            %{
              state
              | storage: RegionStorage.cells(state.storage, %{position => block}),
                block_entities:
                  BlockEntities.changed(
                    state.block_entities,
                    %{position => block},
                    previous_blocks
                  ),
                permits: Valimc.Txn.Permits.invalidate(state.permits, %{position => block}),
                revision: state.revision + 1,
                section_revisions: Rules.touch_sections(state, [position], state.revision + 1),
                versions: Map.update(state.versions, key, 1, &(&1 + 1))
            }
            |> Rules.uncache([key])
            |> Rules.publish_block_snapshots([key])
            |> Rules.release_effect({:raw_block, position, block, previous_blocks, lit})
            |> Rules.shape_updates(previous_blocks)

          {:reply, :ok, next}
        else
          {:reply, {:error, :invalid_block}, state}
        end
    end
  end

  defp remove_block(state, position, from) do
    block = Blocks.get(state.blocks, position)
    replacement = Valimc.Blocks.after_removal(block)
    # A hive drops itself with its bees or honey (`BeehiveBlock.playerWillDestroy`).
    hive = Hives.taken(state, position, block)

    state =
      if in_region?(state, position) and write_busy(state) == nil,
        do: state |> Menus.unpack_loot(position, 0.0) |> BlockData.release(position),
        else: state

    if Valimc.Blocks.block_entity(block) != nil and
         Map.has_key?(state.containers.entries, position) do
      if busy = write_busy(state) do
        {:reply, {:error, busy}, state}
      else
        # A creative player's break drops a filled shulker box itself
        # (`ShulkerBoxBlock.playerWillDestroy`).
        with {:ok, batch} <- BlockBatch.prepare(%{position => replacement}),
             do:
               start_container_blocks(state, from, batch, %{position => block}, :ok,
                 drop: :creative
               ),
             else: (error -> {:reply, error, state})
      end
    else
      with {:reply, :ok, next} when hive != [] <- set_block(state, position, replacement),
           do: {:reply, :ok, adopt_drops(next, hive)}
    end
  end

  defp serve_chunk(state, key, from) do
    cond do
      Map.has_key?(state.cache, key) ->
        Valimc.Data.Metrics.add(:chunk_cache_hits)
        {:reply, state.cache[key], state}

      Map.has_key?(state.encodes, key) ->
        Valimc.Data.Metrics.add(:chunk_requests_coalesced)
        {:noreply, %{state | encodes: Map.update!(state.encodes, key, &[from | &1])}}

      true ->
        {:noreply, start_encode(%{state | encodes: Map.put(state.encodes, key, [from])}, key)}
    end
  end

  ## Durability (VMC-077f)

  # Cut a frame of what changed since the last; replies and effects whose frame
  # was already durable (none here) run at once.
  defp commit(state) do
    {parts, state} = take_parts(state)
    {storage, released} = RegionStorage.commit(state.storage, parts)
    run_released(%{state | storage: storage}, released)
  end

  @doc """
  The group's commit tick (VMC-077j): cut a frame of what changed into the
  outbox and start a checkpoint when one is due.
  """
  def commit_tick(state), do: maybe_checkpoint(commit(state))

  @doc "Cut a frame of what changed into the outbox (the group sends every section's at once)."
  def cut(state), do: commit(state)

  @doc """
  Continue at the group's game tick `tick` (VMC-077j): scheduled ticks keep
  their delays, as vanilla's do across a chunk's unload.
  """
  def rebase(%{game_tick: tick} = state, tick), do: state

  def rebase(state, tick) do
    ticks = ScheduledTicks.rebase(state.scheduled_ticks, state.game_tick, tick)
    %{state | scheduled_ticks: ticks, game_tick: tick}
  end

  @doc """
  The section was handed to the calling group process (VMC-077j): it watches
  its ticket holders, viewers and workers, arms its timers (the group it left
  may stop first, VMC-077y) and tells the scheduler its wants from here.
  """
  def adopted(state) do
    generation = %{state.generation | scheduler: nil, sent: %{}, retry: nil}

    for key <- Map.keys(state.encodes),
        not Jobs.running?(state.jobs, {:encode, key}),
        do: send_after(state, {:retry_encode, key}, 0)

    with %{token: token} <- state.entities.handoff,
         do: send_after(state, {:item_handoff_wake, token}, 0)

    if state.light_pending != %{} and not Jobs.running?(state.jobs, :light_frames),
      do: send_after(state, :light_retry, 0)

    %{
      state
      | tickets: Tickets.remonitor(state.tickets),
        container_viewers: ContainerViewers.remonitor(state.container_viewers, state.key),
        jobs: Jobs.watch(state.jobs),
        generation: generation
    }
  end

  @doc """
  A section that came in a message, whose terms were written out as often as they
  are referred to: what its mobs have alike is one term again (`Entity.Shared`).
  """
  def shared(%{entities: %{store: store, tracking: tracking} = entities} = state) do
    views = Shared.bodies(store.views)

    entities = %{
      entities
      | store: %{store | entries: Shared.bodies(store.entries), views: views},
        tracking: Tracking.shared(tracking, store.views, views)
    }

    %{state | entities: entities}
  end

  # Commit, send and wait until the frames are appended, then checkpoint
  # (`detach: true`, a section that unloads or stops: until its task holds the
  # file, which then outlives it; a flush until it is written).
  defp save_now(state, opts \\ [])
  defp save_now(%{storage: %{base: nil}} = state, _opts), do: commit(state)

  defp save_now(state, opts) do
    state = state |> Sculk.save(:all) |> Springs.save() |> Hives.save() |> commit()
    # An unload whose checkpoint holds its frames waits for them only when a
    # reply depends on them.
    sync = !opts[:detach] or RegionStorage.waiting?(state.storage)
    state = %{state | storage: RegionStorage.send_now(state.storage, sync)}
    state = if sync, do: drain_durable(state), else: state

    if Valimc.World.Saving.auto?() do
      {parts, state} = take_parts(state)

      %{
        state
        | storage:
            RegionStorage.checkpoint(state.storage, parts, state.blocks,
              wait: if(opts[:detach], do: :locked, else: :written)
            )
      }
    else
      state
    end
  end

  # This section's durable acknowledgements already in the mailbox (after a
  # sync); its group's other sections and players take theirs as a message.
  defp drain_durable(%{storage: %{owner: owner}} = state) do
    receive do
      {:storage_durable, [{^owner, _} | _] = acks} ->
        {mine, others} = Enum.split_with(acks, &(elem(&1, 0) == owner))
        if others != [], do: send(self(), {:storage_durable, others})
        {:noreply, state} = durable(state, mine |> Enum.map(&elem(&1, 1)) |> Enum.max())
        drain_durable(state)
    after
      0 -> state
    end
  end

  defp durable(state, seq) do
    {storage, released} = RegionStorage.durable(state.storage, seq)
    {:noreply, maybe_checkpoint(run_released(%{state | storage: storage}, released))}
  end

  defp maybe_checkpoint(state) do
    if RegionStorage.checkpoint_due?(state.storage) do
      {parts, state} = take_parts(state)

      %{
        state
        | storage:
            RegionStorage.checkpoint(state.storage, parts, state.blocks, epoch: state.epoch)
      }
    else
      state
    end
  end

  defp run_released(state, items) do
    Enum.reduce(items, state, fn
      {:reply, from, reply}, acc ->
        finish_item_reply(acc, from, reply)

      {:effect, effect}, acc ->
        Rules.release_effect(acc, effect)
    end)
  end

  # A reply a cross-owner step depends on (an entity handoff's departure or
  # arrival) waits for its frame to be durable; everything else replies now.
  # Their frame is cut at once rather than at the next commit tick.

  @doc false
  def wait_durable(state, waits), do: commit(after_durable(state, waits))

  @doc "`waits` released once the next cut, whenever it is, is durable."
  def after_durable(state, waits) do
    %{state | storage: Enum.reduce(waits, state.storage, &RegionStorage.after_durable(&2, &1))}
  end

  @doc "Game tick `tick` begins in the section."
  def begin_tick(state, tick) do
    state = %{state | game_tick: tick}
    if Tickets.simulating?(state.tickets), do: remember_masks(state), else: state
  end

  @doc """
  Whether `block_ticks/2` would do anything, `siblings` what the section is
  handed of its group's others.
  """
  def blocks_due?(%{rule_backlog: [_ | _]}, _tick, _siblings), do: true

  def blocks_due?(state, tick, siblings) do
    Tickets.simulating?(state.tickets) and
      ((map_size(state.post) > 0 and post_asks(state, siblings) != state.post_waits) or
         state.dispense_backlog != [] or
         state.containers !== state.containers_seen or
         state.frames_seen !== state.entities.store.spatial.frames or
         ScheduledTicks.due?(state.scheduled_ticks, tick, state.tickets.simulated))
  end

  @doc """
  The block phase of one region tick (VMC-066) up to the random ticks: what
  waited, then the scheduled ticks due at `tick`.
  """
  def block_ticks(state, tick) do
    # Only chunks a simulation ticket covers tick (VMC-077w: most of a large
    # view does not).
    if Tickets.simulating?(state.tickets),
      do: simulated_block_ticks(state, tick),
      else: retry_rule_backlog(state)
  end

  defp simulated_block_ticks(state, tick) do
    state = post_process(state)

    # Only chunks a simulation ticket covers tick; due ticks elsewhere wait
    # untouched (vanilla's `LevelTicks`).
    {due, scheduled} =
      ScheduledTicks.take_due(state.scheduled_ticks, tick, state.tickets.simulated)

    state = %{state | scheduled_ticks: scheduled}
    state = state |> retry_rule_backlog() |> Machines.retry_dispense() |> containers_changed()
    state = Hangings.frames_changed(state)
    if due == [], do: state, else: run_due(state, due)
  end

  defp run_due(state, due) do
    read = &read_block(state, &1)

    # Fluid ticks run in the block rules after the block ticks (VMC-031a).
    {fluid_due, due} = Enum.split_with(due, &match?({_, {:fluid, _}}, &1))
    fluid_due = for {position, {:fluid, kind}} <- fluid_due, do: {position, kind}

    # A tick runs while its cell holds the block it was scheduled for, with
    # the cell's state (`LevelTicks`, VMC-047a). A tick a behaviour handles
    # runs it; the block rules run the others (dependent blocks, VMC-029c,
    # and redstone's components).
    {behaviour_due, rule_due} =
      due
      |> Enum.flat_map(fn {position, key} ->
        current = Blocks.get(state.blocks, position)

        if Valimc.Data.Blocks.block_id(current) == Valimc.Data.Blocks.block_id(key),
          do: [{position, current}],
          else: []
      end)
      |> Enum.split_with(fn {_, block} ->
        module = state.tick_index[block]
        module != nil and function_exported?(module, :scheduled_tick, 4)
      end)

    scheduled_effects =
      for {position, block} <- behaviour_due,
          effect <- state.tick_index[block].scheduled_tick(position, block, read, &Rules.random/1),
          do: effect

    # Plates, buttons, tripwire and detector rails check the entities on them
    # at their ticks.
    entities =
      if Enum.any?(rule_due, fn {_, block} -> Redstone.checks?(block) end),
        do: Rules.contact_entities(state) ++ Carts.contacts(state, :beside),
        else: []

    state =
      if rule_due == [] and fluid_due == [] do
        state
      else
        elem(
          Rules.rule_run(state, %{
            ticks: rule_due,
            fluid_ticks: fluid_due,
            redstone: Rules.redstone_context(state, [], entities),
            handling_tick: true
          }),
          0
        )
      end

    Items.apply_tick_effects(state, scheduled_effects)
  end

  @doc """
  What the section brings to its group's random ticks
  (`BlockRules.random_ticks/2`): `{key, blocks, absent chunks, mask, speed}`,
  vanilla's `randomTickSpeed` (the game rule) draws in the simulated,
  generated chunks. With an empty mask it is only read.
  """
  def drawing(state) do
    speed = random_tick_speed(state)

    mask =
      if Tickets.simulating?(state.tickets) and (speed > 0 or Rules.thundering?(state)),
        do: mask(state, :present),
        else: 0

    {state.key, state.blocks, MapSet.to_list(state.generation.absent), mask, speed}
  end

  # Thunder rolls even while no random tick runs.
  defp random_tick_speed(state) do
    speed =
      state.random_tick_speed ||
        Rules.once(:random_tick_speed, fn -> Valimc.World.GameRules.get(:random_tick_speed) end)

    speed |> max(0) |> min(4096)
  end

  @doc """
  The section's random ticks of this game tick with the draws of `seed`
  (vanilla's `tickChunks` after `LevelTicks`, VMC-081g1): lava and growing
  plants tick in the block rules, the draws of the behaviours' states come
  back.
  """
  def random_ticks(state, seed) do
    input = %{
      random: %{speed: random_tick_speed(state), mask: mask(state, :present)},
      seed: seed,
      redstone: Rules.redstone_context(state, [], []),
      handling_tick: true
    }

    case Rules.rule_run(state, input) do
      {state, nil} ->
        state

      {state, %{drawn: drawn, grown: grown} = outcome} ->
        for position <- grown, do: Valimc.World.Growth.start(state.dimension, position)
        state = Storms.weathered(state, outcome)
        Items.apply_tick_effects(state, owner_random_ticks(state, drawn))
    end
  end

  # Whether a primed TNT there is in water, which its cell stands for.
  defp wet?({x, y, z}) do
    block = Valimc.World.View.block(Valimc.World.View.new(), {floor(x), floor(y), floor(z)})
    block != nil and Valimc.Data.BlockFacts.fluid(block).kind == :water
  end

  # Containers whose signal changed since comparators last heard tell them
  # (VMC-048a, `setChanged`'s `updateNeighbourForOutputSignal`); vanilla tells
  # them at the change itself, a tick earlier at most.
  defp containers_changed(%{containers: same, containers_seen: same} = state), do: state

  defp containers_changed(%{containers_seen: nil} = state),
    do: %{state | containers_seen: state.containers}

  defp containers_changed(state) do
    seen = state.containers_seen.entries

    changed =
      for {position, entry} <- state.containers.entries,
          old <- [Map.get(seen, position)],
          entry !== old,
          at <- changed_container_positions(state, position, old, entry),
          uniq: true,
          do: {:output_changed, at}

    state = %{state | containers_seen: state.containers}

    if changed == [],
      do: state,
      else: elem(Rules.rule_run(state, %{actions: Enum.sort(changed)}), 0)
  end

  defp changed_container_positions(state, position, old, entry) do
    block = read_block(state, position)

    cond do
      Valimc.Blocks.Chest.ordinary?(block) and (old == nil or old.slots != entry.slots) ->
        Valimc.Blocks.Chest.positions(block, position, &Mobs.local_or_sibling_block(state, &1))

      Redstone.entry_signal(old) != Redstone.entry_signal(entry) ->
        [position]

      true ->
        []
    end
  end

  @doc """
  Daylight detectors' block entities (VMC-047a), every twentieth game tick in
  a dimension with sky light, in those of `chunks` that tick.
  """
  def daylight_ticks(state, chunks) do
    detectors =
      for chunk <- ticking(state, chunks),
          {position, _} <- Blocks.find(state.blocks, chunk, Redstone.detectors()),
          do: {:daylight, position}

    if detectors == [] do
      state
    else
      context = Rules.redstone_context(state, [], [])
      elem(Rules.rule_run(state, %{actions: Enum.sort(detectors), redstone: context}), 0)
    end
  end

  @doc "The beacons of those of `chunks` that tick (`Section.Beacons`)."
  def beacon_ticks(state, chunks), do: Beacons.tick(state, ticking(state, chunks))

  # The section's own generated chunks among `chunks` that tick.
  defp ticking(state, :all), do: ticking(state, state.tickets.simulated)

  defp ticking(state, chunks) do
    for chunk <- chunks,
        Tickets.simulated?(state.tickets, chunk),
        Grid.region_key(chunk) == state.key,
        not RegionGeneration.absent?(state.generation, chunk),
        do: chunk
  end

  @doc """
  The entities' contacts with plates, buttons, tripwire and detector rails
  (VMC-047a, VMC-046b1), once a tick after they moved: vanilla checks them as
  an entity moves (`checkInsideBlocks`), along its path.

  Only an entity whose cells reach a chunk holding a contact block can
  touch one, in this section or the siblings beside it its run reaches
  (VMC-081j): the others are left out, and with none the run is skipped,
  as a run with no work is.
  """
  def redstone_contacts(state) do
    case Rules.contacting(state) do
      [] ->
        state

      entities ->
        input = %{actions: [:contacts], redstone: Rules.redstone_context(state, [], entities)}
        elem(Rules.rule_run(state, input), 0)
    end
  end

  # Generated chunks' post-processing marks (`LevelChunk.postProcessGeneration`,
  # VMC-031a), once a chunk ticks with its eight neighbours generated in the
  # group: each mark's fluid ticks at once and its block takes its neighbours'
  # shape, then the chunk's generation fluid ticks are due. A mark whose run
  # read past the group stays for a later tick.
  defp post_process(%{post: post} = state) when map_size(post) == 0, do: state

  defp post_process(state) do
    asked = post_asks(state, state.siblings)

    ready =
      if asked == state.post_waits,
        do: [],
        else:
          for(
            {chunk, _} <- state.post,
            Tickets.simulated?(state.tickets, chunk),
            neighbours_present?(state, chunk),
            do: chunk
          )

    if ready == [] do
      %{state | post_waits: asked}
    else
      entries = Map.new(ready, &{&1, RegionGeneration.post_entry(state.post[&1])})
      marks = for chunk <- ready, {x, y, z} <- elem(entries[chunk], 0), do: {x, y, z}
      actions = for position <- marks, do: {:post, position}
      {state, outcome} = Rules.rule_run(state, %{actions: actions, handling_tick: true})

      kept =
        if outcome,
          do: for({position, 0} <- Enum.zip(marks, outcome.results), do: position),
          else: marks

      ticks =
        for chunk <- ready,
            {position, name} <- elem(entries[chunk], 1),
            do: {:schedule, position, {:fluid, Valimc.Blocks.Fluids.id(name)}, 0, 0}

      kept_by_chunk = Enum.group_by(kept, fn {x, _, z} -> Grid.chunk_key(x, z) end)

      post =
        Enum.reduce(ready, state.post, fn chunk, acc ->
          case kept_by_chunk do
            # Unchanged marks stay the same term (the storage compares by
            # identity first).
            %{^chunk => marks} ->
              if acc[chunk] == {marks, []}, do: acc, else: Map.put(acc, chunk, {marks, []})

            _ ->
              Map.delete(acc, chunk)
          end
        end)

      Rules.schedule_ticks(%{state | post: post}, ticks)
    end
  end

  # What decides which chunks are ready: while it is what it was as none was,
  # none is (those at the edge of the world so far wait for long).
  defp post_asks(state, siblings) do
    around = Valimc.World.LightHalo.neighbours(state.key)

    {state.post, state.tickets.simulated, state.generation.absent,
     for(key <- around, do: absent_beside(siblings, key))}
  end

  # Whether `chunk`'s eight neighbours are generated in this section or a
  # sibling section of the group.
  defp neighbours_present?(state, {cx, cz}) do
    Enum.all?(for(dx <- -1..1, dz <- -1..1, do: {cx + dx, cz + dz}), fn chunk ->
      key = Grid.region_key(chunk)

      cond do
        key == state.key -> not RegionGeneration.absent?(state.generation, chunk)
        absent = absent_beside(state.siblings, key) -> not MapSet.member?(absent, chunk)
        true -> false
      end
    end)
  end

  defp absent_beside(siblings, key) do
    case siblings do
      %{^key => %{absent_set: absent}} -> absent
      _ -> nil
    end
  end

  # The behaviours' random ticks at the draws the run returned (turtle eggs,
  # budding amethyst): their effects.
  defp owner_random_ticks(_state, []), do: []

  defp owner_random_ticks(state, hits) do
    read = &read_block(state, &1)
    context = tick_context(state)

    for {position, block} <- hits,
        module = state.tick_index[block],
        effect <- random_tick(module, position, block, read, context),
        do: effect
  end

  # A behaviour's random tick, with the region's context where it takes one.
  defp random_tick(module, position, block, read, context) do
    if function_exported?(module, :random_tick, 5),
      do: module.random_tick(position, block, read, &Rules.random/1, context),
      else: module.random_tick(position, block, read, &Rules.random/1)
  end

  # What behaviours' random ticks read of the world (VMC-043e: the turtle
  # egg hatch chance of this dimension's clock now; VMC-032c4: open containers).
  defp tick_context(state) do
    viewers = state.container_viewers

    %{
      hatch_chance:
        &Attributes.at(state.dimension, "minecraft:gameplay/turtle_egg_hatch_chance", &1),
      # Whether anyone has the container at a position open (VMC-032c4: a
      # copper chest weathers only when nobody does).
      viewed?: &ContainerViewers.viewed?(viewers, &1),
      # In 2000, that a nether portal's tick lets a zombified piglin out
      # (VMC-031d), with a player within 128 blocks of the chunk's centre.
      piglin_chance: &piglin_chance(state.dimension, &1),
      spawns_near?: &spawns_near?(state.player_targets, &1)
    }
  end

  defp piglin_chance(dimension, position) do
    if Valimc.World.GameRules.get(:spawn_mobs) and Valimc.World.GameRules.get(:spawn_monsters) and
         Attributes.at(dimension, "minecraft:gameplay/nether_portal_spawns_piglin", position),
       do: elem(Valimc.World.Clock.difficulty(), 0).level,
       else: 0
  end

  # `ChunkMap.anyPlayerCloseEnoughForSpawning`.
  defp spawns_near?(players, {x, _, z}) do
    {cx, cz} = Grid.chunk_key(x, z)

    Enum.any?(players, fn {{px, _, pz}, _} ->
      {dx, dz} = {px - (cx * 16 + 8), pz - (cz * 16 + 8)}
      dx * dx + dz * dz < 16_384.0
    end)
  end

  # What `:blown_contents` holds of `position` beside the preserved compounds.
  defp blown(state, position) do
    case state.pistons do
      %{^position => moving} -> %{moved: elem(moving, 0)}
      _ -> state.containers.entries[position]
    end
  end

  @doc """
  The tick's block event phase (VMC-048b, `ServerLevel.runBlockEvents`): the
  pending block events run in order, those they raise too, after the block
  ticks.
  """
  def block_events(%{block_events: []} = state), do: state

  def block_events(state) do
    if Tickets.simulating?(state.tickets),
      do: elem(Rules.rule_run(state, %{block_events: true, handling_tick: true}), 0),
      else: state
  end

  @doc """
  Moving pistons' block entities tick (VMC-048b, `PistonMovingBlockEntity.tick`)
  after the entities, in the order they were made, in the chunks that tick:
  each advances half a block (moving the entities it meets) or lands as its
  block.
  """
  def moving_pistons(%{pistons: pistons} = state) when map_size(pistons) == 0, do: state

  def moving_pistons(state) do
    actions =
      for {{x, _, z} = position, _} <- Enum.sort_by(state.pistons, &elem(elem(&1, 1), 7)),
          Tickets.simulated?(state.tickets, Grid.chunk_key(x, z)),
          do: {:moving, position}

    if actions == [] do
      state
    else
      {state, outcome} = Rules.rule_run(state, %{actions: actions})
      if outcome, do: Items.push_entities(state, outcome.pushes), else: state
    end
  end

  @doc "Conduits' and potent sulfur's block entities tick (VMC-045d), after the bells."
  def springs(state, tick), do: Springs.tick(state, tick)

  @doc "Beehives' and nests' block entities tick (VMC-043j2)."
  def hives(state, tick), do: Hives.tick(state, tick)

  @doc "Brushed blocks cover themselves up again (VMC-034t)."
  def brushing(%{brushing: brushing} = state, _tick) when brushing == %{}, do: state
  def brushing(state, tick), do: Brushing.tick(state, tick)

  @doc """
  Bells' block entities tick (VMC-044e5, `BellBlockEntity.serverTick`) after
  the moving pistons, in the chunks that tick, over the group's mob world: a
  bell shakes, its resonance begins (with its sound) and its raiders glow.
  A bell whose block went, or with nothing left to do, is dropped.
  """
  def bells(%{bells: bells} = state) when map_size(bells) == 0, do: state
  def bells(%{mob_world: nil} = state), do: state

  def bells(state) do
    {bells, resonating} =
      state.bells
      |> Enum.sort()
      |> Enum.reduce({%{}, []}, fn {{x, _, z} = position, bell}, {acc, resonating} ->
        cond do
          not Valimc.Blocks.Bell.bell?(read_block(state, position)) ->
            {acc, resonating}

          not Tickets.simulated?(state.tickets, Grid.chunk_key(x, z)) ->
            {Map.put(acc, position, bell), resonating}

          true ->
            {bell, resonates} = Native.mob_world_bell_tick(state.mob_world, bell, position)

            acc =
              if bell_idle?(bell, state.game_tick), do: acc, else: Map.put(acc, position, bell)

            {acc, if(resonates, do: [position | resonating], else: resonating)}
        end
      end)

    for {x, y, z} <- Enum.reverse(resonating) do
      at = {x + 0.5, y + 0.5, z + 0.5}
      packet = Redstone.sound_packet("minecraft:block.bell.resonate", "block", at, 1.0, 1.0)
      Valimc.World.publish(route_key(state), {:sound, at, 16.0, packet, nil})
    end

    %{state | bells: bells}
  end

  # A bell that neither shakes nor resonates and whose cache a ring would
  # search again (`Bell::idle`).
  defp bell_idle?({last, _, shaking, resonating, _, _}, time),
    do: not shaking and not resonating and time > last + 60

  @doc "Whether no block entity `TickPipeline` ticks before the hoppers has anything to do."
  def machines_still?(%{pistons: pistons, bells: bells, brushing: brushing} = state)
      when pistons == %{} and bells == %{} and brushing == %{},
      do: Springs.still?(state) and Hives.still?(state)

  def machines_still?(_state), do: false

  @doc "Whether `cooking_tick/2` would plan nothing."
  def cooking_still?(%{cooking: runtime, containers: containers} = state) do
    MapSet.size(runtime.active) == 0 and MapSet.size(runtime.blocked) == 0 and
      (map_size(containers.entries) == 0 or
         (match?({^containers, _, _}, runtime.seen) and
            runtime.seen === {containers, state.revision, state.tickets.simulated}))
  end

  @doc "Whether the section has no hopper, hopper minecart or jukebox."
  def hoppers_still?(%{containers: %{entries: entries}, entities: %{store: store}}) do
    not Store.has_type?(store, "minecraft:hopper_minecart") and
      not Enum.any?(entries, fn {_, entry} -> Map.get(entry, :kind) in [:hopper, :jukebox] end)
  end

  @doc """
  The section's hoppers for this tick (VMC-049a, `Valimc.World.Hoppers`), in
  the chunks that simulate: their containers, the containers they reach and
  the items they take change in this commit, together or not at all. Inserts
  into a sibling section's containers go to it as a sibling effect, applied
  before the group's next cut. While a plan holds the item store the hoppers
  see no item entities, and its hopper minecarts (VMC-046b3) rest.
  """
  def hoppers(%{containers: %{entries: entries}} = state) when map_size(entries) == 0 do
    case hopper_carts(state) do
      [] -> state
      carts -> run_hoppers(state, [], carts)
    end
  end

  def hoppers(state) do
    hoppers =
      for {{x, _, z} = position, %{kind: :hopper, order: order}} <- state.containers.entries,
          Tickets.simulated?(state.tickets, Grid.chunk_key(x, z)),
          do: {order, position}

    carts = hopper_carts(state)

    if hoppers == [] and carts == [],
      do: state,
      else: run_hoppers(state, Enum.map(Enum.sort(hoppers), &elem(&1, 1)), carts)
  end

  # The hopper minecarts that run and have room, in entity order:
  # `[{{section key, id}, position}]`.
  defp hopper_carts(%{entities: %{store: %{spatial: %{vehicles: none}}}}) when none == %{},
    do: []

  defp hopper_carts(state) do
    store = state.entities.store

    if write_busy(state) != nil do
      []
    else
      for id <- Valimc.Entity.Spatial.vehicles(store.spatial),
          %{entity: e, body: %{type: "minecraft:hopper_minecart", data: %{enabled: true}}} <-
            [store.entries[id]],
          Tickets.simulated?(state.tickets, Grid.chunk_key(e.x, e.z)),
          do: {{state.key, id}, {e.x * 1.0, e.y * 1.0, e.z * 1.0}}
    end
  end

  @doc """
  The section's jukeboxes after its hoppers (VMC-032c6, `JukeboxBlockEntity.
  tick`), in the chunks that simulate. One whose `has_record` disagrees with
  its disc had a hopper put a disc in or take it out: it starts or stops the
  song as `setTheItem` would. A playing one counts its song's ticks, sends a
  note every second and stops a second after the song's length. Counting
  keeps the entry's revision.
  """
  def jukeboxes(%{containers: %{entries: entries}} = state) when map_size(entries) == 0,
    do: state

  def jukeboxes(state) do
    for {{x, _, z} = position, %{kind: :jukebox}} <- state.containers.entries,
        Tickets.simulated?(state.tickets, Grid.chunk_key(x, z)),
        reduce: state do
      state -> jukebox_tick(state, position)
    end
  end

  defp jukebox_tick(state, position) do
    entry = state.containers.entries[position]
    {disc} = entry.slots
    record = Valimc.Blocks.Jukebox.has_record?(Blocks.get(state.blocks, position))

    cond do
      record != (disc != nil) ->
        case Uses.jukebox_disc(state, position, entry, disc) do
          {:ok, state} -> state
          :error -> state
        end

      entry.song == nil ->
        state

      true ->
        {song, effects} = Valimc.Blocks.Jukebox.tick(entry.song)

        case Containers.put_holder(
               state.containers,
               position,
               entry.revision,
               %{song: song},
               false
             ) do
          {:ok, containers, _} ->
            state = %{state | containers: containers}
            Enum.each(effects, &jukebox_effect(state, position, &1))
            state

          _ ->
            state
        end
    end
  end

  # Its song ends.
  defp jukebox_effect(state, position, {:level_event, type, data}) do
    GameEvents.emit_at(:jukebox_stop_play, position, nil, Blocks.get(state.blocks, position))
    publish_level_events(state, [{position, type, data}])
  end

  # Every second it plays: the event allays dance to, and a note.
  defp jukebox_effect(state, {x, y, z} = position, :note) do
    GameEvents.emit_at(:jukebox_play, position, nil, Blocks.get(state.blocks, position))
    color = Valimc.Blocks.Jukebox.note_color(:rand.uniform(4) - 1)
    at = {x + 0.5, y + 1.2, z + 0.5}
    packet = Valimc.Protocol.Particles.spread("minecraft:note", at, {color, 0.0, 0.0}, 1.0, 0)
    Valimc.World.publish(route_key(state), {:sound, at, 32.0, packet})
  end

  # A hopper that may move reads the containers it faces and pulls from, which
  # rolls their loot (`RandomizableContainerBlockEntity.isEmpty`).
  defp roll_for_hoppers(%{block_entities: %{entries: kept}} = state, _reach)
       when map_size(kept) == 0,
       do: state

  defp roll_for_hoppers(state, reach) do
    for target <- reach,
        target_block = Rules.hopper_block(state, target),
        target_block != nil,
        at <- Valimc.Blocks.Chest.positions(target_block, target, &Rules.hopper_block(state, &1)),
        is_map_key(state.block_entities.entries, at),
        reduce: state do
      state -> Menus.unpack_loot(state, at, 0.0, :wait)
    end
  end

  # The cells of the containers that hoppers which may move push to and pull
  # from.
  defp hopper_reach(state, hoppers) do
    for {x, y, z} = position <- hoppers,
        %{kind: :hopper, cooldown: cooldown} = hopper when cooldown <= 1 <-
          [state.containers.entries[position]],
        block = read_block(state, position),
        Valimc.Blocks.Machine.kind(block) == :hopper and Valimc.Blocks.Machine.enabled?(block),
        {dx, dy, dz} = Valimc.Blocks.Machine.facing(block),
        {target, true} <- [
          {{x + dx, y + dy, z + dz}, not Valimc.Blocks.ItemTransfer.empty?(hopper)},
          {{x, y + 1, z}, not Valimc.Blocks.ItemTransfer.full?(hopper)}
        ],
        do: target
  end

  # The vehicles' chests they reach (VMC-046a3), the hopper minecarts' own
  # among them.
  defp hopper_vehicles(state, reach, carts) do
    if Cargo.any?(state) do
      areas =
        for {_, {x, y, z} = at} <- carts,
            area <- [{x, y, z, x, y + 0.5, z}, elem(Valimc.World.Hoppers.above(at), 1)],
            do: area

      Cargo.near(state, areas ++ reach)
    else
      {%{}, state}
    end
  end

  defp run_hoppers(state, hoppers, carts) do
    above = for {_, at} <- carts, do: elem(Valimc.World.Hoppers.above(at), 0)
    reach = hopper_reach(state, hoppers)
    state = roll_for_hoppers(state, above ++ reach)
    {vehicles, state} = hopper_vehicles(state, reach, carts)
    entries = state.containers.entries

    result =
      Valimc.World.Hoppers.tick(%{
        tick: state.game_tick,
        entries: entries,
        foreign: hopper_foreign(state, hoppers, above),
        block: &Rules.hopper_block(state, &1),
        items: hopper_items(state, hoppers, carts),
        vehicles: vehicles,
        carts: carts,
        hoppers: hoppers,
        ticked: state.hopper_ticked
      })

    ticked = Map.take(result.ticked, Map.keys(entries))

    with {:ok, state} <- Machines.foreign_containers(state, result.foreign),
         {:ok, store} <- take_hopper_items(state.entities.store, result.items),
         {:ok, containers, content} <-
           Rules.put_container_entries(state.containers, result.entries),
         {:ok, state} <- Composters.steps(state, result.composters) do
      state = %{
        state
        | containers: containers,
          hopper_ticked: ticked
      }

      state = if result.items == %{}, do: state, else: put_entities(state, store)

      state =
        Enum.reduce(result.vehicles, state, fn {ref, slots}, s -> Cargo.put(s, ref, slots) end)

      Machines.containers_moved(state, content)
    else
      _ ->
        Valimc.Data.Metrics.add(:hopper_refused)
        %{state | hopper_ticked: ticked}
    end
  end

  # The containers of sibling sections the hoppers face, and those at `above`:
  # a hopper reaches the block beside it, and the other half of a chest there.
  defp hopper_foreign(state, hoppers, above) do
    faced =
      for {x, y, z} = position <- hoppers,
          at_edge?(position),
          block = read_block(state, position),
          block != nil,
          {dx, dy, dz} = Valimc.Blocks.Machine.facing(block),
          target <- [{x + dx, y + dy, z + dz}, {x, y + 1, z}],
          do: target

    for target <- above ++ faced,
        at_edge?(target),
        target_block = Rules.hopper_block(state, target),
        target_block != nil,
        at <- Valimc.Blocks.Chest.positions(target_block, target, &Rules.hopper_block(state, &1)),
        key = route_of(state, at),
        key != state.key,
        entry = Rules.container_entry(state, at),
        entry != nil,
        into: %{},
        do: {at, entry}
  end

  @edge Grid.region_size() * 16 - 2
  defp at_edge?({x, _, z}), do: at_edge?(x) or at_edge?(z)
  defp at_edge?(v), do: Integer.mod(v, @edge + 2) < 2 or Integer.mod(v, @edge + 2) >= @edge

  # The items near the hoppers and minecarts, in entity order, in chunks that
  # simulate; none while a plan holds the store.
  defp hopper_items(state, hoppers, carts) do
    if planning?(state) do
      []
    else
      columns = MapSet.new(hoppers, fn {x, _, z} -> {x, z} end)
      corners = [{-0.125, -0.125}, {-0.125, 0.125}, {0.125, -0.125}, {0.125, 0.125}]

      # A minecart's reach: over it, and 0.25 beside it.
      areas =
        for {_, {x, y, z}} <- carts, do: {x - 0.75, y, z - 0.75, x + 0.75, y + 2.0, z + 0.75}

      corner = for {_, {x, _, z}} <- carts, do: {floor(x), floor(z)}

      # An item over a column stands within a block of it: the chunks
      # around the columns hold every candidate (VMC-081l).
      chunks =
        for {x, z} <- Enum.concat(columns, corner),
            dx <- [-1, 1],
            dz <- [-1, 1],
            uniq: true,
            do: Grid.chunk_key(x + dx, z + dz)

      near =
        for {id, %{entity: %{x: x, y: y, z: z}, stack: stack}} <-
              Store.in_chunks(state.entities.store, chunks, :item),
            Enum.any?(corners, fn {dx, dz} ->
              MapSet.member?(columns, {floor(x + dx), floor(z + dz)})
            end) or
              Enum.any?(areas, &Valimc.World.Hoppers.meets?({x, y, z, x, y, z}, wide(&1))),
            Tickets.simulated?(state.tickets, Grid.chunk_key(floor(x), floor(z))),
            do: %{id: id, x: x, y: y, z: z, stack: stack}

      Enum.sort_by(near, & &1.id)
    end
  end

  # `area` for an item's place: half its size more.
  defp wide({x0, y0, z0, x1, y1, z1}),
    do: {x0 - 0.125, y0 - 0.25, z0 - 0.125, x1 + 0.125, y1, z1 + 0.125}

  # Items the hoppers took: what is left of each (nil: all of it).
  defp take_hopper_items(store, taken) do
    Enum.reduce_while(taken, {:ok, store}, fn {id, stack}, {:ok, store} ->
      result =
        case store.entries[id] do
          %{kind: :item, revision: revision} when stack == nil ->
            Store.remove(store, store.epoch, id, revision)

          %{kind: :item, revision: revision} ->
            with {:ok, next, _} <- Store.replace(store, store.epoch, id, revision, stack),
                 do: {:ok, next}

          _ ->
            {:error, :missing_item}
        end

      case result do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  Apply what a section of this group did to this one (VMC-077j): its block
  rules' changes, entities it moved here, or a donor item to merge into
  `target` here. A move that cannot land goes back to `source` the same way.
  """
  def apply_sibling(state, {:entity_change, id, revision, change}) do
    # Prepared from this group's authoritative store with no owner boundary.
    {:ok, store} = Store.change_entry(state.entities.store, id, revision, change)
    # Its death drops are already resolved in the following entity records.
    {store, _deaths} = Store.take_deaths(store)
    put_entities(state, store)
  end

  # A vehicle of this section or a sibling is gone (VMC-046a2).
  def apply_sibling(state, {:strand, passengers, left}),
    do: Riding.strand(state, passengers, left)

  # A mob of the group did something to one of this section (VMC-097c).
  def apply_sibling(state, {:mob, uuid, effect}), do: Mobs.land(state, uuid, effect)

  # Something died near this section's catalyst (VMC-051e).
  def apply_sibling(state, {:bloom, position, at, charge}),
    do: Sculk.bloom(state, position, at, charge)

  # A wither killed something here (VMC-045b2b).
  def apply_sibling(state, {:wither_rose, at}), do: Rules.wither_rose(state, at)

  # Bees and hives of two sections (VMC-043j2).
  def apply_sibling(state, {:hive_enter, position, record, source}),
    do: Hives.take_in(state, position, record, source)

  def apply_sibling(state, {:hive_bee, record, change}), do: Hives.arrive(state, record, change)

  def apply_sibling(state, {:hive_empty, position, why}),
    do: Hives.empty(state, position, nil, why)

  def apply_sibling(state, {:hive_anger, box, players}), do: Hives.provoke(state, box, players)

  def apply_sibling(state, {:block_data, data}), do: BlockData.put(state, data)
  def apply_sibling(state, {:mob_drops, drops}), do: mob_drops(state, drops)
  def apply_sibling(state, {:led, id}), do: Riding.led(state, state.key, id)
  def apply_sibling(state, {:free_knots, positions}), do: Leashes.free_knots(state, positions)
  def apply_sibling(state, {:make_knots, positions}), do: Leashes.make_knots(state, positions)
  def apply_sibling(state, {:rules, part}), do: Rules.apply_rules(state, part)

  def apply_sibling(state, {:end_box, token}),
    do: %{state | permits: Permits.release(state.permits, token)}

  def apply_sibling(state, {:open_loot, position}),
    do: Menus.unpack_loot(state, position, 0.0, :wait)

  def apply_sibling(state, {:piston_pushes, pushes}), do: Items.push_own(state, pushes)
  def apply_sibling(state, {:shulker_push, push}), do: Items.displace_own(state, push)
  def apply_sibling(state, {:halo, message}), do: Valimc.World.LightHalo.handle(message, state)

  def apply_sibling(state, {:entities, source, records}) do
    {store, refused} =
      Enum.reduce(records, {state.entities.store, []}, fn record, {store, refused} ->
        with false <- Store.reserved_uuid?(store, record.uuid),
             {:ok, next, {_, id, _}} <- Store.create_record(store, state.key, record) do
          {live_body(next, id, record), refused}
        else
          _ -> {store, [record | refused]}
        end
      end)

    state
    |> put_entities(store)
    |> return_to(source, Enum.reverse(refused))
  end

  # A sibling's projectile hits a body here (VMC-037o).
  def apply_sibling(state, {:hurt, uuid, hit}), do: elem(hurt_entity(state, uuid, hit), 1)

  def apply_sibling(state, {:dragon_killed, uuid}),
    do: Valimc.World.Dragon.Arena.complete(state, uuid, Arena.arena_ops())

  def apply_sibling(state, {:arena_entries, entries}) do
    {:ok, entities} = BlockEntities.add(state.block_entities, entries)
    %{state | block_entities: entities}
  end

  def apply_sibling(%{arena: arena} = state, {:arena_crystal_destroyed, count, uuid})
      when arena != nil,
      do:
        Valimc.World.Dragon.Ritual.destroyed(
          %{state | arena: %{arena | alive_crystals: count, scan: 0}},
          uuid,
          Arena.arena_ops()
        )

  def apply_sibling(state, :arena_try_respawn),
    do: Valimc.World.Dragon.Ritual.try_respawn(state, Arena.arena_ops())

  def apply_sibling(state, {:arena_effect, effect}),
    do: Valimc.World.Dragon.Arena.effect(effect, state, Arena.arena_ops())

  # A sibling's hoppers' inserts into this section's containers (VMC-049a).
  def apply_sibling(state, {:hopper_inserts, inserts}),
    do: Machines.hopper_inserts(state, inserts)

  def apply_sibling(state, {:container_entries, expected, next, content}) do
    true = state.containers == expected
    Machines.containers_moved(%{state | containers: next}, content)
  end

  # What a copper golem of a sibling looks into and holds open (VMC-043m3).
  def apply_sibling(state, {:read_container, position}), do: Menus.read_container(state, position)
  def apply_sibling(state, {:golem_lids, lids}), do: Couriers.hold(state, lids)

  def apply_sibling(state, {:merge, source, target, donor}) do
    case ItemMerges.absorb(state.entities.store, state.key, target, donor) do
      {:ok, store} -> put_entities(state, store)
      :error -> return_to(state, source, [donor])
    end
  end

  # A change to the living mob `id` (`Valimc.Entity.EntityTag`'s patch).
  defp patch_mob(state, id, patch) do
    store = state.entities.store
    entry = store.entries[id]

    if Store.native_entry?(entry) do
      {:ok, {_, events, {at, row}}} = Native.mob_section_patch(entry.native, id, patch)
      put_entities(state, Store.native_change(store, id, at, row, events))
    else
      body = Valimc.Entity.EntityTag.apply(entry.body, patch)
      put_entities(state, Store.change_body(store, id, body))
    end
  end

  # The living mob `uuid` for a caller holding `epoch`.
  defp living_mob(state, epoch, uuid) do
    store = state.entities.store

    with true <- epoch == state.epoch or Error.retry(:stale_owner),
         nil <- write_busy(state),
         {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{kind: :mob, body: body} = entry <- store.entries[id] || {:error, :missing_item},
         true <- Valimc.Entity.Body.alive?(body) or {:error, :not_alive} do
      {:ok, store, id, entry}
    else
      {:retry, _} = busy -> {:error, busy}
      {:error, _} = error -> error
      _ -> {:error, :not_living}
    end
  end

  @doc """
  The one hurt path for a body of this section (VMC-037n): melee, explosions
  and projectiles hit through `Entity.Combat.hurt/3` (see it for `hit`). A
  death drops at once what `LivingEntity.dropAllDeathLoot` drops: its loot
  table's items (unless `mob_drops` is off) and a player kill's experience.
  `{{:ok, outcome}, state}` (`outcome` without the death) or `{error, state}`.
  """
  def hurt_entity(state, uuid, hit) do
    store = state.entities.store

    knot =
      with {:ok, {_, id, _}} <- Store.find(store, uuid),
           %{body: %Body{type: @knot} = body, entity: e} <- store.entries[id],
           do: {id, e, Tags.spared?(body.preserved, hit.source, hit[:attacker])}

    case knot do
      # A fence knot breaks (VMC-043c3, `BlockAttachedEntity.hurtServer`): its
      # mobs let go on their next tick.
      {_id, _e, true} ->
        {{:ok, %{hurt: false}}, state}

      {id, e, false} ->
        pos = {floor(e.x), floor(e.y), floor(e.z)}
        state = state |> remove_entry(id) |> Leashes.knot_sound(pos, "minecraft:item.lead.untied")
        {{:ok, %{hurt: true}}, state}

      _ ->
        Items.hurt_body(state, uuid, hit)
    end
  end

  # What the player fed it kills the mob (`Parrot.mobInteract`: a cookie),
  # as a player attack of `Float.MAX_VALUE`.
  defp slay(state, uuid, %{by: by, holder: holder}) do
    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 3.4028234663852886e38,
      attacker: by,
      direct: by,
      position: {holder.x, holder.y, holder.z}
    }

    elem(hurt_entity(state, uuid, hit), 1)
  end

  defp return_to(state, _source, []), do: state

  defp return_to(state, nil, records) do
    require Logger
    Logger.error("Entities lost between sections: #{inspect(Enum.map(records, & &1.uuid))}")
    state
  end

  defp return_to(state, source, records),
    do: %{state | sibling_effects: state.sibling_effects ++ [{source, {:entities, nil, records}}]}

  # A cross-section merge inside the group: the donor leaves here and merges
  # into `target` there, or comes back.
  defp merge_into_sibling(state, {_, sx, sz}, {id, revision}, target) do
    case Store.withdraw(state.entities.store, [{state.entities.store.epoch, id, revision}]) do
      {:ok, store, [donor]} ->
        Valimc.Data.Metrics.add(:item_cross_merges)
        effect = {{sx, sz}, {:merge, state.key, target, donor}}

        %{
          state
          | entities: %{state.entities | store: store},
            sibling_effects: state.sibling_effects ++ [effect]
        }

      _ ->
        state
    end
  end

  defp retry_rule_backlog(%{rule_backlog: []} = state), do: state

  defp retry_rule_backlog(state) do
    if write_busy(state) != nil do
      state
    else
      backlog = Enum.reverse(state.rule_backlog)

      Enum.reduce(backlog, %{state | rule_backlog: []}, fn input, acc ->
        elem(Rules.rule_run(acc, input), 0)
      end)
    end
  end

  # A transformer entry's loot (VMC-039b: a hoe tilling rooted dirt drops its
  # hanging roots), rolled for the block it transformed and popped by the
  # entry's drop strategy.
  defp transform_loot(state, {:transform, position, tool, face}, index, block) do
    entry = Valimc.Blocks.Transformers.entry(tool, index - 1)

    with table when is_binary(table) <- entry.loot,
         {:ok, stacks} <-
           Valimc.Blocks.Loot.block_drops(table, :rand.uniform(1 <<< 62), position, %{
             state: block,
             entity: true
           }) do
      pop =
        if entry.drop == "clicked_face",
          do: &Valimc.Entity.ItemDrop.pop_from_face(position, face, &1),
          else: &Valimc.Entity.ItemDrop.pop(position, &1)

      Rules.pop_items(state, stacks, pop)
    else
      _ -> state
    end
  end

  # `getMaxLocalRawBrightness`: a sky without a day is as bright as it is.
  defp place(state, {x, _, z} = cell) do
    brightness =
      with {sky, block} <- Blocks.light(state.blocks, cell),
           do: max(sky - (Valimc.World.Spawning.sky(state.dimension) || 0), block)

    structures =
      for {name, _box, _pieces} <- Map.get(state.structures, Grid.chunk_key(x, z), []),
          Valimc.World.Pois.in_structure?(state, cell, MapSet.new([name])),
          uniq: true,
          do: name

    %{brightness: brightness, structures: structures, raids: Map.values(state.raids)}
  end

  defp block_data_call(state, epoch, positions) do
    cond do
      epoch != state.epoch -> Error.retry(:stale_owner)
      not Enum.all?(positions, &in_region?(state, &1)) -> {:error, :invalid_block_query}
      absent_positions?(state, positions) -> Error.retry(:chunk_generating)
      true -> :ok
    end
  end

  defp absent_positions?(state, positions),
    do:
      RegionGeneration.any_absent?(
        state.generation,
        Enum.map(positions, fn {x, _, z} -> Grid.chunk_key(x, z) end)
      )

  defp want_positions(state, positions),
    do:
      RegionGeneration.urgent(
        state,
        positions |> Enum.map(fn {x, _, z} -> Grid.chunk_key(x, z) end) |> Enum.uniq()
      )

  defp item_request(epoch, from, state, work) do
    cond do
      epoch != state.epoch -> {:reply, Error.retry(:stale_owner), state}
      busy = write_busy(state) -> {:reply, {:error, busy}, state}
      true -> item_result(work.(), from, state)
    end
  end

  defp item_result({:ok, items, {epoch, id, revision}}, from, state) do
    reply = {:ok, {self(), epoch, id, revision}}

    if items == state.entities.store,
      do: {:reply, reply, state},
      else: commit_items(items, reply, from, state)
  end

  defp item_result({:ok, items}, from, state), do: commit_items(items, :ok, from, state)

  defp item_result({:ok, items, handles}, from, state) when is_list(handles) do
    handles = Enum.map(handles, fn {epoch, id, revision} -> {self(), epoch, id, revision} end)

    if items == state.entities.store,
      do: {:reply, {:ok, handles}, state},
      else: commit_items(items, {:ok, handles}, from, state)
  end

  defp item_result({:error, _} = error, _from, state), do: {:reply, error, state}

  # Store are adopted at once and the caller is answered at
  # once (D2); the next frame holds their records (VMC-077f).
  defp commit_items(items, reply, from, state) do
    state = publish_item_views(%{state | entities: %{state.entities | store: items}})

    {:noreply, finish_item_reply(state, from, reply)}
  end

  # Publishes the store's views between ticks; new entities get their tracker
  # here, so the spawn observers read and the frames that follow agree.
  @doc """
  The players standing in the section and their packets of this tick
  (`Valimc.Player.Host.track/1`): published with the entities' rows and
  frame.
  """
  def players(state, {views, frame}, targets \\ [], bodies \\ [], sensed \\ []) do
    frame = Map.merge(state.player_frame, frame, fn _, earlier, later -> earlier ++ later end)

    %{
      state
      | player_views: views,
        player_frame: frame,
        player_targets: targets,
        player_bodies: bodies,
        player_sensed: sensed
    }
  end

  @doc """
  The entities phase's end (VMC-077h, VMC-081i): the trackers of entities
  in simulated chunks or whose view changed tick once (a native mob's in
  its section), and the frame of their changes is published with the rows
  that changed. A section whose store and players did not change and that
  simulates nothing costs one comparison (VMC-077w: most of a flying
  player's view).
  """
  def track_entities(state) do
    case track(state) do
      {state, nil} -> state
      {state, pass} -> tracked(state, pass, [pass] |> Tracking.follow() |> hd())
    end
  end

  @doc """
  The first part of `track_entities/1`: `{state, pass}`, for `Tracking.follow/1`
  and then `tracked/3`, or `{state, nil}` where nothing is left to do.
  """
  def track(state) do
    store = state.entities.store

    simulated =
      if Tickets.simulating?(state.tickets), do: state.tickets.simulated, else: MapSet.new()

    tracking = state.entities.tracking
    players = {state.player_views, state.player_frame}

    if Tracking.idle?(tracking, store.views, players, simulated) do
      # Equal views may be another term (a state copied in by message):
      # the pass keeps these, so the next check compares by identity
      # (VMC-081j).
      state =
        case Tracking.same(tracking, store.views, state.player_views) do
          :same -> state
          {:rebased, tracking} -> %{state | entities: %{state.entities | tracking: tracking}}
        end

      {if(state.waypoints == %{}, do: state, else: Waypoints.publish(state)), nil}
    else
      native = store.native

      mask =
        if native != nil and MapSet.size(simulated) > 0,
          do: mask(state, :simulated),
          else: 0

      {tracking, pass} =
        Tracking.begin(tracking, store.views, players, store.ledger.outgoing, state.game_tick,
          simulated: simulated,
          native: native,
          mask: mask
        )

      {%{state | entities: %{state.entities | tracking: tracking}}, pass}
    end
  end

  @doc "The end of `track_entities/1`: the section publishes what `pass` found."
  def tracked(state, pass, followed) do
    {tracking, publication} = Tracking.finish(state.entities.tracking, pass, followed)
    :ok = Publication.publish(state.publication, state.epoch, tracking.tick, publication)

    Waypoints.publish(%{
      state
      | entities: %{state.entities | tracking: tracking},
        player_frame: %{}
    })
  end

  # Players' drops become entities here; a record that cannot (it left the
  # section, a duplicate uuid) is logged and dropped, never retried.
  # The entities a box edit part brings (an explosion's drops and primed
  # TNT) join the store in the edit's frame, or wait for a running plan.
  defp adopt_box_records(state, %{records: [_ | _] = records}) do
    if planning?(state),
      do: %{state | entities: %{state.entities | dropped: state.entities.dropped ++ records}},
      else: adopt_drops(state, records)
  end

  defp adopt_box_records(state, _grant), do: state

  # Water poured into a lit campfire puts it out (VMC-032c6d,
  # `CampfireBlock.placeLiquid`) with the extinguish sound for everyone.
  defp extinguished(state, {x, y, z} = position, before) do
    if Valimc.Blocks.Campfire.lit?(before) and
         not Valimc.Blocks.Campfire.lit?(Blocks.get(state.blocks, position)) do
      at = {x + 0.5, y + 0.5, z + 0.5}

      packet =
        Valimc.World.Sounds.packet(
          "minecraft:entity.generic.extinguish_fire",
          :block,
          at,
          :rand.uniform(1 <<< 62)
        )

      Valimc.World.publish(route_key(state), {:sound, at, 16.0, packet})
    end

    state
  end

  @doc """
  Finish packs (aquatic ones, wolves) across the group's sections before any member is
  published (`Native.mob_finalize/2`): each member's `finalizeSpawn`
  with its pack's shared data, in spawn order, on its section's level
  random; a schooling fish keeps the school its pack made (`school`).
  """
  def spawn_packs(sections, plan) do
    entries =
      for {key, {records, _, _}} <- plan,
          Map.has_key?(sections, key),
          record <- records,
          Map.has_key?(record, :spawn_pack),
          do: {key, record}

    if entries == [] do
      {sections, plan}
    else
      entries = Enum.sort_by(entries, fn {_, record} -> record.spawn_order end)
      keys = entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      slots = Map.new(Enum.with_index(keys))
      packs = entries |> Enum.map(&elem(&1, 1).spawn_pack) |> Enum.uniq()
      packs = Map.new(Enum.with_index(packs))

      randoms =
        for key <- keys,
            do: Map.fetch!(sections, key).ai_random || Valimc.Data.JavaRandom.create()

      private = [:spawn_pack, :spawn_order, :spawn_school]

      {:ok, {finished, randoms}} =
        Native.mob_finalize(
          for {key, record} <- entries do
            {slots[key], packs[record.spawn_pack], record.spawn_school,
             pack_biome(sections[key], record), Map.drop(record, private)}
          end,
          randoms
        )

      sections =
        Enum.reduce(Enum.zip(keys, randoms), sections, fn {key, random}, acc ->
          Map.update!(acc, key, &%{&1 | ai_random: random})
        end)

      finished =
        Map.new(finished, fn {record, school, made} ->
          record = if school, do: Map.put(record, :school, school), else: record
          {record.uuid, [record | made]}
        end)

      plan =
        Map.new(plan, fn {key, {records, discards, events}} ->
          records =
            Enum.flat_map(records, fn record ->
              Map.get(finished, record[:uuid], [record])
            end)

          {key, {records, discards, events}}
        end)

      {sections, plan}
    end
  end

  # The biome a wolf stands in, whose variant its pack gets (VMC-043g).
  defp pack_biome(state, %{type: "minecraft:wolf", x: x, y: y, z: z}) do
    {zoom_seed, _} = Valimc.World.Spec.client_info(Valimc.World.Spec.current(), state.dimension)
    name = Blocks.biome(state.blocks, zoom_seed, {floor(x), floor(y), floor(z)})
    name && Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", name)
  end

  defp pack_biome(_state, _record), do: nil

  @doc """
  A tick's natural spawning in this section (VMC-042a, `World.Spawning`):
  it adopts the records of the mobs that spawned (queued like drops while a
  plan runs), discards the mobs that despawn, unless a plan or a write is
  under way (they are checked again next tick), and restarts the idle time
  of those a player came near.
  """
  def spawned(state, records, discards) do
    {sections, plan} = spawn_packs(%{state.key => state}, %{state.key => {records, [], []}})
    state = sections[state.key]
    {records, _, _} = plan[state.key]

    state =
      cond do
        records == [] ->
          state

        planning?(state) ->
          %{state | entities: %{state.entities | dropped: state.entities.dropped ++ records}}

        true ->
          adopt_drops(state, records)
      end

    store = state.entities.store

    store =
      if discards == [] or write_busy(state) != nil,
        do: store,
        else:
          Enum.reduce(discards, store, fn id, store ->
            with %{revision: revision} <- store.entries[id],
                 {:ok, next} <- Store.remove(store, store.epoch, id, revision) do
              next
            else
              _ -> store
            end
          end)

    if discards == [] do
      %{state | entities: %{state.entities | store: store}}
    else
      publish_item_views(%{state | entities: %{state.entities | store: store}})
    end
  end

  defp planning(state), do: with(%{data: pending} <- Jobs.get(state.jobs, :plan), do: pending)

  # Entity handoffs name their ends by section key (VMC-077j); the other plans
  # check positions against this section's coordinates.
  defp container_metadata_affected?(containers, expected, edits) do
    Enum.any?(edits, fn {position, block} ->
      Map.has_key?(containers.entries, position) or Valimc.Blocks.block_entity(block) != nil or
        Valimc.Blocks.block_entity(expected[position]) != nil
    end)
  end

  # `opts`: `:drop`, how a removed shulker box drops (`ContainerSpills.add/4`),
  # and `:data`, what its item gives a placed block (`Section.BlockData.put/2`).
  defp start_container_blocks(state, from, batch, expected, reply, opts) do
    containers = state.containers
    items = state.entities.store
    key = state.key

    pending = %{
      kind: :container_blocks,
      reply: reply,
      batch: batch,
      data: opts[:data]
    }

    # A container's block change plans here, at once: a player's placement or
    # break is a plain call from its group (VMC-077i3) that cannot wait.
    result =
      with {:ok, change} <- ContainerLifecycle.plan(containers, key, expected, batch.edits),
           {:ok, next} <-
             ContainerSpills.add(items, key, change.removed, Keyword.get(opts, :drop, :loot)),
           do: {:ok, Map.put(change, :items, next)}

    job_done(:plan, Map.put(pending, :from, from), result, state)
  end

  # An edit of data alone changes no block.
  defp box_batch(state, edits) when edits == %{},
    do: {:ok, %BlockBatch{region: state.key, edits: %{}, chunks: [], frames: []}}

  defp box_batch(_state, edits), do: BlockBatch.prepare(edits)

  defp box_proposal(state, batch, plan, entities, spill),
    do:
      Rules.block_proposal(state, batch, Map.get(plan, :removed, []), entities, spill == :discard)

  defp box_plan(_state, _batch, _expected, spill) when spill in [false, :discard], do: {:ok, %{}}

  defp box_plan(state, batch, expected, true) do
    plan = %{expected: expected, batch: batch, items: state.entities.store}
    block_container_metadata(plan, state.containers, state.key)
  end

  # A block change with its containers' spill (`block_container_metadata/3`).
  # The spill's store first: the change's block rules add the drops of the
  # blocks they destroy (a door's other half, a torch) to it.
  defp updates(:known), do: :known
  defp updates(strict), do: not strict

  defp publish_spilling(state, batch, proposal, %{removed: _} = plan, updates) do
    state = %{state | entities: %{state.entities | store: plan.items}}
    state = Rules.publish_blocks(state, batch, proposal, false, updates)
    publish_item_views(%{state | containers: plan.containers})
  end

  defp publish_spilling(state, batch, proposal, _plan, updates),
    do: Rules.publish_blocks(state, batch, proposal, false, updates)

  defp block_container_metadata(plan, containers, key) do
    expected = Map.take(plan.expected, Map.keys(plan.batch.edits))

    affected = container_metadata_affected?(containers, expected, plan.batch.edits)

    if affected do
      with {:ok, change} <- ContainerLifecycle.plan(containers, key, expected, plan.batch.edits),
           {:ok, items} <- ContainerSpills.add(plan.items, key, change.removed) do
        {:ok,
         if(change.containers == containers,
           do: plan,
           else:
             Map.merge(plan, %{
               containers: change.containers,
               items: items,
               removed: change.removed
             })
         )}
      else
        error -> error
      end
    else
      {:ok, plan}
    end
  end

  @doc "Prepare one half of an authorized chest menu inside the owning group."
  def prepare_chest(state, position, unpack) do
    state = if unpack, do: Menus.unpack_loot(state, position, 0.0), else: state
    Menus.ensure_container(state, position)
  end

  defp unpack_to_break(state, position, block) do
    if Valimc.Blocks.Chest.single?(Valimc.Blocks.after_removal(block)),
      do: state,
      else: state |> Menus.unpack_loot(position, 0.0) |> BlockData.release(position)
  end

  # Live imported block entities of a chunk for its packet.
  defp preserved_entities(state, chunk) do
    preserved =
      case BlockEntities.in_chunk(state.block_entities, chunk) do
        [] ->
          []

        positions ->
          BlockEntities.chunk_entries(
            state.block_entities,
            chunk,
            positions,
            Blocks.get_many(state.blocks, positions)
          )
      end

    # Moving pistons' block entities (VMC-048b), with their update tags.
    pistons =
      for {{x, _, z} = position, moving} <- state.pistons,
          Grid.chunk_key(x, z) == chunk,
          do:
            {position, Valimc.Blocks.MovingPistons.type_id(),
             Valimc.Blocks.MovingPistons.update_tag(moving)}

    preserved ++
      pistons ++
      Containers.chunk_entities(state.containers, chunk, &Blocks.get(state.blocks, &1))
  end

  # A chunk's packet is encoded as job `{:encode, chunk}`; `encodes` holds the
  # callers waiting for it.
  defp start_encode(state, key) do
    if Jobs.running?(state.jobs, {:encode, key}) do
      state
    else
      # Section encoding is a short NIF call on the owner; packet assembly and
      # compression run in the worker from these immutable binaries.
      started = System.monotonic_time(:microsecond)

      # A generated chunk's first packet: its job encoded it (VMC-081c2).
      {encoded, entities} =
        case Blocks.prepared(state.blocks, key) do
          nil ->
            encoded = Blocks.encode(state.blocks, key)

            {encoded,
             if(encoded == :flat, do: %{}, else: Blocks.chunk_entities(state.blocks, key))}

          prepared ->
            prepared
        end

      preserved = preserved_entities(state, key)
      light = Blocks.light_image(state.blocks, key)
      sections_microseconds = System.monotonic_time(:microsecond) - started
      version = Map.get(state.versions, key, 0)
      threshold = Valimc.config(:compression_threshold)

      work = fn ->
        started = System.monotonic_time(:microsecond)

        packet =
          if encoded == :flat,
            do: Chunk.encode(key, %{}, light),
            else: Chunk.packet(encoded, entities, preserved, light)

        frame = Packets.frame(packet, threshold)
        Valimc.Data.Metrics.add(:chunks_encoded)

        Valimc.Data.Metrics.add(
          :chunk_encode_microseconds,
          sections_microseconds + System.monotonic_time(:microsecond) - started
        )

        frame
      end

      case start_job(state, {:encode, key}, work,
             slots: :chunk_encode,
             data: %{version: version}
           ) do
        {:ok, state} ->
          state

        {:error, _} ->
          send_after(state, {:retry_encode, key}, 10)
          state
      end
    end
  end

  # What a player does by hand waits out the plan that holds the slot (a
  # merge or a pickup, well under a millisecond): refused, its door would stay
  # shut or its boat in hand, and passed over, the held block would go against it.
  @by_hand [
    :menu,
    :bucket,
    :place_block,
    :place_pair,
    :mine_block,
    :destroy_block,
    :edit_blocks,
    :place_crystal,
    :place_vehicle,
    :place_stand,
    :hang,
    :lay_cushion,
    :use_frame,
    :touch_entity,
    :hurt_entity,
    :interact_entity,
    :interact_boat,
    :interact_knot,
    :name_entity,
    :merchant,
    :container_click,
    :brush,
    :wax,
    :reel
  ]
  @settle_ms 20

  @doc "`state` with its running plan adopted, when `message` is what a player does by hand."
  def settled(%{epoch: epoch} = state, message)
      when is_tuple(message) and elem(message, 0) in @by_hand do
    case Jobs.get(state.jobs, :plan) do
      nil ->
        state

      %{token: token} ->
        receive do
          {:resource, ^epoch, {:job, :plan, ^token, _} = report} ->
            {:noreply, state} = handle_info(report, state)
            state
        after
          @settle_ms -> state
        end
    end
  end

  def settled(state, _message), do: state

  ## Jobs (VMC-077g): one report, deadline and failure path for every kind.

  def handle_info({:job, kind, token, result}, state) do
    case Jobs.finish(state.jobs, kind, token) do
      {:ok, job, jobs} -> job_done(kind, job.data, result, %{state | jobs: jobs})
      :stale -> {:noreply, state}
    end
  end

  def handle_info({:job_deadline, kind, token}, state) do
    case Jobs.expire(state.jobs, kind, token) do
      {:ok, job, jobs} -> job_failed(kind, job.data, :timeout, %{state | jobs: jobs})
      :stale -> {:noreply, state}
    end
  end

  # A worker's monitor (`Valimc.World.Jobs`): one that ended without a report.
  def handle_info({:job_down, ref, reason}, state) do
    case Jobs.down(state.jobs, ref, reason) do
      {:ok, job, jobs} -> job_failed(job.kind, job.data, {:down, reason}, %{state | jobs: jobs})
      :none -> {:noreply, state}
    end
  end

  def handle_info(
        {:item_handoff_wake, token},
        %{entities: %{handoff: %{phase: :retry, token: token}}} = state
      ) do
    case start_job(
           state,
           :handoff,
           EntityHandoffDelivery.work(route_key(state), state.entities.store.ledger),
           supervisor: Valimc.TransferWorkers,
           link: true,
           deadline: 8000
         ) do
      {:ok, state} ->
        {:noreply, %{state | entities: %{state.entities | handoff: %{phase: :delivering}}}}

      {:error, _} ->
        {:noreply, schedule_handoff_retry(state, 250)}
    end
  end

  def handle_info(
        {:item_handoff_wake, token},
        %{entities: %{handoff: %{phase: :ready_clear, token: token} = ack}} = state
      ) do
    if write_busy(state) != nil do
      {:noreply, schedule_handoff_clear(state, ack.receipt, 100)}
    else
      case Plans.plan_item_change(:item_handoff_clear, ack.receipt, nil, state) do
        {:noreply, next} ->
          {:noreply, %{next | entities: %{next.entities | handoff: %{phase: :clearing}}}}

        {:reply, _, next} ->
          {:noreply, schedule_handoff_clear(next, ack.receipt, 100)}
      end
    end
  end

  # A player is about to break a creaking heart (VMC-043m4).
  def handle_info({:halo, message}, state),
    do: {:noreply, Valimc.World.LightHalo.handle(message, state)}

  def handle_info({:item_handoff_wake, _}, state), do: {:noreply, state}

  # A player's act this section's mobs react to (`Region.mob_event/2`).
  def handle_info({:mob_event, event}, state),
    do: {:noreply, %{state | mob_events: Enum.take(state.mob_events ++ [event], -64)}}

  # A wither killed a player here (VMC-045b2b).
  def handle_info({:wither_rose, at}, state), do: {:noreply, Rules.wither_rose(state, at)}

  def handle_info(:light_retry, state),
    do: {:noreply, Valimc.World.LightUpdates.start(%{state | light_retry: false})}

  def handle_info({:retry_encode, key}, state) do
    if Map.has_key?(state.encodes, key),
      do: {:noreply, start_encode(state, key)},
      else: {:noreply, state}
  end

  # Generation (VMC-075, VMC-077n): full chunks, failures, retries and wants.
  def handle_info({:generated, _scheduler, fulls}, state),
    do: {:noreply, RegionGeneration.received(state, fulls)}

  def handle_info({:generation_failed, chunks, reason}, state),
    do: {:noreply, RegionGeneration.generation_failed(state, chunks, reason)}

  def handle_info(:generation_retry, state), do: {:noreply, RegionGeneration.retry(state)}

  def handle_info({:ticket, holder, type, chunks}, state) do
    chunks = for chunk <- chunks, Grid.region_key(chunk) == state.key, do: chunk
    tickets = Tickets.put(state.tickets, holder, type, chunks, state.game_tick)
    same = Tickets.same_chunks?(state.tickets, tickets)
    state = %{state | tickets: tickets}
    {:noreply, if(same, do: state, else: RegionGeneration.pump(state))}
  end

  def handle_info(:unwanted, state), do: {:noreply, %{state | unwanted: true}}

  # What the section watches went down (`SectionMonitor`).
  def handle_info({{:section_down, _}, ref, :process, pid, _}, state) do
    with :error <- Tickets.down(state.tickets, ref),
         :error <- RegionGeneration.down(state, ref) do
      viewer_down(state, ref, pid)
    else
      {:ok, %Tickets{} = tickets} -> {:noreply, %{state | tickets: tickets}}
      {:ok, state} -> {:noreply, state}
    end
  end

  def handle_info({:storage_durable, seq}, state), do: durable(state, seq)

  # A frame that may be torn: only the log's recovery and a reload continue.
  def handle_info({:storage_failed, _owner, _seq, reason}, state),
    do: {:stop, {:storage_failed, reason}, state}

  def handle_info({:checkpointed, ref, seq, result}, state),
    do:
      {:noreply, %{state | storage: RegionStorage.checkpointed(state.storage, ref, seq, result)}}

  # `/save-all`: a checkpoint once its frames are appended (`/save-off` pauses them).
  def handle_info({:save, :force}, state) do
    state = commit(%{state | storage: RegionStorage.request_checkpoint(state.storage)})
    {:noreply, maybe_checkpoint(state)}
  end

  # A bed or respawn anchor a player used went off (VMC-040a): sent by the
  # player's session to this section after its callback, so the group's
  # players (the user too) are hit through their sessions as by TNT.
  def handle_info({:explode, %Explosion{} = explosion}, state),
    do: {:noreply, Shots.explode(state, explosion)}

  # What a player's enchantment does in the world or to another (VMC-008c4), sent by its
  # session to the section it happens in after its callback.
  def handle_info({:enchanted, who, at, action, by}, state),
    do: {:noreply, Enchanted.act(state, who, at, action, by)}

  def handle_info({:enchanted, whom, action, by}, state),
    do: {:noreply, Enchanted.on(state, whom, action, by)}

  # A mace's smash knockback (VMC-037q), sent by the attacking player's
  # session to the target's section after its callback: the group's bodies
  # are pushed here, its players through their sessions.
  def handle_info({:smash, %Valimc.World.Smash{} = smash}, state),
    do: {:noreply, Shots.smash_knockback(state, smash)}

  # A player's effects as its body goes (VMC-037p): `Mobs.removal_effects/4`.
  def handle_info({:effect_removal, at, height, actions}, state),
    do: {:noreply, Mobs.removal_effects(state, at, height, actions)}

  # Infested's silverfish from a hurt player (VMC-037p).
  def handle_info({:infested, at, velocities}, state) do
    spawns =
      for v <- velocities,
          do: {nil, {:spawn_mob, "minecraft:silverfish", at, %{velocity: v, hurt_sound: true}}}

    {:noreply, Enum.reduce(spawns, state, &Mobs.mob_spawns/2)}
  end

  def handle_info({:container_unsubscribe, connection, ref, actor}, state) do
    left = ContainerViewers.unregister(state.container_viewers, connection, ref)

    {:noreply,
     GameEvents.acting(fn -> actor end, fn -> Rules.apply_container_viewers(state, left) end)}
  end

  def handle_info(_, state), do: {:noreply, state}

  # A container viewer went down.
  defp viewer_down(state, ref, pid),
    do:
      {:noreply,
       Rules.apply_container_viewers(
         state,
         ContainerViewers.down(state.container_viewers, pid, ref)
       )}

  defp box_in_region?(state, {x0, _, z0} = min, {x1, _, z1} = max),
    do: owns?(state, min) and owns?(state, max) and x0 <= x1 and z0 <= z1

  # A position of this region (generated or not) within the build height.
  defp owns?(state, {x, y, z}),
    do:
      Grid.region_key(Grid.chunk_key(x, z)) == state.key and
        Chunk.valid_y?(y)

  defp box_absent?(state, {x0, _, z0}, {x1, _, z1}) do
    chunks =
      for cx <- Integer.floor_div(x0, 16)..Integer.floor_div(x1, 16),
          cz <- Integer.floor_div(z0, 16)..Integer.floor_div(z1, 16),
          do: {cx, cz}

    RegionGeneration.any_absent?(state.generation, chunks)
  end

  defp fence(state, positions),
    do: Map.new(positions, &{section(&1), Map.get(state.section_revisions, section(&1), 0)})

  defp fence_current?(_state, :any), do: true
  defp fence_current?(state, revision) when is_integer(revision), do: revision == state.revision

  defp fence_current?(state, fence) when is_map(fence),
    do: Enum.all?(fence, fn {s, rev} -> Map.get(state.section_revisions, s, 0) == rev end)

  # Writes are acknowledged in queue order (the writer is FIFO). Release the
  # head write's effects, then everything that waited on it.
  defp reply_item(nil, _), do: :ok
  defp reply_item({:deliver, pid}, message), do: Valimc.Player.PlayerList.deliver(pid, message)
  defp reply_item(from, reply), do: GenServer.reply(from, reply)

  defp finish_item_reply(state, from, reply) do
    reply_item(from, reply)
    state
  end

  # A travelled entity (its destination found) moves once this owner's item
  # plans and outgoing intent are free.
  defp travel_item(
         %{entities: %{portal: %{target: target, uuid: uuid}}, jobs: %{entries: entries}} = state
       )
       when not is_map_key(entries, :plan) and state.entities.store.ledger.outgoing == nil and
              state.entities.persistent do
    state = %{state | entities: %{state.entities | portal: nil}}

    # A vehicle goes with the players on it (VMC-046a4).
    case Riding.travel(state, uuid, target) do
      :mobs -> travel_alone(state, uuid, target)
      state -> state
    end
  end

  defp travel_item(state), do: state

  defp travel_alone(state, uuid, target) do
    deadline = System.monotonic_time(:millisecond) + 250

    case EntityPortals.arrival(state.entities.store, route_key(state), uuid, target) do
      :gone ->
        state

      {:local, step} ->
        steps = [step | Riding.rider_steps(state, [step])]

        {:reply, _, next} =
          handle_call({:publish_item_motion, state.epoch, steps, deadline}, nil, state)

        next

      {:handoff, destination, step} ->
        steps = [step | Riding.rider_steps(state, [step])]

        if local_destination?(state, destination) do
          Plans.move_to_sibling(state, destination, steps)
        else
          case Plans.plan_item_change(
                 :item_handoff_out,
                 {destination, steps, deadline},
                 nil,
                 state
               ) do
            {:noreply, next} -> next
            {:reply, _, next} -> next
          end
        end
    end
  end

  # A handoff leaves only once its outgoing ledger record is durable: callers
  # reach this through `resume_handoff/1`, except at load.
  defp resume_handoff(state),
    do: {:effect, {:resume_item_handoff, state.entities.store.ledger.outgoing}}

  # `receipt` is the destination's `{sequence, digest, result}`.
  defp schedule_handoff_clear(state, receipt, delay) do
    token = make_ref()
    timer = send_after(state, {:item_handoff_wake, token}, delay)
    handoff = %{phase: :ready_clear, receipt: receipt, token: token, timer: timer}
    %{state | entities: %{state.entities | handoff: handoff}}
  end

  # A plan's end (VMC-081d): the native mobs a handoff carried left with it
  # (`Store.sync_native/1`), or take back their state before the tick.
  defp native_plan_done(%{entities: %{store: %{native: nil}}} = state, _result), do: state

  defp native_plan_done(state, result) do
    if state.native_departing != [] do
      kept = if match?({:write, _, _}, result), do: state.native_departing, else: []
      :ok = Native.mob_section_settle(state.entities.store.native.ref, kept)
    end

    %{state | native_departing: []}
  end

  defp item_plan_failed(state, pending) do
    state =
      if Map.get(pending, :kind) == :item_handoff_clear,
        do: %{state | entities: %{state.entities | handoff: nil}},
        else: state

    wait_durable(state, [resume_handoff(state)])
  end

  @doc """
  After a tick at game tick `tick` (VMC-077e): expire timed tickets, and
  `{:unload, state}` once the owner has had no ticket and no work in flight for
  `region_unload_delay_ms` (`{:ok, state}` until then), or at once where it was
  loaded for the log alone. A world without a path
  keeps its regions, having nowhere to save them, and so does `/save-off`, as
  vanilla's `noSave` keeps its chunks.
  """
  def lifecycle(state, tick, now) do
    state = %{state | tickets: Tickets.expire(state.tickets, tick)}

    # Every five seconds, the ticks of chunks that left simulation freeze.
    state =
      if rem(tick, 100) == 0,
        do: %{
          state
          | scheduled_ticks: ScheduledTicks.freeze(state.scheduled_ticks, state.tickets.simulated)
        },
        else: state

    cond do
      not Tickets.empty?(state.tickets) ->
        {:ok, %{state | idle_since: nil, unwanted: false}}

      busy?(state) ->
        {:ok, %{state | idle_since: nil}}

      state.idle_since == nil ->
        {:ok, %{state | idle_since: now}}

      (state.unwanted or
         now - state.idle_since >= Valimc.config(:region_unload_delay_ms, state.key)) and
        Valimc.config(:world_path, state.key) != nil and Valimc.World.Saving.auto?() ->
        {:unload, state}

      true ->
        {:ok, state}
    end
  end

  # Work that an unload would cut short: queued or planned writes, jobs,
  # generation, waiting calls, open containers and box edit locks.
  # A job's result (`Valimc.World.Jobs`), by kind.
  defp job_done(:light_frames, job, frames, state),
    do: {:noreply, Valimc.World.LightUpdates.done(state, job, frames)}

  defp job_done(:dragon_pillars, _job, {:ok, plans}, state),
    do: {:noreply, %{state | arena_pillars: plans}}

  defp job_done(:dragon_pillars, _job, _error, state),
    do: {:noreply, %{state | arena_retry: state.game_tick + 20}}

  defp job_done(:cooking, job, {:ok, plan}, state),
    do: {:noreply, accept_cooking_plan(state, job, plan)}

  defp job_done(:cooking, _job, {:error, _}, state) do
    Valimc.Data.Metrics.add(:cooking_plan_failures)
    {:noreply, retry_cooking(state, 1000)}
  end

  # A crater job ended (VMC-050a): the next waiting craters start.
  defp job_done(:explosion, _job, _result, state), do: {:noreply, Shots.start_craters(state)}

  defp job_done(:loot_locate, job, result, state),
    do: {:noreply, Menus.loot_located(state, job.position, result)}

  # A merchant's exploration map found (or not) its structure: its draw runs
  # again with the answer (VMC-044b2).
  defp job_done(:trade_locate, _job, result, state) do
    found =
      case result do
        {:ok, {x, y, z}} -> {x, y, z}
        _ -> nil
      end

    case state.trade_waiting do
      [waiting | rest] ->
        {:locate, tag, _radius, _skip} = waiting.search
        waiting = %{waiting | answers: [{tag, found} | waiting.answers]}
        {:noreply, Merchants.waiting_draw(%{state | trade_waiting: rest}, waiting)}

      [] ->
        {:noreply, state}
    end
  end

  defp job_done(:mob_locate, job, result, state),
    do: {:noreply, %{state | mob_located: {{job.uuid, job.request}, result}}}

  defp job_done(:portal, job, {:ok, target}, state),
    do:
      {:noreply,
       travel_item(%{
         state
         | entities: %{state.entities | portal: %{target: target, uuid: job.uuid}}
       })}

  defp job_done(:portal, job, :none, state),
    do: {:noreply, Shots.travelled(state, job.uuid)}

  defp job_done(:portal, job, other, state) do
    require Logger
    Logger.warning("Item portal destination unavailable: #{inspect(other, limit: 12)}")
    {:noreply, Shots.travelled(state, job.uuid)}
  end

  # A planned durable mutation, by what it plans.
  defp job_done(:plan, %{kind: :container_blocks} = pending, result, state) do
    with {:ok, %{containers: containers, removed: removed, items: items}} <- result,
         {:ok, proposal} <- Rules.block_proposal(state, pending.batch, removed) do
      # The contents drop in this region: nothing another owner acts on. The
      # spill's store first, as in `:mine_block`: the block rules add the
      # drops of the blocks this change breaks (a torch on a furnace) to it.
      state = %{state | entities: %{state.entities | store: items}}
      state = Rules.publish_blocks(state, pending.batch, proposal)
      state = BlockData.put(%{state | containers: containers}, pending.data)
      reply = if pending.reply == :ok, do: :ok, else: {:ok, state.revision}
      commit_items(state.entities.store, reply, pending.from, state)
    else
      {:error, _} = error ->
        GenServer.reply(pending.from, error)
        {:noreply, item_plan_failed(state, pending)}
    end
  end

  defp job_done(:plan, pending, result, state) do
    # An immediate group explosion may interrupt the ordinary planning fence.
    # Reject its copied store instead of overwriting the newly resolved hits.
    result =
      cond do
        Map.has_key?(pending, :base_store) and
            not Store.same?(pending.base_store, state.entities.store) ->
          {:error, {:retry, :stale_item_plan}}

        pending.acceptance_deadline != nil and
            System.monotonic_time(:millisecond) >= pending.acceptance_deadline ->
          {:error, :expired_item_step}

        true ->
          result
      end

    state = native_plan_done(state, result)

    case result do
      {:write, items, reply} ->
        # Only handoffs add or withdraw native mobs (VMC-081d).
        items =
          if Map.get(pending, :kind) in [:item_handoff_in, :item_handoff_out],
            do: Store.sync_native(items),
            else: items

        # What the owner changed since the plan copied the store still goes
        # into a frame.
        items = Store.adopt(items, state.entities.store)
        state = %{state | entities: %{state.entities | store: items}}
        # A cleared handoff is over once adopted; the next one starts from its
        # resume. A rejected merge's donor is back: it waits before trying again.
        state =
          case {pending.kind, reply} do
            {:item_handoff_clear, {:ok, :rejected}} ->
              next = System.monotonic_time(:millisecond) + 1000
              %{state | entities: %{state.entities | handoff: nil, cross_next: next}}

            {:item_handoff_clear, _} ->
              %{state | entities: %{state.entities | handoff: nil}}

            _ ->
              state
          end

        state = publish_item_views(state)
        {:noreply, wait_durable(state, [{:reply, pending.from, reply}, resume_handoff(state)])}

      {:reply, reply} ->
        {:noreply, wait_durable(state, [{:reply, pending.from, reply}, resume_handoff(state)])}

      {:error, _} = error ->
        reply_item(pending.from, error)
        {:noreply, item_plan_failed(state, pending)}
    end
  end

  defp job_done({:encode, key}, job, frame, state) do
    if job.version == Map.get(state.versions, key, 0) do
      {waiters, encodes} = Map.pop(state.encodes, key, [])
      for from <- waiters, do: GenServer.reply(from, frame)
      state = %{state | encodes: encodes}

      if job[:dated] do
        # Its leaves have counted anew since (`Rules.apply_blocks/5`).
        {:noreply, state}
      else
        # Connections read a published frame without asking (VMC-077e).
        :ets.insert(state.publication, {{:frame, key}, frame})
        {:noreply, %{state | cache: Map.put(state.cache, key, frame)}}
      end
    else
      Valimc.Data.Metrics.add(:stale_chunk_results_discarded)
      {:noreply, start_encode(state, key)}
    end
  end

  defp job_done(:handoff, _job, {:ok, sequence, digest, result}, state),
    do: {:noreply, schedule_handoff_clear(state, {sequence, digest, result}, 0)}

  defp job_done(:handoff, _job, {:error, _}, state) do
    Valimc.Data.Metrics.add(:item_handoff_retries)
    {:noreply, schedule_handoff_retry(state, 250)}
  end

  # A job that overran its deadline (`:timeout`, killed) or died (`{:down, reason}`).
  defp job_failed(:light_frames, job, _reason, state),
    do: {:noreply, Valimc.World.LightUpdates.failed(state, job)}

  defp job_failed({:encode, key}, _job, reason, state) do
    {waiters, encodes} = Map.pop(state.encodes, key, [])
    for from <- waiters, do: GenServer.reply(from, {:error, {:encoder_failed, reason}})
    {:noreply, %{state | encodes: encodes}}
  end

  defp job_failed(:dragon_pillars, _job, _reason, state),
    do: {:noreply, %{state | arena_retry: state.game_tick + 20}}

  defp job_failed(:handoff, _job, _reason, state) do
    Valimc.Data.Metrics.add(:item_handoff_retries)
    {:noreply, schedule_handoff_retry(state, 250)}
  end

  # A plan has adopted nothing yet: its caller may retry.
  defp job_failed(:plan, pending, _reason, state) do
    reply_item(pending.from, Error.retry(:item_plan_failed))
    {:noreply, item_plan_failed(state, pending)}
  end

  # Its mobs' pending paths give up on their own (`Navigation.receive/1`).
  defp job_failed(:loot_locate, job, reason, state),
    do: job_done(:loot_locate, job, {:error, reason}, state)

  defp job_failed(:trade_locate, job, reason, state),
    do: job_done(:trade_locate, job, {:error, reason}, state)

  defp job_failed(:mob_locate, job, reason, state),
    do: job_done(:mob_locate, job, {:error, reason}, state)

  defp job_failed(:explosion, _job, reason, state) do
    require Logger
    Logger.warning("Explosion craters failed: #{inspect(reason, limit: 12)}")
    {:noreply, Shots.start_craters(state)}
  end

  defp job_failed(:portal, job, reason, state) do
    require Logger
    Logger.warning("Item portal destination failed: #{inspect(reason, limit: 12)}")
    {:noreply, Shots.travelled(state, job.uuid)}
  end

  defp job_failed(:cooking, _job, reason, state) do
    Valimc.Data.Metrics.add(
      if reason == :timeout, do: :cooking_timeouts, else: :cooking_plan_failures
    )

    {:noreply, retry_cooking(state, 100)}
  end

  defp retry_cooking(state, ms) do
    retry_at = System.monotonic_time(:millisecond) + ms
    %{state | cooking: %{state.cooking | seen: nil, retry_at: retry_at}}
  end

  @doc """
  Why the section does not unload now (diagnostics, VMC-081c1): `"ticket
  TYPES"`, the first work in flight that keeps it (`"busy …"`), or `"idle"`.
  """
  def unload_blocker(state) do
    cond do
      not Tickets.empty?(state.tickets) ->
        types = state.tickets.entries |> Map.keys() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
        "ticket " <> Enum.join(Enum.sort(types), "+")

      RegionStorage.busy?(state.storage) ->
        "busy storage"

      Jobs.busy?(state.jobs) ->
        kinds =
          for {kind, _} <- state.jobs.entries,
              do: if(is_tuple(kind), do: elem(kind, 0), else: kind)

        "busy jobs " <> Enum.join(Enum.uniq(Enum.map(kinds, &to_string/1)), "+")

      state.entities.handoff != nil or state.entities.portal != nil ->
        "busy items"

      map_size(state.encodes) > 0 ->
        "busy encodes"

      RegionGeneration.busy?(state.generation) ->
        if state.generation.deferred_count > 0,
          do: "busy generation calls",
          else: "busy generation wants"

      map_size(state.container_viewers.views) > 0 or map_size(state.permits.entries) > 0 ->
        "busy containers"

      true ->
        "idle"
    end
  end

  defp busy?(state) do
    RegionStorage.busy?(state.storage) or Jobs.busy?(state.jobs) or
      state.entities.handoff != nil or state.entities.portal != nil or
      map_size(state.encodes) > 0 or
      RegionGeneration.busy?(state.generation) or
      map_size(state.container_viewers.views) > 0 or map_size(state.permits.entries) > 0
  end

  def terminate(reason, state) do
    if pending = planning(state), do: reply_item(pending.from, Error.retry(:item_plan_failed))
    Jobs.stop_all(state.jobs)

    # A clean stop (unload, shutdown) cuts the last frame and leaves a
    # checkpoint being written, which waits for it (`RegionStorage.written/1`),
    # so nothing of the region stays in the log. Replies
    # still waiting on a frame (a failed one, or any after a crash) learn its
    # outcome is uncertain; a retry resolves it.
    state =
      if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason),
        do: save_now(state, detach: true),
        else: state

    for {:reply, from, _} <-
          state.storage.waits ++ Enum.flat_map(Map.values(state.storage.in_flight), & &1),
        not match?({:deliver, _}, from),
        do: reply_item(from, Error.retry(:item_commit_uncertain))

    :ok
  end

  # A stuck arrow or trident, or a loyal trident returning to `actor`
  # (VMC-037q).
  defp takeable?(%Body{type: type, data: %{in_ground: true, shake: 0}}, _actor)
       when type in ["minecraft:arrow", "minecraft:spectral_arrow", "minecraft:trident"],
       do: true

  defp takeable?(%Body{type: "minecraft:trident", data: %{returning: true, owner: owner}}, actor),
    do: owner != nil and owner.uuid == actor.uuid

  defp takeable?(_body, _actor), do: false

  # Those among `records` that ride sit on what they name as they come in; the
  # rows that show it are read again.
  defp show_riders(state, records) do
    boats = Enum.any?(records, &is_map_key(&1, :mount))
    state = if boats, do: CarriedBoats.settle(state, []), else: state
    store = state.entities.store
    riders = for %{mob: %{vehicle: <<_::128>> = on}, uuid: uuid} <- records, do: {uuid, on}

    # On a boat or a minecart its own row names it.
    beside =
      for {uuid, on} <- riders,
          id = store.uuids[on],
          not Store.native_entry?(store.entries[id]),
          do: uuid

    state = if beside == [], do: state, else: Riding.sync(state)
    store = state.entities.store
    read = Enum.uniq(beside ++ for({_, on} <- riders, do: on))

    changed =
      Enum.reduce(read, store, fn uuid, store ->
        with id when id != nil <- store.uuids[uuid],
             %{native: ref} when ref != nil <- store.entries[id],
             {:ok, {_, events, {at, row}}} <- Native.mob_section_patch(ref, id, %{}),
             do: Store.native_change(store, id, at, row, events),
             else: (_ -> store)
      end)

    if changed == store, do: state, else: put_entities(state, changed)
  end
end
