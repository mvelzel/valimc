defmodule Valimc.Blocks.Dispensing do
  @moduledoc """
  What a dispenser does with an item and where it puts it (VMC-049a, VMC-110f), from
  DispenserOracle's facts (`priv/physics/dispensers.json`).

  The component `minecraft:dispense_behavior`, which every item has, names a list of
  behaviours of the registry of that name, tried in order until one does something or
  refuses for all (`Valimc.World.Section.Dispensers`). A behaviour is its type's name, or
  with settings `{:shoot_projectile, config}` (where from, how fast, with how much spread
  and what sound) and `{:transform_block, name}`. A dropper has a list of its own.
  """
  use Valimc.Data.Tags
  alias Valimc.Blocks.{FallingBlock, HandUse, Placement, Rails, RespawnAnchor}
  alias Valimc.Data.{BlockFacts, Blocks, Float32, FloatProvider, Registries, TagFacts}
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @component "minecraft:dispense_behavior"
  # Vanilla's behaviour types without settings.
  @plain ~w(brush_armadillo charge_respawn_anchor convert_to_mud drop_item empty_bucket equip
            equip_chest equip_sulfur_cube fill_bottle fill_bucket grow_plant ignite
            insert_into_container place_armor_stand place_block place_boat place_minecart shear
            spawn_golem_from_carved_pumpkin spawn_mob spawn_tnt
            spawn_wither_from_wither_skeleton_skull)a
  @types Map.new(@plain, &{"minecraft:#{&1}", &1})
  # What an item that shoots flies as (`ProjectileItem.asProjectile`).
  @shot Map.new(
          %{
            "arrow" => "arrow",
            "tipped_arrow" => "arrow",
            "spectral_arrow" => "spectral_arrow",
            "snowball" => "snowball",
            "ice_ball" => "ice_ball",
            "egg" => "egg",
            "blue_egg" => "egg",
            "brown_egg" => "egg",
            "experience_bottle" => "experience_bottle",
            "splash_potion" => "splash_potion",
            "lingering_potion" => "lingering_potion",
            "fire_charge" => "small_fireball",
            "firework_rocket" => "firework_rocket",
            "wind_charge" => "wind_charge"
          },
          fn {item, entity} -> {ItemTypes.id(item), "minecraft:" <> entity} end
        )

  # `OminousItemSpawner`'s, for what is not shot by itself.
  @default_shot %{
    offset: {0.0, 0.1, 0.0},
    scale: 0.699999988079071,
    power: Float32.round(1.1),
    uncertainty: 6.0,
    sound: nil
  }

  tagged lists(tags) do
    lists = TagFacts.read!("physics/dispensers.json", tags)["behaviours"]

    sound = fn sound ->
      {Registries.sound(sound["sound"]), FloatProvider.parse(sound["volume"]),
       FloatProvider.parse(sound["pitch"])}
    end

    read = fn
      %{"type" => "minecraft:shoot_projectile"} = shot ->
        {:shoot_projectile,
         %{
           offset: List.to_tuple(for(at <- shot["offset"], do: at * 1.0)),
           scale: shot["scale"] * 1.0,
           power: Float32.round(shot["power"]),
           uncertainty: Float32.round(shot["uncertainty"]),
           sound: if(shot["sound"], do: sound.(shot["sound"]))
         }}

      %{"type" => "minecraft:transform_block", "transformer" => name} ->
        {:transform_block, name}

      %{"type" => type} ->
        Map.fetch!(@types, type)
    end

    for name <- Registries.names(tags, @component),
        into: %{},
        do: {name, Enum.map(lists[name], read)}
  end

  tagged(swallowed(tags), do: ids(tags, "item", "sulfur_cube_swallowable"))

  # `Direction.get3DDataValue` order.
  @faces [{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}]

  @doc "What a dispenser tries with `stack`, in order (`DispenserBlock.getDispenseMethods`)."
  def behaviours(%ItemStack{} = stack) do
    case ItemStack.component(stack, @component) do
      name when is_binary(name) -> Map.get(lists(), name, [])
      nil -> []
    end
  end

  @doc "What a dropper tries with anything."
  def dropped, do: Map.get(lists(), "minecraft:dropper", [])

  @doc "Whether a sulfur cube swallows `stack` from a dispenser."
  def swallowed?(%ItemStack{item_id: item}), do: item in swallowed()

  @eggs for id <- 1..(ItemTypes.count() - 1),
            String.ends_with?(ItemTypes.item(id)["name"], "_spawn_egg"),
            into: MapSet.new(),
            do: id

  @doc "Whether `stack` is a spawn egg."
  def spawn_egg?(%ItemStack{item_id: item}), do: MapSet.member?(@eggs, item)
  def spawn_egg?(nil), do: false

  @doc "The entity `stack` flies as when it is shot by itself, or nil."
  def flies_as(%ItemStack{item_id: item}), do: @shot[item]

  @doc "How `stack`'s own list shoots it, else as an arrow (`OminousItemSpawner.spawnProjectile`)."
  def shot(%ItemStack{} = stack) do
    Enum.find_value(behaviours(stack), @default_shot, fn
      {:shoot_projectile, config} -> config
      _ -> nil
    end)
  end

  @doc "A facing's `get3DDataValue` (the smoke's direction, level event 2000)."
  def face(step), do: Enum.find_index(@faces, &(&1 == step))

  # A shulker box of each colour facing each way, by its item.
  @boxes (for id <- Blocks.classes()["ShulkerBoxBlock"], name = Blocks.name(id), into: %{} do
            faces = for face <- ~w(down up north south west east), do: %{"facing" => face}
            {ItemTypes.id(name), List.to_tuple(Enum.map(faces, &Blocks.state(name, &1)))}
          end)
  @snow Blocks.default_state("powder_snow")
  @mud Blocks.default_state("mud")
  tagged(muddies(tags), do: MapSet.new(block_states(tags, "convertible_to_mud")))
  @up 1

  @doc "The side a dispenser along `step` sets a block on: the floor's, or its own over air."
  def side(step, below), do: if(BlockFacts.air?(below), do: face(step), else: @up)

  @doc """
  What `kind` of `stack`, dispensed along `step`, makes of the block `front`
  before the dispenser, `below` being the one under that: `:next` where it does nothing with
  it, `:stop` where nothing else is to either, or

      %{block: the new state, sound: {name, volume, pitch}, event: game event,
        at: :front | :dispenser, left: the item it leaves or nil}

  with the sound and the event `at` the changed block or the dispenser. A
  shulker box also needs the room to be free of bodies, and any other block goes
  as a hand's would (`Placement.dispensed/2`).
  """
  def change(kind, stack, step, front, below)

  # `PlaceBlockDispenseBehavior` of a shulker box: it opens along the dispenser, on a floor up.
  # Every box is of stone's sounds (`BlockItem.place`).
  def change(:place_block, %{item_id: item}, step, front, below) when is_map_key(@boxes, item) do
    side = side(step, below)

    if Placement.replaced?(front, item, side),
      do: %{
        block: elem(Map.fetch!(@boxes, item), side),
        sound: {"minecraft:block.stone.place", 1.0, 0.8},
        event: :block_place,
        at: :front,
        left: nil
      },
      else: :next
  end

  # `SolidBucketItem.emptyContents`.
  def change(:empty_bucket, _stack, _step, front, _below) do
    if BlockFacts.air?(front),
      do: %{
        block: @snow,
        sound: {"minecraft:item.bucket.empty_powder_snow", 1.0, 1.0},
        event: :fluid_place,
        at: :front,
        left: "bucket"
      },
      else: :next
  end

  def change(:charge_respawn_anchor, _stack, _step, front, _below) do
    cond do
      RespawnAnchor.charges(front) == nil ->
        :next

      charged = RespawnAnchor.charged(front) ->
        %{
          block: charged,
          sound: {"minecraft:block.respawn_anchor.charge", 1.0, 1.0},
          event: :block_change,
          at: :front,
          left: nil
        }

      true ->
        :stop
    end
  end

  def change(:convert_to_mud, stack, _step, front, _below) do
    if HandUse.water_bottle?(stack) and MapSet.member?(muddies(), front),
      do: %{
        block: @mud,
        sound: {"minecraft:item.bottle.empty", 1.0, 1.0},
        event: :fluid_place,
        at: :dispenser,
        left: "glass_bottle"
      },
      else: :next
  end

  @doc """
  `DispenserBlockEntity.getRandomSlot`: a slot holding a stack, each with the
  same chance (`random.(n)` draws `0..n-1`), or nil when all are empty.
  """
  def random_slot(slots, random) do
    slots
    |> Tuple.to_list()
    |> Enum.with_index()
    |> Enum.reduce({nil, 1}, fn
      {nil, _}, acc ->
        acc

      {_stack, index}, {chosen, odds} ->
        {if(random.(odds) == 0, do: index, else: chosen), odds + 1}
    end)
    |> elem(0)
  end

  @doc """
  `DropItemDispenseBehavior.spawnItem`'s start and velocity for an item
  dispensed from `cell` facing `step` (`getDispensePosition` 0.7 out, lowered
  by half the item's height, 6 accuracy), drawing on `float.()` in `[0, 1)`.
  """
  def drop({x, y, z}, {sx, sy, sz} = _step, float) do
    lower = if sy != 0, do: 0.125, else: 0.15625
    position = {x + 0.5 + 0.7 * sx, y + 0.5 + 0.7 * sy - lower, z + 0.5 + 0.7 * sz}
    pow = float.() * 0.1 + 0.2
    spread = 0.0172275 * 6
    triangle = fn mean -> mean + spread * (float.() - float.()) end
    vx = triangle.(sx * pow)
    vy = triangle.(0.2)
    vz = triangle.(sz * pow)
    {position, {vx, vy, vz}}
  end

  @doc """
  Where a boat `width` wide leaves `cell` facing `step` and its yaw
  (`PlaceBoatDispenseBehavior`): `{:ok, position, yaw}` into the water in
  front (`front` its state) or the air over water (`below`), else `:next`.
  """
  def boat({x, y, z}, {sx, sy, sz} = step, width, front, below) do
    out = 0.5625 + width / 2.0

    rise =
      cond do
        FallingBlock.water?(front) -> 1.0
        BlockFacts.air?(front) and FallingBlock.water?(below) -> 0.0
        true -> nil
      end

    # `Direction.toYRot`; up and down face east.
    yaw = Map.get(%{{0, 0, 1} => 0.0, {-1, 0, 0} => 90.0, {0, 0, -1} => 180.0}, step, 270.0)

    if rise,
      do: {:ok, {x + 0.5 + sx * out, y + 0.5 + sy * 1.125 + rise, z + 0.5 + sz * out}, yaw},
      else: :next
  end

  @doc """
  Where a minecart leaves `cell` facing `step` (`PlaceMinecartDispenseBehavior`):
  `{:ok, position}` onto the rail in front (`front` its state) or, through
  air, the one below that (`below`), else `:next`.
  """
  def cart({x, y, z}, {sx, sy, sz}, front, below) do
    rise =
      cond do
        Rails.rail?(front) -> if(Rails.slope?(front), do: 0.6, else: 0.1)
        not BlockFacts.air?(front) or not Rails.rail?(below) -> nil
        sy != -1 and Rails.slope?(below) -> -0.4
        true -> -0.9
      end

    if rise,
      do: {:ok, {x + 0.5 + sx * 1.125, y + sy + rise, z + 0.5 + sz * 1.125}},
      else: :next
  end

  @doc "Where a projectile starts from `cell` facing `step` (`getDispensePosition`)."
  def launch({x, y, z}, {sx, sy, sz}, %{offset: {ox, oy, oz}, scale: scale}),
    do: {x + 0.5 + scale * sx + ox, y + 0.5 + scale * sy + oy, z + 0.5 + scale * sz + oz}

  @doc """
  `DispenserBlockEntity.insertItem`: `stack` merged into the first slots that
  take it, then empty ones; `{slots, rest}` (rest nil when all fit).
  """
  def insert(slots, stack) do
    max = ItemStack.max_stack_size(stack)

    Enum.reduce_while(0..(tuple_size(slots) - 1), {slots, stack}, fn index, {slots, stack} ->
      target = elem(slots, index)

      if target == nil or ItemStack.same_item?(stack, target) do
        held = if target, do: target.count, else: 0
        moved = min(stack.count, max - held)

        slots =
          if moved > 0,
            do: put_elem(slots, index, %{stack | count: held + moved}),
            else: slots

        rest = if moved == stack.count, do: nil, else: %{stack | count: stack.count - moved}
        if rest == nil, do: {:halt, {slots, nil}}, else: {:cont, {slots, rest}}
      else
        {:cont, {slots, stack}}
      end
    end)
  end
end
