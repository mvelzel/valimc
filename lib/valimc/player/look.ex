defmodule Valimc.Player.Look do
  @moduledoc """
  What a player looks at with more than its block outline: the entities along
  its look (a spyglass, VMC-005e) and the block a brush reaches (VMC-034t).
  """
  alias Valimc.Data.{Box, EntityTypes, Grid}
  alias Valimc.Entity.{Attached, Vehicle}
  alias Valimc.Living.Interaction
  alias Valimc.Physics.Clip
  alias Valimc.Player.{Attack, Buckets}
  alias Valimc.World

  # The chunks along a look are found by a step of at most this many blocks.
  @step 8.0
  # What else a hand picks (`Entity.isPickable`), beside the living, the
  # vehicles and what hangs on blocks.
  @picked ~w(minecraft:end_crystal minecraft:tnt minecraft:falling_block
             minecraft:shulker_bullet minecraft:fireball minecraft:interaction)

  @doc "The player's eye and the point `reach` blocks along its look."
  def ray(player, reach) do
    {ex, ey, ez} = eye = Interaction.eye(player)
    {dx, dy, dz} = Clip.view_vector(player.pitch, player.yaw)
    {eye, {ex + dx * reach, ey + dy * reach, ez + dz * reach}}
  end

  @doc """
  The nearest entity between `eye` and `to` that `wanted` takes, as `{point,
  view}`, or nil; blocks do not matter. Spectators and the player itself never are.
  """
  def entity(player, eye, to, wanted) do
    hits =
      for {_, view} <- views(player.dimension, eye, to),
          view = Attack.as_body(view),
          not (view.kind == :player and (view.uuid == player.uuid or view.spectator)),
          wanted.(view),
          at <- List.wrap(Box.clip(Attack.box(view), eye, to)),
          do: {distance(eye, at), at, view}

    case hits do
      [] -> nil
      _ -> hits |> Enum.min_by(&elem(&1, 0)) |> Tuple.delete_at(0)
    end
  end

  @doc """
  The block the player's look ends at within its reach
  (`ProjectileUtil.getHitResultOnViewVector` of what a hand picks), by its
  collision shape: `{position, face, state}`, or nil when it is an entity's
  or nobody's.
  """
  def block(player) do
    {eye, to} = ray(player, Interaction.block_range(player.game_mode.current))
    states = Buckets.read(player.dimension, Clip.cells(eye, to))

    with %{miss: false} = hit <- Clip.clip(eye, to, :none, &states[&1], :collider),
         nil <- entity(player, eye, hit.location, &picked?/1) do
      {hit.position, hit.face, states[hit.position]}
    else
      _ -> nil
    end
  end

  defp picked?(%{type: type}),
    do:
      EntityTypes.living?(type) or Vehicle.vehicle?(type) or Attached.attached?(type) or
        type in @picked

  defp picked?(_), do: false

  defp distance({ax, ay, az}, {bx, by, bz}),
    do: (ax - bx) ** 2 + (ay - by) ** 2 + (az - bz) ** 2

  # The entities of the chunks the look passes, and those beside them.
  defp views(dimension, {ex, _, ez} = eye, {tx, _, tz} = to) do
    steps = max(1, ceil(:math.sqrt(distance(eye, to)) / @step))

    chunks =
      for i <- 0..steps,
          {cx, cz} = Grid.chunk_key(ex + (tx - ex) * i / steps, ez + (tz - ez) * i / steps),
          x <- -1..1,
          z <- -1..1,
          uniq: true,
          do: {cx + x, cz + z}

    sections = MapSet.new(chunks, &Grid.section(dimension, &1))
    elem(World.visible_entities(sections, chunks), 0)
  end
end
