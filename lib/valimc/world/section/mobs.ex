defmodule Valimc.World.Section.Mobs do
  @moduledoc """
  The section's mobs: one native call moves them all, and what each step did
  (`Entity.NativeMobs`) applies here to the store, the blocks and the group:
  spawns, conversions, edits, trades, deaths, and players' uses on them.
  """
  use Valimc.Data.Tags
  import Valimc.World.Section
  alias Valimc.Native
  alias Valimc.Blocks.BlockData, as: StatueData
  alias Valimc.Entity.{Body, Creation, ExperienceOrbs, NativeBody, Store}
  alias Valimc.Physics.Kernel
  alias Valimc.Player.{Advancements, PlayerList}
  alias Valimc.Player.Advancements.Events
  alias Valimc.Protocol.{ItemStack, Packets, SoundEvents}
  alias Valimc.World.{Blocks, Explosion, GameEvents, Jobs}
  alias Valimc.World.Scoreboard.{Allies, Feed}

  alias Valimc.World.Section.{
    Arena,
    BlockData,
    BoatLeads,
    Boats,
    Carts,
    Couriers,
    Hearing,
    Hives,
    Items
  }

  alias Valimc.World.Section.{Enchanted, Leashes, Merchants, Mounts, Plans, Rules, Shots, Uses}

  @turtle_egg Valimc.Data.Blocks.id("turtle_egg")
  @fatigue {:curse, Valimc.Data.EffectTypes.id("mining_fatigue"), {6000, 2, false, true, true},
            1200}
  @darkness {:afflict, Valimc.Data.EffectTypes.id("darkness"), {260, 0, false, false, false}, 200}
  # The table a tool used on a mob rolls.
  @tool_loot %{
    {"minecraft:sheep", Valimc.Protocol.ItemTypes.id("minecraft:shears")} =>
      "minecraft:shearing/sheep",
    {"minecraft:mooshroom", Valimc.Protocol.ItemTypes.id("minecraft:shears")} =>
      "minecraft:shearing/mooshroom",
    {"minecraft:bogged", Valimc.Protocol.ItemTypes.id("minecraft:shears")} =>
      "minecraft:shearing/bogged",
    {"minecraft:snow_golem", Valimc.Protocol.ItemTypes.id("minecraft:shears")} =>
      "minecraft:shearing/snow_golem",
    {"minecraft:armadillo", Valimc.Protocol.ItemTypes.id("minecraft:brush")} =>
      "minecraft:brush/armadillo"
  }
  @wither_spawns 1023
  # What explodes where it stands and is gone.
  @bursting ~w(minecraft:creeper minecraft:sulfur_cube)
  @grass_block Valimc.Data.Blocks.default_state("grass_block")
  @dirt Valimc.Data.Blocks.default_state("dirt")
  @carrots Valimc.Data.Blocks.id("carrots")
  @doors Map.take(Valimc.Data.Blocks.classes(), ~w(DoorBlock WeatheringCopperDoorBlock))
         |> Enum.flat_map(&elem(&1, 1))
  tagged(mob_doors(tags),
    do: MapSet.new(for id <- ids(tags, "block", "mob_interactable_doors"), id in @doors, do: id)
  )

  # Mobs travel in the entity phase (VMC-015i): the section's simulated mobs
  # take their turns in their section over what it keeps resident (VMC-081d),
  # one at a time in id order; only what changed of them comes back
  # (`Store.native_tick/3`): the steps of those with effects or leaving the
  # section, which land here, in a sibling section in the same commit, or in
  # another group by the handoff.
  @doc """
  The section up to its mobs' turns: `{state, call}`, the call what
  `Valimc.World.MobTurns` runs, or nil where none take one. What they did
  goes to `turned/2`.
  """
  def turns(state) do
    state = Couriers.expire(state)
    store = state.entities.store
    native = store.native

    # The section picks its mobs itself; the owner counts them by the chunk
    # index only to choose the call's scheduler.
    # A vehicle's rider ticks with it, whatever chunk it hangs over
    # (VMC-046a2).
    state = count_turning(state)
    {_, _, count} = state.turning
    idle = count == 0 and not state.mounted

    dragon_waits =
      count > 0 and Store.has_type?(store, "minecraft:ender_dragon") and
        busy_siblings(state) != [] and
        store
        |> Store.in_chunks(state.tickets.simulated, :mob)
        |> Enum.any?(fn {_, e} -> e.body.type == "minecraft:ender_dragon" end)

    if idle or native == nil or state.mob_world == nil or write_busy(state) != nil or
         dragon_waits do
      {state, nil}
    else
      {sensed, state} = sensed_items(state)
      {chests, state} = Couriers.views(state)
      # What reached the mobs that listen (a warden, VMC-045c).
      {state, heard} = Hearing.tick(state)

      call = %{
        native: native,
        source: {:world, state.mob_world},
        tick: state.game_tick,
        mask: mask(state, :simulated),
        random: state.ai_random || Valimc.Data.JavaRandom.create(),
        extra: state |> native_extra(count, sensed, chests) |> heard_extra(heard),
        alone: Store.has_type?(state.entities.store, "minecraft:ender_dragon")
      }

      {state, call}
    end
  end

  # Mobs come to another chunk, and chunks simulate or not, now and then.
  defp count_turning(%{tickets: %{simulated: simulated}, turning: counted} = state) do
    store = state.entities.store
    mobs = Valimc.Entity.Spatial.of_kind(store.spatial, :mob)

    case counted do
      {^mobs, ^simulated, _} ->
        state

      _ ->
        %{state | turning: {mobs, simulated, Store.count_in_chunks(store, simulated, :mob)}}
    end
  end

  @doc "What the turns of `turns/1`'s call did, applied."
  def turned(state, {random, did}) do
    %{moved: moved, changes: changes, cues: cues, visited: visited, crammed: crammed} = did
    store = state.entities.store

    if cues != <<>>, do: Valimc.World.publish(route_key(state), {:cues, cues})
    for {player, afoot} <- crammed, do: send(self(), {:player, player, {:crammed, afoot}})
    {ticked, steps} = Store.native_tick(store, moved, changes)
    state = Enum.reduce(visited, put_in(state.entities.store, ticked), &visited/2)
    state = %{state | ai_random: random, mob_events: [], mob_located: nil} |> claimed(did.claims)

    # Most ticks of most sections only move their mobs.
    if steps == [] and state.golem_chests == %{},
      do: state,
      else: acted(state, store, Enum.sort_by(steps, & &1.id))
  end

  # The tickets the section's villagers hold, as this tick left them (the same
  # term while unchanged, so its siblings' peers stay as they are).
  defp claimed(state, nil), do: state
  defp claimed(%{poi_claims: held} = state, []) when held == %{}, do: state

  defp claimed(%{poi_claims: held} = state, claims) do
    claims = Map.new(claims)
    if claims == held, do: state, else: %{state | poi_claims: claims}
  end

  # What the mobs of `steps` did besides moving, `store` as before their turns.
  defp acted(state, store, steps) do
    native = store.native
    # A lazy view: what effects read (eaten and placed blocks).
    view = Valimc.World.View.new(state.dimension)

    dragon_effects =
      for step <- steps,
          step.body.type == "minecraft:ender_dragon",
          effect <- step.effects,
          do: {store.entries[step.id].entity, step.position, effect}

    state = start_mob_locate(state, steps)

    # A hit's extras (VMC-043b: a burning zombie's fire, a husk's hunger).
    attacks =
      for step <- steps, {:attack, {:player, target}} <- step.effects do
        extras =
          Enum.find_value(step.effects, %{}, fn
            {:attack_extra, {:player, ^target}, extras} -> extras
            _ -> nil
          end)

        {step.id, target, extras}
      end

    # Melee hits on mobs (a guardian's beam on a squid, VMC-043e).
    mob_attacks =
      for step <- steps, {:attack, {:mob, target}} <- step.effects do
        extras =
          Enum.find_value(step.effects, %{}, fn
            {:attack_extra, {:mob, ^target}, extras} -> extras
            _ -> nil
          end)

        {step.id, target, extras}
      end

    # What frogs bit with their tongues (VMC-043k3).
    swallowed =
      for step <- steps, {:swallow, {:mob, target}} <- step.effects, do: target

    # Players an elder guardian curses (VMC-043e).
    curses =
      for step <- steps,
          {:elder_curse, at} <- step.effects,
          %{entity: e, body: body} <- [store.entries[step.id]],
          do: {e, body.type, at, @fatigue, 50.0}

    # Players a warden darkens (VMC-045c, `applyDarknessAround`).
    curses =
      curses ++
        for step <- steps,
            {:darkness, at} <- step.effects,
            %{entity: e, body: body} <- [store.entries[step.id]],
            do: {e, body.type, at, @darkness, 20.0}

    # Its sonic booms.
    booms =
      for step <- steps,
          {:sonic_boom, target, from, toward, blocks} <- step.effects,
          %{entity: e, body: body} <- [store.entries[step.id]],
          do: {e, body.type, target, from, toward, blocks}

    # Items a mob picked up (a piglin's gold, VMC-041a2) and drops it let go.
    pickups =
      for step <- steps, {:pickup, {:item, uuid}, n} <- step.effects, do: {step.id, uuid, n}

    drops = for step <- steps, {:drop, stack} <- step.effects, do: {step.position, stack}

    # A hen's egg (VMC-043c): its laying table's item, launched as its AI
    # drew; a lead a mob dropped (VMC-043c3).
    drops =
      drops ++
        for step <- steps,
            effect <- step.effects,
            drop <-
              (case effect do
                 {:lay, velocity} ->
                   for stack <- laid(native.ref, step.id),
                       do: {step.position, stack, velocity}

                 # A gift loot table's items (a grown turtle's scute, VMC-043e).
                 {:gift, table, velocity} ->
                   for stack <- gift(native.ref, step.id, table),
                       do: {step.position, stack, velocity}

                 {:lead, at} ->
                   [{at, Valimc.Protocol.ItemStack.new("minecraft:lead")}]

                 # A farmer's bread, or its composter's bone meal
                 # (VMC-043n2).
                 {:spill, stack, at} ->
                   [{at, stack}]

                 _ ->
                   []
               end),
            do: drop

    # Knots mobs let go of, and those a restored lead looks for.
    freed = for step <- steps, {:knot_free, pos} <- step.effects, do: pos
    wanted = for step <- steps, {:make_knot, pos} <- step.effects, do: pos

    # Items mobs threw (a piglin's barter, VMC-043d), and a villager's
    # gift table's items thrown to its hero (VMC-044e6).
    throws =
      for step <- steps,
          effect <- step.effects,
          thrown <- barter(effect),
          is_tuple(thrown) and elem(thrown, 0) == :throw,
          do: {step.id, thrown}

    throws =
      throws ++
        for step <- steps,
            {:throw_gift, table, from, velocity} <- step.effects,
            stack <- gift(native.ref, step.id, table),
            do: {step.id, {:throw, stack, from, velocity}}

    # What a cat leaves its waking owner (VMC-043h), to be taken at once.
    throws =
      throws ++
        for step <- steps,
            {:leave_gift, table, at} <- step.effects,
            stack <- gift(native.ref, step.id, table),
            do: {:throw, stack, at, scattered(), 0}

    # The players whose animals bred (VMC-052a).
    for step <- steps,
        {:bred_by, player} <- step.effects,
        do: bred(player, step)

    # Tame animals whose owners other groups host (VMC-097c).
    seeking = for step <- steps, {:seek, owner} <- step.effects, do: {step.id, owner}

    # Players a charging mob's spear met (VMC-046f3).
    for step <- steps,
        {:stab, {:player, target}, hit, dismounts} <- step.effects,
        do: Shots.mob_stab(target, hit, dismounts)

    # And boats and minecarts.
    stabs =
      for step <- steps, {:stab, {:mob, target}, hit, _} <- step.effects, do: {target, hit}

    # The players who rode a horse until it was tame (VMC-046c2).
    for step <- steps,
        {:tamed_by, player} <- step.effects,
        %{} = entry <- [store.entries[step.id]],
        do: Events.tamed(player, Events.mob(%{entry | body: step.body}, state.dimension))

    # Bells villagers rang before a raid (VMC-044e6).
    bells = for step <- steps, {:ring_bell, pos} <- step.effects, do: pos

    # Projectiles mobs fired (a blaze's fireballs, VMC-043d) and their level events.
    # Fireballs (VMC-043d) and a witch's splash potions (VMC-043b6).
    shots =
      for step <- steps,
          shot <- step.effects,
          match?({:projectile, _, _, _, _}, shot) or match?({:projectile, _, _, _, _, _}, shot) or
            match?({:launch, _, _}, shot) or
            match?({:firework, _, _, _}, shot),
          do: {step.id, shot}

    level_events =
      for step <- steps,
          {:level_event, cell, type, data} <- step.effects,
          type != @wither_spawns,
          do: {cell, type, data}

    # A wither's first shout, which every player hears (`globalLevelEvent`).
    for step <- steps,
        {:level_event, cell, @wither_spawns, data} <- step.effects,
        do: Valimc.World.global_level_event(route_key(state), @wither_spawns, cell, data)

    # The hives a wither breaks let their bees out first
    # (`BeehiveBlock.getDrops`).
    hives =
      for step <- steps,
          {:destroy_block, cell, block} <- step.effects,
          Valimc.Blocks.Beehive.hive?(block),
          do: cell

    cracks = mob_cracks(steps, store)

    # Mobs another summoned as fresh ones (a villagers' iron golem).
    companions =
      for step <- steps,
          {:spawn, type, opts} <- step.effects,
          do: {Map.get(opts, :position, step.position), type, opts}

    # Mobs a spawn made and finished at once (a spider jockey's skeleton),
    # and those a mob summoned where they stand (an evoker's vexes).
    made =
      for step <- steps,
          effect <- step.effects,
          made = made_mob(step, effect, store),
          made != nil,
          do: made

    # Fangs an evoker conjured (VMC-044d3).
    fangs =
      for step <- steps,
          {:fang, at, yaw, warmup} <- step.effects,
          do: {step.id, at, yaw, warmup}

    # Creepers that exploded (VMC-043b4) and mobs simply gone.
    blasts =
      for step <- steps,
          {:explode, blast} <- step.effects,
          %{entity: e, body: %{type: type} = body} <- [store.entries[step.id]],
          mob = %{uuid: e.uuid, entity_id: e.entity_id, player: false, type: type},
          do: {mob, Map.put(blast, :silent, Body.silent?(body))}

    gone = for step <- steps, :discard <- step.effects, do: step.id

    jockeys = for step <- steps, {:jockey, uuid} <- step.effects, do: uuid

    # Parrots sit down on their owners' shoulders (VMC-043h): the owner's
    # session takes each after this tick (`Valimc.Player.Shoulders`).
    for step <- steps,
        {:perch, player} <- step.effects,
        %{entity: e} <- [store.entries[step.id]],
        do: send(self(), {:player, player, {:perch, route_key(state), e.uuid}})

    # Merchants whose restock checks want their offers (VMC-044b3).
    offers_wanted =
      for step <- steps,
          {:merchant, :offers_wanted, uuid, owed} <- step.effects,
          do: {uuid, owed}

    # Villagers zombies turned and zombie villagers cured (VMC-044c3).
    zombified =
      for step <- steps, {:merchant, :zombify, uuid} <- step.effects, do: uuid

    cured =
      for step <- steps, {:merchant, :cure, player} <- step.effects, do: {step.id, player}

    # What a breeding villager changes of its partner (VMC-044c2).
    partners =
      for step <- steps,
          {:merchant, :partner, uuid, change} <- step.effects,
          do: {uuid, change}

    # Arrows skeletons loosed (VMC-043b).
    arrows =
      for step <- steps, {:shoot, shot} <- step.effects, do: {step.id, shot}

    # Bolts mobs' crossbows loosed (VMC-044d2).
    bolts =
      for step <- steps, {:shoot_crossbow, shot} <- step.effects, do: {step.id, shot}

    # Mobs that turned into another (a zombie drowning, VMC-043b).
    conversions = for step <- steps, {:convert, to} <- step.effects, do: {step.id, to}

    # Mobs travel through portals (VMC-026d), standing in one too.
    {steps, state} = Items.portal_contacts(state, steps)

    # Copper golems that oxidized for good (VMC-043m2), and the poppies iron
    # golems gave others.
    statues =
      for step <- steps,
          {:statue, cell, statue} <- step.effects,
          %{body: body} <- [store.entries[step.id]],
          do: {cell, statue, body.custom_name}

    flowers = for step <- steps, {:flower, {:mob, uuid}} <- step.effects, do: uuid

    # Farmland mobs trampled (VMC-039a), while mob griefing is on.
    tramples =
      if Valimc.World.GameRules.get(:mob_griefing),
        do: for(step <- steps, {:trample, cell} <- step.effects, do: {:trample, cell}),
        else: []

    # Brittle ice under them that does not rest.
    cracked =
      for step <- steps,
          {:crack, cell} <- step.effects,
          not Rules.rests?(state, cell),
          uniq: true,
          do: {:crack, cell}

    # Cauldrons and powder snow that put a burning mob out (VMC-005f).
    doused =
      case for(step <- steps, {:douse, cell} <- step.effects, do: cell) do
        [] ->
          []

        cells ->
          melts = Valimc.World.GameRules.get(:mob_griefing)
          Enum.map(cells, &{:douse, &1, melts})
      end

    # What mobs bring into the level (VMC-043e: a shulker's bullets and
    # offspring).
    fired =
      for step <- steps,
          effect <- step.effects,
          is_tuple(effect) and elem(effect, 0) in [:shoot_bullet, :spawn_mob],
          %{entity: e} <- [store.entries[step.id]],
          do: {e, effect}

    # Hurts mobs deal beyond their melee (VMC-043e): a pufferfish's
    # stings, a guardian's beam and thorns.
    # Players a cube's touch hurts (VMC-043d), as a mob attack that
    # plays its attack sound when it takes.
    touches =
      for step <- steps,
          {:touch, {:player, _} = target, amount, sound} <- step.effects,
          %{entity: e, body: body} <- [store.entries[step.id]],
          do: {e, body.type, target, amount, sound}

    hurts =
      for step <- steps,
          {:hurt, target, type, amount, actions} <- step.effects,
          %{entity: e, body: body} <- [store.entries[step.id]],
          do: {e, body.type, target, type, amount, actions}

    # Mobs a ravager's roar throws back (VMC-044d5), after its hurts.
    pushes = for step <- steps, {:push, {:mob, uuid}, v} <- step.effects, do: {uuid, v}

    # Goats' rams (VMC-043k2).
    rams =
      for step <- steps,
          {:ram, _, _, _, _, _} = ram <- step.effects,
          %{entity: e} <- [store.entries[step.id]],
          do: {e, ram}

    # Effects mobs give others without a hurt (a dolphin's grace, VMC-043e).
    gifts =
      for step <- steps,
          {:effect, target, actions} <- step.effects,
          %{entity: e, body: body} <- [store.entries[step.id]],
          do: {e, body.type, target, actions}

    # What its enchantments do around a mob (VMC-008c4).
    enchanted =
      for step <- steps,
          {:enchanted, action, at, by} <- step.effects,
          %{} = entry <- [store.entries[step.id]],
          do: {Enchanted.body(entry), action, at, by}

    # Mobs whose kind ends them (an endermite's lifetime, VMC-043e) leave.
    {discards, steps} = Enum.split_with(steps, &(:discard in &1.effects))
    # Bees going into their hive leave the same way (VMC-043j2).
    {entering, steps} = Hives.entering(state, steps)
    # A bred pair's child and orb, and the blocks animals ate (VMC-043c).
    born =
      for step <- steps, effect <- step.effects, record <- birth(effect), do: record

    # (A silverfish slipping into stone leaves as it changes the block.)
    eaten =
      for step <- discards ++ steps,
          effect <- step.effects,
          edit <- [mob_edit(view, effect)],
          edit != nil,
          do: hushed(state, store.entries[step.id], edit)

    for step <- steps,
        {:take_block, cell, taken} <- step.effects,
        do: GameEvents.emit_at(:block_destroy, cell, by(state, step.id), taken)

    for step <- steps,
        {:place_block, cell, placed} <- step.effects,
        do: GameEvents.emit_at(:block_place, cell, by(state, step.id), placed)

    # A sniffer digging (VMC-043l1).
    for step <- steps,
        {:game_event, event, cell} <- step.effects,
        do: GameEvents.emit_at(event, cell, by(state, step.id))

    # An allay's delivery to its player (VMC-043l2), above what block.
    for step <- steps,
        {:delivered, player, cell, stack} <- step.effects,
        do: Events.delivered(player, stack, cell, Blocks.get(state.blocks, cell))

    # Infested blocks silverfish woke break into silverfish (VMC-043b6,
    # `InfestedBlock.spawnInfestation`).
    infestations =
      for step <- steps,
          {:wake_infested, {x, y, z}, _, true} <- step.effects,
          do: Valimc.Entity.Body.infestation({x, y, z})

    # The blocks endermen put down (VMC-043b5): set only where they
    # survive; one that does not goes back to its enderman.
    placed =
      for step <- steps,
          {:place_carried, cell, carried} <- step.effects,
          from = Valimc.World.View.block(view, cell),
          from != nil,
          do: {step.id, carried, {:edit, cell, from, carried, nil, [:updates, :survives]}}

    lid_pushes =
      for step <- steps,
          {:shulker_push, area, delta, local} <- step.effects,
          do: {area, delta, local}

    # What moves on: the mobs leaving the section (the others' moves are
    # in the store already).
    routed = Enum.filter(steps, & &1.outside)

    # What a leaving mob did this tick still happens here: its entry and its
    # melee hits are read before it goes.
    leaving = Shots.leaving_mobs(state, routed, attacks, mob_attacks)

    state = Mounts.effects(state, steps, store.entries)
    state = Plans.route_bodies(state, routed)
    state = settle_native(state, routed)
    state = Enum.reduce(lid_pushes, state, &push_lid(&2, &1))
    state = Couriers.visited(state, steps)
    state = state |> Leashes.free_knots(freed) |> Leashes.make_knots(wanted)
    state = if discards == [], do: state, else: discard_mobs(state, discards)
    state = Enum.reduce(entering, state, &Hives.enter(&2, &1))
    state = Enum.reduce(dragon_effects, state, &Arena.dragon_effect/2)
    state = Enum.reduce(fired, state, &mob_spawns/2)
    state = Enum.reduce(hurts, state, &mob_hurt/2)
    state = Enum.reduce(stabs, state, &Shots.vehicle_stab/2)
    state = Enum.reduce(pushes, state, &mob_push/2)
    state = Enum.reduce(rams, state, &mob_ram/2)
    state = Enum.reduce(booms, state, &mob_boom/2)
    Enum.each(touches, &mob_touch/1)
    state = Enum.reduce(gifts, state, &mob_gift/2)
    state = Enum.reduce(mob_attacks, state, &Shots.mob_attack_mob(&1, leaving, &2))
    state = Enum.reduce(swallowed, state, &land(&2, &1, :swallowed))
    Enum.each(curses, &mob_curse(&1, state.player_sensed))
    state = Enum.reduce(pickups, state, &mob_pickup(&1, store.entries[elem(&1, 0)], &2))
    state = if drops == [], do: state, else: mob_drops(state, drops)
    state = if throws == [], do: state, else: mob_throws(state, throws)
    state = Enum.reduce(shots, state, &Shots.mob_projectile(Shots.acting(&1, leaving, &2), &2))
    state = Enum.reduce(bells, state, &villager_rings/2)
    if level_events != [], do: publish_level_events(state, level_events)
    Enum.each(cracks, &publish_crack(state, &1))
    state = if companions == [], do: state, else: mob_companions(state, companions)

    state =
      if made == [],
        do: state,
        else:
          adopt_drops(
            state,
            for({{x, y, z}, record, uuid} <- made, do: %{record | uuid: uuid, x: x, y: y, z: z})
          )

    state = Enum.reduce(fangs, state, &Shots.mob_fang(Shots.acting(&1, leaving, &2), &2))
    state = Enum.reduce(blasts, state, &Shots.mob_blast/2)
    state = if gone == [], do: state, else: mob_discards(state, gone)
    state = Enum.reduce(jockeys, state, &land(&2, &1, :jockey))
    state = Enum.reduce(offers_wanted, state, &Merchants.offers_wanted/2)

    state =
      Enum.reduce(partners, state, fn {uuid, c}, state -> land(state, uuid, {:partner, c}) end)

    state = Enum.reduce(zombified, state, &land(&2, &1, :zombified))
    state = if cured == [], do: state, else: Merchants.cure(state, cured)
    state = if conversions == [], do: state, else: mob_conversions(state, conversions)

    state = Enum.reduce(hives, state, &Hives.empty(&2, &1))

    state =
      case doused ++ tramples ++ cracked ++ eaten do
        [] -> state
        actions -> elem(Rules.rule_run(state, %{actions: actions}), 0)
      end

    state = Enum.reduce(seeking, state, &seek/2)

    # Berries foxes picked (VMC-043i).
    state =
      for step <- steps, {:pick_berries, cell, _} <- step.effects, reduce: state do
        state ->
          block = Valimc.World.View.block(view, cell)
          GameEvents.acting(by(state, step.id), fn -> pick_berries(state, block, cell) end)
      end

    state = Enum.reduce(statues, state, &name_statue/2)
    state = Enum.reduce(flowers, state, &land(&2, &1, :flower))
    state = if placed == [], do: state, else: carried_placed(state, placed)
    state = if infestations == [], do: state, else: adopt_drops(state, infestations)

    state =
      cond do
        born == [] -> state
        planning?(state) -> put_in(state.entities.dropped, state.entities.dropped ++ born)
        true -> adopt_drops(state, born)
      end

    state = Enum.reduce(arrows, state, &Shots.mob_shot(Shots.acting(&1, leaving, &2), &2))
    state = Enum.reduce(bolts, state, &Shots.mob_bolt(Shots.acting(&1, leaving, &2), &2))

    # Beds villagers lie in or leave and doors they open and close (VMC-044a1).
    state = mob_blocks(state, steps)

    state =
      Enum.reduce(enchanted, state, fn {who, action, at, by}, state ->
        Enchanted.act(state, who, at, action, by || who)
      end)

    # A mob's melee hit (VMC-041a) goes to the player's session here.
    for {id, target, extras} <- attacks,
        {:ok, hit} <- [Shots.mob_melee(state, leaving, id, target, "minecraft:player")],
        do: send(self(), {:player, target, {:hurt, Map.merge(hit, extras)}})

    state
  end

  # `tryToTeleportToOwner` to a player another group hosts: the places around
  # it are read here and drawn by the animal, which leaves by a handoff.
  defp seek({id, owner}, state) do
    dimension = state.dimension
    store = state.entities.store

    with %{native: ref, revision: revision} when ref != nil <- store.entries[id],
         {_, %{dimension: ^dimension, x: x, y: y, z: z}} <- PlayerList.find(owner),
         nil <- write_busy(state),
         box = {x - 8.0, y - 8.0, z - 8.0, x + 8.0, y + 8.0, z + 8.0},
         view = Kernel.native(Valimc.World.View.new(dimension), box),
         at = {x * 1.0, y * 1.0, z * 1.0},
         {_, _, _} = to <- Native.mob_section_seek(ref, state.mob_world, id, view, at) do
      elem(Plans.teleport(state, Store.teleport_step(store, id, revision, to, nil)), 1)
    else
      _ -> state
    end
  end

  # A mob of a section around as this one's tick left it.
  defp visited({id, position, row, events}, state) do
    case group_entry(state, id) do
      {key, store, _} ->
        change_group_entry(state, key, store, id, {:native, position, row, events})

      nil ->
        state
    end
  end

  @doc """
  What a mob did to the mob `uuid` of the group, in the section that holds
  it: `:swallowed` by a frog, `:zombified`, the `:jockey`'s chicken, the
  `:flower` an iron golem gave it, `{:partner, change}` as its mate bred.
  """
  def land(state, uuid, effect) do
    own = state.key

    # (None in a section whose entities hold still.)
    case group_entry(state, group_id(state, uuid)) do
      {^own, _, _} -> landed(state, uuid, effect)
      {key, _, _} -> sibling_effect(state, key, {:mob, uuid, effect})
      nil -> state
    end
  end

  defp landed(state, uuid, :swallowed), do: mob_swallows(state, uuid)
  defp landed(state, uuid, :zombified), do: Merchants.zombify(state, [uuid])
  defp landed(state, uuid, :jockey), do: chicken_jockey(uuid, state)
  defp landed(state, uuid, :flower), do: flower(uuid, state)
  defp landed(state, uuid, {:partner, change}), do: partner_change(state, uuid, change)

  # A shulker's bullet at its box's centre, aimed at its target if this
  # group still sees it.
  def mob_spawns({e, {:shoot_bullet, center, {_, target_uuid}, axis}}, state) do
    targets = Shots.projectile_targets(state)
    target = Enum.find(targets, &(&1.uuid == target_uuid))
    owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: "minecraft:shulker"}
    uuid = :crypto.strong_rand_bytes(16)

    body =
      Valimc.Entity.ShulkerBullet.new(owner, center, target, axis, uuid, &read_block(state, &1))

    create_body(state, Store.body_record(body, uuid, center))
  end

  # Infested's silverfish (VMC-037p) come moving, facing a random way, and
  # cry out.
  def mob_spawns({_e, {:spawn_mob, type, position, data}}, state) do
    {:ok, body} = Body.new(type)
    {velocity, data} = Map.pop(data, :velocity, body.velocity)
    {cry, data} = Map.pop(data, :hurt_sound, false)
    body = %{body | data: Map.merge(body.data, data), velocity: velocity}
    body = if cry, do: %{body | yaw: :rand.uniform() * 360.0}, else: body
    sounds = Valimc.Protocol.CombatPackets.mob_sounds(type)

    if cry and sounds["hurt_sound"] do
      <<seed::signed-64>> = :crypto.strong_rand_bytes(8)

      packet =
        Valimc.Protocol.CombatPackets.sound(
          sounds["hurt_sound"],
          sounds["sound_source"],
          position,
          1.0,
          1.0,
          seed
        )

      Valimc.World.publish(route_key(state), {:sound, position, 16.0, packet})
    end

    create_body(state, Store.body_record(body, :crypto.strong_rand_bytes(16), position))
  end

  # `Pufferfish.touch`: `amount` of mob attack damage and, when it takes,
  # Poison for `poison` ticks (a player's own touch, `playerTouch`, alike).
  # A mob's hurt of `type` on `target` with the effect actions after it (a
  # pufferfish's Poison; `Player.Projectiles.splash/3`'s actions).
  defp mob_touch({e, type, {:player, uuid}, amount, {name, volume, pitch}}) do
    me = %{uuid: e.uuid, entity_id: e.entity_id, player: false, type: type, mainhand: nil}
    source = Valimc.Protocol.CombatPackets.mob_sounds(type)["sound_source"]

    hit = %{
      source: Valimc.Living.DamageSource.new(:mob_attack),
      amount: amount,
      attacker: me,
      direct: me,
      position: {e.x, e.y, e.z},
      taken_sound: {name, source, {e.x, e.y, e.z}, volume, pitch}
    }

    send(self(), {:player, uuid, {:hurt, hit}})
  end

  # `push(x, y, z)` on a mob of the group (VMC-044d5).
  defp mob_push({uuid, velocity}, state) do
    Shots.native_effect(state, group_id(state, uuid), {:push, velocity}) || state
  end

  # `RamTarget.tick`: a goat's hit angers no one, then knocks back whether
  # it took or not.
  defp mob_ram({e, {:ram, target, amount, power, direction, from}}, state) do
    me = %{uuid: e.uuid, entity_id: e.entity_id, player: false, mainhand: nil}
    me = Map.put(me, :type, "minecraft:goat")

    hit = %{
      source: Valimc.Living.DamageSource.new(:mob_attack_no_aggro),
      amount: amount,
      attacker: me,
      direct: me,
      position: from,
      post_attack: true
    }

    case target do
      {:player, uuid} ->
        send(self(), {:player, uuid, {:hurt, Map.put(hit, :ram, {power, direction})}})
        state

      {:mob, uuid} ->
        sid = group_id(state, uuid)
        {_, state} = Shots.projectile_hurt(state, %{ref: {:mob, sid}}, hit)
        Shots.native_effect(state, sid, {:knock, power, direction}) || state
    end
  end

  defp mob_hurt({e, type, target, damage_type, amount, actions}, state) do
    me = %{uuid: e.uuid, entity_id: e.entity_id, player: false, type: type, mainhand: nil}

    hit = %{
      source: Valimc.Living.DamageSource.new(damage_type),
      amount: amount,
      attacker: me,
      direct: me,
      position: {e.x, e.y, e.z}
    }

    case target do
      {:player, uuid} ->
        actions = if type == "minecraft:pufferfish", do: [:puffer_sting | actions], else: actions
        # A ravager's roar a shield blocks is its to answer (VMC-044d5).
        hit =
          if type == "minecraft:ravager", do: Map.put(hit, :shield_from, hit.position), else: hit

        send(self(), {:player, uuid, {:hurt, Map.put(hit, :taken_actions, actions)}})
        state

      {:mob, uuid} ->
        sid = group_id(state, uuid)

        case Shots.projectile_hurt(state, %{ref: {:mob, sid}}, hit) do
          {true, state} -> Enum.reduce(actions, state, &Shots.mob_effect(&2, sid, nil, &1, hit))
          {false, state} -> state
        end
    end
  end

  @doc """
  Turtle eggs players crushed at `crushes` (`[{cell, odds}]`, `destroyEgg`): one chance
  in `odds` each loses an egg, with the break's sound and event (VMC-043e).
  """
  def crush_eggs(state, crushes) do
    effects =
      for {cell, odds} <- crushes,
          in_region?(state, cell),
          block = Blocks.get(state.blocks, cell),
          Valimc.Data.Blocks.block_id(block) == @turtle_egg,
          {next, pitch} <- [Valimc.Blocks.TurtleEgg.crush(block, odds)],
          effect <- [
            {:sound, cell, "minecraft:entity.turtle.egg_break", 0.7, pitch},
            {:set, cell, next},
            {:level_event, cell, 2001, block}
          ],
          do: effect

    for {:set, cell, next} <- effects do
      event =
        if Valimc.Data.Blocks.block_id(next) == @turtle_egg,
          do: :block_change,
          else: :block_destroy

      GameEvents.emit_at(event, cell)
    end

    Items.apply_tick_effects(state, effects)
  end

  # Effect actions mob `e` gives `target` (`addEffect(effect, mob)`).
  defp mob_gift({e, type, target, actions}, state) do
    me = %{uuid: e.uuid, entity_id: e.entity_id, player: false, type: type, mainhand: nil}
    hit = %{source: nil, amount: 0.0, attacker: me, direct: me, position: {e.x, e.y, e.z}}

    case target do
      {:player, uuid} ->
        send(self(), {:player, uuid, {:splash, actions, hit}})

        # `MobEffect` changes name their giver (an axolotl's help).
        source = %{type: type, position: hit.position}
        Advancements.trigger(uuid, :effects_changed, %{source: source})
        state

      {:mob, uuid} ->
        sid = group_id(state, uuid)
        Enum.reduce(actions, state, &Shots.mob_effect(&2, sid, nil, &1, hit))
    end
  end

  # A warden's boom (`SonicBoom`): its particles a block apart from its chest
  # on, and a hit no armour, shield or block stops that throws its target
  # along, less its knockback resistance.
  defp mob_boom({e, type, target, {fx, fy, fz}, {tx, ty, tz}, blocks}, state) do
    for n <- 1..(blocks - 1)//1 do
      at = {fx + tx * n, fy + ty * n, fz + tz * n}

      packet =
        Valimc.Protocol.Particles.spread("minecraft:sonic_boom", at, {0.0, 0.0, 0.0}, 0.0, 1)

      Valimc.World.publish(route_key(state), {:sound, at, 32.0, packet})
    end

    me = %{uuid: e.uuid, entity_id: e.entity_id, player: false, type: type, mainhand: nil}
    push = {tx * 2.5, ty * 0.5, tz * 2.5}

    hit = %{
      source: Valimc.Living.DamageSource.new(:sonic_boom),
      amount: 10.0,
      attacker: me,
      direct: me,
      position: {e.x, e.y, e.z}
    }

    case target do
      {:player, uuid} ->
        send(self(), {:player, uuid, {:hurt, Map.put(hit, :push, {:resisted, push})}})
        state

      {:mob, uuid} ->
        sid = group_id(state, uuid)

        with {_, _, %{body: %{knockback_resistance: resistance}}} <- group_entry(state, sid),
             {true, state} <- Shots.projectile_hurt(state, %{ref: {:mob, sid}}, hit) do
          left = 1.0 - (resistance || 0.0)
          {px, py, pz} = push
          mob_push({uuid, {px * left, py * left, pz * left}}, state)
        else
          {false, state} -> state
          _ -> state
        end
    end
  end

  # An effect on the survival and adventure players within `radius` of `at`
  # and no ally of the mob, each of whom checks what it already has
  # (`MobEffectUtil.addEffectToPlayersAround`): an elder guardian's Mining
  # Fatigue III, a warden's darkness.
  defp mob_curse({e, type, {x, y, z}, curse, radius}, players) do
    me = %{uuid: e.uuid, entity_id: e.entity_id, player: false, type: type, mainhand: nil}
    hit = %{source: nil, amount: 0.0, attacker: me, direct: me, position: {x, y, z}}

    for %{uuid: uuid, mode: mode, x: px, y: py, z: pz} <- players,
        mode in [:survival, :adventure],
        (px - x) * (px - x) + (py - y) * (py - y) + (pz - z) * (pz - z) < radius * radius,
        not Allies.allied?(e.uuid, uuid) do
      send(self(), {:player, uuid, {:splash, [curse], hit}})
    end
  end

  defp discard_mobs(state, steps) do
    # A creeper or sulfur cube that blew up goes as killed (`explodeCreeper`,
    # `tickFuse`): its effects act.
    removals =
      for %{id: id} <- steps,
          %{body: %{type: type}} = entry when type in @bursting <- [
            state.entities.store.entries[id]
          ],
          r <- removed(id, entry, true),
          do: r

    store =
      Enum.reduce(steps, state.entities.store, fn %{id: id}, store ->
        with %{revision: revision} <- store.entries[id],
             {:ok, next} <- Store.remove(store, store.epoch, id, revision) do
          next
        else
          _ -> store
        end
      end)

    state = publish_item_views(%{state | entities: %{state.entities | store: store}})

    # What they sound like as they go (a copper golem turned to a statue).
    for %{events: events, position: at} <- steps,
        {:sound, name, source, volume, pitch, _seed} <- events,
        do: Shots.projectile_effect(state, nil, {:sound, name, source, at, volume, pitch})

    Enum.reduce(removals, state, fn {at, height, actions}, state ->
      removal_effects(state, at, height, actions)
    end)
  end

  # `CopperGolemStatueBlockEntity.createStatue`: the statue has its golem's
  # name.
  defp name_statue({_cell, _statue, nil}, state), do: state

  defp name_statue({cell, statue, name}, state) do
    named = %{
      ItemStack.new("oxidized_copper_golem_statue")
      | components: %{"minecraft:custom_name" => name}
    }

    if Blocks.get(state.blocks, cell) == statue,
      do: BlockData.put(state, {cell, StatueData.compound(named, statue, cell, false)}),
      else: state
  end

  @doc """
  An iron golem's poppy on a copper golem's bare antenna
  (`OfferFlowerGoal.stop`), which drops whole.
  """
  def flower(uuid, state) do
    with {:ok, {_, id, _}} <- Store.find(state.entities.store, uuid),
         %{native: ref} = entry when ref != nil <- state.entities.store.entries[id],
         nil <- NativeBody.equipment(entry.body)[:saddle] do
      patch = %{
        mob: %{equipment: %{saddle: ItemStack.new("poppy")}, drop_chances: %{saddle: 2.0}}
      }

      {:ok, {_, events, {at, row}}} = Native.mob_section_patch(ref, id, patch)
      put_entities(state, Store.native_change(state.entities.store, id, at, row, events))
    else
      _ -> state
    end
  end

  # A breeding partner's part (VMC-044c2): its hearts or angry particles,
  # its meal before the birth and the time before it may breed again.
  defp partner_change(state, uuid, change) do
    store = state.entities.store

    with {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{native: ref} when ref != nil <- store.entries[id] do
      elem(Merchants.merchant_act(state, ref, id, change), 1)
    else
      _ -> state
    end
  end

  @doc """
  What a dispenser uses on the mobs in the `cell` before it: `stack` on the
  first of the group's, of `type` where given, whose answer (its outcome or
  `:refused`) `taken?` accepts. `{state, answer}`, nil when none takes it.
  One in another section takes nothing that would make it another mob.
  """
  def offered(state, cell, stack, taken?, type \\ nil) do
    request = %{item: stack, infinite: false}

    Enum.find_value(before(state, cell, type), fn {id, key, store, entry} ->
      case native_interaction(entry, id, request) do
        {:ok, next, outcome} ->
          if taken?.(outcome) and (key == state.key or outcome.convert == nil),
            do: {took(state, id, key, store, entry, next, outcome), outcome}

        answer ->
          if taken?.(answer), do: {state, answer}
      end
    end)
  end

  defp took(%{key: key} = state, id, key, _store, entry, next, outcome) do
    %{entity: e, revision: revision} = entry

    state
    |> interacted(id, revision, {e.x, e.y, e.z}, next, outcome)
    |> Leashes.free_knots(outcome.free)
  end

  defp took(state, id, key, store, %{entity: e}, {:native, position, row, events}, outcome) do
    drops = for {stack, {x, y, z}, _} <- outcome.drops, do: {{e.x + x, e.y + y, e.z + z}, stack}
    change = {:native, position, row, events ++ outcome.events}

    state =
      state |> change_group_entry(key, store, id, change) |> Leashes.free_knots(outcome.free)

    if drops == [], do: state, else: sibling_effect(state, key, {:mob_drops, drops})
  end

  # The group's native mobs whose boxes meet a cell, by id.
  defp before(state, {cx, cy, cz}, type) do
    for {key, store} <- near_stores(state),
        type == nil or Store.has_type?(store, type),
        key == state.key or not state.siblings[key].busy,
        {id, %{kind: :mob, native: ref, body: %NativeBody{} = body} = entry} when ref != nil <-
          store.entries,
        type in [nil, body.type],
        {{x0, y0, z0}, {x1, y1, z1}, _} <- [Valimc.Blocks.Redstone.entity_box(entry)],
        x1 > cx and x0 < cx + 1 and y1 > cy and y0 < cy + 1 and z1 > cz and z0 < cz + 1 do
      {id, key, store, entry}
    end
    |> Enum.sort_by(&elem(&1, 0))
  end

  @doc """
  A spawn egg used on a mob of its type (VMC-043f,
  `SpawnEggItem.spawnOffspringFromSpawnEgg`): `{:egg, reply, state}` with
  its baby in the section, or `:pass` where it has none.
  """
  def egg_interaction(state, %{native: ref, body: %{type: type}}, id, %{item: stack} = request) do
    with true <- Valimc.Blocks.Dispensing.spawn_egg?(stack),
         ^type <- Creation.type(stack),
         random = state.ai_random || Valimc.Data.JavaRandom.create(),
         {:ok, record, random} when record != nil <-
           Native.mob_section_egg(ref, id, state.mob_world, random) do
      baby = record |> Creation.baby(stack) |> taught(request.player)
      state = adopt_drops(%{state | ai_random: random}, [baby])
      {:egg, {:ok, %{hand: {:use, 1}, swing: true, others: nil}}, state}
    else
      _ -> :pass
    end
  end

  # `onOffspringSpawnedFromEgg`: a fox trusts who made it.
  defp taught(%{type: "minecraft:fox"} = record, player),
    do: put_in(record.data.trusted, [player])

  defp taught(record, _player), do: record

  def native_interaction(%{native: ref, body: row}, id, request) do
    holder = request[:holder]

    player =
      holder &&
        {request.player, {holder.x, holder.y, holder.z}, holder.id, holder.width, holder.height}

    loot = tool_loot(ref, id, row, request.item)

    ways =
      {request.infinite, request[:sneaking] == true, request[:height] || 0.0,
       request[:hand] == :main}

    case Native.mob_section_interact(ref, id, request.item, player, ways, loot) do
      {:ok,
       {{:done, hand, swing, events, others, drops, convert, free, discard, then}, own,
        {pos, row}}} ->
        {slain, events} = Enum.split_with(events, &(&1 == :slain))

        seeded =
          Enum.map(events, fn
            {kind, sound, source, volume, pitch} ->
              <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
              {kind, sound, source, volume, pitch, seed}

            event ->
              event
          end)

        {:ok, {:native, pos, row, own},
         %{
           hand: hand,
           swing: swing,
           events: seeded,
           others: others,
           drops: drops,
           convert: convert,
           free: free,
           discard: discard,
           # A cookie kills a parrot (VMC-043h).
           slain: slain != [],
           ride: then == :ride,
           open: then == :open
         }}

      {:ok, {outcome, _, _}} when outcome in [:pass, :consume, :refused] ->
        outcome

      {:error, _} ->
        {:error, :missing_item}
    end
  end

  # The table shearing a sheep or mooshroom, or brushing an armadillo
  # (VMC-043k1), rolls, rolled here.
  defp tool_loot(ref, id, %NativeBody{type: type}, %{item_id: item})
       when is_map_key(@tool_loot, {type, item}) do
    table = @tool_loot[{type, item}]

    case gift(ref, id, table) do
      [] -> []
      stacks -> [{table, stacks}]
    end
  end

  defp tool_loot(_ref, _id, _row, _item), do: []

  # What an interaction did: the body (a native mob's
  # `{:native, position, row, events}`) changed in place, or (a conversion)
  # the old entity gone and the new one in its place with the events; its
  # drops launched from it, what it threw as it threw it.
  def interacted(state, id, revision, at, body, %{convert: {:beside, record}} = outcome) do
    state = interacted(state, id, revision, at, body, %{outcome | convert: nil})
    # An allay's double (VMC-043l2).
    adopt_drops(state, [%{record | uuid: :crypto.strong_rand_bytes(16)}])
  end

  def interacted(state, id, revision, {x, y, z} = at, body, outcome) do
    {level, events} = Enum.split_with(outcome.events, &match?({:level_event, _}, &1))
    outcome = %{outcome | events: events}
    cell = {floor(x), floor(y), floor(z)}

    if level != [],
      do: publish_level_events(state, for({:level_event, n} <- level, do: {cell, n, 0}))

    store = state.entities.store
    before = store.entries[id]
    thrower = before.entity.uuid
    # The entity's that takes its place, if one does.
    uuid = :crypto.strong_rand_bytes(16)

    {state, store} =
      if Map.get(outcome, :discard, false) do
        told(state, id, at, outcome.events)
        {:ok, store} = Store.remove(store, store.epoch, id, revision)
        {state, store}
      else
        {state,
         case {outcome.convert, body} do
           {nil, {:native, position, row, events}} ->
             Store.native_change(store, id, position, row, events ++ outcome.events)

           {nil, body} ->
             Store.change_body(store, id, body, outcome.events)

           {new, _} ->
             # A native mob becomes the record its section made.
             record =
               case new do
                 %Body{} -> Store.body_record(new, uuid, at)
                 record -> Map.put(record, :uuid, uuid)
               end

             %{entity: %{uuid: parent}, native: native} = store.entries[id]
             if native, do: Native.mob_section_hand_over(native, id, uuid)

             told(state, id, at, outcome.events)

             with {:ok, store} <- Store.remove(store, store.epoch, id, revision),
                  {:ok, store, {_, new_id, _}} <- Store.create_record(store, state.key, record) do
               Feed.inherit(uuid, parent)
               new = if match?(%Body{}, new), do: new, else: store.entries[new_id].body
               Store.change_body(store, new_id, new, [])
             else
               _ -> store
             end
         end}
      end

    state = publish_item_views(%{state | entities: %{state.entities | store: store}})

    # Who rode a mooshroom rides the cow (VMC-060a).
    state =
      if Map.has_key?(store.uuids, uuid),
        do: remount(state, before, %{uuid: uuid, x: x, y: y, z: z}),
        else: state

    drops =
      for {stack, {dx, dy, dz}, launch} <- outcome.drops do
        [vx, vz] = for _ <- 1..2, do: :rand.uniform_real()
        {ax, ay, az} = {vx * 0.2 - 0.1, 0.2, vz * 0.2 - 0.1}

        velocity =
          case launch do
            nil -> {ax, ay, az}
            {:at, velocity} -> velocity
            {:add, {bx, by, bz}} -> {ax + bx, ay + by, az + bz}
          end

        {{x + dx, y + dy, z + dz}, stack, velocity}
      end

    state = if drops == [], do: state, else: mob_drops(state, drops)
    throws = for {:throw, _, _, _} = thrown <- outcome.drops, do: {thrower, thrown}
    if throws == [], do: state, else: mob_throws(state, throws)
  end

  # The sounds and particles of an entity that goes: told where it was, as
  # nobody tracks what takes its place yet.
  defp told(state, id, {x, y, z} = at, events) do
    for event <- events do
      {from, range} =
        case event do
          {:sound, sound, _, volume, _, _} -> {at, SoundEvents.range(sound, volume)}
          {:particles, _, from, _, _, _, _} -> {from, 32.0}
          _ -> {at, 64.0}
        end

      packet = Body.event_packet(id, event, %{x: x, y: y, z: z})
      Valimc.World.publish(route_key(state), {:sound, from, range, packet})
    end
  end

  defp bred(player, step) do
    Valimc.Player.Statistics.award(player, :animals_bred)

    # The partner's facts no criterion asks for; one that lays or spawns
    # what it carries has no child yet.
    parent = %{type: step.body.type, position: step.position}

    child =
      Enum.find_value(step.effects, fn
        {:offspring, type, _, at} -> %{type: type, position: at, baby: true}
        _ -> nil
      end)

    Advancements.trigger(player, :bred_animals, %{
      parent: parent,
      partner: parent,
      child: child
    })
  end

  # A breeding's child where its parent stood, facing south, and its orb
  # (`new ExperienceOrb`: one orb of the value).
  defp birth({:offspring, type, data, at}) do
    {:ok, body} = Valimc.Entity.Body.new(type)
    [Store.body_record(%{body | data: data}, :crypto.strong_rand_bytes(16), at)]
  end

  defp birth({:orb, value, at}), do: [ExperienceOrbs.single(at, value)]
  defp birth(_effect), do: []

  # Cracks mobs put in blocks this tick (a vindicator breaking a door,
  # VMC-044e3): `{entity_id, cell, stage}`, the breaker named by its entity
  # id as `destroyBlockProgress` has it.
  def mob_cracks(steps, store) do
    for step <- steps,
        {:destroy_progress, cell, stage} <- step.effects,
        do: {store.entries[step.id].entity.entity_id, cell, stage}
  end

  # `destroyBlockProgress`: to players within 32 blocks of the block's
  # corner; a stage past 0..9 clears the cracks, as on the client.
  defp publish_crack(state, {entity, {x, y, z} = cell, stage}) do
    stage = if stage in 0..9, do: stage, else: -1
    packet = Packets.block_destruction(entity, cell, stage)
    Valimc.World.publish(route_key(state), {:sound, {x, y, z}, 32, packet})
  end

  # An edit of a silent mob: what it breaks is seen and not heard
  # (`LevelEvent.playParticlesAndSoundDestroyBlock`).
  defp hushed(state, %{body: body}, {:edit, cell, _, _, broken} = edit) when broken != nil do
    if Body.silent?(body) do
      publish_level_events(state, [{cell, 2014, broken}])
      put_elem(edit, 4, nil)
    else
      edit
    end
  end

  defp hushed(_state, _entry, edit), do: edit

  # What a mob ate as a block-rule edit of the state it reads now: a sheep's
  # grass turns to dirt (`EatBlockGoal`, after grass's break event), the
  # plant it stands in breaks without drops, a raided carrot loses a stage
  # (its youngest goes, quietly).
  defp mob_edit(view, {:eat_block, cell, :dirt}) do
    case Valimc.World.View.block(view, cell) do
      nil -> nil
      from -> {:edit, cell, from, @dirt, @grass_block}
    end
  end

  defp mob_edit(view, {:eat_block, cell, :destroy}) do
    case Valimc.World.View.block(view, cell) do
      nil -> nil
      from -> {:edit, cell, from, nil, nil}
    end
  end

  defp mob_edit(view, {:raid_carrot, cell}) do
    with from when from != nil <- Valimc.World.View.block(view, cell),
         @carrots <- Valimc.Data.Blocks.block_id(from),
         {"age", age} <- List.keyfind(Valimc.Data.Blocks.properties(from), "age", 0) do
      case String.to_integer(age) do
        0 ->
          {:edit, cell, from, Valimc.Data.Blocks.default_state("air"), nil}

        n ->
          {:edit, cell, from, Valimc.Data.Blocks.state("carrots", %{"age" => "#{n - 1}"}), from}
      end
    else
      _ -> nil
    end
  end

  # What a bee's nectar grew, or the level a farmer's composter came to
  # (`setBlockAndUpdate`, VMC-043j1, VMC-043n2).
  defp mob_edit(view, {:grow, cell, from, to}) do
    if Valimc.World.View.block(view, cell) == from, do: {:edit, cell, from, to, nil, [:updates]}
  end

  # A crop a farmer's bone meal grew: no neighbour hears it (`growCrops`). It
  # may be another farmer's of this tick, so the rules alone check `from`.
  defp mob_edit(_view, {:ripen, cell, from, to}), do: {:edit, cell, from, to, nil}

  # A turtle's eggs on the sand (`setBlockAndUpdate`, VMC-043e) where the air
  # still is.
  defp mob_edit(view, {:lay_eggs, cell, n}) do
    with from when from != nil <- Valimc.World.View.block(view, cell),
         true <- Valimc.Data.BlockFacts.air?(from) do
      {:edit, cell, from, Valimc.Data.Blocks.state("turtle_egg", %{"eggs" => "#{n}"}), nil,
       [:updates]}
    else
      _ -> nil
    end
  end

  # A frog's spawn on the water (VMC-043k3) or a snow golem's snow (VMC-043m1)
  # where the air still is.
  defp mob_edit(view, {:place_block, cell, placed}) do
    with from when from != nil <- Valimc.World.View.block(view, cell),
         true <- Valimc.Data.BlockFacts.air?(from) do
      {:edit, cell, from, placed, nil, [:updates]}
    else
      _ -> nil
    end
  end

  # A copper golem's statue in the air it stood in (VMC-043m2).
  defp mob_edit(view, {:statue, cell, statue}), do: mob_edit(view, {:place_block, cell, statue})

  # An enderman takes a block (`removeBlock`): its fluid, neighbours updated.
  defp mob_edit(view, {:take_block, cell, taken}) do
    case Valimc.World.View.block(view, cell) do
      ^taken -> {:edit, cell, taken, Valimc.Data.BlockFacts.fluid_remains(taken), nil, [:updates]}
      _ -> nil
    end
  end

  # A turtle egg a mob cracked (`decreaseEggs`, VMC-043b2): one egg fewer
  # (its break event), the last breaking the block.
  defp mob_edit(view, {:crack_egg, cell, state}) do
    if Valimc.World.View.block(view, cell) == state do
      to = cracked(state)

      options =
        if Valimc.Data.Blocks.block_id(to) == Valimc.Data.Blocks.block_id(state),
          do: [],
          else: [:updates]

      {:edit, cell, state, to, state, options}
    end
  end

  # Redstone ore a mob stands on lights up (VMC-005e).
  defp mob_edit(view, {:light_ore, cell, state}) do
    lit = Valimc.Blocks.RedstoneOre.lights(state)

    if lit != nil and Valimc.World.View.block(view, cell) == state,
      do: {:edit, cell, state, lit, nil, [:updates]}
  end

  defp mob_edit(view, {:dragon_break, cell, expected}) do
    case Valimc.World.View.block(view, cell) do
      ^expected ->
        {:edit, cell, expected, Valimc.Data.BlockFacts.fluid_remains(expected), nil, [:updates]}

      _ ->
        nil
    end
  end

  # A ravager breaks leaves it walked into (`destroyBlock` with drops,
  # VMC-044d5): their break event, drops and the fluid they held.
  defp mob_edit(view, {:destroy_block, cell, state}) do
    if Valimc.World.View.block(view, cell) == state,
      do: {:edit, cell, state, nil, nil, [:drops]}
  end

  # A zombie stamps out turtle eggs (`removeBlock`, VMC-043b2).
  defp mob_edit(view, {:remove_block, cell}) do
    case Valimc.World.View.block(view, cell) do
      nil -> nil
      from -> {:edit, cell, from, Valimc.Data.BlockFacts.fluid_remains(from), nil, [:updates]}
    end
  end

  # A silverfish slips into stone: it becomes infested (`setBlockAndUpdate`).
  defp mob_edit(view, {:infest, cell, infested}) do
    from = Valimc.World.View.block(view, cell)

    if from != nil and infested_of(from) != nil,
      do: {:edit, cell, from, infested, nil, [:updates]}
  end

  # A woken infested block breaks (`destroyBlock`, its break event first)
  # while mobs may grief, else turns back to its stone.
  defp mob_edit(view, {:wake_infested, cell, state, griefing}) do
    if Valimc.World.View.block(view, cell) == state do
      if griefing,
        do: {:edit, cell, state, Valimc.Data.BlockFacts.fluid_remains(state), state, [:updates]},
        else: {:edit, cell, state, host_of(state), nil, [:updates]}
    end
  end

  defp mob_edit(_view, _effect), do: nil

  # A fox picks berries: it took a bush's own itself, and glow berries come
  # off as by any hand.
  defp pick_berries(state, block, cell) do
    case block && Valimc.Blocks.Harvest.of(block, nil) do
      {:ok, %{table: "minecraft:harvest/cave_vine"} = harvest} ->
        case Uses.harvest(state, cell, block, harvest, nil) do
          {:ok, state} -> state
          _ -> state
        end

      {:ok, _} ->
        elem(Rules.rule_run(state, %{actions: [{:harvest, cell}]}), 0)

      _ ->
        state
    end
  end

  # A turtle egg block after one egg cracks (`TurtleEggBlock.decreaseEggs`):
  # one egg fewer, or the block's fluid for the last.
  defp cracked(state) do
    properties = Map.new(Valimc.Data.Blocks.properties(state))

    case Integer.parse(Map.get(properties, "eggs", "1")) do
      {n, ""} when n > 1 ->
        Valimc.Data.Blocks.state("turtle_egg", %{properties | "eggs" => Integer.to_string(n - 1)})

      _ ->
        Valimc.Data.BlockFacts.fluid_remains(state)
    end
  end

  # `infestedStateByHost`: the infested form of a host state (nil for none),
  # and back (`hostStateByInfested`), with the same properties.
  defp infested_of(state) do
    case Valimc.Data.Blocks.id(
           "infested_" <> Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state))
         ) do
      nil -> nil
      block -> carry(state, block)
    end
  end

  defp host_of(state) do
    "infested_" <> host = Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state))
    carry(state, Valimc.Data.Blocks.id(host))
  end

  defp carry(state, block),
    do:
      Valimc.Data.Blocks.state(
        Valimc.Data.Blocks.name(block),
        Map.new(Valimc.Data.Blocks.properties(state))
      )

  # Endermen's blocks put down in one run; each that was not set returns to
  # its enderman, still in this section and carrying nothing.
  defp carried_placed(state, placed) do
    {state, outcome} = Rules.rule_run(state, %{actions: Enum.map(placed, &elem(&1, 2))})
    results = if outcome, do: outcome.results, else: Enum.map(placed, fn _ -> 0 end)

    Enum.zip(placed, results)
    |> Enum.reduce(state, fn
      {{id, carried, _}, 0}, state ->
        store = state.entities.store

        case store.entries[id] do
          %{kind: :mob, body: %Body{data: %{carried: nil} = data} = body} ->
            put_entities(
              state,
              Store.change_body(store, id, %{body | data: %{data | carried: carried}})
            )

          %{kind: :mob, native: ref, body: %NativeBody{data: %{carried: nil}}} when ref != nil ->
            put_entities(state, native_data(store, ref, id, :carried, carried))

          _ ->
            state
        end

      {{id, carried, {:edit, cell, _, _, _, _}}, _}, state ->
        GameEvents.emit_at(:block_place, cell, by(state, id), carried)
        state
    end)
  end

  defp by(state, id) do
    case state.entities.store.entries[id] do
      nil -> nil
      entry -> fn -> GameEvents.source(entry) end
    end
  end

  # `Mob.pickUpItem`'s `take`: `count` of item `uuid` leaves it for mob `id`
  # (the take animation goes to its viewers), the item gone when empty. The
  # mob is as `entry` had it: it may have left the section this very tick.
  defp mob_pickup({id, uuid, count}, entry, state) do
    store = state.entities.store

    with {:ok, {epoch, item, revision}} <- Store.find(store, uuid),
         %{kind: :item, stack: stack, motion: motion} <- store.entries[item],
         remainder = if(stack.count > count, do: %{stack | count: stack.count - count}),
         thrower = Map.get(motion, :thrower),
         mob = Events.mob(entry, state.dimension),
         {:ok, store} <- take(store, epoch, item, revision, remainder) do
      Advancements.trigger(thrower, :thrown_item_picked_up_by_entity, %{item: stack, entity: mob})
      Valimc.World.publish(route_key(state), {:item_pickup, epoch, item, id, count})
      publish_item_views(%{state | entities: %{state.entities | store: store}})
    else
      _ -> state
    end
  end

  # `dropFromGiftLootTable(table)` of mob `id` of section `ref`.
  defp gift(ref, id, table) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    properties = Native.mob_section_properties(ref, id)

    case Valimc.Blocks.Loot.entity_drops(table, seed, {0.0, 0.0, 0.0}, %{properties: properties}) do
      {:ok, stacks} -> stacks
      _ -> []
    end
  end

  # `dropFromGiftLootTable(CHICKEN_LAY)`: the egg of the hen's variant.
  defp laid(ref, id) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    properties = Native.mob_section_properties(ref, id)

    case Valimc.Blocks.Loot.entity_drops(
           "minecraft:gameplay/chicken_lay",
           seed,
           {0.0, 0.0, 0.0},
           %{type: "minecraft:chicken", properties: properties}
         ) do
      {:ok, stacks} -> stacks
      _ -> []
    end
  end

  # `RingBell` (VMC-044e6): `BellBlock.attemptToRing` with the bell's
  # facing, a bell of this region's.
  defp villager_rings(pos, state) do
    block = if in_region?(state, pos), do: read_block(state, pos)

    if Valimc.Blocks.Bell.bell?(block),
      do:
        elem(
          Rules.rule_run(state, %{actions: [{:ring, pos, Valimc.Blocks.Bell.facing(block)}]}),
          0
        ),
      else: state
  end

  # Mobs another summoned (`{:spawn, type, opts}`).
  defp mob_companions(state, companions) do
    records =
      for {position, type, opts} <- companions,
          {:ok, body} <- [Body.spawned(type, Map.get(opts, :reason))] do
        body = companion(body, opts)
        Store.body_record(body, :crypto.strong_rand_bytes(16), position)
      end

    adopt_drops(state, records)
  end

  # `BehaviorUtils.throwItem`: each item from where and as fast as the mob
  # threw it, picked up after the default delay; its thrower is the mob
  # (`setThrower`), by its id or uuid.
  # A native piglin's barter (VMC-081d): the bartering table rolled with its
  # seed, each item thrown from its hand at its velocity.
  defp barter({:barter, seed, from, velocity}) do
    {:ok, items} = Valimc.Blocks.Loot.barter(seed)
    for stack <- items, do: {:throw, stack, from, velocity}
  end

  defp barter(effect), do: [effect]

  # A new item's own motion (`ItemEntity`).
  defp scattered,
    do: {:rand.uniform() * 0.2 - 0.1, 0.2, :rand.uniform() * 0.2 - 0.1}

  defp mob_throws(state, throws) do
    records =
      for {thrower, thrown} <- throws do
        # A dolphin's toss waits 40 ticks (VMC-043e).
        {stack, {x, y, z}, velocity, delay} =
          case thrown do
            {:throw, stack, at, velocity} -> {stack, at, velocity, 10}
            {:throw, stack, at, velocity, delay} -> {stack, at, velocity, delay}
          end

        %{
          uuid: :crypto.strong_rand_bytes(16),
          x: x,
          y: y,
          z: z,
          stack: stack,
          motion: %Valimc.Entity.ItemMotionState{
            velocity: velocity,
            pickup_delay: delay,
            thrower: thrower_uuid(state, thrower)
          }
        }
      end

    adopt_drops(state, records)
  end

  defp thrower_uuid(_state, uuid) when is_binary(uuid), do: uuid

  defp thrower_uuid(state, id) do
    with %{entity: e} <- state.entities.store.entries[id], do: e.uuid
  end

  # A mob another summoned (a villagers' iron golem, VMC-044a2): its
  # `finalizeSpawn` was drawn when it was made.
  defp companion(body, %{summoned: true} = opts) do
    mob = body.mob
    follow = "minecraft:follow_range"
    entry = %{base: nil, modifiers: [{"minecraft:random_spawn_bonus", opts.follow_bonus, 1}]}

    %{
      body
      | yaw: opts.yaw,
        head_yaw: opts.yaw,
        mob: %{
          mob
          | left_handed: opts.left_handed,
            attributes: Map.put(mob.attributes, follow, entry)
        }
    }
  end

  # A mob made whole by a step: a spawn's where the mob stands, a summon's
  # where it was summoned.
  defp made_mob(step, {:spawn_body, body, uuid}, _store), do: {step.position, body, uuid}

  defp made_mob(step, {:summon, %{x: x, y: y, z: z} = body, uuid}, store) do
    with %{entity: e} <- store.entries[step.id], do: Feed.inherit(uuid, e.uuid)
    {{x, y, z}, body, uuid}
  end

  # A skeleton trap's lightning, which only shows (VMC-046c4).
  defp made_mob(_step, {:bolt, at}, _store) do
    bolt = Valimc.World.Lightning.record(at, true)
    {at, bolt, bolt.uuid}
  end

  defp made_mob(_step, _effect, _store), do: nil

  # `Mob.convertTo`: the converted mob takes the old one's place (a new
  # entity, as vanilla's), the old one is discarded.
  defp mob_conversions(state, conversions) do
    {store, made} =
      Enum.reduce(conversions, {state.entities.store, []}, fn {id, to}, {store, made} ->
        uuid = :crypto.strong_rand_bytes(16)

        with %{kind: :mob, entity: e, revision: revision} = entry <- store.entries[id],
             at = {e.x, e.y, e.z},
             near = Valimc.World.NearDifficulty.in_section(state, at),
             special = Valimc.Living.LocalDifficulty.special(near),
             {:ok, record} <- converted(entry, id, uuid, to, special, at),
             {:ok, next} <- Store.remove(store, store.epoch, id, revision) do
          Feed.inherit(uuid, e.uuid)
          {next, [{entry, record} | made]}
        else
          _ -> {store, made}
        end
      end)

    made = Enum.reverse(made)
    state = publish_item_views(%{state | entities: %{state.entities | store: store}})
    state = adopt_drops(state, Enum.map(made, &elem(&1, 1)))
    Enum.reduce(made, state, fn {entry, record}, state -> remount(state, entry, record) end)
  end

  @doc "A family field of a native mob set by its section (VMC-081d): its store after."
  def native_data(store, ref, id, key, value) do
    case Native.mob_section_data(ref, id, key, value) do
      {:ok, {_, events, {position, row}}} -> Store.native_change(store, id, position, row, events)
      _ -> store
    end
  end

  # A dead (or exploded, `killed`) native mob's removal effects:
  # `[{position, height, actions}]`.
  def removed(id, entry, killed \\ false)

  def removed(id, %{native: ref, body: %NativeBody{alive: alive} = body}, killed)
      when ref != nil and (killed or not alive) do
    case Native.mob_section_removed(ref, id, Valimc.World.GameRules.get(:mob_griefing)) do
      {_, _, []} -> []
      {at, height, actions} -> [{at, height, Enum.map(actions, &quiet(&1, body))}]
      _ -> []
    end
  end

  def removed(_id, _entry, _killed), do: []

  defp quiet({:wind_burst, strength} = burst, body),
    do: if(Body.silent?(body), do: {:quiet_burst, strength}, else: burst)

  defp quiet(action, _body), do: action

  # What a living entity's effects do as it goes (VMC-037p,
  # `MobEffect.onMobRemoved`): Wind Charged's burst at the middle of its box,
  # Weaving's cobwebs, Oozing's slimes.
  def removal_effects(state, {x, y, z} = at, height, actions) do
    Enum.reduce(actions, state, fn
      {burst, strength}, state when burst in [:wind_burst, :quiet_burst] ->
        silent = burst == :quiet_burst
        middle = y + Valimc.Data.Float32.round(height / 2.0)
        Shots.explode(state, %{Explosion.wind({x, middle, z}, strength) | silent: silent})

      {:cobwebs, count, cells}, state ->
        weave(state, count, cells)

      {:slimes, count}, state ->
        ooze(state, at, height, count)
    end)
  end

  # `WeavingMobEffect.spawnCobwebsRandomlyAround`: the first `count` distinct
  # cells that can be replaced over a sturdy floor take cobwebs (with their
  # particles, level event 3018).
  defp weave(state, count, cells) do
    view = Valimc.World.View.new()
    cobweb = Valimc.Data.Blocks.default_state("cobweb")

    chosen =
      cells
      |> Enum.uniq()
      |> Enum.reduce_while([], fn {x, y, z} = cell, chosen ->
        from = Valimc.World.View.block(view, cell)
        below = Valimc.World.View.block(view, {x, y - 1, z})

        chosen =
          if from != nil and below != nil and Valimc.Blocks.PortalBlocks.replaceable?(from) and
               Valimc.Blocks.PortalBlocks.sturdy_up?(below),
             do: [{cell, from} | chosen],
             else: chosen

        if length(chosen) >= count, do: {:halt, chosen}, else: {:cont, chosen}
      end)
      |> Enum.reverse()

    if chosen == [] do
      state
    else
      actions = for {cell, from} <- chosen, do: {:edit, cell, from, cobweb, nil, [:updates]}
      {state, _} = Rules.rule_run(state, %{actions: actions})
      publish_level_events(state, for({cell, _} <- chosen, do: {cell, 3018, 0}))
      state
    end
  end

  # `OozingMobEffect`: size-2 slimes half a block up, as many as asked while
  # the slimes within two blocks of its box stay under `max_entity_cramming`.
  defp ooze(state, {x, y, z}, height, count) do
    cramming = Valimc.World.GameRules.get(:max_entity_cramming)

    count =
      if cramming < 1 do
        count
      else
        box = {x - 2.3, y - 2.0, z - 2.3, x + 2.3, y + height + 2.0, z + 2.3}

        nearby =
          for {_, %{kind: :mob, body: %{type: "minecraft:slime"}} = entry} <- near_entries(state),
              Explosion.box_hit?(entry, box),
              do: 1

        min(count, max(0, cramming - min(length(nearby), cramming)))
      end

    Enum.reduce(List.duplicate(nil, count), state, fn _, state ->
      yaw = :rand.uniform() * 360.0
      {:ok, record} = Native.mob_section_fresh_sized("minecraft:slime", 2, yaw)
      {:ok, body} = Body.restore(record)
      create_body(state, Store.body_record(body, :crypto.strong_rand_bytes(16), {x, y + 0.5, z}))
    end)
  end

  # What a frog's bite killed is gone at once (`remove(KILLED)`), its drops
  # left; what lived through it stays.
  defp mob_swallows(state, uuid) do
    state = Valimc.World.Section.drop_deaths(state)
    {:ok, {_, id, _}} = Store.find(state.entities.store, uuid)

    if Body.alive?(state.entities.store.entries[id].body),
      do: state,
      else: mob_discards(state, [id])
  end

  # Mobs that left the world without dying (`discard`): a creeper that
  # exploded.
  defp mob_discards(state, ids) do
    store =
      Enum.reduce(ids, state.entities.store, fn id, store ->
        with %{revision: revision} <- store.entries[id],
             {:ok, next} <- Store.remove(store, store.epoch, id, revision) do
          next
        else
          _ -> store
        end
      end)

    publish_item_views(%{state | entities: %{state.entities | store: store}})
  end

  # `setChickenJockey`: a chicken a baby zombie chose to ride.
  defp chicken_jockey(uuid, state) do
    store = state.entities.store

    with {:ok, {_, id, _}} <- Store.find(store, uuid),
         %{kind: :mob, native: ref} when ref != nil <- store.entries[id] do
      put_entities(state, native_data(store, ref, id, :jockey, true))
    else
      _ -> state
    end
  end

  # At most one structure query per section runs under the existing bounded
  # workers and generation pool. Busy requests are re-emitted by their live goal;
  # no separate queue accumulates while a worker is occupied.
  defp start_mob_locate(state, steps) do
    request =
      for step <- steps, {:locate, uuid, token, query} <- step.effects, do: {uuid, token, query}

    if Jobs.running?(state.jobs, :mob_locate) or request == [] do
      state
    else
      {uuid, token, query} = hd(request)
      dimension = state.dimension

      work = fn ->
        members = Valimc.Blocks.Loot.structure_tag(query.tag)

        case Valimc.Worldgen.Locate.nearest(dimension, members, query.position, query.radius) do
          {:ok, {x, y, z, _id}} -> {:ok, {x, y, z}}
          result -> result
        end
      end

      case start_job(state, :mob_locate, work,
             supervisor: Valimc.TransferWorkers,
             deadline: 60_000,
             data: %{uuid: uuid, request: token}
           ) do
        {:ok, state} -> state
        {:error, _} -> state
      end
    end
  end

  # What a section's native tick reads beside its group's world (VMC-081d):
  # the items its mobs sense, the knots where the group holds any, whether
  # goals run (tests turn them off per scope), the players' anger events,
  # the dragon's arena and an answered structure query.
  def native_extra(state, units, sensed, chests) do
    # Its mobs (the turns the call takes) choose its scheduler.
    extra = %{units: units}
    extra = if sensed == [], do: extra, else: Map.put(extra, :items, sensed)
    extra = if chests == [], do: extra, else: Map.put(extra, :chests, chests)

    extra =
      if Leashes.group_knots?(state),
        do: Map.put(extra, :knots, Enum.to_list(Leashes.knots(state))),
        else: extra

    extra =
      if Application.get_env(:valimc, :mob_goals) != nil,
        do: Map.put(extra, :goals, Valimc.config(:mob_goals, state.key) != false),
        else: extra

    extra = if state.mob_events != [], do: Map.put(extra, :events, state.mob_events), else: extra

    extra =
      if Store.has_type?(state.entities.store, "minecraft:ender_dragon"),
        do: Map.put(extra, :dragon, Arena.native_dragon(state)),
        else: extra

    # How full the hives of the group are, for bees (VMC-043j2).
    extra =
      if Store.has_type?(state.entities.store, "minecraft:bee"),
        do: Map.put(extra, :hives, Hives.counts(state)),
        else: extra

    extra =
      case Boats.solids(state) do
        [] -> extra
        solids -> extra |> Map.put(:solids, solids) |> BoatLeads.native_extra(state)
      end

    extra =
      case Carts.boxes(state) do
        [] -> extra
        carts -> Map.put(extra, :carts, carts)
      end

    # A plan runs on the entities of a busy sibling: they hold still.
    extra =
      case busy_siblings(state) do
        [] -> extra
        busy -> Map.put(extra, :still, busy)
      end

    case state.mob_located do
      {{uuid, token}, {:ok, {x, y, z}}} -> Map.put(extra, :located, [{uuid, token, {x, y, z}}])
      {{uuid, token}, _} -> Map.put(extra, :located, [{uuid, token, nil}])
      _ -> extra
    end
  end

  defp heard_extra(extra, []), do: extra
  defp heard_extra(extra, heard), do: Map.put(extra, :vibrations, heard)

  # What mobs' AI senses of the section's items, packed
  # (`mob_section_level::compact_item`): `{uuid, x, y, z, item, count,
  # pickup_delay, in_water, components}`, components nil when empty.
  # Built again only when a simulated chunk holds an awake item or the
  # spatial index counted a change of one (added or gone, moved, its stack
  # changed): a resting item's place, stack, pickup delay and water flag
  # stay, and an item outside the simulated chunks neither moves nor ages
  # (VMC-081l).
  defp sensed_items(state) do
    store = state.entities.store
    stamp = {store.epoch, store.spatial.items}

    with {^stamp, items} <- state.entities.sensed,
         [] <- Valimc.Entity.Spatial.awake(store.spatial, state.tickets.simulated) do
      {items, state}
    else
      _ ->
        items =
          for {_, ids} <- Valimc.Entity.Spatial.of_kind(store.spatial, :item),
              id <- ids,
              %{kind: :item, entity: e, stack: stack} = entry <- [store.entries[id]] do
            motion = Map.get(entry, :motion)

            {e.uuid, e.x * 1.0, e.y * 1.0, e.z * 1.0, stack.item_id, stack.count,
             if(motion, do: motion.pickup_delay, else: 0), motion != nil and motion.in_water,
             if(stack.components == %{}, do: nil, else: stack.components)}
          end

        {items, %{state | entities: %{state.entities | sensed: {stamp, items}}}}
    end
  end

  # Mobs whose steps left the section and did not go (a handoff that could
  # not start yet) take back their state from before the tick; those an
  # outgoing handoff carries wait for it.
  defp settle_native(%{entities: %{store: %{native: nil}}} = state, _steps), do: state

  defp settle_native(state, steps) do
    if Enum.any?(steps, &Map.get(&1, :outside, false)) do
      :ok = Native.mob_section_settle(state.entities.store.native.ref, state.native_departing)
    end

    state
  end

  # `MOB_INTERACTABLE_DOORS`.
  # `startSleeping` and `stopSleeping` set a bed's `occupied` (its foot
  # follows its head), `DoorBlock.setOpen` a wooden door's `open` through the
  # rules (its other half, its sound); each where it still is what the mob saw.
  defp mob_blocks(state, steps) do
    beds = for step <- steps, {:bed, cell, occupied} <- step.effects, do: {cell, occupied}
    doors = for step <- steps, {:door, cell, open} <- step.effects, do: {cell, open}
    state = Enum.reduce(beds, state, &bed_occupied/2)

    uses =
      for {cell, open} <- Enum.uniq(doors),
          block = local_or_sibling_block(state, cell),
          block != nil and MapSet.member?(mob_doors(), Valimc.Data.Blocks.block_id(block)) and
            List.keyfind(Valimc.Data.Blocks.properties(block), "open", 0) !=
              {"open", to_string(open)},
          do: {:use, cell, 2, true}

    if uses == [], do: state, else: elem(Rules.rule_run(state, %{actions: uses}), 0)
  end

  defp bed_occupied({head, occupied}, state) do
    with bed when is_integer(bed) <- local_or_sibling_block(state, head),
         true <- Valimc.Data.Blocks.class(bed) == "BedBlock" do
      foot = Valimc.Player.Sleep.behind(head, Valimc.Player.Sleep.facing(bed))

      cells =
        for {cell, block} <- [{head, bed}, {foot, local_or_sibling_block(state, foot)}],
            is_integer(block) and Valimc.Data.Blocks.class(block) == "BedBlock",
            do: {cell, Valimc.Player.Sleep.occupied(block, occupied)}

      Enum.reduce(Enum.group_by(cells, &route_of(state, elem(&1, 0))), state, fn
        {key, changes}, state ->
          part = %{changes: changes, destroyed: [], ticks: [], fluid_ticks: [], events: []}

          if key == state.key,
            do: Rules.apply_rules(state, part),
            else: %{state | sibling_effects: state.sibling_effects ++ [{key, {:rules, part}}]}
      end)
    else
      _ -> state
    end
  end

  # A cell of this section or a sibling's (nil where the group holds none).
  def local_or_sibling_block(state, cell) do
    key = route_of(state, cell)

    cond do
      key == state.key -> Blocks.get(state.blocks, cell)
      sibling = state.siblings[key] -> Blocks.get(sibling.blocks, cell)
      true -> nil
    end
  end

  # The live mob phase already moved its local targets. Other stores and
  # hosted players receive the same external effect through the group.
  defp push_lid(state, {area, delta, local} = push) do
    effects =
      for({key, _} <- state.siblings, key != state.key, do: {key, {:shulker_push, push}}) ++
        [{:players, {:shulker_push, state.dimension, area, delta}}]

    Items.displace_own(
      %{state | sibling_effects: state.sibling_effects ++ effects},
      {area, delta, local}
    )
  end
end
