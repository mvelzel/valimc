defmodule Valimc.Player.Spectating do
  @moduledoc """
  What a spectator does with its mouse and its own menu (VMC-016b2): it looks
  through the entity it clicks (`handleSpectatorAction`), goes to an entity its
  menu names (`handleTeleportToEntityPacket`) and through the portal it uses
  (`ServerPlayerGameMode.useItemOn`). Menus of blocks open as anyone's
  (`Valimc.Player.Menus`), and whose eyes it has is `Valimc.Player.Camera`'s.
  """
  alias Valimc.Data.{EntityTypes, Grid}
  alias Valimc.Entity.Projectile
  alias Valimc.Living.Interaction
  alias Valimc.Player.{Attack, Camera, Input, Menus, PlayerList, Portals, Teleports}
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.World
  alias Valimc.World.{Border, Clock, View}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  # Beyond the entity interaction range.
  @buffer 3.0

  def spectator?(state), do: state.player.game_mode.current == :spectator

  @doc "`spectator_action`: the entity clicked, if any, in reach and pickable."
  def action(state, payload) do
    # `OPTIONAL_VAR_INT`: 0 for none, else one more than the id.
    {id, <<>>} = Wire.take_varint(payload)

    with true <- id > 0 and spectator?(state) and state.life_stage == :alive,
         true <- Input.loaded?(state.player.input),
         {:ok, view, _owner} <- Attack.target(state, id - 1),
         true <- sees_through?(state.player, view, Clock.border_physics()) do
      Camera.set(state, aim(state.player.dimension, view))
    else
      _ -> state
    end
  end

  @doc "Whether a spectator's click on the entity of `view` takes its eyes, inside `border`."
  def sees_through?(player, view, border) do
    {x, y, z} = view.at

    pickable?(view) and Border.interactable?(border, {floor(x), floor(y), floor(z)}) and
      Interaction.within_box?(player, Attack.box(view), @buffer)
  end

  # `Entity.isPickable`: the dragon's parts are, itself is not; nor is a stand
  # that is a marker, whose box is a point. Of the projectiles a shulker's bullet always
  # is, and others when an attack may turn them back (`Projectile.isPickable`).
  defp pickable?(%{dragon_part: _}), do: true
  defp pickable?(%{type: "minecraft:armor_stand", box: {x, _, _, x, _, _}}), do: false
  defp pickable?(%{type: "minecraft:shulker_bullet"}), do: true

  defp pickable?(%{type: type}),
    do:
      if(Projectile.projectile?(type),
        do: Projectile.redirectable?(type),
        else: EntityTypes.fetch(type).pickable
      )

  defp aim(dimension, %{at: {x, y, z}} = view) do
    camera = %{uuid: view.uuid, entity_id: view.entity_id, dimension: dimension, x: x, y: y, z: z}

    camera =
      if view.kind == :player,
        do: Map.put(camera, :pid, view.pid),
        else: Map.put(camera, :section, Grid.section(dimension, Grid.chunk_key(x, z)))

    # A part of the dragon goes with the body that is published.
    case view do
      %{dragon_part: part} -> Map.put(camera, :part, part)
      _ -> camera
    end
  end

  @doc "`teleport_to_entity`: to the entity with that UUID, wherever it is."
  def teleport(state, <<uuid::binary-size(16)>>) do
    with true <- spectator?(state),
         %{} = pose <- find(uuid),
         do: Teleports.apply(state, pose),
         else: (_ -> state)
  end

  defp find(uuid) do
    case PlayerList.find(uuid) do
      {_, player} ->
        Map.take(player, [:dimension, :x, :y, :z, :yaw, :pitch])

      nil ->
        Enum.find_value(World.entities(), fn
          {{dimension, _, _}, %{uuid: ^uuid, at: {x, y, z}} = view} ->
            {yaw, pitch} = {Map.get(view, :yaw, 0.0), Map.get(view, :pitch, 0.0)}
            %{dimension: dimension, x: x, y: y, z: z, yaw: yaw, pitch: pitch}

          _ ->
            nil
        end)
    end
  end

  @doc "A use of a block without a menu: through a portal, or nothing."
  def use(state, position, request) do
    block = View.block(View.new(state.player.dimension), position)
    state = Menus.acknowledge_table_use(state, request)

    case block && Portals.kind(block) do
      nil -> state
      kind -> Portals.cross(state, kind, position)
    end
  end

  @doc "Say above the hotbar, in red, what a spectator cannot do."
  def refuse(state, key) do
    text = Valimc.Text.style(Valimc.Text.translatable(key), [{"color", "red"}])
    send_packets(state, [Packets.overlay(text)])
    state
  end
end
