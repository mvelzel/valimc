defmodule Valimc.Blocks.Dispensing do
  @moduledoc """
  What a dispenser does with an item and where it puts it (VMC-049a), from
  DispenserOracle's facts (`priv/physics/dispensers.json`: vanilla's
  `DispenserBlock.getDispenseMethod` for every item's default stack):

  - `:drop` (`DefaultDispenseItemBehavior`): one item flies out;
  - `{:projectile, config}` (`ProjectileDispenseBehavior`): the entity it
    shoots, power, spread, level event and start offset per facing;
  - `:equipment` (`EquipmentDispenseItemBehavior`): worn by a mob in front;
  - `:tnt`, `{:pour, fluid}` (water and lava buckets), `:fill` (an empty
    bucket), `:bone_meal`, `:flint` (flint and steel), `{:boat, type}`
    (VMC-046a1), `{:cart, type}` (VMC-046b2), `:armor_stand` (VMC-051c2): the
    registered behaviours
    ValiMC performs;
  - `:spawn_egg` (`SpawnEggItemBehavior`): its mob, in front;
  - `:mob_tool` (shears and a brush): used on the first mob in front that
    takes it (VMC-043k1), shears first on a full beehive and on leads
    (VMC-043j2);
  - `:swallow` (`SulfurCubeBlockDispenseItemBehavior`): into the first sulfur
    cube in front that swallows it, else dropped (VMC-043m6);
  - `{:let_out, fluid}` (the mob buckets): the fluid (nil for none) poured in
    front as a bucket's is, and the mob let out there;
  - `:bottle` (a glass bottle): filled at a full beehive or at water;
  - `:wax` (honeycomb): the copper in front waxed (VMC-043j3);
  - `:saddlebag` (a chest): on a tame donkey, mule or llama in front;
  - `:pumpkin` and `:skull` (a carved pumpkin, a wither skeleton skull): set
    where it may complete a golem or a wither (VMC-043m1, VMC-045b2b), else
    worn;
  - `:unsupported`: a registered behaviour ValiMC does not perform yet
    (shulker boxes...),
    which keeps the item and fails.

  A dropper always drops (`DropperBlock`), into a container in front first.
  """
  use Valimc.Data.Facts, "physics/dispensers.json"
  alias Valimc.Blocks.{FallingBlock, Rails}
  alias Valimc.Data.{BlockFacts, BucketFacts}
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @sulfur "net.minecraft.core.dispenser.SulfurCubeBlockDispenseItemBehavior"
  @spawn_egg "net.minecraft.core.dispenser.SpawnEggItemBehavior"
  @registered %{
    "tnt" => :tnt,
    "water_bucket" => {:pour, 2},
    "lava_bucket" => {:pour, 4},
    "bucket" => :fill,
    "bone_meal" => :bone_meal,
    "flint_and_steel" => :flint,
    "shears" => :mob_tool,
    "brush" => :mob_tool,
    "glass_bottle" => :bottle,
    "honeycomb" => :wax,
    "chest" => :saddlebag,
    "armor_stand" => :armor_stand,
    "carved_pumpkin" => :pumpkin,
    "wither_skeleton_skull" => :skull
  }
  # The minecarts ValiMC has.
  @carts ~w(minecart chest_minecart furnace_minecart hopper_minecart tnt_minecart
           command_block_minecart)
  @projectiles ~w(minecraft:arrow minecraft:snowball minecraft:egg minecraft:splash_potion
                  minecraft:lingering_potion minecraft:experience_bottle minecraft:small_fireball
                  minecraft:firework_rocket minecraft:wind_charge)

  projectile = fn
    _, false ->
      :unsupported

    p, true ->
      <<power::float-32>> = <<p["power"]::32>>
      <<uncertainty::float-32>> = <<p["uncertainty"]::32>>

      {:projectile,
       %{
         entity: p["entity"],
         power: power,
         uncertainty: uncertainty,
         event: p["event"],
         offsets: List.to_tuple(Enum.map(p["offsets"], &List.to_tuple/1))
       }}
  end

  sulfur = @sulfur
  boat = "net.minecraft.core.dispenser.BoatDispenseItemBehavior"
  spawn_egg = @spawn_egg
  cart = "net.minecraft.core.dispenser.MinecartDispenseItemBehavior"
  carts = Map.new(@carts, &{&1, true})
  projectiles = @projectiles
  registered = @registered

  # The mob buckets, by the fluid state id's kind they pour.
  buckets =
    for {_, row} <- BucketFacts.types(), into: %{} do
      "minecraft:" <> item = row["item"]
      {item, {:let_out, if(row["content"] == "minecraft:water", do: 2)}}
    end

  @behaviours (for {name, entry} <- @facts["items"], into: %{} do
                 behaviour =
                   case entry do
                     %{"kind" => "equipment", "dispensable" => dispensable} ->
                       if dispensable, do: :equipment, else: :drop

                     # Shot entities ValiMC has no body for yet (spectral
                     # arrows) are not dispensed.
                     %{"kind" => "projectile", "entity" => entity} = p ->
                       projectile.(p, entity in projectiles)

                     %{"kind" => "registered", "class" => ^sulfur} ->
                       :swallow

                     %{"kind" => "registered", "class" => ^boat} ->
                       {:boat, "minecraft:" <> name}

                     %{"kind" => "registered", "class" => ^cart} when is_map_key(carts, name) ->
                       {:cart, "minecraft:" <> name}

                     %{"kind" => "registered", "class" => ^spawn_egg} ->
                       :spawn_egg

                     %{"kind" => "registered"} ->
                       Map.get(registered, name) || Map.get(buckets, name, :unsupported)

                     _ ->
                       :unsupported
                   end

                 {ItemTypes.id(name), behaviour}
               end)

  unless Enum.all?(Map.keys(@registered), &(@behaviours[ItemTypes.id(&1)] == @registered[&1])) and
           match?({:projectile, %{entity: "minecraft:arrow"}}, @behaviours[ItemTypes.id("arrow")]),
         do: raise("Wrong dispenser facts")

  # `Direction.get3DDataValue` order.
  @faces [{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}]

  @doc "A dispenser's behaviour for `stack` (`getDispenseMethod`)."
  def behaviour(%ItemStack{item_id: item}), do: Map.get(@behaviours, item, :drop)

  @doc "Whether `stack` is a spawn egg (every `SpawnEggItem` registers its behaviour)."
  def spawn_egg?(%ItemStack{} = stack), do: behaviour(stack) == :spawn_egg
  def spawn_egg?(nil), do: false

  @doc "A facing's `get3DDataValue` (the smoke's direction, level event 2000)."
  def face(step), do: Enum.find_index(@faces, &(&1 == step))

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
  `DefaultDispenseItemBehavior.spawnItem`'s start and velocity for an item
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
  (`BoatDispenseItemBehavior`): `{:ok, position, yaw}` into the water in
  front (`front` its state) or the air over water (`below`), else `:drop`.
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
      else: :drop
  end

  @doc """
  Where a minecart leaves `cell` facing `step` (`MinecartDispenseItemBehavior`):
  `{:ok, position}` onto the rail in front (`front` its state) or, through
  air, the one below that (`below`), else `:drop`.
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
      else: :drop
  end

  @doc "Where a projectile starts from `cell` facing `step` (its config's offset)."
  def launch({x, y, z}, step, %{offsets: offsets}) do
    {ox, oy, oz} = elem(offsets, face(step))
    {x + 0.5 + ox, y + 0.5 + oy, z + 0.5 + oz}
  end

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
