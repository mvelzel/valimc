defmodule Valimc.Player.Advancements.Checks do
  @moduledoc """
  The criteria a player's own tick checks (VMC-052c), and what they read of
  the player and the world.

  - **Inventory** (`inventory_changed`): the slots are compared with the ones
    checked last, one comparison of the same term while nothing changed. For
    each slot that differs the facts name the criteria its item can award.
  - **Location**: every 20 ticks, vanilla's interval, the biome at the player
    names its criteria; the structures and the block underfoot are read only
    while a criterion asks for them.
  - **Water** (`enter_block`): when the player's box reaches other blocks and
    a criterion listens, those of the box.
  - **Effects** (`effects_changed`): when it has others than before.
  - **Levitation, falls and riding through lava**: from where they started,
    while they last.
  """
  alias Valimc.Data.{Blocks, EffectTypes, Grid}
  alias Valimc.Living.Armor
  alias Valimc.Player.Advancements
  alias Valimc.Player.Advancements.{Facts, Progress}
  alias Valimc.World.{Pois, View}

  @levitation EffectTypes.id("levitation")
  @water Blocks.id("water")
  @water_states Enum.to_list(Blocks.states("water"))
  @interval 20
  # The player inventory without its crafting grid and result.
  @slots 5..45

  @doc "What a login's checks start from: every held stack is a change."
  def new,
    do: %{
      ticks: 0,
      slots: %{},
      effects: [],
      box: nil,
      levitating: nil,
      falling: nil,
      exploded: nil,
      lava: nil
    }

  @doc "The checks of one player tick."
  def tick(state) do
    state
    |> inventory()
    |> location()
    |> water()
    |> effects()
    |> levitation()
    |> falling()
    |> lava()
    |> Advancements.test(Facts.listeners(:tick), %{})
  end

  defp checks(%{advancements_view: %{checks: checks}}), do: checks

  defp put(%{advancements_view: view} = state, changes),
    do: %{state | advancements_view: %{view | checks: Map.merge(view.checks, changes)}}

  ## Inventory

  @doc "The inventory's criteria, when its slots are others than those looked at last."
  def inventory(%{inventory: %{slots: slots}} = state) do
    seen = checks(state).slots

    if slots == seen do
      state
    else
      changed = for slot <- @slots, Map.get(slots, slot) != Map.get(seen, slot), do: slots[slot]
      state = put(state, %{slots: slots})
      if changed == [], do: state, else: changed(state, slots, changed)
    end
  end

  defp changed(state, slots, changed) do
    held = for {slot, stack} <- slots, slot in @slots, do: stack
    event = %{items: held, slots: length(held)}
    state = Advancements.test(state, Facts.inventory_listeners(), event)

    changed
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.item_id)
    |> Enum.reduce(state, fn stack, state ->
      Advancements.test(state, Facts.item_listeners(stack.item_id), %{items: [stack]})
    end)
  end

  ## Where the player is

  defp location(state) do
    ticks = checks(state).ticks + 1

    if ticks < @interval do
      put(state, %{ticks: ticks})
    else
      player = state.player

      biomes =
        case biome(player.dimension, cell(player)) do
          nil -> []
          id -> Facts.biome_listeners(id)
        end

      state
      |> put(%{ticks: 0})
      |> Advancements.test(biomes, %{})
      |> Advancements.test(Facts.location_listeners(), %{})
    end
  end

  defp water(%{player: player} = state) do
    box = box(player)

    if box == checks(state).box do
      state
    else
      state = put(state, %{box: box})
      {x0, y0, z0, x1, y1, z1} = box
      view = View.new(player.dimension)
      # Most are in none, and then nobody has to ask who listens.
      if View.any?(view, {x0, y0, z0}, {x1, y1, z1}, @water_states),
        do: in_water(state, box),
        else: state
    end
  end

  defp in_water(%{player: player} = state, box) do
    progress = Advancements.progress(state)

    listeners =
      for {id, name, [{:blocks, {:state, blocks, _}}]} = listener <-
            Facts.listeners(:enter_block),
          MapSet.member?(blocks, @water),
          Progress.listens?(progress, id, name),
          do: listener

    case listeners != [] && Enum.find(read(player.dimension, box), &water?/1) do
      state_id when is_integer(state_id) ->
        Advancements.test(state, listeners, %{blocks: state_id})

      _ ->
        state
    end
  end

  defp water?(state), do: state != nil and Blocks.block_id(state) == @water

  # The blocks a player's body is in.
  defp box(%{x: x, y: y, z: z}) do
    {floor(x - 0.29999), floor(y + 0.00001), floor(z - 0.29999), floor(x + 0.29999),
     floor(y + 1.49999), floor(z + 0.29999)}
  end

  defp read(dimension, {x0, y0, z0, x1, y1, z1}) do
    positions = for x <- x0..x1, y <- y0..y1, z <- z0..z1, do: {x, y, z}
    View.blocks(View.new(dimension), positions)
  end

  ## Effects

  defp effects(%{player: %{living: %{effects: effects}}} = state) do
    ids = Map.keys(effects)

    if ids == checks(state).effects do
      state
    else
      state
      |> put(%{effects: ids})
      |> Advancements.test(Facts.listeners(:effects_changed), %{effects: effects})
    end
  end

  ## Levitation and falls

  defp levitation(%{player: player} = state) do
    start = checks(state).levitating

    cond do
      not is_map_key(player.living.effects, @levitation) ->
        if start == nil, do: state, else: put(state, %{levitating: nil})

      start == nil ->
        put(state, %{levitating: position(player)})

      true ->
        Advancements.test(state, Facts.listeners(:levitation), %{distance: from(start, player)})
    end
  end

  # `trackStartFallingPosition` and `resetFallDistance`.
  defp falling(%{player: player} = state) do
    checks = checks(state)
    falls = player.motion.fall_distance > 0.0

    cond do
      falls and checks.falling == nil ->
        state = put(state, %{falling: position(player), exploded: nil})

        case checks.exploded do
          {{_, y, _} = impact, cause} when y <= player.y ->
            event = %{distance: from(impact, player), cause: cause}
            Advancements.test(state, Facts.listeners(:fall_after_explosion), event)

          _ ->
            state
        end

      not falls and checks.falling != nil ->
        start = checks.falling
        state = put(state, %{falling: nil})

        if player.living.health.value > 0,
          do:
            Advancements.test(state, Facts.listeners(:fall_from_height), %{
              start_position: start,
              distance: from(start, player)
            }),
          else: state

      true ->
        state
    end
  end

  # `trackEnteredOrExitedLavaOnVehicle`.
  defp lava(%{player: player} = state) do
    start = Map.get(checks(state), :lava)

    case Map.get(player, :vehicle) do
      %{lava: true} when start == nil ->
        put(state, %{lava: position(player)})

      %{lava: true} ->
        event = %{distance: from(start, player)}
        Advancements.test(state, Facts.listeners(:ride_entity_in_lava), event)

      _ ->
        if start == nil, do: state, else: put(state, %{lava: nil})
    end
  end

  @doc """
  An explosion of `cause` (an entity's facts) threw the player off from
  `impact`, the player's own feet when it burst
  (`ServerPlayer.setIgnoreFallDamageFromCurrentImpulse`): the fall that
  follows is `fall_after_explosion`'s.
  """
  def exploded(state, impact, cause) do
    state
    |> Map.put(:advancements_view, Advancements.view(state))
    |> put(%{exploded: {impact, cause}})
  end

  defp from({x, y, z}, player), do: {x - player.x, y - player.y, z - player.z}
  defp position(%{x: x, y: y, z: z}), do: {x, y, z}
  defp cell(%{x: x, y: y, z: z}), do: {floor(x), floor(y), floor(z)}

  ## What the tests read

  @doc "The session's player as an entity (`Valimc.Player.Advancements.Predicate`)."
  def player(%{player: player} = state) do
    %{
      type: "minecraft:player",
      position: position(player),
      dimension: player.dimension,
      baby: false,
      equipment: Armor.equipment(state.inventory),
      on_ground: player.motion.on_ground,
      # `getOnPos`: what is just below its feet.
      stepping_on: {floor(player.x), floor(player.y - 1.0e-5), floor(player.z)},
      vehicle: vehicle(player)
    }
  end

  defp vehicle(%{vehicle: %{type: type, position: position}} = player),
    do: %{type: type, position: position, dimension: player.dimension, baby: false}

  defp vehicle(_player), do: nil

  @doc "The state at a block of `dimension`, or nil where it cannot be read."
  def block(dimension, position) do
    case View.fetch(View.new(dimension), position) do
      {:ok, state} -> state
      :error -> nil
    end
  end

  @doc "The biome id at a block of `dimension`, or nil where it cannot be read."
  def biome(dimension, position) do
    case View.biome(View.new(dimension), position) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  @doc """
  Whether a piece of a structure of `names` holds `position`, from the starts
  the player's group keeps with its chunks.
  """
  def structure?(dimension, {x, _, z} = position, names) do
    key = Grid.section(dimension, Grid.chunk_key(x, z))
    {^dimension, section} = Grid.split_section(key)

    Valimc.Player.Host.inline(fn group ->
      case group do
        %{dimension: ^dimension, sections: %{^section => %{resource: %{structures: kept}}}} ->
          {Pois.in_structure?(%{structures: kept}, position, names), group}

        _ ->
          {false, group}
      end
    end) == {:ok, true}
  end
end
