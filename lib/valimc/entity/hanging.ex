defmodule Valimc.Entity.Hanging do
  @moduledoc """
  Paintings and item frames (VMC-051c1, vanilla's `HangingEntity`): their
  data, their box, what holds them, what clients see and what a hit or a use
  does. Pure; `Valimc.World.Section.Hangings` applies it.

  A hanging entity hangs in a cell (`data.cell`) and faces one of the six
  ways (`data.facing`, a `Direction`'s 3D value: down, up, north, south, west,
  east). Its position is the centre of its box, which both give: `settle/2`
  derives it wherever a record of one is made or moved.
  """
  use Valimc.Data.Tags

  alias Valimc.Data.{Box, EntityTypes, Facts, Float32, Registries, TagFacts}
  alias Valimc.Entity.Body
  alias Valimc.Living.DamageSource
  alias Valimc.Protocol.{Data, ItemStack}

  @painting "minecraft:painting"
  @frame "minecraft:item_frame"
  @glow_frame "minecraft:glow_item_frame"
  @frames [@frame, @glow_frame]
  @types [@painting | @frames]

  @file_name "registry/hanging_facts.json"
  @external_resource Facts.path(@file_name)
  tagged(variants(tags),
    do:
      Map.new(
        TagFacts.read!(@file_name, tags)["paintings"],
        &{&1["id"], {&1["width"], &1["height"]}}
      )
  )

  tagged(placeable_variants(tags),
    do:
      for(
        id <- ids(tags, "painting_variant", "placeable"),
        do: Registries.name(tags, "minecraft:painting_variant", id)
      )
  )

  # What a painting shows before its variant is known: the registry's first.
  tagged(first(tags), do: Registries.name(tags, "minecraft:painting_variant", 0))

  @steps {{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}}
  # `getCounterClockWise` and `get2DDataValue` of the horizontal ones.
  @left %{2 => 4, 4 => 3, 3 => 5, 5 => 2}
  @turn %{3 => 0, 4 => 1, 2 => 2, 5 => 3}
  @turned Map.new(@turn, fn {facing, value} -> {value, facing} end)
  # The wall is half a block from the cell's centre, a frame's middle a
  # thirty-second nearer.
  @shift 0.46875
  @depth 0.0625
  # Where what falls off starts, out from the face (`spawnAtLocation`).
  @drop Float32.round(0.15)

  def types, do: @types
  def hanging?(type), do: type in @types
  def frame?(type), do: type in @frames
  def painting, do: @painting

  @items Map.new(@types, &{Valimc.Protocol.ItemTypes.id(&1), &1})
  @doc "The type the item `stack` hangs, or nil."
  def of_item(%ItemStack{item_id: id}), do: @items[id]

  @doc "A fresh one's data; a frame loaded without its facing faces down."
  def data(@painting), do: %{cell: nil, facing: 3, invulnerable: false, variant: first()}

  def data(type) when type in @frames,
    do: %{
      cell: nil,
      facing: 0,
      invulnerable: false,
      item: nil,
      rotation: 0,
      drop_chance: 1.0,
      fixed: false,
      invisible: false
    }

  @doc "A facing's step."
  def step(facing), do: elem(@steps, facing)
  @doc "A horizontal facing's 2D value (south, west, north, east), and back."
  def turn(facing), do: Map.fetch!(@turn, facing)
  def turned(value), do: Map.fetch!(@turned, value)
  def horizontal?(facing), do: facing in 2..5

  @doc "The placeable variants, and a variant's `{width, height}` in blocks."
  def placeable, do: placeable_variants()
  def size(variant), do: Map.fetch!(variants(), variant)

  @doc """
  `body` as it hangs near `position`: in its cell when it has one nearby
  (within 16 blocks), else in the cell there; `{body, position}` with the
  position and rotation that gives.
  """
  def settle(%Body{data: data} = body, position),
    do: hang(%{body | data: %{data | cell: cell(data.cell, position)}})

  @doc "The cell a body at `position` is attached to: `saved` when that is near, else its own."
  def cell(saved, {x, y, z}) do
    here = {floor(x), floor(y), floor(z)}
    if saved != nil and near?(saved, here), do: saved, else: here
  end

  @doc """
  `body` moved to the cell of `position` (`setPos`), or left in its own when
  that is where its cell puts it already.
  """
  def move(%Body{data: data} = body, {x, y, z} = position) do
    with {_, at} when at != position <- hang(body),
         do: hang(%{body | data: %{data | cell: {floor(x), floor(y), floor(z)}}})
  end

  defp hang(%Body{data: data} = body) do
    {yaw, pitch} = rotation(data.facing)
    {%{body | yaw: yaw, pitch: pitch, head_yaw: 0.0}, middle(box(body))}
  end

  defp near?({ax, ay, az}, {bx, by, bz}),
    do: (ax - bx) ** 2 + (ay - by) ** 2 + (az - bz) ** 2 < 256

  defp rotation(0), do: {0.0, 90.0}
  defp rotation(1), do: {0.0, -90.0}
  defp rotation(facing), do: {turn(facing) * 90.0, 0.0}

  defp middle({x0, y0, z0, x1, y1, z1}),
    do: {x0 + 0.5 * (x1 - x0), y0 + 0.5 * (y1 - y0), z0 + 0.5 * (z1 - z0)}

  @doc "The box it fills: a frame's is wider with a map in it."
  def box(%Body{type: @painting, data: data}),
    do: painting_box(data.cell, data.facing, data.variant)

  def box(%Body{data: data}),
    do: frame_box(data.cell, data.facing, if(map?(data.item), do: 1.0, else: 0.75))

  # The box that must be free of blocks: a frame's without its map.
  defp pop_box(%Body{type: @painting} = body), do: box(body)
  defp pop_box(%Body{data: data}), do: frame_box(data.cell, data.facing, 0.75)

  defp painting_box(cell, facing, variant) do
    {width, height} = size(variant)
    {x, y, z} = wall(cell, facing)
    {lx, _, lz} = step(@left[facing])
    across = offset(width)

    around(
      {x + lx * across, y + offset(height), z + lz * across},
      facing,
      width * 1.0,
      height * 1.0
    )
  end

  defp offset(size), do: if(rem(size, 2) == 0, do: 0.5, else: 0.0)
  defp frame_box(cell, facing, size), do: around(wall(cell, facing), facing, size, size)

  # The cell's centre moved to the wall behind.
  defp wall({x, y, z}, facing) do
    {sx, sy, sz} = step(facing)
    {x + 0.5 - sx * @shift, y + 0.5 - sy * @shift, z + 0.5 - sz * @shift}
  end

  defp around({x, y, z}, facing, width, height) do
    {w, h, d} =
      cond do
        facing in 0..1 -> {width, @depth, width}
        facing in 2..3 -> {width, height, @depth}
        true -> {@depth, height, width}
      end

    {x - w / 2, y - h / 2, z - d / 2, x + w / 2, y + h / 2, z + d / 2}
  end

  @doc "The cells its box fills."
  def cells(%Body{type: @painting} = body) do
    {x0, y0, z0, x1, y1, z1} = box(body)
    e = 1.0e-7

    for x <- floor(x0 + e)..floor(x1 - e),
        y <- floor(y0 + e)..floor(y1 - e),
        z <- floor(z0 + e)..floor(z1 - e),
        do: {x, y, z}
  end

  def cells(%Body{data: %{cell: cell}}), do: [cell]

  @doc """
  What must hold for it to stay (`survives`): `:always` for a fixed frame,
  else `{box, cells}`: the box no block may enter, and the cells
  whose blocks must each hold it (`holds?/2`).
  """
  def support(%Body{data: %{fixed: true}}), do: :always

  def support(%Body{data: %{facing: facing}} = body) do
    {sx, sy, sz} = step(facing)
    {pop_box(body), for({x, y, z} <- cells(body), do: {x - sx, y - sy, z - sz})}
  end

  @diodes MapSet.new(["repeater", "comparator"], &Valimc.Data.Blocks.id/1)

  @doc "Whether block `state` behind holds it: solid, or a diode unless it lies flat."
  def holds?(%Body{data: %{facing: facing}}, state) do
    Valimc.Data.BlockFacts.flag?(state, :solid) or
      (horizontal?(facing) and MapSet.member?(@diodes, Valimc.Data.Blocks.block_id(state)))
  end

  @doc """
  Whether `body` may hang beside the hanging `other` (`canCoexist`): boxes
  that meet may not face the same way, nor, for a painting, be of one type.
  """
  def beside?(%Body{} = body, %Body{} = other) do
    not Box.intersects?(pop_box(body), box(other)) or
      (body.data.facing != other.data.facing and
         (body.type != @painting or other.type != @painting))
  end

  @doc "The largest of `variants` by area."
  def largest([]), do: []

  def largest(variants) do
    area = fn variant -> size(variant) |> then(fn {w, h} -> w * h end) end
    most = variants |> Enum.map(area) |> Enum.max()
    Enum.filter(variants, &(area.(&1) == most))
  end

  # ## What clients see

  def values(%Body{type: @painting, data: data}),
    do: [
      {:hanging_direction, data.facing, 3},
      {:painting_variant, Data.registry_id("minecraft:painting_variant", data.variant), 0}
    ]

  def values(%Body{data: data}),
    do: [
      {:hanging_direction, data.facing, 3},
      {:frame_item, data.item, nil},
      {:frame_rotation, data.rotation, 0}
    ]

  @doc "Where its spawn packet puts it: its cell."
  def spawn_position(%Body{data: %{cell: {x, y, z}}}), do: {x * 1.0, y * 1.0, z * 1.0}

  @doc "The signal a comparator behind it reads (`getAnalogOutput`)."
  def signal(%Body{data: %{item: nil}}), do: 0
  def signal(%Body{data: %{rotation: rotation}}), do: rem(rotation, 8) + 1

  @doc "The map a frame holds, `{id, what its item marks on it}`, or nil (VMC-051d3)."
  def framed(%Body{data: %{item: item}}) when item != nil do
    with id when id != nil <- ItemStack.component(item, "minecraft:map_id"),
         do: {id, ItemStack.component(item, "minecraft:map_decorations") || []}
  end

  def framed(_body), do: nil

  @doc "The yaw a frame's mark on its map has."
  def bearing(facing) when facing in 2..5, do: turn(facing) * 90
  def bearing(_facing), do: -90

  @doc "What the pick button gives of it."
  def pick(%Body{type: @painting}), do: ItemStack.new("painting")
  def pick(%Body{data: %{item: nil}} = body), do: dropped(body)
  def pick(%Body{data: %{item: item}}), do: item

  # Its own item, with the name it was given.
  defp dropped(%Body{type: "minecraft:" <> name, custom_name: nil}), do: ItemStack.new(name)

  defp dropped(%Body{type: "minecraft:" <> name, custom_name: given}),
    do: %{ItemStack.new(name) | components: %{"minecraft:custom_name" => given}}

  defp map?(nil), do: false
  defp map?(item), do: ItemStack.component(item, "minecraft:map_id") != nil

  # ## Hits

  @doc """
  What a hit does to `body` at `at` (`hurtServer`): `{change, outcome}` in
  `Valimc.Entity.Combat.resolve/2`'s shape, the outcome's `feedback` its
  sounds. A frame loses its item first. `rules` holds the game rules
  `mob_griefing` and `entity_drops`.
  """
  def hit(%Body{} = body, at, hit, rules) do
    attacker = hit[:attacker]
    creative = attacker != nil and attacker[:creative] == true

    cond do
      resists?(body, hit) ->
        spared()

      Map.get(body.data, :item) != nil and body.data.fixed == false and
          not DamageSource.is?(hit.source, :is_explosion) ->
        empty(body, at, creative, rules)

      griefing?(attacker, rules) ->
        spared()

      true ->
        {change, sounds} = break(body, at, creative, rules)
        {change, struck(sounds)}
    end
  end

  @doc "`isInvulnerableToBase`: whether `hit` can do nothing to `body`."
  def resists?(%Body{} = body, hit) do
    pierces =
      DamageSource.is?(hit.source, :bypasses_invulnerability) or
        get_in(hit, [:attacker, :creative]) == true

    ((Map.get(body.data, :fixed) == true or body.data.invulnerable) and not pierces) or
      immune?(body.type, hit.source)
  end

  @doc "Whether `attacker` is a mob where mobs may not grief."
  def griefing?(nil, _rules), do: false
  def griefing?(attacker, rules), do: mob?(attacker) and not rules.mob_griefing

  @doc "The change and outcome of a hit that did nothing, and the outcome of one that did."
  def spared, do: {:keep, %{hurt: false}}
  def struck(effects), do: %{hurt: true, previous: 0.0, health: 0.0, feedback: effects}

  defp mob?(attacker),
    do:
      attacker[:player] != true and is_binary(attacker[:type]) and
        attacker[:type] != "minecraft:player" and EntityTypes.living?(attacker[:type])

  defp immune?(type, source) do
    (DamageSource.is?(source, :is_fire) and EntityTypes.fetch(type).fire_immune) or
      (DamageSource.is?(source, :is_fall) and EntityTypes.tag?(type, "fall_damage_immune"))
  end

  defp empty(body, at, creative, rules) do
    drops = if creative, do: [], else: item_drops(body, at, rules)
    left = %{body | data: %{body.data | item: nil}}
    {{:shed, left, drops}, struck([sound(body, "remove_item", at)])}
  end

  @doc """
  It breaks (`dropItem`): `{change, sounds}` with what it leaves, which is
  nothing for a creative player; a fixed frame leaves nothing either.
  """
  def break(%Body{type: @painting} = body, at, creative, rules) do
    sounds = if rules.entity_drops, do: [sound(body, "break", at)], else: []
    drops = if creative, do: [], else: [{:item_at, out(body, at), dropped(body)}]
    {{:break, drops}, sounds}
  end

  def break(%Body{} = body, at, creative, rules) do
    drops =
      if creative or body.data.fixed,
        do: [],
        else: [{:item_at, out(body, at), dropped(body)} | item_drops(body, at, rules)]

    {{:break, drops}, [sound(body, "break", at)]}
  end

  defp item_drops(%Body{data: %{item: nil}}, _at, _rules), do: []

  defp item_drops(%Body{data: data} = body, at, rules) do
    if rules.entity_drops and :rand.uniform_real() < data.drop_chance,
      do: [{:item_at, out(body, at), data.item}],
      else: []
  end

  # Below a ceiling it starts a quarter lower.
  defp out(%Body{data: %{facing: facing}}, {x, y, z}) do
    {sx, _, sz} = step(facing)
    {x + sx * @drop, if(facing == 0, do: y - 0.25, else: y), z + sz * @drop}
  end

  # ## Uses

  @doc """
  A player's use of `item` on a frame (`ItemFrame.interact`): `{:ok, body,
  sound, taken}` with whether it took one of the item, or `:pass`.
  """
  def use(%Body{data: %{fixed: false, item: nil}} = body, at, %ItemStack{} = item) do
    left = %{body | data: %{body.data | item: %{item | count: 1}}}
    {:ok, left, sound(body, "add_item", at), true}
  end

  def use(%Body{data: %{fixed: false, item: held} = data} = body, at, _item) when held != nil do
    left = %{body | data: %{data | rotation: rem(data.rotation + 1, 8)}}
    {:ok, left, sound(body, "rotate_item", at), false}
  end

  def use(_body, _at, _item), do: :pass

  @doc "A frame with one of `item`, or nothing, put in it by a command (`setItem`), and its sound."
  def filled(%Body{data: data} = body, at, item) do
    item = item && %{item | count: 1}
    {%{body | data: %{data | item: item}}, item && sound(body, "add_item", at)}
  end

  @doc "The sound of its placing."
  def placed(body, at), do: sound(body, "place", at)

  defp sound(%Body{type: "minecraft:" <> name}, what, at),
    do: {:sound, "minecraft:entity.#{name}.#{what}", "neutral", at, 1.0, 1.0}
end
