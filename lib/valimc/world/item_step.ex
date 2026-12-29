defmodule Valimc.World.ItemStep do
  @moduledoc """
  Item ticks through the physics kernel (VMC-077l): vanilla's `ItemEntity.tick`
  movement (currents, gravity or buoyancy, collision with blocks and the
  border, bounce, block speed and friction, the push out of a block) and what
  the blocks it passes do to it (cobwebs, bubble columns, honey, VMC-097k) for
  many items in one call. The region owner runs it in its items phase; ageing
  stays here. An item the kernel cannot step (near a chunk that cannot be
  read, out of bounds) keeps its state.
  """
  alias Valimc.Entity.{ItemBurning, ItemMotionState, OrbMotion}
  alias Valimc.Physics.Kernel
  alias Valimc.World.RainQuery

  @doc """
  The items a region owner's tick moves: each item `%{position, motion}`
  stepped over published rows and the current border, those the kernel could
  not step left out.
  """
  def steps([]), do: []

  def steps(items) do
    for {:ok, item} <- run(Valimc.World.View.new(), items, Valimc.World.Clock.border_snapshot()),
        ItemMotionState.valid?(item.motion),
        do: item
  end

  @doc """
  The experience orbs a region owner's tick moves (VMC-077i): each orb
  `%{position, motion, target}` stepped like `steps/1`'s items, pulled toward
  its `target` (nil when it follows no player), jumping in lava as its `uuid`
  and the game time have it.
  """
  def orb_steps([]), do: []

  def orb_steps(orbs) do
    for {:ok, orb} <-
          run_orbs(Valimc.World.View.new(), orbs, Valimc.World.Clock.border_snapshot()),
        ItemMotionState.valid?(orb.motion),
        do: orb
  end

  @doc """
  The next state of each orb `%{position, motion, target}`, as `run/3`'s for
  items. An orb's optional `draws` (four integers below 2^24) are the jump in
  lava's `nextFloat` draws; its `uuid`'s at this game time otherwise. `world` as `run/5`'s.
  """
  def run_orbs(view, orbs, border, rain \\ nil, world \\ nil) do
    time = Valimc.World.GameTick.current()

    inputs =
      Enum.map(orbs, fn %{position: {x, y, z}, motion: m} = orb ->
        draws = Map.get_lazy(orb, :draws, fn -> OrbMotion.hop(orb.uuid, time) end)

        {{x * 1.0, y * 1.0, z * 1.0}, m.velocity, {m.on_ground, m.no_gravity, m.in_water},
         Map.get(m, :stuck), Map.get(m, :fallen, 0.0), Map.get(orb, :target), draws}
      end)

    {:ok, results} = Kernel.orbs(view, inputs, border, world || world())
    rain = rain || rain(view)
    Enum.zip_with(orbs, results, &result(&1, &2, false, rain))
  end

  @doc """
  The next state of each `%{position, motion: %ItemMotionState{}}` (other keys
  pass through; `fire_immune` for one fire cannot hurt, `invulnerable` for one nothing does): `{:ok, item}` with
  `dead` whether it burned up, `on_fire` the flag clients see, `sounds` what is
  heard of its burning (`ItemBurning`) and `met` what it met
  (`Loose.effects/3`), or `{:error, reason}` per item, in order. `rain`
  tells whether it rains on a
  body at a position with its top at a height (`RainQuery` over `view` when
  nil), `world` is `Kernel.items/4`'s, this dimension's and a fresh draw when
  nil.
  """
  def run(view, items, border, rain \\ nil, world \\ nil) do
    inputs =
      Enum.map(items, fn %{position: {x, y, z}, motion: m} ->
        {{x * 1.0, y * 1.0, z * 1.0}, m.velocity,
         {m.on_ground, m.no_gravity, m.in_water, m.age == 0}, Map.get(m, :stuck),
         Map.get(m, :fallen, 0.0)}
      end)

    {:ok, results} = Kernel.items(view, inputs, border, world || world())
    rain = rain || rain(view)
    Enum.zip_with(items, results, &result(&1, &2, true, rain))
  end

  # Whether lava pushes as it does in the Nether, and the seed.
  defp world, do: {Valimc.World.Attributes.fast_lava?(Valimc.World.Dimension.current()), draw()}
  defp draw, do: :rand.uniform(16_777_216) - 1

  # A column that cannot be read is dry: the item keeps burning.
  defp rain(view), do: &(RainQuery.sample(&1, &2, view) == {:ok, true})

  # An item's counters tick with its motion; an orb's age is its owner's.
  # Both burn (VMC-034n4d): `dead` once fire, lava or a cactus took the last
  # of its health; rain where the move ended puts them out (VMC-034n4e).
  defp result(entity, {:ok, position, velocity, flags, fires, stuck, met}, item, rain) do
    {on_ground, lava, water, fallen} = flags
    motion = if item, do: ItemMotionState.tick(entity.motion), else: entity.motion
    {_, y, _} = position
    type = if item, do: "minecraft:item", else: "minecraft:experience_orb"
    # `isInRain` reads the block at its feet and at the top of its box.
    raining = fn -> rain.(position, y + Valimc.Data.EntityTypes.fetch(type).height) end
    immune = Map.get(entity, :fire_immune, false)
    spared = Map.get(entity, :invulnerable, false)

    {motion, dead, on_fire, doused, sounds} =
      ItemBurning.tick(motion, immune, lava, fires, raining, spared)

    # An item sizzles every tenth tick and at its end (`shouldPlayLavaHurtSound`).
    quiet = item and rem(motion.age, 10) != 0
    sounds = if quiet, do: Enum.reject(sounds, &(&1 == :sizzle)), else: sounds

    {:ok,
     Map.merge(entity, %{
       position: position,
       motion:
         motion
         |> Map.merge(%{velocity: velocity, on_ground: on_ground, in_water: water})
         |> Map.put(:stuck, stuck)
         |> Map.put(:fallen, fallen),
       dead: dead,
       on_fire: on_fire,
       doused: doused,
       sounds: sounds,
       met: met
     })}
  end

  defp result(_entity, :limit, _, _), do: {:error, :item_motion_limit}
  defp result(_entity, {:unreadable, position}, _, _), do: {:error, {:missing_block, position}}
end
