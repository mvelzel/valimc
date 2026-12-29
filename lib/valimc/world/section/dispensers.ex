defmodule Valimc.World.Section.Dispensers do
  @moduledoc """
  What droppers and dispensers do with an item (VMC-049a, VMC-110f): the behaviours its
  list names (`Valimc.Blocks.Dispensing`), tried in order in a section (`DispenseBehavior.dispense`).

  A behaviour answers with

    * `{:next, state}`: it did nothing, and the next one may try;
    * `{:done, state}`: it did its work, which the dispenser shows by a click and smoke;
    * `{:done, state, sound}`: the same with a sound of its own, played by `sound.()`;
    * `{:stop, state}`: nothing else may try either, which is a failure like none left;
    * `{:silent, state}`: the end of it, without a sound or smoke.
  """
  import Bitwise, only: [<<<: 2]
  use Valimc.Data.Tags
  import Valimc.World.Section
  alias Valimc.Native
  alias Valimc.Blocks.{Beehive, BlockData, Dispensing, HandUse, Placement, Redstone, Transformers}
  alias Valimc.Data.{AiFacts, BlockFacts, Blocks, FloatProvider, Grid}
  alias Valimc.Entity.{Boat, Cart, Creation, ItemDrop, NativeBody, Projectile, Store}
  alias Valimc.Living.Durability
  alias Valimc.Physics.{CollisionContext, Kernel}
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.{BlockRules, Explosion, GameEvents, Sounds}

  alias Valimc.World.Section.{
    Cargo,
    Composters,
    Cubes,
    Hives,
    Leashes,
    Machines,
    Mobs,
    Rules,
    Saddlebags,
    Shots,
    Stands
  }

  @boxes Map.new(Blocks.classes()["ShulkerBoxBlock"], fn id ->
           {Valimc.Protocol.ItemTypes.id(Blocks.name(id)), true}
         end)
  @clicked 1000
  @failed 1001
  @smoke 2000
  # What a shot without a sound of its own makes (`ShootProjectileDispenseBehavior`).
  @launch {"minecraft:block.dispenser.launch", 1.0, 1.2}

  @carved_pumpkin Blocks.default_state("carved_pumpkin")
  # A wither skeleton skull by the step it is dispensed along, facing that way
  # (`RotationSegment.convertToSegment`).
  @skulls Map.new(
            %{{0, -1, 0} => 0, {0, 1, 0} => 0, {0, 0, 1} => 0}
            |> Map.merge(%{{-1, 0, 0} => 4, {0, 0, -1} => 8, {1, 0, 0} => 12}),
            fn {step, rotation} ->
              {step, Blocks.state("wither_skeleton_skull", %{"rotation" => "#{rotation}"})}
            end
          )
  @shears Valimc.Protocol.ItemTypes.id("shears")
  @brush Valimc.Protocol.ItemTypes.id("brush")

  # A dispenser asks `#beehives`, a hand only the block.
  tagged(hives(tags), do: ids(tags, "block", "beehives"))

  @doc "One item out of the dropper or dispenser `block` at `position`, from a random slot."
  def fire(state, position, block) do
    kind = Valimc.Blocks.Machine.kind(block)

    case state.containers.entries[position] do
      %{kind: ^kind, slots: slots} when kind in [:dropper, :dispenser] ->
        case Dispensing.random_slot(slots, &(:rand.uniform(&1) - 1)) do
          nil ->
            GameEvents.emit_at(:block_activate, position, nil, block)
            Machines.level_events(state, [{position, @failed, 0}])

          slot ->
            stack = elem(slots, slot)
            step = Valimc.Blocks.Machine.facing(block)

            behaviours =
              if kind == :dropper, do: Dispensing.dropped(), else: Dispensing.behaviours(stack)

            dispense(state, behaviours, %{
              position: position,
              slot: slot,
              stack: stack,
              step: step,
              front: ahead(position, step)
            })
        end

      _ ->
        state
    end
  end

  defp dispense(state, [], source), do: failed(state, source)

  defp dispense(state, [behaviour | rest], source) do
    case behave(behaviour, state, source) do
      {:next, state} ->
        dispense(state, rest, source)

      {:done, state} ->
        shown(state, source, [{source.position, @clicked, 0}])

      {:done, state, sound} ->
        sound.()
        shown(state, source, [])

      {:stop, state} ->
        failed(state, source)

      {:silent, state} ->
        state
    end
  end

  defp failed(state, source), do: shown(state, source, [{source.position, @failed, 0}])

  # The smoke out of its front (`playAnimation`), then `events`.
  defp shown(state, %{position: position, step: step}, events),
    do: Machines.level_events(state, [{position, @smoke, Dispensing.face(step)} | events])

  # ## The behaviours

  # Into the container in front (a sibling section's too), one at a time; a full one
  # keeps the item from dropping.
  defp behave(:insert_into_container, state, %{front: target} = source) do
    one = %{source.stack | count: 1}

    case Machines.container_ahead(state, target) do
      nil ->
        case Cargo.at(state, target) do
          {nil, state} -> {:next, state}
          {cargo, state} -> {:silent, insert_aboard(state, source, cargo, one)}
        end

      # What a composter does not take stays (VMC-043n2).
      {:composter, block} ->
        case Composters.insert(state, target, block, one, side(source)) do
          {:ok, state} -> {:silent, spent(state, source)}
          :full -> {:silent, state}
        end

      {:own, entry, block} ->
        case Valimc.Blocks.ItemTransfer.add(entry, one, side(source), block) do
          {next, nil, woke} ->
            next =
              if woke and match?(%{kind: :hopper}, next),
                do: Valimc.Blocks.ItemTransfer.woken_cooldown(next, false),
                else: next

            entries =
              state.containers.entries |> Map.put(target, next) |> without_one(source)

            {:silent, Machines.commit_entries(state, entries)}

          _ ->
            {:silent, state}
        end

      {kind, key, entry, block} when kind in [:sibling, :joined] ->
        case Valimc.Blocks.ItemTransfer.add(entry, one, side(source), block) do
          {_next, nil, _} ->
            state = spent(state, source)
            effect = {key, {:hopper_inserts, [{target, one, side(source), nil}]}}
            {:silent, %{state | sibling_effects: state.sibling_effects ++ [effect]}}

          _ ->
            {:silent, state}
        end
    end
  end

  defp behave(:drop_item, state, source),
    do: {:done, state |> spent(source) |> spawned(source, %{source.stack | count: 1})}

  defp behave({:shoot_projectile, config}, state, %{stack: stack} = source) do
    if body = projectile(stack) do
      at = Dispensing.launch(source.position, source.step, config)
      body = launched(body, source.step, config)
      record = Store.body_record(body, :crypto.strong_rand_bytes(16), at)
      {sound, volume, pitch} = config.sound || @launch

      heard = fn ->
        volume = FloatProvider.sample(volume)
        Sounds.play_at(face(source), sound, :block, volume, FloatProvider.sample(pitch))
      end

      {:done, state |> spent(source) |> Machines.adopt([record]), heard}
    else
      {:next, state}
    end
  end

  # A sulfur cube in front swallows it (VMC-043m6).
  defp behave(:equip_sulfur_cube, state, %{stack: stack} = source) do
    with true <- Dispensing.swallowed?(stack),
         %{} = state <- Cubes.feed(state, source.front, stack) do
      {:done, spent(state, source)}
    else
      _ -> {:next, state}
    end
  end

  defp behave(:spawn_tnt, state, %{front: target} = source) do
    if Valimc.World.GameRules.get(:tnt_explodes) do
      Sounds.play(target, "minecraft:entity.tnt.primed", :block)
      GameEvents.emit_at(:entity_place, target)
      {:done, state |> spent(source) |> Machines.adopt([Explosion.primed_record(target, 80)])}
    else
      {:next, state}
    end
  end

  # A bucket pours in front (`BucketItem.emptyContents`, no player), powder snow is
  # placed, and a mob's bucket lets it out as well (`DispensibleContainerItem`).
  defp behave(:empty_bucket, state, %{stack: stack, front: target} = source) do
    case Valimc.Blocks.Fluids.bucket(stack.item_id) do
      {:mob, fluid} ->
        pour = fn state -> if fluid, do: poured(state, target, fluid), else: {state, 1} end

        case Cubes.let_out(state, stack, target, pour) do
          {:ok, result, state} when is_integer(result) and result > 0 ->
            GameEvents.emit_at(:entity_place, target)
            # Water that boils away makes no sound.
            boils = fluid != nil and Valimc.World.Attributes.evaporates?(state.dimension, target)
            sound = Valimc.Entity.Bucketable.empty_sound(stack.item_id)
            unless boils, do: Sounds.play(target, sound, :neutral)
            {:done, exchanged(state, source, ItemStack.new("bucket"))}

          {:ok, _none, state} ->
            {:next, state}

          _error ->
            {:next, state}
        end

      nil ->
        changed(:empty_bucket, state, source)

      fluid ->
        case poured(state, target, fluid) do
          {state, result} when is_integer(result) and result > 0 ->
            GameEvents.emit_at(:fluid_place, target)
            {:done, exchanged(state, source, ItemStack.new("bucket"))}

          {state, _} ->
            {:next, state}
        end
    end
  end

  # An empty bucket fills from what is in front (`BucketPickup.pickupBlock`).
  defp behave(:fill_bucket, state, %{front: target} = source) do
    case Rules.rule_run(state, %{actions: [{:pickup, target}]}) do
      {state, %{results: [result]}} when result > 0 ->
        GameEvents.emit_at(:fluid_pickup, target)
        filled = ItemStack.new(Valimc.Blocks.Fluids.pickup_item(result))
        {:done, exchanged(state, source, filled)}

      {state, _} ->
        {:next, state}
    end
  end

  # A glass bottle takes a full hive's honey (VMC-043j2), whose bees come out
  # without anger, or fills at water.
  defp behave(:fill_bottle, state, %{front: target} = source) do
    block = block(state, target)

    filled =
      cond do
        full_hive?(block) ->
          with {:ok, state} <- empty_hive(state, target),
               do: {state, ItemStack.new("honey_bottle")}

        HandUse.water?(block) ->
          {state, HandUse.water_bottle()}

        true ->
          :none
      end

    case filled do
      {state, bottle} ->
        GameEvents.emit_at(:fluid_pickup, source.position)
        heard = fn -> Sounds.play_at(face(source), "minecraft:item.bottle.fill", :block) end
        {:done, exchanged(state, source, bottle), heard}

      :none ->
        {:next, state}
    end
  end

  # A boat goes into the water in front, or over it (VMC-046a1), a minecart
  # on the rail in front or below that (VMC-046b2).
  defp behave(:place_boat, state, %{stack: stack} = source) do
    with type when type != nil <- Creation.type(stack),
         width = Valimc.Data.EntityTypes.fetch(type).width,
         {front, below} = seen(state, source),
         true <- Boat.boat?(type),
         {:ok, at, yaw} <- Dispensing.boat(source.position, source.step, width, front, below) do
      vehicle(state, source, type, at, yaw)
    else
      _ -> {:next, state}
    end
  end

  defp behave(:place_minecart, state, %{stack: stack} = source) do
    with type when type != nil <- Creation.type(stack),
         {front, below} = seen(state, source),
         true <- Cart.cart?(type),
         {:ok, at} <- Dispensing.cart(source.position, source.step, front, below) do
      vehicle(state, source, type, at, 0.0)
    else
      _ -> {:next, state}
    end
  end

  # A block transformer on the block in front, as on the face a hand would click
  # (honeycomb's waxes copper, VMC-043j3).
  defp behave({:transform_block, name}, state, %{front: target} = source) do
    with tool when is_integer(tool) <- Transformers.id(name),
         action = {:transform, target, tool, face_of(source.step)},
         {state, %{results: [index]}} when index > 0 <-
           Rules.rule_run(state, %{actions: [action]}) do
      entry = Transformers.entry(tool, index - 1)
      if entry.sound, do: Sounds.play(target, entry.sound, :block)
      GameEvents.emit_at(:block_change, target)

      if entry.particle != 0 do
        {x, _, z} = target
        key = Grid.section(state.dimension, Grid.chunk_key(x, z))
        Valimc.World.publish(key, {:level_events, [{target, entry.particle, 0}]})
      end

      {:done, worked(state, source, entry)}
    else
      {%{} = state, _} -> {:next, state}
      _ -> {:next, state}
    end
  end

  # Bone meal on what is in front (`BoneMealItem.growCrop`, else
  # `growWaterPlant`): the generator's growth grows in a task.
  defp behave(:grow_plant, state, %{front: target} = source) do
    block = read_block(state, target)
    corals = Valimc.World.Growth.corals?(state.dimension, target)
    action = {:bone_meal, target, nil, corals}

    case Rules.rule_run(state, %{actions: [action]}) do
      {state, %{results: [result]} = outcome} when result > 0 ->
        Valimc.World.Growth.grow(state.dimension, [action], outcome)
        state = spent(state, source)
        state = if result == 3, do: Rules.pop_block_item(state, target, block), else: state
        {:done, Machines.level_events(state, [{target, 1505, 15}])}

      {state, _} ->
        {:next, state}
    end
  end

  # The egg's mob in front, on the cell's floor unless it comes out of the top.
  defp behave(:spawn_mob, state, %{stack: stack, front: cell, step: {_, dy, _}} = source) do
    {difficulty, _} = Valimc.World.Clock.difficulty()

    with type when type != nil <- Creation.type(stack),
         true <- Creation.allowed?(type, difficulty.level),
         yaw = Creation.yaw(:rand.uniform()),
         {:ok, body} <- Creation.from_item(stack, type, :dispenser, yaw, false),
         {:ok, at} <- point(state, type, cell, dy) do
      GameEvents.emit_at(:entity_place, source.position)
      record = Store.body_record(body, :crypto.strong_rand_bytes(16), at)
      {:done, state |> spent(source) |> Machines.adopt([record])}
    else
      _ -> {:next, state}
    end
  end

  # An armour stand stands in front, whatever is there, facing away.
  defp behave(:place_armor_stand, state, source) do
    record = Stands.made(source.stack, source.front, turn(source.step), false)
    {x, y, z} = source.front

    at = {x + 0.5, y * 1.0, z + 0.5}
    # Besides the dispenser's click.
    Sounds.play_at(at, "minecraft:entity.armor_stand.place", :block, 0.75, 0.8)
    {:done, state |> spent(source) |> Machines.adopt([record])}
  end

  # Flint and steel lights a sulfur cube that holds an explosive block, else sets fire in
  # front or lights what is there (VMC-031c).
  defp behave(:ignite, state, %{front: target, stack: tool} = source) do
    lit =
      case Cubes.light(state, target, tool) do
        nil -> set_fire(state, target)
        state -> {:ok, state}
      end

    with {:ok, state} <- lit do
      heard = fn ->
        pitch = :rand.uniform() * 0.4 + 0.8
        Sounds.play(target, "minecraft:item.flintandsteel.use", :block, 1.0, pitch)
      end

      {:done, worn(state, source, 1), heard}
    end
  end

  # Equipment goes on the first mob in front that can wear it and picks up loot, else on a
  # player there (VMC-097i).
  defp behave(:equip, state, %{stack: stack, front: cell} = source) do
    name = Valimc.Protocol.ItemTypes.item(stack.item_id)["name"]

    case dressed(state.entities.store, cell, stack, name) do
      {:ok, store} -> {:done, state |> spent(source) |> put_entities(store)}
      :none -> dress_player(state, source)
    end
  end

  # A chest goes on the first tame mob in front that carries one and has none.
  defp behave(:equip_chest, state, source) do
    loaded =
      Enum.find_value(mobs_in(state.entities.store, source.front), fn {id, _} ->
        with true <- Saddlebags.bare?(state, id),
             {:ok, state} <- Saddlebags.load(state, id, [{-1, true}]),
             do: state,
             else: (_ -> nil)
      end)

    if loaded, do: {:done, spent(loaded, source)}, else: {:next, state}
  end

  # A carved pumpkin completes a golem in front (VMC-043m1), a wither
  # skeleton skull goes where it may complete a wither (VMC-045b2b).
  defp behave(:spawn_golem_from_carved_pumpkin, state, source),
    do: headed(state, source, @carved_pumpkin, :golem)

  defp behave(:spawn_wither_from_wither_skeleton_skull, state, source),
    do: headed(state, source, @skulls[source.step], :wither)

  # Shears take a full hive's honeycomb, cut leads or shear the first mob in front that
  # can be; a brush takes an armadillo's scute.
  defp behave(:shear, state, %{front: front} = source) do
    case shear_front(state, front) do
      {:ok, state} ->
        GameEvents.emit_at(:shear, front)
        {:done, worn(state, source, 1)}

      _ ->
        groomed(state, source, @shears)
    end
  end

  defp behave(:brush_armadillo, state, source), do: groomed(state, source, @brush)

  # Any block but a shulker box goes in front as a hand would set it there.
  defp behave(:place_block, state, %{stack: %{item_id: item} = stack, front: target} = source)
       when not is_map_key(@boxes, item) do
    {x, y, z} = target
    side = Dispensing.side(source.step, block(state, {x, y - 1, z}))
    {stores, absent} = Rules.rule_reach(state)
    values = Placement.dispensed(Dispensing.face(source.step), side)
    outputs = Rules.outputs(state)

    with true <-
           Placement.placeable?(item) and Placement.replaced?(block(state, target), item, side),
         [_ | _] = writes <-
           BlockRules.place(state.blocks, stores, item, values, target, absent, outputs),
         {_, placed} <- List.keyfind(writes, target, 0),
         true <- roomy?(state, target, placed),
         edits = Enum.map(Enum.sort_by(writes, &(elem(&1, 0) != target)), &edit(state, &1)),
         {state, %{results: [result | _]}} when result > 0 <-
           Rules.rule_run(state, %{actions: edits}) do
      with {sound, volume, pitch} <- AiFacts.place_sound(placed),
           do: Sounds.play(target, sound, :block, (volume + 1.0) / 2.0, pitch * 0.8)

      GameEvents.emit_at(:block_place, target, nil, placed)
      {:done, state |> spent(source) |> given_data(target, placed, stack)}
    else
      {%{} = state, _} -> {:next, state}
      _ -> {:next, state}
    end
  end

  # Shulker boxes, glowstone on an anchor and water on dirt (VMC-034z): one change of the
  # block in front (`Dispensing.change/5`).
  defp behave(kind, state, source)
       when kind in [:place_block, :charge_respawn_anchor, :convert_to_mud],
       do: changed(kind, state, source)

  # ## What they share

  defp edit(state, {cell, placed}),
    do: {:edit, cell, block(state, cell), placed, nil, [:updates]}

  defp changed(
         kind,
         state,
         %{stack: stack, front: {x, y, z} = target, position: position} = source
       ) do
    block = block(state, target)
    below = block(state, {x, y - 1, z})

    with %{} = change <- Dispensing.change(kind, stack, source.step, block, below),
         true <- kind != :place_block or roomy?(state, target, change.block),
         action = {:edit, target, block, change.block, nil, [:updates]},
         {state, %{results: [result]}} when result > 0 <-
           Rules.rule_run(state, %{actions: [action]}) do
      at = if change.at == :front, do: target, else: position
      {sound, volume, pitch} = change.sound
      Sounds.play(at, sound, :block, volume, pitch)
      GameEvents.emit_at(change.event, at, nil, change.block)
      if kind == :convert_to_mud, do: splashes(position)

      state =
        if change.left,
          do: exchanged(state, source, ItemStack.new(change.left)),
          else: spent(state, source)

      {:done, given_data(state, target, change.block, stack)}
    else
      :stop -> {:stop, state}
      {%{} = state, _} -> {:next, state}
      _ -> {:next, state}
    end
  end

  defp headed(state, %{front: target} = source, head, check) do
    block = read_block(state, target)
    action = {:edit, target, block, head, nil, [:updates, check]}
    empty? = block != nil and BlockFacts.air?(block)

    case if(empty?, do: Rules.rule_run(state, %{actions: [action]}), else: {state, nil}) do
      {state, %{results: [1]}} ->
        GameEvents.emit_at(:block_place, target)
        {:done, spent(state, source)}

      {state, _} ->
        {:next, state}
    end
  end

  # The first mob in front that takes the tool as from a hand; `tool` is what the
  # behaviour is of, whatever item has it.
  defp groomed(state, %{front: front, stack: stack} = source, tool) do
    held = %{stack | item_id: tool, count: 1}

    case Mobs.offered(state, front, held, &match?(%{hand: {:wear, _}}, &1)) do
      nil ->
        {:next, state}

      {state, %{hand: {:wear, n}}} ->
        if tool == @shears, do: GameEvents.emit_at(:shear, front)
        {:done, worn(state, source, n)}
    end
  end

  defp set_fire(state, front) do
    bare = Rules.hopper_block(state, front) in [nil, 0]

    case Rules.rule_run(state, %{actions: [{:ignite, front}]}) do
      {state, %{results: [result]} = outcome} when result > 0 ->
        # TNT lit says so itself.
        if outcome.primed == [],
          do: GameEvents.emit_at(if(bare, do: :block_place, else: :block_change), front)

        {:ok, state}

      {state, _} ->
        {:next, state}
    end
  end

  defp poured(state, target, fluid) do
    case Rules.rule_run(state, %{actions: [{:empty, target, fluid, nil, false}]}) do
      {state, %{results: [result]}} -> {state, result}
      {state, nil} -> {state, nil}
    end
  end

  # A vehicle as its item leaves it (`createDefaultStackConfig`).
  defp vehicle(state, %{stack: stack} = source, type, at, yaw) do
    case Creation.from_item(stack, type, :dispenser, yaw, false) do
      {:ok, body} ->
        record = Store.body_record(%{body | yaw: yaw}, :crypto.strong_rand_bytes(16), at)
        {:done, state |> spent(source) |> Machines.adopt([record])}

      _ ->
        {:next, state}
    end
  end

  # The blocks in front and below that, also where no section holds them.
  defp seen(state, %{front: {x, y, z} = front}) do
    view = Valimc.World.View.new(state.dimension)
    read = &(read_block(state, &1) || Valimc.World.View.block(view, &1) || 0)
    {read.(front), read.({x, y - 1, z})}
  end

  defp block(state, position), do: Rules.hopper_block(state, position) || 0

  defp ahead({x, y, z}, {dx, dy, dz}), do: {x + dx, y + dy, z + dz}

  # The middle of the dispenser's front.
  defp face(%{position: {x, y, z}, step: {dx, dy, dz}}),
    do: {x + 0.5 + dx * 0.5, y + 0.5 + dy * 0.5, z + 0.5 + dz * 0.5}

  # The face of the block in front that the dispenser is at.
  defp side(%{step: step}), do: Machines.side(step)
  defp face_of({x, y, z}), do: Dispensing.face({-x, -y, -z})

  # `Level.isUnobstructed`: nobody stands where the block goes.
  defp roomy?(state, target, block) do
    boxes = for %{box: box} <- Shots.projectile_targets(state), do: box
    context = %CollisionContext{kind: :entity, placement: true}
    not Kernel.obstructs?(block, target, context, boxes)
  end

  # What its item gives a placed block: a shulker box's contents and name.
  defp given_data(state, target, block, stack) do
    compound = BlockData.compound(stack, block, target, false)
    key = Grid.region_key(Grid.chunk_key(elem(target, 0), elem(target, 2)))

    cond do
      compound == nil -> state
      key == state.key -> Valimc.World.Section.BlockData.put(state, {target, compound})
      true -> sibling_effect(state, key, {:block_data, {target, compound}})
    end
  end

  defp splashes({x, y, z}) do
    for _ <- 1..5 do
      drop = {x + :rand.uniform_real(), y + 1.0, z + :rand.uniform_real()}

      packet =
        Valimc.Protocol.Particles.spread("minecraft:splash", drop, {0.0, 0.0, 0.0}, 1.0, 1)

      key = Grid.section(Valimc.World.Dimension.current(), Grid.chunk_key(x, z))
      Valimc.World.publish(key, {:sound, drop, 32.0, packet})
    end
  end

  defp shear_front(state, front) do
    block = block(state, front)

    with true <- full_hive?(block),
         {:ok, stacks} <-
           Valimc.Blocks.Loot.block_drops(
             "minecraft:harvest/beehive",
             :rand.uniform(1 <<< 62),
             front,
             %{state: block, entity: true}
           ),
         {:ok, state} <- empty_hive(state, front) do
      Sounds.play(front, "minecraft:block.beehive.shear", :block)

      if Valimc.World.GameRules.get(:block_drops),
        do: {:ok, Machines.adopt(state, Enum.map(stacks, &ItemDrop.pop(front, &1)))},
        else: {:ok, state}
    else
      _ -> Leashes.shear_off(state, front)
    end
  end

  defp full_hive?(block),
    do: Beehive.full?(block) and Blocks.block_id(block) in hives()

  # `releaseBeesAndResetHoneyLevel` with no player: the bees come out as they
  # would by themselves.
  defp empty_hive(state, target) do
    case Rules.rule_run(state, %{actions: [{:shear, target, 0}]}) do
      {state, %{results: [1]}} -> {:ok, Hives.empty(state, target, nil, :released)}
      _ -> :none
    end
  end

  # `Direction.toYRot`; up and down are west's opposite.
  defp turn({0, 0, 1}), do: 0.0
  defp turn({-1, 0, 0}), do: 90.0
  defp turn({0, 0, -1}), do: 180.0
  defp turn(_step), do: 270.0

  defp point(_state, _type, {x, y, z}, 1), do: {:ok, {x + 0.5, y * 1.0, z + 0.5}}
  defp point(state, type, cell, _dy), do: Creation.point(type, cell, &read_block(state, &1))

  @doc """
  The body of what `stack` is when it is shot without anyone shooting it
  (`ProjectileItem.asProjectile`), still at rest, or nil when it is no projectile.
  """
  def projectile(stack) do
    case Dispensing.flies_as(stack) do
      nil ->
        nil

      "minecraft:firework_rocket" ->
        Valimc.Entity.FireworkRocket.new(nil, stack, true)

      type ->
        body = Projectile.new(type, nil, stack)

        # `ArrowItem.asProjectile`: a dispensed arrow may be picked up.
        if Projectile.arrow?(type),
          do: %{body | data: %{body.data | pickup: :allowed}},
          else: body
    end
  end

  # A fire charge flies as a small fireball made with its direction
  # (`FireChargeItem.asProjectile`: the facing with `triangle`'s noise), the
  # start speed being a fireball's acceleration; others are shot.
  defp launched(%{type: "minecraft:small_fireball"} = body, step, _config) do
    noise = fn mean -> mean + 0.11485000000000001 * (:rand.uniform() - :rand.uniform()) end
    {x, y, z} = step
    Projectile.shoot(body, {noise.(x), noise.(y), noise.(z)}, 0.1, 0.0)
  end

  # A wind charge moves by its direction with that noise
  # (`WindChargeItem.asProjectile`), whatever the dispenser's power.
  defp launched(%{type: "minecraft:wind_charge"} = body, {x, y, z}, _config) do
    noise = fn mean -> mean + 0.11485000000000001 * (:rand.uniform() - :rand.uniform()) end
    velocity = {noise.(x), noise.(y), noise.(z)}
    {yaw, pitch} = Projectile.facing(velocity)
    Projectile.impulse(%{body | velocity: velocity, yaw: yaw, pitch: pitch})
  end

  defp launched(body, step, config),
    do: Projectile.shoot(body, step, config.power, config.uncertainty)

  # Its session puts it on in this frame.
  defp dress_player(state, %{stack: stack, front: {cx, cy, cz}} = source) do
    place = Valimc.Player.Wearing.dispensable(stack)
    cell = {cx, cy, cz, cx + 1, cy + 1, cz + 1}

    bare =
      place &&
        Enum.find(state.player_sensed, fn player ->
          half = player.width / 2
          %{x: x, y: y, z: z} = player
          box = {x - half, y, z - half, x + half, y + player.height, z + half}
          player.equipment[place] == nil and Valimc.Data.Box.intersects?(cell, box)
        end)

    if bare do
      effect = {:players, {:dressed, bare.uuid, %{stack | count: 1}}}
      state = %{state | sibling_effects: state.sibling_effects ++ [effect]}
      {:done, spent(state, source)}
    else
      {:next, state}
    end
  end

  # The first mob (by id) whose box holds the cell and whose type may wear
  # the item, that wears it (its section's `mob_section_equip/4`: a living
  # mob that picks up loot, the slot empty).
  defp dressed(store, cell, stack, name) do
    with {slot, types} <- Valimc.Data.HostileFacts.equippable(name) do
      Enum.find_value(mobs_in(store, cell), :none, fn {id, %{native: ref, body: body}} ->
        with true <- types == nil or body.type in types,
             {:ok, {true, events, {position, row}}} <-
               Native.mob_section_equip(ref, id, Atom.to_string(slot), %{stack | count: 1}) do
          {:ok, Store.native_change(store, id, position, row, events)}
        else
          _ -> nil
        end
      end)
    else
      _ -> :none
    end
  end

  # The mobs whose boxes meet a cell, by id.
  defp mobs_in(store, {cx, cy, cz}) do
    store.entries
    |> Enum.filter(fn
      {_, %{kind: :mob, native: ref, body: %NativeBody{}} = entry} when ref != nil ->
        case Redstone.entity_box(entry) do
          {{x0, y0, z0}, {x1, y1, z1}, _} ->
            x1 > cx and x0 < cx + 1 and y1 > cy and y0 < cy + 1 and z1 > cz and z0 < cz + 1

          _ ->
            false
        end

      _ ->
        false
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  # ## The dispenser's slot

  # One of the stack is used up.
  defp spent(state, source),
    do: Machines.commit_entries(state, without_one(state.containers.entries, source))

  defp without_one(entries, %{position: position, slot: slot} = source),
    do: Map.update!(entries, position, &held(&1, slot, shrink(source.stack)))

  defp held(entry, slot, stack), do: %{entry | slots: put_elem(entry.slots, slot, stack)}

  defp put_slot(state, %{position: position, slot: slot}, stack) do
    entries = Map.update!(state.containers.entries, position, &held(&1, slot, stack))
    Machines.commit_entries(state, entries)
  end

  defp worn(state, %{stack: stack} = source, damage) do
    {left, _broken} = Durability.hurt_and_break(stack, damage, false)
    put_slot(state, source, left)
  end

  # What a block transformer's entry costs its item.
  defp worked(state, %{stack: stack} = source, entry) do
    cond do
      ItemStack.max_stack_size(stack) == 1 -> worn(state, source, entry.damage)
      entry.consume -> spent(state, source)
      true -> state
    end
  end

  # `consumeWithRemainder`: the stack shrinks; a last one becomes the
  # remainder, else the remainder goes into the dispenser or flies out, with a click and
  # smoke of its own.
  defp exchanged(state, %{stack: stack, position: position} = source, remainder) do
    case shrink(stack) do
      nil ->
        put_slot(state, source, remainder)

      left ->
        entry = held(state.containers.entries[position], source.slot, left)
        {slots, rest} = Dispensing.insert(entry.slots, remainder)
        entries = Map.put(state.containers.entries, position, %{entry | slots: slots})
        state = Machines.commit_entries(state, entries)

        if rest,
          do:
            state
            |> spawned(source, rest)
            |> shown(source, [{position, @clicked, 0}]),
          else: state
    end
  end

  # Into a vehicle's chest (VMC-046a3).
  defp insert_aboard(state, source, cargo, one) do
    entries = without_one(state.containers.entries, source)

    with {next, nil, _} <- Valimc.Blocks.ItemTransfer.add(cargo, one, side(source)),
         {:ok, containers, content} <- Rules.put_container_entries(state.containers, entries) do
      %{state | containers: containers}
      |> Machines.containers_moved(content)
      |> Cargo.put(cargo.ref, next.slots)
    else
      _ -> state
    end
  end

  defp shrink(%{count: 1}), do: nil
  defp shrink(stack), do: %{stack | count: stack.count - 1}

  defp spawned(state, %{position: position, step: step}, stack),
    do: Machines.thrown(state, position, step, stack)
end
