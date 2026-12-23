# Players on horses and llamas in AnimalOracle's scenes (VMC-046c2), for
# `check_animals`: what a rider asks of the section's mob, as
# `Section.Mounts` asks it, and what its session is told.
defmodule RiddenRecords do
  alias Valimc.Native
  alias Valimc.Physics.Kernel

  @poses [{1.8, "STANDING"}, {1.5, "CROUCHING"}, {0.6, "SWIMMING"}]

  @doc "Player `p`'s empty hand on mob `id`, which it then rides: the events."
  def ride(ref, id, p) do
    who = {p.uuid, {p.x, p.y, p.z}, p.id, p.width, p.height}

    case Native.mob_section_interact(ref, id, nil, who, {false, false, 0.0, true}, []) do
      {:ok, {{:done, _, _, events, _, _, _, _, _, ride}, _, _}} ->
        if ride, do: {:ok, _} = Native.mob_section_seat(ref, id, {p.uuid, p.id}, false)
        events

      {:ok, _} ->
        []
    end
  end

  def jump(ref, id, p) do
    case Native.mob_section_jump(ref, id, p.uuid) do
      {:ok, {events, _}} -> events
      _ -> []
    end
  end

  def drive(view, ref, id, p, move) do
    case Kernel.drive_mob(view, ref, {id, p.uuid, at(ref, id), row(ref, id)}, move, [], nil) do
      {:ok, verdict, _} -> verdict
      other -> other
    end
  end

  @doc "Player `p` gets off: `{where, pose}`."
  def off(view, ref, id, p, left) do
    {width, height, _} = row(ref, id).dimensions
    [record] = Native.mob_section_records(ref, [id])
    {:ok, _} = Native.mob_section_unseat(ref, id, p.uuid)

    rider = %{
      position: {p.x, p.y, p.z},
      width: 0.6,
      heights: Enum.map(@poses, &elem(&1, 0)),
      yaw: p.yaw
    }

    way = {:beside, elem(record.rotation, 0), not left}
    {:ok, {place, pose}} = Kernel.get_off(view, at(ref, id), {width, height}, rider, way, nil)
    {place, if(pose, do: elem(Enum.at(@poses, pose), 1), else: "STANDING")}
  end

  def riders(ref, ids, players) do
    {:ok, mobs} = Native.mob_section_seats(ref, ids)

    for {id, _, _, _, seats} <- mobs,
        {uuid, seat} <- seats,
        do: {id, Enum.find_index(players, &(&1.uuid == uuid)), seat}
  end

  def falls(steps, riders) do
    for %{id: id, effects: effects} <- steps,
        {:fell_with, _, _} <- effects,
        {^id, player, _} <- riders,
        do: player
  end

  defp at(ref, id) do
    {:ok, [{^id, at, _, _, _}]} = Native.mob_section_seats(ref, [id])
    at
  end

  defp row(ref, id) do
    [record] = Native.mob_section_records(ref, [id])
    {:ok, body} = Valimc.Entity.Body.new(record.type)
    %{dimensions: Valimc.Entity.Body.dimensions(body), step_height: 1.0}
  end
end
