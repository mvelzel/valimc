defmodule Valimc.Living.Interaction do
  @moduledoc "Default mode-derived ranges and pure geometry using the selected player pose."
  alias Valimc.Living.{Attributes, OwnAttributes}
  @block Valimc.Living.Attributes.fetch("block_interaction_range")
  @entity Valimc.Living.Attributes.fetch("entity_interaction_range")
  @modes [:survival, :creative, :adventure, :spectator]

  def opens_block_menu?(mode, hand, secondary, main, off)
      when mode in @modes and hand in [:main, :off] and is_boolean(secondary) and
             is_boolean(main) and is_boolean(off),
      do: mode == :spectator or (hand == :main and not (secondary and (main or off)))

  def opens_block_menu?(_, _, _, _, _), do: false

  @doc "`blockInteractionRange` of a player, or of any in `mode` with nothing of its own."
  def block_range(%{game_mode: _} = player) do
    {base, modifiers} = block_attribute(player)
    Attributes.value("minecraft:block_interaction_range", base, modifiers)
  end

  def block_range(:creative), do: @block["default"] + 0.5
  def block_range(mode) when mode in @modes, do: @block["default"]

  defp block_attribute(%{game_mode: %{current: mode}, living: living}) do
    creative =
      if mode == :creative, do: [{"minecraft:creative_mode_block_range", 0.5, 0}], else: []

    OwnAttributes.merge(
      Valimc.Living.attributes(living),
      "minecraft:block_interaction_range",
      @block["default"],
      creative
    )
  end

  @doc "`entityInteractionRange` of `player`: its own base and modifiers with creative's."
  def entity_range(player) do
    {base, modifiers} = entity_attribute(player)
    Attributes.value("minecraft:entity_interaction_range", base, modifiers)
  end

  defp entity_attribute(%{game_mode: %{current: mode}, living: living}) do
    creative =
      if mode == :creative, do: [{"minecraft:creative_mode_entity_range", 2.0, 0}], else: []

    OwnAttributes.merge(
      Valimc.Living.attributes(living),
      "minecraft:entity_interaction_range",
      @entity["default"],
      creative
    )
  end

  def attributes(%{game_mode: %{current: mode}} = player) when mode in @modes do
    {block, block_modifiers} = block_attribute(player)
    {entity, entity_modifiers} = entity_attribute(player)
    [{@block["id"], block, block_modifiers}, {@entity["id"], entity, entity_modifiers}]
  end

  def eye(%{x: x, y: y, z: z} = player) do
    {:ok, geometry} =
      Valimc.Living.PlayerBody.geometry(player, Map.get(player, :pose, :standing), {x, y, z})

    geometry.eye
  end

  def block_distance_squared({ex, ey, ez}, {x, y, z}) do
    dx = max(max(x - ex, ex - (x + 1)), 0.0)
    dy = max(max(y - ey, ey - (y + 1)), 0.0)
    dz = max(max(z - ez, ez - (z + 1)), 0.0)
    dx * dx + dy * dy + dz * dz
  end

  @doc "`isWithinBlockInteractionRange` of eyes at `eye` that reach `reach` (`block_range/1`, or a mode)."
  def within_block?(reach, eye, block, buffer \\ 1.0) do
    range = if(is_number(reach), do: reach, else: block_range(reach)) + buffer
    block_distance_squared(eye, block) < range * range
  end

  @doc "`isWithinEntityInteractionRange`: `box` within the player's reach plus `buffer` of its eyes."
  def within_box?(player, {x0, y0, z0, x1, y1, z1}, buffer) do
    {ex, ey, ez} = eye(player)
    range = entity_range(player) + buffer
    dx = max(max(x0 - ex, ex - x1), 0.0)
    dy = max(max(y0 - ey, ey - y1), 0.0)
    dz = max(max(z0 - ez, ez - z1), 0.0)
    dx * dx + dy * dy + dz * dz < range * range
  end

  def valid_hit?({x, y, z}, {cx, cy, cz}) do
    # Preserve native translate-then-subtract arithmetic, including remote coordinates.
    abs(x + cx - (x + 0.5)) < 1.0000001 and
      abs(y + cy - (y + 0.5)) < 1.0000001 and
      abs(z + cz - (z + 0.5)) < 1.0000001
  end

  def valid_hit?(block, <<cx::float-32, cy::float-32, cz::float-32>>),
    do: valid_hit?(block, {cx, cy, cz})

  # BEAM float matching excludes NaN/infinity. Native hit validation ignores them.
  def valid_hit?(_, _), do: false
end
