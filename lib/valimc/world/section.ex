defmodule Valimc.World.Section do
  @moduledoc """
  What the parts of a section's data (`Valimc.World.RegionData`) share: its
  keys and blocks, its entity store and the views published of it, the stores
  of its group's other sections, its background jobs and the planning slot.
  Every function takes the section's state in its owner's process.
  """
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Body, ExperienceOrbs, Publication, Store, Tracking}
  alias Valimc.Native
  alias Valimc.Player.Advancements
  alias Valimc.Player.Advancements.Events
  alias Valimc.Player.Statistics
  alias Valimc.World.{Blocks, Chunk, GameEvents, Jobs, RegionGeneration}
  alias Valimc.World.Scoreboard.{Feed, Names}
  alias Valimc.World.Section.Fleet

  @doc "The section's routing key `{dimension, sx, sz}`."
  def route_key(%{dimension: dimension, key: {sx, sz}}), do: {dimension, sx, sz}

  @doc false
  # Start background work `kind` on the job table; its reports carry the epoch.
  def start_job(state, kind, work, opts) do
    epoch = state.epoch
    section = route_key(state)
    owner = self()

    # The report goes to the section's group when the work is done: the one
    # that started it may have handed the section on and retired (VMC-077y).
    reply_to = fn ->
      with {pid, _, _} <- Valimc.World.Directory.lookup(section), do: pid, else: (_ -> owner)
    end

    case Jobs.start(
           state.jobs,
           kind,
           work,
           [wrap: &{:resource, epoch, &1}, reply_to: reply_to] ++ opts
         ) do
      {:ok, jobs, _job} -> {:ok, %{state | jobs: jobs}}
      {:error, _} = error -> error
    end
  end

  def create_body(state, record) do
    case Store.create_record(state.entities.store, state.key, record) do
      {:ok, store, _} -> put_entities(state, store)
      _ -> state
    end
  end

  # The owning group's authoritative stores, including this callback's changes.
  def group_stores(state) do
    [{state.key, state.entities.store}] ++
      for {key, %{entities: store}} <- state.siblings, key != state.key, do: {key, store}
  end

  @doc """
  Those of `group_stores/1` that hold a vehicle or a body others stand
  against, this one first: a group of a wide view has many sections and
  few of these.
  """
  def fleet(%{fleet: %Fleet{held: held}} = state) do
    own = if fleet?(state.entities.store), do: [{state.key, state.entities.store}], else: []

    own ++
      for key <- held,
          key != state.key,
          %{^key => %{entities: store}} <- [state.siblings],
          do: {key, store}
  end

  def fleet(state), do: for({_, store} = held <- group_stores(state), fleet?(store), do: held)

  @doc "Whether `store` holds one."
  def fleet?(%{spatial: %{vehicles: vehicles, solids: solids}}),
    do: map_size(vehicles) > 0 or map_size(solids) > 0

  @doc """
  The section's `:simulated` chunks as a 64-bit mask, or those of them that
  are `:present` (generated). They change with tickets and generation, so the
  tick keeps them (`remember_masks/1`).
  """
  def mask(state, which) do
    %{simulated: simulated, present: present} = masks(state)
    if which == :simulated, do: simulated, else: present
  end

  @doc "The section's `:simulated` chunks, each with the one tick a tick owes it."
  def owing(state), do: masks(state).owing

  def remember_masks(state), do: %{state | masks: masks(state)}

  defp masks(%{tickets: %{simulated: of}, generation: %{absent: absent}} = state) do
    case state.masks do
      %{of: ^of, absent: ^absent} = masks ->
        masks

      _ ->
        %{
          of: of,
          absent: absent,
          owing: Map.from_keys(MapSet.to_list(of), 1),
          simulated: Valimc.Entity.NativeMobs.simulated_mask(state.key, of),
          present:
            Valimc.Entity.NativeMobs.simulated_mask(state.key, MapSet.difference(of, absent))
        }
    end
  end

  @doc """
  Those of `group_stores/1` of this section and the eight around it, this one
  first. What entities do to each other reaches no further than the 128
  blocks of a section, while a group may have hundreds of them.
  """
  def near_stores(state) do
    [
      {state.key, state.entities.store}
      | for key <- beside(state.key), %{^key => %{entities: store}} <- [state.siblings] do
          {key, store}
        end
    ]
  end

  defp beside({sx, sz}),
    do: for(dx <- -1..1, dz <- -1..1, {dx, dz} != {0, 0}, do: {sx + dx, sz + dz})

  @doc "The entities of `near_stores/1`."
  def near_entries(state),
    do: Enum.flat_map(near_stores(state), fn {_, store} -> Map.to_list(store.entries) end)

  @doc "Those of `near_stores/1` that `fleet/1` has."
  def near_fleet(%{fleet: %Fleet{} = fleet} = state) do
    around =
      for key <- Fleet.around(fleet, state.key),
          %{^key => %{entities: store}} <- [state.siblings],
          do: {key, store}

    if fleet?(state.entities.store),
      do: [{state.key, state.entities.store} | around],
      else: around
  end

  def near_fleet(state), do: for({_, store} = held <- near_stores(state), fleet?(store), do: held)

  @doc "The group's other sections whose stores a plan holds."
  def busy_siblings(%{busy: %MapSet{} = busy} = state),
    do:
      if(MapSet.size(busy) == 0,
        do: [],
        else:
          for(key <- Enum.sort(busy), key != state.key, is_map_key(state.siblings, key), do: key)
      )

  def busy_siblings(state),
    do: for({key, %{busy: true}} <- state.siblings, key != state.key, do: key)

  @doc """
  The group's stores that may hold an entity in `chunks`, this one first: those
  of their sections and, for one that waits to be handed over, those beside.
  """
  def stores_of(state, chunks) do
    keys =
      for {sx, sz} <- chunks |> Enum.map(&Grid.region_key/1) |> Enum.uniq(),
          dx <- -1..1,
          dz <- -1..1,
          uniq: true,
          do: {sx + dx, sz + dz}

    own = if state.key in keys, do: [{state.key, state.entities.store}], else: []

    own ++
      for key <- Enum.sort(keys),
          key != state.key,
          %{^key => %{entities: store}} <- [state.siblings],
          do: {key, store}
  end

  @placement %Valimc.Physics.CollisionContext{kind: :entity, placement: true}

  @doc """
  Whether a body that keeps blocks out (`Entity.blocksBuilding`: a living
  one, a vehicle, lit TNT, a falling block, a crystal) stands where `block`
  would at `position` (`isUnobstructed`, VMC-097b). Players are their
  sessions'.
  """
  def obstructed?(state, {x, y, z} = position, block) do
    {cx, cz} = Grid.chunk_key(x, z)
    chunks = MapSet.new(for dx <- -1..1, dz <- -1..1, do: {cx + dx, cz + dz})

    boxes =
      for {_, store} <- stores_of(state, chunks),
          kind <- [:mob, :object, :still],
          {_, %{body: body, entity: e}} <- Store.in_chunks(store, chunks, kind),
          blocks_building?(body),
          {x0, y0, z0, x1, y1, z1} = box <- [Body.box(body, {e.x * 1.0, e.y * 1.0, e.z * 1.0})],
          x0 < x + 1 and x1 > x and y0 < y + 2 and y1 > y and z0 < z + 1 and z1 > z,
          do: box

    boxes != [] and Valimc.Physics.Kernel.obstructs?(block, position, @placement, boxes)
  end

  @blocking ~w(minecraft:tnt minecraft:falling_block minecraft:end_crystal)
  defp blocks_building?(%{type: "minecraft:armor_stand"} = body),
    do: not match?(%{data: %{marker: true}}, body)

  defp blocks_building?(%{type: type} = body),
    do: type in @blocking or Valimc.Data.EntityTypes.living?(type) or Body.vehicle?(body)

  def group_entries(state),
    do: Enum.flat_map(group_stores(state), fn {_, store} -> Map.to_list(store.entries) end)

  def group_entry(state, id, allow_busy \\ false) do
    Enum.find_value(group_stores(state), fn {key, store} ->
      case store.entries[id] do
        nil ->
          nil

        entry ->
          if allow_busy or key == state.key or not state.siblings[key].busy,
            do: {key, store, entry}
      end
    end)
  end

  @doc "The store id of entity `uuid` anywhere in the group, or nil."
  def group_id(state, uuid) do
    Enum.find_value(group_stores(state), fn {_, store} ->
      case Store.find(store, uuid) do
        {:ok, {_, id, _}} -> id
        _ -> nil
      end
    end)
  end

  def change_group_entry(state, _key, _store, _id, :keep), do: state

  def change_group_entry(state, key, store, id, change) do
    revision = store.entries[id].revision
    {:ok, next} = Store.change_entry(store, id, revision, change)

    if key == state.key do
      put_entities(state, next)
    else
      # Resolve drops once too: a later explosion must see them. The same
      # records and reserved ids enter the sibling before the next operation.
      {next, deaths} = Store.take_deaths(next)
      {state, deaths} = mourn(state, deaths)
      records = Enum.flat_map(deaths, &death_records(state, &1))
      state = strand(state, key, deaths)

      {records, next} =
        Enum.map_reduce(records, next, fn record, store ->
          {:ok, store, {_, spawned, _}} = Store.create_record(store, key, record)
          {Map.put(record, :entity_id, spawned), store}
        end)

      state = put_in(state.siblings[key].entities, next)
      state = sibling_effect(state, key, {:entity_change, id, revision, change})

      state =
        if records == [], do: state, else: sibling_effect(state, key, {:entities, nil, records})

      untie(state, deaths)
    end
  end

  # The knots of broken boats' leads (VMC-097b).
  defp untie(state, deaths) do
    knots = for {%{knot: pos}, _} <- deaths, do: pos
    __MODULE__.Leashes.free_knots(state, knots)
  end

  def sibling_effect(state, key, effect) do
    if Map.has_key?(state.siblings, key),
      do: %{state | sibling_effects: state.sibling_effects ++ [{key, effect}]},
      else: state
  end

  # The section key (`state.key`'s kind) of a cell.
  def route_of(state, {x, _, z}) do
    {_, sx, sz} = Grid.section(state.dimension, Grid.chunk_key(x, z))
    {sx, sz}
  end

  # `dropFromLootTable` (the owner's random stands in for the world's random
  # sequence of the table) and `ExperienceOrb.award`, where the mob died.
  defp drop_death(store, state, death) do
    tell_owner(death)

    Enum.reduce(death_records(state, death), store, fn record, acc ->
      case Store.create_record(acc, state.key, record) do
        {:ok, next, _} -> next
        {:error, _} -> acc
      end
    end)
  end

  defp tell_owner({%{mourner: _} = death, _position}), do: Valimc.World.Mourning.tell(death)
  defp tell_owner(_death), do: :ok

  # A broken vehicle's (VMC-046a1): its item, then what its chest held.
  defp death_records(_state, {%{drops: drops}, position}) do
    Enum.flat_map(drops, fn
      {:item, stack} ->
        if Valimc.World.GameRules.get(:entity_drops), do: [fallen(position, stack)], else: []

      # `spawnAtLocation` where it died (a charged creeper's heads).
      {:drop, stack} ->
        [fallen(position, stack)]

      # `spawnAtLocation` off a wall (VMC-051c1), its game rules read already.
      {:item_at, at, stack} ->
        if Valimc.World.GameRules.get(:entity_drops), do: [fallen(at, stack)], else: []

      # The same, nothing hurting it for some ticks (VMC-034r).
      {:item_at, at, stack, ticks} ->
        if Valimc.World.GameRules.get(:entity_drops),
          do: [Map.update!(fallen(at, stack), :motion, &%{&1 | spared: ticks})],
          else: []

      # `Block.popResource` (an armour stand's, VMC-051c2).
      {:pop, cell, stack} ->
        if Valimc.World.GameRules.get(:block_drops),
          do: [Valimc.Entity.ItemDrop.pop(cell, stack)],
          else: []

      # `ContainerEntity.chestVehicleRemoved`.
      {:scatter, stack} ->
        if Valimc.World.GameRules.get(:entity_drops),
          do: Valimc.World.ContainerSpills.scatter(position, stack),
          else: []

      {:loot, data} ->
        for true <- [Valimc.World.GameRules.get(:entity_drops)],
            {_, stack} <- Enum.sort(__MODULE__.Cargo.loot(data, position, 0.0, fn -> nil end)),
            record <- Valimc.World.ContainerSpills.scatter(position, stack),
            do: record
    end)
  end

  # The one place every death passes once: a player's kill counts here too.
  defp death_records(state, {death, {x, y, z} = position}) do
    drops = Valimc.World.GameRules.get(:mob_drops)
    death = Map.put(death, :position, position)

    # The killing blow's player killed it; the kill's credit may be another's.
    Statistics.award(death[:slayer], {:killed, Valimc.Data.EntityTypes.id(death.type)})

    if death.killer do
      Statistics.award(death.killer, :mob_kills)
      Feed.kill(death.killer, holder(death), :mob)
      Events.killed(death, state.dimension)
    end

    stacks =
      with true <- drops and death.loot_table != nil and not death.loot.baby,
           seed = loot_seed(death),
           # Who died and by whose hand is for the tables of packs (VMC-053r4b).
           loot = Map.merge(death.loot, Map.take(death, [:type, :uuid, :killer])),
           # The killing player's luck (`withLuck`).
           {:ok, stacks} <-
             Valimc.Blocks.Loot.entity_drops(death.loot_table, seed, death.position, loot,
               luck: Map.get(death, :luck, 0.0)
             ) do
        stacks
      else
        _ -> []
      end

    # Its equipment as it fell (`dropCustomDeathLoot`, VMC-043b).
    stacks = if drops, do: stacks ++ Map.get(death, :equipment, []), else: stacks
    # What it carried falls whatever the rules say (`dropEquipment`).
    stacks = stacks ++ Map.get(death, :carried, [])

    items =
      for {stack, age} <-
            Enum.map(stacks, &{&1, 0}) ++ if(drops, do: lasting(death.type), else: []) do
        [vx, vz] = for _ <- 1..2, do: :rand.uniform_real()

        %{
          uuid: :crypto.strong_rand_bytes(16),
          x: x,
          y: y,
          z: z,
          stack: stack,
          motion: %Valimc.Entity.ItemMotionState{
            velocity: {vx * 0.2 - 0.1, 0.2, vz * 0.2 - 0.1},
            pickup_delay: 10,
            age: age
          }
        }
      end

    orbs = if drops, do: ExperienceOrbs.drop(death.position, death.experience), else: []

    items ++ orbs
  end

  # A table draws at random unless the mob names its seed.
  defp loot_seed(death) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    if death[:loot_seed] in [nil, 0], do: seed, else: death.loot_seed
  end

  # An item thrown up a little where `spawnAtLocation` leaves it.
  defp fallen({x, y, z}, stack) do
    [vx, vz] = for _ <- 1..2, do: :rand.uniform_real()
    velocity = {vx * 0.2 - 0.1, 0.2, vz * 0.2 - 0.1}
    motion = %Valimc.Entity.ItemMotionState{velocity: velocity, pickup_delay: 10}
    %{uuid: :crypto.strong_rand_bytes(16), x: x, y: y, z: z, stack: stack, motion: motion}
  end

  # A wither's star, which stays twice as long (`setExtendedLifetime`,
  # VMC-045b2a), with the age it starts at.
  defp lasting("minecraft:wither"), do: [{Valimc.Protocol.ItemStack.new("nether_star"), -6000}]
  defp lasting(_type), do: []

  defp holder(%{type: type, uuid: uuid}) do
    name = Valimc.Text.translatable(Valimc.Data.EntityTypes.fetch(type).description)
    Names.entity_holder(type, uuid, name)
  end

  def put_entities(state, store) when store == state.entities.store, do: state

  # Every hurt path's deaths drop here, as `LivingEntity.die` drops them.
  def put_entities(state, store) do
    state = %{state | entities: %{state.entities | store: store}}
    if store.deaths == [], do: publish_item_views(state), else: drop_deaths(state)
  end

  # The deaths of the mobs' own ticks and timers (burning, drowning, a
  # fall) drop at the end of the entity phase.
  def drop_deaths(%{entities: %{store: %{deaths: []}}} = state), do: state

  def drop_deaths(state) do
    {store, deaths} = Store.take_deaths(state.entities.store)
    state = strand(state, state.key, deaths)
    {state, deaths} = mourn(state, deaths)
    store = Enum.reduce(deaths, store, &drop_death(&2, state, &1))
    untie(publish_item_views(%{state | entities: %{state.entities | store: store}}), deaths)
  end

  # Every death is heard (VMC-051e, `ENTITY_DIE`), by catalysts first: the
  # nearest takes its experience and blooms, in its own section.
  defp mourn(state, deaths) do
    Enum.map_reduce(deaths, state, fn {death, {x, y, z} = at} = dead, state ->
      # What only left its riders behind did not die, nor did a frame that lost
      # its item or its wall.
      unless is_map_key(death, :riders) or is_map_key(death, :quiet),
        do: GameEvents.emit(:entity_die, at, fn -> dead_source(death) end)

      state = state |> rose(death, at) |> witness(death)

      case is_map_key(death, :charge) && GameEvents.catalyst(at) do
        {key, position} ->
          if death.charge > 0,
            do: Advancements.trigger(death.killer || death.slayer, :kill_mob_near_sculk_catalyst)

          effect = {:bloom, position, {floor(x), floor(y + 0.5), floor(z)}, death.charge}
          state = %{state | sibling_effects: state.sibling_effects ++ [{key, effect}]}
          {{%{death | experience: 0}, at}, state}

        _ ->
          {dead, state}
      end
    end)
    |> then(fn {deaths, state} -> {state, deaths} end)
  end

  # The villagers of the group's other sections a murdered one saw last
  # (`tellWitnessesThatIWasMurdered`).
  defp witness(state, %{witnesses: {murderer, seen}}) do
    for uuid <- seen,
        id = group_id(state, uuid),
        {_, _, %{body: %{type: "minecraft:villager"}}} <- [group_entry(state, id)],
        reduce: state,
        do: (state ->
               Valimc.World.Section.Shots.native_effect(state, id, {:witnessed, murderer}) ||
                 state)
  end

  defp witness(state, _death), do: state

  # What a wither kills leaves a wither rose (VMC-045b2b), in the section it
  # died in.
  defp rose(state, %{foe: foe}, at) do
    with id when id != nil <- group_id(state, foe),
         {_, _, %{body: %{type: "minecraft:wither"}}} <- group_entry(state, id, true) do
      {x, y, z} = at
      cell_key = route_of(state, {floor(x), floor(y), floor(z)})
      key = if is_map_key(state.siblings, cell_key), do: cell_key, else: state.key
      %{state | sibling_effects: state.sibling_effects ++ [{key, {:wither_rose, at}}]}
    else
      _ -> state
    end
  end

  defp rose(state, _death, _at), do: state

  # `by` who struck down what is no mob (`SculkShriekerBlockEntity.getLastDamagingEntity`).
  defp dead_source(death) do
    by = GameEvents.attacker(death[:by])

    %{
      uuid: death.uuid,
      kind: death[:type],
      id: nil,
      player: by && by.player,
      by: by,
      spectator: false,
      careful: false,
      dampens: false
    }
  end

  # The riders of vehicles that are gone lose them (VMC-046a2,
  # `Section.Riding.strand/3`), in the vehicle's section.
  defp strand(state, key, deaths) do
    effects =
      for {%{riders: riders} = death, position} <- deaths do
        left = %{gone: true, vehicle: death.uuid, position: position, size: {0.0, 0.0}}
        {key, {:strand, riders, left}}
      end

    if effects == [],
      do: state,
      else: %{state | sibling_effects: state.sibling_effects ++ effects}
  end

  # Whether entities moving to section `destination` go there directly: it is
  # a section of this group and no plan holds either store (a plan's result
  # replaces its store whole).
  def local_destination?(state, {dimension, sx, sz}) do
    dimension == state.dimension and write_busy(state) == nil and
      match?(%{busy: false}, state.siblings[{sx, sz}]) and {sx, sz} != state.key
  end

  def read_block(state, position) do
    if in_region?(state, position), do: Blocks.get(state.blocks, position)
  end

  # A chunk not generated yet is outside, like a neighbour region's (VMC-075).
  def in_region?(state, {x, y, z}) do
    chunk = Grid.chunk_key(x, z)

    Grid.region_key(chunk) == state.key and Chunk.valid_y?(y) and
      not RegionGeneration.absent?(state.generation, chunk)
  end

  @doc """
  Why a new durable mutation cannot start now: the planning slot is taken
  (`{:retry, :item_storage_busy}`). `nil` when it may start.
  """
  def write_busy(state), do: if(planning?(state), do: {:retry, :item_storage_busy})

  def publish_item_views(state) do
    store = state.entities.store

    {tracking, publication} =
      Tracking.pass(
        state.entities.tracking,
        store.views,
        {state.player_views, %{}},
        store.ledger.outgoing,
        state.entities.tracking.tick,
        native: store.native
      )

    :ok = Publication.publish(state.publication, state.epoch, tracking.tick, publication)
    %{state | entities: %{state.entities | tracking: tracking}}
  end

  # A transient live body crosses only an in-process adoption. Durable
  # records and the cross-owner handoff ledger keep their existing codecs.
  def live_body(store, id, record),
    do:
      Store.restore_live(
        store,
        id,
        Map.get(record, :spawn_body),
        Map.get(record, :entity_counters, %{})
      )

  @doc """
  What was dropped or awarded comes into the section, or into the one beside
  it whose ground it is over (a furnace's experience goes to its player).
  """
  def adopt_drops(state, records) do
    {own, beyond} =
      Enum.split_with(records, fn %{x: x, z: z} ->
        key = route_of(state, {floor(x), 0, floor(z)})
        key == state.key or not Map.has_key?(state.siblings, key)
      end)

    state =
      beyond
      |> Enum.group_by(&route_of(state, {floor(&1.x), 0, floor(&1.z)}))
      |> Enum.reduce(state, fn {key, records}, state ->
        sibling_effect(state, key, {:entities, nil, records})
      end)

    items =
      Enum.reduce(own, state.entities.store, fn record, items ->
        case Store.create_record(items, state.key, record) do
          {:ok, next, {_, id, _}} ->
            live_body(next, id, record)

          {:error, reason} ->
            require Logger
            Logger.warning("Player drop not adopted: #{inspect(reason)}")
            items
        end
      end)

    publish_item_views(%{state | entities: %{state.entities | store: items}})
  end

  @doc "Publish level events (`{cell, type, data}`) to the section's viewers (VMC-042b: spawner blocks)."
  def publish_level_events(state, events),
    do: Valimc.World.publish(route_key(state), {:level_events, events})

  @doc false
  def planning?(state), do: Jobs.running?(state.jobs, :plan)

  # `spawnAtLocation`: stacks a mob lets go, where it stands (with the launch
  # its AI drew, or a fresh one).
  def mob_drops(state, drops) do
    records =
      for drop <- drops do
        {{x, y, z}, stack, velocity} =
          case drop do
            {at, stack} ->
              [vx, vz] = for _ <- 1..2, do: :rand.uniform_real()
              {at, stack, {vx * 0.2 - 0.1, 0.2, vz * 0.2 - 0.1}}

            three ->
              three
          end

        %{
          uuid: :crypto.strong_rand_bytes(16),
          x: x,
          y: y,
          z: z,
          stack: stack,
          motion: %Valimc.Entity.ItemMotionState{velocity: velocity, pickup_delay: 10}
        }
      end

    adopt_drops(state, records)
  end

  # The record of the mob a mob becomes, from its section (VMC-081d), at
  # its entity's place; the first mob on it waits for that one.
  def converted(%{native: ref}, id, uuid, to, special, {x, y, z}) when ref != nil do
    with {:ok, record} <- Native.mob_section_convert(ref, id, uuid, to, special) do
      Native.mob_section_hand_over(ref, id, uuid)
      {:ok, %{record | x: x, y: y, z: z}}
    end
  end

  def converted(_entry, _id, _uuid, _to, _special, _position), do: :error

  @doc "The player first on a mob that became `record` gets on that one (VMC-046f2)."
  def remount(state, %{body: %{players: [{player, _, _} | _]}, entity: e}, record) do
    onto = %{uuid: record.uuid, position: {record.x, record.y, record.z}}
    effect = {:remount, player, e.uuid, Map.put(onto, :dimension, state.dimension)}
    %{state | sibling_effects: state.sibling_effects ++ [{:players, effect}]}
  end

  def remount(state, _entry, _record), do: state

  # A dragon's head/cloud can lie in a sibling even before its root moves.
  def create_group_body(state, %{x: x, z: z} = record) do
    key = Grid.region_key(Grid.chunk_key(x, z))

    cond do
      key == state.key ->
        create_body(state, record)

      match?(%{busy: false}, state.siblings[key]) ->
        store = state.siblings[key].entities

        # Only what the group sees of it until its section makes it: a
        # native section would keep the mob now and refuse it then.
        case Store.create_record(%{store | native: nil}, key, record) do
          {:ok, next, {_, id, _}} ->
            state = put_in(state.siblings[key].entities, %{next | native: store.native})
            state = %{state | fleet: state.fleet && Fleet.mark(state.fleet, key, true)}
            sibling_effect(state, key, {:entities, nil, [Map.put(record, :entity_id, id)]})

          _ ->
            state
        end

      true ->
        state
    end
  end

  def send_after(state, message, delay),
    do: Process.send_after(self(), {:resource, state.epoch, message}, delay)

  def resume_item_handoff(%{entities: %{store: %{ledger: %{outgoing: nil}}}} = state),
    do: %{state | entities: %{state.entities | handoff: nil}}

  def resume_item_handoff(%{entities: %{handoff: nil}} = state),
    do: schedule_handoff_retry(state, 0)

  def resume_item_handoff(state), do: state

  def schedule_handoff_retry(state, delay) do
    token = make_ref()
    timer = send_after(state, {:item_handoff_wake, token}, delay)
    %{state | entities: %{state.entities | handoff: %{phase: :retry, token: token, timer: timer}}}
  end

  # Section fencing (VMC-064): each 16x16x16 section remembers the region revision
  # of its last edit. An observation's fence holds those values for the sections
  # it read, so only edits to those sections stale it.
  def section({x, y, z}),
    do: {Integer.floor_div(x, 16), Integer.floor_div(y, 16), Integer.floor_div(z, 16)}

  def valid_block_query?(positions, revision),
    do: valid_fence?(revision) and valid_block_positions?(positions, 0)

  # `:any`, a region-wide revision, or a section fence from an observation.
  defp valid_fence?(:any), do: true
  defp valid_fence?(revision) when is_integer(revision), do: revision >= 0

  defp valid_fence?(fence) when is_map(fence) and map_size(fence) <= 128,
    do:
      Enum.all?(fence, fn
        {{cx, sy, cz}, rev} ->
          is_integer(cx) and is_integer(sy) and is_integer(cz) and is_integer(rev)

        _ ->
          false
      end)

  defp valid_fence?(_), do: false

  defp valid_block_positions?([], _), do: true

  defp valid_block_positions?([{x, y, z} | rest], count)
       when count < 128 and is_integer(x) and is_integer(y) and is_integer(z) do
    abs(x) < 30_000_000 and abs(z) < 30_000_000 and abs(y) <= 1_000_000 and
      valid_block_positions?(rest, count + 1)
  end

  defp valid_block_positions?(_, _), do: false

  def remove_entry(state, id) do
    store = state.entities.store

    with %{revision: revision} <- store.entries[id],
         {:ok, store} <- Store.remove(store, store.epoch, id, revision) do
      put_entities(state, store)
    else
      _ -> state
    end
  end

  def take(items, epoch, id, revision, nil), do: Store.remove(items, epoch, id, revision)

  def take(items, epoch, id, revision, remainder) do
    with {:ok, next, _} <- Store.replace(items, epoch, id, revision, remainder),
         do: {:ok, next}
  end
end
