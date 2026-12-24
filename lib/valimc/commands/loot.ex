defmodule Valimc.Commands.Loot do
  @moduledoc """
  `/loot` (`LootCommand`, VMC-053q5): what a loot table, a fishing catch, a kill or
  a mined block drops, given to players, spawned, spread over a container or put
  into slots.

  The items are drawn from the table's random sequence of the world, which has the
  table's name (`Valimc.World.RandomSequences`), as vanilla draws them. ValiMC
  runs the tables its loot facts hold; a table written as data is not supported.
  """
  alias Valimc.Blocks.{BlockData, DecoratedPot, MiningLoot}
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.Loot, as: Tables
  alias Valimc.Commands.{EntityData, Feedback, Remote, Slots, Source, Targets}
  alias Valimc.Data.{Blocks, EntityTypes, Grid, NBT}
  alias Valimc.Entity.ItemMotionState
  alias Valimc.Protocol.{DamageTypes, ItemTypes}
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.{BoxEdit, RandomSequences, Region}
  alias Valimc.World.Maps.Explorer

  @mainhand 98
  @offhand 99
  # Tables whose parts the engine does not run (`LootOracle.UNSUPPORTED`).
  @unsupported ~w(minecraft:equipment/trial_chamber minecraft:equipment/trial_chamber_melee
                  minecraft:equipment/trial_chamber_ranged)
  @air 0

  @doc "`ResourceOrIdArgument.lootTable`: the id of a table."
  def parse(reader) do
    Slots.named(reader, "minecraft:loot_table", "Loot tables", fn id ->
      if id in @unsupported or Tables.known?(id), do: id
    end)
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
    # The table's origin is the source's place, not a block's middle.
    {x, y, z} = source.position
    at = {x - 0.5, y - 0.5, z - 0.5}
    {searched(table, source, at, []), table}
  end

  # A catch reads its tool and its place: a block's drops without a block.
  defp drops("fish", hand, %{"loot_table" => table, "pos" => at} = arguments, source) do
    position = Source.block_loaded!(source, at)
    break = %{state: @air, tool: tool(hand, arguments, source)}
    {draw(table, &Tables.block_drops(table, &1, position, break)), table}
  end

  defp drops("kill", [], %{"target" => selector}, source) do
    target = Targets.single_any(source, selector)
    fields = if body?(target), do: fields(target), else: %{}
    type = if body?(target), do: target.type, else: "minecraft:player"

    table =
      own_table(fields) || EntityTypes.fetch(type).loot_table ||
        Error.fail!("commands.drop.no_loot_table.entity", [Source.display_name(target)])

    death = death(target, type, fields, source)
    {draw(table, &Tables.entity_drops(table, &1, source.position, death)), table}
  end

  defp drops("mine", hand, %{"pos" => at} = arguments, source) do
    {x, y, z} = position = Source.block_loaded!(source, at)
    tool = tool(hand, arguments, source)
    state = block(source, position)

    table =
      MiningLoot.table(state) || Error.fail!("commands.drop.no_loot_table.block", [name(state)])

    tag =
      case BoxEdit.data(source.dimension, [position]) do
        {:ok, %{^position => tag}} -> tag
        _ -> nil
      end

    options = [
      tool: tool,
      entity: Source.entity(source) != nil,
      above: block(source, {x, y + 1, z}),
      below: block(source, {x, y - 1, z}),
      sherds: sherds(tag)
    ]

    stacks = draw(table, &MiningLoot.drops(state, position, [{:seed, &1} | options]))
    {Enum.map(stacks, &copied(&1, state, table, tag)), table}
  end

  # An explorer map's structure is searched for here, in the command, and the
  # table drawn again from the same place in its sequence (VMC-051d4).
  defp searched(table, source, at, structures) do
    case drawn(table, &Tables.items(table, &1, at, structures: structures)) do
      {:ok, stacks} ->
        Explorer.chart(stacks, source.dimension)

      {:locate, tag, radius, skip} ->
        found =
          case Explorer.find(source.dimension, tag, source.position, radius, skip) do
            {:ok, found} -> found
            _ -> nil
          end

        searched(table, source, at, [{tag, found} | structures])

      _ ->
        unsupported(table)
    end
  end

  defp draw(table, draw) do
    case drawn(table, draw) do
      {:ok, stacks} -> stacks
      _ -> unsupported(table)
    end
  end

  defp unsupported(table), do: Error.refuse!("The loot table #{table} is not supported yet")

  defp drawn(table, draw) do
    result =
      RandomSequences.with(table, fn state ->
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
