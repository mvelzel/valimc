defmodule Valimc.World.Section.Shots do
  @moduledoc """
  Projectiles, area effect clouds, evoker fangs and explosions (VMC-037o,
  VMC-044d3, `World.Projectiles`), and the attacks by which mobs start them:
  what each hits is hurt here, a player through the group's sessions.
  """
  use Valimc.Data.Tags
  import Valimc.World.Section
  alias Valimc.{Native, World}
  alias Valimc.Blocks.Lightable

  alias Valimc.Entity.{
    Body,
    EffectCloud,
    EvokerFangs,
    FireworkRocket,
    FishingHook,
    LightningBolt,
    Projectile,
    Store
  }

  alias Valimc.Player.Advancements
  alias Valimc.Player.Advancements.Events
  alias Valimc.Player.PlayerList
  alias Valimc.Player.Statistics

  alias Valimc.World.{
    Attributes,
    BlockBatch,
    Clock,
    EntityPortals,
    Explosion,
    GameEvents,
    Hearts,
    Jobs
  }

  alias Valimc.World.Projectiles
  require Hearts
  alias Valimc.World.Scoreboard.Allies

  alias Valimc.World.Section.{
    Arena,
    Enchanted,
    Fishing,
    Hangings,
    ItemSpawners,
    Pearls,
    Plans,
    Rules,
    Stands,
    Storms
  }

  @hanging Valimc.Entity.OminousItemSpawner.type()
  @target Valimc.Data.Blocks.id("target")
  @dripleaf Valimc.Data.Blocks.id("big_dripleaf")
  @chimes for name <- ~w(amethyst_block budding_amethyst amethyst_cluster large_amethyst_bud
                         medium_amethyst_bud small_amethyst_bud),
              do: Valimc.Data.Blocks.id(name)
  @flower Valimc.Data.Blocks.id("chorus_flower")
  @pot Valimc.Data.Blocks.id("decorated_pot")
  @brittle [@flower, @pot]
  @spikes for name <- ~w(pointed_dripstone sulfur_spike icicle), do: Valimc.Data.Blocks.id(name)
  @heads "minecraft:charged_creeper/root"

  # Landed falling blocks place in this section's next frame with their
  # updates (`setBlockAndUpdate`); dropped ones' items join the store.
  def commit_landings(state, edits, records) do
    state =
      with true <- map_size(edits) > 0,
           {:ok, batch} <- BlockBatch.prepare(edits),
           {:ok, proposal} <- Rules.block_proposal(state, batch) do
        Rules.publish_blocks(state, batch, proposal)
      else
        _ -> state
      end

    cond do
      records == [] ->
        state

      planning?(state) ->
        %{state | entities: %{state.entities | dropped: state.entities.dropped ++ records}}

      true ->
        adopt_drops(state, records)
    end
  end

  # Projectiles, area effect clouds and evoker fangs (VMC-037o, VMC-044d3,
  # `World.Projectiles`): one kernel call moves the section's projectiles;
  # each step's hit goes through the hurt path (this section's mobs at once,
  # the group's players by their sessions) and its effects apply here; they
  # travel as mobs do. Clouds, fangs, lightning bolts and what hangs over an
  # ominous trial (which never move) tick here.
  @still [EffectCloud.type(), EvokerFangs.type(), LightningBolt.type(), @hanging]
  @hook FishingHook.type()
  def tick_projectiles(state) do
    {projectiles, clouds, hooks} =
      for {id, %{body: %Body{type: type}} = entry} <-
            Store.in_chunks(state.entities.store, state.tickets.simulated, :object),
          Projectile.projectile?(type) or type in @still or type == @hook,
          Map.get(entry.body.data, :world_tick) != state.game_tick,
          not Store.simulated?(entry, state.game_tick),
          reduce: {[], [], []} do
        {p, c, h} ->
          cond do
            type == @hook -> {p, c, [{id, entry} | h]}
            Projectile.projectile?(type) -> {[{id, entry} | p], c, h}
            true -> {p, [{id, entry} | c], h}
          end
      end

    if (projectiles == [] and clouds == [] and hooks == []) or write_busy(state) != nil or
         busy_siblings(state) != [] do
      state
    else
      state |> tick_shots(projectiles, clouds) |> Fishing.tick(hooks)
    end
  end

  defp tick_shots(state, [], []), do: state

  defp tick_shots(state, projectiles, clouds) do
    {projectiles, state} = Enum.map_reduce(projectiles, state, &enchanted/2)
    {projectiles, state} = Pearls.leave(state, projectiles)
    {projectiles, state} = travel(state, projectiles)

    # An arrow in the ground meets nobody, and needs its owner when it falls.
    {targets, part_targets, projectiles} =
      if clouds == [] and Enum.all?(projectiles, &stuck?/1) do
        {[], [], projectiles}
      else
        targets = projectile_targets(state)
        parts = projectile_targets(state, :shots) ++ Hangings.targets(state, projectiles)
        {targets, parts, Enum.map(projectiles, &owned(&1, targets, state))}
      end

    living = living_targets(targets)
    state = Enum.reduce(Enum.sort(clouds), state, &tick_cloud(&2, &1, living))

    steps =
      Projectiles.step(
        Enum.sort(projectiles),
        part_targets,
        Clock.border_snapshot(),
        Attributes.fast_lava?(state.dimension)
      )

    {difficulty, _} = Clock.difficulty()

    context = %{
      mob_griefing: Valimc.World.GameRules.get(:mob_griefing),
      difficulty: elem({:peaceful, :easy, :normal, :hard}, difficulty.level),
      targets: living,
      read: &read_block(state, &1),
      thundering: Rules.thundering?(state),
      sees_sky: &World.Lightning.sees_sky?(World.View.new(state.dimension), &1)
    }

    by_id = Map.new(part_targets, &{&1.id, &1})
    view = World.View.new(state.dimension)
    read = fn cells -> Map.new(Enum.zip(cells, World.View.blocks(view, cells))) end

    if GameEvents.listening?(), do: loosed(steps)

    ids = MapSet.new(steps, &elem(&1, 0))
    again = &Projectiles.step([&1], part_targets, Clock.border_snapshot(), &2)

    {state, moves, _turned} =
      Enum.reduce(steps, {state, [], %{}}, fn {id, entry, result}, {acc, moves, turned} ->
        # One an earlier projectile turned flies its own tick anew.
        {id, entry, result} =
          case turned do
            %{^id => body} ->
              hd(again.({id, %{entry | body: body}}, state.dimension == :the_nether))

            _ ->
              {id, entry, result}
          end

        {acc, moves, turned} =
          turn(acc, entry, Projectiles.turns(entry, result, by_id), {moves, turned, ids})

        acc =
          Enum.reduce(
            Projectiles.passed(entry, result, context),
            acc,
            &projectile_effect(&2, entry, &1)
          )

        plan =
          case Projectiles.portal(entry, result, read) do
            {:enter, {:keep, body, _, _} = plan} ->
              Pearls.entered(body)
              plan

            {:on, entry} ->
              Projectiles.plan(entry, result, by_id, context)
          end

        {acc, moves} = run_projectile(acc, id, entry, plan, moves)
        {acc, moves, turned}
      end)

    state = Pearls.follow(state, projectiles, moves)

    moved =
      for {id, _, result} <- steps,
          match?({:ok, _, _, _, _}, result) or match?({:returning, _, _}, result),
          do: id

    state =
      put_in(
        state.entities.store,
        Store.mark_simulated(state.entities.store, moved, state.game_tick)
      )

    Plans.route_bodies(state, Enum.reverse(moves))
  end

  defp stuck?({_, %{body: %{type: type, data: %{in_ground: true}}}}),
    do: type in ["minecraft:arrow", "minecraft:spectral_arrow"]

  defp stuck?(_projectile), do: false

  # Whom a uuid from a save or a command names, once they are near, in the
  # group or a player anywhere.
  defp owned(
         {id, %{body: %{data: %{owner: %{id: 0, uuid: uuid} = owner}} = body} = entry},
         near,
         state
       ) do
    case near_owner(near, uuid) || group_owner(state, uuid) || player_owner(uuid) do
      nil -> {id, entry}
      who -> {id, %{entry | body: %{body | data: %{body.data | owner: Map.merge(owner, who)}}}}
    end
  end

  defp owned(projectile, _near, _state), do: projectile

  defp near_owner(near, uuid) do
    with %{id: id, ref: {kind, _}, type: type} <- Enum.find(near, &(&1.uuid == uuid)),
         do: %{id: id, player: kind == :player, type: type}
  end

  defp group_owner(state, uuid) do
    with id when id != nil <- group_id(state, uuid),
         {_, _, %{body: %{type: type}, entity: e}} <- group_entry(state, id, true),
         do: %{id: e.entity_id, player: false, type: type},
         else: (_ -> nil)
  end

  defp player_owner(uuid) do
    with {_, player} <- PlayerList.find(uuid),
         do: %{id: player.entity_id, player: true, type: "minecraft:player"}
  end

  # `Projectile.onRedirectProjectile`: what `entry` hit flies on along the look
  # of whoever sent it, theirs from now on. One of this tick's steps already
  # taken (`moves`) goes on so, one still to come is stepped as turned.
  defp turn(state, _entry, nil, {moves, turned, _ids}), do: {state, moves, turned}

  defp turn(
         state,
         %{body: %{data: %{owner: owner}}},
         {%{ref: {:mob, id}}, how},
         {moves, turned, ids}
       ) do
    velocity = if how == :look, do: look(state, owner), else: how

    case {Enum.find(moves, &(&1.id == id)), group_entry(state, id)} do
      {%{body: body} = move, _} ->
        body = Projectile.turned(body, velocity, owner) || body
        {state, [%{move | body: body} | List.delete(moves, move)], turned}

      {nil, {key, store, %{body: %Body{} = body}}} ->
        case Projectile.turned(turned[id] || body, velocity, owner) do
          nil ->
            {state, moves, turned}

          body ->
            if MapSet.member?(ids, id),
              do: {state, moves, Map.put(turned, id, body)},
              else: {change_group_entry(state, key, store, id, {:body, body, []}), moves, turned}
        end

      _ ->
        {state, moves, turned}
    end
  end

  # `getLookAngle` of whoever sent a projectile, or nil when they are gone.
  @doc "The projectile `target` flies on along the look of `owner`, theirs from now on."
  def redirect(state, %{ref: {:mob, id}}, owner) do
    with {key, store, %{body: %Body{} = body}} <- group_entry(state, id),
         %Body{} = body <- Projectile.turned(body, look(state, owner), owner) do
      change_group_entry(state, key, store, id, {:body, body, []})
    else
      _ -> state
    end
  end

  defp look(_state, nil), do: nil

  defp look(state, %{uuid: uuid}) do
    with nil <- Enum.find(state.player_bodies, &(&1.uuid == uuid)),
         id when id != nil <- group_id(state, uuid),
         {_, _, %{body: %{yaw: yaw, pitch: pitch}}} <- group_entry(state, id) do
      Valimc.Physics.Clip.view_vector(pitch, yaw)
    else
      %{pitch: pitch, yaw: yaw} -> Valimc.Physics.Clip.view_vector(pitch, yaw)
      _ -> nil
    end
  end

  # Those that wait at a portal (VMC-097h) stay out of the tick; the first
  # goes once the section's one journey is free.
  defp travel(state, projectiles) do
    {held, flying} =
      Enum.split_with(projectiles, fn {_, entry} -> EntityPortals.held(entry.body) != nil end)

    with [{id, %{entity: e, body: body} = entry} | _] <- Enum.sort(held),
         true <- state.entities.portal == nil and not Jobs.running?(state.jobs, :portal),
         step = %{id: id, body: body, position: {e.x, e.y, e.z}},
         {:ok, state} <-
           start_job(state, :portal, EntityPortals.work({step, entry, EntityPortals.held(body)}),
             supervisor: Valimc.TransferWorkers,
             deadline: EntityPortals.deadline(),
             data: %{uuid: e.uuid}
           ) do
      {flying, state}
    else
      _ -> {flying, state}
    end
  end

  tagged(fires(tags), do: ids(tags, "block", "fire"))

  @doc "The projectile `uuid`, whose journey found no way, flies on."
  def travelled(state, uuid) do
    with {:ok, {_, id, revision}} <- Store.find(state.entities.store, uuid),
         %{body: %Body{} = body, entity: e} <- state.entities.store.entries[id],
         true <- EntityPortals.held(body) != nil do
      step = %{
        id: id,
        revision: revision,
        position: {e.x, e.y, e.z},
        body: EntityPortals.released(body)
      }

      Plans.route_bodies(state, [step])
    else
      _ -> state
    end
  end

  # A projectile's first tick (`Projectile.hasBeenShot`), by whoever shot it.
  defp loosed(steps) do
    for {_id, %{body: body, entity: e}, _result} <- steps,
        not is_map_key(body.data, :world_tick) do
      GameEvents.emit(:projectile_shoot, {e.x, e.y, e.z}, shot_by(body))
    end
  end

  defp shot_by(%{data: %{owner: %{uuid: uuid} = owner}}) do
    fn ->
      %{
        uuid: uuid,
        kind: if(owner[:player], do: "minecraft:player", else: owner[:type]),
        id: owner[:id],
        player: if(owner[:player], do: uuid),
        spectator: false,
        careful: false,
        dampens: false
      }
    end
  end

  defp shot_by(_body), do: nil

  # What projectiles may hit: the living mobs, crystals and vehicles around the
  # section and the group's players, `%{id, ref, uuid, type, position, box}`, with the ids of its `riders`
  # where it has any. With `multipart`, a dragon is its parts, each with the `whole` (`{id,
  # box}`); `:shots` adds the projectiles others hit.
  def projectile_targets(state, multipart \\ false) do
    mobs =
      for {sid, %{body: %{type: type} = body, entity: e}} <-
            near_entries(state),
          # A native mob's row (VMC-081d) is a living body's.
          match?(%Valimc.Entity.NativeBody{}, body) or
            (multipart == :shots and Projectile.hittable?(type)) or
            (match?(%Body{}, body) and
               (body.mob != nil or type == "minecraft:end_crystal" or
                  Body.vehicle?(body))),
          Body.alive?(body),
          # `isPickable` of an armour stand that is a marker.
          not match?(%{data: %{marker: true}}, body) do
        position = {e.x * 1.0, e.y * 1.0, e.z * 1.0}

        target = %{
          id: e.entity_id,
          ref: {:mob, sid},
          uuid: e.uuid,
          type: type,
          position: position,
          box: Body.box(body, position)
        }

        # A vex's owner, which an evoker's allies read (VMC-044d4).
        target =
          if type == "minecraft:vex",
            do: Map.put(target, :owner, vex_owner(body)),
            else: target

        target =
          case Body.riding(body) do
            {[_ | _] = riders, _} -> Map.put(target, :riders, riders)
            _ -> target
          end

        if multipart != false and type == "minecraft:ender_dragon" do
          body
          |> Valimc.Entity.Dragon.boxes()
          |> Enum.with_index()
          |> Enum.map(fn {box, part} ->
            Map.merge(target, %{
              id: e.entity_id + part + 1,
              dragon_part: part,
              box: box,
              whole: {e.entity_id, target.box}
            })
          end)
        else
          [target]
        end
      end

    players =
      for p <- state.player_bodies,
          do: Map.merge(p, %{ref: {:player, p.uuid}, type: "minecraft:player"})

    List.flatten(mobs) ++ players
  end

  # The player whose projectile `entry` is.
  defp shooter(%{body: %{data: %{owner: %{player: true, uuid: uuid}}}}), do: uuid
  defp shooter(_entry), do: nil

  # A projectile's owner as a hit's attacker.
  defp owner(%{body: %{data: %{owner: %{} = owner}}}), do: Projectile.attacker(owner)
  defp owner(_entry), do: nil

  # What its weapon's enchantments do with a projectile that has just been shot
  # (`Projectile.applyOnProjectileSpawned`).
  defp enchanted({id, %{entity: e, body: %{data: %{enchanted: actions}} = body} = entry}, state) do
    body = %{body | data: Map.delete(body.data, :enchanted)}
    {pushes, actions} = Enum.split_with(actions, &match?({:impulse, _, _, _}, &1))

    velocity =
      Enum.reduce(pushes, body.velocity, fn {:impulse, direction, scale, magnitude}, {x, y, z} ->
        {dx, dy, dz} =
          Valimc.Living.Spear.impulse(direction, scale, magnitude, body.pitch, body.yaw)

        {x + dx, y + dy, z + dz}
      end)

    entry = %{entry | body: %{body | velocity: velocity}}
    {{id, entry}, projectile_effect(state, entry, {:enchanted, actions, {e.x, e.y, e.z}})}
  end

  defp enchanted(projectile, state), do: {projectile, state}

  defp vex_owner(%{data: %{owner: <<_::binary-size(16)>> = owner}}), do: owner
  defp vex_owner(_body), do: nil

  # Native splash/cloud queries ask for LivingEntity, excluding crystals, and
  # for what potions affect, excluding armour stands.
  defp living_targets(targets),
    do: Enum.reject(living_or_stands(targets), &(&1.type == "minecraft:armor_stand"))

  defp living_or_stands(targets),
    do: Enum.filter(targets, &Valimc.Data.EntityTypes.living?(&1.type))

  defp run_projectile(state, id, entry, {:keep, body, position, effects}, moves) do
    state = Enum.reduce(effects, state, &projectile_effect(&2, entry, &1))
    body = %{body | data: Map.put(body.data, :world_tick, state.game_tick)}
    {state, [%{id: id, revision: entry.revision, position: position, body: body} | moves]}
  end

  defp run_projectile(state, id, entry, {:remove, effects}, moves) do
    store = state.entities.store
    # A hit can change the projectile itself (a crystal's explosion pushes
    # the arrow) before its terminal result. Its current owner removes the
    # current entry, then runs the terminal effects without hitting itself.
    state =
      case store.entries[id] do
        %{revision: revision} ->
          {:ok, store} = Store.remove(store, store.epoch, id, revision)
          put_entities(state, store)

        nil ->
          state
      end

    {Enum.reduce(effects, state, &projectile_effect(&2, entry, &1)), moves}
  end

  defp run_projectile(state, id, entry, {:hurt, target, hit, next}, moves) do
    ignite =
      case target do
        %{ref: {:mob, sid}, uuid: uuid} ->
          case group_entry(state, sid) do
            {_, _, %{entity: %{uuid: ^uuid}, body: %{type: "minecraft:ender_dragon"} = body}} ->
              Valimc.Entity.Dragon.ignites?(body, hit)

            _ ->
              false
          end

        _ ->
          false
      end

    # `Projectile.onHit` of an entity.
    GameEvents.emit(:projectile_land, target.position, fn -> GameEvents.source(entry) end)
    {%{hurt: hurt} = outcome, state} = projectile_outcome(state, target, hit)
    result = next.(hurt)

    # What a skull killed heals the wither that shot it (VMC-045b2a).
    state =
      with %{feeds: {uuid, amount}} <- hit,
           %{died: true} <- outcome,
           id when id != nil <- group_id(state, uuid) do
        native_effect(state, id, {:heal, amount}) || state
      else
        _ -> state
      end

    # An arrow a player shot: whom it hit, and killed.
    data =
      if hurt and Projectile.arrow?(entry.body.type),
        do: Events.arrow(entry.body.data, target, Map.get(outcome, :died, false)),
        else: %{}

    result =
      case {data, result} do
        {%{killed: killed}, {:keep, body, position, effects}} ->
          {:keep, %{body | data: Map.put(body.data, :killed, killed)}, position, effects}

        _ ->
          result
      end

    result =
      case result do
        {:keep, body, position, effects} when ignite ->
          {:keep, %{body | data: %{body.data | fire: max(body.data.fire, 20)}}, position, effects}

        _ ->
          result
      end

    run_projectile(state, id, entry, result, moves)
  end

  # A projectile's hit through the one hurt path: an authoritative body of
  # this group (and set on fire when the hit says so), a player by its session,
  # whose hit is taken to land.
  def projectile_hurt(state, target, hit) do
    {%{hurt: hurt}, state} = projectile_outcome(state, target, hit)
    {hurt, state}
  end

  defp projectile_outcome(state, target, hit),
    do: hit_outcome(state, target, Enchanted.weathered(state, target, hit))

  defp hit_outcome(state, %{ref: {:mob, sid}} = target, hit) do
    case group_entry(state, sid) do
      {key, store, %{entity: %{uuid: uuid}} = entry} ->
        if Map.get(target, :uuid, uuid) == uuid do
          hit =
            if Map.has_key?(target, :dragon_part),
              do: Map.put(hit, :dragon_part, target.dragon_part),
              else: hit

          {change, outcome} = Stands.resolve(state, entry, hit)
          Statistics.spared(hit, outcome)
          if entry.kind == :mob and not Stands.stand?(entry), do: Events.struck(hit, outcome)

          change =
            case {outcome, change, hit[:ignite]} do
              # A native mob burns in its section (VMC-081d).
              {%{hurt: true}, {:native, _, _, events}, ticks} when is_integer(ticks) ->
                case Native.mob_section_effect(entry.native, sid, {:ignite, ticks}) do
                  {:ok, {_, _, {position, row}}} -> {:native, position, row, events}
                  _ -> change
                end

              _ ->
                change
            end

          state = change_group_entry(state, key, store, sid, change)
          by = fn -> GameEvents.attacker(hit[:attacker]) end
          state = GameEvents.acting(by, fn -> combat_feedback(state, entry, outcome) end)
          fought(entry.entity.uuid, hit)

          state =
            case outcome do
              %{crystal: point} = outcome ->
                state =
                  if outcome.explode,
                    do: explode(state, Explosion.crystal(point, Body.silent?(entry.body))),
                    else: state

                Arena.crystal_destroyed(state, entry.entity, hit)

              _ ->
                state
            end

          {outcome, Enchanted.after_hit(state, entry, hit, outcome)}
        else
          {%{hurt: false}, state}
        end

      nil ->
        {%{hurt: false}, state}
    end
  end

  # The same way an explosion reaches it, so a fireball's or a skull's own
  # hit comes before its blast (VMC-045b2a).
  defp hit_outcome(state, %{ref: {:player, uuid}}, hit) do
    effect = {:players, {:hit, uuid, hit}}
    {%{hurt: true}, %{state | sibling_effects: state.sibling_effects ++ [effect]}}
  end

  # `setLastHurtMob` of a player whose arrow or wind charge hits a mob: its
  # wolves turn on it (VMC-043g).
  defp fought(uuid, %{source: source, attacker: %{player: true, uuid: owner}})
       when source in [:arrow, :wind_charge],
       do: send(self(), {:player, owner, {:fought, {:mob, uuid}}})

  defp fought(_uuid, _hit), do: :ok

  def projectile_effect(state, _entry, {:sound, name, source, position, volume, pitch}) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    packet = Valimc.Protocol.CombatPackets.sound(name, source, position, volume, pitch, seed)
    Valimc.World.publish(route_key(state), {:sound, position, 16.0 * max(volume, 1.0), packet})
    state
  end

  def projectile_effect(state, _entry, {:sound_of, id, name, source, position}) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    packet = Valimc.Protocol.CombatPackets.sound_from(id, name, source, 1.0, 1.0, seed)
    Valimc.World.publish(route_key(state), {:sound, position, 16.0, packet})
    state
  end

  def projectile_effect(state, _entry, {:doused, cells}),
    do: Valimc.World.Section.Items.douse(state, cells)

  def projectile_effect(state, entry, {:sound_at, _, _, at, volume, _} = event),
    do: terminal_event(state, entry, event, at, 16.0 * max(volume, 1.0))

  def projectile_effect(state, entry, {:particles, _, at, _, _, _} = event),
    do: terminal_event(state, entry, event, at, 32.0)

  # An entity event before the projectile goes (a snowball's or egg's break).
  def projectile_effect(state, entry, {:event, event, position}) do
    packet = Valimc.Protocol.EntityPackets.entity_event(entry.entity.entity_id, event)
    Valimc.World.publish(route_key(state), {:sound, position, 64.0, binary_packet(packet)})
    state
  end

  def projectile_effect(state, entry, {:bounced, at}) do
    GameEvents.emit(:bounce, at, fn -> GameEvents.source(entry) end)
    state
  end

  def projectile_effect(state, _entry, {:game_event, event, at}) do
    GameEvents.emit(event, at, &GameEvents.actor/0)
    state
  end

  def projectile_effect(state, _entry, {:level_event, cell, type, data}) do
    Valimc.World.publish(route_key(state), {:level_events, [{cell, type, data}]})
    state
  end

  def projectile_effect(state, _entry, {kind, record}) when kind in [:spawn, :cloud],
    do: commit_landings(state, %{}, [record])

  # What the enchantments of its weapon do where it hit (VMC-008c4).
  def projectile_effect(state, entry, {:enchanted, actions, at}) do
    by = owner(entry)
    Enum.reduce(actions, state, &Enchanted.act(&2, Enchanted.body(entry), at, &1, by))
  end

  # What the hit before it killed is dead, and has dropped what it left.
  def projectile_effect(state, _entry, {:explode, explosion}),
    do: state |> drop_deaths() |> explode(explosion)

  # A firework rocket's explosion (VMC-044e6, `dealExplosionDamage`): the
  # living near it it sees take the fireworks damage from it and its owner.
  def projectile_effect(state, entry, {:rocket_blast, body, {x, _, z} = at}) do
    GameEvents.emit(:explode, at, shot_by(body))
    living = state |> projectile_targets() |> living_or_stands()
    explosions = length(FireworkRocket.explosions(body.data.item))
    # Who it pushed takes it whole, wherever it is (VMC-046e).
    pushed = Map.get(body.data, :attached)
    {near, others} = Enum.split_with(living, &(pushed != nil and &1.uuid == pushed.uuid))
    if pushed, do: send(self(), {:player, pushed.uuid, {:rocket_burst, entry.entity.uuid}})

    hurts =
      if(explosions > 0, do: for(t <- near, do: {t, FireworkRocket.damage(explosions)}), else: []) ++
        FireworkRocket.hurts(at, explosions, others, &read_block(state, &1))

    me = %{
      uuid: entry.entity.uuid,
      entity_id: entry.entity.entity_id,
      player: false,
      type: body.type,
      mainhand: nil
    }

    Enum.reduce(hurts, state, fn {%{position: {tx, _, tz}} = target, damage}, acc ->
      # `calculateHorizontalHurtKnockbackDirection`: away from the rocket.
      hit = %{
        Projectiles.projectile_hit(body, me, at, :fireworks, damage)
        | direction: {x - tx, z - tz}
      }

      elem(projectile_hurt(acc, target, hit), 1)
    end)
  end

  # `Projectile.onHitBlock`'s `onProjectileHit` (VMC-044e5): a proper hit on
  # a bell of this section rings it; a player's counts, on a target too.
  def projectile_effect(state, entry, {:block_hit, cell, face, at}) do
    block = if in_region?(state, cell), do: read_block(state, cell)

    cond do
      Valimc.Blocks.Bell.rings?(block, face, at, cell) ->
        Statistics.award(shooter(entry), :bell_ring)
        elem(Rules.rule_run(state, %{actions: [{:ring, cell, face}]}), 0)

      is_integer(block) and Valimc.Data.Blocks.block_id(block) == @target ->
        Statistics.award(shooter(entry), :target_hit)

        Advancements.trigger(shooter(entry), :target_hit, %{
          projectile: %{type: entry.body.type, position: at},
          signal_strength: Valimc.Blocks.Target.strength(at, face)
        })

        strike(state, entry, cell, Valimc.Blocks.Target.strength(at, face))

      # A dripleaf tilts all the way (VMC-031d).
      is_integer(block) and Valimc.Data.Blocks.block_id(block) == @dripleaf ->
        strike(state, entry, cell, 0)

      is_integer(block) and Valimc.Data.Blocks.block_id(block) in @chimes ->
        pitch = Valimc.Data.Float32.round(0.5 + :rand.uniform() * 1.2)
        Valimc.World.Sounds.play(cell, "minecraft:block.amethyst_block.chime", :block, 1.0, pitch)
        state

      is_integer(block) and shatters?(block, entry.body) and may_reach?(entry.body, cell) ->
        shatter(state, cell, block)

      true ->
        state
    end
    |> tap(fn _ ->
      # `Projectile.onHit` of a block.
      GameEvents.emit_at(:projectile_land, cell, fn -> GameEvents.source(entry) end, block)
    end)
  end

  # A burning projectile's hit (VMC-031c) lights the TNT, campfire or candle
  # it hit; a mob's without `mob_griefing` only a candle.
  def projectile_effect(state, entry, {:light, cell, interacts}) do
    block = Rules.hopper_block(state, cell)

    if block != nil and not Valimc.Data.BlockFacts.air?(block) and
         (Lightable.candle?(block) or (interacts and may_reach?(entry.body, cell))),
       do: elem(Rules.rule_run(state, %{actions: [{:ignite, cell}], lit_by: lighter(entry)}), 0),
       else: state
  end

  # `SmallFireball.onHitBlock`: fire in the cell before the face it hit,
  # where it is empty.
  def projectile_effect(state, _entry, {:fire, cell}) do
    block = Rules.hopper_block(state, cell)

    if block != nil and Valimc.Data.BlockFacts.air?(block),
      do: elem(Rules.rule_run(state, %{actions: [{:ignite, cell}]}), 0),
      else: state
  end

  # A water potion's splash (VMC-032c6d, `AbstractThrownPotion.douseFire`):
  # fire goes, a lit campfire goes out with level event 1009, a candle with
  # its sound.
  def projectile_effect(state, entry, {:douse, cells}) do
    {edits, events} =
      Enum.reduce(cells, {%{}, []}, fn cell, {edits, events} ->
        block = Map.get(edits, cell) || read_block(state, cell)

        cond do
          not is_integer(block) ->
            {edits, events}

          # `destroyBlock`: seen and heard to break.
          Valimc.Data.Blocks.block_id(block) in fires() ->
            GameEvents.emit_at(:block_destroy, cell, fn -> GameEvents.source(entry) end, block)

            {Map.put(edits, cell, Valimc.Blocks.after_removal(block)),
             events ++ [{cell, 2001, block}]}

          Lightable.lit?(block) and Lightable.candle?(block) ->
            Valimc.World.Sounds.play(cell, "minecraft:block.candle.extinguish", :block)
            {Map.put(edits, cell, Lightable.with_lit(block, false)), events}

          Lightable.lit?(block) ->
            {Map.put(edits, cell, Lightable.with_lit(block, false)), events ++ [{cell, 1009, 0}]}

          true ->
            {edits, events}
        end
      end)

    if events != [], do: publish_level_events(state, events)
    commit_landings(state, edits, [])
  end

  def projectile_effect(state, _entry, {:player, uuid, message}) do
    send(self(), {:player, uuid, message})
    state
  end

  # Effects a projectile's hit gives what it hurt (a shulker bullet's).
  def projectile_effect(state, _entry, {:effects, %{ref: {:player, uuid}}, actions, hit}) do
    send(self(), {:player, uuid, {:splash, actions, hit}})
    state
  end

  def projectile_effect(state, _entry, {:effects, %{ref: {:mob, sid}} = target, actions, hit}),
    do: Enum.reduce(actions, state, &mob_effect(&2, sid, target, &1, hit))

  def projectile_effect(state, entry, {:splash, body, location}) do
    living = state |> projectile_targets() |> living_targets()
    {hits, events} = Projectiles.splash(body, location, living, body.data.age)

    state
    |> splashed(entry, body, location, hits)
    |> then(
      &Enum.reduce(events, &1, fn event, state -> projectile_effect(state, entry, event) end)
    )
  end

  # Water puts out armour stands too, which no potion affects.
  def projectile_effect(state, entry, {:soak, body, location}) do
    living = state |> projectile_targets() |> living_or_stands()
    splashed(state, entry, body, location, Projectiles.soak(body, location, living))
  end

  # What a potion's glass broke over: each target's actions.
  defp splashed(state, entry, body, location, hits) do
    me = %{
      uuid: entry.entity.uuid,
      entity_id: entry.entity.entity_id,
      player: false,
      type: body.type,
      mainhand: nil
    }

    template = Projectiles.projectile_hit(body, me, location, :indirect_magic, 0.0)

    Enum.reduce(hits, state, fn
      {%{ref: {:player, uuid}}, actions}, acc ->
        send(self(), {:player, uuid, {:splash, actions, template}})
        acc

      {%{ref: {:mob, sid}} = target, actions}, acc ->
        Enum.reduce(actions, acc, &mob_effect(&2, sid, target, &1, template))
    end)
  end

  # What a projectile breaks (VMC-097b): a chorus flower or a decorated pot,
  # and a speleothem under a trident with some speed left,
  # while the rules and its owner (`Projectile.mayInteract`, `mayBreak`) let it.
  defp shatters?(block, %{type: type, data: data} = body) do
    broken =
      case Valimc.Data.Blocks.block_id(block) do
        id when id in @brittle -> true
        id when id in @spikes -> type == "minecraft:trident" and speed(body) > 0.6
        _ -> false
      end

    broken and Valimc.Data.EntityTypes.tag?(type, "impact_projectiles") and
      Valimc.World.GameRules.get(:projectiles_can_break_blocks) and may_break?(data[:owner])
  end

  # `Projectile.mayInteract` of a player's.
  defp may_reach?(%{data: %{owner: %{player: true, uuid: uuid}}}, cell),
    do: Valimc.Admin.Protection.may_interact?(uuid, cell)

  defp may_reach?(_body, _cell), do: true

  defp speed(%{velocity: {x, y, z}}), do: :math.sqrt(x * x + y * y + z * z)

  # One in adventure mode breaks nothing, nor no one's in a world of it; a mob needs
  # `mob_griefing` (`Projectile.ownerCanBreakBlock`).
  defp may_break?(%{player: true, uuid: uuid}) do
    case Valimc.Player.PlayerList.find(uuid) do
      {_, %{game_mode: %{current: :adventure}}} -> false
      _ -> true
    end
  end

  defp may_break?(nil), do: Valimc.World.Settings.get(:default_game_mode) != :adventure
  defp may_break?(_mob), do: Valimc.World.GameRules.get(:mob_griefing)

  # `destroyBlock` with drops. A pot cracks first, so it falls to sherds; a
  # chorus flower drops itself only where someone broke it.
  defp shatter(state, cell, block) do
    cracked =
      if Valimc.Data.Blocks.block_id(block) == @pot,
        do: Valimc.Data.BlockChange.changed(block, %{"cracked" => "true"}),
        else: block

    crack = if cracked == block, do: [], else: [{:edit, cell, block, cracked, nil, []}]
    actions = crack ++ [{:edit, cell, cracked, nil, nil, [:drops]}]

    case Rules.rule_run(state, %{actions: actions}) do
      {state, nil} -> state
      {state, _} -> flower(state, cell, block)
    end
  end

  defp flower(state, cell, block) do
    with true <- Valimc.Data.Blocks.block_id(block) == @flower,
         true <- Valimc.World.GameRules.get(:block_drops),
         {:ok, stacks} <- Valimc.Blocks.MiningLoot.drops(block, cell, entity: true) do
      records = for stack <- stacks, do: Valimc.Entity.ItemDrop.pop(cell, stack)
      commit_landings(state, %{}, records)
    else
      _ -> state
    end
  end

  # The rules' part of a projectile's hit on the block at `cell`: a target's
  # power, held for 20 ticks after an arrow and 8 after anything else.
  defp strike(state, entry, cell, power) do
    action = {:hit, cell, power, Projectile.arrow_like?(entry.body.type)}
    elem(Rules.rule_run(state, %{actions: [action]}), 0)
  end

  # An effect a potion or cloud gives mob `sid`.
  def mob_effect(state, _sid, target, {:hurt, type, amount}, template) do
    hit = %{template | source: Valimc.Living.DamageSource.new(type), amount: amount}
    elem(projectile_hurt(state, target, Map.delete(hit, :direction)), 1)
  end

  def mob_effect(state, sid, _target, {:heal, amount}, _template) do
    native_effect(state, sid, {:heal, amount}) || state
  end

  # Water puts out what burns and wets an axolotl (VMC-097i).
  def mob_effect(state, sid, _target, action, _template) when action in [:douse, :rehydrate],
    do: native_effect(state, sid, {action}) || state

  # `canBeAffected` is its section's (VMC-043d: a wither skeleton is never
  # withered).
  def mob_effect(state, sid, _target, {:add, id, rung}, _template),
    do: add_mob_effect(state, sid, id, rung)

  defp add_mob_effect(state, sid, id, rung) do
    native_effect(state, sid, {:add, id, rung}) || state
  end

  # An effect on a native mob of the group (VMC-081d): its section applies
  # it; nil for any other.
  def native_effect(state, sid, action) do
    case native_effect_result(state, sid, action) do
      {_, state} -> state
      nil -> nil
    end
  end

  # `{whether it changed, state}`, or nil for a mob that is not native.
  def native_effect_result(state, sid, action) do
    case native_effect_value(state, sid, action) do
      {result, state} -> {result == true, state}
      nil -> nil
    end
  end

  # `{the section's result, state}` (nil on an error), or nil for a mob
  # that is not native.
  def native_effect_value(state, sid, action) do
    case group_entry(state, sid) do
      {key, store, %{native: ref}} when ref != nil ->
        case Native.mob_section_effect(ref, sid, action) do
          {:ok, {result, events, {position, row}}} ->
            {result, change_group_entry(state, key, store, sid, {:native, position, row, events})}

          _ ->
            {nil, state}
        end

      _ ->
        nil
    end
  end

  # One tick of evoker fangs over the section's living targets: their bites
  # and their snap.
  defp tick_cloud(
         state,
         {id, %{entity: e, body: %Body{type: "minecraft:evoker_fangs"} = body} = entry},
         targets
       ) do
    position = {e.x, e.y, e.z}

    case EvokerFangs.tick(body, position, targets, &Allies.team/1) do
      {:remove, effects} ->
        state |> remove_cloud(id, entry.revision) |> fang_effects(entry, body, effects)

      {:keep, next, effects} ->
        next = %{next | data: Map.put(next.data, :world_tick, state.game_tick)}

        state =
          case Store.step_body(
                 state.entities.store,
                 state.key,
                 id,
                 entry.revision,
                 position,
                 next
               ) do
            {:ok, store, _} -> put_entities(state, store)
            _ -> state
          end

        fang_effects(state, entry, body, effects)
    end
  end

  defp tick_cloud(state, {id, %{body: %Body{type: "minecraft:lightning_bolt"}} = entry}, _),
    do: Storms.tick_bolt(state, id, entry)

  defp tick_cloud(state, {id, %{body: %Body{type: @hanging}} = entry}, _),
    do: ItemSpawners.tick(state, id, entry)

  # One tick of an area effect cloud over the section's living targets.
  defp tick_cloud(state, {id, %{entity: e, body: body, revision: revision}}, targets) do
    position = {e.x, e.y, e.z}
    store = state.entities.store

    case EffectCloud.tick(body, position, targets) do
      :remove ->
        remove_cloud(state, id, revision)

      # A lingering cloud's last touch shrank it away (`radiusOnUse`).
      {:remove, effects} ->
        state |> remove_cloud(id, revision) |> cloud_effects(e, body, position, effects)

      {:keep, next, effects} ->
        next = %{next | data: Map.put(next.data, :world_tick, state.game_tick)}

        state =
          case Store.step_body(store, state.key, id, revision, position, next) do
            {:ok, store, _} -> put_entities(state, store)
            _ -> state
          end

        cloud_effects(state, e, body, position, effects)
    end
  end

  @doc """
  A bottle takes half a block of the radius of the first cloud in `box` that
  a dragon of the group breathed (VMC-005e, `BottleItem.use`): `{taken?,
  state}`.
  """
  def breathe(state, box) do
    cloud = EffectCloud.type()

    found =
      for {id, %{body: %Body{type: ^cloud} = body, entity: %{x: x, y: y, z: z}}} <-
            near_entries(state),
          Valimc.Data.Box.intersects?(EffectCloud.box(body, {x, y, z}), box),
          dragons?(state, body.data.owner),
          do: id

    with [_ | _] <- found,
         {key, store, entry} <- group_entry(state, Enum.min(found)) do
      data = entry.body.data
      body = %{entry.body | data: %{data | radius: max(data.radius - 0.5, 0.0)}}
      {true, change_group_entry(state, key, store, Enum.min(found), {:body, body, []})}
    else
      _ -> {false, state}
    end
  end

  defp dragons?(state, %{uuid: uuid}) do
    Enum.any?(group_entries(state), fn {_, entry} ->
      entry.entity.uuid == uuid and match?(%{body: %{type: "minecraft:ender_dragon"}}, entry)
    end)
  end

  defp dragons?(_state, _owner), do: false

  defp remove_cloud(state, id, revision) do
    store = state.entities.store

    case Store.remove(store, store.epoch, id, revision) do
      {:ok, store} -> put_entities(state, store)
      _ -> state
    end
  end

  # The hurt template of an entity (a cloud, fangs) dealing damage for its
  # owner: `{me, template}`.
  defp effect_template(e, body, position) do
    me = %{
      uuid: e.uuid,
      entity_id: e.entity_id,
      player: false,
      type: body.type,
      mainhand: nil
    }

    owner = body.data.owner

    attacker =
      if owner,
        do: %{
          uuid: owner.uuid,
          entity_id: owner.id,
          player: owner.player,
          type: owner[:type],
          mainhand: nil
        },
        else: me

    template = %{
      source: Valimc.Living.DamageSource.new(:indirect_magic),
      amount: 0.0,
      attacker: attacker,
      direct: me,
      position: position
    }

    {me, template}
  end

  # Fangs' bites, the fangs dealing them for their owner, and their snap.
  defp fang_effects(state, %{entity: e} = entry, body, effects) do
    position = {e.x, e.y, e.z}

    Enum.reduce(effects, state, fn
      {:event, event}, acc ->
        projectile_effect(acc, entry, {:event, event, position})

      {:hurt, target, type, amount}, acc ->
        {_, template} = effect_template(e, body, position)

        case target.ref do
          {:player, uuid} ->
            hit = %{template | source: Valimc.Living.DamageSource.new(type), amount: amount}
            send(self(), {:player, uuid, {:hurt, hit}})
            acc

          {:mob, sid} ->
            mob_effect(acc, sid, target, {:hurt, type, amount}, template)
        end
    end)
  end

  # What a cloud gives the entities it touched, the cloud dealing it for its
  # owner: hurts and heals, and a lingering potion's effects (VMC-034o).
  defp cloud_effects(state, e, body, position, effects) do
    {_, template} = effect_template(e, body, position)

    Enum.reduce(effects, state, fn
      {:hurt, %{ref: {:player, uuid}}, amount}, acc ->
        send(self(), {:player, uuid, {:hurt, %{template | amount: amount}}})
        acc

      {:hurt, %{ref: {:mob, sid}} = target, amount}, acc ->
        mob_effect(acc, sid, target, {:hurt, :indirect_magic, amount}, template)

      {:heal, %{ref: {:player, uuid}}, amount}, acc ->
        send(self(), {:player, uuid, {:splash, [{:heal, amount}], template}})
        acc

      {:heal, %{ref: {:mob, sid}} = target, amount}, acc ->
        mob_effect(acc, sid, target, {:heal, amount}, template)

      {:effect, %{ref: {:player, uuid}}, id, rungs}, acc ->
        send(self(), {:player, uuid, {:splash, [{:add, id, rungs}], template}})
        acc

      {:effect, %{ref: {:mob, sid}} = target, id, rungs}, acc ->
        mob_effect(acc, sid, target, {:add, id, rungs}, template)
    end)
  end

  defp binary_packet({id, payload}), do: {id, IO.iodata_to_binary(payload)}

  # An anvil or a stalactite landing on living entities (VMC-050a2): this section's mobs in
  # its box, and the group's players by their sessions.
  def falling_hit(state, {box, amount, source}) do
    store =
      Enum.reduce(state.entities.store.entries, state.entities.store, fn
        {id, %{kind: :mob, native: ref} = entry}, acc when ref != nil ->
          if Explosion.box_hit?(entry, box) do
            case Native.mob_section_blast(ref, id, source, amount, nil, nil) do
              {:ok, {_, events, {position, row}}} ->
                Store.native_change(acc, id, position, row, events)

              _ ->
                acc
            end
          else
            acc
          end

        {id, %{kind: :mob, body: body} = entry}, acc ->
          if Explosion.box_hit?(entry, box) do
            {hurt, events} = Body.hurt(body, source, amount)
            Store.change_body(acc, id, hurt, events)
          else
            acc
          end

        _, acc ->
          acc
      end)

    effect = {:players, {:falling_block, box, amount, source}}
    %{put_entities(state, store) | sibling_effects: state.sibling_effects ++ [effect]}
  end

  # An explosion (VMC-050a, `Valimc.World.Explosion`): resolve the group's
  # authoritative entities once, project sibling changes for later hits,
  # notify players through their sessions, and run its crater outside the owner.
  def explode(state, explosion) do
    case Explosion.reach(explosion) do
      {:ok, cells} ->
        GameEvents.emit(:explode, explosion.center)

        {state, _} =
          Enum.reduce(Explosion.sections(explosion), {state, explosion.beheads}, fn key, acc ->
            {state, _} = acc

            store =
              case {key == state.key, state.siblings[key]} do
                {true, _} -> state.entities.store
                {false, %{entities: store}} -> store
                _ -> nil
              end

            hits = if store, do: Explosion.hits(explosion, store.entries), else: []
            Enum.reduce(hits, acc, &blast(&1, &2, key, explosion))
          end)

        effects = [{:players, {:explosion, explosion, length(cells)}}]

        %{state | sibling_effects: state.sibling_effects ++ effects}
        |> queue_crater(explosion, cells)

      error ->
        require Logger
        Logger.warning("Explosion at #{inspect(explosion.center)} failed: #{inspect(error)}")
        state
    end
  end

  # What an explosion does to one entity of section `key`, and whether the
  # next one it kills may still lose its head.
  defp blast({id, action}, {state, beheads}, key, explosion) do
    {^key, store, entry} = group_entry(state, id, true)
    {action, steered} = Explosion.carried(entry, action)

    {change, outcome} =
      case action do
        {:hanging, effect} ->
          Hangings.blast(entry, explosion, effect)

        {:hurt, _, _, _} = action ->
          if Stands.stand?(entry),
            do: Stands.blast(state, entry, action),
            else: {Explosion.change(entry, action), %{}}

        _ ->
          {Explosion.change(entry, action), %{}}
      end

    heads = if beheads, do: heads(entry, change), else: []

    # They fall before its own drops.
    state =
      state
      |> change_group_entry(key, %{store | deaths: heads ++ store.deaths}, id, change)
      |> combat_feedback(entry, outcome)
      |> tell_steering(steered, id, change)

    state =
      if action == :destroy and
           match?(%{body: %Body{type: "minecraft:end_crystal"}}, entry),
         do: Arena.crystal_destroyed(state, entry.entity, %{attacker: nil}),
         else: state

    {state, beheads and heads == []}
  end

  # The push of a mount goes to the client that moves it, unless it broke.
  defp tell_steering(state, {player, impulse}, id, change)
       when elem(change, 0) in [:body, :native] do
    effect = {:players, {:mount_pushed, player, id, impulse}}
    %{state | sibling_effects: state.sibling_effects ++ [effect]}
  end

  defp tell_steering(state, _steered, _id, _change), do: state

  # `Creeper.killedEntity`: what the charged creepers' table gives for a mob
  # that died of `change`, as a death its section drops (`Store.take_deaths/1`).
  defp heads(%{body: %{type: type, death: false}}, {:native, position, %{death: true}, _}) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)

    case Valimc.Blocks.Loot.entity_drops(@heads, seed, position, %{type: type}) do
      {:ok, [_ | _] = stacks} ->
        [{%{drops: Enum.map(stacks, &{:drop, &1}), quiet: true}, position}]

      _ ->
        []
    end
  end

  defp heads(_entry, _change), do: []

  # A mace's smash knockback (`Valimc.World.Smash`): each section of the
  # group its reach touches pushes its bodies.
  def smash_knockback(state, smash) do
    state =
      Enum.reduce(Valimc.World.Smash.sections(smash), state, fn key, state ->
        store =
          case {key == state.key, state.siblings[key]} do
            {true, _} -> state.entities.store
            {false, %{entities: store}} -> store
            _ -> nil
          end

        hits = if store, do: Valimc.World.Smash.hits(smash, store.entries), else: []

        Enum.reduce(hits, state, fn {id, action}, state ->
          {^key, store, entry} = group_entry(state, id, true)
          change_group_entry(state, key, store, id, Explosion.change(entry, action))
        end)
      end)

    %{state | sibling_effects: state.sibling_effects ++ [{:players, {:smash, smash}}]}
  end

  # A wind burst's cells are what it triggers (VMC-043m5).
  defp queue_crater(state, %{wind: wind} = explosion, cells) when wind != false do
    case Explosion.triggers(explosion, cells) do
      [_ | _] = cells when length(state.explosions) < 64 ->
        start_craters(%{state | explosions: state.explosions ++ [{explosion, cells}]})

      _ ->
        state
    end
  end

  # Craters wait for the one crater job; past 64 the newest two merge.
  defp queue_crater(state, _explosion, []), do: state

  defp queue_crater(state, explosion, cells) do
    for {cell, block} <- cells, Hearts.heart?(block), do: Hearts.blame(cell, nil)
    pending = state.explosions ++ [{explosion, cells}]

    pending =
      if length(pending) > 64 do
        {winds, craters} = Enum.split_with(pending, fn {e, _} -> e.wind != false end)
        {kept, [{_, a}, {last, b}]} = Enum.split([{explosion, []} | craters], -2)
        winds ++ kept ++ [{last, Map.to_list(Map.merge(Map.new(a), Map.new(b)))}]
      else
        pending
      end

    start_craters(%{state | explosions: pending})
  end

  def start_craters(%{explosions: []} = state), do: state

  def start_craters(state) do
    if Jobs.running?(state.jobs, :explosion) do
      state
    else
      case start_job(state, :explosion, Explosion.work(state.dimension, state.explosions),
             supervisor: Valimc.TransferWorkers,
             deadline: 15_000
           ) do
        {:ok, state} -> %{state | explosions: []}
        {:error, _} -> state
      end
    end
  end

  # The entries of the mobs leaving the section, and the melee hits they
  # dealt this tick by `{id, target}`.
  def leaving_mobs(_state, [], _attacks, _mob_attacks), do: %{entries: %{}, hits: %{}}

  def leaving_mobs(state, routed, attacks, mob_attacks) do
    store = state.entities.store
    entries = Map.take(store.entries, Enum.map(routed, & &1.id))

    targets =
      for({id, target, _} <- attacks, do: {id, target, "minecraft:player"}) ++
        for {id, target, _} <- mob_attacks,
            {_, _, %{body: %{type: type}}} <- [group_entry(state, group_id(state, target))],
            do: {id, target, type}

    hits =
      for {id, target, type} <- targets,
          is_map_key(entries, id),
          {:ok, hit} <- [Valimc.Entity.Combat.mob_hit(store, id, type)],
          into: %{},
          do: {{id, target}, hit}

    %{entries: entries, hits: hits}
  end

  # An effect with its mob's entry in place of the id: as it is now, or as
  # it left the section this tick.
  def acting(effect, leaving, state) do
    id = elem(effect, 0)
    put_elem(effect, 0, state.entities.store.entries[id] || leaving.entries[id])
  end

  def mob_melee(state, leaving, id, target, type) do
    case leaving.hits do
      %{{^id, ^target} => hit} -> {:ok, hit}
      _ -> Valimc.Entity.Combat.mob_hit(state.entities.store, id, type)
    end
  end

  # A projectile a mob (its entry) fired (`addFreshEntity`): a body owned by
  # the mob, moving and turned as its AI made it.
  def mob_projectile({entry, {:projectile, type, at, velocity, turned}}, state),
    do: mob_projectile({entry, {:projectile, type, at, velocity, turned, %{}}}, state)

  # (`data`: what the shot has of its own, a wither skull's `dangerous`.)
  def mob_projectile({entry, {:projectile, type, at, velocity, {yaw, pitch}, data}}, state) do
    store = state.entities.store

    case entry do
      %{kind: :mob, entity: e, body: %{type: shooter}} ->
        owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: shooter}
        body = Projectile.new(type, owner)
        body = %{body | velocity: velocity, yaw: yaw, pitch: pitch}
        body = Projectile.impulse(%{body | data: Map.merge(body.data, data)})
        record = Store.body_record(body, :crypto.strong_rand_bytes(16), at)

        case Store.create_record(store, state.key, record) do
          {:ok, store, _} -> put_entities(state, store)
          _ -> state
        end

      _ ->
        state
    end
  end

  # A celebrating villager's firework rocket (VMC-044e6,
  # `Projectile.spawnProjectile`) from its eyes.
  def mob_projectile({entry, {:firework, at, dye, flight}}, state) do
    case entry do
      %{kind: :mob, entity: e, body: %{type: shooter}} ->
        owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: shooter}
        rocket = FireworkRocket.celebration(dye, flight)
        body = Projectile.impulse(FireworkRocket.new(owner, rocket))
        create_body(state, Store.body_record(body, :crypto.strong_rand_bytes(16), at))

      _ ->
        state
    end
  end

  # A witch's splash potion, a drowned's trident, a snow golem's snowball and a frostbite's ice ball
  # (`spawnProjectileUsingShoot`): from its eyes, shot with its own spread.
  def mob_projectile({entry, {:launch, type, info}}, state) do
    store = state.entities.store

    case entry do
      %{kind: :mob, entity: e, body: %{type: thrower}} ->
        owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: thrower}
        body = Projectile.new(type, owner, info.stack)
        body = Projectile.shoot(body, info.direction, info.velocity, info.uncertainty)
        record = Store.body_record(body, :crypto.strong_rand_bytes(16), info.from)

        case Store.create_record(store, state.key, record) do
          {:ok, store, _} -> put_entities(state, store)
          _ -> state
        end

      _ ->
        state
    end
  end

  # Mob `id`'s melee hit (`doHurtTarget`) on mob `uuid`, with what its
  # family adds to the hit (an iron golem's, VMC-044a2).
  def mob_attack_mob({id, uuid, own}, leaving, state) do
    with sid when sid != nil <- group_id(state, uuid),
         # A body or a native mob's row (VMC-081d).
         {_, _, %{body: %{type: type}}} <- group_entry(state, sid),
         {:ok, hit} <- mob_melee(state, leaving, id, uuid, type) do
      # A hoglin's throw, with what `HoglinBase.throwTarget` draws.
      own =
        with %{throw: power} when is_float(power) <- own do
          drawn = {:rand.uniform(21) - 1, :rand.uniform(), :rand.uniform()}
          %{own | throw: {power, drawn}}
        end

      {hurt, state} = projectile_hurt(state, %{ref: {:mob, sid}}, Map.merge(hit, own))

      # What its sting does to a bee (VMC-043j1).
      if hurt and :sting in (own[:taken_actions] || []),
        do: native_effect(state, id, {:hit_taken}) || state,
        else: state
    else
      _ -> state
    end
  end

  # Fangs a mob's spell conjured, owned by it (`EvokerFangs`' owner), ticking
  # from the next tick.
  def mob_fang({entry, at, yaw, warmup}, state) do
    case entry do
      %{kind: :mob, entity: e, body: %{type: type}} ->
        owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: type}
        body = EvokerFangs.new(owner, yaw, warmup)
        body = %{body | data: Map.put(body.data, :world_tick, state.game_tick)}
        create_group_body(state, Store.body_record(body, :crypto.strong_rand_bytes(16), at))

      _ ->
        state
    end
  end

  # A skeleton's arrow (`performRangedAttack`, VMC-043b3).
  def mob_shot({entry, shot}, state) do
    case entry do
      %{kind: :mob, body: %{type: type} = body} ->
        effect =
          case arrow_effect(type) do
            nil -> nil
            {name, ticks} -> {Valimc.Data.EffectTypes.id(name), {ticks, 0, false, true, true}}
          end

        # The bow in its hand arms the arrow (VMC-037q: Power, Punch, Flame),
        # which is one like those in its other hand (`Monster.getProjectile`).
        {weapon, held} =
          case body do
            %{shown: {_, _, equipment, _, _, _}} -> {equipment[:mainhand], equipment[:offhand]}
            _ -> {nil, nil}
          end

        opts = %{
          from: shot.from,
          pitch: shot.pitch,
          effect: effect,
          weapon: weapon,
          arrow: held && Projectile.arrow_of(held) && held,
          # A wither skeleton's burns for 100 seconds.
          fire: if(type == "minecraft:wither_skeleton", do: 2000, else: 0)
        }

        case shoot_from(state, entry, shot.at, shot.power, opts) do
          {:ok, state} -> state
          _ -> state
        end

      _ ->
        state
    end
  end

  # A projectile a mob's crossbow looses (VMC-044d2,
  # `CrossbowItem.shootProjectile`): an arrow of the loaded item from where
  # the native shot it, along the native's aim at its power with the
  # difficulty's spread (the arrow's own random, here the owner's), armed by
  # the crossbow (Piercing) and hitting with the crossbow's sound; an
  # intangible extra of Multishot only a creative player picks up; or a loaded
  # rocket, a little lower. Then the shot sound at the shooter, pitched as its
  # random drew.
  def mob_bolt({entry, shot}, state) do
    case entry do
      %{kind: :mob, entity: e, body: %{type: type} = body} ->
        state = if Body.alive?(body), do: launch_bolt(state, e, type, shot), else: state

        {sx, sy, sz} = shot.at

        projectile_effect(
          state,
          nil,
          {:sound, "minecraft:item.crossbow.shoot", "hostile", {sx, sy, sz}, 1.0, shot.pitch}
        )

      _ ->
        state
    end
  end

  defp launch_bolt(state, e, type, shot) do
    owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: type}
    item = shot.projectile
    intangible = Map.has_key?(item.components, "minecraft:intangible_projectile")
    item = %{item | components: Map.delete(item.components, "minecraft:intangible_projectile")}

    {x, y, z} = shot.from

    {bolt, from} =
      if type = Projectile.arrow_of(item) do
        arrow =
          type |> Projectile.new(owner, item) |> Projectile.arm(shot.weapon, item, shot.from)

        data = %{arrow.data | sound: "minecraft:item.crossbow.hit"}
        data = if intangible, do: %{data | pickup: :creative_only}, else: data
        {%{arrow | data: data}, shot.from}
      else
        # `CrossbowItem.createProjectile`: 0.15F below the eyes, an arrow 0.1F.
        low = Valimc.Data.Float32.round(0.15) - 0.10000000149011612
        {Valimc.Entity.FireworkRocket.new(owner, item, true), {x, y - low, z}}
      end

    bolt = Projectile.shoot(bolt, shot.vector, shot.power, shot.uncertainty)
    record = Store.body_record(bolt, :crypto.strong_rand_bytes(16), from)

    case Store.create_record(state.entities.store, state.key, record) do
      {:ok, store, _} -> put_entities(state, store)
      _ -> state
    end
  end

  # The effect a stray's, a bogged's or a parched's arrow carries (`getArrow`).
  defp arrow_effect("minecraft:stray"), do: {"slowness", 600}
  defp arrow_effect("minecraft:bogged"), do: {"poison", 100}
  defp arrow_effect("minecraft:parched"), do: {"weakness", 600}
  defp arrow_effect(_type), do: nil

  # `Creeper.explodeCreeper` (VMC-043b4): `level.explode(this, ...,
  # ExplosionInteraction.MOB)`: it breaks blocks only while mobs may grief,
  # its drops decaying by the mob explosion rule. A wither's charge ends so
  # too (VMC-045b2a), sparing the wither, which nothing of its own hurts.
  def mob_blast({mob, blast}, state) do
    griefing = Valimc.World.GameRules.get(:mob_griefing)

    # A sulfur cube's (VMC-043m6) is TNT's, with its block's fire.
    decay = if blast[:tnt], do: :tnt_explosion_drop_decay, else: :mob_explosion_drop_decay

    explosion = %Explosion{
      center: blast.center,
      radius: blast.radius * 1.0,
      fire: blast[:fire] == true,
      decay: Valimc.World.GameRules.get(decay),
      blocks: griefing,
      interacts: griefing,
      frees_bees: true,
      beheads: blast[:powered] == true and Valimc.World.GameRules.get(:mob_drops),
      silent: blast[:silent] == true,
      by: mob.uuid
    }

    state = explode(state, Explosion.caused_by(explosion, mob))
    leave_cloud(state, blast.center, EffectCloud.left(blast[:effects] || %{}))
  end

  # The cloud of an exploded creeper's effects; it ticks from the next tick.
  defp leave_cloud(state, _at, nil), do: state

  defp leave_cloud(state, at, cloud) do
    cloud = %{cloud | data: %{cloud.data | world_tick: state.game_tick}}
    create_group_body(state, Store.body_record(cloud, :crypto.strong_rand_bytes(16), at))
  end

  @doc """
  What native mobs' turns read of the level (VMC-081d), for the group's
  `MobWorld` once a tick at game tick `tick` in `dimension`: the clock,
  difficulty, sky, weather, game rules, height, sea level and border
  (`Native.mob_world_set/2`'s `level`). A section's knots
  and its tests' goals ride its own tick (`Mobs.native_extra/2`).
  """
  def native_level(dimension, tick) do
    {min_y, height} = Valimc.World.Dimension.bounds(dimension)
    {difficulty, _} = Valimc.World.Clock.difficulty()
    moment = Attributes.moment(dimension)

    darken = Attributes.sky_darken(dimension, moment)

    border = Valimc.World.Clock.border_snapshot()
    fixed_time = Valimc.World.Dimension.facts(dimension).fixed_time

    %{
      time: tick || 0,
      day: Clock.day_ticks(),
      difficulty: elem({:peaceful, :easy, :normal, :hard}, difficulty.level),
      darken: darken,
      bright: not fixed_time and darken < 4,
      thundering: moment.thunder > 0.9,
      fixed_time: fixed_time,
      attributes: Attributes.for_mobs(dimension, moment),
      raining: Attributes.weather?(dimension) and Clock.overworld_weather().wet,
      halloween: halloween?(),
      mob_griefing: Valimc.World.GameRules.get(:mob_griefing),
      mob_drops: Valimc.World.GameRules.get(:mob_drops),
      entity_drops: Valimc.World.GameRules.get(:entity_drops),
      universal_anger: Valimc.World.GameRules.get(:universal_anger),
      forgive_dead_players: Valimc.World.GameRules.get(:forgive_dead_players),
      block_drops: Valimc.World.GameRules.get(:block_drops),
      tnt_explodes: Valimc.World.GameRules.get(:tnt_explodes),
      max_cramming: Valimc.World.GameRules.get(:max_entity_cramming),
      spawn_monsters:
        Valimc.World.GameRules.get(:spawn_mobs) and Valimc.World.GameRules.get(:spawn_monsters),
      goals: true,
      min_y: min_y,
      max_y: min_y + height - 1,
      logical_top: min_y + Valimc.World.Dimension.facts(dimension).logical_height - 1,
      sea_level: Valimc.World.Dimension.sea_level(dimension),
      border: border && elem(Valimc.Physics.BorderSnapshot.bounds(border), 1),
      knots: [],
      wet: Clock.weather().wet,
      dimension: dimension
    }
  end

  # `SpawnUtil.isHalloween` of vanilla's `LocalDate.now()`, the host's own
  # date: October 20 to November 3.
  defp halloween? do
    case :calendar.local_time() do
      {{_, 10, day}, _} -> day >= 20
      {{_, 11, day}, _} -> day <= 3
      _ -> false
    end
  end

  # A removed body cannot retain tracker events. Publish its bounded terminal
  # feedback once, after the authoritative store admitted the hit.
  def combat_feedback(state, %{entity: e} = entry, outcome) do
    # `VehicleEntity.hurtServer`; a mob's hurt is read from its health.
    if match?(%{body: %Body{data: %{hurt_dir: _}}}, entry),
      do: GameEvents.emit(:entity_damage, {e.x, e.y, e.z}, &GameEvents.actor/0)

    Enum.reduce(Map.get(outcome, :feedback, []), state, &projectile_effect(&2, entry, &1))
  end

  defp terminal_event(state, entry, event, at, range) do
    packet = Body.event_packet(entry.entity.entity_id, event, entry.entity)
    Valimc.World.publish(route_key(state), {:sound, at, range, packet})
    state
  end

  @doc """
  Mob `uuid`'s melee attack on player `target` (`Mob.doHurtTarget`,
  VMC-037n), for VMC-041a's melee goal: the hit goes to the player's session
  in this group, which runs its hurt (`Player.Hurt`). `:ok` or `{:error,
  reason}`.
  """
  def mob_attack(state, uuid, target, extras \\ %{}) do
    store = state.entities.store

    with {:ok, {_, id, _}} <- Store.find(store, uuid),
         {:ok, hit} <- Valimc.Entity.Combat.mob_hit(store, id, "minecraft:player") do
      send(self(), {:player, target, {:hurt, Map.merge(hit, extras)}})
      :ok
    end
  end

  @doc """
  A charging mob's stab of player `target` (`stabAttack`, VMC-046f3): the hit
  as the mob's turn made it, and whether it throws the player off what they
  ride, for the player's session.
  """
  def mob_stab(target, hit, dismounts) do
    hit = %{hit | source: Valimc.Living.DamageSource.new(hit.source)}
    hit = if dismounts, do: Map.put(hit, :dismounts, true), else: hit
    send(self(), {:player, target, {:hurt, hit}})
    :ok
  end

  @doc "A charging mob's spear met the boat or minecart `uuid` of the group (VMC-097c)."
  def vehicle_stab({uuid, hit}, state) do
    hit =
      hit
      |> Map.drop([:stab, :extra_knockback])
      |> Map.update!(:source, &Valimc.Living.DamageSource.new/1)

    elem(projectile_hurt(state, %{ref: {:mob, group_id(state, uuid)}}, hit), 1)
  end

  @doc """
  Mob `uuid`'s arrow at `target` (`AbstractSkeleton.performRangedAttack`,
  VMC-037o), for VMC-043b's ranged goal: an arrow from its eyes (`power`
  from the bow's draw, `BowItem.getPowerForTime`) aimed at a third of the
  target's height (`{x, y, z, height}`) and raised for the distance, shot at
  1.6 with the difficulty's spread, damage `2 × power` plus a little for the
  difficulty, and the skeleton's shot sound. `{:ok, state}` or `{:error,
  reason}`.
  """
  def mob_shoot(state, uuid, target, power \\ 1.0, opts \\ %{}) do
    with {:ok, {_, id, _}} <- Store.find(state.entities.store, uuid),
         do: shoot_from(state, state.entities.store.entries[id], target, power, opts)
  end

  defp shoot_from(state, entry, {tx, ty, tz, height}, power, opts) do
    store = state.entities.store

    with %{kind: :mob, body: %{type: type} = body, entity: e} <- entry,
         true <- Body.alive?(body) do
      difficulty = elem(Clock.difficulty(), 0).level
      eye = Valimc.Data.EntityTypes.fetch(type).eye_height

      # Where it shot from (VMC-043b: its goal's tick, before it moved).
      {x, y, z} =
        case opts do
          %{from: {fx, fy, fz}} ->
            {fx, fy - 0.10000000149011612, fz}

          _ ->
            {e.x * 1.0, Valimc.Data.Float32.round(e.y + eye) - 0.10000000149011612, e.z * 1.0}
        end

      owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: type}
      item = opts[:arrow] || Valimc.Protocol.ItemStack.new("arrow")
      arrow = item |> Projectile.arrow_of() |> Projectile.new(owner, item)

      # A stray's, bogged's or parched's arrow carries its effect too
      # (`getArrow`), a spectral one only its own.
      arrow =
        case opts[:effect] do
          nil -> arrow
          effect -> %{arrow | data: %{arrow.data | effects: arrow.data.effects ++ [effect]}}
        end

      # `setBaseDamageFromMob`: `power * 2 + triangle(difficulty * 0.11, 0.57425)`.
      damage =
        Valimc.Data.Float32.round(power * 2.0) + difficulty * 0.11 +
          0.57425 * (:rand.uniform() - :rand.uniform())

      arrow =
        %{arrow | data: %{arrow.data | damage: damage, fire: Map.get(opts, :fire, 0)}}
        |> Projectile.arm(opts[:weapon], item, {x, y, z})

      {xd, zd} = {tx - x, tz - z}
      distance = :math.sqrt(xd * xd + zd * zd)
      yd = ty + height / 3.0 - y + distance * 0.2
      arrow = Projectile.shoot(arrow, {xd, yd, zd}, 1.6, 14 - difficulty * 4)
      record = Store.body_record(arrow, :crypto.strong_rand_bytes(16), {x, y, z})

      case Store.create_record(store, state.key, record) do
        {:ok, store, _} ->
          # The pitch its own random drew (VMC-043b), else the owner's.
          pitch =
            opts[:pitch] ||
              Valimc.Data.Float32.round(
                1.0 / Valimc.Data.Float32.round(:rand.uniform() * 0.4 + 0.8)
              )

          state = put_entities(state, store)
          {sx, _, sz} = {x, y, z}
          sy = if opts[:from], do: elem(opts.from, 1) - eye, else: e.y

          {:ok,
           projectile_effect(
             state,
             nil,
             {:sound, "minecraft:entity.skeleton.shoot", "hostile", {sx, sy, sz}, 1.0, pitch}
           )}

        error ->
          error
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :no_shooter}
    end
  end

  # Whom what a burning projectile lights is blamed on.
  defp lighter(%{body: %{data: %{owner: %{} = owner}}}), do: Projectile.attacker(owner)
  defp lighter(_entry), do: nil
end
