defmodule Valimc.World.ContainerSpills do
  @moduledoc """
  A broken container's stacks scatter as item entities, in the same commit as
  its block change. A shulker box's stay inside it instead (VMC-032c2): the
  box drops as its item holding them, as its loot table copies its block
  entity's `container` (`ShulkerBoxBlock.getDrops`), or as a creative
  player's break drops a filled one (`playerWillDestroy`).

  A furnace, smoker or blast furnace (VMC-032c5) spills its three slots as a
  chest does and pays out its stored recipes' experience as orbs at the
  block's centre (`AbstractFurnaceBlockEntity.preRemoveSideEffects`), in
  survival and creative alike. A named container's block loot carries its
  name (`copy_components` of `minecraft:custom_name`).

  A jukebox (VMC-032c6a) pops its disc out above it (`popOutTheItem`); a
  decorated pot spills its stack as a chest does, and drops as its item with
  its sides, or, cracked, as its sherds (`DecoratedPotBlock.getDrops`). A
  lectern (VMC-032c6c) drops its book above its front half.
  """
  alias Valimc.Blocks.BlockEntityTypes, as: Types

  alias Valimc.Blocks.{
    Beehive,
    BlockData,
    CookingAwards,
    DecoratedPot,
    Jukebox,
    Lectern,
    ShulkerBox
  }

  alias Valimc.Entity.{ContainerScatter, ExperienceOrbs, ItemMotionState, Store}
  alias Valimc.Protocol.ItemStack

  @custom_name "minecraft:custom_name"

  @doc """
  Add what the `removed` entries release to `items`. `drop` says how a shulker
  box goes: `:loot` (the default) pops the box with its contents as block
  loot does; `:creative` drops a box that holds anything at its centre and an
  empty one not at all.
  """
  def add(items, key, removed, drop \\ :loot) when drop in [:loot, :creative] do
    Enum.reduce_while(removed, {:ok, items}, fn %{position: position, entry: entry} = gone,
                                                {:ok, current} ->
      result =
        case entry do
          %{kind: :shulker_box} ->
            shulker_box(current, key, position, gone.block, entry, drop)

          %{kind: :jukebox, slots: {disc}} ->
            eject(current, key, position, disc, Jukebox.playlist_mode?(gone.block))

          # A lectern's book drops above its front half (VMC-032c6c).
          %{kind: :lectern, slots: {book}} ->
            lectern(current, key, position, gone.block, book)

          %{slots: slots} ->
            release(current, key, position, Tuple.to_list(slots))

          %{brewing: brewing} ->
            release(current, key, position, Tuple.to_list(brewing.slots))

          # A campfire's four (VMC-032c6d, `preRemoveSideEffects`).
          %{campfire: campfire} ->
            release(current, key, position, Tuple.to_list(campfire.slots))

          %{cooking: cooking, recipes: recipes} ->
            with {:ok, next} <- release(current, key, position, Tuple.to_list(cooking.slots)),
                 do: experience(next, key, position, recipes)
        end

      case result do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  # Each stored recipe's `amount * experience`, the fraction by chance, as
  # orbs at the block's centre (`getRecipesToAwardAndPopExperience`).
  defp experience(items, _key, _position, recipes) when map_size(recipes) == 0,
    do: {:ok, items}

  defp experience(items, key, position, recipes) do
    draws =
      Map.new(recipes, fn {name, _} ->
        <<sample::24>> = :crypto.strong_rand_bytes(3)
        {name, sample}
      end)

    with {:ok, orbs} <- cooking_orbs(position, recipes, draws) do
      Enum.reduce_while(orbs, {:ok, items}, fn orb, {:ok, current} ->
        case Store.create_record(current, key, orb) do
          {:ok, next, _} -> {:cont, {:ok, next}}
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc """
  The orb records a removed furnace at `position` pays out for its stored
  `recipes` (uses by recipe), with each recipe's fraction drawn from `draws`
  (unsigned 24-bit `nextFloat` samples, `CookingAwards.plan/2`): at the
  block's centre (`Vec3.atCenterOf`), each recipe awarded on its own.
  """
  def cooking_orbs({x, y, z}, recipes, draws) do
    with {:ok, award} <- CookingAwards.plan(recipes, draws),
         do: {:ok, ExperienceOrbs.award({x + 0.5, y + 0.5, z + 0.5}, award)}
  end

  @doc """
  A jukebox's disc popped out above it (`popOutTheItem`): at `eject_at`'s
  spread, or `over?` the container on it, moving as a new item entity sets out, with the default pickup
  delay. `{:ok, items}`.
  """
  def eject(items, key, position, disc, over? \\ false)
  def eject(items, _key, _position, nil, _over?), do: {:ok, items}

  def eject(items, key, position, disc, over?) do
    {x, y, z} =
      if over?,
        do: Jukebox.eject_over(position),
        else: Jukebox.eject_at(position, {float(), float()})

    record = %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: disc,
      motion: %ItemMotionState{
        velocity: {uniform() * 0.2 - 0.1, 0.2, uniform() * 0.2 - 0.1},
        pickup_delay: 10
      }
    }

    with {:ok, next, _} <- Store.create_record(items, key, record), do: {:ok, next}
  end

  # `LecternBlockEntity.preRemoveSideEffects`: a new item entity's motion and
  # the default pickup delay, when the block showed its book.
  defp lectern(items, _key, _position, _block, nil), do: {:ok, items}

  defp lectern(items, key, position, block, book) do
    if Lectern.lectern?(block) and Lectern.has_book?(block) do
      {x, y, z} = Lectern.drop_at(position, block)

      record = %{
        uuid: :crypto.strong_rand_bytes(16),
        x: x,
        y: y,
        z: z,
        stack: book,
        motion: %ItemMotionState{
          velocity: {uniform() * 0.2 - 0.1, 0.2, uniform() * 0.2 - 0.1},
          pickup_delay: 10
        }
      }

      with {:ok, next, _} <- Store.create_record(items, key, record), do: {:ok, next}
    else
      {:ok, items}
    end
  end

  # `nextFloat`: 24 random bits.
  defp float, do: (:rand.uniform(16_777_216) - 1) / 16_777_216

  @doc """
  The block loot a player's break pops, as the `removed` entries' block
  entities make it: without the shulker box items those entries drop
  themselves (one record of each box's item, which the box's loot table
  yields once), with a named container's name and a preserved block entity's
  copied components on its own item, and with a
  decorated pot's sides on its item or, broken cracked, as its sherds in
  place of the bricks the loot evaluated (`MiningLoot`). A hive's item has its
  bees only where the tool `keeps_bees` (Silk Touch, whose loot copies them).
  """
  def loot(records, removed, keeps_bees \\ false) do
    Enum.reduce(removed, records, fn
      %{entry: %{kind: :decorated_pot, sides: sides}}, acc ->
        pot_loot(acc, sides)

      %{entry: %{kind: :shulker_box}, block: block}, acc ->
        item = ShulkerBox.item(block)

        case Enum.find_index(acc, &match?(%{stack: %{item_id: ^item}}, &1)) do
          nil -> acc
          index -> List.delete_at(acc, index)
        end

      # A preserved compound (a banner's, a head's; VMC-005d): the components
      # its loot table copies, on its own item.
      %{entry: %{compound: tag}, block: block}, acc ->
        item = BlockData.item(block)
        include = copies(block)
        copied = include != [] and (keeps_bees or not Beehive.hive?(block))

        case copied and Enum.find_index(acc, &match?(%{stack: %{item_id: ^item}}, &1)) do
          index when is_integer(index) ->
            type = Types.type_name(Types.type_id(block))

            List.update_at(
              acc,
              index,
              &%{&1 | stack: BlockData.copied(&1.stack, type, tag, include)}
            )

          _ ->
            acc
        end

      %{entry: %{name: name}, block: block}, acc ->
        item = BlockData.item(block)

        case @custom_name in copies(block) and Enum.find_index(acc, &unnamed?(&1.stack, item)) do
          index when is_integer(index) ->
            List.update_at(acc, index, &%{&1 | stack: named(&1.stack, name)})

          _ ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  @pot Valimc.Protocol.Data.item("decorated_pot")
  @brick Valimc.Protocol.Data.item("brick")

  defp pot_loot(records, sides) do
    case Enum.find_index(records, &match?(%{stack: %{item_id: @pot}}, &1)) do
      nil ->
        # The four bricks stand for the sides: each becomes its sherd, in
        # order, or goes where the pot has no side.
        {kept, _, _} =
          Enum.reduce(records, {[], DecoratedPot.sherds(sides), 0}, fn
            %{stack: %{item_id: @brick, count: 1}} = record, {acc, sherds, seen} when seen < 4 ->
              case sherds do
                [sherd | rest] -> {[%{record | stack: sherd} | acc], rest, seen + 1}
                [] -> {acc, [], seen + 1}
              end

            record, {acc, sherds, seen} ->
              {[record | acc], sherds, seen}
          end)

        Enum.reverse(kept)

      index ->
        List.update_at(records, index, &%{&1 | stack: DecoratedPot.drop_item(&1.stack, sides)})
    end
  end

  # The components the block's loot table copies from its block entity.
  defp copies(block) do
    case Valimc.Blocks.MiningLoot.table(block) do
      nil -> []
      table -> Valimc.Blocks.Loot.copies(table)
    end
  end

  defp unnamed?(%ItemStack{item_id: item, components: components}, item),
    do: not Map.has_key?(components, @custom_name)

  defp unnamed?(_, _), do: false

  defp named(stack, name),
    do: ItemStack.normalize(%{stack | components: Map.put(stack.components, @custom_name, name)})

  # A creative break drops a filled box at its centre, moving as
  # `new ItemEntity(level, x, y, z, stack)` sets out, with the default pickup
  # delay; an empty one drops nothing.
  defp shulker_box(items, key, {x, y, z}, block, entry, :creative) do
    if ShulkerBox.component(entry.slots) == nil do
      {:ok, items}
    else
      record = %{
        uuid: :crypto.strong_rand_bytes(16),
        x: x + 0.5,
        y: y + 0.5,
        z: z + 0.5,
        stack: ShulkerBox.drop(block, entry),
        motion: %ItemMotionState{
          velocity: {uniform() * 0.2 - 0.1, 0.2, uniform() * 0.2 - 0.1},
          pickup_delay: 10
        }
      }

      with {:ok, next, _} <- Store.create_record(items, key, record), do: {:ok, next}
    end
  end

  defp shulker_box(items, key, position, block, entry, :loot) do
    record = Valimc.Entity.ItemDrop.pop(position, ShulkerBox.drop(block, entry))

    with {:ok, next, _} <- Store.create_record(items, key, record),
         do: {:ok, next}
  end

  @doc "Admit one native furnace fuel remainder into the enclosing joint proposal."
  def add_remainder(items, _key, _position, []), do: {:ok, items}
  def add_remainder(items, key, position, [stack]), do: release(items, key, position, [stack])
  def add_remainder(_, _, _, _), do: {:error, :invalid_cooking_remainder}

  @doc "Admit `stacks` dropped at a block's corner (`Containers.dropItemStack`): a campfire's cooked results."
  def add_drops(items, key, position, stacks) when is_list(stacks),
    do: release(items, key, position, stacks)

  defp release(items, key, position, stacks) do
    Enum.reduce_while(stacks, {:ok, items}, fn
      nil, acc ->
        {:cont, acc}

      stack, {:ok, current} ->
        with {:ok, piles} <-
               ContainerScatter.plan(
                 position,
                 stack.count,
                 {uniform(), uniform(), uniform()},
                 draws(stack.count, [])
               ),
             {:ok, next} <- admit(current, key, stack, piles) do
          {:cont, {:ok, next}}
        else
          error -> {:halt, error}
        end
    end)
  end

  @doc "The item records `stack` scatters into from a container at `position`."
  def scatter(position, stack) do
    seeds = {uniform(), uniform(), uniform()}

    case ContainerScatter.plan(position, stack.count, seeds, draws(stack.count, [])) do
      {:ok, piles} -> Enum.map(piles, &pile_record(stack, &1))
      _ -> []
    end
  end

  defp pile_record(stack, pile) do
    {x, y, z} = pile.position

    %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: %{stack | count: pile.count},
      motion: %ItemMotionState{velocity: pile.velocity, pickup_delay: pile.pickup_delay}
    }
  end

  defp admit(items, key, stack, piles) do
    Enum.reduce_while(piles, {:ok, items}, fn pile, {:ok, current} ->
      case Store.create_record(current, key, pile_record(stack, pile)) do
        {:ok, next, _} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  defp draws(0, acc), do: Enum.reverse(acc)

  defp draws(remaining, acc) do
    size = :rand.uniform(21) - 1
    velocities = {uniform(), uniform(), uniform(), uniform(), uniform(), uniform()}
    draws(max(0, remaining - size - 10), [{size, velocities} | acc])
  end

  defp uniform, do: (:rand.uniform(9_007_199_254_740_992) - 1) / 9_007_199_254_740_992
end
