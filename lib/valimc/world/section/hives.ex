defmodule Valimc.World.Section.Hives do
  @moduledoc """
  A section's beehives and bee nests with the bees in them (VMC-043j2,
  `BeehiveBlockEntity`): bees go in, stay a while, come out by day and leave
  honey behind.

  `state.hives` holds each hive as its block entity (`entry`) had it: its
  bees (`%{type, fields, ticks, least}`: a saved entity without what vanilla
  forgets, how long it is in and how long it stays at least), the flower it
  knows and the rest of the compound. `ticks` are those before game tick
  `since`, nil while the hive's chunk does not tick; `sound` is the tick of
  its next hum. `wake` is the first tick any of them has something to do at,
  so hives cost their section one comparison a tick until then, and `counts`
  is how full each is, which bees ask (`Mobs.native_extra/3`).

  A bee is in the store or in a hive, never both: what moves it changes both
  in one frame. Bees, hives and what frees them may be in different sections
  of the group.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.{Beehive, BlockData, Breaking}
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Blocks, Box, EntityTypes, Grid, NBT}
  alias Valimc.Entity.{EntityData, ItemMotionState, Store}
  alias Valimc.Player.Advancements

  alias Valimc.World.{
    Attributes,
    BlockEntities,
    Clock,
    Explosion,
    GameEvents,
    GameRules,
    Sounds,
    Tickets
  }

  alias Valimc.World.Section.{Leashes, Mobs, Rules, Shots}

  @type_id Types.type_named("minecraft:beehive")
  @capacity 3
  @bee "minecraft:bee"
  # `MIN_OCCUPATION_TICKS_NECTAR` and `..._NECTARLESS`.
  @nectar_stay 2400
  @stay 600
  # `MIN_TICKS_BEFORE_REENTERING_HIVE`.
  @stay_out 400
  # The chance of a hum each tick.
  @hum 0.005
  # `BeehiveBlockEntity.IGNORED_BEE_TAGS`.
  @forgotten ~w(Air drop_chances equipment Brain CanPickUpLoot DeathTime fall_distance FallFlying
                Fire HurtTime LeftHanded Motion NoGravity OnGround PortalCooldown Pos Rotation
                sleeping_pos CannotEnterHiveTicks TicksSincePollination CropsGrownSincePollination
                hive_pos Passengers leash UUID)
  @fire Enum.min(Blocks.states("fire"))..Enum.max(Blocks.states("fire"))
  @steps [{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}]

  def new,
    do: %{
      seen: %{},
      hives: %{},
      counts: %{},
      simulated: nil,
      last: 0,
      fresh: false,
      wake: 0
    }

  ## The index

  @doc "Whether `block` drives the bees out of a hive beside it (`FireBlock`, not soul fire)."
  def fire?(block), do: block in @fire

  # The section's hives as its block entities have them.
  defp sync(%{block_entities: %{entries: entries}, hives: %{seen: seen}} = state)
       when entries === seen,
       do: state

  defp sync(%{block_entities: %{entries: entries}, hives: %{hives: known}} = state) do
    hives =
      for {position, %{type: @type_id} = entry} <- entries, into: %{} do
        case known do
          %{^position => %{entry: ^entry} = hive} -> {position, hive}
          _ -> {position, read(entry)}
        end
      end

    index(state, hives, entries)
  end

  defp index(state, hives, seen) do
    counts = for {at, %{bees: [_ | _] = bees}} <- hives, into: %{}, do: {at, length(bees)}
    counts = if counts == state.hives.counts, do: state.hives.counts, else: counts
    fresh = Enum.any?(hives, &match?({_, %{bees: [_ | _], since: nil}}, &1))
    %{state | hives: %{state.hives | hives: hives, seen: seen, counts: counts, fresh: fresh}}
  end

  # The hive at `position`: one without a compound is empty.
  defp at(state, position),
    do: state.hives.hives[position] || %{fresh() | entry: nil}

  defp fresh, do: %{entry: nil, bees: [], flower: nil, rest: %{}, since: nil, sound: 0}

  defp read(%{nbt: nbt} = entry) do
    {:ok, {:compound, fields}} = NBT.read(nbt)

    bees =
      with {:list, _} = list <- fields["bees"] do
        for {:compound, bee} <- NBT.items(list), bee = occupant(bee), bee != nil, do: bee
      else
        _ -> []
      end

    %{
      fresh()
      | entry: entry,
        bees: bees,
        flower: cell(fields["flower_pos"]),
        rest: Map.drop(fields, ["bees", "flower_pos"])
    }
  end

  defp occupant(%{
         "entity_data" => {:compound, %{"id" => {:string, id}} = fields},
         "ticks_in_hive" => {:int, ticks},
         "min_ticks_in_hive" => {:int, least}
       }) do
    type = if String.contains?(id, ":"), do: id, else: "minecraft:" <> id
    %{type: type, fields: Map.delete(fields, "id"), ticks: ticks, least: least}
  end

  defp occupant(_), do: nil

  defp write(%{bees: bees, flower: flower, rest: rest}) do
    bees =
      for bee <- bees do
        {:compound,
         %{
           "entity_data" => {:compound, Map.put(bee.fields, "id", {:string, bee.type})},
           "ticks_in_hive" => {:int, bee.ticks},
           "min_ticks_in_hive" => {:int, bee.least}
         }}
      end

    fields = Map.put(rest, "bees", NBT.list(bees))
    {:compound, if(flower, do: Map.put(fields, "flower_pos", cell_tag(flower)), else: fields)}
  end

  defp cell({:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}), do: {x, y, z}
  defp cell(_), do: nil
  defp cell_tag({x, y, z}), do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}

  # Its bees' time counted up to game tick `last`.
  defp settled(%{since: nil} = hive, _last), do: hive

  defp settled(hive, last) do
    passed = passed(hive, last)
    %{hive | since: last + 1, bees: Enum.map(hive.bees, &%{&1 | ticks: &1.ticks + passed})}
  end

  defp passed(%{since: nil}, _last), do: 0
  defp passed(%{since: since}, last), do: last + 1 - since

  # The hive as it is now, in its block entity: `{:ok, state}`, or `:error`
  # where the section holds no more.
  defp keep(state, position, hive) do
    hive = settled(hive, state.hives.last)
    hive = if hive.bees == [], do: %{hive | since: nil}, else: hive

    case BlockEntities.write(state.block_entities, position, @type_id, write(hive)) do
      {:ok, %{entries: entries} = entities} ->
        hives = Map.put(state.hives.hives, position, %{hive | entry: entries[position]})
        state = index(%{state | block_entities: entities}, hives, entries)
        # The next tick looks when it has something to do again.
        {:ok, put_in(state.hives.wake, 0)}

      _ ->
        :error
    end
  end

  @doc "The hives' block entities with their bees' time in them, before the section is saved."
  def save(state) do
    state = sync(state)

    for {position, %{since: since} = hive} when since != nil <- state.hives.hives,
        since <= state.hives.last,
        reduce: state do
      state ->
        case keep(state, position, hive) do
          {:ok, state} -> state
          :error -> state
        end
    end
  end

  @doc "The compound of the hive at `position` as it is now, or nil for a new one."
  def tag(state, position) do
    state = sync(state)

    case state.hives.hives do
      %{^position => hive} -> hive |> settled(state.hives.last) |> write()
      _ -> nil
    end
  end

  @doc "How many bees the group's hives hold, `[{cell, count}]`, of those with any."
  def counts(state) do
    for {key, %{hives: counts}} <- state.siblings,
        key != state.key,
        hive <- counts,
        reduce: Map.to_list(state.hives.counts),
        do: (all -> [hive | all])
  end

  ## The tick

  @doc "Whether a tick would do nothing."
  def still?(%{block_entities: %{entries: entries}, hives: %{counts: counts, seen: seen}}),
    do: counts == %{} and entries === seen

  @doc "The hives' tick at game tick `tick`, in the chunks that tick."
  def tick(state, tick) do
    case sync(state) do
      %{hives: %{counts: counts}} = state when counts == %{} ->
        state

      %{hives: %{last: last, simulated: simulated, fresh: fresh} = hives} = state ->
        state =
          if fresh or last != tick - 1 or simulated != state.tickets.simulated,
            do: resume(state, tick),
            else: %{state | hives: %{hives | last: tick}}

        if tick < state.hives.wake, do: state, else: work(state, tick)
    end
  end

  # Hives count while their chunks tick; a tick the section missed did not pass.
  defp resume(%{hives: %{last: last} = hives} = state, tick) do
    all =
      Map.new(hives.hives, fn {position, hive} ->
        hive = settled(hive, last)

        if hive.bees != [] and simulated?(state, position),
          do: {position, %{hive | since: tick, sound: hum(tick)}},
          else: {position, %{hive | since: nil}}
      end)

    hives = %{
      hives
      | hives: all,
        last: tick,
        fresh: false,
        simulated: state.tickets.simulated
    }

    %{state | hives: %{hives | wake: wake(all, tick)}}
  end

  defp simulated?(state, {x, _, z}),
    do: Tickets.simulated?(state.tickets, Grid.chunk_key(x, z))

  # The tick of the next hum from `tick` on, one in two hundred each.
  defp hum(tick), do: tick + floor(:math.log(:rand.uniform_real()) / :math.log(1.0 - @hum))

  # `BeeData.tick` lets a bee out once its ticks exceed the least.
  defp due(hive, bee), do: hive.since + bee.least + 1 - bee.ticks

  defp wake(hives, tick) do
    for {_, %{since: since, bees: bees} = hive} when since != nil <- hives,
        at <- [hive.sound | Enum.map(bees, &due(hive, &1))],
        reduce: nil do
      first -> min(first, max(at, tick))
    end || tick + 1
  end

  defp work(state, tick) do
    working =
      for {position, %{since: since} = hive} when since != nil <- state.hives.hives,
          tick >= hive.sound or Enum.any?(hive.bees, &(tick >= due(hive, &1))),
          do: position

    state = Enum.reduce(Enum.sort(working), state, &serve(&2, &1, tick))
    %{state | hives: %{state.hives | wake: wake(state.hives.hives, tick + 1)}}
  end

  # `serverTick`.
  defp serve(state, position, tick) do
    hive = state.hives.hives[position]
    block = Valimc.World.Blocks.get(state.blocks, position)

    state =
      with true <- Beehive.hive?(block),
           {[_ | _] = due, _} <- Enum.split_with(hive.bees, &(tick >= due(hive, &1))),
           false <- stay?(state, position),
           {:ok, state} <- free(state, position, block, hive, due, :tick) do
        state
      else
        _ -> state
      end

    case state.hives.hives[position] do
      %{bees: [_ | _], sound: sound} = hive when tick >= sound ->
        {x, y, z} = position
        sound(state, {x + 0.5, y * 1.0, z + 0.5}, "work")
        put_in(state.hives.hives[position], %{hive | sound: hum(tick + 1)})

      _ ->
        state
    end
  end

  defp stay?(state, position),
    do: Attributes.at(state.dimension, "minecraft:gameplay/bees_stay_in_hive", position)

  defp sound(state, {x, _, z} = at, name) do
    packet = Sounds.packet("minecraft:block.beehive." <> name, :block, at, seed())
    key = Grid.section(state.dimension, Grid.chunk_key(floor(x), floor(z)))
    Valimc.World.publish(key, {:sound, at, 16.0, packet})
  end

  defp seed, do: :rand.uniform(Bitwise.bsl(1, 62))

  ## Coming out

  # `releaseOccupant` of each of `bees` of the hive, `why` being `:tick`
  # (leaving nectar it brought), `:released`, or `{:emergency, to}`, which no
  # night and no wall stops; `to` changes a bee that came out at a point.
  # `{:ok, state}`, or `:stay` where nothing came out.
  defp free(state, position, block, hive, bees, why) do
    {x, y, z} = position
    {dx, _, dz} = Beehive.facing(block)
    blocked = blocked?(state, {x + dx, y, z + dz})
    emergency = match?({:emergency, _}, why)

    if planning?(state) or (blocked and not emergency) do
      :stay
    else
      passed = passed(hive, state.hives.last)

      made =
        for bee <- bees,
            made = made(hive, %{bee | ticks: bee.ticks + passed}, position, why),
            {{width, height}, record} <- List.wrap(made) do
          out = if blocked, do: 0.0, else: 0.55 + width / 2
          at = {x + 0.5 + out * dx, y + 0.5 - height / 2, z + 0.5 + out * dz}
          {bee, at, record}
        end

      if made == [] do
        :stay
      else
        gone = Enum.map(made, &elem(&1, 0))
        left = %{hive | bees: hive.bees -- gone}

        # A hive about to go has no compound left to keep.
        kept = if Map.get(hive, :gone), do: {:ok, state}, else: keep(state, position, left)

        with {:ok, state} <- kept do
          {:ok,
           Enum.reduce(made, state, fn {bee, at, record}, state ->
             state = if honey?(bee, why), do: honey(state, position, block), else: state
             change = with {:emergency, to} when to != nil <- why, do: to.(at), else: (_ -> nil)
             out(state, position, block, at, record, change)
           end)}
        else
          :error -> :stay
        end
      end
    end
  end

  defp blocked?(state, cell) do
    case Mobs.local_or_sibling_block(state, cell) do
      nil -> true
      block -> not Beehive.open?(block, cell)
    end
  end

  defp honey?(bee, :tick), do: nectar?(bee)
  defp honey?(_bee, _why), do: false
  defp nectar?(%{fields: fields}), do: match?({:byte, n} when n != 0, fields["HasNectar"])

  # Every bee of a tick fills the hive as it was before it.
  defp honey(state, position, block) do
    case Beehive.filled(block, &(:rand.uniform(&1) - 1)) do
      ^block ->
        state

      filled ->
        from = Valimc.World.Blocks.get(state.blocks, position)
        action = {:edit, position, from, filled, nil, [:updates]}
        elem(Rules.rule_run(state, %{actions: [action]}), 0)
    end
  end

  # `Occupant.createEntity`: `{{width, height}, record}`, or nil for what does
  # not live in hives.
  defp made(hive, %{type: type} = bee, {x, y, z} = position, why) do
    fields = Map.drop(bee.fields, @forgotten)
    uuid = :crypto.strong_rand_bytes(16)

    with true <- EntityTypes.fetch(type) != nil and EntityTypes.tag?(type, "beehive_inhabitors"),
         {:ok, [{record, _} | _]} <-
           EntityData.made(type, fields, {x + 0.5, y + 0.5, z + 0.5}, uuid),
         data = data(record.data, hive, position, bee, why),
         record = %{record | no_gravity: true, data: data},
         {:ok, {_, row, _}} <- Valimc.Native.mob_section_row(record) do
      {width, height, _} = row.dimensions
      {{width, height}, record}
    else
      _ -> nil
    end
  end

  defp data(%{hive: _} = data, hive, position, %{ticks: ticks} = bee, why) do
    flower =
      if data.flower == nil and hive.flower != nil and :rand.uniform_real() < 0.9,
        do: hive.flower,
        else: data.flower

    data = %{data | hive: position, flower: flower}
    data = if honey?(bee, why), do: %{data | nectar: false, crops: 0}, else: data

    data = %{data | in_love: max(0, data.in_love - ticks)}

    cond do
      data.age_locked -> data
      data.age < 0 -> %{data | age: min(0, data.age + ticks)}
      true -> %{data | age: max(0, data.age - ticks)}
    end
  end

  defp data(data, _hive, _position, _bee, _why), do: data

  defp out(state, {x, y, z} = position, block, {ax, ay, az}, record, change) do
    record = %{record | x: ax, y: ay, z: az}
    sound(state, {x + 0.5, y + 0.5, z + 0.5}, "exit")

    source = %{
      uuid: record.uuid,
      kind: record.type,
      id: nil,
      player: nil,
      spectator: false,
      careful: false,
      dampens: false
    }

    GameEvents.emit_at(:block_change, position, source, block)
    key = route_of(state, {floor(ax), floor(ay), floor(az)})

    if key == state.key,
      do: arrive(state, record, change),
      else: sibling_effect(state, key, {:hive_bee, record, change})
  end

  @doc "A bee that came out of a hive, in the section it came out in, and what it does at once."
  def arrive(state, record, change) do
    case Store.create_record(state.entities.store, state.key, record) do
      {:ok, store, {_, id, _}} -> state |> put_entities(store) |> changed(id, change)
      _ -> state
    end
  end

  defp changed(state, _id, nil), do: state

  defp changed(state, id, {:target, player}),
    do: Shots.native_effect(state, id, {:provoke, player}) || state

  defp changed(state, id, {:stay_out, ticks}) do
    %{store: store} = state.entities

    case store.entries[id] do
      %{native: ref} when ref != nil ->
        put_entities(state, Mobs.native_data(store, ref, id, :stay_out, ticks))

      _ ->
        state
    end
  end

  # `emptyAllLivingFromHive`: what a bee does that came out within four blocks
  # of `player` (their uuid, or nil).
  defp towards(_state, _position, nil), do: nil

  defp towards(state, position, player) do
    case Enum.find(state.player_bodies, &(&1.uuid == player)) do
      nil ->
        nil

      %{position: {px, py, pz}} ->
        calm = smokey?(state, position)
        target = attackable?(state, player)

        fn {x, y, z} ->
          near = (px - x) ** 2 + (py - y) ** 2 + (pz - z) ** 2 <= 16.0

          cond do
            not near -> nil
            calm -> {:stay_out, @stay_out}
            target -> {:target, player}
            true -> nil
          end
        end
    end
  end

  # `Mob.asValidTarget` of a player.
  defp attackable?(state, player) do
    {difficulty, _} = Clock.difficulty()

    difficulty.level != 0 and
      Enum.any?(state.player_sensed, &(&1.uuid == player and not &1.invulnerable))
  end

  def smokey?(state, position),
    do: Beehive.smokey?(position, &Mobs.local_or_sibling_block(state, &1))

  @doc """
  The hive at `position` lets its bees out: all of them (`:emergency`, those
  near turning on `player`), or, `:released`, those the time and its front let.
  """
  def empty(state, position, player \\ nil, why \\ :emergency) do
    case route_of(state, position) do
      key when key == state.key -> empty_own(sync(state), position, player, why)
      key -> sibling_effect(state, key, {:hive_empty, position, why})
    end
  end

  defp empty_own(state, position, player, why) do
    block = Valimc.World.Blocks.get(state.blocks, position)

    with true <- Beehive.hive?(block),
         %{bees: [_ | _] = bees} = hive <- state.hives.hives[position],
         false <- why == :released and stay?(state, position),
         why =
           if(why == :emergency, do: {:emergency, towards(state, position, player)}, else: why),
         {:ok, state} <- free(state, position, block, hive, bees, why) do
      state
    else
      _ -> state
    end
  end

  @doc """
  `angerNearbyBees`: the bees around a hive with no one to attack turn on
  players around it.
  """
  def anger(state, {x, y, z}) do
    box = {x - 8.0, y - 6.0, z - 8.0, x + 9.0, y + 7.0, z + 9.0}

    case for %{uuid: uuid, box: player} <- state.player_bodies,
             Box.intersects?(box, player),
             do: {uuid, attackable?(state, uuid)} do
      [] ->
        state

      players ->
        state = provoke(state, box, players)

        for sx <- [x - 9, x + 9], sz <- [z - 9, z + 9], uniq: true do
          route_of(state, {sx, y, sz})
        end
        |> Enum.reject(&(&1 == state.key))
        |> Enum.reduce(state, &sibling_effect(&2, &1, {:hive_anger, box, players}))
    end
  end

  @doc "This section's bees in `box` with no target turn each on one of `players`."
  def provoke(state, box, players) do
    if Store.has_type?(state.entities.store, @bee) do
      for {id, %{body: %{type: @bee}} = entry} <- state.entities.store.entries,
          Explosion.box_hit?(entry, box),
          {player, true} <- [Enum.random(players)],
          reduce: state,
          do: (state -> changed(state, id, {:target, player}))
    else
      state
    end
  end

  ## What is done to a hive

  @doc "The hive at `position` before its block breaks, for `mined/5`; nil for any other block."
  def standing(state, position, block) do
    if Beehive.hive?(block), do: Map.put(at(sync(state), position), :gone, true)
  end

  @doc """
  `BeehiveBlock.playerDestroy` after the hive `block` at `position` broke:
  its bees (`hive`, `standing/3`) come out angry, unless the tool kept them in.
  """
  def mined(state, _position, _block, nil, _breaker), do: state

  def mined(state, position, block, hive, %{uuid: player, tool: tool}) do
    if Breaking.keeps_bees?(tool) do
      nest(player, block, tool, length(hive.bees))
      state
    else
      why = {:emergency, towards(state, position, player)}

      {state, left} =
        with [_ | _] <- hive.bees,
             {:ok, state} <- free(state, position, block, hive, hive.bees, why) do
          {state, 0}
        else
          _ -> {state, length(hive.bees)}
        end

      nest(player, block, tool, left)
      anger(state, position)
    end
  end

  defp nest(player, block, tool, bees),
    do:
      Advancements.trigger(player, :bee_nest_destroyed, %{
        blocks: block,
        item: tool,
        num_bees_inside: bees
      })

  @doc """
  What the block at `position` drops in creative mode: a hive with bees or
  honey itself with them (`playerWillDestroy`).
  """
  def taken(state, {x, y, z} = position, block) do
    with true <- Beehive.hive?(block) and GameRules.get(:block_drops),
         %{bees: bees} = at(sync(state), position),
         true <- bees != [] or Beehive.honey(block) > 0 do
      stack = BlockData.hive(block, tag(state, position))
      [vx, vz] = for _ <- 1..2, do: :rand.uniform_real() * 0.2 - 0.1

      [
        %{
          uuid: :crypto.strong_rand_bytes(16),
          x: x * 1.0,
          y: y * 1.0,
          z: z * 1.0,
          stack: stack,
          motion: %ItemMotionState{velocity: {vx, 0.2, vz}, pickup_delay: 10}
        }
      ]
    else
      _ -> []
    end
  end

  @doc """
  The honey of the full hive `block` at `position` is gone: a player's shears
  or bottle bring its bees out, and turn those around on them, unless smoke
  calms them.
  """
  def harvested(state, position, player) do
    state = sync(state)

    cond do
      smokey?(state, position) -> state
      at(state, position).bees == [] -> state
      true -> state |> anger(position) |> empty(position, player)
    end
  end

  @doc "`setChanged` of a hive an item was placed from: next to fire its bees leave at once."
  def placed(state, {x, y, z} = position) do
    near = for dx <- -1..1, dy <- -1..1, dz <- -1..1, do: {x + dx, y + dy, z + dz}

    if Beehive.hive?(Valimc.World.Blocks.get(state.blocks, position)) and
         Enum.any?(near, &(Mobs.local_or_sibling_block(state, &1) in @fire)),
       do: empty(state, position),
       else: state
  end

  @doc "`updateShape`: fire beside a hive drives its bees out."
  def burnt(state, edits) do
    for {{x, y, z}, block} <- edits, block in @fire, {dx, dy, dz} <- @steps, reduce: state do
      state ->
        cell = {x + dx, y + dy, z + dz}
        key = route_of(state, cell)

        cond do
          key == state.key and is_map_key(state.block_entities.entries, cell) ->
            empty(state, cell)

          key != state.key and is_map_key(sibling_counts(state, key), cell) ->
            sibling_effect(state, key, {:hive_empty, cell, :emergency})

          true ->
            state
        end
    end
  end

  defp sibling_counts(state, key) do
    case state.siblings do
      %{^key => %{hives: counts}} -> counts
      _ -> %{}
    end
  end

  ## Going in

  @doc """
  The mobs' `steps` less those whose mob goes into a hive with room for it:
  `{entering, steps}`, each entering one with its hive.
  """
  def entering(state, steps) do
    {entering, _} =
      for step <- steps, {:enter_hive, hive} <- step.effects, reduce: {[], %{}} do
        {entering, taken} ->
          more = Map.get(taken, hive, 0)

          if not planning?(state) and room?(state, hive, more),
            do: {[{step, hive} | entering], Map.put(taken, hive, more + 1)},
            else: {entering, taken}
      end

    if entering == [] do
      {[], steps}
    else
      ids = for {%{id: id}, _} <- entering, do: id
      {Enum.reverse(entering), Enum.reject(steps, &(&1.id in ids))}
    end
  end

  defp room?(state, hive, more) do
    key = route_of(state, hive)
    counts = if key == state.key, do: state.hives.counts, else: sibling_counts(state, key)

    Map.get(counts, hive, 0) + more < @capacity and
      Beehive.hive?(Mobs.local_or_sibling_block(state, hive))
  end

  @doc "`BeehiveBlockEntity.addOccupant`: a mob of this section goes into the hive at `hive`."
  def enter(state, {%{id: id}, hive}) do
    store = state.entities.store

    with %{revision: revision, body: body, entity: e} = entry <- store.entries[id],
         %{} = record <- Store.record(entry),
         {:ok, store} <- Store.remove(store, store.epoch, id, revision) do
      source = GameEvents.source(entry)
      state = put_entities(state, store)

      state =
        case Valimc.Entity.Leashes.leash(body) do
          nil ->
            state

          leash ->
            free = with %{holder: {:knot, pos}} <- leash, do: [pos], else: (_ -> [])
            lead = Valimc.Protocol.ItemStack.new("minecraft:lead")
            state |> mob_drops([{{e.x, e.y, e.z}, lead}]) |> Leashes.free_knots(free)
        end

      key = route_of(state, hive)

      if key == state.key,
        do: take_in(state, hive, record, source),
        else: sibling_effect(state, key, {:hive_enter, hive, record, source})
    else
      _ -> state
    end
  end

  @doc "The mob of `record` goes into this section's hive at `position`; with no room it is back."
  def take_in(state, {x, y, z} = position, record, source) do
    state = sync(state)
    block = Valimc.World.Blocks.get(state.blocks, position)
    hive = at(state, position) |> settled(state.hives.last)
    fields = EntityData.of(record) |> Map.drop(["id" | @forgotten])
    bee = %{type: record.type, fields: fields, ticks: 0, least: @stay}
    bee = if nectar?(bee), do: %{bee | least: @nectar_stay}, else: bee
    known = cell(fields["flower_pos"])

    flower =
      if known != nil and (hive.flower == nil or :rand.uniform(2) == 1),
        do: known,
        else: hive.flower

    with true <- length(hive.bees) < @capacity and Beehive.hive?(block),
         {:ok, state} <-
           keep(state, position, %{hive | bees: hive.bees ++ [bee], flower: flower}) do
      sound(state, {x * 1.0, y * 1.0, z * 1.0}, "enter")
      GameEvents.emit_at(:block_change, position, source, block)
      state
    else
      _ ->
        key = route_of(state, {floor(record.x), floor(record.y), floor(record.z)})

        if key == state.key,
          do: adopt_drops(state, [record]),
          else: sibling_effect(state, key, {:entities, nil, [record]})
    end
  end
end
