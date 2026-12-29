defmodule Valimc.Entity.Cart do
  @moduledoc """
  Minecarts (`AbstractMinecart`, VMC-046b2, VMC-046b3): the one a mob or
  player rides, the chest and hopper minecarts with their slots and loot
  table, the furnace minecart with its fuel, the TNT minecart with its fuse,
  the spawner minecart with what a spawner holds and the command block
  minecart with its command. A body's data holds what the physics kernel
  (`Valimc.Physics.Kernel.carts/6`) keeps from tick to tick, the vehicle's
  damage and fire (`Valimc.Entity.Vehicle`), and the block it shows, when
  that is not its type's own (`display`, `offset`).

  A minecart never runs vanilla's `baseTick`: its fire does not burn down nor
  hurt it, only what it touches and lava do.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{EntityTypes, Float32, NBT}
  alias Valimc.Entity.{ItemBurning, Tags, Vehicle}
  alias Valimc.Living.{Burning, DamageSource}
  alias Valimc.Protocol.ItemTypes
  alias Valimc.Text.{Reader, Snbt}

  # The height of the block in it (`getDefaultDisplayOffset`), its slots and
  # how it moves; checked against vanilla's by `check_minecarts.exs`.
  @types %{
    "minecraft:minecart" => %{offset: 6, slots: 0, kind: :rideable},
    "minecraft:chest_minecart" => %{offset: 8, slots: 27, kind: :container},
    "minecraft:furnace_minecart" => %{offset: 6, slots: 0, kind: :furnace},
    "minecraft:hopper_minecart" => %{offset: 1, slots: 5, kind: :container},
    "minecraft:tnt_minecart" => %{offset: 6, slots: 0, kind: :other},
    "minecraft:spawner_minecart" => %{offset: 6, slots: 0, kind: :other},
    "minecraft:command_block_minecart" => %{offset: 6, slots: 0, kind: :other}
  }
  # A spawner minecart has no item.
  @by_item for type <- Map.keys(@types),
               type != "minecraft:spawner_minecart",
               into: %{},
               do: {ItemTypes.id(type), type}
  tagged(fuels(tags), do: ids(tags, "item", "furnace_minecart_fuel"))

  # `MinecartFurnace`: what one item burns, and the most it holds.
  @fuel 3600
  @full 32_000

  # `MinecartTNT`: its fuse once lit, and the horizontal speed squared that
  # sets it off (0.01F).
  @fuse 80
  @hard Float32.round(0.01)

  @kept [:flipped, :stuck, :fall, :wet, :lava, :first]
  @no_output {:string, ""}

  @doc "Every minecart type that is modelled, with its facts."
  def types, do: @types
  def cart?(type), do: is_map_key(@types, type)

  @doc "The minecart type item `id` places, or nil."
  def of_item(id), do: Map.get(@by_item, id)
  def slots(type), do: Map.fetch!(@types, type).slots

  @doc "What it leaves when broken (`getDropItem`): of two only the minecart."
  def drop(type) when type in ["minecraft:spawner_minecart", "minecraft:command_block_minecart"],
    do: "minecraft:minecart"

  def drop(type), do: type

  @doc "The item picking it gives (`getPickResult`)."
  def picked("minecraft:spawner_minecart"), do: "minecraft:minecart"
  def picked(type), do: type

  @doc "How many ride it at most: only the plain one takes anybody (`isRideable`)."
  def seats(type), do: if(Map.fetch!(@types, type).kind == :rideable, do: 1, else: 0)

  @doc "A fresh minecart's data."
  def data(type) do
    common =
      Map.merge(Vehicle.data(), %{
        flipped: false,
        stuck: {0.0, 0.0, 0.0},
        fall: 0.0,
        wet: false,
        lava: false,
        # `Entity.firstTick`: water it is made in makes no splash.
        first: true,
        display: nil,
        offset: nil
      })

    Map.merge(common, own(type))
  end

  defp own("minecraft:chest_minecart"), do: %{items: %{}, loot_table: nil, loot_seed: 0}

  # `enabled` until an activator rail with power stops it.
  defp own("minecraft:hopper_minecart"),
    do: Map.put(own("minecraft:chest_minecart"), :enabled, true)

  defp own("minecraft:furnace_minecart"), do: %{fuel: 0, push_x: 0.0, push_y: 0.0, push_z: 0.0}

  # `fuse` -1 until lit; `lit` once clients are to hear of it; `blast` the
  # speed squared of a hit that sets it off at once; `lit_by` who lit it.
  defp own("minecraft:tnt_minecart"),
    do: %{fuse: -1, power: 4.0, speed_factor: 1.0, lit: false, blast: nil, lit_by: nil}

  # `BaseSpawner`'s, its next spawn and the potentials as they are saved.
  defp own("minecraft:spawner_minecart"),
    do: %{
      delay: 20,
      min_delay: 200,
      max_delay: 800,
      count: 4,
      max_nearby: 6,
      player_range: 16,
      spawn_range: 4,
      spawn_data: nil,
      potentials: NBT.list([])
    }

  # `BaseCommandBlock`'s; `ran` the game tick it last ran in,
  # `idle` the ticks since an activator rail last ran it.
  defp own("minecraft:command_block_minecart"),
    do: %{
      command: "",
      successes: 0,
      track: true,
      output: nil,
      updates: true,
      ran: nil,
      idle: 0
    }

  defp own(_type), do: %{}

  @doc "Its entity data beyond `Entity`'s."
  def values(%{type: type, data: data}) do
    offset = Map.fetch!(@types, type).offset

    Vehicle.values(data) ++
      [{:cart_display, data.display, nil}, {:cart_offset, data.offset || offset, offset}] ++
      case data do
        %{fuel: fuel} ->
          [{:furnace_cart_fuel, fuel > 0, false}]

        %{command: command, output: output} ->
          [{:cart_command, command, ""}, {:cart_command_output, output || @no_output, @no_output}]

        _ ->
          []
      end
  end

  @doc """
  The kernel's minecart for `body` at `position`: `signal` what a comparator
  reads of its container, nil while its loot is not rolled; `intent` where
  the player riding it wants to go, or nil.
  """
  def input(%{type: type, data: data} = body, {x, y, z}, signal, intent) do
    facts = EntityTypes.fetch(type)

    data
    |> Map.take(@kept)
    |> Map.merge(%{
      position: {x * 1.0, y * 1.0, z * 1.0},
      velocity: body.velocity,
      yaw: body.yaw,
      on_ground: body.on_ground,
      no_gravity: body.no_gravity,
      size:
        {Float32.round(facts.width), Float32.round(facts.height), Float32.round(facts.eye_height)},
      kind: Map.fetch!(@types, type).kind,
      signal: signal,
      push: with(%{push_x: x, push_y: y, push_z: z} <- data, do: {x, y, z}, else: (_ -> nil)),
      occupied: body.passengers != [],
      intent: intent
    })
  end

  @doc """
  The body after a tick, from the kernel's `cart` and `outcome`: `{:ok,
  body, met}` (`ItemBurning.contacts/6`), `{:broken, met}` once fire, lava or a cactus broke it, or for a TNT
  minecart `{:explodes, speed2, primed}` or `:gone`. `rain` tells whether it
  stands in rain, `explodes` whether TNT does (the `tnt_explodes` rule), `melts`
  whether powder snow does of a burning one (`mob_griefing`).
  """
  def tick(%{data: data} = body, cart, outcome, rain, explodes \\ true, melts \\ true) do
    data = data |> Vehicle.wear() |> Map.merge(Map.take(cart, @kept))
    # An activator rail works between its moves and what it ends in.
    {moves, ends} = Enum.split(outcome.touched, -1)

    hurt =
      if not Tags.invulnerable?(body.preserved),
        do: &struck(&1, &2, DamageSource.ignites?(&3), false, flat(cart.velocity))

    with {:ok, data} <- blown(data, explodes),
         :ok <- fell(data, outcome.fell, explodes),
         {data, false, heard} <- ItemBurning.contacts(data, moves, rain, hurt, melts),
         data = activated(data, body.type, outcome.activated, explodes),
         {data, false, heard} <- ItemBurning.contacts(data, ends, rain, hurt, melts, heard),
         {:lava, data, false, heard} <- lava(data, outcome.lava, hurt, heard),
         {:ok, data} <- after_move(data, cart, outcome, explodes) do
      {:ok,
       %{
         body
         | velocity: cart.velocity,
           yaw: cart.yaw,
           pitch: 0.0,
           on_ground: cart.on_ground,
           data: data
       }, heard}
    else
      {:lava, _, true, heard} -> {:broken, heard}
      # Broken before that, it still sizzles in the lava it is in.
      {_, true, heard} -> {:broken, if(outcome.lava, do: heard ++ [:sizzle], else: heard)}
      ends -> ends
    end
  end

  # `activateMinecart`: the activator rail it ran on, with power or without.
  defp activated(data, _type, nil, _explodes), do: data
  defp activated(%{enabled: _} = data, _type, power, _explodes), do: %{data | enabled: not power}

  defp activated(%{fuse: fuse} = data, _type, true, explodes) when fuse < 0,
    do: primed(data, explodes)

  defp activated(data, "minecraft:minecart", true, _explodes), do: shaken(data)
  defp activated(data, _type, _power, _explodes), do: data

  defp shaken(%{hurt: 0} = data),
    do: %{data | hurt: 10, hurt_dir: -data.hurt_dir, damage: 50.0}

  defp shaken(data), do: data

  defp lava(data, false, _hurt, heard), do: {:lava, data, false, heard}

  defp lava(data, true, hurt, heard) do
    {:ok, ignition} = Burning.lava(data.fire_ticks, false, 1.0)
    data = %{data | fire_ticks: ignition.ticks}

    if hurt do
      {data, gone} = hurt.(data, 4.0, :lava)
      {:lava, data, gone, heard ++ [:sizzle]}
    else
      {:lava, data, false, heard}
    end
  end

  # The rest of the type's own tick, after `super.tick`.
  defp after_move(%{fuel: _} = data, cart, _outcome, _explodes),
    do: {:ok, burned(data, cart.push)}

  defp after_move(%{fuse: fuse} = data, _cart, %{hit: hit, speed: speed}, explodes) do
    speed2 = flat(speed)

    cond do
      fuse == 0 -> explode(data, speed2, explodes)
      hit and speed2 >= @hard -> explode(%{data | fuse: max(fuse - 1, -1)}, speed2, explodes)
      true -> {:ok, %{data | fuse: max(fuse - 1, -1)}}
    end
  end

  defp after_move(%{command: _} = data, _cart, _outcome, _explodes),
    do: {:ok, %{data | idle: data.idle + 1}}

  defp after_move(data, _cart, _outcome, _explodes), do: {:ok, data}

  # A burning arrow's hit since its last tick.
  defp blown(%{blast: speed2} = data, explodes) when speed2 != nil,
    do: explode(%{data | blast: nil}, speed2, explodes)

  defp blown(data, _explodes), do: {:ok, data}

  # `MinecartTNT.causeFallDamage`.
  defp fell(%{fuse: _} = data, fell, explodes) do
    with {_block, distance} <- Enum.find(fell, &(elem(&1, 1) >= 3.0)),
         {:ok, _} <- explode(data, :math.pow(distance / 10.0, 2), explodes),
         do: :ok,
         else: (
           nil -> :ok
           done -> done
         )
  end

  defp fell(_data, _fell, _explodes), do: :ok

  # `MinecartTNT.explode`: without the rule a lit one goes out with itself.
  defp explode(%{fuse: fuse}, speed2, true), do: {:explodes, speed2, fuse > -1}
  defp explode(%{fuse: fuse}, _speed2, false) when fuse > -1, do: :gone
  defp explode(data, _speed2, false), do: {:ok, data}

  # `primeFuse`.
  defp primed(data, true), do: %{data | fuse: @fuse, lit: true}
  defp primed(data, false), do: data

  @doc """
  The power of a TNT minecart's explosion (`MinecartTNT.explode`) at the
  horizontal speed squared `speed2`, `random` in 0..1.
  """
  def power(%{power: power, speed_factor: factor}, speed2, random),
    do: Float32.round(power + factor * random * 1.5 * min(:math.sqrt(speed2), 5.0))

  @doc """
  `VehicleEntity.hurtServer` of a vehicle's `data`: `{data, gone}`. Fire and
  explosions (`ignites`) and a hit at speed light a TNT minecart, which stays;
  `creative` a creative player's hit, `speed2` its horizontal speed squared.
  """
  def struck(%{fuse: fuse} = data, amount, ignites, creative, speed2) do
    {data, broken} = Vehicle.hurt(data, amount)

    cond do
      not ignites and (creative or not broken) ->
        {data, creative}

      not ignites and speed2 < @hard ->
        {data, true}

      fuse < 0 ->
        short = :rand.uniform(20) + :rand.uniform(20) - 2
        {%{data | fuse: short, lit: true}, false}

      true ->
        {data, false}
    end
  end

  def struck(data, amount, _ignites, creative, _speed2) do
    {data, broken} = Vehicle.hurt(data, amount)
    {data, broken or creative}
  end

  defp flat({x, _, z}), do: x * x + z * z

  # `MinecartFurnace.tick`.
  defp burned(%{fuel: fuel} = data, push) do
    fuel = max(fuel - 1, 0)
    # Its height, from a slope, is kept but never saved.
    {x, y, z} = if fuel == 0, do: {0.0, 0.0, 0.0}, else: push
    %{data | fuel: fuel, push_x: x, push_y: y, push_z: z}
  end

  @doc """
  `MinecartFurnace.addFuel`: the data after `stack` was put in by someone at
  `from`, whom it leaves behind, or `:refused`.
  """
  def fuel(%{data: %{fuel: fuel} = data}, {x, _, z}, stack, {px, _, pz}) do
    if stack != nil and stack.item_id in fuels() and fuel + @fuel <= @full,
      do: {:ok, %{data | fuel: fuel + @fuel, push_x: x - px, push_y: 0.0, push_z: z - pz}},
      else: :refused
  end

  def fuel(_body, _at, _stack, _from), do: :refused

  @doc "The way a minecart faces as its riders get off (`getMotionDirection`), `{x, z}`."
  def forward(yaw, flipped) do
    quarter = Integer.mod(floor(yaw / 90.0 + 0.5) + if(flipped, do: 3, else: 1), 4)
    # South, west, north, east (`Direction.from2DDataValue`).
    elem({{0, 1}, {-1, 0}, {0, -1}, {1, 0}}, quarter)
  end

  @doc """
  A command block's `data` as loading it over `before` leaves it: only what it
  tracks and updates, and another command has had no success yet.
  """
  def loaded(%{track: track, updates: updates} = data, before) do
    %{
      data
      | output: if(track, do: data.output),
        ran: if(updates, do: data.ran),
        successes: if(data.command == before.command, do: data.successes, else: 0)
    }
  end

  def loaded(data, _before), do: data

  @doc """
  What generation gave a minecart (`preserved`, a mineshaft's loot table) in
  its data: `{data, preserved}`, what is not its own left as it was.
  """
  def from_preserved(preserved, %{loot_table: _} = data) when is_binary(preserved) do
    case Snbt.parse_compound(Reader.new(preserved)) do
      {{:compound, %{"LootTable" => {:string, table}} = tags}, _} ->
        seed =
          case tags["LootTableSeed"] do
            {kind, seed} when kind in [:long, :int] -> seed
            _ -> 0
          end

        {%{data | loot_table: table, loot_seed: seed}, nil}

      _ ->
        {data, preserved}
    end
  end

  def from_preserved(preserved, data), do: {data, preserved}
end
