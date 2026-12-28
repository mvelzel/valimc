defmodule Valimc.World.Vaults do
  @moduledoc """
  A group's vaults (VMC-034v), which tick after its sections and take a key in
  the call that uses them. What one does is `Valimc.World.Vault`'s; here it is
  done in the world. A section keeps them in `state.vaults`
  (`Valimc.World.TickedBlocks`).
  """
  import Valimc.World.Section, only: [publish_level_events: 2]
  alias Valimc.Blocks.{BlockEntityTypes, Loot}
  alias Valimc.Data.Blocks
  alias Valimc.World.{Sounds, TickedBlocks, Trials, Vault}
  alias Valimc.World.Blocks, as: Cells
  alias Valimc.World.Section.Rules

  @type_id BlockEntityTypes.type_named("minecraft:vault")
  # `{state, ominous}` of every state of the block, and back by its facing.
  @faces (for id <- Blocks.states("vault"), into: %{} do
            properties = Map.new(Blocks.properties(id))
            {id, {properties["vault_state"], properties["ominous"] == "true"}}
          end)
  @states (for id <- Blocks.states("vault"), into: %{} do
             {{Map.new(Blocks.properties(id))["facing"], @faces[id]}, id}
           end)
  @facings Map.new(@states, fn {{facing, _face}, id} -> {id, facing} end)

  @doc "Whether `state` is a vault's."
  def vault?(state), do: is_map_key(@faces, state)

  @doc "The fresh `vaults` of a section."
  def new, do: TickedBlocks.new()

  @doc "Block entities for the vaults that appeared with `changes`."
  def born(entities, changes), do: TickedBlocks.born(entities, changes, @type_id, @faces)

  # One whose compound a command changed keeps what memory holds of it.
  defp read(fields, nil), do: %{machine: Vault.read(fields)}

  defp read(fields, %{machine: known}),
    do: %{machine: %{Vault.read(fields) | refused_at: known.refused_at, look: known.look}}

  ## The group's tick

  @doc "The vaults' part of tick `time`; `ops` as `Valimc.World.Listening`'s."
  def tick(state, time, ops) do
    state = TickedBlocks.sync(state, ops, :vaults, @type_id, &read/2)

    state
    |> TickedBlocks.ticking(ops, :vaults)
    |> Enum.reduce(state, fn {key, position}, acc -> run(acc, key, position, time, ops) end)
  end

  defp run(state, key, position, time, ops) do
    resource = state.sections[key].resource
    entry = resource.vaults.blocks[position]

    case @faces[Cells.get(resource.blocks, position)] do
      nil ->
        state

      face ->
        world = %{state: state, key: key, at: position, ops: ops, updated: false}

        level = %{
          time: time,
          players: fn -> TickedBlocks.players(state) end,
          show: &show(&1, &2, &3, position),
          act: &act/2
        }

        random = TickedBlocks.random(state)

        {machine, _, random, world} =
          Vault.tick(entry.machine, position, face, level, {random, world})

        world.state |> keep(world, entry, machine) |> TickedBlocks.put_random(random)
    end
  end

  # The vault after its tick: in memory, and its compound where that changed.
  defp keep(state, world, entry, machine) do
    next = %{entry | machine: machine}

    cond do
      world.updated or not Vault.same?(machine, entry.machine) ->
        world.ops.within.(state, world.key, fn resource ->
          resource = save(resource, world.at, next)
          if world.updated, do: Rules.publish_block_entity(resource, world.at)
          resource
        end)

      next != entry ->
        resource =
          TickedBlocks.remember(state.sections[world.key].resource, :vaults, world.at, next)

        TickedBlocks.put(state, world.key, resource)

      true ->
        state
    end
  end

  defp save(resource, position, entry) do
    fields = Vault.write(entry.fields, entry.machine)
    TickedBlocks.save(resource, :vaults, @type_id, position, entry, fields)
  end

  # What it shows is drawn from the level's random, not the table's sequence.
  defp show(world, table, random, position) do
    case Loot.items(table, {:legacy, random}, position) do
      {:ok, stacks, random} -> {stacks, random, world}
      _ -> {[], random, world}
    end
  end

  defp act(world, :updated), do: %{world | updated: true}

  defp act(%{at: at} = world, {:throw, stack, position, velocity}) do
    record = TickedBlocks.thrown(stack, position, velocity)
    %{world | state: TickedBlocks.adopt(world.state, world.ops, world.key, record), at: at}
  end

  defp act(%{state: state, key: key, at: at} = world, action),
    do: %{world | state: world.ops.within.(state, key, &done(&1, at, action))}

  # What it does within its section.
  defp done(resource, at, {:block, state, ominous}) do
    facing = @facings[Cells.get(resource.blocks, at)]
    TickedBlocks.turn(resource, at, Map.fetch!(@states, {facing, {state, ominous}}))
  end

  defp done(resource, _at, {:event, id, cell, data}) do
    publish_level_events(resource, [{cell, id, data}])
    resource
  end

  defp done(resource, _at, {:sound, name, cell, pitch}) do
    Sounds.play(cell, name, :block, 1.0, pitch)
    resource
  end

  ## The key

  @doc """
  The use of the held stack on a vault (`VaultBlock.useItemOn`): `{{:key,
  taken}, state}`, `taken` of it kept, or `:pass`. `use` holds the player's uuid,
  the stack and its luck.
  """
  def use(state, position, %{player: player, stack: stack, luck: luck}, time) when stack != nil do
    with {"active", _} = face <- @faces[Cells.get(state.blocks, position)],
         state = TickedBlocks.synced(state, :vaults, @type_id, &read/2),
         %{machine: machine} = entry <- state.vaults.blocks[position] do
      level = %{
        time: time,
        loot: fn state, table -> {Trials.roll(table, position, luck: luck), state} end,
        act: &done(&1, position, &2)
      }

      {taken, machine, _, state} =
        Vault.insert(machine, position, face, level, {player, stack}, state)

      next = %{entry | machine: machine}

      state =
        if Vault.same?(machine, entry.machine),
          do: TickedBlocks.remember(state, :vaults, position, next),
          else: save(state, position, next)

      {{:key, taken}, state}
    else
      _ -> :pass
    end
  end

  def use(_state, _position, _use, _time), do: :pass
end
