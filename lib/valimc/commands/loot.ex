defmodule Valimc.Commands.Loot do
  @moduledoc """
  `/loot` (`LootCommand`, VMC-053q5): what a loot table, a fishing catch, a kill or
  a mined block drops, given to players, spawned, spread over a container or put
  into slots.

  The items are drawn from the table's random sequence of the world, which mostly has
  the table's name (`Valimc.World.RandomSequences`), as vanilla draws them. Rust runs the
  tables that `Valimc.Blocks.Loot` holds, `Valimc.Commands.LootData` all others and those
  written in the command (VMC-053r4a).
  """
  alias Valimc.Blocks.{BlockData, DecoratedPot, MiningLoot}
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.Loot, as: Tables
  alias Valimc.Commands.{EntityData, Feedback, LootData, Remote, Slots, SlotWork, Source}
  alias Valimc.Commands.LootData.Context
  alias Valimc.Commands.LootData.Tables, as: DataTables
  alias Valimc.Commands.Targets
  alias Valimc.Data.{Blocks, EntityTypes, Grid, JavaRandom, NBT}
  alias Valimc.Entity.ItemMotionState
  alias Valimc.Protocol.{DamageTypes, ItemStack, ItemTypes}
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.{BoxEdit, RandomSequences, Region}
  alias Valimc.World.Maps.Explorer

  @mainhand 98
  @offhand 99
  @air 0

  @doc "`ResourceOrIdArgument.lootTable`: the id of a table, or one written here."
  def parse(reader, context) do
    case LootData.parse(reader, :table, context, &Tables.known?/1) do
      {{:ref, :table, id}, reader} -> {id, reader}
      written -> written
    end
  end

  @doc "`/loot give|insert|spawn|replace … fish|loot|kill|mine …`."
  def loot(%{literals: literals} = arguments, source) do
    {output, [from | hand]} = output(literals)
    {stacks, table} = drops(from, hand, arguments, source)
    used = put(output, stacks, arguments, source)
    # A named table is not repeated in the message.
    {suffix, named} = if from in ~w(kill mine), do: {"_with_table", [table]}, else: {"", []}

    Feedback.tracked(source, for(stack <- used, do: {stack, 1}), "commands.drop.success",
      suffix: suffix,
      broadcast: false,
      single: fn stack, _ -> [count(stack), Slots.display_name(stack)] ++ named end,
      multiple: &[&1 | named]
    )
  end

  defp output(["replace", kind | rest]), do: {{:replace, kind}, rest}
  defp output([output | rest]), do: {output, rest}

  defp count(nil), do: 0
  defp count(stack), do: stack.count

  # ## What drops

  defp drops("loot", [], %{"loot_table" => table}, source) do
    {x, y, z} = source.position

    if here?(table) do
      {evaluated(table, SlotWork.context(source)), table}
    else
      # The table's origin is the source's place, not a block's middle.
      at = {x - 0.5, y - 0.5, z - 0.5}

      {searched(source, source.position, &Tables.items(table, &1, at, structures: &2), table),
       table}
    end
  end

  # A catch reads its tool and its place: a block's drops without a block.
  defp drops("fish", hand, %{"loot_table" => table, "pos" => at} = arguments, source) do
    position = Source.block_loaded!(source, at)
    tool = tool(hand, arguments, source)

    if here?(table) do
      {evaluated(table, %{SlotWork.context(source) | origin: middle(position)}, %{tool: tool}),
       table}
    else
      break = %{state: @air, tool: tool}
      {draw(table, &Tables.block_drops(table, &1, position, break)), table}
    end
  end

  defp drops("kill", [], %{"target" => selector}, source) do
    target = Targets.single_any(source, selector)
    fields = if body?(target), do: fields(target), else: %{}
    type = if body?(target), do: target.type, else: "minecraft:player"

    table =
      own_table(fields) || EntityTypes.fetch(type).loot_table ||
        Error.fail!("commands.drop.no_loot_table.entity", [Source.display_name(target)])

    if here?(table) do
      {evaluated(table, SlotWork.context(source), killed(target, source)), table}
    else
      death = death(target, type, fields, source)
      {draw(table, &Tables.entity_drops(table, &1, source.position, death)), table}
    end
  end

  defp drops("mine", hand, %{"pos" => at} = arguments, source) do
    position = Source.block_loaded!(source, at)
    tool = tool(hand, arguments, source)
    state = block(source, position)

    table =
      MiningLoot.table(state) || Error.fail!("commands.drop.no_loot_table.block", [name(state)])

    tag =
      case BoxEdit.data(source.dimension, [position]) do
        {:ok, %{^position => tag}} -> tag
        _ -> nil
      end

    if here?(table) do
      broken = %{tool: tool, block_state: state, dynamic: dynamic(state, tag)}
      kind = Types.type_id(state)
      block_entity = if tag, do: {Types.type_name(kind), tag}
      broken = Map.put(broken, :block_entity, block_entity)
      {evaluated(table, %{SlotWork.context(source) | origin: middle(position)}, broken), table}
    else
      {broken(table, state, tag, tool, position, source), table}
    end
  end

  defp broken(table, state, tag, tool, {x, y, z} = position, source) do
    options = [
      tool: tool,
      entity: Source.entity(source) != nil,
      above: block(source, {x, y + 1, z}),
      below: block(source, {x, y - 1, z}),
      sherds: sherds(tag)
    ]

    stacks = draw(table, &MiningLoot.drops(state, position, [{:seed, &1} | options]))
    Enum.map(stacks, &copied(&1, state, table, tag))
  end

  # What a block adds to its table (`BlockBehaviour.getDrops`): a pot's sherds, a
  # shulker box's items.
  defp dynamic(_state, nil), do: %{}

  defp dynamic(state, tag) do
    sherds = for name <- sherds(tag) || [], do: ItemStack.new(name, 1)
    context = %{block_entity: {Types.type_name(Types.type_id(state)), tag}}
    held = for {_, stack} <- Context.held(context, "block_entity", Enum.to_list(0..26)), do: stack
    %{"minecraft:sherds" => sherds, "minecraft:contents" => Enum.reject(held, &is_nil/1)}
  end

  defp middle({x, y, z}), do: {x + 0.5, y + 0.5, z + 0.5}

  # Killed by magic, by the source if it is an entity (`dropKillLoot`).
  defp killed(target, source) do
    killer = Source.entity(source)
    by = if killer, do: %{"attacker" => killer, "direct_attacker" => killer}, else: %{}
    by = if killer && not body?(killer), do: Map.put(by, "attacking_player", killer), else: by
    tags = DamageTypes.tags(:magic)

    %{
      entities: Map.put(by, "this", target),
      source: %{type: "minecraft:magic", tags: tags, direct: nil, source: nil, is_direct: true}
    }
  end

  # Whether a table is run by `Valimc.Commands.LootData`.
  defp here?(table), do: not is_binary(table) or Tables.elsewhere?(table)

  defp evaluated(table, context, more \\ %{}) do
    context = Map.merge(context, more)
    {term, sequence} = evaluator(table)

    draw = fn random, structures ->
      context = Map.put(context, :structures, structures)
      LootData.evaluate(random, fn -> DataTables.items(term, context) end)
    end

    searched(context, context.origin, draw, table, sequence)
  end

  defp evaluator(table) when is_binary(table), do: {{:ref, :table, table}, Tables.sequence(table)}
  defp evaluator(table), do: {table, table.sequence}

  # An explorer map's structure is searched for here, in the command, and the
  # table drawn again from the same place in its sequence (VMC-051d4).
  defp searched(place, origin, draw, table),
    do: searched(place, origin, draw, table, Tables.sequence(table))

  defp searched(place, origin, draw, table, sequence, structures \\ []) do
    case drawn(sequence, &draw.(&1, structures)) do
      {:ok, stacks} ->
        Explorer.chart(stacks, place.dimension)

      {:locate, tag, radius, skip} ->
        found =
          case Explorer.find(place.dimension, tag, origin, radius, skip) do
            {:ok, found} -> found
            _ -> nil
          end

        searched(place, origin, draw, table, sequence, [{tag, found} | structures])

      error ->
        unsupported(table, error)
    end
  end

  defp draw(table, draw) do
    case drawn(Tables.sequence(table), draw) do
      {:ok, stacks} -> stacks
      error -> unsupported(table, error)
    end
  end

  defp unsupported(table, {:error, reason}) when is_binary(reason) do
    name = if is_binary(table), do: "The loot table #{table}", else: "This loot table"
    Error.refuse!("#{name} cannot be used: #{reason}")
  end

  defp unsupported(table, _error),
    do: Error.refuse!("The loot table #{table} is not supported yet")

  # From the level's random without a sequence.
  defp drawn(nil, draw) do
    with {:ok, stacks, _random} <- draw.({:legacy, JavaRandom.create()}), do: {:ok, stacks}
  end

  defp drawn(sequence, draw) do
    result =
      RandomSequences.with(sequence, fn state ->
        case draw.(state) do
          {:ok, stacks, state} -> {{:ok, stacks}, state}
          error -> {error, :unchanged}
        end
      end)

    with {:ok, drawn} <- result, do: drawn
  end

  defp tool([hand], _arguments, source) when hand in ~w(mainhand offhand) do
    entity = Source.entity!(source)

    if body?(entity) and not EntityTypes.living?(entity.type),
      do: Error.fail!("commands.drop.no_held_items", [Source.display_name(entity)])

    held(entity, if(hand == "mainhand", do: @mainhand, else: @offhand))
  end

  defp tool([], %{"tool" => input}, _source), do: Slots.stack!(input, 1)
  defp tool([], _arguments, _source), do: nil

  defp held(entity, slot), do: {:entity, [entity]} |> Slots.read([slot]) |> List.first()

  defp body?(entity), do: match?(%{kind: :body}, entity)

  # ## A kill

  defp fields(body) do
    {:compound, fields} = EntityData.read!(body)
    fields
  end

  defp own_table(%{"DeathLootTable" => {:string, table}}), do: table
  defp own_table(_fields), do: nil

  # `dropKillLoot`: killed by magic, by the source if it is an entity.
  defp death(target, type, fields, source) do
    killer = Source.entity(source)

    properties =
      with true <- body?(target) and EntityTypes.living?(type),
           {:ok, properties} <-
             EntityData.owned(target.section, &Region.loot_properties(&1, target.uuid)) do
        properties
      else
        _ -> []
      end

    {attacker, attacker_type} =
      if killer,
        do:
          {held(killer, @mainhand), if(body?(killer), do: killer.type, else: "minecraft:player")},
        else: {:none, nil}

    %{
      type: type,
      on_fire: number(fields["Fire"]) > 0 and not EntityTypes.fetch(type).fire_immune,
      baby: number(fields["Age"]) < 0 or number(fields["IsBaby"]) != 0,
      killed_by_player: killer != nil and not body?(killer),
      attacker: attacker,
      attacker_type: attacker_type,
      direct_attacker: attacker,
      direct_attacker_type: attacker_type,
      properties: properties,
      source: %{tags: DamageTypes.tags(:magic), direct: nil, source: nil, is_direct: true}
    }
  end

  defp number(nil), do: 0
  defp number(tag), do: NBT.to_integer(tag, 32) || 0

  # ## A block

  defp block(source, position) do
    case BoxEdit.read(source.dimension, position, position) do
      {:ok, %{^position => state}} -> state
      # Above or below the world.
      _ -> @air
    end
  end

  defp name(state),
    do: Text.translatable("block.minecraft." <> Blocks.name(Blocks.block_id(state)))

  defp sherds({:compound, %{"sherds" => sides}}) do
    with {:ok, sides} <- DecoratedPot.read_sides(sides),
         do: for(sherd <- DecoratedPot.sherds(sides), do: ItemTypes.item(sherd.item_id)["name"]),
         else: (_ -> nil)
  end

  defp sherds(_tag), do: nil

  # What the block's table copies from its block entity onto its item.
  defp copied(stack, state, table, tag) do
    include = Tables.copies(table)

    if tag != nil and include != [] and stack.item_id == BlockData.item(state),
      do: BlockData.copied(stack, Types.type_name(Types.type_id(state)), tag, include),
      else: stack
  end

  # ## Where it goes: the stacks that got there, once for each place

  defp put("give", stacks, %{"players" => selector}, source) do
    for {_, added} when is_list(added) <-
          source
          |> Targets.required_players(selector)
          |> Remote.run_all!(fn _ -> {:add_items, stacks} end),
        {stack, true} <- Enum.zip(stacks, added),
        do: stack
  end

  defp put("insert", stacks, %{"targetPos" => at}, source),
    do: "block" |> Slots.at(at, source) |> placed({:insert, stacks}, stacks)

  defp put("spawn", stacks, %{"targetPos" => at}, source) do
    {x, y, z} = Source.position(source, at)

    records =
      for stack <- stacks do
        %{
          uuid: :crypto.strong_rand_bytes(16),
          x: x,
          y: y,
          z: z,
          stack: stack,
          motion: %ItemMotionState{
            velocity: {:rand.uniform() * 0.2 - 0.1, 0.2, :rand.uniform() * 0.2 - 0.1},
            pickup_delay: 10
          }
        }
      end

    section = Grid.section(source.dimension, Grid.chunk_key(x, z))
    if records != [], do: EntityData.owned(section, &Region.add_entities(&1, records))
    stacks
  end

  defp put({:replace, kind}, stacks, %{"slot" => slot} = arguments, source) do
    at = arguments[if(kind == "block", do: "targetPos", else: "entities")]
    count = Map.get(arguments, "count", length(stacks))
    # No holder has slots past the last number a name can give.
    padded = Enum.take(Stream.concat(stacks, Stream.cycle([nil])), min(count, 600))
    kind |> Slots.at(at, source) |> placed({:place, slot, padded}, padded)
  end

  defp placed(access, operation, stacks) do
    for {_, placed} <- Slots.run(access, operation),
        {stack, true} <- Enum.zip(stacks, placed),
        do: stack
  end
end
