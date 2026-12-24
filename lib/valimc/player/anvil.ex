defmodule Valimc.Player.Anvil do
  @moduledoc """
  A player's anvil, grindstone, smithing table, cartography table, loom and
  stonecutter menus (VMC-038b and c, VMC-051d2, VMC-051f1, VMC-034p:
  `AnvilMenu`, `GrindstoneMenu`, `SmithingMenu`, `CartographyTableMenu`,
  `LoomMenu`, `StonecutterMenu`), in the session the group hosts. The inputs
  (two, a smithing table's and a loom's three, a stonecutter's one) are the
  player's menu inputs (`Inventory.payments`: saved with the inventory,
  given back or dropped when the menu closes); clicks on them and the
  inventory go through the one click engine; the result is derived from the inputs (`Valimc.Menus.Anvil`) and taken here.

  Taking an anvil's result pays its cost in levels (creative players pay
  none), uses up the input and the addition (or just the repair materials
  it used), and with a chance of 12% wears the anvil a step (chipped,
  damaged, gone) with its sound; a rename (`rename_item`) changes the
  result. Taking a grindstone's result uses up both inputs and leaves
  experience orbs at the grindstone. Taking a smithing table's result
  (`Valimc.Menus.Smithing`: a netherite upgrade or a trim) uses one of each
  input. A cartography table's (`Valimc.Menus.Cartography`), a loom's
  (`Valimc.Menus.Loom`, for the pattern a button chose) and a stonecutter's
  (`Valimc.Menus.Stonecutter`, for the recipe chosen) are taken by the click
  engine, as a crafting grid's is. The inputs, the result and the levels
  change in one session callback, in the player's state.
  """
  alias Valimc.Data.Blocks
  alias Valimc.Entity.ExperienceOrbs
  alias Valimc.Menus.{Anvil, Cartography, Click, Inventory, Loom, Menu, Stonecutter}
  alias Valimc.Menus.Packets, as: MenuPackets
  alias Valimc.Player.{Experience, Items, ItemUse, Mining, Statistics}
  alias Valimc.Protocol.{Packets, Wire}

  import Bitwise, only: [<<<: 2]
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @anvils ["anvil", "chipped_anvil", "damaged_anvil"]

  # Results the click engine takes: their window slot and sound.
  @taken %{
    cartography: {2, "minecraft:ui.cartography_table.take_result"},
    loom: {3, "minecraft:ui.loom.take_result"},
    stonecutter: {1, "minecraft:ui.stonecutter.take_result"}
  }

  @inputs %{smithing: {nil, nil, nil}, loom: {nil, nil, nil}, stonecutter: {nil}}

  @doc "Open the workstation `kind` (`:anvil`, `:loom` and the like) at `position`."
  def open(state, kind, position, owner, sequence) do
    id = rem(state.table_counter, 127) + 1

    inputs = Map.get(@inputs, kind, {nil, nil})

    inventory =
      state.inventory
      |> Inventory.cancel_drag()
      |> Map.update!(:payments, &(&1 || inputs))
      |> Inventory.advance()

    state = state |> ItemUse.stop_item_use() |> Mining.cancel_mining()
    block = Valimc.World.View.block(Valimc.World.View.new(state.player.dimension), position)

    menu = %{
      kind: kind,
      id: id,
      position: position,
      owner: owner,
      block: block,
      name: nil,
      choice: fresh(kind),
      outcome: nil
    }

    state = %{state | inventory: inventory, table_menu: menu, table_counter: id}
    send_packets(state, [Packets.ack(sequence), MenuPackets.open_workstation(id, kind)])
    state |> outcome() |> sync()
  end

  defp fresh(:loom), do: Loom.fresh()
  defp fresh(:stonecutter), do: Stonecutter.fresh()
  defp fresh(_kind), do: nil

  # The result and its cost for the inputs now.
  defp outcome(%{table_menu: %{kind: :anvil} = menu, inventory: inventory} = state) do
    {input, addition} = inventory.payments
    outcome = Anvil.result(input, addition, menu.name, inventory.infinite_materials)

    if menu.outcome == nil or outcome.cost != menu.outcome.cost,
      do: send_packets(state, [MenuPackets.property(menu.id, 0, outcome.cost)])

    %{state | table_menu: %{menu | outcome: outcome}}
  end

  defp outcome(%{table_menu: %{kind: :grindstone} = menu, inventory: inventory} = state) do
    {input, addition} = inventory.payments
    %{state | table_menu: %{menu | outcome: %{result: Anvil.grind(input, addition)}}}
  end

  defp outcome(%{table_menu: %{kind: :smithing} = menu, inventory: inventory} = state) do
    {template, base, addition} = inventory.payments
    result = Valimc.Menus.Smithing.result(template, base, addition)
    %{state | table_menu: %{menu | outcome: %{result: result}}}
  end

  defp outcome(%{table_menu: %{kind: :cartography} = menu, inventory: inventory} = state) do
    {map, addition} = inventory.payments
    %{state | table_menu: %{menu | outcome: %{result: Cartography.result(map, addition)}}}
  end

  defp outcome(%{table_menu: %{kind: :loom, outcome: nil} = menu} = state),
    do: offer(state, menu.choice)

  defp outcome(%{table_menu: %{kind: :loom} = menu, inventory: inventory} = state),
    do: offer(state, Loom.slots_changed(menu.choice, inventory.payments))

  defp outcome(%{table_menu: %{kind: :stonecutter} = menu, inventory: inventory} = state),
    do: offer(state, Stonecutter.slots_changed(menu.choice, elem(inventory.payments, 0)))

  # The pattern or recipe chosen is a data slot.
  defp offer(%{table_menu: menu, inventory: inventory} = state, choice) do
    index = elem(choice, 0)

    if menu.outcome == nil or index != elem(menu.choice, 0),
      do: send_packets(state, [MenuPackets.property(menu.id, 0, index)])

    result =
      if menu.kind == :loom,
        do: Loom.result(choice, inventory.payments),
        else: Stonecutter.result(choice, elem(inventory.payments, 0))

    %{
      state
      | table_menu: %{
          menu
          | choice: choice,
            outcome: %{result: result, inputs: inventory.payments}
        }
    }
  end

  @doc "A loom's button, the pattern to put on the banner, or a stonecutter's, the recipe to cut by."
  def choose(%{table_menu: %{kind: :loom} = menu, inventory: inventory} = state, button) do
    case Loom.choose(menu.choice, inventory.payments, button) do
      {:ok, choice} -> state |> offer(choice) |> sync()
      :error -> state
    end
  end

  def choose(%{table_menu: %{kind: :stonecutter} = menu} = state, button) do
    case Stonecutter.choose(menu.choice, button) do
      {:ok, choice} -> state |> offer(choice) |> sync()
      :error -> state
    end
  end

  @doc "The menu's slots and cursor, sent again."
  def sync(state) do
    inventory = Inventory.advance(state.inventory)
    state = %{state | inventory: inventory}
    menu = state.table_menu

    send_packets(state, [
      MenuPackets.workstation_inventory(menu.id, inventory, menu.outcome.result),
      Packets.cursor(inventory.carried)
    ])

    state
  end

  @doc "A click in the menu: the result's own, or the engine's for the rest."
  def click(%{table_menu: %{kind: kind} = menu} = state, %{slot: slot} = click)
      when (kind == :smithing and slot == 3) or (kind in [:anvil, :grindstone] and slot == 2) do
    result = menu.outcome.result

    cond do
      result == nil or not takeable?(state) ->
        sync(state)

      click.action == :pickup and click.button in [0, 1] and state.inventory.carried == nil ->
        # A shift-clicked smithing result does not count: vanilla counts the
        # stack left in its slot, which is empty by then.
        if kind == :smithing, do: Statistics.crafted(state, result.item_id, result.count)

        state
        |> smithed()
        |> put_inventory(%{state.inventory | carried: result})
        |> taken()

      click.action == :quick_move ->
        case Inventory.pickup_stack(state.inventory, result) do
          {:ok, inventory, nil, _} -> state |> smithed() |> put_inventory(inventory) |> taken()
          _ -> sync(state)
        end

      true ->
        sync(state)
    end
  end

  def click(%{table_menu: %{choice: choice} = open, inventory: before} = state, click) do
    menu = %Menu{kind: open.kind, choice: choice}

    case Click.plan(menu, nil, before, click.action, click.slot, click.button) do
      {:ok, nil, inventory, drops} ->
        state =
          state
          |> sounded(click, inventory)
          |> cut(click, inventory, drops)
          |> thrown(click, inventory, drops)

        looks? = open.kind != :loom or Loom.looks?(click, before.payments, inventory.payments)
        state = if looks?, do: outcome(state), else: state

        if Click.again?(menu, before, state.inventory, click, drops),
          do: click(state, click),
          else: sync(state)

      {:error, _} ->
        sync(state)
    end
  end

  defp thrown(%{table_menu: %{kind: kind}} = state, click, inventory, drops) do
    case Items.drop(state, inventory, drops) do
      {:ok, state} ->
        # What of a stonecutter's shift click finds no room only falls.
        unless kind == :stonecutter and click.action == :quick_move and click.slot == 1,
          do: Statistics.threw(state, drops)

        state

      :error ->
        state
    end
  end

  # A result was taken: its sound, at most once a tick.
  defp sounded(%{table_menu: %{kind: kind} = menu} = state, click, inventory)
       when is_map_key(@taken, kind) do
    tick = Valimc.World.GameTick.current()
    {result, name} = @taken[kind]

    if taken?(click, result, state.inventory.payments, inventory.payments) and
         Map.get(menu, :sounded) != tick do
      {x, y, z} = menu.position

      packet =
        Valimc.World.Sounds.packet(
          name,
          :block,
          {x + 0.5, y + 0.5, z + 0.5},
          :rand.uniform(1 <<< 62)
        )

      Valimc.Player.Movement.broadcast_player_packet(state, packet)
      send_packets(state, [packet])
      %{state | table_menu: Map.put(menu, :sounded, tick)}
    else
      state
    end
  end

  defp sounded(state, _click, _inventory), do: state

  defp taken?(%{slot: result, action: action}, result, before, now) when action != :pickup_all,
    do: now != before

  # A double click gathers a loom's result too: a banner and a dye are gone.
  defp taken?(%{action: :pickup_all}, _, {banner, dye, _}, {left, over, _}),
    do: banner != left and dye != over

  defp taken?(_click, _result, _before, _now), do: false

  # `StonecutterMenu`'s result slot: what was cut counts, and its recipe is known.
  defp cut(%{table_menu: %{kind: :stonecutter} = menu} = state, click, next, drops) do
    {input} = state.inventory.payments

    case Stonecutter.cut(menu.choice, click, input, elem(next.payments, 0), drops) do
      {recipe, count} ->
        Statistics.crafted(state, recipe.result.item_id, count)
        Valimc.Player.RecipeBook.used(state, recipe.name, [input])

      nil ->
        state
    end
  end

  defp cut(state, _click, _inventory, _drops), do: state

  defp put_inventory(state, inventory), do: %{state | inventory: inventory}

  # `SmithingMenu.onTake`: the recipe used counts and is known.
  defp smithed(%{table_menu: %{kind: :smithing}, inventory: inventory} = state) do
    {template, base, addition} = inventory.payments

    case Valimc.Menus.Smithing.name(template, base, addition) do
      nil -> state
      name -> Valimc.Player.RecipeBook.used(state, name, [template, base, addition])
    end
  end

  defp smithed(state), do: state

  # `AnvilMenu.mayPickup`: the cost is due and payable.
  defp takeable?(%{table_menu: %{kind: :anvil, outcome: outcome}} = state) do
    outcome.cost > 0 and
      (state.inventory.infinite_materials or
         state.player.progression.experience.level >= outcome.cost)
  end

  defp takeable?(_state), do: true

  # `onTake`.
  defp taken(%{table_menu: %{kind: :anvil, outcome: outcome} = menu} = state) do
    {_input, addition} = state.inventory.payments
    infinite = state.inventory.infinite_materials

    state =
      if infinite do
        state
      else
        experience = Experience.add_levels(state.player.progression.experience, -outcome.cost)
        send_packets(state, [Valimc.Player.Packets.experience(experience)])
        put_in(state.player.progression.experience, experience)
      end

    inventory = %{state.inventory | payments: {nil, Anvil.taken(addition, outcome)}}
    state = %{state | inventory: inventory, table_menu: %{menu | name: nil}}
    state = if infinite, do: event(state, 1030), else: wear(state)
    state |> outcome() |> sync()
  end

  defp taken(%{table_menu: %{kind: :grindstone} = menu} = state) do
    {input, addition} = state.inventory.payments
    amount = Anvil.grind_experience([input, addition])
    {x, y, z} = menu.position

    if amount > 0 do
      {:ok, parts} = ExperienceOrbs.split(amount)
      orbs = ExperienceOrbs.orbs({x + 0.5, y + 0.5, z + 0.5}, parts)
      Items.spawn(state, orbs)
    end

    state = %{state | inventory: %{state.inventory | payments: {nil, nil}}}
    state |> event(1042) |> outcome() |> sync()
  end

  # `SmithingMenu.onTake`: one of each input goes, and the table's event.
  defp taken(%{table_menu: %{kind: :smithing}} = state) do
    inputs =
      state.inventory.payments
      |> Tuple.to_list()
      |> Enum.map(fn
        nil -> nil
        %{count: count} = stack when count > 1 -> %{stack | count: count - 1}
        _ -> nil
      end)
      |> List.to_tuple()

    state = %{state | inventory: %{state.inventory | payments: inputs}}
    state |> event(1044) |> outcome() |> sync()
  end

  # Taken in survival: one time in about eight the anvil wears a step.
  defp wear(%{table_menu: menu} = state) do
    view = Valimc.World.View.new(state.player.dimension)

    with true <- :rand.uniform() < 0.12,
         block_state when block_state != nil <- Valimc.World.View.block(view, menu.position),
         name when name in @anvils <- Blocks.name(Blocks.block_id(block_state)) do
      {next, event} =
        case name do
          "anvil" -> {"chipped_anvil", 1030}
          "chipped_anvil" -> {"damaged_anvil", 1030}
          _ -> {nil, 1029}
        end

      replacement =
        if next,
          do: Blocks.state(next, Map.new(Blocks.properties(block_state))),
          else: Blocks.default_state("air")

      _ =
        Valimc.Player.Sleep.write(
          state.player.dimension,
          %{menu.position => replacement},
          %{menu.position => block_state}
        )

      state = event(state, event)
      if next, do: state, else: Valimc.Player.Menus.close(state)
    else
      _ -> event(state, 1030)
    end
  end

  # The anvil's use (1030), break (1029) or the grindstone's (1042).
  defp event(state, type) do
    packet = Packets.level_event(type, state.table_menu.position, 0)
    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    send_packets(state, [packet])
    state
  end

  @doc "`ServerboundRenameItemPacket` (`setItemName`): the result's new name."
  def rename(%{table_menu: %{kind: :anvil} = menu} = state, payload) do
    {name, <<>>} = Wire.take_string(payload)

    case Anvil.valid_name(name) do
      nil -> state
      ^name when name == menu.name -> state
      valid -> %{state | table_menu: %{menu | name: valid}} |> outcome() |> sync()
    end
  end

  def rename(state, _payload), do: state
end
