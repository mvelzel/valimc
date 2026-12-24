defmodule Valimc.Blocks.Redstone do
  @moduledoc """
  Redstone's components as the region owner meets them (VMC-047a). The Rust
  rules (`valimc_core::rules::power` and `components`) read
  `priv/physics/redstone.json` themselves (`RedstoneOracle facts`) and run
  every reaction; this module keeps what the owner starts them with and
  plays from them: the blocks a player's use reaches, the states whose
  block entities tick (daylight detectors), the sounds a run names by index
  (first appearance over the components, then those other blocks
  play, as the rules number them) and a
  note block's sound.
  """
  use Valimc.Data.Facts, "physics/redstone.json"
  import Bitwise, only: [<<<: 2]
  alias Valimc.Data.{Blocks, Float32}
  alias Valimc.Protocol.{CombatPackets, Packets, Wire}

  @sounds @facts["components"]
          |> Enum.flat_map(&Map.get(&1, "sounds", []))
          |> Enum.concat(@facts["plays"])
          |> Enum.uniq()
          |> List.to_tuple()

  @usable_kinds ~w(lever button door trapdoor gate note daylight repeater comparator)
  @usable for %{"block" => block, "kind" => kind} <- @facts["components"],
              kind in @usable_kinds,
              state <- Blocks.states(block),
              into: MapSet.new(Blocks.states("redstone_wire")),
              do: state

  # Candles go out by the owner (`Lightable`).
  @gusted for %{"block" => block, "kind" => kind} <- @facts["components"],
              kind in ~w(lever button door trapdoor gate bell),
              state <- Blocks.states(block),
              into: MapSet.new(),
              do: state

  @placed_by MapSet.new(
               Enum.flat_map(
                 ~w(tripwire_hook repeater comparator piston sticky_piston command_block
                    chain_command_block repeating_command_block creaking_heart
                    wither_skeleton_skull wither_skeleton_wall_skull),
                 &Enum.to_list(Blocks.states(&1))
               )
             )
  @checks for %{"block" => block, "kind" => kind} <- @facts["components"],
              kind in ~w(button plate weighted tripwire detector_rail),
              state <- Blocks.states(block),
              into: MapSet.new(),
              do: state
  @detectors Enum.to_list(Blocks.states("daylight_detector"))
  @note_block Blocks.id("note_block")
  @instruments Map.new(@facts["instruments"], &{&1["name"], &1})

  @sound_ids @facts["sound_ids"]

  @doc "The sound a run's index names (`minecraft:block.lever.click`)."
  def sound(index), do: elem(@sounds, index)

  @doc """
  The sound packet (`ClientboundSoundPacket`) of registered sound `name` from
  `source` (`"block"`, `"record"`) at `{x, y, z}` with `volume` and `pitch`.
  """
  def sound_packet(name, source, {x, y, z}, volume, pitch) do
    Packets.packet("sound", [
      Wire.varint(Map.fetch!(@sound_ids, name) + 1),
      Wire.varint(CombatPackets.source(source)),
      <<trunc(x * 8.0)::signed-32, trunc(y * 8.0)::signed-32, trunc(z * 8.0)::signed-32,
        volume::float-32, pitch::float-32, :rand.uniform(1 <<< 62)::signed-64>>
    ])
  end

  @doc "The sounds in the rules' order."
  def sounds, do: Tuple.to_list(@sounds)

  @doc "Whether a player's use of `state` reaches the rules (`useWithoutItem`)."
  def usable?(state), do: MapSet.member?(@usable, state)

  @doc "Whether a wind charge's burst may do something to `state` (`onExplosionHit`)."
  def gusted?(state), do: MapSet.member?(@gusted, state)

  @doc """
  Whether placing `state` runs its `setPlacedBy`: a tripwire hook calculates
  its line, a diode checks its input (VMC-048a), a piston whether to extend
  (VMC-048b); a creaking heart wakes by night (VMC-043m4), a wither
  skeleton skull may complete a wither (VMC-045b2b).
  """
  def placed_by?(state), do: MapSet.member?(@placed_by, state)

  @doc "The daylight detector states, whose block entities tick."
  def detectors, do: @detectors

  @doc "Whether a tick of `state`'s block checks the entities on it (plates, buttons, tripwire, detector rails)."
  def checks?(state), do: MapSet.member?(@checks, state)

  @doc """
  The states whose blocks an entity standing in them reaches: `checks?/1` and
  big dripleaves, which tilt under it (VMC-031d).
  """
  def contact_states,
    do: MapSet.to_list(@checks) ++ Enum.to_list(Blocks.states("big_dripleaf"))

  @doc """
  What redstone's contacts and checks see of a stored entity: its box and
  kind (`:living` for mobs, `:other` for items, orbs and objects).
  """
  def entity_box(%{kind: :item, entity: %{x: x, y: y, z: z}}),
    do: {{x - 0.125, y, z - 0.125}, {x + 0.125, y + 0.25, z + 0.125}, :other}

  def entity_box(%{kind: :orb, entity: %{x: x, y: y, z: z}}),
    do: {{x - 0.25, y, z - 0.25}, {x + 0.25, y + 0.5, z + 0.25}, :other}

  # A marker (VMC-051c2) sets nothing off.
  def entity_box(%{body: %{type: "minecraft:armor_stand", data: %{marker: true}}}), do: nil

  # Nor does what only commands make (VMC-051c3), or what hangs in an ominous
  # trial (`isIgnoringBlockTriggers`).
  def entity_box(%{body: %{type: "minecraft:" <> type}})
      when type in [
             "block_display",
             "item_display",
             "text_display",
             "interaction",
             "marker",
             "ominous_item_spawner"
           ],
      do: nil

  def entity_box(%{kind: kind, body: %{type: type}, entity: %{x: x, y: y, z: z}})
      when kind in [:mob, :object] do
    facts = Valimc.Data.EntityTypes.fetch(type)
    half = facts.width / 2

    {{x - half, y, z - half}, {x + half, y + facts.height, z + half},
     if(kind == :mob, do: :living, else: :other)}
  end

  def entity_box(_), do: nil

  @doc """
  A container's analog signal (`AbstractContainerMenu.getRedstoneSignalFromContainer`,
  VMC-048a): its fullness, each stack's count over its maximum (at most 99),
  averaged over its `size` slots and spread over 1..15, in vanilla's float
  arithmetic. `stacks` are the slots (`nil` empty), as `ItemStack`s or
  `{item name, count}`.
  """
  def container_signal(stacks, size) do
    total =
      Enum.reduce(stacks, 0.0, fn
        nil, acc ->
          acc

        {name, count}, acc ->
          add_fullness(acc, count, Valimc.Protocol.ItemStack.new(name, count))

        %Valimc.Protocol.ItemStack{count: count} = stack, acc ->
          add_fullness(acc, count, stack)
      end)

    fullness = Float32.round(total / size)
    # `Mth.lerpDiscrete(fullness, 0, 15)`.
    floor(Float32.round(fullness * 14)) + if(fullness > 0, do: 1, else: 0)
  end

  @doc """
  The analog signal of an owned container entry (VMC-048a): a chest's 27
  slots, a furnace's 3.
  """
  def entry_signal(%{rows: rows, slots: slots}),
    do: container_signal(Tuple.to_list(slots), rows * 9)

  def entry_signal(%{cooking: %{slots: slots}}),
    do: container_signal(Tuple.to_list(slots), tuple_size(slots))

  # A brewing stand's five (VMC-034o).
  def entry_signal(%{brewing: %{slots: slots}}),
    do: container_signal(Tuple.to_list(slots), tuple_size(slots))

  # A crafter's filled or disabled slots (`getRedstoneSignal`, VMC-032c6e).
  def entry_signal(%{kind: :crafter} = crafter), do: Valimc.Blocks.Crafter.signal(crafter)

  # A jukebox's disc's song (VMC-032c6a, `getComparatorOutput`).
  def entry_signal(%{kind: :jukebox, slots: {disc}}), do: Valimc.Blocks.Jukebox.comparator(disc)

  # A chiseled bookshelf's last slot touched, plus one (VMC-032c6b).
  def entry_signal(%{kind: :chiseled_bookshelf, last: last}),
    do: Valimc.Blocks.ChiseledBookshelf.signal(last)

  # A shelf's filled slots as bits, as a comparator behind it reads them
  # (VMC-032c6b; the rules give other sides 0).
  def entry_signal(%{kind: :shelf, slots: slots}),
    do:
      slots
      |> Tuple.to_list()
      |> Enum.with_index()
      |> Enum.reduce(0, fn
        {nil, _}, acc -> acc
        {_, slot}, acc -> Bitwise.bor(acc, Bitwise.bsl(1, slot))
      end)

  # Hoppers, droppers and dispensers (VMC-049a), and the other holders.
  # A lectern's page's progress through its book (VMC-032c6c).
  def entry_signal(%{kind: :lectern, slots: {book}, page: page}),
    do: if(book, do: Valimc.Blocks.Lectern.signal(book, page), else: 0)

  def entry_signal(%{kind: _, slots: slots}),
    do: container_signal(Tuple.to_list(slots), tuple_size(slots))

  def entry_signal(_), do: 0

  defp add_fullness(acc, count, stack) do
    max = min(99, Valimc.Protocol.ItemStack.max_stack_size(stack))
    Float32.round(acc + Float32.round(count / max))
  end

  @doc "Whether `state` is a note block."
  def note_block?(state), do: Blocks.block_id(state) == @note_block

  @doc """
  A note block's block event (`NoteBlock.triggerEvent`) at `state`: its
  instrument's sound and pitch (`getPitchFromNote` for a tunable one), or
  nil for a mob head's, which reads the head's block entity.
  """
  def note_sound(state) do
    with true <- note_block?(state),
         props = Map.new(Blocks.properties(state)),
         %{"custom" => false} = instrument <- @instruments[props["instrument"]] do
      pitch =
        if instrument["tunable"],
          do: Float32.round(:math.pow(2.0, (String.to_integer(props["note"]) - 12) / 12.0)),
          else: 1.0

      {instrument["sound"], pitch}
    else
      _ -> nil
    end
  end
end
