defmodule Valimc.World.Section.Hangings do
  @moduledoc """
  The section's paintings and item frames (VMC-051c1, vanilla's
  `HangingEntity`; `Valimc.Entity.Hanging` has their rules) and cushions
  (VMC-034r, `Valimc.Entity.Cushion`; `Section.Riding` seats who sits on
  them): placing them, hits and uses, and their support. What holds one is
  looked at once in 101 ticks (`tick/1`), as vanilla does, those of a section
  spread over the ticks. Nothing else of them ticks.
  """
  import Valimc.World.Section
  alias Valimc.Admin.Protection
  alias Valimc.Data.{Box, Grid}
  alias Valimc.Entity.{Attached, Body, Combat, Creation, Cushion, Hanging, Spatial, Store}
  alias Valimc.Living.DamageSource
  alias Valimc.Menus.MapItems
  alias Valimc.Physics.{CollisionContext, Kernel}
  alias Valimc.World.{Clock, GameEvents, GameRules, Maps, Tickets, View}
  alias Valimc.World.Section.{Rules, Shots}

  @types Attached.types()
  @frames Hanging.types()
  @cushion Cushion.type()
  # How far from a projectile's path an attached box may still be met: half the
  # largest painting and a projectile's own size.
  @reach 4.0

  @doc """
  The change and outcome of a hit on a store's entry (`Combat.resolve/2`),
  with what the game rules say of an attached entity's.
  """
  def resolve(%{body: %Body{type: type} = body, entity: e}, hit) when type in @types do
    if denied?(body, hit),
      do: {:keep, %{hurt: false}},
      else:
        body
        |> Attached.hit({e.x, e.y, e.z}, hit, rules())
        |> heard(body, {e.x, e.y, e.z})
        |> credited(hit)
  end

  def resolve(entry, hit), do: Combat.resolve(entry, hit)

  @doc """
  A hit's change and outcome with who dealt it, when it broke what was hit: sculk shriekers and
  wardens hold the one that struck it for its end (`getLastDamagingEntity`).
  """
  def credited({{:break, drops}, outcome}, %{attacker: %{} = by}),
    do: {{:break, drops, by}, outcome}

  def credited(result, _hit), do: result

  # Where a player may change nothing it strikes none off, nor breaks a cushion
  # in any way (`skipAttackInteraction`, `Cushion.isBreakingDeniedAtPosFor`).
  defp denied?(%{type: type, data: %{cell: cell}}, %{attacker: %{player: true, uuid: uuid}} = hit) do
    (type == @cushion or DamageSource.type(hit.source) == :player_attack) and
      not Protection.may_interact?(uuid, cell)
  end

  defp denied?(_body, _hit), do: false

  @doc """
  What an explosion does to one: the hit breaks it whatever its damage, and
  so does any push where the hit did not, unless it is a fixed frame.
  """
  def blast(%{body: body, entity: e} = entry, %{source: source} = explosion, {damages, pushes}) do
    by = explosion.attacker
    hit = if damages, do: resolve(entry, %{source: source, amount: 0.0, attacker: by})

    case hit do
      {_, %{hurt: true}} = broken -> broken
      _ when pushes -> pushed(body, {e.x, e.y, e.z})
      _ -> {:keep, %{hurt: false}}
    end
  end

  @doc "`BlockAttachedEntity.move` and `push`: it comes off, unless it is a fixed frame."
  def pushed(%Body{data: %{fixed: true}}, _at), do: {:keep, %{hurt: false}}

  def pushed(%Body{} = body, at) do
    {change, sounds} = Attached.break(body, at, rules())
    heard({change, %{hurt: true, feedback: sounds}}, body, at)
  end

  # What a frame loses or how it goes is a game event besides (`BLOCK_CHANGE`).
  defp heard({change, %{hurt: true} = outcome}, body, at) do
    if Hanging.frame?(body.type),
      do: {change, %{outcome | feedback: outcome.feedback ++ [{:game_event, :block_change, at}]}},
      else: {change, outcome}
  end

  defp heard(spared, _body, _at), do: spared

  defp rules,
    do: %{
      mob_griefing: GameRules.get(:mob_griefing),
      entity_drops: GameRules.get(:entity_drops)
    }

  @doc """
  Lightning strikes cushion `id` of the group (`Cushion.thunderHit`): it
  breaks, invulnerable or not.
  """
  def thunder(state, id, {key, store, %{body: body, entity: e} = entry}) do
    {change, effects} = Cushion.thunder(body, {e.x, e.y, e.z})

    state
    |> change_group_entry(key, store, id, change)
    |> Shots.combat_feedback(entry, Hanging.struck(effects))
  end

  @doc "Those pushed (`{id, entry}`) come off."
  def shove(state, pushed) do
    Enum.reduce(pushed, state, fn {id, _}, state ->
      case state.entities.store.entries[id] do
        %{body: body, entity: e} = entry ->
          {change, outcome} = pushed(body, {e.x, e.y, e.z})

          state
          |> change_group_entry(state.key, state.entities.store, id, change)
          |> Shots.combat_feedback(entry, outcome)

        nil ->
          state
      end
    end)
  end

  @doc """
  Hang one of `type` in `cell` facing `facing`, as `stack` makes it
  (`HangingEntityItem.useOn`): `{:ok, state}`, `{:consumed, state}` where it
  does not fit, or `{:error, reason}`.
  """
  def place(state, %{type: type, cell: {x, y, z} = cell, facing: facing} = request) do
    {:ok, body} = Body.new(type)
    body = %{body | data: %{body.data | cell: cell, facing: facing}}
    view = View.new(state.dimension)
    border = Clock.border_snapshot(state.dimension)
    stands = &(stands(view, border, &1, near(state, nil, &1)) == true)

    with {:ok, body} <- fit(body, stands),
         body = Creation.equip(body, request.stack, request.operator),
         record = Store.body_record(body, :crypto.strong_rand_bytes(16), {x, y, z}),
         {:ok, body} = Body.restore(record),
         true <- stands.(body) do
      with {:ok, store, {_, id, _}} <-
             Store.create_record(state.entities.store, state.key, record) do
        state = put_entities(state, store)
        at = {record.x, record.y, record.z}
        GameEvents.emit(:entity_place, at, &GameEvents.actor/0)
        sound = Hanging.placed(body, at)
        {:ok, Shots.projectile_effect(state, store.entries[id], sound)}
      end
    else
      _ -> {:consumed, state}
    end
  end

  @doc """
  Lay the cushion `stack` makes at `position`, in `cell`
  (`CushionItem.useOn`): `{:ok, state}`, or `{:error, :no_place}` where it
  cannot lie or another does.
  """
  def lay(state, %{position: at, yaw: yaw} = request) do
    {:ok, body} = Body.new(@cushion)
    view = View.new(state.dimension)

    with true <- Cushion.fits?(&View.blocks(view, &1), at),
         false <- laid?(state, Cushion.box(at)),
         body = Creation.equip(%{body | yaw: yaw}, request.stack, request.operator),
         record = Store.body_record(body, :crypto.strong_rand_bytes(16), at),
         {:ok, store, {_, id, _}} <-
           Store.create_record(state.entities.store, state.key, record) do
      state = put_entities(state, store)
      entry = store.entries[id]
      state = burn(state, id, entry, fire(state, at))
      GameEvents.emit(:entity_place, at, &GameEvents.actor/0)
      {:ok, Shots.projectile_effect(state, entry, Cushion.sound(:place, at))}
    else
      {:error, _} = error -> error
      _ -> {:error, :no_place}
    end
  end

  defp laid?(state, {x0, _, z0, x1, _, z1} = box) do
    chunks =
      for cx <- chunk(x0 - 1)..chunk(x1 + 1), cz <- chunk(z0 - 1)..chunk(z1 + 1), do: {cx, cz}

    Enum.any?(stores_of(state, chunks), fn {_, store} ->
      Enum.any?(Spatial.cushions(store.spatial, true), fn id ->
        %{x: x, y: y, z: z} = store.entries[id].entity
        Box.intersects?(Cushion.box({x, y, z}), box)
      end)
    end)
  end

  # Laying one only asks for fire (`destroyIfInFire`).
  defp fire(state, at) do
    view = View.new(state.dimension)

    with {:ok, %{burns: :in_fire}} <- Cushion.ground(&View.blocks(view, &1), at),
         do: :in_fire,
         else: (_ -> nil)
  end

  # What burns a cushion hits it, unless nothing can.
  defp burn(state, _id, _entry, nil), do: state

  defp burn(state, id, %{body: body, entity: e} = entry, fire) do
    {change, outcome} = Cushion.burn(body, {e.x, e.y, e.z}, fire, rules())

    state
    |> change_group_entry(state.key, state.entities.store, id, change)
    |> Shots.combat_feedback(entry, outcome)
  end

  # `Painting.create`: a random one of the largest that fit. A frame is
  # itself.
  defp fit(%Body{type: type} = body, stands) do
    if type == Hanging.painting() do
      Hanging.placeable()
      |> Enum.filter(&stands.(%{body | data: %{body.data | variant: &1}}))
      |> Hanging.largest()
      |> case do
        [] -> :none
        largest -> {:ok, %{body | data: %{body.data | variant: Enum.random(largest)}}}
      end
    else
      {:ok, body}
    end
  end

  @doc """
  A player's use of `item` on frame `uuid`: `{{:ok, taken}, state}` with
  whether it took one of the item, or `{:pass, state}`.
  """
  def use(state, uuid, item) do
    with {:ok, {_, id, _}} <- Store.find(state.entities.store, uuid),
         %{body: %Body{type: type} = body, entity: e} = entry when type in @frames <-
           state.entities.store.entries[id],
         false <- body.data[:item] == nil and crowded?(item),
         {:ok, body, sound, taken} <- Hanging.use(body, {e.x, e.y, e.z}, item) do
      GameEvents.emit(:block_change, {e.x, e.y, e.z}, &GameEvents.actor/0)

      state =
        state
        |> change_group_entry(state.key, state.entities.store, id, {:body, body, []})
        |> Shots.projectile_effect(entry, sound)

      {{:ok, taken}, state}
    else
      _ -> {:pass, state}
    end
  end

  # A map with too many marks does not go in a frame.
  defp crowded?(item) do
    with id when id != nil <- MapItems.id(item),
         %{crowded: crowded} <- Maps.header(id),
         do: crowded,
         else: (_ -> false)
  end

  @doc "`stack` put in frame or item display `uuid` by a command: `{:ok, state}`, or `:pass`."
  def fill(state, uuid, stack) do
    stack = if stack != nil and stack.item_id != 0 and stack.count > 0, do: stack

    with {:ok, {_, id, _}} <- Store.find(state.entities.store, uuid),
         %{body: %Body{type: type} = body, entity: e} = entry <- state.entities.store.entries[id],
         {body, sound} <- fill(type, body, {e.x, e.y, e.z}, stack) do
      change = {:body, body, []}
      state = change_group_entry(state, state.key, state.entities.store, id, change)
      {:ok, if(sound, do: Shots.projectile_effect(state, entry, sound), else: state)}
    else
      _ -> :pass
    end
  end

  defp fill("minecraft:item_display", body, _at, stack),
    do: {%{body | data: %{body.data | item: stack}}, nil}

  defp fill(type, body, at, stack),
    do: if(Hanging.frame?(type), do: Hanging.filled(body, at, stack))

  @doc """
  Those whose turn it is and that nothing holds any more come off. The blocks
  are read again only once the chunks around one were published anew:
  `hangings_held` keeps the snapshots each last hung by.
  """
  def tick(%{entities: %{store: %{spatial: %{checks: none}}}} = state) when none == %{},
    do: state

  def tick(state) do
    turn = Spatial.turn(state.game_tick || 0)

    with [_ | _] = ids <- Spatial.checks(state.entities.store.spatial, turn),
         nil <- write_busy(state) do
      view = View.new(state.dimension)
      held = Map.get(state.hangings_held, turn, %{})
      entries = state.entities.store.entries

      {held, loose, _view} =
        for id <- ids,
            %{body: body, entity: e} = entry = entries[id],
            Tickets.simulated?(state.tickets, Grid.chunk_key(e.x, e.z)),
            reduce: {%{}, [], view} do
          {kept, loose, view} ->
            at = {e.x, e.y, e.z}
            box = Attached.box(body, at)
            view = View.load(view, box)
            by = {box, around(view, box)}
            blocks = if held[id] == by, do: true, else: held?(view, nil, body, at)

            cond do
              is_atom(blocks) and blocks not in [true, false, :unknown] ->
                {kept, [{id, entry, blocks} | loose], view}

              blocks == false or not beside?(body, near(state, id, body)) ->
                {kept, [{id, entry, nil} | loose], view}

              blocks ->
                {Map.put(kept, id, by), loose, view}

              true ->
                {kept, loose, view}
            end
        end

      state = %{state | hangings_held: Map.put(state.hangings_held, turn, held)}

      for {id, %{body: body, entity: e} = entry, fire} <- Enum.reverse(loose), reduce: state do
        state when fire != nil ->
          burn(state, id, entry, fire)

        state ->
          # It is discarded, which is no death.
          at = {e.x, e.y, e.z}
          {{:break, drops}, sounds} = Attached.break(body, at, rules())
          {_, outcome} = heard({nil, %{hurt: true, feedback: sounds}}, body, at)

          state
          |> change_group_entry(state.key, state.entities.store, id, {:discard, drops})
          |> Shots.combat_feedback(entry, outcome)
      end
    else
      _ -> state
    end
  end

  # The snapshots of the chunks its box reaches with a block to spare.
  defp around(view, {x0, _, z0, x1, _, z1}) do
    for cx <- chunk(x0 - 1)..chunk(x1 + 1),
        cz <- chunk(z0 - 1)..chunk(z1 + 1),
        do: View.row(view, {cx, cz})
  end

  @doc """
  Whether `body` may be hung where it is (`canBePlaced`) by the blocks of `view`, the
  `border` and the hanging bodies `others` near it: a boolean, or `:unknown`
  where a block cannot be read. The border does not matter to one that hangs (nil).
  """
  def stands(view, border, body, others) do
    case held?(view, border, body, nil) do
      true -> beside?(body, others)
      other -> other
    end
  end

  defp beside?(%Body{type: @cushion}, _others), do: true

  defp beside?(body, others),
    do: Hanging.support(body) == :always or Enum.all?(others, &Hanging.beside?(body, &1))

  # What burns a cushion comes before what it lies on; one that nothing hurts
  # stays while it has its floor.
  defp held?(view, _border, %Body{type: @cushion} = body, at) do
    case Cushion.ground(&View.blocks(view, &1), at) do
      {:ok, %{lies: lies, burns: fire}} ->
        if fire != nil and not body.data.invulnerable, do: fire, else: lies

      :unknown ->
        :unknown
    end
  end

  defp held?(view, border, body, _at) do
    case Hanging.support(body) do
      :always ->
        true

      {{_, y, _, _, _, _} = box, cells} ->
        with {:ok, false} <-
               Kernel.colliding?(
                 view,
                 box,
                 CollisionContext.entity(y, false),
                 Kernel.extra([], border)
               ),
             states = View.blocks(view, cells),
             false <- nil in states do
          Enum.all?(states, &Hanging.holds?(body, &1))
        else
          {:ok, true} -> false
          _ -> :unknown
        end
    end
  end

  # The other hanging bodies in the cells `body` fills.
  defp near(_state, _id, %Body{type: @cushion}), do: []

  defp near(state, id, body) do
    cells = Hanging.cells(body)

    for {_, store} <- near_stores(state),
        other <- store.spatial |> Spatial.hung(cells) |> Enum.uniq(),
        other != id,
        do: store.entries[other].body
  end

  @doc "Those the `projectiles` (`[{id, entry}]`) may meet on this tick's path, as targets."
  def targets(state, projectiles) do
    stores = for {_, store} <- near_stores(state), hung?(store), do: store

    chunks =
      if stores == [],
        do: [],
        else:
          for(
            {_, %{entity: %{x: x, z: z}, body: %{velocity: {vx, _, vz}}}} <- projectiles,
            cx <- chunk(min(x, x + vx) - @reach)..chunk(max(x, x + vx) + @reach),
            cz <- chunk(min(z, z + vz) - @reach)..chunk(max(z, z + vz) + @reach),
            uniq: true,
            do: {cx, cz}
          )

    for store <- stores,
        {id, %{body: %Body{type: type} = body, entity: e}} <-
          Store.in_chunks(store, chunks, :still),
        type in @types,
        do: %{
          id: id,
          ref: {:mob, id},
          uuid: e.uuid,
          type: type,
          position: {e.x, e.y, e.z},
          box: Attached.box(body, {e.x, e.y, e.z})
        }
  end

  defp chunk(v), do: Integer.floor_div(floor(v), 16)
  defp hung?(store), do: store.spatial.checks != %{}

  @doc """
  Comparators hear of the frames whose output changed or that are gone since
  they last did (`updateNeighbourForOutputSignal`); one that appears tells no
  one, nor does a fixed one that goes. Vanilla tells them at the change itself, a tick earlier at most.

  The maps' owners hear of the frames that now hold one of theirs, or no
  longer do (VMC-051d3); of all of a section's when it is loaded.
  """
  def frames_changed(
        %{entities: %{store: %{spatial: %{frames: same}}}, frames_seen: same} = state
      ),
      do: state

  def frames_changed(state) do
    frames = state.entities.store.spatial.frames

    changed =
      for {cell, seen} <- state.frames_seen || %{},
          now = Map.get(frames, cell, %{}),
          now !== seen,
          Enum.any?(seen, fn {id, {_, _, fixed, _} = frame} ->
            if fixed, do: now[id] not in [nil, frame], else: now[id] != frame
          end),
          do: {:frame_changed, cell}

    tell_maps(state.frames_seen || %{}, frames)
    state = %{state | frames_seen: frames}

    if changed == [],
      do: state,
      else: elem(Rules.rule_run(state, %{actions: Enum.sort(changed)}), 0)
  end

  defp tell_maps(seen, frames) do
    for {cell, before} <- seen,
        now = Map.get(frames, cell, %{}),
        now !== before,
        {id, {_, _, _, map}} when map != nil <- before,
        not match?({_, _, _, ^map}, now[id]),
        do: Maps.unframed(map, cell, id)

    for {cell, now} <- frames,
        before = Map.get(seen, cell, %{}),
        now !== before,
        {id, {facing, _, _, map}} when map != nil <- now,
        not match?({_, _, _, ^map}, before[id]),
        do: Maps.framed(map, cell, Hanging.bearing(facing), id)
  end
end
