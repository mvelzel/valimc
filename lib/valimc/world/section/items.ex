defmodule Valimc.World.Section.Items do
  @moduledoc """
  What a tick did to the section's items and other bodies, committed to the
  entity store: movement, displacement by pistons and lids, burning, the hurt
  of objects, portal contacts and the start of merges.
  """
  import Valimc.World.Section
  alias Valimc.Native
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Attached, Body, ItemMerges, Store}
  alias Valimc.World.{Blocks, Clock, EntityPortals, Explosion, Jobs}
  alias Valimc.World.Section.{Arena, CommandBlocks, Enchanted, Hangings, Plans}
  alias Valimc.World.Section.{Rules, Shots, Stands}

  def chunk_publication(state, chunk) do
    case :ets.lookup(state.publication, {:chunk, chunk}) do
      [{_, handle}] -> handle
      [] -> nil
    end
  end

  # The items of a phase's local steps that `Store.advance/4` left unchanged
  # rest (VMC-081l): their next tick, over the same publications and border,
  # is the same as this one, but for their age. An item rests only where
  # what its tick reads (its cell two blocks around) is in this section's
  # chunks, with no pickup delay (or an unlimited one), no portal cooldown,
  # not waiting in a portal and not burning, so only its age moves while it
  # rests.
  defp rest_unchanged(state, store, batch, handles) do
    Enum.zip(batch, handles)
    |> Enum.reduce(store, fn {step, {_, id, revision}}, acc ->
      with true <- revision == step.revision,
           false <- Map.get(step, :waits, false),
           %{kind: :item, motion: motion, entity: %{x: x, z: z}} = entry <- acc.entries[id],
           true <- motion.pickup_delay in [0, 32_767] and motion.portal_cooldown == 0,
           true <- entry[:on_fire] != true and motion.fire_ticks <= 0,
           chunks =
             Enum.uniq(for dx <- [-2, 2], dz <- [-2, 2], do: Grid.chunk_key(x + dx, z + dz)),
           true <- Enum.all?(chunks, &(Grid.region_key(&1) == state.key)),
           deps = Enum.map(chunks, &{&1, chunk_publication(state, &1)}),
           true <- Enum.all?(deps, fn {_, handle} -> handle not in [nil, :absent] end) do
        Store.rest(acc, id, deps, state.game_tick)
      else
        _ -> acc
      end
    end)
  end

  # What the blocks the moved items and orbs passed show, and the redstone ore
  # they lie on.
  defp show_all(state, steps) do
    Enum.reduce(steps, state, fn %{id: id, position: position, motion: motion} = step, acc ->
      acc =
        case step do
          %{met: %{} = met} ->
            entry = acc.entities.store.entries[id]
            if entry, do: show_met(acc, entry, position, met), else: acc

          _ ->
            acc
        end

      if motion.on_ground, do: light_ore(acc, position), else: acc
    end)
  end

  @doc "What the body of `entry` met on its tick to `position` (`Loose.effects/3`)."
  def show_met(state, entry, position, met) do
    source = if entry.kind in [:item, :orb], do: "ambient", else: "neutral"
    quiet = entry.kind == :item or match?(%{body: %{type: "minecraft:tnt"}}, entry)

    met
    |> Valimc.World.Loose.effects(position, source, quiet)
    |> Enum.reduce(state, &Shots.projectile_effect(&2, entry, &1))
  end

  @doc "Redstone ore under what lies at `position` lights up (`RedStoneOreBlock.stepOn`)."
  def light_ore(state, position) do
    cell = Valimc.World.Footsteps.under(position)
    block = if in_region?(state, cell), do: read_block(state, cell)
    lit = block && Valimc.Blocks.RedstoneOre.lights(block)

    if lit do
      edit = {:edit, cell, block, lit, nil, [:updates]}
      elem(Valimc.World.Section.Rules.rule_run(state, %{actions: [edit]}), 0)
    else
      state
    end
  end

  # Which items merge depends only on which items there are, where they
  # stand, their stacks and whether they may merge: the spatial index counts
  # those changes (`Spatial`'s `items`), so a merge pass runs only after one, and
  # an item's velocity or counters alone start none (VMC-081l).
  def start_item_merging(state, now) do
    store = state.entities.store

    # Only items merge: other kinds neither start nor restart a merge plan.
    if state.entities.persistent and
         (state.entities.merge_next == nil or now >= state.entities.merge_next) and
         Valimc.Entity.Spatial.item_count(store.spatial) >= 2 do
      stamp = {store.epoch, store.spatial.items}

      state = %{state | entities: %{state.entities | merge_next: now + 200}}

      if stamp == state.entities.merge_stamp do
        state
      else
        merge_items(state, stamp)
      end
    else
      state
    end
  end

  # A handoff being planned holds the store: the next pass merges.
  defp merge_items(state, stamp) do
    if write_busy(state) == nil do
      Valimc.Data.Metrics.add(:item_merge_jobs)
      {store, _changes} = ItemMerges.merge_near(state.entities.store)
      state = put_entities(state, store)
      %{state | entities: %{state.entities | merge_stamp: stamp}}
    else
      Valimc.Data.Metrics.add(:item_merge_busy)
      state
    end
  end

  defp commit_displaced(state, moved) do
    # What hangs comes off (`BlockAttachedEntity.move`).
    {hung, moved} = Enum.split_with(moved, fn {_, e, _, _, _} -> hangs?(e) end)

    state =
      if hung == [],
        do: state,
        else:
          Hangings.shove(state, for({id, entry, _, _, _} <- hung, uniq: true, do: {id, entry}))

    {items, bodies} = Enum.split_with(moved, fn {_, e, _, _, _} -> e.kind in [:item, :orb] end)

    item_steps =
      for {id, entry, feet, velocity, on_ground} <- items,
          do: %{
            id: id,
            revision: entry.revision,
            physical_revision: entry.physical_revision,
            position: feet,
            motion: %{entry.motion | velocity: velocity, on_ground: on_ground}
          }

    state =
      if item_steps == [], do: state, else: elem(commit_simulated_items(state, item_steps), 1)

    body_steps =
      for {id, entry, feet, velocity, on_ground} <- bodies,
          do: %{
            id: id,
            revision: entry.revision,
            position: feet,
            body: %{entry.body | velocity: velocity, on_ground: on_ground}
          }

    Plans.route_bodies(state, body_steps)
  end

  defp hangs?(%{body: %Body{type: type}}), do: Attached.attached?(type)
  defp hangs?(_entry), do: false

  def displace_own(state, {area, delta, local}) do
    exclude = MapSet.new(local)
    entries = group_entries(state)
    view = Valimc.World.View.new(state.dimension)
    border = Clock.border_snapshot(state.dimension)

    moved =
      if write_busy(state) == nil do
        for {id, entry} <- Enum.sort(state.entities.store.entries),
            not MapSet.member?(exclude, id),
            Valimc.Entity.Displacement.meets?(entry, area),
            {:ok, boxes} <- [Valimc.Entity.Displacement.colliders(entries, entry, delta)],
            {:ok, {feet, velocity, on_ground}} <-
              [
                Valimc.Physics.Kernel.displace(
                  view,
                  Valimc.Entity.Displacement.input(entry),
                  delta,
                  boxes,
                  border
                )
              ],
            do: {id, entry, feet, velocity, on_ground}
      else
        []
      end

    commit_displaced(state, moved)
  end

  def hurt_body(state, uuid, hit) do
    store = state.entities.store

    with {:ok, {_, id, _}} <- Store.find(store, uuid),
         entry = store.entries[id],
         hit = Enchanted.weathered(state, entry, hit),
         {change, outcome} = Stands.resolve(state, entry, hit),
         {:ok, store} <- Store.change_entry(store, id, entry.revision, change) do
      Valimc.Player.Statistics.spared(hit, outcome)

      if entry.kind == :mob and not Stands.stand?(entry),
        do: Valimc.Player.Advancements.Events.struck(hit, outcome)

      state = state |> put_entities(store) |> Shots.combat_feedback(entry, outcome)

      state =
        case outcome do
          %{crystal: point} = outcome ->
            state =
              if outcome.explode,
                do: Shots.explode(state, Explosion.crystal(point, Body.silent?(entry.body))),
                else: state

            Arena.crystal_destroyed(state, entry.entity, hit)

          _ ->
            guarded(state, id, entry, hit)
        end

      state = Enchanted.around(state, entry, outcome)
      {{:ok, Map.drop(outcome, [:crystal, :explode, :feedback, :spared, :enchanted])}, state}
    else
      {:error, _} = error -> {error, state}
    end
  end

  # Piglins mind a player that breaks a chest on a vehicle
  # (`chestVehicleDestroyed`); a creative one's hit only takes it away.
  defp guarded(state, id, %{body: %Body{data: %{items: _}}}, %{
         direct: %{type: "minecraft:player", creative: false, uuid: player}
       }) do
    if Map.has_key?(state.entities.store.entries, id) or
         not Valimc.World.GameRules.get(:entity_drops),
       do: state,
       else: %{
         state
         | mob_events: Enum.take(state.mob_events ++ [{:anger, {:player, player}, true}], -64)
       }
  end

  defp guarded(state, _id, _entry, _hit), do: state

  def commit_simulated_items(state, steps, rest \\ false) do
    steps =
      Enum.flat_map(steps, fn step ->
        case state.entities.store.entries[step.id] do
          %{motion: counters, physical_revision: revision} = entry
          when revision == step.physical_revision ->
            [
              %{
                step
                | revision: entry.revision,
                  motion: %{
                    step.motion
                    | age: counters.age,
                      pickup_delay: counters.pickup_delay,
                      portal_cooldown: counters.portal_cooldown
                  }
              }
            ]

          _ ->
            []
        end
      end)

    route = route_key(state)

    # Items and orbs that burned up (VMC-034n4d) go at once, wherever their
    # step led; the next frame drops their records.
    {dead, steps} = Enum.split_with(steps, &Map.get(&1, :dead, false))

    {local, borders} =
      Enum.split_with(steps, fn %{position: {x, _, z}} ->
        Grid.section(state.dimension, Grid.chunk_key(x, z)) == route
      end)

    # Items and orbs travel through portals.
    {local, state} = portal_contacts(state, local)

    # Motion waits while a plan holds the store; the tick's end publishes it.
    state =
      if write_busy(state) != nil do
        state
      else
        state =
          for %{sounds: [_ | _] = sounds} = step <- dead ++ steps, reduce: state do
            acc ->
              burning(acc, acc.entities.store.entries[step.id], step.position, sounds, "ambient")
          end

        state = burn_up(state, dead)
        doused = for %{doused: cells} <- dead ++ steps, cell <- cells, do: cell

        Enum.reduce(Enum.chunk_every(local, 32), state, fn batch, acc ->
          case Store.advance(acc.entities.store, acc.key, acc.epoch, batch) do
            {:ok, items, handles} ->
              items = if rest, do: rest_unchanged(acc, items, batch, handles), else: items
              %{acc | entities: %{acc.entities | store: items}}

            {:error, _} ->
              acc
          end
        end)
        |> douse(doused)
        |> show_all(steps)
      end

    {nearby, away} =
      borders
      |> Enum.group_by(fn %{position: {x, _, z}} ->
        Grid.section(state.dimension, Grid.chunk_key(x, z))
      end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.split_with(fn {destination, _} -> local_destination?(state, destination) end)

    state =
      for {destination, batch} <- nearby, chunk <- Enum.chunk_every(batch, 32), reduce: state do
        acc -> Plans.move_to_sibling(acc, destination, chunk)
      end

    if away != [] and state.entities.store.ledger.outgoing == nil and state.entities.persistent do
      [{destination, batch} | _] = away

      case Plans.plan_item_change(
             :item_handoff_out,
             {destination, Enum.take(batch, 32), System.monotonic_time(:millisecond) + 250},
             nil,
             state
           ) do
        {:noreply, next} -> {:noreply, next}
        {:reply, _, next} -> {:noreply, next}
      end
    else
      {:noreply, start_item_merging(state, System.monotonic_time(:millisecond))}
    end
  end

  @doc """
  What is heard of `entry`'s burning at `position` (`Valimc.Entity.ItemBurning`):
  its hiss as it goes out and the sizzle of lava, from `source`.
  """
  def burning(state, entry, position, sounds, source) do
    for sound <- sounds, reduce: state do
      state ->
        {name, volume, pitch} =
          case sound do
            :hiss ->
              {"extinguish_fire", 0.7, 1.6 + (:rand.uniform() - :rand.uniform()) * 0.4}

            sizzle when sizzle in [:sizzle, :scorch] ->
              {"burn", 0.4, 2.0 + :rand.uniform() * 0.4}
          end

        name = "minecraft:entity.generic." <> name
        Shots.projectile_effect(state, entry, {:sound, name, source, position, volume, pitch})
    end
  end

  @doc """
  Burning items, orbs and projectiles that went out in a cauldron or powder
  snow lower or break it (VMC-005f); like a mob's, powder snow only by mob
  griefing.
  """
  def douse(state, []), do: state

  def douse(state, cells) do
    melts = Valimc.World.GameRules.get(:mob_griefing)
    elem(Rules.rule_run(state, %{actions: Enum.map(cells, &{:douse, &1, melts})}), 0)
  end

  defp burn_up(state, []), do: state

  defp burn_up(state, dead) do
    store =
      Enum.reduce(dead, state.entities.store, fn step, acc ->
        entry = acc.entries[step.id]

        # A burned shulker box or bundle spills where it burned, or where it
        # was when its move left this section (VMC-004b8).
        with {:ok, next} <- Store.remove(acc, acc.epoch, step.id, step.revision),
             {:ok, next} <- spill_burned(next, state.key, entry, step.position) do
          next
        else
          _ -> acc
        end
      end)

    publish_item_views(%{state | entities: %{state.entities | store: store}})
  end

  defp spill_burned(store, key, %{kind: :item, stack: stack, entity: e}, {x, _, z} = position) do
    position =
      if Grid.region_key(Grid.chunk_key(x, z)) == key, do: position, else: {e.x, e.y, e.z}

    Valimc.Entity.ItemSpill.spill(store, key, stack, position)
  end

  defp spill_burned(store, _key, _entry, _position), do: {:ok, store}

  # A creaking bound to a heart uses no portal (`Creaking.canUsePortal`).
  defp travels(_, %{body: %{type: "minecraft:creaking", data: %{home: home}}}, _)
       when home != nil,
       do: nil

  defp travels(step, entry, touch), do: {step, entry, touch}

  # Entities in portals (VMC-026c, VMC-026d): steps meeting a portal renew
  # their cooldown; one off cooldown starts this owner's single destination job.
  def portal_contacts(state, local) do
    read = fn cells ->
      Blocks.get_many(state.blocks, Enum.filter(cells, &in_region?(state, &1)))
    end

    free = state.entities.portal == nil and not Jobs.running?(state.jobs, :portal)
    entries = state.entities.store.entries
    # A native mob's section renewed the cooldowns of those on cooldown and
    # names the touch of one off it (VMC-081d).
    {natives, others} = Enum.split_with(local, &Map.get(&1, :native, false))

    {others, travel} =
      if others != [] and Blocks.portals?(state.blocks),
        do: EntityPortals.contacts(others, entries, read, free),
        else: {others, nil}

    native =
      if free,
        do:
          Enum.find_value(natives, fn step ->
            Enum.find_value(step.effects, fn
              {:portal, kind, cell} -> travels(step, entries[step.id], {kind, cell})
              _ -> nil
            end)
          end)

    travel =
      case {travel, native} do
        {nil, native} -> native
        {travel, nil} -> travel
        {{a, _, _}, {b, _, _}} -> if b.id < a.id, do: native, else: travel
      end

    local = Enum.sort_by(others ++ natives, & &1.id)

    case travel do
      nil ->
        {local, state}

      {%{native: true} = step, entry, _} = travel ->
        case start_job(state, :portal, EntityPortals.work(travel),
               supervisor: Valimc.TransferWorkers,
               deadline: EntityPortals.deadline(),
               data: %{uuid: entry.entity.uuid}
             ) do
          {:ok, state} ->
            cooldown = EntityPortals.cooldown()

            state =
              case Native.mob_section_cooldown(entry.native, step.id, cooldown) do
                {:ok, {_, events, {position, row}}} ->
                  store =
                    Store.native_change(state.entities.store, step.id, position, row, events)

                  put_in(state.entities.store, store)

                _ ->
                  state
              end

            {local, state}

          {:error, _} ->
            {local, state}
        end

      {local_step, entry, _} = travel ->
        step = local_step

        case start_job(state, :portal, EntityPortals.work(travel),
               supervisor: Valimc.TransferWorkers,
               deadline: EntityPortals.deadline(),
               data: %{uuid: entry.entity.uuid}
             ) do
          {:ok, state} ->
            local = Enum.map(local, &if(&1.id == step.id, do: EntityPortals.renew(&1), else: &1))
            {local, state}

          {:error, _} ->
            {local, state}
        end
    end
  end

  # Moving blocks' pushes (VMC-048b) on the entities this section holds, its
  # sibling sections' and the group's players near them (each owner pushes
  # its own, as `moveCollidedEntities` and `moveStuckEntities` do).
  def push_entities(state, []), do: state

  def push_entities(state, pushes) do
    effects =
      for({key, _} <- state.siblings, key != state.key, do: {key, {:piston_pushes, pushes}}) ++
        [{:players, {:piston_pushes, state.dimension, pushes}}]

    push_own(%{state | sibling_effects: state.sibling_effects ++ effects}, pushes)
  end

  # Pushes reach a body within a few blocks of the moving block.
  defp push_reach?(pushes, {x, y, z}) do
    Enum.any?(pushes, fn {{px, py, pz}, _, _, _, landed} ->
      not landed and
        abs(x - px - 0.5) <= 4.0 and abs(y - py - 0.5) <= 5.0 and abs(z - pz - 0.5) <= 4.0
    end)
  end

  def push_own(state, pushes) do
    candidates =
      for {id, %{entity: %{x: x, y: y, z: z}} = entry} <- Enum.sort(state.entities.store.entries),
          push_reach?(pushes, {x, y, z}),
          body <- push_bodies(entry),
          body != nil,
          do: {id, entry, body}

    if candidates == [] or write_busy(state) != nil do
      state
    else
      {:ok, results} =
        Valimc.Physics.Kernel.pistons(
          Valimc.World.View.new(state.dimension),
          pushes,
          for({_, _, body} <- candidates, do: body),
          Clock.border_snapshot(state.dimension)
        )

      moved =
        for {{id, entry, _}, {feet, velocity, on_ground, true}} <- Enum.zip(candidates, results),
            do: {id, entry, feet, velocity, on_ground}

      commit_displaced(state, moved)
    end
  end

  # What a push reads of an entity (VMC-048b): its box, motion, step height,
  # whether the server simulates it (all but players), its push reaction (an
  # effect cloud's is `IGNORE_ENTITY`), bounce and gravity.
  # A push reads square boxes: a hanging one's is covered by thin ones, any
  # of which being pushed takes it off the wall.
  defp push_bodies(%{body: %Body{type: type} = body, entity: e} = entry) do
    if Attached.attached?(type) do
      {x0, y0, z0, x1, y1, z1} = Attached.box(body, {e.x, e.y, e.z})
      half = min(min(x1 - x0, z1 - z0), 0.25) / 2
      along = fn a, b -> for i <- 0..3, do: a + half + (b - a - 2 * half) * i / 3 end

      for x <- along.(x0, x1) |> Enum.uniq(), z <- along.(z0, z1) |> Enum.uniq() do
        {{x, y0, z}, {half, y1 - y0}, {0.0, 0.0, 0.0}, {false, 0.0, true, false},
         {0.0, false, false, 0.0, 0.98}}
      end
    else
      if Valimc.Entity.Display.inert?(type), do: [], else: [push_body(entry)]
    end
  end

  # `PushReaction.IGNORE_ENTITY` of an armour stand that is a marker.
  defp push_bodies(%{body: %{type: "minecraft:armor_stand", data: %{marker: true}}}), do: []
  defp push_bodies(entry), do: [push_body(entry)]

  defp push_body(%{kind: kind, entity: %{x: x, y: y, z: z}, motion: motion})
       when kind in [:item, :orb] do
    {half, height, gravity} =
      if kind == :item, do: {0.125, 0.25, 0.04}, else: {0.25, 0.5, 0.03}

    gravity = if motion.no_gravity, do: 0.0, else: gravity

    {{x * 1.0, y * 1.0, z * 1.0}, {half, height}, motion.velocity,
     {motion.on_ground, 0.0, true, false}, {0.0, false, false, gravity, 0.98}}
  end

  # A mob (VMC-081d) from its row.
  defp push_body(%{
         kind: :mob,
         entity: %{x: x, y: y, z: z},
         body: %Valimc.Entity.NativeBody{} = row
       }) do
    {width, height, _} = row.dimensions
    gravity = if row.no_gravity, do: 0.0, else: row.gravity

    {{x * 1.0, y * 1.0, z * 1.0}, {width / 2, height}, row.velocity,
     {row.on_ground, row.step_height * 1.0, true, false}, {0.0, false, true, gravity * 1.0, 0.98}}
  end

  defp push_body(%{kind: :object, entity: %{x: x, y: y, z: z}, body: %Body{} = body}) do
    case Valimc.Data.EntityTypes.fetch(body.type) do
      nil ->
        nil

      facts ->
        gravity = if body.no_gravity, do: 0.0, else: 0.04

        {{x * 1.0, y * 1.0, z * 1.0},
         {Valimc.Data.Float32.round(facts.width) / 2, Valimc.Data.Float32.round(facts.height)},
         body.velocity, {body.on_ground, 0.0, true, body.type == "minecraft:area_effect_cloud"},
         {0.0, false, false, gravity, 0.98}}
    end
  end

  defp push_body(_), do: nil

  def apply_tick_effects(state, []), do: state

  def apply_tick_effects(state, effects) do
    state = Rules.schedule_ticks(state, effects)

    # Command blocks' ticks, each in turn (VMC-053r2).
    state =
      Enum.reduce(effects, state, fn
        {:command, position}, state -> CommandBlocks.tick(state, position)
        _, state -> state
      end)

    edits = for {:set, position, block} <- effects, into: %{}, do: {position, block}

    # A block that falls (VMC-050a2) leaves its fluid and becomes a falling
    # block at its cell's bottom centre (`FallingBlockEntity.fall`).
    falls = for {:fall, position, block} <- effects, do: {position, block}

    edits =
      Enum.reduce(falls, edits, fn {p, b}, acc ->
        Map.put(acc, p, Valimc.Data.BlockFacts.fluid_remains(b))
      end)

    records =
      for {{x, y, z} = position, block} <- falls do
        body = Body.falling_block(Valimc.Blocks.FallingBlock.falling_state(block), position)
        Store.body_record(body, :crypto.strong_rand_bytes(16), {x + 0.5, y * 1.0, z + 0.5})
      end

    # Mobs a block made (VMC-043e: a turtle egg's hatchlings), with the data,
    # yaw and portal cooldown it gave them, not finalized (`EntityType.create`)
    # unless it names a spawn reason (`EntityType.spawn`).
    records =
      records ++
        for {:mob, type, at, opts} <- effects,
            {:ok, body} <- [made(type, opts[:finalize])] do
          body = %{
            body
            | data: Map.merge(body.data, Map.get(opts, :data, %{})),
              yaw: Map.get(opts, :yaw, body.yaw),
              portal_cooldown: Map.get(opts, :portal_cooldown, 0),
              mob: Map.merge(body.mob, Map.take(opts, [:persistent]))
          }

          Store.body_record(body, :crypto.strong_rand_bytes(16), at)
        end

    # Their sounds (`playSound(null, pos, ...)`) and level events.
    for {:sound, position, name, volume, pitch} <- effects,
        do: Valimc.World.Sounds.play(position, name, :block, volume, pitch)

    for {:game_event, event, position, block} <- effects,
        do: Valimc.World.GameEvents.emit_at(event, position, nil, block)

    level_events = for {:level_event, position, type, data} <- effects, do: {position, type, data}
    if level_events != [], do: publish_level_events(state, level_events)

    Shots.commit_landings(state, edits, records)
  end

  defp made(type, nil), do: Body.new(type)
  defp made(type, reason), do: Body.spawned(type, reason)
end
