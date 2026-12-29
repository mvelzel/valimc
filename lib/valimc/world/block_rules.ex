defmodule Valimc.World.BlockRules do
  @moduledoc """
  Vanilla's block updates in a region (VMC-077m), run by the Rust rules engine
  that decoration shares (`valimc_core::rules`).

  After block changes in a region's storage the engine does what
  `Level.setBlock` starts: neighbour updates and shape updates in vanilla's
  orders, through a collecting updater with vanilla's chain limit. A shape
  that becomes air destroys its block (it leaves its fluid and drops its
  loot); a dependent block's due tick breaks it if it can no longer survive.
  The engine reads the cells of a section and its group's other sections
  (VMC-077j) and returns what it decided; each section commits its part.
  Updates stop at the group's edge: an update at a cell the group does not
  hold, or whose rule reads one, is dropped.

  Rules come from the shared rule modules, live play's survival facts
  (`priv/physics/support.json`) and decoration's shape facts, in that order;
  a state none models keeps its state. Water and lava flow in the same engine
  (VMC-031a, `priv/physics/fluids.json`): due fluid ticks, buckets and a
  generated chunk's post-processing marks are part of a run. Fire's tick
  (VMC-031c, `priv/physics/fire.json`) reads the weather, the biomes, the
  difficulty and the players of the run's `level`. Placement
  (`place/6`) comes from the placement facts (`priv/physics/placement.json`).
  """
  import Bitwise
  alias Valimc.{Native, Worldgen}
  alias Valimc.Data.{BlockFacts, Environment, TagFacts, Tags}
  alias Valimc.World.{Climate, Dimension}

  # What the rules build (`golem::Golem`): golems with their data, a wither
  # with the way it faces.
  @golems List.to_tuple(
            [{"minecraft:snow_golem", %{}}, {"minecraft:iron_golem", %{player_created: true}}] ++
              for(stage <- 0..3, do: {"minecraft:copper_golem", %{weather: stage}}) ++
              [{"minecraft:wither", 0.0}, {"minecraft:wither", 90.0}]
          )

  @doc "The native rules, parsed once per VM (the block facts are installed first)."
  def native do
    case :persistent_term.get({__MODULE__, :native}, nil) do
      nil ->
        :global.trans({__MODULE__, self()}, fn ->
          case :persistent_term.get({__MODULE__, :native}, nil) do
            nil ->
              BlockFacts.install!()
              rules = build(Tags.complete(Tags.current()))
              publish(rules)
              rules

            rules ->
              rules
          end
        end)

      rules ->
        rules
    end
  end

  @doc "The native rules for other `tags`; `publish/1` puts them in use."
  def build(tags) do
    {:ok, rules} = Native.rules_new(facts(tags))
    rules
  end

  def publish(rules), do: :persistent_term.put({__MODULE__, :native}, rules)

  # A block's `getLightDampening` (VMC-037q): the low bits of its state's
  # byte in the block facts' light column.
  defp dampening(block) do
    light =
      Valimc.Data.Facts.read!("registry/block_facts.json")["columns"]["light"]["states"]
      |> Base.decode16!(case: :lower)

    :binary.at(light, Valimc.Data.Blocks.default_state(block)) &&& 15
  end

  defp facts(tags) do
    %{
      "block_registry" => Valimc.Data.Blocks.native_facts(),
      "block_facts" => Worldgen.block_facts(tags),
      "support" => TagFacts.read!("worldgen/survival.json", tags),
      "shapes" => TagFacts.read!("worldgen/shapes.json", tags),
      "live_support" => TagFacts.read!("physics/support.json", tags),
      "fluids" => Valimc.Blocks.Fluids.native_facts(),
      "placement" => TagFacts.read!("physics/placement.json", tags),
      "redstone" => Valimc.Data.Facts.read!("physics/redstone.json"),
      "growth" => TagFacts.read!("physics/growth.json", tags),
      "transformers" => Valimc.Blocks.Transformers.native_facts(tags),
      "placers" => Valimc.Blocks.Transformers.placers(tags),
      "frosted_ice_dampening" => dampening("frosted_ice"),
      "ice_dampening" => dampening("ice"),
      "copper" => Valimc.Data.Facts.read!("physics/copper.json"),
      "fire" => fire_facts(tags),
      "biomes" => Climate.native(tags)
    }
  end

  # What burns, and what each dimension type's fires never go out on, in
  # `Dimension.code/1`'s order.
  defp fire_facts(tags) do
    infiniburn =
      for dimension <- Dimension.ids() do
        case Environment.dimension_type(Dimension.facts(dimension).type)["infiniburn"] do
          "#" <> tag -> tags["minecraft:block"][tag] || []
          names -> for "minecraft:" <> name <- List.wrap(names), do: Valimc.Data.Blocks.id(name)
        end
      end

    Map.put(Valimc.Data.Facts.read!("physics/fire.json"), "infiniburn", infiniburn)
  end

  # What a run that did nothing gives (`run/4`).
  @quiet Map.merge(
           Map.new(
             ~w(changes destroyed ticks fluid_ticks events sounds block_events primed dispensed
                signals outputs pistons pending_events executed pushes hidden drawn grown strikes
                raised golems fallen trails cursors)a,
             &{&1, []}
           ),
           %{quiet: true, results: [], toggles: [], stopped: nil, skipped: nil, updates: nil}
         )

  @doc """
  One engine run in a section's storage, reading across the stores of
  `siblings` (the group's other sections; `absent` lists their chunks not
  generated yet). `input` holds what starts it, each optional:

  - `changes`: `position => old state` for cells the owner just changed;
  - `actions`: `{:empty, position, fluid, retry, secondary}` (a bucket of a
    fluid source poured, then at `retry` or nil), `{:pickup, position}` (a
    bucket filled), `{:post, position}` (a post-processing mark),
    `{:bone_meal, position, face, corals?}`
    (clicked on face 0..5 or nil; `corals?` whether the biome beside it
    grows corals),
    `{:transform, position, tool, face}` (a tool's block transformer, its
    index in `Valimc.Blocks.Transformers`, from a clicked face 0..5),
    `{:enchant, position, placer}` (what an enchantment does with the block,
    `Valimc.Data.EnchantmentParts`), `{:trample, position}` (farmland trampled), `{:crack, position}` (brittle ice stepped on), `{:douse, position, melts}` (a
    burning body goes out in a cauldron or in powder snow, VMC-005f), `{:harvest, position}`
    (berries picked, VMC-039b), `{:shear, position, facing}` (shears on a
    full beehive or a pumpkin, carved toward direction index `facing`,
    VMC-039c), `{:edit, position, from, to, event}` (a mob
    eating a block, VMC-043c: `from` becomes `to`, or nil destroys it, after
    a break event of data `event`, or nil; `{:edit, ..., options}` with
    `:updates`, `:survives`, `:drops` and `:known_shape`, no update around it
    at all, VMC-054d), `{:ignite, position}` (fire set in an empty cell, or the campfire, candle or TNT there lit, VMC-031c: 1, or -1 for TNT that may
    not explode), `{:spark, position}` and `{:conduct, position}` (a
    lightning bolt's fire, and its strike on the block there, VMC-039d), and
    redstone's (VMC-047a) `{:use, position, facing, may_build?}` (a
    player's use; `facing` a horizontal direction index, 2..5),
    `:contacts` (the entities' contacts), `{:daylight, position}`,
    `{:page, position}`, `{:hit, position, power, arrow?}`,
    `{:placed, position}` (a tripwire hook's, diode's or command block's
    `setPlacedBy`),
    `{:disarm, position}`, `{:opened, position}` (VMC-032c7: a trapped
    chest's viewers changed), `{:heart, position, held?}` (VMC-043m4: a
    creaking heart looks at its block; 0 uprooted, 1 dormant, 2 awake, -1 no
    telling), `{:resin, position}` (it lets a clump of resin out), `{:gust, position}`
    (a wind charge's burst reaches a lever, button, door, trapdoor, fence
    gate or bell, VMC-043m5; 1 when that did something), `{:output_changed, position}` (VMC-048a: a block
    entity's `setChanged`, which comparators reading it hear), `{:ring,
    position, face}` (VMC-044e5: a bell rung by a proper hit on `face`, a
    direction index, or nil for its facing), `{:punch, position}` (a note
    block a player hits, VMC-005e), and sculk's (VMC-051e) `{:signal,
    position, side}` (the redstone signal there toward a direction index, its
    result), `{:sense, position, power, frequency}` (a sensor's vibration),
    `{:shriek, position}`, `{:bloom, position}`, and `{:spread, position}` (a
    catalyst's tick, spreading the charges of the `{:cursor, cursor}` actions
    just before it; its result how many of the run's `cursors` are its), and
    a command's (`steps.rs`): `{:step, position, state, planned, defined, how}`
    sets a block (1 when that changed the cell) with the command's flags:
    `planned` what the cell held when the command was planned, bit `i` of
    `defined` whether the command names the block's `i`-th property, and `how`
    a list of `:silent` (nothing hears of it), `:updates` (`UPDATE_ALL`),
    `:shaped` (the state takes its shape from its neighbours), `:not_planned`
    and `:not_emptied` (not where the cell is as planned, or where the planned
    block is gone by now), `:told` (the neighbours hear of the cell right
    after); and `{:settle, position, always?}` tells the
    neighbours of a cell a step changed, or of any;
  - `ticks`: due block ticks, `[{position, state}]` (a tick runs while the
    cell holds that state's block);
  - `fluid_ticks`: due fluid ticks, `[{position, fluid}]`;
  - `seed`: the level random's (`random_ticks/2`), else a fresh one;
  - `random`: the tick's random ticks after the fluid ticks (VMC-081g1),
    `%{speed:, mask:}`: `speed` draws in each section with randomly ticking
    cells of this section's chunks in `mask` (bit `z * 8 + x`);
  - `level`: the level around the run (`level/1`);
  - `options`: the level settings' bits (`Valimc.Blocks.Fluids.options/3`, 8 for the
    `tnt_explodes` game rule, and 16 for changes whose shapes are known, which only
    act for themselves);
  - `redstone`: `%{time:, day: {ticks, rain, thunder}, toggles: [{position,
    when}], entities: [{min, max, kind}], pending: [{position, block}],
    outputs: [{position, output}], containers: [{position, signal}],
    frames: [{position, facing, signal}]}`
    (`day` the overworld clock's ticks and the weather's levels, which
    daylight detectors read; `kind` `:other`, `:living` or `:arrow`;
    `pending` the owner's pending ticks the run may ask about; `outputs`
    the comparators' outputs and how many have each trapped chest open,
    `containers` the analog signals of the
    containers comparators may read, VMC-048a).

  Returns `%{changes: [{position, state}], destroyed: [{position, state,
  drops?, effects?}], ticks: [{position, block, delay, priority}], fluid_ticks:
  [{position, fluid, delay}], events: [{position, type, data}], results:
  [integer], sounds: [{{x, y, z}, sound, volume, pitch, actor?}],
  block_events: [{position, block, b0, b1}], primed: [position], golems:
  [{position, {type, data}}] (built of blocks, VMC-043m1), dispensed:
  [position] (dispensers and droppers whose tick fired, VMC-049a), signals:
  [{position, on?}] (what command blocks' neighbours give them, VMC-053r2), toggles:
  [{position, when}], outputs: [{position, output}], drawn: [{position,
  state}] (the random draws the owner ticks), grown: [position] (plants
  whose random tick grows what the generator grows), strikes: [{{x, z},
  random}] (the columns lightning struck in and the level random's state
  after each roll, VMC-039d), raised: [{position, layers}] (snow that grew
  under what stands on it), fallen: [{position, state, damage}] (blocks that
  began to fall, hurting by `damage` a block fallen, VMC-031d), trails:
  [{position, velocity, seconds, open?}] (eyeblossoms that turned), cursors:
  [{position, faces | nil, charge, update_delay, decay_delay}] (the catalysts'
  charges, VMC-051e), stopped: n, skipped: n, updates: n}` (`priority` a `TickPriority`, -3..3; `outputs` the
  comparators' outputs the run changed, nil for one gone; `effects?`: it
  breaks with particles and sound; `results`: one per action, see
  `live::Outcome::results`; `sound` an index into
  `Valimc.Blocks.Redstone.sounds/0`; the counts: updates dropped at the
  group's edge, past the chain limit and run); storage is not changed.
  """
  def run(%Valimc.World.Blocks{ref: ref}, siblings, input, absent) do
    changes = Map.get(input, :changes, %{})
    ticks = Map.get(input, :ticks, [])
    fluid_ticks = Map.get(input, :fluid_ticks, [])
    actions = Map.get(input, :actions, [])
    random = Map.get(input, :random)

    units =
      map_size(changes) + length(ticks) + length(fluid_ticks) + length(actions) +
        random_units(random)

    stores = for %Valimc.World.Blocks{ref: sibling} <- siblings, do: sibling

    packed = {
      pack(changes),
      pack(ticks),
      for(
        {{x, y, z}, fluid} <- fluid_ticks,
        into: <<>>,
        do: <<x::32-signed, y::32-signed, z::32-signed, fluid>>
      ),
      for(action <- actions, into: <<>>, do: pack_action(action)),
      Map.get(input, :options, 0),
      pack_redstone(Map.get(input, :redstone)),
      pack_random(random),
      level(Map.get(input, :level, %{})),
      Map.get(input, :seed) || seed()
    }

    args = [ref, stores, native(), absent, packed]

    {:ok,
     {{changed, destroyed, scheduled, fluid, events, results}, {stopped, skipped, updates},
      {sounds, block_events, primed, toggles, outputs, dispensed, signals},
      {kept, gone, pending, executed, pushes, hidden, golems},
      {drawn, grown, strikes, raised, fallen, trails, cursors}}} =
      case Native.dispatch(:block_updates, units, args) do
        # A cascade past the normal scheduler's budget runs again, dirty.
        {:error, :too_large} -> apply(Native, :block_updates_dirty, args)
        result -> result
      end

    # Most of a tick's runs do nothing: nothing is unpacked, and `quiet` says so.
    quiet =
      Enum.all?(
        [changed, destroyed, scheduled, fluid, events, sounds, block_events, primed, outputs] ++
          [dispensed, signals, kept, gone, pending, executed, pushes, hidden, golems, drawn] ++
          [grown, strikes, raised, fallen, trails, cursors],
        &(&1 == <<>>)
      )

    if quiet do
      %{
        @quiet
        | results: results,
          toggles: unpack_toggles(toggles),
          stopped: stopped,
          skipped: skipped,
          updates: updates
      }
    else
      %{
        quiet: false,
        changes:
          for(<<x::32-signed, y::32-signed, z::32-signed, s::16 <- changed>>, do: {{x, y, z}, s}),
        destroyed:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, s::16, flags::8 <- destroyed>>,
            do: {{x, y, z}, s, (flags &&& 1) == 1, (flags &&& 2) == 2}
          ),
        ticks:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, block::16, delay::32-signed,
              priority::8-signed <- scheduled>>,
            do: {{x, y, z}, block, delay, priority}
          ),
        fluid_ticks:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, kind::8, delay::32-signed <- fluid>>,
            do: {{x, y, z}, kind, delay}
          ),
        events:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, type::32-signed,
              data::32-signed <- events>>,
            do: {{x, y, z}, type, data}
          ),
        results: results,
        sounds:
          for(
            <<x::float-64, y::float-64, z::float-64, sound::16, volume::float-32, pitch::float-32,
              actor::8 <- sounds>>,
            do: {{x, y, z}, sound, volume, pitch, actor == 1}
          ),
        block_events:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, block::16, b0::32-signed,
              b1::32-signed <- block_events>>,
            do: {{x, y, z}, block, b0, b1}
          ),
        primed: for(<<x::32-signed, y::32-signed, z::32-signed <- primed>>, do: {x, y, z}),
        dispensed: for(<<x::32-signed, y::32-signed, z::32-signed <- dispensed>>, do: {x, y, z}),
        signals:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, on::8 <- signals>>,
            do: {{x, y, z}, on == 1}
          ),
        toggles: unpack_toggles(toggles),
        outputs:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, output::32-signed <- outputs>>,
            do: {{x, y, z}, if(output < 0, do: nil, else: output)}
          ),
        pistons:
          for(<<record::binary-size(40) <- kept>>, do: Valimc.Blocks.MovingPistons.unpack(record)) ++
            for(<<x::32-signed, y::32-signed, z::32-signed <- gone>>, do: {{x, y, z}, nil}),
        pending_events: unpack_events(pending),
        executed: unpack_events(executed),
        pushes:
          for(
            <<record::binary-size(40), progress::float-32, state::16, landed <- pushes>>,
            do:
              (
                {position, moving} = Valimc.Blocks.MovingPistons.unpack(record)
                {position, moving, progress, state, landed == 1}
              )
          ),
        hidden: for(<<x::32-signed, y::32-signed, z::32-signed <- hidden>>, do: {x, y, z}),
        drawn:
          for(<<x::32-signed, y::32-signed, z::32-signed, s::16 <- drawn>>, do: {{x, y, z}, s}),
        grown: for(<<x::32-signed, y::32-signed, z::32-signed <- grown>>, do: {x, y, z}),
        strikes: for(<<x::32-signed, z::32-signed, random::64 <- strikes>>, do: {{x, z}, random}),
        raised:
          for(<<x::32-signed, y::32-signed, z::32-signed, n::8 <- raised>>, do: {{x, y, z}, n}),
        golems:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, golem::8 <- golems>>,
            do: {{x, y, z}, elem(@golems, golem)}
          ),
        fallen:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, s::16, damage::8 <- fallen>>,
            do: {{x, y, z}, s, damage}
          ),
        trails:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, vx::float-64, vy::float-64, vz::float-64,
              lifetime::float-64, open::8 <- trails>>,
            do: {{x, y, z}, {vx, vy, vz}, lifetime, open == 1}
          ),
        cursors:
          for(
            <<x::32-signed, y::32-signed, z::32-signed, faces::8, charge::32-signed,
              update::32-signed, decay::32-signed <- cursors>>,
            do: {{x, y, z}, if(faces < 64, do: faces), charge, update, decay}
          ),
        stopped: stopped,
        skipped: skipped,
        updates: updates
      }
    end
  end

  defp unpack_toggles(toggles) do
    for <<x::32-signed, y::32-signed, z::32-signed, at::64-signed <- toggles>>,
      do: {{x, y, z}, at}
  end

  defp pack_action({:empty, position, fluid, retry, secondary}) do
    flags = if(retry, do: 1, else: 0) ||| if(secondary, do: 2, else: 0)
    <<0, pos(position)::binary, fluid, flags, pos(retry || {0, 0, 0})::binary>>
  end

  defp pack_action({:pickup, position}),
    do: <<1, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:post, position}),
    do: <<2, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:bone_meal, position}), do: pack_action({:bone_meal, position, nil, false})

  defp pack_action({:bone_meal, position, face, corals}),
    do:
      <<11, pos(position)::binary, face || 255, if(corals, do: 1, else: 0),
        pos({0, 0, 0})::binary>>

  defp pack_action({:transform, position, tool, face}),
    do: <<12, pos(position)::binary, 0, face, pos({tool, 0, 0})::binary>>

  defp pack_action({:enchant, position, placer}),
    do: <<35, pos(position)::binary, placer::16, pos({0, 0, 0})::binary>>

  defp pack_action({:trample, position}),
    do: <<13, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:crack, position}),
    do: <<38, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:douse, position, melts}),
    do: <<30, pos(position)::binary, if(melts, do: 1, else: 0), 0, pos({0, 0, 0})::binary>>

  defp pack_action({:harvest, position}),
    do: <<15, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:edit, position, from, to, event}),
    do: pack_action({:edit, position, from, to, event, []})

  defp pack_action({:edit, position, from, to, event, options}) do
    {to, event} = {to || 0xFFFF, event || -1}

    flags =
      if(:updates in options, do: 1, else: 0) + if(:survives in options, do: 2, else: 0) +
        if(:drops in options, do: 4, else: 0) +
        if(:golem in options, do: 16, else: 0) + if(:wither in options, do: 32, else: 0) +
        if(:known_shape in options, do: 64, else: 0)

    <<16, pos(position)::binary, 0, 0, from::16, to::16, event::32-signed, flags, 0::24>>
  end

  defp pack_action({:shear, position, facing}),
    do: <<18, pos(position)::binary, facing, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:ring, position, face}),
    do: <<19, pos(position)::binary, face || 255, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:punch, position}),
    do: <<23, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:ignite, position}),
    do: <<20, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:spark, position}),
    do: <<21, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:conduct, position}),
    do: <<22, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:use, position, facing, may_build}),
    do:
      <<4, pos(position)::binary, facing, if(may_build, do: 1, else: 0), pos({0, 0, 0})::binary>>

  defp pack_action(:contacts), do: <<5, pos({0, 0, 0})::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:daylight, position}),
    do: <<6, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:page, position}),
    do: <<7, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:hit, position, power, arrow}),
    do: <<8, pos(position)::binary, power, if(arrow, do: 1, else: 0), pos({0, 0, 0})::binary>>

  defp pack_action({:placed, position}),
    do: <<9, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:disarm, position}),
    do: <<10, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:frame_changed, position}),
    do: <<14, pos(position)::binary, 1, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:output_changed, position}),
    do: <<14, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:opened, position}),
    do: <<31, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:heart, position, held}),
    do: <<32, pos(position)::binary, if(held, do: 1, else: 0), 0, pos({0, 0, 0})::binary>>

  defp pack_action({:resin, position}),
    do: <<33, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:gust, position}),
    do: <<34, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:step, position, state, planned, defined, how}),
    do: <<36, pos(position)::binary, defined::16, state::16, planned::16, step_flags(how), 0::56>>

  defp pack_action({:settle, position, always}),
    do: <<37, pos(position)::binary, if(always, do: 1, else: 0), 0, pos({0, 0, 0})::binary>>

  defp pack_action({:moving, position}),
    do: <<17, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:signal, position, side}),
    do: <<24, pos(position)::binary, side, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:sense, position, power, frequency}),
    do: <<25, pos(position)::binary, power, frequency, pos({0, 0, 0})::binary>>

  defp pack_action({:shriek, position}),
    do: <<26, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:bloom, position}),
    do: <<27, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:spread, position}),
    do: <<28, pos(position)::binary, 0, 0, pos({0, 0, 0})::binary>>

  defp pack_action({:cursor, {position, faces, charge, update, decay}}),
    do: <<29, pos(position)::binary, faces || 255, 0, pos({charge, update, decay})::binary>>

  # As `steps.rs` numbers them.
  defp step_flags(how),
    do:
      Enum.reduce(how, 0, fn
        :silent, flags -> flags ||| 1
        :updates, flags -> flags ||| 2
        :shaped, flags -> flags ||| 4
        :not_planned, flags -> flags ||| 8
        :not_emptied, flags -> flags ||| 16
        :told, flags -> flags ||| 32
      end)

  defp pos({x, y, z}), do: <<x::32-signed, y::32-signed, z::32-signed>>

  defp seed, do: :rand.uniform(1 <<< 62)

  @doc """
  The random ticks of a group's `sections` (`[{key, blocks, absent chunks,
  mask, speed}]`, as `run/4`'s `random`), as runs with
  `input`'s `level`, `options` and `redstone` and nothing else to do:
  `[{key, seed}]` of the sections where they did anything. Those are still to
  run, with that `seed`, and draw what they drew here; the others are done.
  """
  def random_ticks(sections, input) do
    drawing =
      for {_, %Valimc.World.Blocks{ref: ref}, absent, mask, speed} <- sections,
          do: {ref, absent, mask, speed, seed()}

    packed =
      {<<>>, <<>>, <<>>, <<>>, input.options, pack_redstone(input.redstone), <<>>,
       level(input.level), 0}

    {:ok, acted} = Native.random_ticks(native(), drawing, packed)
    pick(sections, drawing, 0, acted)
  end

  defp pick(_sections, _drawing, _at, []), do: []

  defp pick([section | sections], [{_, _, _, _, seed} | drawing], at, [at | acted]),
    do: [{elem(section, 0), seed} | pick(sections, drawing, at + 1, acted)]

  defp pick([_ | sections], [_ | drawing], at, acted),
    do: pick(sections, drawing, at + 1, acted)

  # The tick's random phase (`rules.rs`'s `random_phase`); none packs empty.
  defp pack_random(nil), do: <<>>

  defp pack_random(%{speed: speed, mask: mask}), do: <<speed::32, mask::64>>

  @doc """
  The level around a run as the rules read it (`rules.rs`'s `level`), from any
  of: `raining` (`Level.isRaining`), `thundering` (`Level.isThundering`),
  `snow_height` (the `max_snow_accumulation_height` game rule), `difficulty` (its id), `dimension`,
  `fire_radius` (the
  `fire_spread_radius_around_player` game rule: fire spreads that near a
  player, anywhere at -1), `spread_vines` (that game rule), `attributes`
  (`Valimc.World.Attributes.for_blocks/2`'s) and the `players`' positions, or
  those as `attributes/1` and `positions/1` pack them.
  """
  def level(level) do
    dimension = Map.get(level, :dimension, :overworld)
    players = Map.get(level, :players, [])
    players = if is_list(players), do: positions(players), else: players

    flags =
      if(Map.get(level, :raining, false), do: 1, else: 0) |||
        if(dimension != :the_end, do: 2, else: 0) |||
        if(Map.get(level, :thundering, false), do: 4, else: 0) |||
        if(Map.get(level, :spread_vines, true), do: 8, else: 0)

    <<flags, Map.get(level, :difficulty, 2), Dimension.code(dimension),
      min(Map.get(level, :snow_height, 1), 8), Dimension.sea_level(dimension)::32,
      Climate.plains()::16, Map.get(level, :fire_radius, 128)::32-signed,
      Valimc.config(:max_chained_updates)::32-signed, div(byte_size(players), 24)::32,
      players::binary, attributes(Map.get(level, :attributes, %{}))::binary>>
  end

  @doc """
  The attributes as `level/1` takes them and `rules.rs`'s `level` reads them;
  what is left out is as it is without a sky.
  """
  def attributes(given) when is_binary(given), do: given

  def attributes(given) do
    [
      <<Map.get(given, :sky_darken, 0)>>,
      attribute(Map.get(given, :sun_angle, 0.0), &<<&1::float-32>>),
      attribute(Map.get(given, :eyeblossoms, "default"), &<<tri_state(&1)>>),
      attribute(Map.get(given, :creakings, false), &<<tri_state(&1)>>),
      attribute(Map.get(given, :water_evaporates, false), &<<tri_state(&1)>>),
      attribute(Map.get(given, :fire_burnout, false), &<<tri_state(&1)>>)
    ]
    |> IO.iodata_to_binary()
  end

  defp attribute({value, elsewhere}, pack),
    do: [
      pack.(value),
      <<length(elsewhere)::16>>
      | for({biome, value} <- elsewhere, do: [<<biome::16>>, pack.(value)])
    ]

  defp attribute(value, pack), do: attribute({value, []}, pack)

  defp tri_state(value) when value in [true, "true"], do: 1
  defp tri_state(value) when value in [false, "false"], do: 0
  defp tri_state("default"), do: 2

  @doc "Positions as `level/1` takes them."
  def positions(list),
    do: for({x, y, z} <- list, into: <<>>, do: <<x::float-64, y::float-64, z::float-64>>)

  # A random phase's work: a unit per 200 draws a chunk may take (24
  # sections), at least one per chunk.
  defp random_units(nil), do: 0
  defp random_units(%{mask: mask, speed: speed}), do: chunks(mask) * max(1, div(speed * 24, 200))

  defp chunks(0), do: 0
  defp chunks(mask), do: (mask &&& 1) + chunks(mask >>> 1)

  # The redstone context (`rules.rs`'s `context`); none packs empty.
  defp pack_redstone(nil), do: <<>>

  defp pack_redstone(context) do
    toggles = Map.get(context, :toggles, [])
    entities = Map.get(context, :entities, [])
    pending = Map.get(context, :pending, [])
    outputs = Map.get(context, :outputs, [])
    containers = Map.get(context, :containers, [])
    frames = Map.get(context, :frames, [])

    <<Map.get(context, :time, 0)::64-signed, length(toggles)::32,
      for({p, at} <- toggles, into: <<>>, do: <<pos(p)::binary, at::64-signed>>)::binary,
      Enum.reduce(entities, 0, fn
        {:packed, n, _}, count -> count + n
        _, count -> count + 1
      end)::32,
      for(
        entity <- entities,
        into: <<>>,
        do: entity_record(entity)
      )::binary, length(pending)::32,
      for({p, block} <- pending, into: <<>>, do: <<pos(p)::binary, block::16>>)::binary,
      length(outputs)::32,
      for({p, output} <- outputs, into: <<>>, do: <<pos(p)::binary, output::32-signed>>)::binary,
      length(containers)::32,
      for({p, signal} <- containers, into: <<>>, do: <<pos(p)::binary, signal::32-signed>>)::binary,
      length(frames)::32,
      for({p, facing, signal} <- frames, into: <<>>, do: <<pos(p)::binary, facing, signal>>)::binary,
      pack_pistons(Map.get(context, :pistons))::binary>>
  end

  # Pistons' part of the context (VMC-048b): whether the run runs the block
  # events and is in the tick's first part, the next tick order, the world
  # border, the build height and the pending block events.
  defp pack_pistons(nil), do: <<>>

  defp pack_pistons(p) do
    {min_x, min_z, max_x, max_z} = p.border
    {min_y, max_y} = p.build
    flags = if(p.run_events, do: 1, else: 0) ||| if(p.handling_tick, do: 2, else: 0)

    <<flags, p.order::64-signed, min_x::float-64, min_z::float-64, max_x::float-64,
      max_z::float-64, min_y::32-signed, max_y::32-signed, length(p.events)::32,
      for(
        {position, block, b0, b1} <- p.events,
        into: <<>>,
        do: <<pos(position)::binary, block::16, b0::32-signed, b1::32-signed>>
      )::binary>>
  end

  defp unpack_events(packed),
    do:
      for(
        <<x::32-signed, y::32-signed, z::32-signed, block::16, b0::32-signed,
          b1::32-signed <- packed>>,
        do: {{x, y, z}, block, b0, b1}
      )

  # An entity's record, or many a native mob section packed already
  # (`{:packed, count, records}`, VMC-081d).
  defp entity_record({:packed, _n, records}), do: records

  defp entity_record({{x0, y0, z0}, {x1, y1, z1}, kind}),
    do:
      <<x0::float-64, y0::float-64, z0::float-64, x1::float-64, y1::float-64, z1::float-64,
        entity_kind(kind)>>

  defp entity_kind(:living), do: 1
  defp entity_kind(:arrow), do: 2
  # Minecarts (VMC-046b1): what a comparator reads of one on a detector rail.
  defp entity_kind({:cart, nil}), do: 3
  defp entity_kind({:cart, {:container, signal}}), do: 16 + min(max(signal, 0), 15)
  defp entity_kind({:cart, {:command, successes}}), do: 32 + min(max(successes, 0), 15)
  defp entity_kind(_), do: 0

  @doc """
  What placing `item` at `position` writes (VMC-029d), read with `siblings`
  as `run/4` reads (and the comparators' `outputs`, `[{position, output}]`,
  which a repeater's lock reads): `[{position, state}]`, or nil when vanilla
  refuses it.
  `values` are the click's inputs (`Valimc.Blocks.Placement.values/2`); the
  rules read the target's light and redstone power themselves.
  """
  def place(
        %Valimc.World.Blocks{ref: ref},
        siblings,
        item,
        values,
        position,
        absent,
        outputs \\ []
      ) do
    stores = for %Valimc.World.Blocks{ref: sibling} <- siblings, do: sibling
    seed = :rand.uniform(1 <<< 62)
    outputs = for {{x, y, z}, output} <- outputs, do: {{x, y, z}, output}

    click = {item, position, values, seed}

    case Native.block_place(ref, stores, native(), absent, outputs, click) do
      {:ok, nil} -> nil
      {:ok, writes} -> for {x, y, z, state} <- writes, do: {{x, y, z}, state}
    end
  end

  defp pack(records),
    do:
      for(
        {{x, y, z}, state} <- records,
        into: <<>>,
        do: <<x::32-signed, y::32-signed, z::32-signed, state::16>>
      )
end
