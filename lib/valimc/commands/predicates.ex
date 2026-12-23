defmodule Valimc.Commands.Predicates do
  @moduledoc """
  The predicates of the world's data packs (VMC-053r3), which `execute
  if|unless predicate` and a selector's `predicate` ask: vanilla's loot
  conditions, over an entity and a place.

  `read/1` turns a file's JSON, or a compound written in a command, into a test;
  what is not a predicate, and what ValiMC cannot answer, is an error with its
  reason, so that no command gets a wrong answer. `publish/1` puts the tests of
  all packs where every command finds them, each reference to another one
  replaced by its test.

  A test is asked of `%{entity, origin, dimension}`: the entity as a selector
  picks it (`Valimc.Commands.Targets`) or nil, and a place. What a test needs of
  the entity beyond that comes from its saved compound, asked once for each
  command (`holds?/2`).
  """
  require Logger
  alias Valimc.Commands.{EntityData, Slots, Targets}
  alias Valimc.Data.{BlockFacts, EffectTypes, EntityTypes, NBT}
  alias Valimc.Menus.SlotRanges
  alias Valimc.Player.Advancements.{Checks, Predicate}
  alias Valimc.Protocol.Data, as: Registry
  alias Valimc.Text.{Error, Identifier, Reader, Snbt}
  alias Valimc.World.{Clock, Scoreboard}

  @key __MODULE__
  # Whose drops and deaths these ask of: a command knows none of them.
  @others ~w(attacker direct_attacker attacking_player target_entity interacting_entity)
  # `BuiltInRegistries.FLUID`, which no client is told of but its tags are by.
  @fluids ~w(empty flowing_water water flowing_lava lava)
  @equipment %{
    "mainhand" => 98,
    "offhand" => 99,
    "feet" => 100,
    "legs" => 101,
    "chest" => 102,
    "head" => 103,
    "body" => 105
  }

  # ## The packs' predicates

  @doc "The names of the packs' predicates."
  def ids, do: Map.keys(all())

  @doc "`{:ok, test}`, `{:error, reason}` for one ValiMC cannot answer, or nil."
  def get(id), do: Map.get(all(), id)

  defp all, do: :persistent_term.get(@key, %{})

  @doc "Publishes the predicates in `files`, `%{id => JSON}`, instead of those before."
  def publish(files) do
    read =
      Map.new(files, fn {id, bytes} ->
        {id, with({:ok, json} <- JSON.decode(bytes), do: read(json), else: (_ -> not_json()))}
      end)

    tests = Map.new(read, fn {id, test} -> {id, linked(test, read, [id])} end)

    for {id, {:error, reason}} <- tests,
        do: Logger.warning("The predicate #{id} cannot be used: #{reason}")

    # Every process is looked through when a term changes, so only then.
    if tests != all(), do: :persistent_term.put(@key, tests)
    :ok
  end

  defp not_json, do: {:error, "it is not JSON"}

  defp linked({:error, _} = error, _read, _above), do: error

  defp linked({:ok, test}, read, above) do
    {:ok, link(test, read, above)}
  catch
    {:unlinked, reason} -> {:error, reason}
  end

  defp link({:named, id}, read, above) do
    if id in above, do: throw({:unlinked, "it holds itself"})

    case read[id] do
      nil -> throw({:unlinked, "there is no predicate #{id}"})
      {:error, reason} -> throw({:unlinked, "#{id}: #{reason}"})
      {:ok, test} -> link(test, read, [id | above])
    end
  end

  defp link({kind, tests}, read, above) when kind in [:all, :any],
    do: {kind, Enum.map(tests, &link(&1, read, above))}

  defp link({:not, test}, read, above), do: {:not, link(test, read, above)}
  defp link(test, _read, _above), do: test

  @doc "The test of a compound written in a command, which may name the packs' predicates."
  def inline(tag), do: tag |> plain() |> read() |> linked(all(), [])

  defp plain({:compound, fields}), do: Map.new(fields, fn {key, tag} -> {key, plain(tag)} end)
  defp plain({:list, _} = list), do: list |> NBT.items() |> Enum.map(&plain/1)
  defp plain({:float, <<value::float-32>>}), do: value
  defp plain({:double, <<value::float-64>>}), do: value
  # A codec reads a boolean of a tag from its number.
  defp plain({:byte, value}) when value in [0, 1], do: value == 1
  defp plain({_, value}), do: value

  @doc "`ResourceOrIdArgument.lootPredicate`: the test of a pack's predicate or of one written here."
  def parse(reader) do
    if Reader.can_read?(reader) and Reader.peek(reader) in [?{, ?[, ?", ?'] do
      case Snbt.parse(reader) do
        {{:compound, _} = tag, reader} ->
          {answered!(inline(tag), reader), reader}

        {tag, reader} ->
          Error.fail_at!(
            "argument.resource_or_id.failed_to_parse",
            ["Not a map: " <> Snbt.to_string(tag)],
            reader
          )
      end
    else
      {id, reader} = Identifier.read(reader)

      case get(id) do
        nil ->
          Error.fail_at!(
            "argument.resource_or_id.no_such_element",
            [id, "minecraft:predicate"],
            reader
          )

        read ->
          {answered!(read, reader), reader}
      end
    end
  end

  defp answered!({:ok, test}, _reader), do: test

  defp answered!({:error, reason}, reader),
    do: Error.throw!(Error.unsupported("This predicate cannot be used: #{reason}", reader))

  # ## Reading

  @doc "The test a condition's JSON describes, `{:ok, test}` or `{:error, reason}`."
  def read(json) do
    {:ok, condition(json)}
  rescue
    # A field of another kind than it should be.
    _ -> {:error, "it is not right"}
  catch
    {:refused, reason} -> {:error, reason}
  end

  defp refuse!(reason), do: throw({:refused, reason})

  defp condition(id) when is_binary(id) do
    case Identifier.parse(id) do
      {:ok, id} -> {:named, id}
      _ -> refuse!("#{id} names no predicate")
    end
  end

  defp condition(%{"type" => type} = fields) when is_binary(type),
    do: condition(short(type), Map.delete(fields, "type"))

  defp condition(_other), do: refuse!("it is not a condition")

  defp condition("inverted", %{"term" => term}), do: {:not, condition(term)}
  defp condition("all_of", %{"terms" => terms}), do: {:all, terms(terms)}
  defp condition("any_of", %{"terms" => terms}), do: {:any, terms(terms)}
  defp condition("random_chance", %{"chance" => chance}), do: {:chance, number!(chance)}

  # Without a tool or an attacker there is no enchantment.
  defp condition("random_chance_with_enchanted_bonus", %{"unenchanted_chance" => chance}),
    do: {:chance, number!(chance)}

  defp condition("table_bonus", %{"chances" => [chance | _]}), do: {:chance, number!(chance)}
  defp condition("survives_explosion", _), do: {:all, []}

  # What only a loot table's own context has.
  defp condition(kind, _)
       when kind in ~w(killed_by_player damage_source_properties match_tool match_block),
       do: {:any, []}

  defp condition("entity_properties", %{"entity" => target} = fields) do
    case {target, fields["predicate"]} do
      {target, nil} when target == "this" or target in @others -> {:all, []}
      {"this", predicate} -> {:entity, entity(predicate)}
      {target, _} when target in @others -> {:any, []}
      _ -> refuse!("there is no entity #{inspect(target)}")
    end
  end

  defp condition("entity_scores", %{"entity" => target, "scores" => %{} = scores}) do
    if target == "this",
      do: {:scores, for({name, range} <- scores, do: {name, bounds!(range)})},
      else: {:any, []}
  end

  defp condition("location_check", fields) do
    offset = for axis <- ~w(offsetX offsetY offsetZ), do: whole!(fields[axis] || 0)
    {:at, List.to_tuple(offset), location(fields["predicate"] || %{})}
  end

  defp condition("weather_check", fields),
    do: {:weather, flag!(fields["raining"]), flag!(fields["thundering"])}

  defp condition("time_check", %{"clock" => clock, "value" => value} = fields) do
    clock = "minecraft:" <> short(clock)

    if Registry.find_registry_id("minecraft:world_clock", clock) == nil,
      do: refuse!("there is no clock #{clock}")

    {:time, clock, fields["period"] && whole!(fields["period"]), bounds!(value)}
  end

  defp condition(kind, %{"value" => value, "test" => range})
       when kind in ["int_value_check", "float_value_check"],
       do: if(within?(bounds!(range), number!(value)), do: {:all, []}, else: {:any, []})

  defp condition(kind, _fields), do: refuse!("the condition #{kind} is not supported")

  defp terms("#" <> _), do: refuse!("tags of predicates are not supported")
  defp terms(terms), do: terms |> List.wrap() |> Enum.map(&condition/1)

  # A constant, or a number provider that is one.
  defp number!(value) when is_number(value), do: value

  defp number!(%{"type" => type, "value" => value}) when is_number(value) do
    if short(type) == "constant", do: value, else: refuse!("the number #{type} is not supported")
  end

  defp number!(_other), do: refuse!("only constant numbers are supported")

  defp whole!(value) when is_integer(value), do: value
  defp whole!(value), do: refuse!("#{inspect(value)} is not a whole number")

  defp flag!(value) when value in [nil, true, false], do: value
  defp flag!(value), do: refuse!("#{inspect(value)} is not true or false")

  defp bounds!(value) when is_number(value), do: {value, value}

  defp bounds!(%{} = range) when not is_map_key(range, "type") do
    if Map.keys(range) -- ["min", "max"] != [], do: refuse!("it is not a range")
    {range["min"] && number!(range["min"]), range["max"] && number!(range["max"])}
  end

  defp bounds!(value) do
    value = number!(value)
    {value, value}
  end

  # ---- An entity's parts ----

  defp entity(%{} = parts), do: for({key, value} <- parts, do: part(short(key), value))
  defp entity(_other), do: refuse!("it is not an entity predicate")

  defp part(key, value) when key in ["entity_type", "distance"],
    do: {:plain, compiled(key, fn -> Predicate.entity(%{key => value}) end)}

  defp part("location", value), do: {:location, location(value)}
  defp part("stepping_on", value), do: {:stepping_on, location(value)}

  defp part("equipment", %{} = worn) do
    {:slots,
     for {slot, item} <- worn do
       {[@equipment[slot] || refuse!("there is no slot #{slot}")], item(item)}
     end}
  end

  defp part("slots", %{} = slots) do
    {:slots,
     for {range, item} <- slots do
       {SlotRanges.slots(range) || refuse!("there are no slots #{range}"), item(item)}
     end}
  end

  defp part("flags", %{} = flags) do
    {:flags,
     for {flag, expected} <- flags do
       if flag not in ~w(is_on_ground is_on_fire is_sneaking is_sprinting is_swimming is_flying
                         is_baby is_fall_flying),
         do: refuse!("the flag #{flag} is not supported")

       {flag, flag!(expected)}
     end}
  end

  defp part("effects", %{} = effects) do
    {:effects,
     for {effect, asked} <- effects do
       name = short(effect)
       name = "minecraft:" <> name

       if not EffectTypes.known?(name),
         do: refuse!("there is no effect #{effect}")

       {name, bounds!(asked["amplifier"] || %{}), bounds!(asked["duration"] || %{}),
        flag!(asked["ambient"]), flag!(asked["visible"])}
     end}
  end

  defp part("nbt", value) when is_binary(value) do
    case Error.catching(fn -> Snbt.parse_compound(Reader.new(value)) end) do
      {:ok, {tag, _}} -> {:nbt, tag}
      _ -> refuse!("#{value} is not a compound")
    end
  end

  defp part("team", name) when is_binary(name), do: {:team, name}

  defp part("entity_tags", %{} = tags),
    do: {:tags, tags["any_of"], tags["all_of"], tags["none_of"]}

  defp part("movement", %{} = movement) do
    {:movement,
     for {key, range} <- movement do
       if key not in ~w(x y z speed horizontal_speed vertical_speed fall_distance),
         do: refuse!("there is no movement #{key}")

       {key, bounds!(range)}
     end}
  end

  defp part("type_specific/player", %{} = asked) do
    {:player,
     for {key, value} <- asked do
       case {key, value} do
         {"level", range} ->
           {:number, "XpLevel", bounds!(range)}

         {"gamemode", modes} when is_list(modes) ->
           {:mode, modes}

         {"food", %{} = food} ->
           {:food, bounds!(food["level"] || %{}), bounds!(food["saturation"] || %{})}

         {key, _} ->
           refuse!("a player's #{key} is not supported")
       end
     end}
  end

  defp part(key, _value), do: refuse!("an entity's #{key} is not supported")

  defp item(value), do: compiled("item", fn -> Predicate.item(value) end)

  # ---- A place's parts ----

  defp location(%{} = parts), do: for({key, value} <- parts, do: place(key, value))
  defp location(_other), do: refuse!("it is not a place")

  defp place(key, value) when key in ["position", "dimension", "biomes", "block"],
    do: compiled(key, fn -> Predicate.location(%{key => value}) end)

  defp place("fluid", %{"fluids" => fluids} = fields) when map_size(fields) == 1 do
    {:fluid,
     case fluids do
       "#" <> tag ->
         Registry.tags()["minecraft:fluid"]["minecraft:" <> short(tag)] ||
           refuse!("there is no tag #{tag}")

       names ->
         names |> List.wrap() |> Enum.map(&fluid!/1)
     end}
  end

  defp place(key, _value), do: refuse!("a place's #{key} is not supported")

  defp fluid!(name), do: fluid(short(name)) || refuse!("there is no fluid #{name}")

  # The predicates of advancements raise at what they do not know.
  defp compiled(key, fun) do
    fun.()
  rescue
    _ -> refuse!("its #{key} is not supported or not right")
  end

  defp short("minecraft:" <> name), do: name
  defp short(name), do: name

  # ## Asking

  @doc """
  Whether `test` holds in `context`, `%{entity, origin, dimension}`. `fields` is
  the saved compound of the entity where the caller has it.
  """
  def holds?(test, context, fields \\ nil) do
    if fields, do: Process.put(@key, fields)
    test?(test, context, world(context))
  after
    Process.delete(@key)
  end

  defp test?({:all, tests}, context, world), do: Enum.all?(tests, &test?(&1, context, world))
  defp test?({:any, tests}, context, world), do: Enum.any?(tests, &test?(&1, context, world))
  defp test?({:not, test}, context, world), do: not test?(test, context, world)
  defp test?({:chance, chance}, _context, _world), do: :rand.uniform() < chance

  defp test?({:at, {dx, dy, dz}, tests}, %{origin: {x, y, z}}, world),
    do: at?(tests, {x + dx, y + dy, z + dz}, world)

  defp test?({:weather, raining, thundering}, context, _world) do
    # Only the overworld has weather.
    weather = if context.dimension == :overworld, do: Clock.snapshot().weather, else: nil
    rains = weather != nil and weather.rain_level > 0.2
    thunders = weather != nil and weather.thunder_level * weather.rain_level > 0.9
    raining in [nil, rains] and thundering in [nil, thunders]
  end

  defp test?({:time, clock, period, bounds}, _context, _world) do
    time = Clock.snapshot().clocks[clock].total_ticks
    within?(bounds, if(period, do: rem(time, period), else: time))
  end

  defp test?({_, _}, %{entity: nil}, _world), do: false

  defp test?({:scores, ranges}, %{entity: entity}, _world) do
    name = Targets.score_name(entity)

    Enum.all?(ranges, fn {objective, bounds} ->
      with %{value: value} <- Scoreboard.score(name, objective),
           do: within?(bounds, value),
           else: (_ -> false)
    end)
  end

  defp test?({:entity, parts}, %{entity: entity}, world),
    do: Enum.all?(parts, &part?(&1, entity, world))

  defp part?({:plain, test}, entity, world),
    do:
      Predicate.match?(
        test,
        %{type: Targets.type_of(entity), position: {entity.x, entity.y, entity.z}},
        world
      )

  defp part?({:location, tests}, entity, world),
    do: at?(tests, {entity.x, entity.y, entity.z}, world)

  defp part?({:stepping_on, tests}, entity, world) do
    below = {floor(entity.x) + 0.5, floor(entity.y - 1.0e-5) + 0.5, floor(entity.z) + 0.5}
    on?(entity, "OnGround") and at?(tests, below, world)
  end

  defp part?({:slots, slots}, entity, world) do
    Enum.all?(slots, fn {slots, test} ->
      {:entity, [entity]}
      |> Slots.read(slots)
      |> Enum.any?(&item?(test, &1, world))
    end)
  end

  defp part?({:flags, flags}, entity, _world),
    do: Enum.all?(flags, fn {flag, expected} -> expected in [nil, flag(flag, entity)] end)

  defp part?({:effects, effects}, entity, _world) do
    active =
      case data(entity)["active_effects"] do
        {:list, _} = list -> Map.new(NBT.items(list), fn {_, e} -> {elem(e["id"], 1), e} end)
        _ -> %{}
      end

    Enum.all?(effects, fn {name, amplifier, duration, ambient, visible} ->
      with %{^name => effect} <- active do
        within?(amplifier, whole(effect["amplifier"], 0)) and
          within?(duration, whole(effect["duration"], 0)) and
          ambient in [nil, whole(effect["ambient"], 0) != 0] and
          visible in [nil, whole(effect["show_particles"], 1) != 0]
      else
        _ -> false
      end
    end)
  end

  defp part?({:nbt, pattern}, entity, _world),
    do: NBT.contains?({:compound, data(entity)}, pattern)

  defp part?({:team, name}, entity, _world) do
    team = Scoreboard.team_of(Targets.score_name(entity))
    team != nil and team.name == name
  end

  defp part?({:tags, any, all, none}, entity, _world) do
    tags = Targets.tags(entity)

    (any == nil or Enum.any?(any, &(&1 in tags))) and
      (none == nil or not Enum.any?(none, &(&1 in tags))) and
      (all == nil or Enum.all?(all, &(&1 in tags)))
  end

  defp part?({:movement, asked}, entity, _world) do
    {x, y, z} = velocity(entity)

    Enum.all?(asked, fn {key, bounds} ->
      within?(
        bounds,
        case key do
          "x" -> x
          "y" -> y
          "z" -> z
          "speed" -> :math.sqrt(x * x + y * y + z * z)
          "horizontal_speed" -> :math.sqrt(x * x + z * z)
          "vertical_speed" -> abs(y)
          "fall_distance" -> decimal(data(entity)["fall_distance"])
        end
      )
    end)
  end

  defp part?({:player, _tests}, %{kind: :body}, _world), do: false

  defp part?({:player, tests}, player, _world) do
    Enum.all?(tests, fn
      {:number, name, bounds} ->
        within?(bounds, whole(data(player)[name], 0))

      {:mode, modes} ->
        to_string(Targets.game_mode(player)) in modes

      {:food, level, saturation} ->
        within?(level, whole(data(player)["foodLevel"], 0)) and
          within?(saturation, decimal(data(player)["foodSaturationLevel"]))
    end)
  end

  # ---- What it asks of an entity ----

  # What asks nothing holds for an empty slot too.
  defp item?({:item, []}, nil, _world), do: true
  defp item?(test, stack, world), do: stack != nil and Predicate.match?(test, stack, world)

  # Asked once for each command: all parts see the same moment.
  defp data(entity) do
    case Process.get(@key) do
      nil ->
        fields =
          case EntityData.read([entity]) do
            [{_, {:compound, fields}}] -> fields
            [] -> %{}
          end

        Process.put(@key, fields)
        fields

      fields ->
        fields
    end
  end

  defp flag("is_on_ground", entity), do: on?(entity, "OnGround")
  defp flag("is_on_fire", entity), do: whole(data(entity)["Fire"], 0) > 0
  defp flag("is_fall_flying", entity), do: on?(entity, "FallFlying")

  defp flag("is_flying", entity) do
    with {:compound, abilities} <- data(entity)["abilities"],
         true <- whole(abilities["flying"], 0) != 0,
         do: true,
         else: (_ -> on?(entity, "FallFlying"))
  end

  # What does not live has no age, and passes.
  defp flag("is_baby", entity) do
    if EntityTypes.living?(Targets.type_of(entity)),
      do: on?(entity, "IsBaby") or whole(data(entity)["Age"], 0) < 0
  end

  # Only a player does these here.
  defp flag(_flag, %{kind: :body}), do: false

  defp flag(flag, %{pid: pid}) do
    case Valimc.Player.PlayerList.get(pid) do
      {:ok, %{input: input} = player} ->
        case flag do
          "is_sneaking" -> Map.get(player, :pose) == :crouching
          "is_sprinting" -> Valimc.Living.Attributes.sprinting?(input.shared_flags)
          "is_swimming" -> player.motion.swimming
        end

      _ ->
        false
    end
  end

  # Blocks a second, as a client moved a player or as its motion moves a body.
  defp velocity(entity) do
    known =
      with %{pid: pid} <- entity,
           {:ok, %{motion: %{known_movement: movement}}} <- Valimc.Player.PlayerList.get(pid) do
        movement
      else
        _ ->
          case data(entity)["Motion"] do
            {:list, _} = list -> list |> NBT.items() |> Enum.map(&decimal/1) |> List.to_tuple()
            _ -> {0.0, 0.0, 0.0}
          end
      end

    {x, y, z} = known
    {x * 20, y * 20, z * 20}
  end

  defp on?(entity, name), do: whole(data(entity)[name], 0) != 0
  defp whole(nil, default), do: default
  defp whole(tag, _default), do: NBT.to_integer(tag, 32)
  defp decimal({:double, <<value::float-64>>}), do: value
  defp decimal({:float, <<value::float-32>>}), do: value
  defp decimal(_), do: 0.0

  # ---- What it asks of the world ----

  defp world(%{origin: origin, dimension: dimension}) do
    %{
      origin: origin,
      dimension: dimension,
      block: &Checks.block(dimension, &1),
      biome: &Checks.biome(dimension, &1)
    }
  end

  defp at?(tests, position, world) do
    Enum.all?(tests, fn
      {:fluid, fluids} ->
        {x, y, z} = position
        state = world.block.({floor(x), floor(y), floor(z)})
        state != nil and fluid(BlockFacts.fluid(state)) in fluids

      test ->
        Predicate.match?(test, position, world)
    end)
  end

  defp fluid(%{kind: :empty}), do: fluid("empty")
  defp fluid(%{kind: kind, source: true}), do: fluid(to_string(kind))
  defp fluid(%{kind: kind}), do: fluid("flowing_#{kind}")
  defp fluid(name), do: Enum.find_index(@fluids, &(&1 == name))

  defp within?({min, max}, value),
    do: (min == nil or value >= min) and (max == nil or value <= max)
end
