defmodule Valimc.Player.Spyglass do
  @moduledoc """
  A spyglass held to the eye (VMC-005e, `SpyglassItem`): the use, its sounds
  for the others (the player's client plays its own), and the entity the
  player looks at, which the `using_item` criteria ask for.
  """
  alias Valimc.Data.{Box, EntityTypes, Grid}
  alias Valimc.Living.Interaction
  alias Valimc.Physics.Clip
  alias Valimc.Player.{Advancements, Attack, Hand, ItemUse, Statistics, Use}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.World
  alias Valimc.World.View

  @item ItemTypes.id("spyglass")
  # `EntityPredicate`'s `looking_at` sees this far.
  @reach 100.0
  # Vanilla looks every tick; the ray costs, and a look lasts longer.
  @every 5

  def spyglass?(%ItemStack{item_id: @item}), do: true
  def spyglass?(_), do: false

  def use(state, hand, stack) do
    Hand.sound(state, "minecraft:item.spyglass.use", :player, false)
    Statistics.used(state, stack)
    state = %{state | active_use: Use.spyglass(stack, hand)}
    ItemUse.publish_item_use(state, Use.start_flags(state.player.use_flags, hand))
  end

  @doc "One tick of the use."
  def tick(%{active_use: %Use{remaining: remaining, hand: hand}} = state) do
    if rem(remaining, @every) == 0 do
      player = state.player

      Advancements.trigger(player.uuid, :using_item, %{
        item: Valimc.Menus.Inventory.held(state.inventory, hand),
        looking_at: fn -> seen(player) end
      })
    end

    state
  end

  @doc "The use ends by its last tick or the player's release."
  def stop(state) do
    Hand.sound(state, "minecraft:item.spyglass.stop_using", :player, false)
    ItemUse.stop_item_use(state)
  end

  # The nearest entity on the player's look, with no block before it.
  defp seen(player) do
    {ex, ey, ez} = eye = Interaction.eye(player)
    {dx, dy, dz} = Clip.view_vector(player.pitch, player.yaw)
    to = {ex + dx * @reach, ey + dy * @reach, ez + dz * @reach}

    hits =
      for {_, view} <- views(player.dimension, eye, to),
          view = Attack.as_body(view),
          target?(view, player),
          {x, y, z} = at <- List.wrap(Box.clip(Attack.box(view), eye, to)),
          do: {(x - ex) ** 2 + (y - ey) ** 2 + (z - ez) ** 2, at, view}

    with [_ | _] <- hits,
         {_, at, view} = Enum.min_by(hits, &elem(&1, 0)),
         world = View.new(player.dimension),
         %{miss: true} <- Clip.clip(eye, at, :none, &View.block(world, &1), :collider) do
      %{
        type: view.type,
        position: view.at,
        dimension: player.dimension,
        baby: false,
        equipment: %{},
        components: %{}
      }
    else
      _ -> nil
    end
  end

  defp target?(%{kind: :player} = view, player),
    do: view.uuid != player.uuid and not view.spectator

  defp target?(%{type: type}, _player), do: EntityTypes.living?(type)
  defp target?(_view, _player), do: false

  # The entities of the chunks the look passes, and those beside them.
  defp views(dimension, {ex, _, ez}, {tx, _, tz}) do
    chunks =
      for i <- 0..12,
          {cx, cz} = Grid.chunk_key(ex + (tx - ex) * i / 12, ez + (tz - ez) * i / 12),
          x <- -1..1,
          z <- -1..1,
          uniq: true,
          do: {cx + x, cz + z}

    sections = MapSet.new(chunks, &Grid.section(dimension, &1))
    elem(World.visible_entities(sections, chunks), 0)
  end
end
