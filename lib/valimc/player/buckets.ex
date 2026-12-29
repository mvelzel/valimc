defmodule Valimc.Player.Buckets do
  @moduledoc """
  Buckets (VMC-031a, VMC-043e8), as vanilla's `BucketItem.use`: the server casts the
  player's own ray (`getPlayerPOVHitResult`, `Valimc.Physics.Clip`) over the
  blocks within reach, through sources for an empty bucket; an empty bucket
  picks up what it hits (`BucketPickup`), a full one pours into the hit
  block if it takes water (a container), else beside the face, else once more
  beside it. The world changes in the hit cell's owner, the player's group,
  through the block rules (`Valimc.World.Region.bucket/2`); the held stack
  becomes the filled or empty bucket as `ItemUtils.createFilledResult` makes
  it. A mob bucket admits its saved animal after a successful pour in that
  same hosted callback, a sulfur cube's without one (VMC-043m6); capture is
  the entity interaction path.

  The others hear it filled and emptied (its user's client plays its own), and
  where water boils away everyone sees the smoke. A filled bucket without
  room in the inventory drops.
  """
  alias Valimc.Blocks.Fluids
  alias Valimc.Data.{BlockFacts, Grid}
  alias Valimc.Entity.Bucketable
  alias Valimc.Living.Interaction
  alias Valimc.Menus.Inventory
  alias Valimc.Physics.Clip
  alias Valimc.Player.{Advancements, Hand, Noise}
  alias Valimc.Protocol.{ItemStack, ItemTypes, Particles}
  alias Valimc.World
  alias Valimc.World.{Region, Sounds}

  # `BucketPickup.getPickupSound`, by what the bucket became.
  @pickups %{
    ItemTypes.id("minecraft:water_bucket") => "minecraft:item.bucket.fill",
    ItemTypes.id("minecraft:lava_bucket") => "minecraft:item.bucket.fill_lava",
    ItemTypes.id("minecraft:powder_snow_bucket") => "minecraft:item.bucket.fill_powder_snow"
  }

  @water Fluids.id("minecraft:water")
  @lava Fluids.id("minecraft:lava")

  @steps {{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}}

  @doc "Whether this item uses the bucket ray: empty, water, lava or a mob's."
  def bucket?(%ItemStack{item_id: id}), do: content(id) != nil
  def bucket?(_), do: false

  defp content(id) do
    cond do
      id == ItemTypes.id("bucket") -> :empty
      content = Fluids.bucket(id) -> with {:mob, fluid} <- content, do: fluid || :none
      true -> nil
    end
  end

  @doc "Use the bucket held in `hand` (`BucketItem.use`); the inventory is resynced."
  def use(state, hand) do
    stack = Inventory.held(state.inventory, hand)
    player = state.player
    mode = player.game_mode.current

    with true <- mode in [:survival, :creative],
         %{miss: false} = hit <- aim(player, content(stack.item_id)),
         {:ok, new} <- act(state, stack, hit) do
      state = Valimc.Player.Swing.item(state, hand, stack)
      state = %{state | inventory: Inventory.advance(state.inventory)}
      Hand.fill(state, hand, new)
    else
      _ -> Valimc.Player.CreativeInventory.resync_inventory(state)
    end
  end

  @doc """
  The player's ray to its block reach (`getPlayerPOVHitResult`), stopping at
  sources for an empty bucket (`content` `:empty`) and at any fluid for a boat
  (`:any`): `Valimc.Physics.Clip`'s hit.
  """
  def aim(player, content) do
    {ex, ey, ez} = eye = Interaction.eye(player)
    {vx, vy, vz} = Clip.view_vector(player.pitch, player.yaw)
    range = Interaction.block_range(player)
    to = {ex + vx * range, ey + vy * range, ez + vz * range}
    states = read(player.dimension, Clip.cells(eye, to))
    fluids = %{empty: :source_only, any: :any}
    Clip.clip(eye, to, Map.get(fluids, content, :none), &states[&1])
  end

  @doc "The state at `position` in `dimension`, from its section's owner (air when none answers)."
  def block_at(dimension, position), do: read(dimension, [position])[position] || 0

  @doc "The states of `cells` by position, from their sections' owners; one no owner gives is missing."
  def read(dimension, cells) do
    cells
    |> Enum.group_by(fn {x, _, z} -> Grid.region_key(Grid.chunk_key(x, z)) end)
    |> Enum.reduce(%{}, fn {key, positions}, acc ->
      with {:ok, owner} <- World.existing_owner(Grid.section(dimension, key, :section)),
           {:ok, %{blocks: blocks}} <- Region.observe_blocks(owner, positions) do
        Map.merge(acc, blocks)
      else
        _ -> acc
      end
    end)
  end

  # What one of the held stack becomes.
  defp act(state, stack, %{position: position, face: face}) do
    adjacent = step(position, face)

    case content(stack.item_id) do
      :empty ->
        with {:ok, result} when result > 0 <- run(state, position, {:pickup, position}) do
          filled = ItemStack.new(Fluids.pickup_item(result))
          Advancements.trigger(state.player.uuid, :filled_bucket, %{item: filled})
          Hand.sound(state, @pickups[filled.item_id], :player, false)
          Noise.make_at(state.player, :fluid_pickup, position)
          {:ok, filled}
        else
          # Nothing picked up (`{:ok, 0}`) or no owner: the bucket stays.
          _ -> :error
        end

      kind ->
        clicked = read(state.player.dimension, [position])[position] || 0

        target =
          if kind == @water and BlockFacts.flag?(clicked, :liquid_container),
            do: position,
            else: adjacent

        secondary = Valimc.Player.Input.pressed?(state.player.input, :shift)
        action = if kind != :none, do: {:empty, target, kind, adjacent, secondary}

        action =
          if Bucketable.type(stack.item_id), do: {:release, target, action, stack}, else: action

        case run(state, target, action) do
          {:ok, result} when result > 0 ->
            if kind != :none, do: Advancements.Events.placed(state.player.uuid, stack, target)
            poured(state, stack, target)

            {:ok,
             if(state.inventory.infinite_materials, do: stack, else: ItemStack.new("bucket"))}

          _ ->
            :error
        end
    end
  end

  # `BucketItem.playEmptySound`, or the hiss and smoke of water that boils
  # away, and what comes out (`checkExtraContent`): a mob's bucket has its own sound, which its
  # user's client played, and says nothing of the fluid.
  defp poured(%{player: player} = state, stack, {x, y, z} = target) do
    at = {x + 0.5, y + 0.5, z + 0.5}
    content = content(stack.item_id)
    boils = content == @water and Valimc.World.Attributes.evaporates?(player.dimension, target)
    if boils, do: evaporated(state, target)

    if Bucketable.type(stack.item_id) do
      Noise.make_at(player, :entity_place, target)

      unless boils do
        others(
          state,
          target,
          Sounds.packet(Bucketable.empty_sound(stack.item_id), :neutral, at, seed())
        )
      end
    else
      unless boils do
        emptied = if content == @lava, do: "empty_lava", else: "empty"

        others(
          state,
          target,
          Sounds.packet("minecraft:item.bucket." <> emptied, :block, at, seed())
        )

        Noise.make_at(player, :fluid_place, target)
      end
    end
  end

  # `EnvironmentAttributes.WATER_EVAPORATES`.
  defp evaporated(state, {x, y, z} = target) do
    pitch = 2.6 + (:rand.uniform() - :rand.uniform()) * 0.8
    at = {x + 0.5, y + 0.5, z + 0.5}
    hiss = Sounds.packet("minecraft:block.fire.extinguish", :block, at, seed(), pitch, 0.5)
    others(state, target, hiss)
    smoke = {Particles.id("minecraft:large_smoke"), []}
    corner = {x * 1.0, y * 1.0, z * 1.0}
    still = {0.0, 0.0, 0.0}
    packet = Particles.packet(smoke, corner, {1.0, 1.0, 1.0}, still, 8, 1)
    World.publish(section(state.player.dimension, target), {:sound, at, 32.0, packet})
  end

  # `Level.playSound(user, pos, ...)`: all but its user.
  defp others(state, {x, y, z} = target, packet) do
    at = {x + 0.5, y + 0.5, z + 0.5}
    key = section(state.player.dimension, target)
    World.publish(key, {:sound, at, 16.0, packet, state.connection})
  end

  defp section(dimension, {x, _, z}), do: Grid.section(dimension, Grid.chunk_key(x, z))

  defp seed do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    seed
  end

  defp run(state, {x, _, z} = position, action) do
    with true <- Valimc.Admin.Protection.may_interact?(state.player.uuid, position),
         {:ok, owner} <-
           World.existing_owner(Grid.section(state.player.dimension, Grid.chunk_key(x, z))) do
      Region.bucket(owner, action)
    end
  end

  defp step({x, y, z}, face) do
    {dx, dy, dz} = elem(@steps, face)
    {x + dx, y + dy, z + dz}
  end

  @doc false
  # `ItemUtils.createFilledResult`: creative players keep the held stack and
  # gain the new one if they have none like it; others use one of the held
  # stack, which becomes the new one when that was the last, else the new one
  # goes into the inventory.
  def filled(inventory, hand, stack, new) do
    slot = if hand == :main, do: 36 + inventory.selected, else: 45

    cond do
      new == stack ->
        inventory

      inventory.infinite_materials ->
        if Enum.any?(inventory.slots, fn {_, s} ->
             s.item_id == new.item_id and s.components == new.components
           end),
           do: inventory,
           else: elem(Inventory.return_stack(inventory, new), 0)

      stack.count == 1 ->
        Inventory.put(inventory, slot, new)

      true ->
        inventory
        |> Inventory.put(slot, %{stack | count: stack.count - 1})
        |> Inventory.return_stack(new)
        |> elem(0)
    end
  end

  @doc "Native capture's filled result; creative also adds a bucket, discarding overflow as native inventory does."
  def captured(inventory, hand, stack, new) do
    slot = if hand == :main, do: 36 + inventory.selected, else: 45

    if not inventory.infinite_materials and stack.count == 1 do
      {Inventory.put(inventory, slot, new), nil}
    else
      inventory =
        if inventory.infinite_materials,
          do: inventory,
          else: Inventory.put(inventory, slot, %{stack | count: stack.count - 1})

      {next, left} = Inventory.return_stack(inventory, new)
      {next, if(inventory.infinite_materials, do: nil, else: left)}
    end
  end
end
