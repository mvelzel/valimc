defmodule Valimc.Commands.Ride do
  @moduledoc """
  `/ride` (`RideCommand`, VMC-053q3), over the riding of VMC-046a: mobs
  and players ride mobs, boats, minecarts and cushions. A vehicle's section seats its riders,
  so a rider from elsewhere goes there first.
  """
  alias Valimc.Commands.{EntityData, Feedback, Relations, Remote, Source, Targets}
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.{Boat, Cart, Vehicle}
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.Region

  # `couldAcceptPassenger`: these take nobody.
  @closed ["minecraft:marker", "minecraft:ominous_item_spawner"]
  # Tries of 5 ms for a rider to reach its vehicle's section or leave one.
  @tries 100

  def ride(%{"target" => target, "vehicle" => vehicle, literals: ["mount"]}, source) do
    target = Targets.single_any(source, target)
    vehicle = Targets.single_any(source, vehicle)
    ridden = Relations.vehicle(source, target)

    cond do
      ridden ->
        fail!("already_riding", [target, ridden])

      player?(vehicle) ->
        fail!("mount.failure.cant_ride_players", [])

      target.uuid == vehicle.uuid or carries?(source, target, vehicle) ->
        fail!("mount.failure.loop", [])

      dimension(target) != dimension(vehicle) ->
        fail!("mount.failure.wrong_dimension", [])

      true ->
        mount(target, vehicle)
    end

    say(source, "mount.success", target, vehicle)
  end

  def ride(%{"target" => target, literals: ["dismount"]}, source) do
    target = Targets.single_any(source, target)
    vehicle = Relations.vehicle(source, target) || fail!("not_riding", [target])

    left =
      if player?(target),
        do: repeat(fn -> Remote.run!(target, {:ride, nil}) == true end),
        else: ask(vehicle, {:dismount, target.uuid}) == :ok

    unless left, do: Error.fail!("argument.entity.notfound.entity")
    say(source, "dismount.success", target, vehicle)
  end

  defp mount(target, vehicle) do
    carries = Vehicle.vehicle?(vehicle.type) or vehicle.type == "minecraft:cushion"

    cond do
      vehicle.type in @closed ->
        fail!("mount.failure.generic", [target, vehicle])

      not (carries or EntityTypes.living?(vehicle.type)) ->
        Error.refuse!("Riding #{vehicle.type} is not supported yet")

      player?(target) ->
        at = %{
          uuid: vehicle.uuid,
          position: {vehicle.x, vehicle.y, vehicle.z},
          dimension: dimension(vehicle)
        }

        Remote.run!(target, {:ride, at})

      # A boat gets into a minecart (VMC-046g).
      not (EntityTypes.living?(target.type) or
               (Boat.boat?(target.type) and Cart.cart?(vehicle.type))) ->
        Error.refuse!("#{target.type} as a rider is not supported yet")

      true ->
        with :apart <- ask(vehicle, {:mount, target.uuid}) do
          to = {vehicle.x, vehicle.y, vehicle.z}
          EntityData.owned(target.section, &Region.move_entity(&1, target.uuid, to, nil))
          repeat(fn -> ask(vehicle, {:mount, target.uuid}) != :apart end)
        end
        |> case do
          answer when answer in [:ok, true] -> :ok
          _ -> fail!("mount.failure.generic", [target, vehicle])
        end
    end
  end

  defp ask(vehicle, action, tries \\ @tries) do
    with {:ok, owner} <- Valimc.World.existing_owner(vehicle.section) do
      case Region.ride(owner, vehicle.uuid, action) do
        :busy when tries > 0 ->
          Process.sleep(5)
          ask(vehicle, action, tries - 1)

        answer ->
          answer
      end
    end
  end

  defp repeat(fun, tries \\ @tries) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(5)
        repeat(fun, tries - 1)
    end
  end

  # `getSelfAndPassengers`: whether `vehicle` is on `target`, however high.
  defp carries?(source, target, vehicle) do
    case Relations.vehicle(source, vehicle) do
      nil -> false
      %{uuid: uuid} when uuid == target.uuid -> true
      below -> carries?(source, target, below)
    end
  end

  defp player?(entity), do: is_map_key(entity, :pid)
  defp dimension(entity), do: Map.get(entity, :dimension, :overworld)

  defp fail!(key, entities),
    do: Error.fail!("commands.ride." <> key, Enum.map(entities, &Source.display_name/1))

  defp say(source, key, target, vehicle) do
    names = [Source.display_name(target), Source.display_name(vehicle)]
    Feedback.success(source, Text.translatable("commands.ride." <> key, names))
    1
  end
end
