# Vanilla's locator bar (WaypointOracle, VMC-097g) against ours: each player's
# session (`Valimc.Player.Waypoint`) publishes its row, and each connection
# (`Valimc.Session.LocatorBar`) works its packets out from the rows. The two or
# three players and the mob make vanilla's steps, and each client must be sent
# the same packets in the same order for every waypoint. Vanilla may track one
# again just as its client has it, which says nothing and is left out on both
# sides; the order between two waypoints is a hash set's there.
alias Valimc.Data.EffectTypes
alias Valimc.Living.OwnAttributes
alias Valimc.Menus.Inventory
alias Valimc.Player.{GameMode, PlayerList, Waypoint}
alias Valimc.Protocol.{ItemStack, Wire}
alias Valimc.Session.LocatorBar
alias Valimc.World.{GameRules, Scoreboard, Waypoints}

defmodule CheckWaypoints do
  @levels {:overworld, :the_nether}
  @transmit "minecraft:waypoint_transmit_range"
  @receive "minecraft:waypoint_receive_range"

  def run(%{"players" => count, "steps" => steps}) do
    :ets.delete_all_objects(Waypoints)
    :ets.delete_all_objects(Waypoints.Packs)
    :ets.delete_all_objects(PlayerList)
    :ets.delete_all_objects(Scoreboard)

    # What a connection of its own would be: a name for its rows.
    pids = for _ <- 1..count, do: spawn(fn -> :ok end)
    world = %{heroes: %{}, bars: %{}, shown: %{}, ours: %{}, asked: 0, pids: pids, version: 0}

    Enum.reduce(Enum.with_index(steps), world, fn {step, n}, world ->
      :persistent_term.put({GameRules, :locator_bar}, step["rule"])
      world = act(world, step["what"], step["of"])

      Enum.reduce(Enum.with_index(step["sent"], 1), world, fn {sent, id}, world ->
        vanilla = Enum.map(sent, &Base.decode16!(&1, case: :lower))
        {vanilla, shown} = news(vanilla, Map.get(world.shown, id, %{}))
        {packets, world} = look(world, id)
        {ours, own} = news(packets, Map.get(world.ours, id, %{}))

        if by_waypoint(vanilla) != by_waypoint(ours) do
          IO.inspect(step, label: "step #{n}")
          IO.inspect(vanilla, label: "vanilla to #{id}", base: :hex)
          IO.inspect(ours, label: "ours", base: :hex)
          IO.inspect(Waypoints.rows(:overworld))
          raise "#{step["what"]}: other packets"
        end

        put_in(world.shown[id], shown) |> put_in([:ours, id], own)
      end)
    end)

    Enum.sum(for step <- steps, sent <- step["sent"], do: length(sent))
  end

  # Without what tells the client nothing new, and what it has then.
  defp news(packets, shown) do
    {packets, shown} =
      Enum.reduce(packets, {[], shown}, fn <<kind, 1, uuid::binary-16, rest::binary>> = packet,
                                           {kept, shown} ->
        cond do
          kind == 1 -> {[packet | kept], Map.delete(shown, uuid)}
          shown[uuid] == rest -> {kept, shown}
          true -> {[packet | kept], Map.put(shown, uuid, rest)}
        end
      end)

    {Enum.reverse(packets), shown}
  end

  defp by_waypoint(packets), do: Enum.group_by(packets, &binary_part(&1, 2, 16))

  defp look(world, id) do
    case world.heroes do
      %{^id => %{session: session, view: view}} ->
        player =
          session.player
          |> Map.put(:spectator, session.player.game_mode.current == :spectator)
          |> Map.put(:receive_range, Waypoint.receive_range(session))

        {bar, packets} = LocatorBar.tick(Map.get(world.bars, id, %LocatorBar{}), player, view)
        # What a level left behind gave the connection to send (`Valimc.Net.Link`).
        {left, world} = pop_in(world, [Access.key(:left, %{}), id])
        {Enum.flat_map((left || []) ++ packets, &payloads/1), put_in(world.bars[id], bar)}

      _ ->
        {[], world}
    end
  end

  defp payloads({:framed, bytes, _count}), do: payloads(bytes)
  defp payloads(<<>>), do: []

  defp payloads(bytes) do
    {:ok, _id, payload, rest} = Wire.next_frame(bytes, 65_536)
    [payload | payloads(rest)]
  end

  defp act(world, "rule", nil), do: world
  defp act(world, what, %{"id" => 9} = mob), do: mob(world, what, mob)

  defp act(world, what, %{"id" => id} = hero) do
    world = team(world, "hero#{id}", hero["team"])
    session = (world.heroes[id] || %{session: fresh(world, id)}).session
    session = shape(session, hero)

    session =
      if what == "icon",
        do:
          session
          |> Waypoint.change_icon({:style, hero["style"]})
          |> Waypoint.change_icon({:color, hero["color"]}),
        else: session

    session = if what == "respawn", do: Waypoint.respawned(session), else: session

    world =
      if what in ["level", "respawn"] do
        {bar, packets} = LocatorBar.clear(world.bars[id])
        world = put_in(world.bars[id], bar)
        Map.put(world, :left, %{id => packets})
      else
        world
      end

    session = Waypoint.tick(session)
    {x, _, z} = at(hero)
    view = {{Bitwise.bsr(floor(x), 4), Bitwise.bsr(floor(z), 4)}, hero["distance"]}
    put_in(world.heroes[id], %{session: session, view: view})
  end

  defp fresh(world, id) do
    pid = Enum.at(world.pids, id - 1)

    player = %{
      name: "hero#{id}",
      uuid: uuid(id),
      x: 0.0,
      y: 0.0,
      z: 0.0,
      dimension: :overworld,
      living: %Valimc.Living{},
      game_mode: GameMode.new(:survival),
      pose: :standing,
      motion: %Valimc.Player.Motion{}
    }

    :ets.insert(PlayerList, {pid, player})

    %{
      connection: pid,
      phase: :configuration,
      inventory: Inventory.new(),
      waypoint: Waypoint.new(),
      player: player
    }
  end

  defp shape(session, hero) do
    {x, y, z} = at(hero)
    invisible = EffectTypes.id("invisibility")

    attributes =
      for {name, value} <- [{@transmit, hero["transmit"]}, {@receive, hero["receive"]}],
          value != 6.0e7,
          into: %{},
          do: {name, %{base: value * 1.0, modifiers: []}}

    true = OwnAttributes.valid?(attributes)

    player = %{
      session.player
      | x: x,
        y: y,
        z: z,
        dimension: elem(@levels, hero["level"]),
        game_mode: GameMode.new(if(hero["spectator"], do: :spectator, else: :survival)),
        pose: if(hero["sneaks"], do: :crouching, else: :standing),
        living: %Valimc.Living{
          attributes: attributes,
          effects:
            if(hero["unseen"], do: %{invisible => [{100, 0, false, true, true}]}, else: %{})
        }
    }

    head = hero["head"]
    slots = if head, do: %{5 => ItemStack.new(String.replace(head, "minecraft:", ""))}, else: %{}

    Valimc.Player.OwnAttributes.refresh(%{
      session
      | player: player,
        inventory: %{session.inventory | slots: slots}
    })
  end

  # The mob's section writes its row (`Valimc.World.Section.Waypoints`).
  defp mob(world, what, mob) do
    world = team(world, uuid(9) |> Valimc.Data.UUID.to_string(), mob["team"])
    key = {:overworld, uuid(9)}
    own = %{style: mob["style"], color: mob["color"]}
    icon = Waypoints.icon(own, Valimc.Data.UUID.to_string(uuid(9)))
    riders = Enum.map(mob["riders"], &uuid/1)
    range = mob["range"]

    # `/waypoint` with the icon it has: vanilla tracks it anew, a section does nothing.
    count = if what == "icon", do: world.asked + 1, else: world.asked
    life = {9, count, own}

    if range > 0,
      do: Waypoints.put({key, :mob, life, range, at(mob), range, false, icon, riders}),
      else: Waypoints.delete(key, :mob)

    %{world | asked: count}
  end

  defp team(world, name, team) do
    old = :ets.lookup(Scoreboard, {:member, name})
    new = if team, do: [{{:member, name}, "team" <> team}], else: []

    if old == new do
      world
    else
      :ets.delete(Scoreboard, {:member, name})
      :ets.insert(Scoreboard, new)
      color = if team not in [nil, ""], do: team
      if team, do: :ets.insert(Scoreboard, {{:team, "team" <> team}, %{color: color}})
      version = world.version + 1
      :ets.insert(Scoreboard, {:teams_version, version})
      %{world | version: version}
    end
  end

  defp at(%{"at" => [x, y, z]}), do: {x * 1.0, y * 1.0, z * 1.0}
  defp uuid(id), do: <<97::64, id::64>>
end

[path] = System.argv()
%{"version" => version, "cases" => cases} = path |> File.read!() |> Jason.decode!()
^version = Valimc.Data.Version.minecraft()
Valimc.Entity.MobFacts.install!()
Waypoints.init!()
for table <- [PlayerList, Scoreboard], do: :ets.new(table, [:named_table, :public])
:ets.new(Valimc.SpatialIndex, [:named_table, :public, :ordered_set])

sent = cases |> Enum.map(&CheckWaypoints.run/1) |> Enum.sum()
steps = cases |> Enum.map(&length(&1["steps"])) |> Enum.sum()
IO.puts("PASS: #{sent} waypoint packets of #{length(cases)} rounds, #{steps} steps")
