defmodule Valimc.World.GameEvents do
  @moduledoc """
  Vanilla's game events in a group (VMC-051e, `GameEventDispatcher`).

  What happens calls `emit/4` in the group's process, where its sections, mobs
  and players' sessions run. The process keeps an index of who listens, by the
  16-block cells a listener reaches; without a listener near, the event ends at
  that lookup and builds nothing. Heard events wait, in order and stamped with
  their tick, until the group hands them out (`take/0`): before its listeners
  tick, and between them.

  A listener is known here by a reference its owner chooses (`{section,
  position}` for a block), its position and its radius. Blocks follow their
  section (`section/2`). Anything that moves, as a warden (`Section.Hearing`,
  VMC-045c), tells its place with `listen/3` every tick, takes what it heard
  up to the last tick's end with `heard/1` in its own tick, and leaves with
  `unlisten/1`, or by saying nothing for as long as it said. What a listener makes of an event is `Valimc.World.Vibrations`'.

  A heard event is `%{event:, at:, source:, block:, tick:, by:}`, `by` the
  references that hear it. A `source` is the entity behind it, or nil:
  `%{uuid:, kind:, id:, player:, spectator:, careful:, dampens:}`, `player`
  the uuid of the player behind it (itself, its rider's, a projectile's owner,
  an item's thrower), `owner` a projectile's alone, as `{:player | :mob, uuid}`,
  where it has one, `careful` whether it steps carefully and `dampens`
  whether it makes no vibrations.
  """
  use Valimc.Data.Tags
  import Bitwise, only: [>>>: 2]
  alias Valimc.Data.Grid

  tagged(wool(tags), do: MapSet.new(ids(tags, "item", "dampens_vibrations")))

  @index {__MODULE__, :index}
  @heard {__MODULE__, :heard}
  @steps {__MODULE__, :steps}
  @charges {__MODULE__, :charges}
  @inbox {__MODULE__, :inbox}
  @tick {__MODULE__, :tick}
  @actor {__MODULE__, :actor}
  @told {__MODULE__, :told}

  # A tick's events that wait at most; more are lost, as a world that does
  # this much in a tick has listeners busy with the first of them.
  @limit 16_384
  # What waits at most for one that listens and does not ask.
  @kept 1_024

  @doc """
  The game event `event` at `at`, from `source` (a map as above, a function
  that gives it, or nil) with the block state `block` involved.
  """
  def emit(event, at, source \\ nil, block \\ nil) do
    case Process.get(@index) do
      nil -> :ok
      index -> hear(index, event, at, source, block)
    end
  end

  @doc "The game event at the centre of a block's cell."
  def emit_at(event, {x, y, z}, source \\ nil, block \\ nil) do
    case Process.get(@index) do
      nil -> :ok
      index -> hear(index, event, {x + 0.5, y + 0.5, z + 0.5}, source, block)
    end
  end

  defp hear(%{cells: cells, moving: moving}, event, {x, y, z} = at, source, block) do
    {x, y, z} = {floor(x), floor(y), floor(z)}
    cell = {x >>> 4, y >>> 4, z >>> 4}

    case cells do
      %{^cell => near} ->
        by =
          for {ref, place, reach, nil} <- near,
              reaches?(place || moving[ref], reach, x, y, z),
              do: ref

        if by == [], do: :ok, else: keep(event, at, source, block, by)

      _ ->
        :ok
    end
  end

  # `EuclideanGameEventListenerRegistry.getPostableListenerPosition`.
  defp reaches?({lx, ly, lz}, reach, x, y, z) do
    {dx, dy, dz} = {lx - x, ly - y, lz - z}
    dx * dx + dy * dy + dz * dz <= reach
  end

  defp keep(event, at, source, block, by) do
    {count, heard} = Process.get(@heard, {0, []})

    if count < @limit do
      source = if is_function(source), do: source.(), else: source

      heard = [
        %{
          event: event,
          at: at,
          source: source,
          block: block,
          tick: Process.get(@tick, 0),
          by: by
        }
        | heard
      ]

      Process.put(@heard, {count + 1, heard})
    end

    :ok
  end

  @doc "Whether anything in the group listens: what costs work to find out is asked only then."
  def listening?, do: Process.get(@index) != nil

  @doc "Whether a listener's cell is near `at`, before an event's details are worked out."
  def near?({x, y, z}) do
    case Process.get(@index) do
      %{cells: %{} = cells} -> is_map_key(cells, {floor(x) >>> 4, floor(y) >>> 4, floor(z) >>> 4})
      nil -> false
    end
  end

  @doc """
  The catalyst that takes what dies at `at`, `{section, position}`, the
  nearest of those within reach, or nil.
  """
  def catalyst({x, y, z}) do
    {bx, by, bz} = {floor(x), floor(y), floor(z)}

    with %{cells: cells} <- Process.get(@index),
         near when near != nil <- cells[{bx >>> 4, by >>> 4, bz >>> 4}] do
      near
      |> Enum.filter(fn {_, place, reach, only} ->
        only == :entity_die and reaches?(place, reach, bx, by, bz)
      end)
      |> Enum.min_by(
        fn {_, {lx, ly, lz}, _, _} ->
          {dx, dy, dz} = {lx + 0.5 - x, ly + 0.5 - y, lz + 0.5 - z}
          dx * dx + dy * dy + dz * dz
        end,
        fn -> nil end
      )
      |> case do
        nil -> nil
        found -> elem(found, 0)
      end
    end
  end

  @doc """
  An entity stands on the block at `position` (`Block.stepOn`): sculk there
  feels it whatever dampens the step. `source` is as for `emit/4`, `at` where
  the entity is.
  """
  def step_on({x, y, z} = position, source, at) do
    with %{cells: cells} <- Process.get(@index),
         near when near != nil <- cells[{x >>> 4, y >>> 4, z >>> 4}],
         {{key, ^position}, _, _, nil} <- List.keyfind(near, position, 1) do
      steps = Process.get(@steps, [])

      if length(steps) < 256,
        do: Process.put(@steps, [{key, position, source.(), at, Process.get(@tick, 0)} | steps])
    end

    :ok
  end

  @doc "The steps on sculk since the last call, in order: `{section, position, source, at, tick}`."
  def take_steps, do: Enum.reverse(Process.delete(@steps) || [])

  @doc "The catalyst `{section, position}` takes `charge` of what died at the cell `at`."
  def charge({_, _} = catalyst, at, charge),
    do: Process.put(@charges, [{catalyst, at, charge} | Process.get(@charges, [])])

  @doc "What catalysts took since the last call, in order: `{{section, position}, at, charge}`."
  def take_charges, do: Enum.reverse(Process.delete(@charges) || [])

  @doc "Events from here on are of game tick `tick`."
  def tick(tick) do
    Process.put(@tick, tick)

    with %{} = told <- Process.get(@told) do
      for {ref, {at, silence}} <- told, abs(tick - at) > silence, do: unlisten(ref)
    end

    :ok
  end

  defp tick, do: Process.get(@tick, 0)

  @doc "Whether something heard, or a step, waits to be taken."
  def waiting?, do: Process.get(@heard) != nil or Process.get(@steps) != nil

  @doc "The events heard since the last call, in order."
  def take do
    case Process.get(@heard) do
      nil ->
        []

      {_, heard} ->
        Process.delete(@heard)
        Enum.reverse(heard)
    end
  end

  @doc """
  While `fun` runs, `source` (a function giving one) is who acts (`actor/0`):
  the player whose session runs.
  """
  def acting(source, fun) do
    before = Process.put(@actor, source)

    try do
      fun.()
    after
      if before, do: Process.put(@actor, before), else: Process.delete(@actor)
    end
  end

  @doc "The source that acts now, or nil."
  def actor do
    case Process.get(@actor) do
      nil -> nil
      source -> source.()
    end
  end

  ## Who listens

  @doc """
  The listening blocks of the section `key`: `position => {radius, only}`,
  `only` nil or `:entity_die` for a catalyst, which no event but a death
  concerns (`catalyst/1`). The same map again costs one comparison.
  """
  def section(key, blocks) do
    index = Process.get(@index) || %{cells: %{}, moving: %{}, sections: %{}}
    known = Map.get(index.sections, key, %{})

    unless known === blocks do
      gone = for {position, ear} <- known, blocks[position] != ear, do: {position, ear}
      new = for {position, ear} <- blocks, known[position] != ear, do: {position, ear}

      cells =
        Enum.reduce(gone, index.cells, fn {position, {r, _}}, acc ->
          forget(acc, {key, position}, reached(position, r))
        end)

      cells =
        Enum.reduce(new, cells, fn {position, {r, only}}, acc ->
          add(acc, {{key, position}, position, r * r, only}, reached(position, r))
        end)

      sections =
        if blocks == %{},
          do: Map.delete(index.sections, key),
          else: Map.put(index.sections, key, blocks)

      put_index(%{index | cells: cells, sections: sections})
    end

    :ok
  end

  @doc "The sections with listening blocks."
  def sections do
    case Process.get(@index) do
      nil -> []
      %{sections: sections} -> Map.keys(sections)
    end
  end

  @doc """
  `ref` listens from `at` within `radius` blocks, there from now on if it did
  elsewhere: for good, or until it said nothing for `silence` ticks (it died,
  left the group or is no longer simulated).
  """
  def listen(ref, {x, y, z}, radius, silence \\ nil) do
    index = Process.get(@index) || %{cells: %{}, moving: %{}, sections: %{}}
    place = {floor(x), floor(y), floor(z)}

    if silence,
      do: Process.put(@told, Map.put(Process.get(@told, %{}), ref, {tick(), silence}))

    moved = %{index | moving: Map.put(index.moving, ref, place)}

    # The cells it may reach from anywhere in its own, so a step within it
    # changes nothing but its place.
    case index.moving do
      %{^ref => ^place} ->
        :ok

      %{^ref => old} ->
        {before, near} = {home(old, radius), home(place, radius)}

        if before == near do
          Process.put(@index, moved)
          :ok
        else
          cells = forget(index.cells, ref, before)
          put_index(%{moved | cells: add(cells, {ref, nil, radius * radius, nil}, near)})
        end

      _ ->
        listener = {ref, nil, radius * radius, nil}
        put_index(%{moved | cells: add(index.cells, listener, home(place, radius))})
    end
  end

  @doc "The event `heard` is for `ref`, which listens with `listen/3`."
  def pass(ref, heard) do
    with %{moving: %{^ref => _}} <- Process.get(@index) do
      inbox = Process.get(@inbox, %{})
      {count, waiting} = Map.get(inbox, ref, {0, []})

      if count < @kept,
        do: Process.put(@inbox, Map.put(inbox, ref, {count + 1, [heard | waiting]}))
    end

    :ok
  end

  @doc "What `ref` heard since it last asked, in order."
  def heard(ref) do
    case Process.get(@inbox) do
      %{^ref => {_, waiting}} = inbox ->
        Process.put(@inbox, Map.delete(inbox, ref))
        Enum.reverse(waiting)

      _ ->
        []
    end
  end

  @doc "`ref` listens no longer."
  def unlisten(ref) do
    heard(ref)

    with %{^ref => _} = told <- Process.get(@told) do
      if map_size(told) == 1,
        do: Process.delete(@told),
        else: Process.put(@told, Map.delete(told, ref))
    end

    with %{moving: %{^ref => _} = moving} = index <- Process.get(@index) do
      cells =
        for {cell, near} <- index.cells,
            near = List.keydelete(near, ref, 0),
            near != [],
            into: %{},
            do: {cell, near}

      put_index(%{index | cells: cells, moving: Map.delete(moving, ref)})
    end

    :ok
  end

  @doc """
  The columns a listener reaches into, `%{section => chunks}`: where what
  moves is worth following (`Valimc.World.Footsteps`).
  """
  def columns do
    case Process.get(@index) do
      nil ->
        %{}

      %{columns: columns} ->
        columns

      index ->
        columns =
          for({cx, _, cz} <- Map.keys(index.cells), do: {cx, cz})
          |> Enum.uniq()
          |> Enum.group_by(&Grid.region_key/1)
          |> Map.new(fn {key, chunks} -> {key, MapSet.new(chunks)} end)

        Process.put(@index, Map.put(index, :columns, columns))
        columns
    end
  end

  @doc "The source an entry of an entity store is (`Valimc.Entity.Store`)."
  def source(%{entity: e} = entry) do
    source = %{
      uuid: e.uuid,
      kind: kind(entry),
      id: e.entity_id,
      player: player(entry),
      spectator: false,
      careful: false,
      dampens: dampens?(entry)
    }

    # `VibrationInfo.getProjectileOwner`.
    with %{body: %{type: type, data: %{owner: %{uuid: uuid} = owner}}} <- entry,
         true <-
           Valimc.Entity.Projectile.projectile?(type) or type == Valimc.Entity.FishingHook.type() do
      Map.put(source, :owner, {if(owner[:player], do: :player, else: :mob), uuid})
    else
      _ -> source
    end
  end

  @doc "The source a hit's `attacker` is, or nil."
  def attacker(%{uuid: <<_::128>> = uuid, entity_id: id} = attacker) do
    player = attacker[:player] == true

    %{
      uuid: uuid,
      kind: attacker[:type] || "minecraft:player",
      id: id,
      player: if(player, do: uuid),
      spectator: false,
      careful: false,
      dampens: attacker[:type] == "minecraft:warden"
    }
  end

  def attacker(_attacker), do: nil

  defp kind(%{body: %{type: type}}), do: type
  defp kind(%{kind: :item}), do: "minecraft:item"
  defp kind(_entry), do: "minecraft:experience_orb"

  # `SculkShriekerBlockEntity.tryGetPlayer`: a projectile's owner, an item's
  # thrower; a rider's own steps are its vehicle's.
  defp player(%{body: %{data: %{owner: %{player: true, uuid: uuid}}}}), do: uuid
  defp player(%{kind: :item, motion: %{thrower: uuid}}), do: uuid

  # A boat's first passenger has the paddles; nobody steers a minecart.
  defp player(%{body: %{type: type, passengers: [{uuid, _, :player} | _]}}),
    do: if(Valimc.Entity.Boat.boat?(type), do: uuid)

  # The driver of a horse steers it.
  defp player(%{body: %Valimc.Entity.NativeBody{players: [{uuid, _, _} | _]} = body}),
    do: if(Valimc.Entity.Body.driven?(body), do: uuid)

  defp player(_entry), do: nil

  defp dampens?(%{kind: :item, stack: %{item_id: id}}), do: MapSet.member?(wool(), id)
  defp dampens?(%{body: %{type: "minecraft:warden"}}), do: true
  defp dampens?(_entry), do: false

  defp put_index(%{cells: cells}) when map_size(cells) == 0 do
    Process.delete(@index)
    :ok
  end

  defp put_index(index) do
    Process.put(@index, Map.delete(index, :columns))
    :ok
  end

  defp reached({x, y, z}, r), do: cells({x - r, y - r, z - r}, {x + r, y + r, z + r})

  defp home({x, y, z}, r) do
    {x, y, z} = {(x >>> 4) * 16, (y >>> 4) * 16, (z >>> 4) * 16}
    cells({x - r, y - r, z - r}, {x + 15 + r, y + 15 + r, z + 15 + r})
  end

  defp cells({x0, y0, z0}, {x1, y1, z1}) do
    for x <- (x0 >>> 4)..(x1 >>> 4),
        y <- (y0 >>> 4)..(y1 >>> 4),
        z <- (z0 >>> 4)..(z1 >>> 4),
        do: {x, y, z}
  end

  defp add(cells, listener, reached),
    do:
      Enum.reduce(
        reached,
        cells,
        &Map.update(&2, &1, [listener], fn near -> [listener | near] end)
      )

  defp forget(cells, ref, reached) do
    Enum.reduce(reached, cells, fn cell, acc ->
      case List.keydelete(Map.get(acc, cell, []), ref, 0) do
        [] -> Map.delete(acc, cell)
        near -> Map.put(acc, cell, near)
      end
    end)
  end
end
