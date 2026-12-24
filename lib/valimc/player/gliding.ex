defmodule Valimc.Player.Gliding do
  @moduledoc """
  Gliding with an elytra (VMC-046e, vanilla's `isFallFlying`), in the
  player's session.

  - The client asks to start (`START_FALL_FLYING`); a player in the air that
    wears something to glide with does (`tryToStartFallFlying`), and any
    other is told that it does not.
  - The kernel flies it (`Valimc.Player.Kinetics`): the player's tick says
    whether it still glides and what a wall it flew into hurts it.
  - Every second a glide wears one of the things it hangs on.
  - A firework rocket used while gliding pushes the player until it burns
    out: the rocket is a body of the world attached to the player
    (`Valimc.Entity.FireworkRocket`), and the session counts its ticks.

  The glide is the shared flag 7 of the player's input, which its observers
  and its own client are sent.
  """
  import Bitwise
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  alias Valimc.Data.{EffectTypes, Float32, Grid, PlayerPose}
  alias Valimc.Entity.{FireworkRocket, Store}
  alias Valimc.Living.{DamageSource, Durability}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{CreativeInventory, Equipment, Hand, Hurt, Input, Items, ItemUse, Packets}
  alias Valimc.Player.{Noise, PlayerList, PoseQuery, Projectiles}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.World

  @flag 0x80
  @levitation EffectTypes.id("levitation")
  @rocket ItemTypes.id("firework_rocket")
  # `Equipment`'s slots by their `equippable` name.
  @slots %{
    0 => "mainhand",
    1 => "offhand",
    2 => "feet",
    3 => "legs",
    4 => "chest",
    5 => "head"
  }
  @wear 20
  # The ticks between a glide's game events (VMC-051e).
  @heard 10

  @doc "Whether `player` glides."
  def gliding?(player),
    do: (Map.get(player, :input, %Input{}).shared_flags &&& @flag) != 0

  @doc "The input of a player that glides, or no longer does."
  def set(%Input{shared_flags: flags} = input, true), do: %{input | shared_flags: flags ||| @flag}

  def set(%Input{shared_flags: flags} = input, false),
    do: %{input | shared_flags: flags &&& bnot(@flag)}

  @doc "How many rockets push `player`."
  def rockets(player), do: length(Map.get(player, :rockets, []))

  @doc "Whether `player` wears something to glide with and rides nothing."
  def able?(player),
    do: Map.get(player, :vehicle) == nil and gliders(Map.get(player, :equipment, %{})) != []

  @doc "The slots of `equipment` (`Valimc.Player.Equipment`) that hold a glider."
  def gliders(equipment), do: for({slot, stack} <- equipment, glides?(stack, slot), do: slot)

  @doc """
  `LivingEntity.canGlideUsing`: whether `stack` carries a glider worn in
  `slot`: an item made for the slot whose next wear does not break it.
  """
  def glides?(%ItemStack{} = stack, slot) do
    name = @slots[slot]

    ItemStack.component(stack, "minecraft:glider") != nil and
      match?(%{"slot" => ^name}, ItemStack.component(stack, "minecraft:equippable")) and
      not Durability.breaks_next?(stack)
  end

  @doc "The client starts to glide; what cannot is told so."
  def start(state) do
    player = state.player

    if Input.loaded?(player.input) and not gliding?(player) and startable?(state),
      do: put(state, true),
      else: stop(state)
  end

  defp startable?(%{player: player} = state) do
    state.life_stage == :alive and not player.motion.on_ground and not player.abilities.flying and
      not Map.has_key?(player.living.effects, @levitation) and able?(player) and dry?(player)
  end

  # `isInLiquid`, where it is now.
  defp dry?(player) do
    case PoseQuery.run(player) do
      {:ok, %{kinetics: %{water: water, lava: lava}}} -> not water and not lava
      _ -> false
    end
  end

  @doc "The player glides no more, and its client hears it whatever it thought."
  def stop(state), do: put(state, false)

  defp put(state, gliding) do
    player = %{state.player | input: set(state.player.input, gliding)}
    PlayerList.update(state.connection, player)
    send_packets(state, [Packets.player_flags(player)])
    %{state | player: player, player_flags_view: Packets.shared_flags(player)}
  end

  @doc """
  After a tick of the player's motion (`kinetics`, the kernel's): the glide
  goes on, wearing what it hangs on every second, or ends, and the wall it
  flew into hurts.
  """
  def tick(%{simulation_due: true, player: player} = state, kinetics) do
    state =
      if Map.get(player, :rockets, []) != [], do: burn(state), else: state

    cond do
      not gliding?(player) -> count(state, 0)
      not kinetics.gliding -> state |> count(0) |> stop()
      true -> state |> flown() |> wall(kinetics.wall)
    end
  end

  def tick(state, _kinetics), do: state

  defp count(%{player: %{glide_ticks: _} = player} = state, 0),
    do: %{state | player: Map.delete(player, :glide_ticks)}

  defp count(state, 0), do: state
  defp count(state, n), do: %{state | player: Map.put(state.player, :glide_ticks, n)}

  defp flown(state) do
    ticks = Map.get(state.player, :glide_ticks, 0) + 1
    state = count(state, ticks)
    if rem(ticks, @heard) == 0, do: Noise.make(state.player, :elytra_glide)
    if rem(ticks, @wear) == 0, do: wear(state), else: state
  end

  # One point of wear on one of the gliders.
  defp wear(state) do
    case gliders(state.player.equipment) do
      [] ->
        state

      slots ->
        slot = Equipment.slot(state.inventory, Enum.random(slots))
        stack = Inventory.get(state.inventory, slot)

        {left, broken} = Durability.hurt_and_break(stack, 1, state.inventory.infinite_materials)
        state = ItemUse.broke(state, broken, slot)

        if left == stack do
          state
        else
          inventory = state.inventory |> Inventory.put(slot, left) |> Inventory.advance()

          %{state | inventory: inventory}
          |> CreativeInventory.resync_inventory()
          |> ItemUse.publish_equipment()
        end
    end
  end

  defp wall(state, damage) when damage > 0 do
    Hand.sound(state, wall_sound(damage), :player, true)
    hit = %{source: DamageSource.new(:fly_into_wall), amount: damage}
    {_, state} = Hurt.hurt(state, hit)
    state
  end

  defp wall(state, _damage), do: state

  @doc "The sound of a wall that hurts `damage`, or nil (`getFallDamageSound`)."
  def wall_sound(damage) do
    cond do
      damage <= 0 -> nil
      trunc(damage) > 4 -> "minecraft:entity.player.big_fall"
      true -> "minecraft:entity.player.small_fall"
    end
  end

  ## Rockets

  def rocket?(%ItemStack{item_id: @rocket}), do: true
  def rocket?(_), do: false

  @doc """
  A firework rocket used in `hand` (`FireworkRocketItem.use`): one that
  glides is pushed by it; nothing happens on foot.
  """
  def launch(state, hand, stack) do
    player = state.player

    if gliding?(player) do
      let_go(player)
      body = FireworkRocket.attached(Projectiles.owner(player), stack)
      uuid = :crypto.strong_rand_bytes(16)

      case Items.spawn(state, [Store.body_record(body, uuid, {player.x, player.y, player.z})]) do
        :ok ->
          state = Valimc.Player.Swing.item(state, hand, stack)
          rockets = [{uuid, body.data.lifetime + 1} | Map.get(player, :rockets, [])]
          state = %{state | player: Map.put(player, :rockets, rockets)}
          Valimc.Player.Placement.use_one(state, hand)

        _ ->
          CreativeInventory.resync_inventory(state)
      end
    else
      state
    end
  end

  # It lets go of the animals it leads (VMC-043j3).
  defp let_go(player) do
    key = Grid.section(player.dimension, Grid.chunk_key(player.x, player.z))
    {:ok, size} = PlayerPose.dimensions(player.pose)
    center = {player.x, player.y + size["height"] / 2, player.z}

    with {:ok, owner} <- World.existing_owner(key),
         do: World.Region.let_go(owner, player.uuid, {player.x, player.y, player.z}, center)
  end

  @doc "A rocket used on a block (`FireworkRocketItem.useOn`), a little off the face clicked."
  def set_off(state, %{position: {x, y, z}, cursor: {cx, cy, cz}} = request, stack) do
    {ax, ay, az} = Valimc.Blocks.Placement.adjacent(request)

    at =
      {x + cx + (ax - x) * 0.15, y + cy + (ay - y) * 0.15, z + cz + (az - z) * 0.15}

    body = FireworkRocket.new(Projectiles.owner(state.player), stack)
    Items.spawn(state, [Store.body_record(body, :crypto.strong_rand_bytes(16), at)]) == :ok
  end

  # A tick of what is left of its rockets.
  defp burn(state) do
    rockets = for {uuid, left} <- state.player.rockets, left > 1, do: {uuid, left - 1}
    put_rockets(state, rockets)
  end

  @doc "A rocket went off before its time."
  def burst(state, uuid) do
    put_rockets(state, List.keydelete(Map.get(state.player, :rockets, []), uuid, 0))
  end

  defp put_rockets(%{player: player} = state, []),
    do: %{state | player: Map.delete(player, :rockets)}

  defp put_rockets(%{player: player} = state, rockets),
    do: %{state | player: Map.put(player, :rockets, rockets)}

  @doc """
  What the world's rockets need of a player they are attached to, or nil:
  its velocity, and where its hand holds one from its feet
  (`getHandHoldingItemAngle`, only while it glides).
  """
  def pull(player) do
    if rockets(player) > 0 do
      %{
        velocity: player.motion.velocity,
        hand: if(gliding?(player), do: hand(player), else: {0.0, 0.0, 0.0})
      }
    end
  end

  # Half a block out at 80 degrees to the side of the hand that holds rockets
  # (the right one, but for rockets held only in the off hand).
  defp hand(%{equipment: equipment, yaw: yaw}) do
    left = rocket?(equipment[1]) and not rocket?(equipment[0])
    side = if left, do: -80.0, else: 80.0
    {x, y, z} = Valimc.Physics.Clip.view_vector(0.0, Float32.round(yaw + side))
    {x * 0.5, y * 0.5, z * 0.5}
  end
end
