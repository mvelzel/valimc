# Players on mobs in AnimalOracle's scenes (VMC-046c2, VMC-046d1), for
# `check_animals`: what a rider asks of the section's mob, as
# `Section.Mounts` asks it, and what its session is told.
defmodule RiddenRecords do
  alias Valimc.Native
  alias Valimc.Physics.Kernel

  @poses [{1.8, "STANDING"}, {1.5, "CROUCHING"}, {0.6, "SWIMMING"}]

  @doc "A pig or a strider with a saddle, and what a trace shows of it."
  def saddle(body),
    do: put_in(body.mob.equipment[:saddle], Valimc.Protocol.ItemStack.new("minecraft:saddle"))

  def steered(body) do
    %{
      "saddle" => is_map(body.mob.equipment[:saddle]),
      "boost_time" => body.data.boost_time
    }
  end

  @doc "Player `p`'s hand with `item`, or none, on mob `id`, which it then rides: the events."
  def ride(ref, id, p, item) do
    who = {p.uuid, {p.x, p.y, p.z}, p.id, p.width, p.height}
    stack = item && Valimc.Protocol.ItemStack.new(item, 64)

    case Native.mob_section_interact(ref, id, stack, who, {false, false, 0.0, true}, []) do
      {:ok, {{:done, _, _, events, _, _, _, _, _, ride}, _, _}} ->
        if ride == :ride do
          # A full one takes no more, whatever its answer to the hand.
          with {:ok, _} <- Native.mob_section_seat(ref, id, {p.uuid, p.id}, false),
               true <- item != nil,
               do: hold(ref, id, p, item)
        end

        events

      {:ok, _} ->
        []
    end
  end

  @doc "What the session of rider `p` says it holds: `item`."
  def hold(ref, id, p, item) do
    items = {Valimc.Protocol.ItemTypes.id(item), 0}
    {:ok, _} = Native.mob_section_hold(ref, id, p.uuid, items)
  end

  @doc """
  Player `p` uses `item` (a name, or nil) on mob `id`: what it holds then, whether
  it opens the mob's menu or rides it, the events and what falls, where.
  """
  def use(ref, id, item, p, sneaking) do
    who = {p.uuid, {p.x, p.y, p.z}, p.id, p.width, p.height}
    stack = item && Valimc.Protocol.ItemStack.new(item)
    stack = stack && %{stack | count: min(2, Valimc.Protocol.ItemStack.max_stack_size(stack))}

    case Native.mob_section_interact(ref, id, stack, who, {false, sneaking, 0.0, true}, []) do
      {:ok, {{:done, hand, _, events, _, drops, _, _, _, next}, _, _}} ->
        if next == :ride, do: {:ok, _} = Native.mob_section_seat(ref, id, {p.uuid, p.id}, false)
        {x, y, z} = at(ref, id)

        fallen =
          for {stack, {dx, dy, dz}, _} <- drops,
              do: {EquineRecords.held(stack), {x + dx, y + dy, z + dz}}

        {left(stack, hand), next == :open, next == :ride, events, fallen}

      {:ok, _} ->
        {EquineRecords.held(stack), false, false, [], []}
    end
  end

  @doc "What mob `id` carries and leaves when it dies, besides its loot."
  def spilled(ref, id) do
    hit = %{
      source: Valimc.Living.DamageSource.new(:generic_kill),
      amount: 1.0e30,
      attacker: nil,
      direct: nil,
      position: nil
    }

    {:ok, _} = Native.mob_section_hurt(ref, id, hit)
    [{^id, death, _}] = Native.mob_section_deaths(ref, [id])
    Map.get(death, :carried, [])
  end

  defp left(stack, :keep), do: EquineRecords.held(stack)
  defp left(%{count: n}, {:use, n}), do: nil
  defp left(stack, {:use, n}), do: EquineRecords.held(%{stack | count: stack.count - n})

  defp left(%{count: 1}, {:fill, full}), do: EquineRecords.held(full)

  defp left(stack, {:wear, n}) do
    [name, count, damage] = EquineRecords.held(stack)
    [name, count, damage + n]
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

    yaw = elem(record.rotation, 0)

    way =
      case Valimc.Data.EntityTypes.fetch(record.type).dismount do
        :beside -> {:beside, yaw, not left}
        :around -> {:around, yaw}
        way -> way
      end

    {:ok, {place, pose}} = Kernel.get_off(view, at(ref, id), {width, height}, rider, way, nil)
    {place, if(pose, do: elem(Enum.at(@poses, pose), 1), else: "STANDING")}
  end

  def riders(ref, ids, players) do
    {:ok, mobs} = Native.mob_section_seats(ref, ids)

    for {id, _, _, _, _, seats} <- mobs,
        {uuid, seat} <- seats,
        do: {id, Enum.find_index(players, &(&1.uuid == uuid)), seat}
  end

  @doc "`players` with where what they ride stands, nil for a happy ghast's riders."
  def roots(ref, ids, players) do
    seated = for {_, n, _} <- riders(ref, ids, players), do: n

    for {p, n} <- Enum.with_index(players),
        do: Map.put(p, :root, if(n not in seated, do: {p.x, p.y, p.z}))
  end

  def falls(steps, riders) do
    for %{id: id, effects: effects} <- steps,
        {:fell_with, _, _} <- effects,
        {^id, player, _} <- riders,
        do: player
  end

  defp at(ref, id) do
    {:ok, [{^id, at, _, _, _, _}]} = Native.mob_section_seats(ref, [id])
    at
  end

  defp row(ref, id) do
    [record] = Native.mob_section_records(ref, [id])
    {:ok, body} = Valimc.Entity.Body.restore(record)
    %{dimensions: Valimc.Entity.Body.dimensions(body), step_height: 1.0}
  end
end
