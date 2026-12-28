defmodule Valimc.World.Hearts do
  @moduledoc """
  A group's creaking hearts (VMC-043m4, `CreakingHeartBlockEntity`), which tick
  after its sections: by night a rooted one with a player near brings its
  creaking, its comparator signal says how far that is, and it lets go of it by
  day, when it strays, or when it holds a player fast. A creaking struck by a
  player shows a trail to its heart, which lets resin out of its logs.

  A section keeps its hearts in `state.hearts`: `blocks` by position, as their
  block entities have them (`creaking`, whom each holds) with what vanilla keeps
  in memory; `outputs`, what comparators read; and `leaving`, the creakings to
  be taken away. What a heart does to its block is the block rules'
  (`rules/heart.rs`), how its creaking thinks `brains/creaking.rs`'s.
  """
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Blocks, Grid, NBT}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Native
  alias Valimc.Protocol.Particles

  alias Valimc.World.{
    BlockEntities,
    Clock,
    GameEvents,
    GameRules,
    NearSpawner,
    RegionData,
    Sounds,
    TickedBlocks,
    Tickets
  }

  alias Valimc.World.Blocks, as: Cells
  alias Valimc.World.Section.{Mobs, Rules}

  @type_id Types.type_named("minecraft:creaking_heart")
  @creaking "minecraft:creaking"
  @states Blocks.states("creaking_heart")
  @first Enum.min(@states)
  @last Enum.max(@states)
  @uprooted for state <- @states,
                {"creaking_heart_state", "uprooted"} in Blocks.properties(state),
                into: MapSet.new(),
                do: state
  @wood Blocks.default_state("pale_oak_wood")
  @core Blocks.state(
          "creaking_heart",
          Map.put(
            Map.new(Blocks.properties(Blocks.default_state("creaking_heart"))),
            "creaking_heart_state",
            "awake"
          )
        )

  # What the rules say of a heart (`heart::Hearts`).
  @dormant 1
  @awake 2

  @blame {__MODULE__, :blame}
  @orange 16_545_810
  @gray 6_250_335
  # How near a player must be, and how far a creaking may stray.
  @near 32.0
  @far 34.0

  defguard heart?(state) when is_integer(state) and state in @first..@last

  ## A section's hearts

  @doc "The fresh `hearts` of a section."
  def new, do: %{seen: %{}, blocks: %{}, outputs: %{}, leaving: []}

  @doc "Block entities for the hearts that appeared with `changes`."
  def born(entities, changes) do
    new =
      for {position, block} <- changes,
          heart?(block),
          BlockEntities.live(entities, position, block) == nil,
          into: %{},
          do: {position, {@type_id, elem(BlockEntities.encode_nbt({:compound, %{}}), 1)}}

    BlockEntities.fill(entities, new)
  end

  @doc """
  The heart at `position` is about to be broken by player `by` (nil: by an
  explosion), whose creaking comes down slowly for it. Called in the group's
  process; a break that has not come within ten seconds does not.
  """
  def blame(position, by) do
    now = System.monotonic_time(:millisecond)
    Process.put(@blame, Map.put(Process.get(@blame, %{}), position, {by, now}))
  end

  # Who broke the hearts `gone`; the others' breaks may still come.
  defp blamed(gone) do
    case Process.get(@blame) do
      nil ->
        %{}

      blamed ->
        since = System.monotonic_time(:millisecond) - 10_000
        lost = for {_, lost} <- gone, {position, _} <- lost, do: position
        {now, left} = Map.split(blamed, lost)
        left = Map.filter(left, fn {_, {_, at}} -> at > since end)
        if left == %{}, do: Process.delete(@blame), else: Process.put(@blame, left)
        Map.new(now, fn {position, {by, _}} -> {position, by} end)
    end
  end

  # The section with its hearts as its block entities have them: those who
  # lost theirs, or whose heart went, are let go.
  defp sync(%{block_entities: %{entries: entries}, hearts: %{seen: seen}} = resource)
       when entries === seen,
       do: {resource, []}

  defp sync(%{block_entities: %{entries: entries}, hearts: hearts} = resource) do
    blocks =
      for {position, %{type: @type_id, nbt: nbt}} <- entries, into: %{} do
        creaking = held(nbt)

        case hearts.blocks do
          %{^position => %{creaking: ^creaking} = heart} -> {position, heart}
          _ -> {position, heart(creaking)}
        end
      end

    gone =
      for {position, %{creaking: uuid}} <- hearts.blocks,
          uuid != nil and not is_map_key(blocks, position),
          do: {position, uuid}

    outputs = for {position, heart} <- blocks, into: %{}, do: {position, heart.output}
    {%{resource | hearts: %{hearts | seen: entries, blocks: blocks, outputs: outputs}}, gone}
  end

  defp heart(creaking),
    do: %{creaking: creaking, missed: 0, ticker: 0, emitter: 0, target: nil, output: 0, stuck: 0}

  defp held(nbt) do
    case NBT.read(nbt) do
      {:ok, {:compound, %{"creaking" => {:int_array, <<_::128>> = uuid}}}} -> uuid
      _ -> nil
    end
  end

  ## The group's tick

  @doc "The hearts' part of a tick; `ops` as `Valimc.World.Listening`'s."
  def tick(state, ops) do
    {state, gone} =
      Enum.reduce(TickedBlocks.sections(state, ops), {state, []}, fn {key, %{resource: resource}},
                                                                     {acc, gone} ->
        case sync(resource) do
          {^resource, []} -> {acc, gone}
          {synced, lost} -> {put(acc, key, synced), [{key, lost} | gone]}
        end
      end)

    blamed = blamed(gone)

    state =
      for {key, lost} <- Enum.sort(gone), {position, uuid} <- lost, reduce: state do
        acc -> let_go(acc, key, uuid, Map.fetch(blamed, position), ops)
      end

    hearts =
      for {key, %{resource: %{hearts: %{blocks: blocks}} = resource}} <-
            TickedBlocks.sections(state, ops),
          blocks != %{},
          {position, _} <- blocks,
          ticks?(resource, position),
          do: {key, position}

    hearts
    |> Enum.sort()
    |> Enum.reduce(state, fn {key, position}, acc -> run(acc, key, position, ops) end)
    |> leave(ops)
    |> unprotected(ops)
  end

  defp ticks?(resource, {x, _, z} = position) do
    Tickets.simulated?(resource.tickets, Grid.chunk_key(x, z)) and
      not MapSet.member?(@uprooted, Cells.get(resource.blocks, position))
  end

  # Only what a heart keeps in memory changed: nothing the log reads.
  defp put(state, key, resource),
    do: %{state | sections: Map.update!(state.sections, key, &%{&1 | resource: resource})}

  defp change(state, key, position, fields) do
    resource = state.sections[key].resource
    %{blocks: blocks} = hearts = resource.hearts
    heart = Map.merge(blocks[position], Map.new(fields))

    put(state, key, %{
      resource
      | hearts: %{
          hearts
          | blocks: Map.put(blocks, position, heart),
            outputs: Map.put(hearts.outputs, position, heart.output)
        }
    })
  end

  defp heart_at(state, key, position), do: state.sections[key].resource.hearts.blocks[position]

  # `CreakingHeartBlockEntity.serverTick`.
  defp run(state, key, position, ops) do
    state
    |> find(key, position, ops)
    |> hurt(key, position, ops)
    |> output(key, position, ops)
    |> emit(key, position)
    |> look(key, position, ops)
  end

  # `getCreakingProtector`: one it has not found for 30 ticks it forgets.
  defp find(state, key, position, ops) do
    heart = heart_at(state, key, position)

    cond do
      heart.creaking == nil -> state
      creaking(state, heart.creaking) != nil -> change(state, key, position, missed: 0)
      heart.missed < 30 -> change(state, key, position, missed: heart.missed + 1)
      true -> hold(state, key, position, nil, ops)
    end
  end

  # Whom it holds from now on, saved with its block.
  defp hold(state, key, position, uuid, ops) do
    fields = if uuid, do: %{"creaking" => {:int_array, uuid}}, else: %{}

    state =
      ops.within.(state, key, fn resource ->
        {:ok, entities} =
          BlockEntities.write(resource.block_entities, position, @type_id, {:compound, fields})

        # What it holds in memory already says so.
        %{
          resource
          | block_entities: entities,
            hearts: %{resource.hearts | seen: entities.entries}
        }
      end)

    change(state, key, position, creaking: uuid, missed: 0, stuck: 0)
  end

  # `{section, id, entry}` of the creaking `uuid`, or nil.
  defp creaking(_state, nil), do: nil

  defp creaking(state, uuid) do
    Enum.find_value(state.sections, fn {key, %{resource: %{entities: %{store: store}}}} ->
      with {:ok, {_, id, _}} <- Store.find(store, uuid),
           %{body: %{type: @creaking}} = entry <- store.entries[id],
           do: {key, id, entry},
           else: (_ -> nil)
    end)
  end

  # `creakingHurt`.
  defp hurt(state, key, position, ops) do
    heart = heart_at(state, key, position)

    case creaking(state, heart.creaking) do
      {at, id, %{body: %{data: %{heart_hurt: true}}} = entry} ->
        state = data(state, at, id, :heart_hurt, false, ops)

        if heart.emitter > 0 do
          state
        else
          for _ <- 1..20, do: trail(position, entry, false)
          state = resin(state, key, position, ops)
          change(state, key, position, emitter: 100, target: middle(entry))
        end

      _ ->
        state
    end
  end

  defp resin(state, key, position, ops) do
    if awake?(state, key, position) do
      actions = List.duplicate({:resin, position}, Enum.random(2..3))
      elem(rules(state, key, actions, ops), 0)
    else
      state
    end
  end

  defp awake?(state, key, position) do
    block = Cells.get(state.sections[key].resource.blocks, position)
    {"creaking_heart_state", "awake"} in Blocks.properties(block)
  end

  defp rules(state, key, actions, ops) do
    {entered, outcome} = Rules.rule_run(ops.enter.(state, key), %{actions: actions})
    {ops.within.(state, key, fn _ -> entered end), outcome}
  end

  defp data(state, key, id, name, value, ops) do
    ops.within.(state, key, fn resource ->
      store = resource.entities.store
      store = Mobs.native_data(store, store.entries[id].native, id, name, value)
      %{resource | entities: %{resource.entities | store: store}}
    end)
  end

  # `computeAnalogOutputSignal`.
  defp output(state, key, position, ops) do
    heart = heart_at(state, key, position)

    output =
      case creaking(state, heart.creaking) do
        nil -> 0
        {_, _, entry} -> 15 - floor(min(distance(position, entry), 32.0) / 32.0 * 15.0)
      end

    if output == heart.output do
      state
    else
      state
      |> change(key, position, output: output)
      |> rules(key, [{:output_changed, position}], ops)
      |> elem(0)
    end
  end

  # The trail between a struck creaking and its heart, and the heart's pain
  # moving along it.
  defp emit(state, key, position) do
    case heart_at(state, key, position) do
      %{emitter: 0} ->
        state

      %{emitter: emitter, target: target} = heart ->
        entry = with {_, _, entry} <- creaking(state, heart.creaking), do: entry

        if emitter > 50 and entry != nil do
          trail(position, entry, true)
          trail(position, entry, false)
        end

        target = if rem(emitter, 10) == 0 and entry != nil, do: middle(entry), else: target

        if rem(emitter, 10) == 0 and target != nil do
          along = 0.2 + 0.8 * (100 - emitter) / 100.0

          {x, y, z} =
            Enum.zip_with(Tuple.to_list(centre(position)), Tuple.to_list(target), fn to, from ->
              floor((to - from) * along + from)
            end)
            |> List.to_tuple()

          Sounds.play(
            {x, y, z},
            "minecraft:block.creaking_heart.hurt",
            :block,
            emitter / 200.0 + 0.5
          )
        end

        change(state, key, position, emitter: emitter - 1, target: target)
    end
  end

  # Every second or so it looks at its block, its creaking and who is near.
  defp look(state, key, position, ops) do
    heart = heart_at(state, key, position)

    if heart.ticker >= 0 do
      change(state, key, position, ticker: heart.ticker - 1)
    else
      state = change(state, key, position, ticker: 19 + :rand.uniform(5))
      {state, outcome} = rules(state, key, [{:heart, position, heart.creaking != nil}], ops)

      case outcome do
        %{results: [found]} when found in [@dormant, @awake] ->
          if heart.creaking,
            do: keep(state, key, position, found, ops),
            else: call(state, key, position, found, ops)

        _ ->
          state
      end
    end
  end

  defp keep(state, key, position, found, ops) do
    heart = heart_at(state, key, position)

    case creaking(state, heart.creaking) do
      nil ->
        state

      {_, _, entry} ->
        stuck = if player_in?(state, entry), do: heart.stuck + 1, else: 0

        if (found == @dormant and not entry.body.persistent) or distance(position, entry) > @far or
             stuck > 4 do
          state |> hold(key, position, nil, ops) |> let_go(key, heart.creaking, :error, ops)
        else
          change(state, key, position, stuck: stuck)
        end
    end
  end

  # `playerIsStuckInYou`.
  defp player_in?(state, %{entity: e, body: body}) do
    {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x, e.y, e.z})

    Enum.any?(players(state), fn player ->
      {:ok, %{eye: {x, y, z}}} =
        Valimc.Living.PlayerBody.geometry(player)

      x >= x0 and x < x1 and y >= y0 and y < y1 and z >= z0 and z < z1
    end)
  end

  defp players(state) do
    for {_, %{session: %{player: player}}} <- state.players,
        player.dimension == state.dimension,
        player.game_mode.current != :spectator,
        do: player
  end

  # `spawnProtector`.
  defp call(state, key, {x, y, z} = position, @awake, ops) do
    {difficulty, _} = Clock.difficulty()

    near? = fn player ->
      {dx, dy, dz} = {player.x - x, player.y - y, player.z - z}
      dx * dx + dy * dy + dz * dz < @near * @near
    end

    with true <- difficulty.level != 0,
         true <- GameRules.get(:spawn_mobs) and GameRules.get(:spawn_monsters),
         true <- Enum.any?(players(state), near?),
         %{x: mx, y: my, z: mz} = record <- NearSpawner.summon(state, @creaking, position),
         at = Grid.region_key(Grid.chunk_key(floor(mx), floor(mz))),
         true <- is_map_key(state.sections, at),
         record = put_in(record.data.home, position),
         state = ops.within.(state, at, &RegionData.spawned(&1, [record], [])),
         {at, id, entry} <- creaking(state, record.uuid) do
      GameEvents.emit(:entity_place, {mx, my, mz}, GameEvents.source(entry))
      state = ops.within.(state, at, &poof(&1, id))
      voice("minecraft:entity.creaking.ambient", {mx, my, mz})
      voice("minecraft:entity.creaking.spawn", {mx, my, mz})
      Sounds.play(position, "minecraft:block.creaking_heart.spawn", :block)
      hold(state, key, position, record.uuid, ops)
    else
      _ -> state
    end
  end

  defp call(state, _key, _position, _found, _ops), do: state

  defp poof(resource, id) do
    store = resource.entities.store
    {position, row, _, _} = Native.mob_section_body(store.entries[id].native, id)
    store = Store.native_change(store, id, position, row, [{:event, 60}])
    %{resource | entities: %{resource.entities | store: store}}
  end

  ## Letting go

  # `removeProtector`: at once (`:error`), or slowly for `{:ok, player | nil}`.
  defp let_go(state, key, uuid, blamed, ops) do
    case {creaking(state, uuid), blamed} do
      {nil, _} ->
        state

      {{at, id, _}, {:ok, by}} ->
        ops.within.(state, at, fn resource ->
          store = resource.entities.store

          case Native.mob_section_tear(store.entries[id].native, id, by) do
            {:ok, {true, events, {position, row}}} ->
              store = Store.native_change(store, id, position, row, events)
              %{resource | entities: %{resource.entities | store: store}}

            _ ->
              resource
          end
        end)

      {_, :error} ->
        resource = state.sections[key].resource
        hearts = %{resource.hearts | leaving: [uuid | resource.hearts.leaving]}
        put(state, key, %{resource | hearts: hearts})
    end
  end

  # `tearDown` of those no heart holds; one whose section is mid-write waits.
  defp leave(state, ops) do
    waiting =
      for {key, %{resource: %{hearts: %{leaving: [_ | _] = leaving}}}} <-
            TickedBlocks.sections(state, ops),
          do: {key, leaving}

    Enum.reduce(Enum.sort(waiting), state, fn {key, leaving}, acc ->
      acc =
        for uuid <- leaving, {at, id, entry} <- [creaking(acc, uuid)], reduce: acc do
          acc ->
            next = ops.within.(acc, at, &RegionData.spawned(&1, [], [id]))
            if creaking(next, uuid) == nil, do: crumble(entry)
            next
        end

      left = Enum.filter(leaving, &(creaking(acc, &1) != nil))
      resource = acc.sections[key].resource
      put(acc, key, %{resource | hearts: %{resource.hearts | leaving: left}})
    end)
  end

  @doc "What a creaking crumbles to as it goes (`Creaking.tearDown`)."
  def crumble(%{entity: e, body: body} = entry) do
    {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x, e.y, e.z})
    spread = {(x1 - x0) * 0.3, (y1 - y0) * 0.3, (z1 - z0) * 0.3}
    at = middle(entry)

    for {block, count} <- [{@wood, 100}, {@core, 10}],
        do:
          show(
            at,
            32.0,
            Particles.block("minecraft:block_crumble", block, at, spread, 0.0, count)
          )

    voice("minecraft:entity.creaking.death", {e.x, e.y, e.z})
  end

  # A creaking whose heart is there and does not hold it dies (`Creaking.tick`).
  defp unprotected(state, ops) do
    lost =
      for {key, %{resource: %{entities: %{store: store}}}} <- TickedBlocks.sections(state, ops),
          Store.has_type?(store, @creaking),
          {id,
           %{body: %{type: @creaking, alive: true, data: %{home: home, unprotected: false}}} =
             entry}
          when home != nil <- store.entries,
          abandoned?(state, home, entry.entity.uuid),
          do: {key, id}

    Enum.reduce(lost, state, fn {key, id}, acc -> data(acc, key, id, :unprotected, true, ops) end)
  end

  defp abandoned?(state, {x, _, z} = home, uuid) do
    case state.sections[Grid.region_key(Grid.chunk_key(x, z))] do
      %{resource: %{hearts: hearts, blocks: blocks}} ->
        uuid not in hearts.leaving and Cells.get(blocks, home) != nil and
          not match?(%{creaking: ^uuid}, hearts.blocks[home])

      nil ->
        false
    end
  end

  ## Places, sights and sounds

  defp centre({x, y, z}), do: {x + 0.5, y + 0.5, z + 0.5}

  defp middle(%{entity: e, body: body}) do
    {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x, e.y, e.z})
    {(x0 + x1) / 2, (y0 + y1) / 2, (z0 + z1) / 2}
  end

  defp distance({x, y, z}, %{entity: e}) do
    {dx, dy, dz} = {e.x - (x + 0.5), e.y - y, e.z - (z + 0.5)}
    :math.sqrt(dx * dx + dy * dy + dz * dz)
  end

  # `emitParticles`: one from the heart to its creaking, or back.
  defp trail({x, y, z}, %{entity: e, body: body}, out?) do
    {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x, e.y, e.z})
    r = &:rand.uniform/0
    there = {x0 + r.() * (x1 - x0), y0 + r.() * (y1 - y0), z0 + r.() * (z1 - z0)}
    here = {x + r.(), y + r.(), z + r.()}
    {from, to, color} = if out?, do: {here, there, @orange}, else: {there, here, @gray}
    show(from, 512.0, Particles.trail(from, to, color, 9 + :rand.uniform(40), true))
  end

  defp voice(name, at),
    do: Sounds.play_at(at, name, :hostile, 1.0, 1.0 + (:rand.uniform() - :rand.uniform()) * 0.2)

  defp show({x, _, z} = at, reach, packet) do
    key = Grid.section(Valimc.World.Dimension.current(), Grid.chunk_key(floor(x), floor(z)))
    Valimc.World.publish(key, {:sound, at, reach, packet, nil})
  end
end
