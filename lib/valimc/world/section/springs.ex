defmodule Valimc.World.Section.Springs do
  @moduledoc """
  A section's conduits and potent sulfur (VMC-045d), which their block entities
  tick after its entities: `Valimc.Blocks.Conduit` and
  `Valimc.Blocks.PotentSulfur` say what they do.

  `state.springs` holds each as its block entity (`entry`) had it when it was
  read: a conduit's frame, target and next sound, potent sulfur's kind and
  countdown. It is read again only when the section's block entities changed,
  and block changes keep the kinds. `gas`, `turns` and `jets` name the potent
  sulfur with something to do, so what is dry costs nothing.

  Frames, columns and entities are read from the whole group, so both work
  across a section's border.
  """
  import Valimc.World.Section
  import Valimc.Blocks.PotentSulfur, only: [sulfur?: 1]
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.{Conduit, PotentSulfur}
  alias Valimc.Data.{BlockFacts, Box, EntityTypes, Grid}
  alias Valimc.Entity.{Attached, Body, Display, NativeBody}

  alias Valimc.World.{
    BlockEntities,
    Blocks,
    Dimension,
    Explosion,
    GameEvents,
    RainQuery,
    Sounds,
    Tickets,
    View
  }

  alias Valimc.World.Section.{Mobs, Riding, Rules, Shots}

  @conduit Types.type_named("minecraft:conduit")
  @sulfur Types.type_named("minecraft:potent_sulfur")
  @types [@conduit, @sulfur]
  @dragon "minecraft:ender_dragon"
  @first Enum.min(Conduit.states())
  @last Enum.max(Conduit.states())
  @look 40
  # Blocks from a box to the middle of the widest entity that meets it.
  @widest 4
  # The side of the squares the living are sorted into for the gas.
  @square 8

  defguardp spring?(block) when sulfur?(block) or block in @first..@last

  def new, do: %{seen: %{}, conduits: %{}, sulfur: %{}, gas: [], turns: [], jets: []}

  ## Blocks

  @doc """
  The section after the blocks of `changes` (`position => block`) replaced
  `previous`: new ones get their block entity, and potent sulfur its new kind.
  """
  def changed(state, changes, previous) do
    case for {_, block} = change <- changes, spring?(block), do: change do
      [] -> state
      springs -> state |> born(springs) |> turned(springs, previous)
    end
  end

  defp born(%{block_entities: entities} = state, springs) do
    new =
      for {position, block} <- springs,
          BlockEntities.live(entities, position, block) == nil,
          into: %{} do
        {:ok, nbt} = BlockEntities.encode_nbt(if sulfur?(block), do: saved(-1), else: target(nil))
        {position, {Types.type_id(block), nbt}}
      end

    with true <- new != %{}, {:ok, entities} <- BlockEntities.add(entities, new) do
      %{state | block_entities: entities}
    else
      _ -> state
    end
  end

  # `PotentSulfurBlock.validBlockState`: what becomes a geyser starts its rest anew.
  defp turned(%{springs: springs} = state, changes, previous) do
    sulfur =
      for {position, block} <- changes,
          sulfur?(block),
          known = springs.sulfur[position],
          kind = PotentSulfur.kind(block),
          reduce: springs.sulfur do
        sulfur ->
          fresh? = kind == :dormant and kind_of(previous[position]) not in [:dormant, :erupting]
          known = if fresh?, do: %{known | countdown: -1, saved: false}, else: known
          Map.put(sulfur, position, %{known | kind: kind})
      end

    if sulfur == springs.sulfur, do: state, else: %{state | springs: sorted(springs, sulfur)}
  end

  defp kind_of(block) when sulfur?(block), do: PotentSulfur.kind(block)
  defp kind_of(_), do: nil

  @doc "What the players and mobs around notice of the geysers that `edits` started (`onPlace`)."
  def erupted(state, edits, previous) do
    for {{x, _, z} = position, block} <- edits,
        sulfur?(block) and previous[position] != block,
        kind = PotentSulfur.kind(block),
        kind in [:erupting, :continuous] do
      # Their clients count the plume from it.
      event =
        Valimc.Protocol.Packets.block_event(position, 0, 0, Valimc.Data.Blocks.block_id(block))

      key = Grid.section(state.dimension, Grid.chunk_key(x, z))
      Valimc.World.publish(key, {:sound, centre(position), 64.0, event, nil})
      name = if kind == :continuous, do: "geyser_continuous_eruption", else: "geyser_eruption"
      Sounds.play(position, "minecraft:block.potent_sulfur." <> name, :block)
      GameEvents.emit_at(:block_activate, position, nil, block)
    end

    :ok
  end

  ## The index

  defp sync(%{block_entities: %{entries: entries}, springs: %{seen: seen}} = state)
       when entries === seen,
       do: state

  defp sync(%{block_entities: %{entries: entries}, springs: springs} = state) do
    {conduits, sulfur} =
      for {position, %{type: type} = entry} <- entries, type in @types, reduce: {%{}, %{}} do
        {conduits, sulfur} when type == @conduit ->
          {Map.put(conduits, position, conduit(springs.conduits[position], entry)), sulfur}

        {conduits, sulfur} ->
          case sulfur(state, springs.sulfur[position], position, entry) do
            nil -> {conduits, sulfur}
            known -> {conduits, Map.put(sulfur, position, known)}
          end
      end

    %{state | springs: sorted(%{springs | seen: entries, conduits: conduits}, sulfur)}
  end

  defp conduit(%{entry: entry} = known, entry), do: known

  defp conduit(known, entry) do
    target =
      case fields(entry)["Target"] do
        {:int_array, <<uuid::binary-16>>} -> uuid
        _ -> nil
      end

    Map.merge(known || %{size: 0, next: 0}, %{entry: entry, target: target})
  end

  defp sulfur(_state, %{entry: entry} = known, _position, entry), do: known

  defp sulfur(state, known, position, entry) do
    countdown =
      case fields(entry)["countdown"] do
        {:int, countdown} -> countdown
        _ -> -1
      end

    kind = if known, do: known.kind, else: kind_of(Blocks.get(state.blocks, position))
    if kind, do: %{entry: entry, kind: kind, countdown: countdown, saved: true}
  end

  defp fields(%{nbt: nbt}) do
    {:ok, {:compound, fields}} = Valimc.Data.NBT.read(nbt)
    fields
  end

  defp sorted(springs, sulfur) do
    named = fn kinds -> for {at, %{kind: kind}} <- sulfur, kind in kinds, do: at end

    %{
      springs
      | sulfur: sulfur,
        gas: named.([:wet, :dormant]),
        turns: named.([:dormant, :erupting]),
        jets: named.([:erupting, :continuous])
    }
  end

  ## The tick

  @doc "Whether a tick would do nothing."
  def still?(%{block_entities: %{entries: entries}, springs: springs}),
    do:
      springs.conduits == %{} and springs.gas == [] and springs.jets == [] and
        entries === springs.seen

  @doc "The block entities' tick at game tick `tick`, in the chunks that tick."
  def tick(state, tick) do
    case sync(state) do
      %{springs: %{conduits: conduits, gas: [], jets: []}} = state when conduits == %{} ->
        state

      %{springs: springs} = state ->
        state = Enum.reduce(Enum.sort(springs.conduits), state, &conduit_tick(&2, &1, tick))
        state = launch(state, simulated(state, springs.jets))

        state =
          if rem(tick, 20) == 0,
            do: Enum.reduce(simulated(state, springs.turns), state, &turn(&2, &1)),
            else: state

        if rem(tick, 10) == 0, do: gas(state, simulated(state, springs.gas)), else: state
    end
  end

  defp simulated(state, positions), do: Enum.filter(positions, &simulated?(state, &1))

  defp simulated?(state, {x, _, z}),
    do: Tickets.simulated?(state.tickets, Grid.chunk_key(x, z))

  ## Conduits

  defp conduit_tick(state, {position, conduit}, tick) do
    cond do
      rem(tick, @look) != 0 and not Conduit.active?(conduit.size) ->
        state

      not simulated?(state, position) ->
        state

      rem(tick, @look) == 0 ->
        state |> look(position, conduit) |> hum(position, tick)

      true ->
        hum(state, position, tick)
    end
  end

  defp look(state, position, %{size: before} = conduit) do
    size =
      case Conduit.frame(position, &Mobs.local_or_sibling_block(state, &1)) do
        :unknown -> before
        size -> size
      end

    active? = Conduit.active?(size)

    if active? != Conduit.active?(before),
      do: conduit_sound(position, if(active?, do: "activate", else: "deactivate"))

    state = put_conduit(state, position, %{conduit | size: size})

    if active? do
      for %{uuid: uuid, position: at} <- state.player_bodies,
          Conduit.reaches?(position, size, at),
          do: send(self(), {:player, uuid, {:soaked, [Conduit.power()]}})

      hunt(state, position, Conduit.hunts?(size))
    else
      state
    end
  end

  # `updateAndAttackTarget`.
  defp hunt(state, position, hunts?) do
    %{target: before} = state.springs.conduits[position]

    found =
      cond do
        not hunts? -> nil
        before == nil -> pick(state, position)
        true -> held(state, position, before)
      end

    state = if found, do: strike(state, found), else: state
    target = if found, do: elem(found, 1).entity.uuid

    if target == before,
      do: state,
      else: write_target(state, position, target)
  end

  defp pick(state, position) do
    box = Conduit.hunting_box(position)
    view = View.new(state.dimension)

    state
    |> around(box)
    |> Enum.filter(fn
      {_, %{body: %{type: type}} = entry} ->
        living?(entry) and EntityTypes.fetch(type).enemy and Explosion.box_hit?(entry, box) and
          wet?(entry, view)

      _ ->
        false
    end)
    |> case do
      [] -> nil
      candidates -> Enum.random(candidates)
    end
  end

  defp living?(%{body: %NativeBody{alive: alive}}), do: alive
  defp living?(_entry), do: false

  # `isInWaterOrRain`.
  defp wet?(%{body: %{in_water: true}}, _view), do: true

  # The dragon's body does not keep whether it is in water.
  defp wet?(%{body: %{type: @dragon}, entity: e} = entry, view) do
    {x0, y0, z0, x1, y1, z1} = Explosion.box(entry)

    cells =
      for x <- floor(x0)..floor(x1),
          y <- floor(y0)..floor(y1),
          z <- floor(z0)..floor(z1),
          do: {x, y, z}

    view
    |> View.blocks(cells)
    |> Enum.any?(&(is_integer(&1) and BlockFacts.fluid(&1).kind == :water)) or
      RainQuery.sample({e.x, e.y, e.z}, y1, view) == {:ok, true}
  end

  defp wet?(%{entity: %{x: x, y: y, z: z}, body: body}, view) do
    {_, height, _} = Body.dimensions(body)
    RainQuery.sample({x, y, z}, y + height, view) == {:ok, true}
  end

  defp held(state, position, uuid) do
    Enum.find(group_entries(state), fn {_, entry} ->
      match?(%{entity: %{uuid: ^uuid}}, entry) and living?(entry)
    end)
    |> case do
      {_, %{entity: %{x: x, y: y, z: z}}} = found ->
        if Conduit.holds?(position, {x, y, z}), do: found

      nil ->
        nil
    end
  end

  defp strike(state, {id, %{entity: %{x: x, y: y, z: z}}}) do
    sound = "minecraft:block.conduit.attack.target"
    at = {x, y, z}
    key = Grid.section(state.dimension, Grid.chunk_key(floor(x), floor(z)))
    packet = Sounds.packet(sound, :block, at, :rand.uniform(Bitwise.bsl(1, 62)))
    Valimc.World.publish(key, {:sound, at, 16.0, packet})

    case group_entry(state, id) do
      {key, store, entry} ->
        change = Explosion.change(entry, {:hurt, 4.0, nil, :magic})
        change_group_entry(state, key, store, id, change)

      nil ->
        state
    end
  end

  defp write_target(state, position, target) do
    state = write(state, position, @conduit, target(target))
    entry = state.block_entities.entries[position]
    conduit = %{state.springs.conduits[position] | target: target, entry: entry}
    # Clients show whom it strikes.
    Rules.publish_block_entity(state, position)
    put_conduit(state, position, conduit)
  end

  defp target(nil), do: {:compound, %{}}
  defp target(uuid), do: {:compound, %{"Target" => {:int_array, uuid}}}

  # Its hum while it works: every four seconds, and now and then a short one.
  defp hum(state, position, tick) do
    conduit = state.springs.conduits[position]

    cond do
      not Conduit.active?(conduit.size) ->
        state

      tick > conduit.next ->
        if rem(tick, 80) == 0, do: conduit_sound(position, "ambient")
        conduit_sound(position, "ambient.short")
        next = tick + 60 + :rand.uniform(40) - 1
        put_conduit(state, position, %{conduit | next: next})

      true ->
        if rem(tick, 80) == 0, do: conduit_sound(position, "ambient")
        state
    end
  end

  defp conduit_sound(position, name),
    do: Sounds.play(position, "minecraft:block.conduit." <> name, :block)

  defp put_conduit(state, position, conduit),
    do: put_in(state.springs.conduits[position], conduit)

  ## Potent sulfur

  # The cells above one that matter, and the water in them.
  defp above(state, {x, y, z}) do
    {min_y, height} = Dimension.bounds(state.dimension)
    top = min(y + PotentSulfur.reach(), min_y + height - 1)

    with true <- top > y,
         {:ok, states} <- Blocks.read_box(state.blocks, {x, y + 1, z}, {x, top, z}) do
      cells = for <<block::16 <- states>>, do: block
      # Nothing is above the world.
      cells = cells ++ List.duplicate(0, y + PotentSulfur.reach() - top)
      {cells, PotentSulfur.depth(cells)}
    else
      _ -> {[], nil}
    end
  end

  # `LAUNCH_ENTITY_TICKER` of every geyser at once: one pass over the entities.
  defp launch(state, []), do: state

  defp launch(state, jets) do
    columns =
      for {x, _, z} = position <- jets,
          {cells, depth} when depth != nil <- [above(state, position)],
          into: %{},
          do: {{x, z, position}, PotentSulfur.column(position, cells, depth)}

    by_cell = Enum.group_by(columns, fn {{x, z, _}, _} -> {x, z} end, &elem(&1, 1))

    for %{uuid: uuid, box: box} <- state.player_bodies,
        columns_at(by_cell, box) != [],
        do: send(self(), {:player, uuid, :geyser})

    for {{x, z, _}, _} <- columns, uniq: true do
      reach = {x - @widest, 0, z - @widest, x + 1 + @widest, 0, z + 1 + @widest}
      sections(reach)
    end
    |> Enum.concat()
    |> Enum.uniq()
    |> Enum.flat_map(&entries(state, &1))
    |> Enum.reduce(state, fn {id, entry}, acc ->
      with true <- thrown?(entry),
           [_ | _] = columns <- columns_at(by_cell, Explosion.box(entry)) do
        Enum.reduce(columns, acc, fn {_, limit}, acc -> throw_up(acc, id, limit) end)
      else
        _ -> acc
      end
    end)
  end

  defp columns_at(by_cell, {x0, _, z0, x1, _, z1} = box) do
    for x <- floor(x0)..floor(x1),
        z <- floor(z0)..floor(z1),
        {column, _} = found <- Map.get(by_cell, {x, z}, []),
        Box.intersects?(column, box),
        do: found
  end

  # `canSimulateMovement`, not a passenger and not in `not_affected_by_geysers`.
  # What a player steers their client throws up.
  defp thrown?(%{kind: kind}) when kind in [:item, :orb], do: true

  defp thrown?(%{body: %{type: type} = body}) do
    {passengers, vehicle} = Body.riding(body)

    vehicle == nil and Riding.driver(passengers) == nil and Body.alive?(body) and
      not Attached.attached?(type) and not Display.inert?(type) and
      not EntityTypes.tag?(type, "not_affected_by_geysers")
  end

  defp throw_up(state, id, limit) do
    case group_entry(state, id) do
      {_, _, %{native: ref}} when ref != nil ->
        Shots.native_effect(state, id, {:geyser, limit}) || state

      {key, store, entry} ->
        {_, vy, _} = velocity(entry)
        state = if vy > -0.5, do: cushion(state, key, store, id, entry), else: state

        if vy < limit do
          {key, store, entry} = group_entry(state, id)
          change = Explosion.change(entry, {:push, {0.0, PotentSulfur.force(), 0.0}})
          change_group_entry(state, key, store, id, change)
        else
          state
        end

      nil ->
        state
    end
  end

  # `checkFallDistanceAccumulation`: a falling block it holds has fallen no
  # further than one block (VMC-060a).
  defp cushion(state, key, store, id, %{body: %Body{data: %{fall_distance: fallen}} = body})
       when fallen > 1.0,
       do:
         change_group_entry(
           state,
           key,
           store,
           id,
           {:body, %{body | data: %{body.data | fall_distance: 1.0}}, []}
         )

  defp cushion(state, _key, _store, _id, _entry), do: state

  defp velocity(%{kind: kind} = entry) when kind in [:item, :orb],
    do: (Map.get(entry, :motion) || %Valimc.Entity.ItemMotionState{}).velocity

  defp velocity(%{body: body}), do: body.velocity

  # A geyser's rest or eruption counts down and ends.
  defp turn(state, position) do
    %{kind: kind, countdown: before} = sulfur = state.springs.sulfur[position]

    case above(state, position) do
      {_, nil} ->
        state

      {_, depth} ->
        seed = Valimc.World.Spec.current().seed
        left = PotentSulfur.countdown(kind, before, position, depth, seed)
        state = put_countdown(state, position, %{sulfur | countdown: left, saved: false})
        # A new turn is saved as it starts; the seconds with the section.
        state = if before <= 0, do: save(state, position), else: state
        if left == 0, do: switch(state, position, kind), else: state
    end
  end

  defp switch(state, position, kind) do
    from = PotentSulfur.state(kind)
    next = PotentSulfur.next(kind)
    edit = {:edit, position, from, PotentSulfur.state(next), nil, [:updates]}
    {state, _} = Rules.rule_run(state, %{actions: [edit]})
    if next == :dormant, do: GameEvents.emit_at(:block_deactivate, position, nil, from)
    state
  end

  # Only its countdown changed, which no list names.
  defp put_countdown(state, position, sulfur),
    do: put_in(state.springs.sulfur[position], sulfur)

  @doc "The section with every countdown in its block entity, as it is saved whole."
  def save(%{springs: %{sulfur: sulfur}} = state) do
    for {position, %{saved: false}} <- sulfur, reduce: state do
      state -> save(state, position)
    end
  end

  defp save(state, position) do
    %{countdown: countdown} = sulfur = state.springs.sulfur[position]
    state = write(state, position, @sulfur, saved(countdown))
    entry = state.block_entities.entries[position]
    put_countdown(state, position, %{sulfur | entry: entry, saved: true})
  end

  defp saved(countdown), do: {:compound, %{"countdown" => {:int, countdown}}}

  # `SERVER_NAUSEA_EFFECT_TICKER` of all of them: each reads its water only with
  # someone near.
  defp gas(state, []), do: state

  defp gas(state, positions) do
    players =
      for %{uuid: uuid, box: box, eye: eye} <- state.player_bodies,
          do: {{:player, uuid}, box, eye}

    keys =
      for {x, _, z} <- positions, uniq: true, do: sections({x - 8, 0, z - 8, x + 9, 0, z + 9})

    mobs =
      for key <- keys |> Enum.concat() |> Enum.uniq(),
          {id, %{body: %NativeBody{alive: true} = body, entity: %{x: x, y: y, z: z}} = entry} <-
            entries(state, key),
          do: {{:mob, id}, Explosion.box(entry), {x, y + elem(body.dimensions, 2), z}}

    near =
      for {_, {x0, _, z0, x1, _, z1}, _} = living <- players ++ mobs,
          sx <- square(x0 - 4)..square(x1 + 4),
          sz <- square(z0 - 4)..square(z1 + 4),
          reduce: %{} do
        near -> Map.update(near, {sx, sz}, [living], &[living | &1])
      end

    if near == %{}, do: state, else: Enum.reduce(positions, state, &breathe(&2, &1, near))
  end

  defp square(v), do: Integer.floor_div(floor(v), @square)

  defp breathe(state, {x, y, z} = position, near) do
    around =
      for {_, {_, y0, _, _, y1, _}, _} = living <- Map.get(near, {square(x), square(z)}, []),
          y1 > y and y0 < y + 8,
          do: living

    with [_ | _] <- around, {_, depth} when depth != nil <- above(state, position) do
      source = {x, y + 1 + depth, z}
      cloud = PotentSulfur.cloud(source)
      block = &Mobs.local_or_sibling_block(state, &1)

      for {who, box, eye} <- around,
          Box.intersects?(cloud, box),
          PotentSulfur.reaches?(source, eye, block),
          reduce: state do
        state -> sicken(state, who)
      end
    else
      _ -> state
    end
  end

  defp sicken(state, {:player, uuid}) do
    send(self(), {:player, uuid, {:splash, [PotentSulfur.nausea()], nil}})
    state
  end

  defp sicken(state, {:mob, id}),
    do: Shots.native_effect(state, id, PotentSulfur.nausea()) || state

  ## Shared

  # The entities of the sections `box` touches, and of those just past it: an
  # entity is in the section of its middle.
  defp around(state, {x0, y0, z0, x1, y1, z1}) do
    {x0 - @widest, y0, z0 - @widest, x1 + @widest, y1, z1 + @widest}
    |> sections()
    |> Enum.flat_map(&entries(state, &1))
  end

  defp sections({x0, _, z0, x1, _, z1}) do
    {cx0, cz0} = Grid.chunk_key(floor(x0), floor(z0))
    {cx1, cz1} = Grid.chunk_key(floor(x1), floor(z1))
    for cx <- cx0..cx1, cz <- cz0..cz1, uniq: true, do: Grid.region_key({cx, cz})
  end

  defp entries(%{key: key} = state, key), do: Map.to_list(state.entities.store.entries)

  defp entries(state, key) do
    case state.siblings do
      %{^key => %{entities: store}} -> Map.to_list(store.entries)
      _ -> []
    end
  end

  defp write(state, {x, _, z} = position, type, tag) do
    case BlockEntities.write(state.block_entities, position, type, tag) do
      {:ok, entities} ->
        Rules.light_changed(%{state | block_entities: entities}, [Grid.chunk_key(x, z)])

      _ ->
        state
    end
  end

  defp centre({x, y, z}), do: {x + 0.5, y + 0.5, z + 0.5}
end
