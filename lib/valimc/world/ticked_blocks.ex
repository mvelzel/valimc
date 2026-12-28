defmodule Valimc.World.TickedBlocks do
  @moduledoc """
  The block entities a group ticks after its sections, whose players, mobs and
  items may be in any of them: trial spawners (`Valimc.World.Trials`) and vaults
  (`Valimc.World.Vaults`).

  A section keeps those of a kind under a field of its state, `%{seen, blocks}`:
  `blocks` by position, each the machine its block entity's compound says (`nbt`,
  `fields`, `machine`), read again only when `seen`, the section's block entities
  as they were then, changed. The compound is what is saved: a tick that changed
  the machine writes it, with the block, into the same frame, so nothing else
  has to survive a restart or a section's move to another group. A section
  without them costs a comparison a tick.
  """
  alias Valimc.Data.{Grid, JavaRandom, NBT}
  alias Valimc.Entity.Store
  alias Valimc.World.{BlockEntities, RegionData, RegionGeneration, Tickets}
  alias Valimc.World.Blocks, as: Cells
  alias Valimc.World.Section.Rules

  @doc "The field of a fresh section."
  def new, do: %{seen: %{}, blocks: %{}}

  @doc "Block entities of `type` for the blocks of `faces` that appeared with `changes`."
  def born(entities, changes, type, faces) do
    new =
      for {position, block} <- changes,
          is_map_key(faces, block),
          BlockEntities.live(entities, position, block) == nil,
          into: %{},
          do: {position, {type, elem(BlockEntities.encode_nbt({:compound, %{}}), 1)}}

    BlockEntities.fill(entities, new)
  end

  @creaking "minecraft:creaking"

  @doc """
  The sections with anything for the hearts (`Valimc.World.Hearts`), the trial
  spawners or the vaults to do: few of a group have, so they are looked for once and
  handed to each (`held` of its `ops`).
  """
  def held(state),
    do: for({key, %{resource: resource}} <- state.sections, holds?(resource), do: key)

  defp holds?(%{hearts: hearts, trials: trials, vaults: vaults} = resource) do
    entries = resource.block_entities.entries

    entries !== hearts.seen or entries !== trials.seen or entries !== vaults.seen or
      hearts.blocks != %{} or trials.blocks != %{} or vaults.blocks != %{} or
      hearts.leaving != [] or trials.leaving != [] or
      Store.has_type?(resource.entities.store, @creaking)
  end

  @doc "The `{key, section}`s of `ops`' `held`, or all."
  def sections(state, %{held: keys}),
    do: for(key <- keys, %{^key => section} <- [state.sections], do: {key, section})

  def sections(state, _ops), do: state.sections

  @doc """
  The group with `field` of its sections as their block entities of `type` are,
  each read by `read.(fields, known)`: an entry, from the compound's fields and
  the entry it was before, if any.
  """
  def sync(state, ops, field, type, read) do
    Enum.reduce(sections(state, ops), state, fn {key, %{resource: resource}}, acc ->
      if resource.block_entities.entries === Map.fetch!(resource, field).seen,
        do: acc,
        else: put(acc, key, synced(resource, field, type, read))
    end)
  end

  @doc "`sync/4` of one section."
  def synced(resource, field, type, read) do
    %{block_entities: %{entries: entries}} = resource
    held = Map.fetch!(resource, field)

    blocks =
      for {position, %{type: ^type, nbt: nbt}} <- entries, into: %{} do
        case held.blocks do
          %{^position => %{nbt: ^nbt} = known} ->
            {position, known}

          known ->
            {:ok, {:compound, fields}} = NBT.read(nbt)
            entry = read.(fields, known[position])
            {position, Map.merge(entry, %{nbt: nbt, fields: fields})}
        end
      end

    Map.put(resource, field, %{held | seen: entries, blocks: blocks})
  end

  @doc "`{section, position}` of those of `field` that tick, in order."
  def ticking(state, ops, field) do
    for {key, %{resource: %{^field => %{blocks: blocks}} = resource}} <- sections(state, ops),
        blocks != %{},
        {{x, _, z} = position, _} <- blocks,
        Tickets.simulated?(resource.tickets, Grid.chunk_key(x, z)) do
      {key, position}
    end
    |> Enum.sort()
  end

  @doc "The group with a section changed in what only memory holds: nothing the log reads."
  def put(state, key, resource),
    do: %{state | sections: Map.update!(state.sections, key, &%{&1 | resource: resource})}

  @doc "The section with `entry` at `position`, whose compound says so already."
  def remember(resource, field, position, entry) do
    held = Map.fetch!(resource, field)
    blocks = Map.put(held.blocks, position, entry)
    Map.put(resource, field, %{held | seen: resource.block_entities.entries, blocks: blocks})
  end

  @doc "The section with `entry` at `position` saved with `fields` as its compound."
  def save(resource, field, type, position, entry, fields) do
    {:ok, entities} =
      BlockEntities.write(resource.block_entities, position, type, {:compound, fields})

    entry = %{entry | fields: fields, nbt: entities.entries[position].nbt}
    remember(%{resource | block_entities: entities}, field, position, entry)
  end

  @doc "The section with the block at `position` the state `to`."
  def turn(resource, position, to) do
    case Cells.get(resource.blocks, position) do
      ^to ->
        resource

      block ->
        edit = {:edit, position, block, to, nil, [:updates]}
        elem(Rules.rule_run(resource, %{actions: [edit]}), 0)
    end
  end

  @doc "The block at `position` in a group, nil where it holds none."
  def block(state, {x, _, z} = position) do
    chunk = Grid.chunk_key(x, z)

    with %{resource: resource} <- state.sections[Grid.region_key(chunk)],
         false <- RegionGeneration.absent?(resource.generation, chunk) do
      Cells.get(resource.blocks, position)
    else
      _ -> nil
    end
  end

  @doc "The level's random, which the group's spawning draws from too."
  def random(%{spawning: %{random: random}}), do: random
  def random(_state), do: JavaRandom.create()

  def put_random(%{spawning: %{random: _}} = state, random),
    do: put_in(state.spawning.random, random)

  def put_random(state, _random), do: state

  @doc """
  The group's players in its dimension, in the order they joined
  (`Level.players`), read once in a tick: they move between ticks.
  """
  def players(state), do: Rules.once(:level_players, fn -> read_players(state) end)

  defp read_players(state) do
    found =
      for {uuid, %{session: %{player: player} = session}} <- state.players,
          player.dimension == state.dimension do
        position = {player.x * 1.0, player.y * 1.0, player.z * 1.0}
        {:ok, %{eye: eye, box: {_, y0, _, _, y1, _}}} = Valimc.Living.PlayerBody.geometry(player)
        mode = player.game_mode.current

        {player.entity_id,
         %{
           uuid: uuid,
           position: position,
           eye: eye,
           height: y1 - y0,
           alive: session.life_stage == :alive,
           spectator: mode == :spectator,
           barred: mode in [:spectator, :creative],
           effects: player.living.effects
         }}
      end

    found |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  @doc """
  The group with the body or item of `record` in the section it stands in, else in
  section `key`; `ops` as `Valimc.World.Listening`'s.
  """
  def adopt(state, ops, key, %{x: x, z: z} = record) do
    at = Grid.region_key(Grid.chunk_key(floor(x), floor(z)))
    at = if is_map_key(state.sections, at), do: at, else: key
    ops.within.(state, at, &RegionData.spawned(&1, [record], []))
  end

  @doc "The record of a `stack` that flies from `position`."
  def thrown(stack, {x, y, z}, velocity) do
    %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: stack,
      motion: %Valimc.Entity.ItemMotionState{velocity: velocity, pickup_delay: 0}
    }
  end
end
