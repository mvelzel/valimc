defmodule Valimc.Entity.Cushion do
  @moduledoc """
  Cushions (VMC-034r, vanilla's `Cushion` and `CushionItem`): the item of each
  colour, the cushion's data, where one can lie, and what a hit does. Pure;
  `Valimc.World.Section.Hangings` applies it and `Section.Riding` seats who
  sits on one.

  It lies exactly where it was put, on whatever has an outline just below it.
  """
  alias Valimc.Blocks.Placement
  alias Valimc.Data.{BlockFacts, Blocks, Box, ComponentTypes, SleepFacts}
  alias Valimc.Entity.{Body, Creation, Hanging}
  alias Valimc.Living.DamageSource
  alias Valimc.Physics.Clip
  alias Valimc.Protocol.{ItemStack, ItemTypes, Registries}

  @type_name "minecraft:cushion"
  @colours for {_, name} <- Enum.sort(ComponentTypes.enum("dye_color")), do: name
  @items Map.new(@colours, &{ItemTypes.id(&1 <> "_cushion"), &1})
  @ids @colours |> Enum.with_index() |> Map.new()

  @height 0.25
  # How near below it what it lies on must be (`hasAnchorBelow`), and how far
  # down blocks are asked: a shape may reach out of its cell.
  @gap 0.015625
  @below 0.125
  # Coordinates closer than this are one (`Shapes.join`).
  @same 1.0e-7
  # How far past the point clicked the ray goes (`COLLISION_SHAPE_RAYCAST_EPSILON`).
  @past 0.001

  tagged = fn tag ->
    for id <- Registries.tag("minecraft:block", tag),
        state <- Blocks.states(Blocks.name(id)),
        into: MapSet.new(),
        do: state
  end

  @fire tagged.("minecraft:fire")
  @hollow tagged.("minecraft:cushion_uses_collision_shape")

  def type, do: @type_name
  def colours, do: @colours

  @doc "Whether `stack` is a cushion."
  def item?(%ItemStack{item_id: id}), do: is_map_key(@items, id)
  def item?(_stack), do: false

  @doc "A fresh one's data: `colour` a dye's name."
  def data, do: %{cell: nil, colour: "white", invulnerable: false}

  @doc "What clients see of it: its dye's id."
  def values(%Body{data: data}), do: [{:cushion_color, @ids[data.colour], @ids["white"]}]

  @doc "The box of one at `{x, y, z}`."
  def box({x, y, z}), do: {x - 0.5, y, z - 0.5, x + 0.5, y + @height, z + 0.5}

  @doc "What the pick button gives of it."
  def pick(%Body{data: %{colour: colour}}),
    do: ItemStack.new(colour <> "_cushion")

  # ## Where it lies

  @doc """
  Where a click with a cushion on block `state` puts it: `{:ok, cell,
  position}`, or nil on anything but a top. `click` is a placement request
  (`Valimc.Blocks.Placement.target/3`) and `eye` where the player looks from.
  """
  def spot(state, %{position: {x, y, z} = cell, cursor: {cx, cy, cz}} = click, eye) do
    at = {x + cx * 1.0, y + cy * 1.0, z + cz * 1.0}

    with {1, {_, top, _}} <- clicked(state, cell, eye, click.face, at),
         {:ok, %{position: {tx, _, tz} = into}} <- Placement.target(0, state, %{click | face: 1}),
         do: {:ok, into, {tx + 0.5, top, tz + 0.5}},
         else: (_ -> nil)
  end

  @doc "How one laid by a player looking `yaw` is turned: to the nearest quarter."
  def yaw(yaw), do: Integer.mod(floor(yaw / 90.0 + 0.5), 4) * 90.0

  # A hopper, cauldron or composter is asked for its collision shape, so that
  # one clicked inside takes the cushion on its floor
  # (`recalculateContextForSpecialCollisionShapes`).
  defp clicked(state, cell, eye, face, at) do
    if MapSet.member?(@hollow, state) do
      {ex, ey, ez} = eye
      {ax, ay, az} = at
      {dx, dy, dz} = {ax - ex, ay - ey, az - ez}
      length = :math.sqrt(dx * dx + dy * dy + dz * dz)
      scale = if length < 1.0e-5, do: 0.0, else: @past / length
      to = {ax + dx * scale, ay + dy * scale, az + dz * scale}

      case Clip.shape(Creation.shape(state, cell), eye, to, cell) do
        nil -> {face, at}
        hit -> {hit.face, hit.location}
      end
    else
      {face, at}
    end
  end

  @doc """
  Whether one can be put at `at` (`canBePlacedAt`). `blocks` gives the states
  of a list of cells, nil for one it cannot read; none fits there.
  """
  def fits?(blocks, at) do
    read = reader(blocks, at)
    read != nil and lies?(read, box(at)) and not buried?(read, box(at))
  end

  @doc """
  What the blocks do to one at `at`: `{:ok, %{lies: boolean, burns: nil |
  :lava | :in_fire}}`, or `:unknown` where one cannot be read.
  """
  def ground(blocks, at) do
    with read when read != nil <- reader(blocks, at),
         do: {:ok, %{lies: lies?(read, box(at)), burns: burns(read, at)}},
         else: (_ -> :unknown)
  end

  # Every block that may count, read at once: those it is in, one above for a
  # fluid's height, and two below for what stands out of its cell.
  defp reader(blocks, at) do
    {x0, y0, z0, x1, y1, z1} = box(at)

    cells =
      for x <- floor(x0)..floor(x1),
          y <- (floor(y0 - @gap - @below) - 1)..(floor(y1) + 1),
          z <- floor(z0)..floor(z1),
          do: {x, y, z}

    states = blocks.(cells)

    if nil not in states do
      states = Map.new(Enum.zip(cells, states))
      &Map.fetch!(states, &1)
    end
  end

  # `wouldSurviveAt`.
  defp lies?(read, box), do: anchored?(read, box) and not smothered?(read, box)

  # A block below whose outline's bounds meet the slab just under it.
  defp anchored?(read, {x0, y0, z0, x1, _, z1}) do
    anchor = {x0, y0 - @gap, z0, below(x1), y0, below(z1)}

    Enum.any?(cells({x0, y0 - @gap - @below, z0, below(x1), y0, below(z1)}), fn cell ->
      case placed(Clip.outline(read.(cell), cell), cell) do
        [] -> false
        boxes -> Box.intersects?(Enum.reduce(boxes, &union/2), anchor)
      end
    end)
  end

  defp smothered?(read, box), do: Enum.all?(inner(box), &SleepFacts.suffocating?(read.(&1)))

  # Whether collision shapes cover all of the thin slice it rests on.
  defp buried?(read, {x0, y0, z0, x1, _, z1}) do
    slice = {x0, y0, z0, x1, y0 + @gap, z1}

    boxes =
      for {x, y, z} <- cells({x0, y0 - 1.0, z0, x1, y0 + @gap, z1}),
          cell = {x, y, z},
          box <- placed(Creation.shape(read.(cell), cell), cell),
          Box.intersects?(box, slice),
          do: box

    boxes != [] and
      Enum.all?(pieces(slice, boxes), fn {x, y, z} ->
        Enum.any?(boxes, fn {ax, ay, az, bx, by, bz} ->
          x > ax and x < bx and y > ay and y < by and z > az and z < bz
        end)
      end)
  end

  # The middles of the pieces the edges of `boxes` cut `slice` in.
  defp pieces({x0, y0, z0, x1, y1, z1}, boxes) do
    [xs, ys, zs] =
      for {axis, from, to} <- [{0, x0, x1}, {1, y0, y1}, {2, z0, z1}] do
        edges = for box <- boxes, edge <- [elem(box, axis), elem(box, axis + 3)], do: edge
        edges = Enum.sort([from, to | Enum.filter(edges, &(&1 > from and &1 < to))])
        for [a, b] <- Enum.chunk_every(edges, 2, 1, :discard), b - a > 2 * @same, do: (a + b) / 2
      end

    for x <- xs, y <- ys, z <- zs, do: {x, y, z}
  end

  # The lava in its cell, else a fire it touches.
  defp burns(read, {x, y, z} = at) do
    {_, cy, _} = cell = {floor(x), floor(y), floor(z)}
    fluid = BlockFacts.fluid(read.(cell))

    top =
      if fluid.kind == :lava and
           BlockFacts.fluid(read.(put_elem(cell, 1, cy + 1))).kind == :lava,
         do: 1.0,
         else: fluid.height

    cond do
      fluid.kind == :lava and y < cy + top - @same -> :lava
      Enum.any?(inner(box(at)), &MapSet.member?(@fire, read.(&1))) -> :in_fire
      true -> nil
    end
  end

  defp placed({%{boxes: boxes}, {ox, oy, oz}}, {x, y, z}) do
    for {x0, y0, z0, x1, y1, z1} <- boxes,
        do: {x0 + ox + x, y0 + oy + y, z0 + oz + z, x1 + ox + x, y1 + oy + y, z1 + oz + z}
  end

  defp union({ax0, ay0, az0, ax1, ay1, az1}, {bx0, by0, bz0, bx1, by1, bz1}),
    do: {min(ax0, bx0), min(ay0, by0), min(az0, bz0), max(ax1, bx1), max(ay1, by1), max(az1, bz1)}

  # The cells a box fills, its faces not counted.
  defp inner({x0, y0, z0, x1, y1, z1}),
    do: cells({x0, y0, z0, below(x1), below(y1), below(z1)})

  defp cells({x0, y0, z0, x1, y1, z1}) do
    for x <- floor(x0)..floor(x1), y <- floor(y0)..floor(y1), z <- floor(z0)..floor(z1) do
      {x, y, z}
    end
  end

  # `Math.nextDown`, whose size only matters where a face is on a block's edge.
  defp below(v) do
    <<bits::64>> = <<v * 1.0::float-64>>

    cond do
      v == 0.0 -> -5.0e-324
      v > 0 -> decode(bits - 1)
      true -> decode(bits + 1)
    end
  end

  defp decode(bits) do
    <<v::float-64>> = <<bits::64>>
    v
  end

  # ## Hits

  @doc """
  What a hit does to `body` at `at` (`hurtServer`), in
  `Valimc.Entity.Hanging.hit/4`'s shape: who may not build does not break it.
  """
  def hit(%Body{} = body, at, hit, rules) do
    attacker = hit[:attacker]

    if (attacker != nil and Map.get(attacker, :may_build, true) == false) or
         Hanging.resists?(body, hit) or Hanging.griefing?(attacker, rules) do
      Hanging.spared()
    else
      {change, left} = break(body, at, attacker != nil and attacker[:creative] == true)
      {change, Hanging.struck(left)}
    end
  end

  @doc """
  It breaks (`dropItem`): `{change, effects}`, leaving its item with its name
  unless a `creative` player did it.
  """
  def break(%Body{} = body, at, creative) do
    drops = if creative, do: [], else: [{:item_at, at, dropped(body)}]
    {{:break, drops}, shreds(body, at)}
  end

  @doc "`thunderHit`: lightning breaks it whatever it is, and spares the item for a second."
  def thunder(%Body{} = body, at),
    do: {{:break, [{:item_at, at, dropped(body), 20}]}, shreds(body, at)}

  defp dropped(%Body{custom_name: nil} = body), do: pick(body)

  defp dropped(%Body{custom_name: name} = body),
    do: %{pick(body) | components: %{"minecraft:custom_name" => name}}

  defp shreds(%Body{data: %{colour: colour}}, {x, y, z} = at) do
    wool = {:block, colour <> "_wool"}
    middle = {x, y + @height * 0.6666666666666666, z}
    [sound(:break, at), {:particles, wool, middle, {0.25, 0.0625, 0.25}, 0.05, 10}]
  end

  @doc "The sound of laying it (`:place`), sitting down, getting up or breaking it."
  def sound(:place, at),
    do: {:sound, "minecraft:entity.cushion.place", "block", at, 0.75, 0.8}

  def sound(what, at) when what in [:sit, :get_up, :break],
    do: {:sound, "minecraft:entity.cushion.#{what}", "neutral", at, 1.0, 1.0}

  @doc "What `ground/2` says burns it does (`hit/4`); lava hisses besides (`lavaHurt`)."
  def burn(%Body{} = body, at, :in_fire, rules),
    do: hit(body, at, %{source: DamageSource.new(:in_fire), amount: 1.0}, rules)

  def burn(%Body{} = body, at, :lava, rules) do
    case hit(body, at, %{source: DamageSource.new(:lava), amount: 4.0}, rules) do
      {change, %{hurt: true, feedback: effects} = outcome} ->
        pitch = 2.0 + :rand.uniform() * 0.4
        hiss = {:sound, "minecraft:entity.generic.burn", "neutral", at, 0.4, pitch}
        {change, %{outcome | feedback: effects ++ [hiss]}}

      spared ->
        spared
    end
  end
end
