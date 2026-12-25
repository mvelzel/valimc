defmodule Valimc.World.Section.BoatLeads do
  @moduledoc """
  Boats on leads (VMC-097b, `Leashable` of `AbstractBoat`), and mobs led by
  boats. A boat's lead lies in its data: `%{holder, id, momentum, restored,
  at, waited}`, the holder as a mob's (`Valimc.Entity.Leashes`), `at` the
  section it was last seen in. Each tick `hold/2` finds the holders of the
  boats about to tick, the kernel pulls the boats (`physics::boat::led`) and
  `after_tick/5` keeps the turn the lead gave or drops what broke.
  """
  import Valimc.World.Section
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Body, Leashes, NativeBody}
  alias Valimc.World.GameRules
  alias Valimc.World.Section.Leashes, as: Leads

  # How long a saved lead looks for its holder (`restoreLeashFromSave`).
  @patience 100

  @doc "The boats around the section: `[{section key, id, entry}]`."
  def boats(state) do
    for {key, store} <- near_fleet(state),
        id <- Valimc.Entity.Spatial.vehicles(store.spatial),
        %{body: %Body{data: %{paddles: _}}} = entry <- [store.entries[id]],
        do: {key, id, entry}
  end

  @doc "Those on leads as `Leashes`' mobs: `[{id, body, position}]`."
  def led(state) do
    for {_, id, %{body: %{data: %{leash: %{}}} = body, entity: e}} <- boats(state),
        do: {id, body, {e.x, e.y, e.z}}
  end

  @doc """
  What the group's native mobs read of its boats (`Native.mob_tick`): the
  boats that may lead them, and the mobs that hold one, which a happy ghast
  shows (`notifyLeashHolder`).
  """
  def native_extra(extra, state) do
    case boats(state) do
      [] ->
        extra

      boats ->
        ends = for {_, id, %{entity: e} = entry} <- boats, do: {e.uuid, id, edge(state, entry)}

        held =
          for {_, _, %{body: %{data: %{leash: %{holder: {:mob, by}, restored: false}}}}} <- boats,
              do: by

        extra = Map.put(extra, :boats, ends)
        if held == [], do: extra, else: Map.put(extra, :holding, Enum.uniq(held))
    end
  end

  @doc """
  The holders of `boats` (`[{id, entry}]`): `{state, boats, leads}`, `leads`
  the kernel's `{holder, quad, momentum, movement}` by boat. A lead whose
  holder is gone drops, one whose holder's section is not loaded rests.
  """
  def hold(state, boats) do
    if Enum.any?(boats, fn {_, %{body: body}} -> body.data.leash != nil end) do
      {boats, {state, leads}} =
        Enum.map_reduce(boats, {state, %{}}, fn {id, entry}, {state, leads} ->
          {state, entry, lead} = hold_one(state, id, entry)
          {{id, entry}, {state, if(lead, do: Map.put(leads, id, lead), else: leads)}}
        end)

      {state, boats, leads}
    else
      {state, boats, %{}}
    end
  end

  defp hold_one(state, _id, %{body: %{data: %{leash: nil}}} = entry), do: {state, entry, nil}

  defp hold_one(state, id, %{body: %{data: %{leash: leash}} = body} = entry) do
    case holder(state, leash) do
      {holder, network, edge, quad} ->
        {x, _, z} = elem(edge, 0)

        leash = %{
          leash
          | holder: holder,
            id: network,
            restored: false,
            at: Grid.region_key(Grid.chunk_key(x, z))
        }

        body = %{body | data: %{body.data | leash: leash}}
        movement = if Body.driven?(body), do: movement(state, body)
        {state, %{entry | body: body}, {edge, quad, leash.momentum, movement}}

      nil ->
        cond do
          leash.restored and match?({:knot, _}, leash.holder) ->
            {Leads.make_knots(state, [elem(leash.holder, 1)]), entry, nil}

          leash.restored and leash.waited < @patience ->
            leash = %{leash | waited: leash.waited + 1}
            {state, put_in(entry.body.data.leash, leash), nil}

          not leash.restored and leash.at != nil and leash.at != state.key and
              not Map.has_key?(state.siblings, leash.at) ->
            {state, entry, nil}

          true ->
            drop(state, id, entry, leash.restored or GameRules.get(:entity_drops))
        end
    end
  end

  # The lead of the boat `entry` goes, an item where it is if it `drops`.
  defp drop(state, _id, %{entity: e, body: body} = entry, drops) do
    {body, items, free} = Leashes.drop(body)

    state =
      if drops,
        do: mob_drops(state, for({stack, _, _} <- items, do: {{e.x, e.y, e.z}, stack})),
        else: state

    {Leads.free_knots(state, free), %{entry | body: body}, nil}
  end

  # `{holder, network id, end, quad}` of whom a lead names, or nil.
  defp holder(state, %{holder: {:knot, pos} = holder}) do
    with id when id != nil <- Leads.knots(state)[pos] do
      at = Leashes.knot_holder(pos, id)

      {holder, id, {{at.x, at.y, at.z}, {at.width, at.height}, 0.0, {0.0, 0.0, 0.0}}, false}
    end
  end

  defp holder(state, %{holder: {kind, uuid}, restored: restored}) do
    # A saved lead does not say whether its uuid is a player's.
    (kind == :player and player(state, uuid)) || ((kind == :mob or restored) and mob(state, uuid)) ||
      nil
  end

  defp player(state, uuid) do
    with %{} = p <- Enum.find(state.player_sensed, &(&1.uuid == uuid)),
         do:
           {{:player, uuid}, p.id, {{p.x, p.y, p.z}, {p.width, p.height}, p.yaw, p.movement},
            false}
  end

  defp mob(state, uuid) do
    with id when id != nil <- group_id(state, uuid),
         {_, _, %{body: body} = entry} <- group_entry(state, id, true),
         true <- match?(%NativeBody{alive: true}, body) or match?(%{data: %{paddles: _}}, body) do
      # `supportQuadLeashAsHolder`.
      {{:mob, uuid}, id, edge(state, entry), body.type == "minecraft:happy_ghast"}
    else
      _ -> nil
    end
  end

  # A body as the end of a lead: `{position, {width, height}, yaw, movement}`.
  defp edge(state, %{body: body, entity: e}) do
    {width, height, _} = Body.dimensions(body)
    {{e.x * 1.0, e.y * 1.0, e.z * 1.0}, {width, height}, body.yaw, movement(state, body)}
  end

  # `getKnownMovement`: its driver's, or its own.
  defp movement(state, body) do
    driver =
      if Body.driven?(body) do
        by = driver(body)
        Enum.find(state.player_sensed, &(&1.uuid == by))
      end

    if driver, do: driver.movement, else: body.velocity
  end

  defp driver(%NativeBody{players: [uuid | _]}), do: uuid
  defp driver(%{passengers: [{uuid, _, :player} | _]}), do: uuid

  @doc """
  The boat `entry` after its tick: `body` with its lead as the kernel left it
  (`lead`), and what a broken one drops. `{state, body}`.
  """
  def after_tick(state, _entry, body, nil, _outcome), do: {state, body}

  def after_tick(state, entry, body, {edge, _, _, _}, %{snapped: true}) do
    packet =
      Valimc.World.Sounds.packet("minecraft:item.lead.break", :neutral, elem(edge, 0), seed())

    Valimc.World.publish(route_key(state), {:sound, elem(edge, 0), 16.0, packet})
    {state, %{body: body}, nil} = drop(state, nil, %{entry | body: body}, true)
    {state, body}
  end

  def after_tick(state, _entry, body, _lead, %{lead: {_, _, momentum, _}}),
    do: {state, put_in(body.data.leash.momentum, momentum)}

  @doc """
  A player's use of the boat `entry` as far as leads go (`Entity.interact`):
  sneaking, what the player leads is tied to it; shears cut its lead and
  those it holds; its holder lets go of it; a lead in the hand takes it.
  `{:ok, reply, state}` or `:pass`.
  """
  def use(state, id, %{body: body, entity: e} = entry, request) do
    at = {e.x, e.y, e.z}
    leash = Leashes.leash(body)
    player = {:player, request.player}

    with :pass <-
           if(request.sneaking,
             do: Leads.tie(state, {id, e.uuid, body, at}, request),
             else: :pass
           ),
         :pass <- snip(state, id, entry, request) do
      cond do
        match?(%{holder: ^player, restored: false}, leash) ->
          {body, drops, free} = Leashes.drop(body)
          drops = if request.infinite, do: [], else: drops
          Leads.sound(state, at, "minecraft:item.lead.untied")

          {:ok, reply(:keep, false),
           state |> Leads.cut([{id, body, drops}]) |> Leads.free_knots(free)}

        Leashes.tool(request.item) == :lead and
          not match?(%{holder: {:player, _}, restored: false}, leash) and
            Leashes.attachable?(body, at, request.holder) ->
          {state, body} =
            if match?(%{restored: false}, leash) do
              {body, drops, free} = Leashes.drop(body)
              {state |> Leads.cut([{id, body, drops}]) |> Leads.free_knots(free), body}
            else
              {state, body}
            end

          Leads.sound(state, at, "minecraft:item.lead.tied")

          {:ok, reply({:use, 1}, true),
           Leads.releash(state, [{id, Leashes.attach(body, player, request.holder.id)}])}

        true ->
          :pass
      end
    end
  end

  defp snip(state, id, %{entity: %{x: x, y: y, z: z}} = entry, request) do
    with :shears <- Leashes.tool(request.item),
         {:ok, state} <- Leads.shear(state, id, entry) do
      Valimc.World.Sounds.play(
        {floor(x), floor(y), floor(z)},
        "minecraft:item.shears.snip",
        :player
      )

      {:ok, reply({:wear, 1}, false), state}
    else
      _ -> :pass
    end
  end

  defp reply(hand, swing), do: %{hand: hand, swing: swing, others: nil}

  defp seed, do: :rand.uniform(4_611_686_018_427_387_904)
end
