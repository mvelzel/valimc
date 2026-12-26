defmodule Valimc.Living.PlayerBody do
  @moduledoc """
  How large a player is (VMC-053r5): its pose's dimensions times its `scale`
  attribute (`LivingEntity.getDimensions`). Everything the server reckons
  with a player's box or eyes asks here. No effect scales it, so its own
  attributes and what it wears say it all.
  """
  alias Valimc.Data.{Float32, PlayerPose}
  alias Valimc.Living
  alias Valimc.Living.{Attributes, OwnAttributes}

  @scale "minecraft:scale"
  # `Avatar.DEFAULT_VEHICLE_ATTACHMENT`: how far its feet are below its seat.
  @seat 0.6000000238418579

  @doc "The factor of `player`'s size, 1.0 for most."
  def scale(%{living: %{attributes: own, worn: worn} = living})
      when is_map_key(own, @scale) or is_map_key(worn, @scale) do
    {base, modifiers} = OwnAttributes.merge(Living.attributes(living), @scale, 1.0, [])
    Float32.round(Attributes.value(@scale, base, modifiers))
  end

  # What is published of a player says it.
  def scale(%{scale: scale}), do: scale
  def scale(_player), do: 1.0

  @doc "`{:ok, dimensions}` of `player` in its pose, or in `pose`."
  def dimensions(player), do: dimensions(player, Map.get(player, :pose, :standing))
  def dimensions(player, pose), do: PlayerPose.dimensions(pose, scale(player))

  @doc "`{:ok, %{box, fit_box, eye}}` of `player` where it stands, or in `pose` at `position`."
  def geometry(player),
    do: geometry(player, Map.get(player, :pose, :standing), {player.x, player.y, player.z})

  def geometry(player, pose, position), do: PlayerPose.geometry(pose, position, scale(player))

  @doc "Where the feet of `player` are on a seat that has an unscaled player's at `position`."
  def seated(player, {x, y, z}), do: {x, y + @seat - Float32.round(@seat * scale(player)), z}
end
