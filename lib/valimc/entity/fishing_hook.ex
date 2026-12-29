defmodule Valimc.Entity.FishingHook do
  @moduledoc """
  A fishing hook (VMC-034q, vanilla's `FishingHook`), an object body whose
  data holds what it keeps between ticks: its angler (`owner`, `%{uuid, id,
  player: true}`), whether it flies, holds something or bobs (`state`), its
  waits for a fish, whether one bites, the luck and lure of the rod it was
  cast with, what it holds (`hooked`, a network id) and the state of its own
  random (`java.util.Random`'s), so its waits and bites are vanilla's for the
  same start.

  `Physics.Kernel.hooks/6` runs its tick, `World.Section.Fishing` what comes
  of it. A hook is never saved (`EntityType.noSave`): its section's records,
  frames and exports pass over it.
  """
  import Bitwise
  alias Valimc.Blocks.Loot
  alias Valimc.Data.JavaRandom
  alias Valimc.Entity.Body

  @type_name "minecraft:fishing_bobber"
  @table "minecraft:gameplay/fishing"

  # What the kernel keeps in the body's data (`valimc_nif::hook::HookT`).
  @kept ~w(age in_water left_owner stuck fall state life nibble until_lured until_hooked
    fish_angle open_water out_of_water biting lure hooked deflected shared random)a

  @doc "The entity type."
  def type, do: @type_name

  @doc "Its data's defaults (`Body.new/1`)."
  def data,
    do: %{
      owner: nil,
      age: 0,
      world_tick: nil,
      in_water: false,
      left_owner: false,
      fire: 0,
      impulse: 0,
      stuck: {0.0, 0.0, 0.0},
      fall: 0.0,
      state: :flying,
      life: 0,
      nibble: 0,
      until_lured: 0,
      until_hooked: 0,
      fish_angle: 0.0,
      open_water: true,
      out_of_water: 0,
      biting: false,
      luck: 0,
      lure: 0,
      hooked: nil,
      deflected: nil,
      # `java.util.Random`'s state of the seed 0.
      shared: 25_214_903_917,
      random: 0
    }

  @doc """
  The hook `owner` casts from `feet`, with eyes at height `eye`, along
  `{yaw, pitch}` (`new FishingHook(player, ...)`): `{body, position}`. `luck`
  and `lure` (ticks off the wait) are the rod's.
  """
  def cast(owner, feet, eye, {yaw, pitch}, luck, lure, random \\ JavaRandom.create()) do
    hook = Valimc.Native.physics_hook_cast(feet, eye, {yaw * 1.0, pitch * 1.0}, lure, random)
    {:ok, body} = Body.new(@type_name)
    body = advance(%{body | data: %{body.data | owner: owner, luck: max(luck, 0)}}, hook)
    {body, hook.position}
  end

  @doc "The kernel's input of hook `body` at `position`."
  def input(%Body{data: data} = body, position) do
    data
    |> Map.take(@kept)
    |> Map.merge(%{
      position: position,
      velocity: body.velocity,
      yaw: body.yaw,
      pitch: body.pitch,
      on_ground: body.on_ground
    })
  end

  @doc "The body after the kernel's step `hook`, set alight by lava and put out by water."
  def advance(%Body{data: data} = body, hook, lava \\ false) do
    fire = if lava, do: 300, else: max(data.fire - 1, 0)
    fire = if hook.in_water, do: 0, else: fire

    %{
      body
      | velocity: hook.velocity,
        yaw: hook.yaw,
        pitch: hook.pitch,
        on_ground: hook.on_ground,
        data: data |> Map.merge(Map.take(hook, @kept)) |> Map.put(:fire, fire)
    }
  end

  @doc """
  The seed of the random numbers hook `uuid` shares with its clients at
  `game_time` (`synchronizedRandom`).
  """
  def shared(<<_::64, low::signed-64>>, game_time), do: bxor(low, game_time)

  @doc "The type's own entity data values, with vanilla's defaults (`Body.values/1`)."
  def values(%Body{data: data}),
    do: [
      {:hook_holds, if(data.hooked, do: data.hooked + 1, else: 0), 0},
      {:hook_biting, data.biting, false}
    ]

  @splash "minecraft:entity.generic.splash"
  @bite "minecraft:entity.fishing_bobber.splash"

  @doc "The sound of a hook that meets water."
  def splash, do: @splash

  @doc """
  What the server sends for a kernel's cue: `{:sound, name, source, volume,
  pitch}` at the hook, or `{:particles, name, position, count, spread, speed}`.
  """
  def cue({:splash, volume, pitch}), do: {:sound, @splash, "neutral", volume, pitch}
  def cue({:bite, volume, pitch}), do: {:sound, @bite, "neutral", volume, pitch}

  def cue({:particles, kind, at, count, spread, speed}),
    do: {:particles, "minecraft:#{kind}", at, count, spread, speed}

  @honey Valimc.Data.Blocks.default_state("honey_block")

  @doc "What a landing on a block of `state` sounds like (`Block.fallOn`), as `cue/1`'s."
  def landing({@honey, _fall}),
    do: [{:sound, "minecraft:block.honey_block.slide", "neutral", 1.0, 1.0}]

  def landing(_), do: []

  @doc """
  The wear of the rod that reels in hook `body` (`retrieve`), which `held` an
  item or anything else, or nil.
  """
  def wear(%Body{on_ground: true}, _held), do: 2
  def wear(_body, :item), do: 3
  def wear(_body, held) when held != nil, do: 5
  def wear(%Body{data: %{nibble: nibble}}, nil) when nibble > 0, do: 1
  def wear(_body, nil), do: 0

  @doc "The push that brings what a hook at `hook` holds to its angler at `owner` (`pullEntity`)."
  def pull({ox, oy, oz}, {x, y, z}), do: {(ox - x) * 0.1, (oy - y) * 0.1, (oz - z) * 0.1}

  @doc "How a catch flies from `hook` to `owner`."
  def thrown({ox, oy, oz}, {x, y, z}) do
    {dx, dy, dz} = {ox - x, oy - y, oz - z}
    lift = :math.sqrt(:math.sqrt(dx * dx + dy * dy + dz * dz)) * 0.08
    {dx * 0.1, dy * 0.1 + lift, dz * 0.1}
  end

  @doc "The value of a catch's experience orb and the hook's random after it."
  def orb(random) do
    {n, random} = JavaRandom.next_int(random, 6)
    {n + 1, random}
  end

  @doc """
  What a hook at `position` catches with `luck`, in open water or not
  (`BuiltInLootTables.FISHING`): `{:ok, stacks}`. Options: `:biome` there
  (junk differs in a jungle) and `:seed`.
  """
  def catch_items(position, open_water, luck, opts \\ []) do
    seed = Keyword.get_lazy(opts, :seed, fn -> :rand.uniform(1 <<< 62) end)
    hook = %{type: @type_name, properties: [{"fishing_hook/in_open_water", "#{open_water}"}]}
    Loot.entity_drops(@table, seed, position, hook, luck: luck, biome: opts[:biome])
  end
end
