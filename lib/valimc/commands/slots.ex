defmodule Valimc.Commands.Slots do
  @moduledoc """
  The slots of blocks and entities as commands name and reach them
  (`ItemAccessor`, `SlotSourceArgument`, `SlotArgument`, VMC-053q5): the
  arguments, and one call for each target to the process that owns it.
  """
  alias Valimc.Commands.{EntityData, Remote, Source, Targets}
  alias Valimc.Data.Grid
  alias Valimc.Menus.SlotRanges
  alias Valimc.Protocol.{ItemData, ItemStack}
  alias Valimc.Text
  alias Valimc.Text.{Error, Identifier, Reader}
  alias Valimc.World.Region

  # ## Arguments

  @doc """
  `SlotSourceArgument`: `{{name, slots}, reader}` of a range. Vanilla's pack names
  no slot source, and one written as data is not supported.
  """
  def parse(reader) do
    {name, after_name} = Reader.take_while(reader, &(&1 != ?\s))

    case SlotRanges.slots(name) do
      nil -> named(reader, "minecraft:slot_source", "Slot sources", fn _ -> nil end)
      slots -> {{name, slots}, after_name}
    end
  end

  @doc "`SlotArgument`: the number of a single slot."
  def parse_single(reader) do
    {name, after_name} = Reader.take_while(reader, &(&1 != ?\s))

    case SlotRanges.slots(name) do
      [slot] -> {slot, after_name}
      nil -> Error.fail_at!("slot.unknown", [name], after_name)
      _ -> Error.fail_at!("slot.only_single_allowed", [name], after_name)
    end
  end

  @doc """
  `ResourceOrIdArgument` of `registry`: what `find` gives for the id read, nil for
  one that does not exist. `what` names the elements in the refusal of one
  written as data.
  """
  def named(reader, registry, what, find) do
    if Reader.can_read?(reader) and Reader.peek(reader) in [?{, ?[, ?", ?'] do
      {_tag, reader} = Valimc.Text.Snbt.parse(reader)
      Error.throw!(Error.unsupported("#{what} written as data are not supported yet", reader))
    end

    {id, reader} = Identifier.read(reader)

    case find.(id) do
      nil -> Error.fail_at!("argument.resource_or_id.no_such_element", [id, registry], reader)
      found -> {found, reader}
    end
  end

  @doc "`ItemInput.createItemStack`: `count` of an item argument, nil for air."
  def stack!(input, count) do
    stack = %ItemStack{
      ItemStack.new(input.item, count)
      | components: input.components,
        removed: input.removed
    }

    max = ItemStack.max_stack_size(stack)
    if count > max, do: Error.fail!("arguments.item.overstacked", [input.item, max])
    if input.item == "minecraft:air", do: nil, else: stack
  end

  @doc "`ItemStack.getDisplayName`, of nothing too."
  def display_name(nil) do
    air = Text.append(Text.literal(""), Text.translatable("block.minecraft.air"))
    Text.translatable("chat.square_brackets", [air])
  end

  def display_name(stack), do: ItemData.display_name(stack)

  # ## Access

  @doc "What the argument of an `entity` or `block` names, checked as vanilla's providers do."
  def at("entity", selector, source), do: {:entity, Targets.required_any(source, selector)}

  def at("block", coordinates, source),
    do: {:block, source.dimension, Source.block_loaded!(source, coordinates)}

  @doc """
  `[{target, reply}]` of a `Valimc.Menus.SlotAccess` operation on each target, in
  order. A block that is no container fails as `no_container` names it; an entity
  that is gone meanwhile is left out.
  """
  def run(access, operation, no_container \\ "commands.item.target.not_a_container")

  def run({:block, dimension, {x, y, z} = position}, operation, no_container) do
    section = Grid.section(dimension, Grid.chunk_key(x, z))

    case EntityData.owned(section, &Region.slots(&1, {:block, position}, operation)) do
      {:ok, reply} -> [{position, reply}]
      {:error, :no_container} -> Error.fail!(no_container, [x, y, z])
      {:error, :no_slot} -> no_slot!(operation)
      # As vanilla, which runs past the container's last slot (`command.failed`).
      {:error, {:overflow, size}} -> raise "Index #{size} out of bounds for length #{size}"
      {:error, :unsupported} -> unsupported!()
      _ -> Error.fail!("argument.pos.unloaded")
    end
  end

  def run({:entity, targets}, operation, _no_container) do
    {bodies, players} = Enum.split_with(targets, &match?(%{kind: :body}, &1))

    replies =
      Map.new(
        for(
          {player, reply} <- Remote.run_all!(players, fn _ -> {:slots, operation} end),
          reply != :unavailable,
          do: {player.uuid, reply}
        ) ++
          for(
            body <- bodies,
            {:ok, reply} <- [
              EntityData.owned(body.section, &Region.slots(&1, {:entity, body.uuid}, operation))
              |> supported!()
            ],
            do: {body.uuid, reply}
          )
      )

    for target <- targets, is_map_key(replies, target.uuid), do: {target, replies[target.uuid]}
  end

  defp supported!({:error, :unsupported}), do: unsupported!()
  defp supported!(answer), do: answer

  defp unsupported!,
    do: Error.refuse!("ValiMC does not hold the contents of these slots for commands yet")

  defp no_slot!({:place, first, _}),
    do: Error.fail!("commands.item.target.no_such_slot", [first])

  @doc "The stacks in `slots` of all targets, one after the other, nil for an empty slot."
  def read(access, slots),
    do:
      access
      |> run({:read, slots}, "commands.item.source.not_a_container")
      |> Enum.flat_map(&elem(&1, 1))
end
