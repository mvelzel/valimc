defmodule Valimc.World.BlockBodies do
  @moduledoc """
  The ticks of block-like bodies a region owner runs in its items phase
  (VMC-050a), each moved through the physics kernel
  (`Physics.Kernel.block_bodies/4`):

  - A primed TNT burns its fuse and explodes once it runs out
    (`PrimedTnt.tick`). A current pushes it (a TNT cannon).
  - A falling block counts its time and fall distance and, on the ground
    (or concrete powder in water), lands where it can or drops as an item
    (`FallingBlockEntity.tick`, the rules in `Valimc.Blocks.FallingBlock`);
    one that falls for more than 100 ticks below or above the world, or for
    600 ticks, drops. An anvil that lands after falling hurts the living
    entities in its box (2 per block past the first, at most 40) and may
    chip or break (`AnvilBlock.damage`); a stalactite's tip hurts them by
    its length (VMC-031d). It breaks the frogspawn it falls through
    (`FrogspawnBlock.entityInside`, VMC-043k4).

  A body the kernel cannot step (a cell it cannot read, past its bounds)
  stays where it is; its fuse and time go on. The blocks they pass act on both
  (cobwebs, bubble columns, honey, VMC-097k).
  """
  use Valimc.Data.Tags
  alias Valimc.Blocks.FallingBlock
  alias Valimc.Data.{BlockFacts, Blocks, Grid}
  alias Valimc.Entity.Body
  alias Valimc.Physics.Kernel
  alias Valimc.World.{Attributes, Dimension, View}

  @types ["minecraft:tnt", "minecraft:falling_block"]
  @kinds %{"minecraft:tnt" => :tnt, "minecraft:falling_block" => :falling_block}

  # Anvils as vanilla wears them: damaged one step further, the last breaks.
  @anvils %{
    "anvil" => "chipped_anvil",
    "chipped_anvil" => "damaged_anvil",
    "damaged_anvil" => nil
  }

  tagged(wearing(tags), do: ids(tags, "block", "anvil"))

  @doc "Whether bodies of `type` tick here."
  def ticks?(type), do: type in @types

  @doc """
  One tick of `bodies` (`[{id, entry}]`), reading the owner's cells with
  `read` (nil outside it): a list of outcomes, in order,

  - `{:moved, id, revision, position, body}` for a body still going,
  - `{:explode, id, revision, position, body}` for a TNT whose fuse ran out,
  - `{:land, id, revision, cell, state, events}` for a block placed,
  - `{:drop, id, revision, position, state, events}` for one dropping its item,
  - `{:discard, id, revision, position, events}` for one gone without either,
  - `{:break, cell, state}` for a block that breaks without drops,
  - `{:met, id, position, met}` before its move for what it met
    (`Loose.effects/4`), and `{:stood, position}` for one on the ground (it
    lights redstone ore),

  with `events` the level events it raises there (`type` or `{type, data}`),
  and `{:hurt, box, amount, source}` before the landing of an anvil or a
  stalactite for the living entities it falls on.
  """
  def tick([], _border, _read), do: []

  def tick(bodies, border, read) do
    inputs =
      Enum.map(bodies, fn {_, %{entity: e, body: body}} ->
        {{e.x * 1.0, e.y * 1.0, e.z * 1.0}, body.velocity,
         {body.on_ground, body.no_gravity, {body.data.wet, body.data.lava}}, body.data.stuck,
         body.data.fall_distance * 1.0, Map.fetch!(@kinds, body.type)}
      end)

    fast_lava = Attributes.fast_lava?(Dimension.current())
    {:ok, results} = Kernel.block_bodies(View.new(), inputs, border, fast_lava)

    Enum.flat_map(Enum.zip(bodies, results), fn {{id, %{entity: e, body: body} = entry}, result} ->
      {position, moved_y, fell, body, met} =
        case result do
          {:ok, position, velocity, {on_ground, moved_y, fallen, fell, {wet, lava}}, stuck, met} ->
            data = %{body.data | stuck: stuck, fall_distance: fallen, wet: wet, lava: lava}
            body = %{body | velocity: velocity, on_ground: on_ground, data: data}
            {position, moved_y, fell, body, met}

          _ ->
            {{e.x, e.y, e.z}, 0.0, nil, body, nil}
        end

      if(met, do: [{:met, id, position, met}], else: []) ++
        if(body.on_ground, do: [{:stood, position}], else: []) ++
        outcome(body, id, entry.revision, position, moved_y, fell, read)
    end)
  end

  defp outcome(%Body{type: "minecraft:tnt"} = body, id, revision, position, _, _, _read) do
    fuse = body.data.fuse - 1

    if fuse <= 0,
      do: [{:explode, id, revision, position, body}],
      else: [{:moved, id, revision, position, %{body | data: %{body.data | fuse: fuse}}}]
  end

  defp outcome(%Body{data: data} = body, id, revision, position, moved_y, fell, read) do
    {x, y, z} = position

    if BlockFacts.air?(data.block_state) do
      [{:discard, id, revision, position, []}]
    else
      data = %{data | time: data.time + 1}
      powder = FallingBlock.powder?(data.block_state)
      passed = if powder, do: passed_water(body.velocity, position, moved_y, read)
      cell = passed || {floor(x), floor(y), floor(z)}
      stuck = passed != nil or (powder and FallingBlock.water?(read.(cell) || 0))

      cond do
        not body.on_ground and not stuck ->
          if out_of_time?(data.time, elem(cell, 1)),
            do: [drop(id, revision, position, data)],
            else: [
              {:moved, id, revision, position, %{body | data: data}}
              | crushed(position, moved_y, read)
            ]

        true ->
          {hits, data} = fall_damage(data, fell, position)
          hits ++ [quiet(land(id, revision, position, cell, data, read), body)]
      end
    end
  end

  # The end of a silent block: only suspicious sand is still seen to break.
  defp quiet(ended, body) do
    last = tuple_size(ended) - 1

    if Body.silent?(body),
      do: put_elem(ended, last, for({2001, state} <- elem(ended, last), do: {2014, state})),
      else: ended
  end

  # The first still water concrete powder falling faster than a block a tick
  # passed: it hardens there, not where the tick took it. The speed is the one
  # before air drag.
  defp passed_water({vx, vy, vz}, {x, y, z}, moved_y, read) do
    if vx * vx + vy * vy + vz * vz > 0.98 * 0.98 and moved_y < 0 do
      Enum.find_value(floor(y - moved_y)..floor(y)//-1, fn by ->
        cell = {floor(x), by, floor(z)}
        fluid = BlockFacts.fluid(read.(cell) || 0)
        if fluid.kind == :water and fluid.source, do: cell
      end)
    end
  end

  # The frogspawn its box passed this tick, `moved_y` up from where it was.
  defp crushed({x, y, z}, moved_y, read) do
    for bx <- floor(x - 0.49)..floor(x + 0.49),
        by <- floor(min(y, y - moved_y))..floor(max(y, y - moved_y) + 0.98),
        bz <- floor(z - 0.49)..floor(z + 0.49),
        state = read.({bx, by, bz}),
        Blocks.class(state) == "FrogspawnBlock",
        do: {:break, {bx, by, bz}, state}
  end

  # `time > 100` below or above the world, or `time > 600` anywhere.
  defp out_of_time?(time, y),
    do: (time > 100 and (y <= Grid.min_y() or y > Grid.max_y())) or time > 600

  defp land(id, revision, position, {x, y, z} = cell, data, read) do
    current = read.(cell)

    cond do
      current != nil and Blocks.name(Blocks.block_id(current)) == "moving_piston" ->
        {:discard, id, revision, position, []}

      data.cancel_drop ->
        {:discard, id, revision, position, broken(data.block_state)}

      current == nil ->
        drop(id, revision, position, data)

      true ->
        sides =
          for {dx, dy, dz, toward} <- [
                {0, 1, 0, :sturdy_down},
                {0, 0, -1, :sturdy_south},
                {0, 0, 1, :sturdy_north},
                {-1, 0, 0, :sturdy_east},
                {1, 0, 0, :sturdy_west}
              ] do
            neighbour = read.({x + dx, y + dy, z + dz}) || 0
            {neighbour, BlockFacts.flag?(neighbour, toward)}
          end

        case FallingBlock.landing(data.block_state, current, read.({x, y - 1, z}) || 0, sides) do
          {:place, state} -> {:land, id, revision, cell, state, landed(data.block_state)}
          :drop -> drop(id, revision, position, data)
        end
    end
  end

  defp drop(id, revision, position, data) do
    if data.drops and Valimc.World.GameRules.get(:entity_drops),
      do: {:drop, id, revision, position, data.block_state, broken(data.block_state)},
      else: {:discard, id, revision, position, []}
  end

  # `causeFallDamage` of a block that hurts, `fell` where it lands: the living entities in its box
  # take its damage (an anvil's 2) per block fallen past the first, at most
  # 40 or what its data says, and one of `#anvil` wears with a chance of 5% plus 5% per block
  # (gone after its last stage, which any other block is at).
  defp fall_damage(data, fell, _position) when fell == nil or data.hurts == false,
    do: {[], data}

  defp fall_damage(data, {ground, fallen}, position) do
    # A bed halves the fall, a stalagmite makes it longer (`Block.fallOn`).
    case Valimc.Living.Landing.call(ground, fallen, false) do
      {:ok, %{distance: distance}} -> hits(data, distance, position)
      {:ok, nil} -> {[], data}
    end
  end

  defp hits(data, distance, {x, y, z}) do
    blocks = trunc(Float.ceil(distance - 1.0))
    damage = min(floor(blocks * data.hurt_by), data.hurt_most) * 1.0
    block = Blocks.block_id(data.block_state)

    if blocks < 0 or damage <= 0.0 do
      {[], data}
    else
      box = {x - 0.49, y, z - 0.49, x + 0.49, y + 0.98, z + 0.49}

      data =
        if block in wearing() and :rand.uniform() < 0.05 + blocks * 0.05 do
          case @anvils[Blocks.name(block)] do
            nil -> %{data | cancel_drop: true}
            next -> %{data | block_state: Blocks.state(next, facing(data.block_state))}
          end
        else
          data
        end

      {[{:hurt, box, damage, source(data.block_state)}], data}
    end
  end

  # `Fallable.getFallDamageSource`.
  defp source(state) do
    cond do
      anvil?(state) -> :falling_anvil
      FallingBlock.speleothem?(state) -> :falling_stalactite
      true -> :falling_block
    end
  end

  defp facing(state), do: state |> Blocks.properties() |> Map.new() |> Map.take(["facing"])

  # The level events of an anvil that lands (1031), and of what breaks: an
  # anvil (1029), a stalactite (1045, sulfur 1052, ice 1055), suspicious sand (its
  # block's break).
  defp landed(state), do: if(anvil?(state), do: [1031], else: [])

  defp broken(state) do
    case Blocks.class(state) do
      "AnvilBlock" -> [1029]
      "PointedDripstoneBlock" -> [1045]
      "SulfurSpikeBlock" -> [1052]
      "IcicleBlock" -> [1055]
      "BrushableBlock" -> [{2001, state}]
      _ -> []
    end
  end

  defp anvil?(state), do: Blocks.class(state) == "AnvilBlock"
end
