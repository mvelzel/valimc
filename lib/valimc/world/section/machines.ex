defmodule Valimc.World.Section.Machines do
  @moduledoc """
  A section's container machines as the block rules set them off: droppers,
  dispensers and crafters firing (VMC-049a, VMC-032c6), hoppers taking from
  containers and entities, and pistons and lids pushing entities. Their
  entries, drops and block changes commit through `Section.Rules`.
  """
  import Bitwise, only: [<<<: 2]
  import Valimc.World.Section
  alias Valimc.Native
  alias Valimc.Blocks.{Beehive, BlockData, Dispensing, HandUse, Redstone}
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Creation, ItemDrop, NativeBody, Projectile, Store}
  alias Valimc.Physics.{CollisionContext, Kernel}
  alias Valimc.Protocol.ItemStack
  alias Valimc.Txn.Permits
  alias Valimc.World.{Containers, Explosion, GameEvents}

  alias Valimc.World.Section.{
    Cargo,
    Composters,
    Cubes,
    Hives,
    Leashes,
    Mobs,
    Rules,
    Saddlebags,
    Shots,
    Stands
  }

  @carved_pumpkin Valimc.Data.Blocks.default_state("carved_pumpkin")
  # A wither skeleton skull by the step it is dispensed along, facing that way
  # (`RotationSegment.convertToSegment`).
  @skulls Map.new(
            %{{0, -1, 0} => 0, {0, 1, 0} => 0, {0, 0, 1} => 0}
            |> Map.merge(%{{-1, 0, 0} => 4, {0, 0, -1} => 8, {1, 0, 0} => 12}),
            fn {step, rotation} ->
              {step,
               Valimc.Data.Blocks.state("wither_skeleton_skull", %{"rotation" => "#{rotation}"})}
            end
          )
  @shears Valimc.Protocol.ItemTypes.id("shears")

  # The face of the block in front that a step out of a machine enters.
  @step_sides %{
    {0, 1, 0} => :down,
    {0, -1, 0} => :up,
    {0, 0, 1} => :north,
    {0, 0, -1} => :south,
    {1, 0, 0} => :west,
    {-1, 0, 0} => :east
  }

  # Dispensers and droppers whose tick fired (VMC-049a, `DispenserBlock.
  # dispenseFrom`), in order; while a plan holds the item store they wait
  # for the next block phase, so what they make or take is never lost.
  def dispense(state, []), do: state

  def dispense(state, cells) do
    if planning?(state),
      do: %{state | dispense_backlog: state.dispense_backlog ++ cells},
      else: Enum.reduce(cells, state, &dispense_from(&2, &1))
  end

  def retry_dispense(%{dispense_backlog: []} = state), do: state

  def retry_dispense(state) do
    if planning?(state),
      do: state,
      else: dispense(%{state | dispense_backlog: []}, state.dispense_backlog)
  end

  defp dispense_from(state, position) do
    block = read_block(state, position)
    state = Valimc.World.Section.Menus.read_container(state, position)

    if Valimc.Blocks.Crafter.crafter?(block),
      do: craft_from(state, position, block),
      else: machine_dispense(state, position, block)
  end

  # `CrafterBlock.dispenseFrom` (VMC-032c6e): the grid's recipe crafts; the
  # block shows `crafting`, the result and each remainder go out of the
  # front, and every filled slot gives one. Without a recipe, event 1050.
  defp craft_from(state, position, block) do
    with %{kind: :crafter} = entry <- state.containers.entries[position],
         {:ok, name, result, remainders, next} <- Valimc.Blocks.Crafter.craft(entry) do
      crafting = Valimc.Blocks.Crafter.with_crafting(block, true)

      {state, _} =
        if crafting == block,
          do: {state, nil},
          else: Rules.rule_run(state, %{actions: [{:edit, position, block, crafting, nil, []}]})

      step = Valimc.Blocks.Crafter.front(block)
      data = Valimc.Blocks.Crafter.front_data(block)

      state =
        Enum.reduce(
          [result | remainders],
          state,
          &eject_crafted(&2, position, &1, step, {data, name})
        )

      # The grid gives its items after the result left, as vanilla shrinks it.
      current = state.containers.entries[position]

      if match?(%{kind: :crafter}, current),
        do:
          commit_dispenser_entries(
            state,
            Map.put(state.containers.entries, position, %{
              current
              | slots: next.slots,
                ticks: next.ticks
            })
          ),
        else: state
    else
      :none -> dispense_events(state, [{position, 1050, 0}])
      _ -> state
    end
  end

  # `CrafterBlock.dispenseItem`: into the container in front (one at a
  # time into a crafter), what is left spawns out of the front with the
  # craft's sound (1049) and particles (2010).
  defp eject_crafted(state, {x, y, z} = position, stack, {dx, dy, dz} = step, {data, name}) do
    target = {x + dx, y + dy, z + dz}
    side = Map.fetch!(@step_sides, step)

    {state, rest} =
      case dropper_target(state, target) do
        nil ->
          case Cargo.at(state, target) do
            {nil, state} ->
              {state, stack}

            {entry, state} ->
              {next, rest, _woke} = fill_front(entry, stack, side, nil)
              {Cargo.put(state, entry.ref, next.slots), rest}
          end

        # One item, however many the recipe gives (`InputContainer.changed`).
        {:composter, target_block} ->
          case Composters.insert(state, target, target_block, stack, side) do
            {:ok, state} -> {state, shrink(stack)}
            :full -> {state, stack}
          end

        {:own, entry, target_block} ->
          {next, rest, woke} = fill_front(entry, stack, side, target_block)

          next =
            if woke and match?(%{kind: :hopper}, next),
              do: Valimc.Blocks.ItemTransfer.woken_cooldown(next, false),
              else: next

          {commit_dispenser_entries(state, Map.put(state.containers.entries, target, next)), rest}

        {kind, key, entry, target_block} when kind in [:sibling, :joined] ->
          {_next, rest, _woke} = fill_front(entry, stack, side, target_block)

          case moved(stack, rest) do
            nil ->
              {state, rest}

            moved ->
              effect = {key, {:hopper_inserts, [{target, moved, side, nil}]}}
              {%{state | sibling_effects: state.sibling_effects ++ [effect]}, rest}
          end
      end

    if rest == nil do
      state
    else
      # Players whose box meets the 17 blocks about it.
      for %{uuid: uuid, box: {ax, ay, az, bx, by, bz}} <- state.player_bodies,
          ax < x + 9 and bx > x - 8 and ay < y + 9 and by > y - 8 and az < z + 9 and bz > z - 8,
          do: Valimc.Player.Advancements.trigger(uuid, :crafter_recipe_crafted, %{recipes: name})

      state
      |> spawn_dispensed(position, step, rest)
      |> dispense_events([{position, 1049, 0}, {position, 2010, data}])
    end
  end

  defp fill_front(%{kind: :crafter} = entry, stack, side, block),
    do: fill_one(entry, stack, side, block, false)

  defp fill_front(entry, stack, side, block),
    do: Valimc.Blocks.ItemTransfer.add(entry, stack, side, block)

  defp fill_one(entry, nil, _side, _block, woke), do: {entry, nil, woke}

  defp fill_one(entry, stack, side, block, woke) do
    case Valimc.Blocks.ItemTransfer.add(entry, %{stack | count: 1}, side, block) do
      {next, nil, now} -> fill_one(next, shrink(stack), side, block, woke or now)
      _ -> {entry, stack, woke}
    end
  end

  defp moved(stack, nil), do: stack
  defp moved(%{count: count}, %{count: count}), do: nil
  defp moved(stack, rest), do: %{stack | count: stack.count - rest.count}

  defp machine_dispense(state, position, block) do
    kind = Valimc.Blocks.Machine.kind(block)

    case state.containers.entries[position] do
      %{kind: ^kind, slots: slots} = entry when kind in [:dropper, :dispenser] ->
        step = Valimc.Blocks.Machine.facing(block)

        case Dispensing.random_slot(slots, &(:rand.uniform(&1) - 1)) do
          nil ->
            GameEvents.emit_at(:block_activate, position, nil, block)
            dispense_events(state, [{position, 1001, 0}])

          slot when kind == :dropper ->
            drop_into(state, position, entry, slot, step)

          slot ->
            stack = elem(slots, slot)
            behaviour = Dispensing.behaviour(stack)
            dispense_item(state, behaviour, position, entry, slot, step)
        end

      _ ->
        state
    end
  end

  # `DropperBlock.dispenseFrom`: one item into the container in front (a
  # sibling section's too), else dropped.
  defp drop_into(state, {x, y, z} = position, entry, slot, {dx, dy, dz} = step) do
    stack = elem(entry.slots, slot)
    target = {x + dx, y + dy, z + dz}
    side = Map.fetch!(@step_sides, step)

    one = %{stack | count: 1}

    case dropper_target(state, target) do
      nil ->
        case Cargo.at(state, target) do
          {nil, state} -> dispense_item(state, :drop, position, entry, slot, step)
          {cargo, state} -> drop_aboard(state, position, entry, slot, cargo, one, side)
        end

      # What a composter does not take stays (VMC-043n2).
      {:composter, target_block} ->
        case Composters.insert(state, target, target_block, one, side) do
          {:ok, state} ->
            slots = put_elem(entry.slots, slot, shrink(stack))
            entries = Map.put(state.containers.entries, position, %{entry | slots: slots})
            commit_dispenser_entries(state, entries)

          :full ->
            state
        end

      {:joined, key, target_entry, target_block} ->
        case Valimc.Blocks.ItemTransfer.add(target_entry, one, side, target_block) do
          {_next, nil, _} ->
            entries =
              Map.put(state.containers.entries, position, %{
                entry
                | slots: put_elem(entry.slots, slot, shrink(stack))
              })

            case Rules.put_container_entries(state.containers, entries) do
              {:ok, containers, content} ->
                state = containers_moved(%{state | containers: containers}, content)

                %{
                  state
                  | sibling_effects:
                      state.sibling_effects ++
                        [{key, {:hopper_inserts, [{target, one, side, nil}]}}]
                }

              _ ->
                state
            end

          _ ->
            state
        end

      {:own, target_entry, target_block} ->
        case Valimc.Blocks.ItemTransfer.add(target_entry, one, side, target_block) do
          {next, nil, woke} ->
            next =
              if woke and match?(%{kind: :hopper}, next),
                do: Valimc.Blocks.ItemTransfer.woken_cooldown(next, false),
                else: next

            entries =
              state.containers.entries
              |> Map.put(target, next)
              |> Map.put(position, %{entry | slots: put_elem(entry.slots, slot, shrink(stack))})

            commit_dispenser_entries(state, entries)

          _ ->
            state
        end

      {:sibling, key, target_entry, target_block} ->
        case Valimc.Blocks.ItemTransfer.add(target_entry, one, side, target_block) do
          {_next, nil, _woke} ->
            entries =
              Map.put(state.containers.entries, position, %{
                entry
                | slots: put_elem(entry.slots, slot, shrink(stack))
              })

            state = commit_dispenser_entries(state, entries)
            effect = {key, {:hopper_inserts, [{target, one, side, nil}]}}
            %{state | sibling_effects: state.sibling_effects ++ [effect]}

          _ ->
            state
        end
    end
  end

  # Into a vehicle's chest (VMC-046a3).
  defp drop_aboard(state, position, entry, slot, cargo, one, side) do
    slots = put_elem(entry.slots, slot, shrink(elem(entry.slots, slot)))
    entries = Map.put(state.containers.entries, position, %{entry | slots: slots})

    with {next, nil, _} <- Valimc.Blocks.ItemTransfer.add(cargo, one, side),
         {:ok, containers, content} <- Rules.put_container_entries(state.containers, entries) do
      %{state | containers: containers}
      |> containers_moved(content)
      |> Cargo.put(cargo.ref, next.slots)
    else
      _ -> state
    end
  end

  defp dropper_target(state, {x, _, z} = target) do
    block = Rules.hopper_block(state, target)
    key = Grid.region_key(Grid.chunk_key(x, z))

    entry =
      if key == state.key,
        do: state.containers.entries[target],
        else: get_in(state.siblings, [key, :containers]) |> then(&(&1 && &1.entries[target]))

    cond do
      block != nil and Valimc.Blocks.Composter.level(block) != nil ->
        {:composter, block}

      block == nil or entry == nil or not container_matches?(entry, block) ->
        nil

      Valimc.Blocks.Chest.ordinary?(block) and not Valimc.Blocks.Chest.single?(block) ->
        case joined_chest(state, target) do
          {:ok, view} -> {:joined, key, view, block}
          _ -> nil
        end

      key == state.key ->
        {:own, entry, block}

      true ->
        {:sibling, key, entry, block}
    end
  end

  defp container_matches?(%{cooking: _, kind: kind}, block),
    do: Valimc.Blocks.CookingBlocks.kind(block) == kind

  defp container_matches?(%{brewing: _}, block),
    do: Valimc.Blocks.block_entity(block) == :brewing_stand

  defp container_matches?(%{rows: 3}, block), do: Valimc.Blocks.block_entity(block) == :chest

  defp container_matches?(%{kind: kind, slots: _}, block),
    do: Valimc.Blocks.block_entity(block) == kind

  defp container_matches?(_, _), do: false

  defp shrink(%{count: 1}), do: nil
  defp shrink(stack), do: %{stack | count: stack.count - 1}

  # A dispenser's behaviour for the stack in `slot` (`DispenseItemBehavior.
  # dispense`): its effect, then its sound and smoke.
  defp dispense_item(state, :drop, position, entry, slot, step),
    do: drop_item(state, position, entry, slot, step, 1000)

  defp dispense_item(state, {:projectile, config}, position, entry, slot, step) do
    stack = elem(entry.slots, slot)
    body = stack |> projectile(config) |> launched(step, config)
    at = Dispensing.launch(position, step, config)
    record = Store.body_record(body, :crypto.strong_rand_bytes(16), at)

    state
    |> put_dispenser_slot(position, entry, slot, shrink(stack))
    |> adopt_dispensed([record])
    |> dispensed_events(position, step, config.event)
  end

  # A sulfur cube in front swallows it (VMC-043m6).
  defp dispense_item(state, :swallow, position, entry, slot, step),
    do:
      swallow(state, position, entry, slot, step) ||
        dispense_item(state, :drop, position, entry, slot, step)

  defp dispense_item(state, :tnt, position, entry, slot, step) do
    if Valimc.World.GameRules.get(:tnt_explodes),
      do:
        swallow(state, position, entry, slot, step) ||
          dispense_item(state, :lit_tnt, position, entry, slot, step),
      else: dispensed_events(state, position, step, 1001)
  end

  defp dispense_item(state, :lit_tnt, position, entry, slot, step) do
    target = front(position, step)
    stack = elem(entry.slots, slot)
    Valimc.World.Sounds.play(target, "minecraft:entity.tnt.primed", :block)
    GameEvents.emit_at(:entity_place, target)

    state
    |> put_dispenser_slot(position, entry, slot, shrink(stack))
    |> adopt_dispensed([Explosion.primed_record(target, 80)])
    |> dispensed_events(position, step, 1000)
  end

  # A mob's bucket is emptied as a water bucket is, and its mob let out
  # (`DispensibleContainerItem`).
  defp dispense_item(state, {:let_out, fluid}, position, entry, slot, step) do
    target = front(position, step)
    stack = elem(entry.slots, slot)

    pour = fn state ->
      if fluid do
        case Rules.rule_run(state, %{actions: [{:empty, target, fluid, nil, false}]}) do
          {state, %{results: [result]}} -> {state, result}
          {state, nil} -> {state, nil}
        end
      else
        {state, 1}
      end
    end

    case Cubes.let_out(state, stack, target, pour) do
      {:ok, result, state} when is_integer(result) and result > 0 ->
        GameEvents.emit_at(:entity_place, target)
        sound = Valimc.Entity.Bucketable.empty_sound(stack.item_id)
        # Water that boils away makes none.
        boils = fluid != nil and state.dimension == :the_nether
        unless boils, do: Valimc.World.Sounds.play(target, sound, :neutral)
        entry = state.containers.entries[position]
        bucket = ItemStack.new("bucket")

        state
        |> with_remainder(position, entry, slot, bucket, step)
        |> dispensed_events(position, step, 1000)

      {:ok, _none, state} ->
        entry = state.containers.entries[position]

        state
        |> dispense_item(:drop, position, entry, slot, step)
        |> dispensed_events(position, step, 1000)

      _error ->
        dispensed_events(state, position, step, 1001)
    end
  end

  # A boat goes into the water in front, or over it (VMC-046a1), a minecart
  # on the rail in front or below that (VMC-046b2).
  defp dispense_item(
         state,
         {kind, type},
         {x, y, z} = position,
         entry,
         slot,
         {dx, dy, dz} = step
       )
       when kind in [:boat, :cart] do
    stack = elem(entry.slots, slot)
    front = {x + dx, y + dy, z + dz}
    view = Valimc.World.View.new(state.dimension)
    read = &(read_block(state, &1) || Valimc.World.View.block(view, &1) || 0)
    below = read.({x + dx, y + dy - 1, z + dz})

    place =
      case kind do
        :boat ->
          width = Valimc.Data.EntityTypes.fetch(type).width
          Dispensing.boat(position, step, width, read.(front), below)

        :cart ->
          with {:ok, at} <- Dispensing.cart(position, step, read.(front), below),
               do: {:ok, at, 0.0}
      end

    case place do
      {:ok, at, yaw} ->
        {:ok, body} = Valimc.Entity.Body.new(type)
        name = stack.components["minecraft:custom_name"]
        body = %{body | yaw: yaw, head_yaw: yaw, custom_name: name}

        state
        |> put_dispenser_slot(position, entry, slot, shrink(stack))
        |> adopt_dispensed([Store.body_record(body, :crypto.strong_rand_bytes(16), at)])
        |> dispensed_events(position, step, 1000)

      :drop ->
        state
        |> dispense_item(:drop, position, entry, slot, step)
        |> dispensed_events(position, step, 1000)
    end
  end

  # A water or lava bucket pours in front (`BucketItem.emptyContents`, no
  # player); one that cannot drops as an item instead.
  defp dispense_item(
         state,
         {:pour, fluid},
         {x, y, z} = position,
         _entry,
         slot,
         {dx, dy, dz} = step
       ) do
    target = {x + dx, y + dy, z + dz}

    case Rules.rule_run(state, %{actions: [{:empty, target, fluid, nil, false}]}) do
      {state, %{results: [result]}} when result > 0 ->
        GameEvents.emit_at(:fluid_place, target)
        entry = state.containers.entries[position]

        state =
          with_remainder(
            state,
            position,
            entry,
            slot,
            ItemStack.new("bucket"),
            step
          )

        dispensed_events(state, position, step, 1000)

      {state, _} ->
        entry = state.containers.entries[position]

        state
        |> dispense_item(:drop, position, entry, slot, step)
        |> dispensed_events(position, step, 1000)
    end
  end

  # An empty bucket fills from what is in front (`BucketPickup.pickupBlock`).
  defp dispense_item(state, :fill, {x, y, z} = position, _entry, slot, {dx, dy, dz} = step) do
    target = {x + dx, y + dy, z + dz}

    case Rules.rule_run(state, %{actions: [{:pickup, target}]}) do
      {state, %{results: [result]}} when result > 0 ->
        GameEvents.emit_at(:fluid_pickup, target)
        filled = ItemStack.new(Valimc.Blocks.Fluids.pickup_item(result))
        entry = state.containers.entries[position]
        state = with_remainder(state, position, entry, slot, filled, step)
        dispensed_events(state, position, step, 1000)

      {state, _} ->
        dispense_item(state, :drop, position, state.containers.entries[position], slot, step)
    end
  end

  # A glass bottle takes a full hive's honey (VMC-043j2), whose bees come out
  # without anger, or fills at water; else it drops.
  defp dispense_item(state, :bottle, {x, y, z} = position, entry, slot, {dx, dy, dz} = step) do
    target = {x + dx, y + dy, z + dz}
    block = Rules.hopper_block(state, target) || 0

    filled =
      cond do
        Beehive.full?(block) ->
          with {:ok, state} <- empty_hive(state, target),
               do: {state, ItemStack.new("honey_bottle")}

        HandUse.water?(block) ->
          {state, HandUse.water_bottle()}

        true ->
          :none
      end

    case filled do
      {state, bottle} ->
        GameEvents.emit_at(:fluid_pickup, position)

        state
        |> with_remainder(position, state.containers.entries[position], slot, bottle, step)
        |> dispensed_events(position, step, 1000)

      _ ->
        # It sounds as a failure all the same.
        drop_item(state, position, entry, slot, step, 1001)
    end
  end

  # Honeycomb waxes the copper in front (VMC-043j3); else it drops.
  defp dispense_item(state, :wax, {x, y, z} = position, entry, slot, {dx, dy, dz} = step) do
    target = {x + dx, y + dy, z + dz}
    block = Rules.hopper_block(state, target) || 0

    with next when is_integer(next) <- Valimc.Blocks.Copper.waxed(block),
         {state, %{results: [result]}} when result > 0 <-
           Rules.rule_run(state, %{actions: [{:edit, target, block, next, nil, [:updates]}]}) do
      key = Grid.section(state.dimension, Grid.chunk_key(x + dx, z + dz))
      Valimc.World.publish(key, {:level_events, [{target, 3003, 0}]})
      Valimc.World.Sounds.play(target, "minecraft:item.honeycomb.wax_on", :block)
      entry = state.containers.entries[position]

      state
      |> put_dispenser_slot(position, entry, slot, shrink(elem(entry.slots, slot)))
      |> dispensed_events(position, step, 1000)
    else
      _ -> dispense_item(state, :drop, position, entry, slot, step)
    end
  end

  # Bone meal on what is in front (`BoneMealItem.growCrop`, else
  # `growWaterPlant`): the generator's growth grows in a task; it fails on
  # anything else.
  defp dispense_item(state, :bone_meal, {x, y, z} = position, _entry, slot, {dx, dy, dz} = step) do
    target = {x + dx, y + dy, z + dz}
    block = read_block(state, target)
    corals = Valimc.World.Growth.corals?(state.dimension, target)
    action = {:bone_meal, target, nil, corals}

    case Rules.rule_run(state, %{actions: [action]}) do
      {state, %{results: [result]} = outcome} when result > 0 ->
        Valimc.World.Growth.grow(state.dimension, [action], outcome)
        entry = state.containers.entries[position]
        stack = elem(entry.slots, slot)
        state = put_dispenser_slot(state, position, entry, slot, shrink(stack))
        state = if result == 3, do: Rules.pop_block_item(state, target, block), else: state
        state |> dispense_events([{target, 1505, 15}]) |> dispensed_events(position, step, 1000)

      {state, _} ->
        dispensed_events(state, position, step, 1001)
    end
  end

  # `SpawnEggItemBehavior`: the egg's mob in front, on the cell's floor
  # unless it comes out of the top. An egg whose mob cannot be made stays;
  # the dispenser sounds the same.
  defp dispense_item(state, :spawn_egg, {x, y, z} = position, entry, slot, {dx, dy, dz} = step) do
    stack = elem(entry.slots, slot)
    cell = {x + dx, y + dy, z + dz}
    {difficulty, _} = Valimc.World.Clock.difficulty()

    with type when type != nil <- Creation.type(stack),
         true <- Creation.allowed?(type, difficulty.level),
         yaw = Creation.yaw(:rand.uniform()),
         {:ok, body} <- Creation.from_item(stack, type, :dispenser, yaw, false),
         {:ok, at} <- dispensed_point(state, type, cell, dy) do
      GameEvents.emit_at(:entity_place, position)

      state
      |> put_dispenser_slot(position, entry, slot, shrink(stack))
      |> adopt_dispensed([Store.body_record(body, :crypto.strong_rand_bytes(16), at)])
      |> dispensed_events(position, step, 1000)
    else
      _ -> dispensed_events(state, position, step, 1000)
    end
  end

  # An armour stand stands in front, whatever is there, facing away.
  defp dispense_item(
         state,
         :armor_stand,
         {x, y, z} = position,
         entry,
         slot,
         {dx, dy, dz} = step
       ) do
    stack = elem(entry.slots, slot)
    record = Stands.made(stack, {x + dx, y + dy, z + dz}, turn(step), false)

    state
    |> put_dispenser_slot(position, entry, slot, shrink(stack))
    |> adopt_dispensed([record])
    |> dispensed_events(position, step, 1000)
  end

  # Flint and steel sets fire in front or lights what is there (VMC-031c,
  # `FlintAndSteelDispenseItemBehavior`), wearing by one even when nothing
  # took it; it fails only on TNT that may not explode. A sulfur cube that
  # holds an explosive block comes first (`tryIgniteExplosiveEntities`).
  defp dispense_item(state, :flint, position, entry, slot, step) do
    front = front(position, step)
    tool = elem(entry.slots, slot)

    case Cubes.light(state, front, tool) do
      nil ->
        set_fire(state, position, slot, step)

      state ->
        {worn, _broken} = Valimc.Living.Durability.hurt_and_break(tool, 1, false)

        state
        |> put_dispenser_slot(position, entry, slot, worn)
        |> dispensed_events(position, step, 1000)
    end
  end

  # Armour and other dispensable equipment goes on the first mob in front
  # that can wear it and picks up loot (`dispenseEquipment`), else on a
  # player there (VMC-097i); else it drops.
  defp dispense_item(state, :equipment, position, entry, slot, step) do
    with :none <- dress(state, position, entry, slot, step),
         do: dispense_item(state, :drop, position, entry, slot, step)
  end

  # A carved pumpkin completes a golem in front (VMC-043m1), a wither
  # skeleton skull goes where it may complete a wither (VMC-045b2b); else a
  # mob there puts it on.
  defp dispense_item(state, kind, {x, y, z} = position, entry, slot, {dx, dy, dz} = step)
       when kind in [:pumpkin, :skull] do
    target = {x + dx, y + dy, z + dz}
    block = read_block(state, target)

    {head, check} =
      if kind == :pumpkin, do: {@carved_pumpkin, :golem}, else: {@skulls[step], :wither}

    action = {:edit, target, block, head, nil, [:updates, check]}
    empty? = block != nil and Valimc.Data.BlockFacts.air?(block)

    case if(empty?, do: Rules.rule_run(state, %{actions: [action]}), else: {state, nil}) do
      {state, %{results: [1]}} ->
        GameEvents.emit_at(:block_place, target)
        entry = state.containers.entries[position]

        state
        |> put_dispenser_slot(position, entry, slot, shrink(elem(entry.slots, slot)))
        |> dispensed_events(position, step, 1000)

      {state, _} ->
        with :none <- dress(state, position, entry, slot, step),
             do: dispensed_events(state, position, step, 1001)
    end
  end

  # Shears and a brush are used on the first mob in front that takes them
  # (`ShearsDispenseItemBehavior`, the brush's on an armadillo), and wear as
  # in a hand; they fail on anything else. Shears first take a full hive's
  # honeycomb and cut leads (VMC-043j2).
  defp dispense_item(state, :mob_tool, {x, y, z} = position, entry, slot, {dx, dy, dz} = step) do
    tool = elem(entry.slots, slot)
    front = {x + dx, y + dy, z + dz}

    with true <- tool.item_id == @shears,
         {:ok, state} <- shear_front(state, front) do
      GameEvents.emit_at(:shear, front)
      {worn, _broken} = Valimc.Living.Durability.hurt_and_break(tool, 1, false)

      state
      |> put_dispenser_slot(position, state.containers.entries[position], slot, worn)
      |> dispensed_events(position, step, 1000)
    else
      _ -> mob_tool(state, position, entry, slot, step)
    end
  end

  # A chest goes on the first tame mob in front that carries one and has none,
  # else it drops.
  defp dispense_item(state, :saddlebag, {x, y, z} = position, entry, slot, {dx, dy, dz} = step) do
    front = {x + dx, y + dy, z + dz}

    loaded =
      Enum.find_value(mobs_in(state.entities.store, front), fn {id, _} ->
        with true <- Saddlebags.bare?(state, id),
             {:ok, state} <- Saddlebags.load(state, id, [{-1, true}]),
             do: state,
             else: (_ -> nil)
      end)

    if loaded do
      loaded
      |> put_dispenser_slot(position, entry, slot, shrink(elem(entry.slots, slot)))
      |> dispensed_events(position, step, 1000)
    else
      dispense_item(state, :drop, position, entry, slot, step)
    end
  end

  # Shulker boxes, powder snow, glowstone on an anchor and water on dirt
  # (VMC-034z): one change of the block in front (`Dispensing.change/5`).
  defp dispense_item(state, kind, position, entry, slot, step)
       when kind in [:shulker_box, :snow, :charge, :mud] do
    stack = elem(entry.slots, slot)
    {x, y, z} = target = front(position, step)
    block = Rules.hopper_block(state, target) || 0
    below = Rules.hopper_block(state, {x, y - 1, z}) || 0

    with %{} = change <- Dispensing.change(kind, stack, step, block, below),
         true <- kind != :shulker_box or roomy?(state, target, change.block),
         action = {:edit, target, block, change.block, nil, [:updates]},
         {state, %{results: [result]}} when result > 0 <-
           Rules.rule_run(state, %{actions: [action]}) do
      at = if change.at == :front, do: target, else: position
      {sound, volume, pitch} = change.sound
      Valimc.World.Sounds.play(at, sound, :block, volume, pitch)
      GameEvents.emit_at(change.event, at, nil, change.block)
      if kind == :mud, do: splashes(position)
      entry = state.containers.entries[position]

      state =
        if change.left,
          do: with_remainder(state, position, entry, slot, ItemStack.new(change.left), step),
          else: put_dispenser_slot(state, position, entry, slot, shrink(stack))

      state
      |> given_data(target, change.block, stack)
      |> dispensed_events(position, step, 1000)
    else
      :drop ->
        state = dispense_item(state, :drop, position, entry, slot, step)
        # A bucket and a bottle hand the item to the plain behaviour, which
        # says so itself.
        if kind == :charge, do: state, else: dispensed_events(state, position, step, 1000)

      _ ->
        dispensed_events(state, position, step, 1001)
    end
  end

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
    block = Rules.hopper_block(state, front) || 0

    with true <- Beehive.full?(block),
         {:ok, stacks} <-
           Valimc.Blocks.Loot.block_drops(
             "minecraft:harvest/beehive",
             :rand.uniform(1 <<< 62),
             front,
             %{state: block, entity: true}
           ),
         {:ok, state} <- empty_hive(state, front) do
      Valimc.World.Sounds.play(front, "minecraft:block.beehive.shear", :block)

      if Valimc.World.GameRules.get(:block_drops),
        do: {:ok, adopt_dispensed(state, Enum.map(stacks, &ItemDrop.pop(front, &1)))},
        else: {:ok, state}
    else
      _ -> Leashes.shear_off(state, front)
    end
  end

  # `releaseBeesAndResetHoneyLevel` with no player: the bees come out as they
  # would by themselves.
  defp empty_hive(state, target) do
    case Rules.rule_run(state, %{actions: [{:shear, target, 0}]}) do
      {state, %{results: [1]}} -> {:ok, Hives.empty(state, target, nil, :released)}
      _ -> :none
    end
  end

  defp mob_tool(state, position, entry, slot, step) do
    front = front(position, step)
    tool = elem(entry.slots, slot)

    case Mobs.offered(state, front, tool, &match?(%{hand: {:wear, _}}, &1)) do
      nil ->
        dispensed_events(state, position, step, 1001)

      {state, %{hand: {:wear, n}}} ->
        {worn, _broken} = Valimc.Living.Durability.hurt_and_break(tool, n, false)
        if tool.item_id == @shears, do: GameEvents.emit_at(:shear, front)

        state
        |> put_dispenser_slot(position, entry, slot, worn)
        |> dispensed_events(position, step, 1000)
    end
  end

  defp set_fire(state, position, slot, step) do
    front = front(position, step)
    bare = Rules.hopper_block(state, front) in [nil, 0]

    case Rules.rule_run(state, %{actions: [{:ignite, front}]}) do
      {state, %{results: [result]} = outcome} when result >= 0 ->
        # TNT lit says so itself.
        if result > 0 and outcome.primed == [],
          do: GameEvents.emit_at(if(bare, do: :block_place, else: :block_change), front)

        entry = state.containers.entries[position]

        {worn, _broken} =
          Valimc.Living.Durability.hurt_and_break(elem(entry.slots, slot), 1, false)

        state
        |> put_dispenser_slot(position, entry, slot, worn)
        |> dispensed_events(position, step, 1000)

      {state, _} ->
        dispensed_events(state, position, step, 1001)
    end
  end

  # One of the stack into the first sulfur cube in front that takes it.
  defp swallow(state, position, entry, slot, step) do
    stack = elem(entry.slots, slot)

    with %{} = state <- Cubes.feed(state, front(position, step), stack) do
      state
      |> put_dispenser_slot(position, state.containers.entries[position], slot, shrink(stack))
      |> dispensed_events(position, step, 1000)
    end
  end

  defp front({x, y, z}, {dx, dy, dz}), do: {x + dx, y + dy, z + dz}

  # `Direction.toYRot`; up and down are west's opposite.
  defp turn({0, 0, 1}), do: 0.0
  defp turn({-1, 0, 0}), do: 90.0
  defp turn({0, 0, -1}), do: 180.0
  defp turn(_step), do: 270.0

  defp dispensed_point(_state, _type, {x, y, z}, 1), do: {:ok, {x + 0.5, y * 1.0, z + 0.5}}

  defp dispensed_point(state, type, cell, _dy),
    do: Creation.point(type, cell, &read_block(state, &1))

  @doc """
  The body of what `stack` is when it is shot without anyone shooting it
  (`ProjectileItem.asProjectile`), by its dispenser `config`; still at rest.
  """
  def projectile(stack, config) do
    body =
      if config.entity == "minecraft:firework_rocket",
        do: Valimc.Entity.FireworkRocket.new(nil, stack, true),
        else: Projectile.new(config.entity, nil, stack)

    # `ArrowItem.asProjectile`: a dispensed arrow may be picked up.
    if Projectile.arrow?(config.entity),
      do: %{body | data: %{body.data | pickup: :allowed}},
      else: body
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

  # A mob in front puts the slot's item on, or `:none` does.
  defp dress(state, {x, y, z} = position, entry, slot, {dx, dy, dz} = step) do
    stack = elem(entry.slots, slot)
    cell = {x + dx, y + dy, z + dz}
    name = Valimc.Protocol.ItemTypes.item(stack.item_id)["name"]

    case dressed(state.entities.store, cell, stack, name) do
      {:ok, store} ->
        state
        |> put_dispenser_slot(position, entry, slot, shrink(stack))
        |> put_entities(store)
        |> dispensed_events(position, step, 1000)

      :none ->
        dress_player(state, position, entry, slot, step, cell)
    end
  end

  # Its session puts it on in this frame.
  defp dress_player(state, position, entry, slot, step, {cx, cy, cz}) do
    stack = elem(entry.slots, slot)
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

      %{state | sibling_effects: state.sibling_effects ++ [effect]}
      |> put_dispenser_slot(position, entry, slot, shrink(stack))
      |> dispensed_events(position, step, 1000)
    else
      :none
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

  # `consumeWithRemainder`: the stack shrinks; a last one becomes the
  # remainder, else the remainder goes into the dispenser or drops.
  defp with_remainder(state, position, entry, slot, remainder, step) do
    stack = elem(entry.slots, slot)

    case shrink(stack) do
      nil ->
        put_dispenser_slot(state, position, entry, slot, remainder)

      left ->
        slots = put_elem(entry.slots, slot, left)
        {slots, rest} = Dispensing.insert(slots, remainder)
        entries = Map.put(state.containers.entries, position, %{entry | slots: slots})
        state = commit_dispenser_entries(state, entries)

        if rest,
          do:
            state
            |> spawn_dispensed(position, step, rest)
            |> dispensed_events(position, step, 1000),
          else: state
    end
  end

  defp put_dispenser_slot(state, position, entry, slot, stack) do
    entries =
      Map.put(state.containers.entries, position, %{
        entry
        | slots: put_elem(entry.slots, slot, stack)
      })

    commit_dispenser_entries(state, entries)
  end

  defp commit_dispenser_entries(state, entries) do
    case Rules.put_container_entries(state.containers, entries) do
      {:ok, containers, content} -> containers_moved(%{state | containers: containers}, content)
      {:error, _} -> state
    end
  end

  # `DefaultDispenseItemBehavior`: one item flies out.
  defp drop_item(state, position, entry, slot, step, event) do
    stack = elem(entry.slots, slot)

    state
    |> put_dispenser_slot(position, entry, slot, shrink(stack))
    |> spawn_dispensed(position, step, %{stack | count: 1})
    |> dispensed_events(position, step, event)
  end

  # `spawnItem`: one item out of the front, with its random push.
  defp spawn_dispensed(state, position, step, stack) do
    {{x, y, z}, velocity} = Dispensing.drop(position, step, &:rand.uniform/0)

    record = %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: stack,
      motion: %Valimc.Entity.ItemMotionState{velocity: velocity, pickup_delay: 0}
    }

    adopt_dispensed(state, [record])
  end

  # What comes out over the section's border is the next one's.
  defp adopt_dispensed(state, records) do
    records
    |> Enum.group_by(&route_of(state, {floor(&1.x), floor(&1.y), floor(&1.z)}))
    |> Enum.reduce(state, fn {key, records}, state ->
      cond do
        key != state.key -> sibling_effect(state, key, {:entities, nil, records})
        planning?(state) -> update_in(state.entities.dropped, &(&1 ++ records))
        true -> adopt_drops(state, records)
      end
    end)
  end

  # Its sound (`event`) and its smoke toward its front (`playAnimation`).
  defp dispensed_events(state, position, step, event),
    do:
      dispense_events(state, [
        {position, event, 0},
        {position, 2000, Dispensing.face(step)}
      ])

  defp dispense_events(state, events), do: Rules.release_effect(state, {:level_events, events})

  # A sibling section's hoppers' inserts into this section's containers
  # (VMC-049a); what no longer fits drops at the container, never lost.
  def hopper_inserts(state, [{target, stack, side, _}] = inserts) do
    case joined_chest(state, target) do
      {:ok, view} ->
        {view, rest, _} =
          Valimc.Blocks.ItemTransfer.add(view, stack, side, Rules.hopper_block(state, target))

        updates =
          Map.new(Containers.chest_parts(view), fn {at, slots} ->
            {at, %{Rules.container_entry(state, at) | slots: slots}}
          end)

        {own, foreign} =
          Enum.split_with(updates, fn {at, _} -> route_of(state, at) == state.key end)

        with {:ok, containers, content} <-
               Rules.put_container_entries(state.containers, Map.new(own)),
             {:ok, state} <- foreign_containers(state, Map.new(foreign)) do
          state = containers_moved(%{state | containers: containers}, content)

          spill_hopper_items(state, if(rest, do: [{target, rest}], else: []))
        else
          _ -> spill_hopper_items(state, [{target, stack}])
        end

      _ ->
        plain_hopper_inserts(state, inserts)
    end
  end

  def hopper_inserts(state, inserts), do: plain_hopper_inserts(state, inserts)

  defp plain_hopper_inserts(state, inserts) do
    {entries, spilled} =
      Valimc.World.Hoppers.receive(
        state.containers.entries,
        inserts,
        &Rules.hopper_block(state, &1),
        state.hopper_ticked
      )

    {state, spilled} =
      case Rules.put_container_entries(state.containers, entries) do
        {:ok, containers, content} ->
          {containers_moved(%{state | containers: containers}, content), spilled}

        {:error, _} ->
          {state, for({position, stack, _, _} <- inserts, do: {position, stack})}
      end

    spill_hopper_items(state, spilled)
  end

  defp spill_hopper_items(state, spilled) do
    records =
      for {{x, y, z}, stack} <- spilled,
          do: %{
            uuid: :crypto.strong_rand_bytes(16),
            x: x + 0.5,
            y: y + 0.5,
            z: z + 0.5,
            stack: stack
          }

    cond do
      records == [] ->
        state

      planning?(state) ->
        %{state | entities: %{state.entities | dropped: state.entities.dropped ++ records}}

      true ->
        adopt_drops(state, records)
    end
  end

  def joined_chest(state, at) do
    with block when is_integer(block) <- Rules.hopper_block(state, at),
         true <- Valimc.Blocks.Chest.ordinary?(block),
         [_, _] = parts <-
           Valimc.Blocks.Chest.positions(block, at, &Rules.hopper_block(state, &1)),
         do: Containers.chest_view(parts, &Rules.container_entry(state, &1)),
         else: (_ -> :none)
  end

  # Container entries of sibling sections replaced: `{:ok, state}` with the
  # effects, which the group applies in order once the section's call returns,
  # and the siblings as those leave them, which a later change in the call
  # starts from. All or none.
  def foreign_containers(state, entries) do
    entries
    |> Enum.group_by(fn {at, _} -> route_of(state, at) end)
    |> Enum.reduce_while({:ok, state}, fn {key, entries}, {:ok, acc} ->
      original = acc.siblings[key].containers

      case Rules.put_container_entries(original, Map.new(entries)) do
        {:ok, ^original, []} ->
          {:cont, {:ok, acc}}

        {:ok, next, content} ->
          effect = {key, {:container_entries, original, next, content}}
          siblings = Map.update!(acc.siblings, key, &%{&1 | containers: next})

          {:cont,
           {:ok, %{acc | siblings: siblings, sibling_effects: acc.sibling_effects ++ [effect]}}}

        error ->
          {:halt, error}
      end
    end)
  end

  # Viewers and permits learn of containers whose contents moved.
  def containers_moved(state, []), do: state

  def containers_moved(state, content) do
    state = %{
      state
      | permits:
          Permits.invalidate(state.permits, Map.new(content, &{&1, nil}), [:mining, :placement])
    }

    state = Rules.release_now(state, Enum.map(Enum.reverse(content), &{:container_changed, &1}))

    # A chiseled bookshelf a hopper or dropper filled or emptied shows its
    # slots (VMC-032c6b, `updateState`).
    Enum.reduce(content, state, fn position, state ->
      if match?(%{kind: :chiseled_bookshelf}, state.containers.entries[position]),
        do: Rules.bookshelf_state(state, position),
        else: state
    end)
  end
end
