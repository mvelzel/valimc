defmodule Valimc.Entity.Creation do
  @moduledoc """
  Making an entity on demand (VMC-043f, `EntityType.create` and `spawn`):
  `/summon`, a spawn egg in a player's hand or a dispenser, and a bucket's
  release place their bodies here. A mob that finishes its spawn
  (`finalizeSpawn`) does so on its first tick, and takes what its item gives
  it right after (`Valimc.Entity.EntityTag`'s patch, `Mob.patch`).
  """
  alias Valimc.Data.{EntityTypes, Float32, Mth}
  alias Valimc.Entity.{Body, EntityData, EntityTag, Store}
  alias Valimc.Physics.Clip
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  # `EntityType.OP_ONLY_CUSTOM_DATA`.
  @operator ~w(minecraft:falling_block minecraft:command_block_minecart minecraft:spawner_minecart)

  # Neither has a spawn to finish.
  @loose ~w(minecraft:item minecraft:experience_orb)

  @doc "The type a spawn egg makes (`entity_data`'s, not the item's), or nil."
  def type(%ItemStack{} = stack) do
    case ItemStack.component(stack, "minecraft:entity_data") do
      %{"id" => type} -> type
      _ -> nil
    end
  end

  @doc "The spawn egg of `type` (`SpawnEggItem.byId`), or nil."
  def egg(type) do
    egg = type <> "_spawn_egg"
    if ItemTypes.known?(egg), do: ItemStack.new(egg)
  end

  @doc "`EntityType.canSpawn`: a peaceful world (`difficulty` 0) takes no monsters."
  def allowed?(type, difficulty),
    do: difficulty != 0 or EntityTypes.fetch(type).peaceful

  @doc """
  What `/summon` makes of `type` at `position` (`EntityData.made/4`):
  finishing its spawn, or, with entity data `tags`, as they say and without
  it, with its riders.
  """
  def summoned(type, nil, position) when type not in @loose do
    with {:ok, body} <- Body.spawned(type, :command) do
      {:ok, [{Store.body_record(body, :crypto.strong_rand_bytes(16), position), nil}]}
    else
      {:error, :unmodelled_type} -> {:error, {:unmodelled_type, type}}
    end
  end

  def summoned(type, tags, position),
    do: EntityData.made(type, tags || %{}, position, :crypto.strong_rand_bytes(16))

  @doc """
  The body `stack` makes of `type` for `reason` (`:spawn_item_use`,
  `:dispenser`), facing `yaw`: its components, then its entity data, which
  a few types take from an operator only.
  """
  def from_item(%ItemStack{} = stack, type, reason, yaw, operator) do
    with {:ok, body} <- Body.spawned(type, reason) do
      patch = patch(type, stack, operator)
      body = %{body | yaw: yaw, head_yaw: yaw}

      {:ok,
       if(body.mob,
         do: %{body | mob: %{body.mob | patch: if(patch == %{}, do: nil, else: patch)}},
         else: EntityTag.apply(body, patch)
       )}
    end
  end

  @doc """
  An object's `body` as the item `stack` it is placed from leaves it
  (`EntityType.createDefaultStackConfig`).
  """
  def equip(%Body{type: type} = body, stack, operator),
    do: EntityTag.apply(body, patch(type, stack, operator))

  defp patch(type, stack, operator) do
    type
    |> EntityTag.components(stack)
    |> given(type, stack, type not in @operator or operator)
  end

  # Its entity data counts only for the type it names.
  defp given(patch, type, stack, allowed) do
    kept = EntityTag.custom_data(stack)

    case ItemStack.component(stack, "minecraft:entity_data") do
      %{"id" => ^type, "data" => {:compound, tags}} when allowed ->
        {read, left} = EntityTag.read(type, tags)
        left = Map.drop(left, ["UUID", "Pos", "Passengers", "id"])
        patch |> EntityTag.merge(read) |> EntityTag.keep(Map.merge(kept, left))

      _ ->
        EntityTag.keep(patch, kept)
    end
  end

  @doc """
  The baby `stack` makes of a mob whose family gave `record`
  (`Native.mob_section_egg/4`): where its parent stands, with the item's
  components but not its entity data.
  """
  def baby(record, stack) do
    {:ok, body} = Body.restore(record)

    patch =
      EntityTag.keep(EntityTag.components(body.type, stack), EntityTag.custom_data(stack))

    body
    |> EntityTag.apply(patch)
    |> Store.body_record(:crypto.strong_rand_bytes(16), {record.x, record.y, record.z})
  end

  @doc "The way an armour stand placed by a player looking `yaw` faces (`ArmorStandItem.useOn`)."
  def stand_yaw(yaw), do: Float.floor((Mth.wrap(yaw - 180.0) + 22.5) / 45.0) * 45.0

  @doc "The way a body made at random faces (`random.nextFloat() * 360`)."
  def yaw(float), do: Mth.wrap(Float32.round(float * 360.0))

  @scaffolding Valimc.Data.Blocks.states("scaffolding")

  @doc """
  A cell's collision shape and offset with no entity in question
  (`getCollisionShape(level, pos)`): scaffolding is there, as from above.
  """
  def shape(state, cell) when state in @scaffolding,
    do: Clip.outline(Valimc.Data.Blocks.default_state("scaffolding"), cell)

  def shape(state, cell), do: Clip.collider(state, cell)

  @doc """
  Where a body of `type` made in cell `{x, y, z}` stands: its bottom centre,
  lowered onto what the cell holds (`EntityType.getYOffset`); `above` a
  clicked block's top, onto that block's shape too. `read` gives a cell's
  state, or nil where it cannot.
  """
  def point(type, {x, y, z}, read, above \\ false) do
    facts = EntityTypes.fetch(type)
    half = Float32.round(facts.width) / 2
    bottom = y + 1.0
    low = if above, do: y - 1, else: y

    cells =
      for bx <- (x - 1)..(x + 1),
          by <- (low - 1)..(y + 1),
          bz <- (z - 1)..(z + 1),
          do: {bx, by, bz}

    Enum.reduce_while(cells, {:ok, low * 1.0}, fn {bx, by, bz} = cell, {:ok, floor} ->
      case read.(cell) do
        nil ->
          {:halt, {:error, :unloaded_position}}

        state ->
          {shape, {ox, oy, oz}} = shape(state, cell)

          floor =
            Enum.reduce(shape.boxes, floor, fn {x0, y0, z0, x1, y1, z1}, floor ->
              {x0, y0, z0, x1, y1, z1} =
                {x0 + bx + ox, y0 + by + oy, z0 + bz + oz, x1 + bx + ox, y1 + by + oy,
                 z1 + bz + oz}

              # The native query is the target block's box; collision clips
              # the mob's horizontal footprint with the usual shape epsilon.
              if x1 > x and x0 < x + 1 and y1 > low and y0 < y + 1 and
                   z1 > z and z0 < z + 1 and x1 > x + 0.5 - half + 1.0e-7 and
                   x0 < x + 0.5 + half - 1.0e-7 and z1 > z + 0.5 - half + 1.0e-7 and
                   z0 < z + 0.5 + half - 1.0e-7 and y1 <= bottom + 1.0e-7,
                 do: max(floor, y1),
                 else: floor
            end)

          {:cont, {:ok, floor}}
      end
    end)
    |> case do
      {:ok, floor} -> {:ok, {x + 0.5, floor, z + 0.5}}
      error -> error
    end
  end
end
