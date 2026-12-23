defmodule Valimc.World.Section.Sculk do
  @moduledoc """
  A section's sculk that listens (VMC-051e): the vibration listeners of its
  sensors and shriekers and the charges its catalysts spread, as their block
  entities keep them.

  `state.sculk` holds each block as `%{kind:, entry:, ear:, frequency:,
  warning:, cursors:, saved:}`: the block entity it was read from, its listener
  (`Valimc.World.Vibrations`; nil for a catalyst), the last frequency a sensor
  heard, a shrieker's warning level, a catalyst's charges and whether the block
  entity has it all. `busy` names
  those with something to do: the group ticks no other
  (`Valimc.World.Listening`). What changes is written back to the block entity
  when the block has nothing more to do, and every second
  until then.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Blocks, GameEvents, Grid, NBT}
  alias Valimc.World.{BlockEntities, Tickets, Vibrations}
  alias Valimc.World.Section.Rules

  @sensor Types.type_named("minecraft:sculk_sensor")
  @calibrated Types.type_named("minecraft:calibrated_sculk_sensor")
  @shrieker Types.type_named("minecraft:sculk_shrieker")
  @catalyst Types.type_named("minecraft:sculk_catalyst")
  @kinds %{
    @sensor => :sensor,
    @calibrated => :calibrated,
    @shrieker => :shrieker,
    @catalyst => :catalyst
  }
  @types Map.keys(@kinds)

  # Every state of the four blocks, which almost no changed cell holds.
  @states for name <- ~w(sculk_sensor calibrated_sculk_sensor sculk_shrieker sculk_catalyst),
              do: Blocks.states(name)
  @first @states |> Enum.map(&Enum.min/1)
  @last @states |> Enum.map(&Enum.max/1)
  @ranges Enum.zip(@first, @last)
  is_sculk =
    for {first, last} <- @ranges, reduce: false do
      acc -> quote do: unquote(acc) or var!(state) in unquote(first)..unquote(last)
    end

  defguardp sculk?(state) when is_integer(state) and unquote(is_sculk)

  @shrieking for state <- Blocks.states("sculk_shrieker"),
                 {"shrieking", "true"} in Blocks.properties(state),
                 into: %{},
                 do: {state, {"can_summon", "true"} in Blocks.properties(state)}
  @inactive for name <- ~w(sculk_sensor calibrated_sculk_sensor),
                state <- Blocks.states(name),
                {"sculk_sensor_phase", "inactive"} in Blocks.properties(state),
                into: MapSet.new(),
                do: state
  # The cell a calibrated sensor compares with and the side it reads.
  @behind for state <- Blocks.states("calibrated_sculk_sensor"),
              {"facing", facing} <- Blocks.properties(state),
              into: %{},
              do:
                {state,
                 Map.fetch!(
                   %{
                     "north" => {{0, 0, 1}, 3},
                     "south" => {{0, 0, -1}, 2},
                     "west" => {{1, 0, 0}, 5},
                     "east" => {{-1, 0, 0}, 4}
                   },
                   facing
                 )}
  @resonators for id <-
                    Valimc.Protocol.Data.tags()["minecraft:block"][
                      "minecraft:vibration_resonators"
                    ],
                  state <- Blocks.states(Blocks.name(id)),
                  into: MapSet.new(),
                  do: state

  # A listening block's events of its own cell that a sensor ignores.
  @own [:block_place, :block_destroy]
  @save_every 20

  ## Blocks

  @doc """
  Default block entities for the sculk that appeared with `changes` (`position
  => block`): without one nothing would know it listens.
  """
  def born(entities, changes) do
    new =
      for {position, block} <- changes,
          sculk?(block),
          BlockEntities.live(entities, position, block) == nil,
          type = Types.type_id(block),
          into: %{},
          do: {position, {type, default(type)}}

    if new == %{} do
      entities
    else
      case BlockEntities.add(entities, new) do
        {:ok, entities} -> entities
        {:error, _} -> entities
      end
    end
  end

  defp default(type) do
    {:ok, nbt} = BlockEntities.encode_nbt(write(fresh(Map.fetch!(@kinds, type), {0, 0, 0})))
    nbt
  end

  @doc """
  Shriekers that stopped shrieking with `changes`, by their tick or because
  they went: they answer at the end of the group's tick.
  """
  def stopped(%{sculk: %{blocks: blocks}} = state, _changes, _previous) when blocks == %{},
    do: state

  def stopped(%{sculk: sculk} = state, changes, previous) do
    stopped =
      for {position, block} <- changes,
          summons = Map.get(@shrieking, previous[position]),
          summons != nil and not is_map_key(@shrieking, block),
          %{warning: warning} when warning > 0 <- [sculk.blocks[position]],
          do: {position, summons, warning}

    if stopped == [],
      do: state,
      else: %{state | sculk: %{sculk | stopped: stopped ++ sculk.stopped}}
  end

  @doc "The section with its sculk as its block entities have it, which costs nothing while they stay."
  def sync(%{block_entities: %{entries: entries}, sculk: %{seen: seen}} = state)
      when entries === seen,
      do: state

  def sync(%{block_entities: %{entries: entries}, sculk: sculk} = state) do
    blocks =
      for {position, %{type: type} = entry} <- entries, type in @types, into: %{} do
        case sculk.blocks do
          %{^position => %{entry: ^entry} = block} -> {position, block}
          _ -> {position, read(position, entry)}
        end
      end

    ears = for {position, block} <- blocks, into: %{}, do: {position, ear(block)}
    ears = if ears == sculk.ears, do: sculk.ears, else: ears
    busy = for {position, block} <- blocks, busy?(block), into: MapSet.new(), do: position

    frequencies =
      for {position, %{frequency: n}} when n > 0 <- blocks, into: %{}, do: {position, n}

    sculk = %{
      sculk
      | seen: entries,
        blocks: blocks,
        ears: ears,
        busy: busy,
        frequencies:
          if(frequencies == sculk.frequencies, do: sculk.frequencies, else: frequencies)
    }

    %{state | sculk: sculk}
  end

  # What `GameEvents.section/2` indexes: a catalyst hears nothing but deaths.
  defp ear(%{kind: :catalyst}), do: {8, :entity_die}
  defp ear(%{ear: %{radius: radius}}), do: {radius, nil}

  defp busy?(%{ear: nil, cursors: cursors}), do: cursors != []
  defp busy?(%{ear: ear}), do: Vibrations.busy?(ear)

  @doc "The section with `block`, changed, at `position`."
  def put(%{sculk: sculk} = state, position, block) do
    block = %{block | saved: false}

    busy =
      if busy?(block),
        do: MapSet.put(sculk.busy, position),
        else: MapSet.delete(sculk.busy, position)

    %{state | sculk: %{sculk | blocks: Map.put(sculk.blocks, position, block), busy: busy}}
  end

  @doc """
  What sculk did since the last save, in its block entities: of the blocks at
  rest, and of all of them every second and as the section is saved whole
  (`:all`).
  """
  def save(%{sculk: sculk} = state, now) do
    all? = now == :all or rem(now, @save_every) == 0

    changed =
      for {position, %{entry: entry} = block} <- sculk.blocks,
          not block.saved,
          all? or not MapSet.member?(sculk.busy, position),
          do: {position, entry, block}

    Enum.reduce(changed, state, fn {position, entry, block}, acc ->
      keep(acc, position, entry, block)
    end)
  end

  defp keep(state, position, entry, block) do
    with {:ok, entities} <-
           BlockEntities.write(state.block_entities, position, entry.type, write(block)) do
      sculk = state.sculk
      block = %{block | entry: entities.entries[position], saved: true}
      blocks = Map.put(sculk.blocks, position, block)

      %{
        state
        | block_entities: entities,
          sculk: %{sculk | seen: entities.entries, blocks: blocks}
      }
    else
      _ -> state
    end
  end

  ## Compounds

  defp fresh(kind, {x, y, z}) do
    at = {x + 0.5, y + 0.5, z + 0.5}

    ear =
      case kind do
        :sensor -> Vibrations.new(at, 8, :vibrations)
        :calibrated -> Vibrations.new(at, 16, :vibrations)
        :shrieker -> Vibrations.new(at, 8, :shrieker)
        :catalyst -> nil
      end

    %{kind: kind, entry: nil, ear: ear, frequency: 0, warning: 0, cursors: [], saved: true}
  end

  defp read(position, %{type: type, nbt: nbt} = entry) do
    {:ok, {:compound, fields}} = NBT.read(nbt)
    block = fresh(Map.fetch!(@kinds, type), position)

    %{
      block
      | entry: entry,
        ear: block.ear && listener(block.ear, fields["listener"]),
        frequency: int(fields["last_vibration_frequency"], 0, 0..15),
        warning: int(fields["warning_level"], 0, 0..4),
        cursors: cursors(fields["cursors"])
    }
  end

  defp write(%{kind: :catalyst, cursors: cursors}),
    do: {:compound, %{"cursors" => NBT.list(Enum.map(cursors, &cursor_tag/1))}}

  defp write(%{kind: :shrieker} = block),
    do:
      {:compound,
       %{"warning_level" => {:int, block.warning}, "listener" => listener_tag(block.ear)}}

  defp write(block),
    do:
      {:compound,
       %{
         "last_vibration_frequency" => {:int, block.frequency},
         "listener" => listener_tag(block.ear)
       }}

  # `VibrationSystem.Data`.
  defp listener_tag(ear) do
    selector =
      case ear.candidate do
        nil -> %{"tick" => {:long, -1}}
        {vibration, tick} -> %{"tick" => {:long, tick}, "event" => vibration_tag(vibration)}
      end

    fields = %{"event_delay" => {:int, ear.delay}, "selector" => {:compound, selector}}

    {:compound,
     if(ear.current, do: Map.put(fields, "event", vibration_tag(ear.current)), else: fields)}
  end

  defp listener(ear, {:compound, fields}) do
    candidate =
      with {:compound, %{"event" => event} = selector} <- fields["selector"],
           %{} = vibration <- vibration(event),
           {:long, tick} <- selector["tick"],
           do: {vibration, tick},
           else: (_ -> nil)

    %{
      ear
      | candidate: candidate,
        current: vibration(fields["event"]),
        delay: int(fields["event_delay"], 0, 0..64)
    }
  end

  defp listener(ear, _), do: ear

  defp vibration_tag(%{event: event, at: {x, y, z}, distance: distance, source: source}) do
    fields = %{
      "game_event" => {:string, "minecraft:#{event}"},
      "distance" => NBT.float(distance),
      "pos" => NBT.list(for v <- [x, y, z], do: NBT.double(v))
    }

    {:compound,
     case source do
       nil ->
         fields

       %{uuid: uuid, player: player} ->
         fields = Map.put(fields, "source", {:int_array, uuid})

         if player && player != uuid,
           do: Map.put(fields, "projectile_owner", {:int_array, player}),
           else: fields
     end}
  end

  # Its source after a restart is known by its uuid alone: a player's, or the
  # projectile's or item's of one.
  defp vibration({:compound, fields}) do
    with {:string, name} <- fields["game_event"],
         event when event != nil <- GameEvents.named(name),
         {:float, <<distance::float-32>>} when distance >= 0 and distance <= 64 <-
           fields["distance"],
         {:list, {:double, [<<x::float-64>>, <<y::float-64>>, <<z::float-64>>]}} <-
           fields["pos"] do
      source =
        with {:int_array, <<uuid::binary-16>>} <- fields["source"] do
          player =
            case fields["projectile_owner"] do
              {:int_array, <<owner::binary-16>>} -> owner
              _ -> uuid
            end

          %{
            uuid: uuid,
            kind: nil,
            id: nil,
            player: player,
            spectator: false,
            careful: false,
            dampens: false
          }
        else
          _ -> nil
        end

      %{event: event, at: {x, y, z}, distance: distance, source: source}
    else
      _ -> nil
    end
  end

  defp vibration(_), do: nil

  @faces ~w(down up north south west east)
  @bits Map.new(Enum.with_index(@faces), fn {name, bit} -> {name, Bitwise.bsl(1, bit)} end)

  defp cursor_tag({{x, y, z}, faces, charge, update, decay}) do
    fields = %{
      "pos" => {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>},
      "charge" => {:int, charge},
      "decay_delay" => {:int, decay},
      "update_delay" => {:int, update}
    }

    {:compound,
     if faces do
       names = for name <- @faces, Bitwise.band(faces, @bits[name]) != 0, do: {:string, name}
       Map.put(fields, "facings", NBT.list(names))
     else
       fields
     end}
  end

  defp cursors({:list, {:compound, cursors}}) do
    for fields <- Enum.take(cursors, 32),
        {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>} <- [fields["pos"]] do
      faces =
        case fields["facings"] do
          {:list, {:string, names}} ->
            Enum.reduce(names, 0, &Bitwise.bor(&2, Map.get(@bits, &1, 0)))

          {:list, _} ->
            0

          _ ->
            nil
        end

      {{x, y, z}, faces, int(fields["charge"], 0, 0..1000),
       int(fields["update_delay"], 0, 0..2_147_483_647), int(fields["decay_delay"], 1, 0..1)}
    end
  end

  defp cursors(_), do: []

  defp int({:int, value}, default, range), do: if(value in range, do: value, else: default)
  defp int(_, default, _range), do: default

  ## Hearing

  @doc """
  The block at `position` after the event `heard`, read with the section as
  its group enters it: the section, or `{:avoided, section}` where a sneaking
  source kept a sensor from hearing it.
  """
  def hear(state, position, heard) do
    with %{ear: %{} = ear} = block <- state.sculk.blocks[position],
         %{} = vibration <- Vibrations.hears(ear, heard),
         current when sculk?(current) <- read_block(state, position),
         true <- accepts?(state, position, block.kind, current, heard),
         false <- Vibrations.occluded?(heard.at, ear.position, &Rules.hopper_block(state, &1)) do
      put(state, position, %{block | ear: Vibrations.offer(ear, vibration, heard.tick)})
    else
      :avoided ->
        if state.sculk.blocks[position].kind == :shrieker, do: state, else: {:avoided, state}

      _ ->
        state
    end
  end

  # `SculkShriekerBlockEntity.VibrationUser.canReceiveVibration`.
  defp accepts?(_state, _position, :shrieker, current, heard),
    do: not is_map_key(@shrieking, current) and heard.source != nil and heard.source.player != nil

  defp accepts?(state, position, kind, current, heard) do
    frequency = GameEvents.frequency(heard.event)

    not (heard.event in @own and cell(heard.at) == position) and frequency != 0 and
      MapSet.member?(@inactive, current) and
      (kind == :sensor or tuned?(state, position, current, frequency))
  end

  # A calibrated sensor hears what the signal at its back names, if any.
  defp tuned?(state, {x, y, z}, current, frequency) do
    {{dx, dy, dz}, side} = Map.fetch!(@behind, current)

    case Rules.rule_run(state, %{actions: [{:signal, {x + dx, y + dy, z + dz}, side}]}) do
      {_, %{results: [signal]}} -> signal == 0 or signal == frequency
      _ -> true
    end
  end

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  @doc """
  An entity stands on the block at `position` (`SculkSensorBlock.stepOn`): a
  sensor's vibration whatever is between them. `:shrieker` for one, which
  shrieks at once (`SculkShriekerBlock.stepOn`).
  """
  def step(state, position, source, at, now) do
    heard = %{event: :step, at: centre(position), source: nil, block: nil, tick: now}

    case state.sculk.blocks[position] do
      %{kind: :shrieker} ->
        :shrieker

      %{ear: %{} = ear, kind: kind} = block ->
        with current when sculk?(current) <- read_block(state, position),
             true <- accepts?(state, position, kind, current, heard) do
          ear = Vibrations.offer(ear, Vibrations.forced(ear, :step, at, source), now)
          put(state, position, %{block | ear: ear})
        else
          _ -> state
        end

      _ ->
        state
    end
  end

  ## Work

  @doc "Whether the chunks around a block tick, without which a vibration waits before it arrives."
  def simulated?(%{tickets: tickets}, {x, _, z}),
    do: Tickets.simulated?(tickets, Grid.chunk_key(x, z))

  @doc "The vibration that started for the block at `position`, shown to those near it."
  def show(state, position, %{at: {x, _, z} = at, distance: distance}) do
    packet = Vibrations.particle(at, {:block, position}, floor(distance))
    key = Grid.section(state.dimension, Grid.chunk_key(floor(x), floor(z)))
    Valimc.World.publish(key, {:sound, at, 32.0, packet})
  end

  @doc """
  The sensor at `position` receives `vibration` (`SculkSensorBlock.activate`):
  `{state, heard}`, `heard` nil while the section cannot change its blocks,
  else whether it clicked.
  """
  def sense(state, position, vibration) do
    %{ear: ear} = block = state.sculk.blocks[position]
    frequency = GameEvents.frequency(vibration.event)
    power = Vibrations.strength(ear, vibration.at)

    case Rules.rule_run(state, %{actions: [{:sense, position, power, frequency}]}) do
      {_, nil} ->
        {state, nil}

      {state, %{results: [clicked]}} ->
        block = %{block | ear: Vibrations.received(ear)}
        block = if clicked == 1, do: %{block | frequency: frequency}, else: block
        state = put(state, position, block)

        {if(clicked == 1,
           do: put_in(state.sculk.frequencies[position], frequency),
           else: state
         ), clicked == 1}
    end
  end

  @doc "The amethyst beside the sensor at `position`, which answers what it heard (`tryResonateVibration`)."
  def resonators(state, {x, y, z}) do
    for {dx, dy, dz} <- [{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}],
        at = {x + dx, y + dy, z + dz},
        block = Rules.hopper_block(state, at),
        MapSet.member?(@resonators, block),
        do: {at, block}
  end

  @doc "Whether the shrieker at `position` stands silent, and whether it may summon."
  def silent(state, position) do
    case read_block(state, position) do
      current when sculk?(current) ->
        cond do
          is_map_key(@shrieking, current) -> nil
          true -> {:ok, {"can_summon", "true"} in Blocks.properties(current)}
        end

      _ ->
        nil
    end
  end

  @doc "The shrieker at `position` shrieks: `{state, whether it did}`."
  def shriek(state, position) do
    case Rules.rule_run(state, %{actions: [{:shriek, position}]}) do
      {state, %{results: [1]}} -> {state, true}
      {state, _} -> {state, false}
    end
  end

  @doc "The catalyst at `position` takes `charge` at `at` and blooms (`CatalystListener`)."
  def bloom(state, position, at, charge) do
    case state.sculk.blocks[position] do
      %{kind: :catalyst} = block ->
        state = put(state, position, %{block | cursors: charged(block.cursors, at, charge)})
        {state, _} = Rules.rule_run(state, %{actions: [{:bloom, position}]})
        state

      _ ->
        state
    end
  end

  # `SculkSpreader.addCursors`.
  defp charged(cursors, _at, charge) when charge <= 0 or length(cursors) >= 32, do: cursors

  defp charged(cursors, at, charge) do
    taken = min(charge, 1000)
    charged(cursors ++ [{at, nil, taken, 0, 1}], at, charge - taken)
  end

  @doc "A tick of the catalyst at `position` with charges (`SculkSpreader.updateCursors`)."
  def spread(state, position) do
    %{cursors: cursors} = block = state.sculk.blocks[position]
    actions = for(cursor <- cursors, do: {:cursor, cursor}) ++ [{:spread, position}]

    case Rules.rule_run(state, %{actions: actions}) do
      {state, %{cursors: left}} -> put(state, position, %{block | cursors: left})
      {state, nil} -> state
    end
  end

  @doc "The centre of a cell."
  def centre({x, y, z}), do: {x + 0.5, y + 0.5, z + 0.5}
end
