defmodule Valimc.World.EntityPortals do
  @moduledoc """
  Entities in portals: items (VMC-026c), experience orbs and mobs (VMC-026d),
  as vanilla's non-player entities use them, for the region owner that
  simulates them:

  - A simulated step that meets a portal on its way (`Valimc.World.Portal.Contact`,
    over the owner's own blocks, with the entity's size) renews its portal
    cooldown when it runs (300 ticks, a boat's 10, `getDimensionChangingDelay`). Off
    cooldown the entity travels at once (non-players have no portal time),
    one per owner at a time: its cooldown starts and its destination is found
    in a pooled job. A dead mob and the bosses (`canUsePortal`) do not travel.
  - The job runs `Valimc.World.Portal.Destination`, `EndPortal` or
    `GatewayDestination` with the entity's size, creating exit portals and
    gateways and the End's platform as vanilla's do.
  - Its target becomes the entity's step at the arrival: a handoff to another
    dimension (tagged) or region (plain), or a local move. The arrival keeps
    the entity's record (an item's stack, age and pickup delay; an orb's
    value and count; a mob's health, equipment and memory, its mind starting
    afresh as a handoff's does) with the target's motion and rotation and a
    fresh cooldown.

  Items and orbs keep their cooldown in their motion, bodies in the body.

  What is thrown or shot (VMC-097h) goes in before it hits anything, so it
  waits where its step ended: `World.Section.Shots` marks it with the portal it
  met (`met/2`) and starts its journey as soon as the owner's one is free. A
  journey that finds no way lets it fly on (`released/1`).
  """
  alias Valimc.Data.{EntityTypes, Grid}
  alias Valimc.Entity.{Body, ItemMotionState, Projectile, Store}
  alias Valimc.Player.PlayerList
  alias Valimc.World.{GameRules, Hold}
  alias Valimc.World.Portal.{Contact, Destination, EndPortal, GatewayDestination}

  @cooldown 300
  @deadline 60_000
  # `Projectile.getDimensionChangingDelay`.
  @projectile_cooldown 2
  @pearl "minecraft:ender_pearl"
  @bosses ["minecraft:ender_dragon", "minecraft:wither"]

  def cooldown, do: @cooldown

  @doc """
  The steps with the cooldowns of those touching a portal renewed, and the
  touch of one off cooldown to travel (`{step, entry, {kind, cell}}`, or nil;
  only when `free`). One off cooldown whose turn has not come `waits`: it does
  not rest in the portal. `read.(cells)` gives the owner's states.
  """
  def contacts(steps, entries, read, free) do
    Enum.map_reduce(steps, nil, fn step, travel ->
      entry = entries[step.id]
      from = {entry.entity.x, entry.entity.y, entry.entity.z}
      size = size(entry)

      case size && Contact.touched(&Contact.box(size, &1), from, step.position, read) do
        nil ->
          {step, travel}

        touch ->
          cond do
            cooldown(step) > 0 -> {renew(step), travel}
            free and travel == nil -> {Map.put(step, :waits, true), {step, entry, touch}}
            true -> {Map.put(step, :waits, true), travel}
          end
      end
    end)
  end

  # The entity's width and height; nil for one that never travels.
  defp size(%{kind: :item}), do: {0.25, 0.25}
  defp size(%{kind: :orb}), do: {0.5, 0.5}

  defp size(%{kind: :mob, body: %Valimc.Entity.NativeBody{type: type, alive: true}})
       when type not in @bosses do
    %{width: width, height: height} = EntityTypes.fetch(type)
    {width, height}
  end

  defp size(%{kind: :mob, body: %Body{type: type} = body}) when type not in @bosses do
    if Body.alive?(body) do
      %{width: width, height: height} = EntityTypes.fetch(type)
      {width, height}
    end
  end

  defp size(%{body: %Body{type: type} = body}) do
    if Body.vehicle?(body) or Projectile.projectile?(type) do
      %{width: width, height: height} = EntityTypes.fetch(type)
      {width, height}
    end
  end

  defp size(_entry), do: nil

  defp cooldown(%{body: %Body{portal_cooldown: cooldown}}), do: cooldown
  defp cooldown(%{body: %Valimc.Entity.NativeBody{portal_cooldown: cooldown}}), do: cooldown
  defp cooldown(%{motion: %{portal_cooldown: cooldown}}), do: cooldown

  # `getDimensionChangingDelay`: a vehicle's is 10 ticks.
  defp delay(body) do
    cond do
      Body.vehicle?(body) -> 10
      Projectile.projectile?(body.type) -> @projectile_cooldown
      true -> @cooldown
    end
  end

  @doc """
  What `body`, thrown or shot, does with the portal it `touch`ed in a step:
  `{:enter, body}`, held until its way is found, or `{:on, body}`, its
  cooldown renewed or running down (`Entity.handlePortal`).
  """
  def met(%Body{} = body, touch) do
    left = max(body.portal_cooldown - 1, 0)

    cond do
      touch == nil ->
        {:on, %{body | portal_cooldown: left}}

      body.portal_cooldown > 0 ->
        {:on, %{body | portal_cooldown: @projectile_cooldown - 1}}

      true ->
        {:enter,
         %{body | portal_cooldown: @projectile_cooldown, data: Map.put(body.data, :travel, touch)}}
    end
  end

  @doc "Whether `body` waits at a portal, and where: `{kind, cell}` or nil."
  def held(%Body{data: data}), do: Map.get(data, :travel)

  @doc "`body` off again."
  def released(%Body{data: data} = body), do: %{body | data: Map.delete(data, :travel)}

  @doc "A step with the portal cooldown started (`setPortalCooldown`)."
  def renew(%{body: %Body{} = body} = step),
    do: %{step | body: %{body | portal_cooldown: delay(body)}}

  # A native mob's (VMC-081d): its section takes the cooldown with the step.
  def renew(%{body: %Valimc.Entity.NativeBody{} = row} = step),
    do: Map.delete(%{step | body: %{row | portal_cooldown: @cooldown}}, :native)

  def renew(step), do: %{step | motion: %{step.motion | portal_cooldown: @cooldown}}

  @doc """
  The owner job finding a travelling entity's destination (`{:ok, target}` or
  an error); it may take up to `deadline/0`.
  """
  def work({step, entry, {kind, cell}}) do
    {velocity, yaw, pitch} =
      case step do
        %{body: body} -> {body.velocity, body.yaw, body.pitch}
        # ValiMC items and orbs have no yaw (vanilla's is random from spawn).
        _ -> {step.motion.velocity, 0.0, 0.0}
      end

    travel = %{
      kind: kind,
      entry: cell,
      position: step.position,
      velocity: velocity,
      yaw: yaw,
      pitch: pitch,
      dimensions: size(entry),
      entity: entry.kind,
      spectator: false
    }

    fn ->
      from = Valimc.World.Dimension.current()
      result = travel |> destination() |> arriving(entry, from)
      with {:ok, target} <- result, do: Hold.portal(target)
      result
    end
  end

  # `Entity.canTeleport` and `isAllowedToEnterPortal` stop one whose way was
  # found; a pearl comes out of a gateway at rest
  # (`EndGatewayBlock.getPortalDestination`).
  defp arriving({:ok, target} = found, entry, from) do
    cond do
      target.dimension == :the_nether and from != :the_nether and
          not GameRules.get(:allow_entering_nether_using_portals) ->
        :none

      not pearl?(entry) ->
        found

      # A pearl leads nobody home who has not seen the credits.
      from == :the_end and target.dimension == :overworld and unfinished?(entry.body) ->
        :none

      match?(%{travel: {:end_gateway, _}}, entry.body.data) ->
        {:ok, %{target | velocity: {0.0, 0.0, 0.0}, yaw: 0.0, pitch: 0.0}}

      true ->
        found
    end
  end

  defp arriving(result, _entry, _from), do: result

  defp pearl?(%{body: %Body{type: @pearl}}), do: true
  defp pearl?(_entry), do: false

  defp unfinished?(%Body{data: %{owner: %{player: true, uuid: uuid}}}) do
    case PlayerList.find(uuid) do
      {_, player} -> not Map.get(player, :seen_credits, false)
      nil -> false
    end
  end

  defp unfinished?(_body), do: false

  def deadline, do: @deadline

  defp destination(%{kind: :nether_portal} = travel), do: Destination.nether(travel)
  defp destination(%{kind: :end_portal} = travel), do: EndPortal.destination(travel)
  defp destination(%{kind: :end_gateway} = travel), do: GatewayDestination.destination(travel)

  @doc """
  The travelled entity's step at its target, for an entity of section `key`:
  `{:handoff, destination section, step}`, `{:local, step}`, or `:gone` once
  the entity no longer exists.
  """
  def arrival(entities, key, uuid, target) do
    case Store.find(entities, uuid) do
      {:ok, {_epoch, id, revision}} ->
        step = %{id: id, revision: revision, position: {target.x, target.y, target.z}}
        step = Map.merge(step, moved(entities.entries[id], target))

        case Grid.section(target.dimension, Grid.chunk_key(target.x, target.z)) do
          ^key -> {:local, step}
          destination -> {:handoff, destination, step}
        end

      _ ->
        :gone
    end
  end

  defp moved(%{body: %Valimc.Entity.NativeBody{} = row}, target) do
    %{
      body: %{
        row
        | velocity: target.velocity,
          yaw: target.yaw,
          head_yaw: target.yaw,
          pitch: target.pitch,
          portal_cooldown: @cooldown
      }
    }
  end

  defp moved(%{body: %Body{} = body}, target) do
    body = released(body)

    %{
      body: %{
        body
        | velocity: target.velocity,
          yaw: target.yaw,
          head_yaw: target.yaw,
          pitch: target.pitch,
          portal_cooldown: delay(body)
      }
    }
  end

  defp moved(entry, target) do
    motion = Map.get(entry, :motion) || %ItemMotionState{no_gravity: entry.no_gravity}
    %{motion: %{motion | velocity: target.velocity, portal_cooldown: @cooldown}}
  end
end
