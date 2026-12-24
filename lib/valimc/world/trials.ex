defmodule Valimc.World.Trials do
  @moduledoc """
  A group's trial spawners (VMC-034u), which tick after its sections. What one
  does is `Valimc.World.TrialSpawner`'s; here it is done in the world.

  A section keeps its spawners in `state.trials`: `blocks` by position, each
  the machine its block entity's compound says (read again only when that
  changed) with what only memory holds of it, where each of its mobs was last
  seen (`sight`); and `leaving`, mobs to be taken away. The compound is what
  is saved: a tick that changed the machine writes it, with the block, into the
  same frame, so nothing but the compound has to survive a restart or a
  section's move to another group. A section without spawners costs a
  comparison a tick.

  A mob between two sections, or whose section holds it back while it plans, is
  not in the world for a few ticks: it counts as where it was until it is missed
  for longer (`@patience`).
  """
  import Valimc.World.Section, only: [mob_drops: 2, publish_level_events: 2]
  alias Valimc.Blocks.{BlockEntityTypes, Loot, TrialConfig}
  alias Valimc.Data.{Blocks, EntityTypes, Float32, Grid, JavaRandom, NBT, PlayerPose, UUID}
  alias Valimc.Entity.{Body, Mob, OminousItemSpawner, Store, TrialMob}
  alias Valimc.Native

  alias Valimc.World.{
    BlockEntities,
    Clock,
    GameEvents,
    GameRules,
    RandomSequences,
    RegionData,
    Scoreboard,
    Sounds,
    Spawning,
    SpawnInputs,
    Spec,
    Tickets,
    TrialSpawner
  }

  alias Valimc.World.Blocks, as: Cells
  alias Valimc.World.Section.Rules

  @type_id BlockEntityTypes.type_named("minecraft:trial_spawner")
  # `{state, ominous}` of every state of the block, and back.
  @faces (for id <- Blocks.states("trial_spawner"), into: %{} do
            properties = Map.new(Blocks.properties(id))
            {id, {properties["trial_spawner_state"], properties["ominous"] == "true"}}
          end)
  @states Map.new(@faces, fn {id, face} -> {face, id} end)

  # Ticks a mob may be out of sight: one just loaded or made, and one that was
  # there the tick before.
  @patience %{new: 40, known: 5}
  @bad_omen Valimc.Data.EffectTypes.id("bad_omen")
  @trial_omen Valimc.Data.EffectTypes.id("trial_omen")

  ## A section's spawners

  @doc "The fresh `trials` of a section."
  def new, do: %{seen: %{}, blocks: %{}, leaving: []}

  @doc "Block entities for the spawners that appeared with `changes`."
  def born(entities, changes) do
    new =
      for {position, block} <- changes,
          is_map_key(@faces, block),
          BlockEntities.live(entities, position, block) == nil,
          into: %{},
          do: {position, {@type_id, elem(BlockEntities.encode_nbt({:compound, %{}}), 1)}}

    BlockEntities.fill(entities, new)
  end

  defp sync(%{block_entities: %{entries: entries}, trials: %{seen: seen}} = resource)
       when entries === seen,
       do: resource

  defp sync(%{block_entities: %{entries: entries}, trials: trials} = resource) do
    blocks =
      for {position, %{type: @type_id, nbt: nbt}} <- entries, into: %{} do
        case trials.blocks do
          %{^position => %{nbt: ^nbt} = known} -> {position, known}
          known -> {position, read(nbt, known[position])}
        end
      end

    %{resource | trials: %{trials | seen: entries, blocks: blocks}}
  end

  # A spawner whose compound an egg or a command changed keeps what memory
  # holds of it.
  defp read(nbt, known) do
    {:ok, {:compound, fields}} = NBT.read(nbt)
    machine = TrialSpawner.read(fields)

    machine =
      if known,
        do: %{machine | shown: known.machine.shown, falling: known.machine.falling},
        else: machine

    %{nbt: nbt, fields: fields, machine: machine, sight: if(known, do: known.sight, else: %{})}
  end

  @doc """
  A spawn egg on the spawner at `position` (`setEntityId`, `setEntityData`): it
  starts over with the mob `entity` says, and its viewers see it.
  """
  def set(state, position, entity) do
    block = Cells.get(state.blocks, position)

    with {:compound, fields} <-
           BlockEntities.tag(state.block_entities, position, block) || {:compound, %{}},
         fields = TrialConfig.override(fields, entity),
         {:ok, entities} <-
           BlockEntities.write(state.block_entities, position, @type_id, {:compound, fields}) do
      state = turn(%{state | block_entities: entities}, position, {"inactive", ominous?(block)})
      Rules.publish_block_entity(state, position)
      {:ok, state}
    end
  end

  defp ominous?(block), do: elem(Map.fetch!(@faces, block), 1)

  # The section with the spawner's block showing `face`, `{state, ominous}`.
  defp turn(state, position, face) do
    to = Map.fetch!(@states, face)

    case Cells.get(state.blocks, position) do
      ^to ->
        state

      block ->
        edit = {:edit, position, block, to, nil, [:updates]}
        elem(Rules.rule_run(state, %{actions: [edit]}), 0)
    end
  end

  ## The group's tick

  @doc "The spawners' part of tick `time`; `ops` as `Valimc.World.Listening`'s."
  def tick(state, time, ops) do
    state =
      Enum.reduce(state.sections, state, fn {key, %{resource: resource}}, acc ->
        case sync(resource) do
          ^resource -> acc
          synced -> put(acc, key, synced)
        end
      end)

    spawners =
      for {key, %{resource: %{trials: %{blocks: blocks}} = resource}} <- state.sections,
          blocks != %{},
          {{x, _, z} = position, _} <- blocks,
          Tickets.simulated?(resource.tickets, Grid.chunk_key(x, z)),
          do: {key, position}

    spawners
    |> Enum.sort()
    |> Enum.reduce(state, fn {key, position}, acc -> run(acc, key, position, time, ops) end)
    |> leave(ops)
  end

  # Only what memory holds of a spawner changed: nothing the log reads.
  defp put(state, key, resource),
    do: %{state | sections: Map.update!(state.sections, key, &%{&1 | resource: resource})}

  defp run(state, key, position, time, ops) do
    resource = state.sections[key].resource
    entry = resource.trials.blocks[position]

    case @faces[Cells.get(resource.blocks, position)] do
      {_, _} = face ->
        sight = look(state, position, entry)
        random = random(state)

        world = %{
          state: state,
          key: key,
          at: position,
          ops: ops,
          updated: false,
          sight: sight
        }

        {machine, _, random, world} =
          TrialSpawner.tick(entry.machine, position, face, level(state, time), {random, world})

        world.state |> keep(world, entry, machine) |> put_random(random)

      nil ->
        state
    end
  end

  # The level's random, which the group's spawning draws from too.
  defp random(%{spawning: %{random: random}}), do: random
  defp random(_state), do: JavaRandom.create()

  defp put_random(%{spawning: %{random: _}} = state, random),
    do: put_in(state.spawning.random, random)

  defp put_random(state, _random), do: state

  # The spawner after its tick: in memory, and its compound where that changed.
  defp keep(state, world, entry, machine) do
    sight = Map.take(world.sight, machine.mobs)
    next = %{entry | machine: machine, sight: sight}

    cond do
      not TrialSpawner.same?(machine, entry.machine) ->
        fields = TrialSpawner.write(entry.fields, machine)

        world.ops.within.(state, world.key, fn resource ->
          {:ok, entities} =
            BlockEntities.write(
              resource.block_entities,
              world.at,
              @type_id,
              {:compound, fields}
            )

          next = %{next | fields: fields, nbt: entities.entries[world.at].nbt}
          resource = remember(%{resource | block_entities: entities}, world.at, next)
          if world.updated, do: Rules.publish_block_entity(resource, world.at)
          resource
        end)

      next != entry ->
        put(state, world.key, remember(state.sections[world.key].resource, world.at, next))

      true ->
        state
    end
  end

  # Its compound says so already: nothing to read again.
  defp remember(%{trials: trials} = resource, position, entry) do
    blocks = Map.put(trials.blocks, position, entry)
    %{resource | trials: %{trials | seen: resource.block_entities.entries, blocks: blocks}}
  end

  ## What a spawner reads

  defp level(state, time) do
    {difficulty, _} = Clock.difficulty()

    %{
      time: time,
      seed: Spec.current().seed,
      can:
        GameRules.get(:spawner_blocks_work) and difficulty.level != 0 and
          GameRules.get(:spawn_mobs),
      block: &block(state, &1),
      players: fn -> players(state) end,
      mob: fn world, uuid -> world.sight[uuid] end,
      spawn: &summon/3,
      loot: fn world, table -> {roll(table, world.at), world} end,
      act: &act/2
    }
  end

  defp block(state, {x, _, z} = position) do
    chunk = Grid.chunk_key(x, z)

    with %{resource: resource} <- state.sections[Grid.region_key(chunk)],
         false <- Valimc.World.RegionGeneration.absent?(resource.generation, chunk) do
      Cells.get(resource.blocks, position)
    else
      _ -> nil
    end
  end

  # `Level.players`, in the order they joined.
  defp players(state) do
    found =
      for {uuid, %{session: %{player: player} = session}} <- state.players,
          player.dimension == state.dimension do
        position = {player.x * 1.0, player.y * 1.0, player.z * 1.0}
        {:ok, %{eye: eye, box: {_, y0, _, _, y1, _}}} = PlayerPose.geometry(player.pose, position)

        {player.entity_id,
         %{
           uuid: uuid,
           position: position,
           eye: eye,
           height: y1 - y0,
           alive: session.life_stage == :alive,
           barred: player.game_mode.current in [:spectator, :creative],
           omen: omen(player.living.effects)
         }}
      end

    found |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  defp omen(%{@trial_omen => _}), do: :trial
  defp omen(%{@bad_omen => [{_, amplifier, _, _, _} | _]}), do: {:bad, amplifier}
  defp omen(_effects), do: nil

  # Where each of a spawner's mobs is, or was as long as that counts.
  defp look(_state, _at, %{machine: %{mobs: []}}), do: %{}

  defp look(state, {x, y, z}, %{machine: %{mobs: mobs}, sight: sight}) do
    fresh = %{position: {x + 0.5, y + 0.5, z + 0.5}, height: 0.0, missed: 0, known: false}

    for uuid <- mobs,
        seen = see(mob(state, uuid), sight[uuid] || fresh),
        into: %{},
        do: {uuid, seen}
  end

  defp see({_, _, %{entity: e, body: %{alive: true} = body}}, _known) do
    {_, height, _} = Body.dimensions(body)
    %{position: {e.x * 1.0, e.y * 1.0, e.z * 1.0}, height: height, missed: 0, known: true}
  end

  defp see({_, _, _dead}, _known), do: nil

  defp see(nil, known) do
    patience = if known.known, do: @patience.known, else: @patience.new
    if known.missed < patience, do: %{known | missed: known.missed + 1}
  end

  # `{section, id, entry}` of the mob `uuid`, or nil.
  defp mob(state, uuid) do
    Enum.find_value(state.sections, fn {key, %{resource: %{entities: %{store: store}}}} ->
      with {:ok, {_, id, _}} <- Store.find(store, uuid),
           %{kind: :mob} = entry <- store.entries[id],
           do: {key, id, entry},
           else: (_ -> nil)
    end)
  end

  @doc "What loot table `table` gives at the cell `at`, from the sequence it draws from."
  def roll(table, at, opts \\ []) do
    result =
      RandomSequences.with(table, fn sequence ->
        case Loot.items(table, sequence, at, opts) do
          {:ok, stacks, sequence} -> {stacks, sequence}
          _ -> {[], :unchanged}
        end
      end)

    case result do
      {:ok, stacks} -> stacks
      {:error, _} -> []
    end
  end

  ## What a spawner does

  # `spawnMob` past the spot: the mob in the section it stands in.
  defp summon(%{state: state} = world, %{position: {x, _, z} = position} = mob, random) do
    at = Grid.region_key(Grid.chunk_key(floor(x), floor(z)))

    state = synced(state)
    world = %{world | state: state}

    with true <- is_map_key(state.sections, at),
         {:ok, made} <- TrialMob.made(mob),
         {:ok, {yaw, random}} <- fits(state, mob, made, random) do
      if yaw do
        [{record, _} | _] =
          records =
          TrialMob.placed(made.records, yaw, TrialMob.equipment(mob.data, &roll(&1, world.at)))

        adopted = Enum.map(records, &elem(&1, 0))
        state = world.ops.within.(state, at, &RegionData.spawned(&1, adopted, [], []))
        for {%{uuid: uuid}, {:string, team}} <- records, do: join(uuid, team)

        GameEvents.emit(:entity_place, cell(position), fn ->
          with {_, _, entry} <- mob(state, record.uuid), do: GameEvents.source(entry)
        end)

        height = Float32.round(EntityTypes.fetch(mob.type).height)
        seen = %{position: position, height: height, missed: 0, known: false}
        world = %{world | state: state, sight: Map.put(world.sight, record.uuid, seen)}
        {record.uuid, random, world}
      else
        {nil, random, world}
      end
    else
      _ -> {nil, random, world}
    end
  end

  # The level's spawn inputs as they are now: the group's spawning keeps them
  # only while it has players.
  defp synced(state) do
    resources = Map.new(state.sections, fn {key, %{resource: resource}} -> {key, resource} end)
    seen = state.spawning && Map.get(state.spawning, :seen)
    {seen, _} = SpawnInputs.sync(state.mob_world, resources, seen)
    if state.spawning, do: put_in(state.spawning[:seen], seen), else: state
  end

  defp fits(state, mob, made, random) do
    players =
      for {_, %{session: %{player: player}}} <- state.players,
          player.dimension == state.dimension do
        mode = player.game_mode.current
        {player.x * 1.0, player.y * 1.0, player.z * 1.0, mode == :spectator, mode == :creative}
      end

    Native.mob_world_trial_mob(
      state.mob_world,
      Spawning.environment(state.dimension),
      players,
      %{kind: EntityTypes.id(mob.type), at: mob.position, size: made.size, light: made.light},
      random
    )
  end

  defp join(uuid, team), do: Scoreboard.run(:join_team, [team, [UUID.to_string(uuid)]])

  defp act(world, :updated), do: %{world | updated: true}

  defp act(%{at: at} = world, {:block, state, ominous}),
    do: within(world, &turn(&1, at, {state, ominous}))

  defp act(world, {:event, id, {_, _, _} = cell, data}) do
    publish_level_events(world.state.sections[world.key].resource, [{cell, id, data}])
    world
  end

  defp act(world, {:sound, name, cell, pitch}) do
    Sounds.play(cell, name, :block, 1.0, pitch)
    world
  end

  defp act(world, {:omen, uuid, amplifier}) do
    send(self(), {:player, uuid, {:splash, [{:trial, amplifier}], nil}})
    world
  end

  defp act(world, {:discard, uuid}) do
    within(world, fn %{trials: trials} = resource ->
      %{resource | trials: %{trials | leaving: [uuid | trials.leaving]}}
    end)
  end

  defp act(world, {:throw, stack, position, velocity}),
    do: adopt(world, thrown(stack, position, velocity))

  defp act(world, {:item_spawner, position, stack, delay}) do
    record =
      Store.body_record(
        OminousItemSpawner.new(stack, delay),
        :crypto.strong_rand_bytes(16),
        position
      )

    adopt(world, record)
  end

  @doc "The record of a `stack` that flies from `position`."
  def thrown(stack, {x, y, z}, velocity) do
    %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: stack,
      motion: %Valimc.Entity.ItemMotionState{velocity: velocity, pickup_delay: 0}
    }
  end

  defp adopt(%{state: state, ops: ops} = world, %{x: x, z: z} = record) do
    at = Grid.region_key(Grid.chunk_key(floor(x), floor(z)))
    at = if is_map_key(state.sections, at), do: at, else: world.key
    %{world | state: ops.within.(state, at, &RegionData.spawned(&1, [record], [], []))}
  end

  defp within(%{state: state, key: key, ops: ops} = world, change),
    do: %{world | state: ops.within.(state, key, change)}

  ## The mobs of a trial that became ominous

  # They are gone with what they had taken (`dropPreservedEquipment`); one
  # whose section is mid-write waits.
  defp leave(state, ops) do
    waiting =
      for {key, %{resource: %{trials: %{leaving: [_ | _] = leaving}}}} <- state.sections,
          do: {key, leaving}

    Enum.reduce(Enum.sort(waiting), state, fn {key, leaving}, acc ->
      acc = Enum.reduce(leaving, acc, &discard(&2, &1, ops))
      resource = acc.sections[key].resource
      left = Enum.filter(leaving, &(mob(acc, &1) != nil))
      put(acc, key, %{resource | trials: %{resource.trials | leaving: left}})
    end)
  end

  defp discard(state, uuid, ops) do
    with {at, id, %{native: native, entity: e}} when native != nil <- mob(state, uuid),
         [record] <- Native.mob_section_records(native, [id]) do
      next = ops.within.(state, at, &RegionData.spawned(&1, [], [id], []))

      kept =
        for {slot, stack} <- record.mob.equipment,
            Mob.drop_chance(%Mob{drop_chances: record.mob.drop_chances}, slot) > 1,
            do: {{e.x * 1.0, e.y * 1.0, e.z * 1.0}, stack}

      if kept == [] or mob(next, uuid) != nil,
        do: next,
        else: ops.within.(next, at, &mob_drops(&1, kept))
    else
      _ -> state
    end
  end

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}
end
