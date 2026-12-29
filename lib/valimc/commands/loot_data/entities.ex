defmodule Valimc.Commands.LootData.Entities do
  @moduledoc """
  What an entity and the source of its damage are tested by (`EntityPredicate` and all
  its parts, `DamageSourcePredicate`).

  An entity is one of `Valimc.Commands.LootData.Context`. Its saved compound, its
  published view and, for a player, its session say what it is. In play its owner is the
  one that asks: then what another process would have to be asked does not match.
  """
  import Valimc.Protocol.DataFields

  alias Valimc.Commands.{EntityData, Relations, Remote, Source, Targets}
  alias Valimc.Commands.LootData.{Context, Places}
  alias Valimc.Protocol.ItemPredicate, as: Items
  alias Valimc.Protocol.DataRegistries, as: Registries
  alias Valimc.Data.{BlockFacts, EffectTypes, EntityTypes, Float32, NBT}
  alias Valimc.Entity.Raiders
  alias Valimc.Living.Attributes
  alias Valimc.Menus.SlotRanges
  alias Valimc.Player.Advancements.Checks
  alias Valimc.Player.{Input, PlayerList}
  alias Valimc.Protocol.{ItemStack, Statistics}
  alias Valimc.World.{GameTick, Scoreboard}

  @player "minecraft:player"
  @flags ~w(is_on_ground is_on_fire is_sneaking is_sprinting is_swimming is_flying
            is_in_water is_fall_flying is_baby)
  @movements ~w(x y z speed horizontal_speed vertical_speed fall_distance)
  @worn ~w(head chest legs feet body saddle mainhand offhand)
  @slots %{
    "mainhand" => 98,
    "offhand" => 99,
    "feet" => 100,
    "legs" => 101,
    "chest" => 102,
    "head" => 103,
    "body" => 105,
    "saddle" => 106
  }
  @inputs ~w(forward backward left right jump sneak sprint)
  @modes ~w(survival creative adventure spectator)
  @cubes ~w(minecraft:slime minecraft:magma_cube minecraft:sulfur_cube)
  @raiders ~w(minecraft:evoker minecraft:illusioner minecraft:pillager minecraft:ravager
              minecraft:vindicator minecraft:witch)

  # ## Reading

  @doc "`EntityPredicate.CODEC`: its parts, in the order they are asked."
  def read(tag) do
    parts =
      for {key, value} <- fields!(tag) do
        name = short(id!({:string, key}))
        required!(%{name => value}, name, &{order(name), name, part(name, &1)})
      end

    for {_, name, test} <- Enum.sort_by(parts, &elem(&1, 0)), do: {name, test}
  end

  # What costs more is asked last (`PREDICATE_TYPE_ORDER`).
  defp order("entity_type"), do: -1

  defp order(name)
       when name in ~w(vehicle passenger targeted_entity type_specific/player),
       do: 1

  defp order("nbt"), do: 2
  defp order(_name), do: 0

  defp part("entity_type", tag), do: Registries.set!(tag, "minecraft:entity_type")

  defp part(name, tag) when name in ~w(location stepping_on movement_affected_by),
    do: Places.read(tag)

  defp part("distance", tag), do: decimals!(tag, ~w(x y z horizontal absolute))
  defp part("movement", tag), do: decimals!(tag, @movements)
  defp part("effects", tag), do: Items.effects!(tag)
  defp part("nbt", tag), do: Items.compound!(tag)
  defp part("flags", tag), do: flags!(tag, @flags)

  defp part("equipment", tag) do
    fields = fields!(tag)

    for slot <- @worn,
        is_map_key(fields, slot),
        do: {[@slots[slot]], required!(fields, slot, &Items.read/1)}
  end

  defp part("slots", tag) do
    for {range, item} <- fields!(tag) do
      slots = SlotRanges.slots(range) || refuse!("there are no slots #{range}")
      {slots, Items.read(item)}
    end
  end

  defp part("periodic_tick", tag), do: int!(tag, 1..2_147_483_647)
  defp part(name, tag) when name in ~w(vehicle passenger targeted_entity), do: read(tag)
  defp part("team", tag), do: string!(tag)
  defp part("components", tag), do: Items.exact!(tag)
  defp part("predicates", tag), do: Items.partial!(tag)

  defp part("entity_tags", tag) do
    fields = fields!(tag)
    tags = &list!(&1, fn tag -> string!(tag) end)
    for key <- ~w(any_of all_of none_of), do: optional!(fields, key, nil, tags)
  end

  defp part("type_specific/fishing_hook", tag),
    do: tag |> fields!() |> optional!("in_open_water", nil, &flag!/1)

  defp part("type_specific/sheep", tag),
    do: tag |> fields!() |> optional!("sheared", nil, &flag!/1)

  defp part("type_specific/cube_mob", tag),
    do: tag |> fields!() |> optional!("size", {nil, nil}, &Items.bounds!/1)

  defp part("type_specific/raider", tag) do
    fields = fields!(tag)

    {optional!(fields, "has_raid", false, &flag!/1),
     optional!(fields, "is_captain", false, &flag!/1)}
  end

  defp part("type_specific/player", tag) do
    fields = fields!(tag)

    %{
      level: optional!(fields, "level", {nil, nil}, &Items.bounds!/1),
      food: optional!(fields, "food", {{nil, nil}, {nil, nil}}, &food!/1),
      modes: optional!(fields, "gamemode", nil, &list!(&1, fn tag -> one_of!(tag, @modes) end)),
      stats: optional!(fields, "stats", [], &list!(&1, fn tag -> stat!(tag) end)),
      recipes: optional!(fields, "recipes", %{}, &recipes!/1),
      advancements: optional!(fields, "advancements", %{}, &advancements!/1),
      looking_at: optional!(fields, "looking_at", nil, &read/1),
      input: optional!(fields, "input", [], &flags!(&1, @inputs))
    }
  end

  defp part("type_specific/lightning", tag) do
    fields = fields!(tag)

    {optional!(fields, "blocks_set_on_fire", {nil, nil}, &Items.bounds!/1),
     optional!(fields, "entity_struck", nil, &read/1)}
  end

  defp part(name, _tag), do: refuse!("there is no entity predicate #{name}")

  defp decimals!(tag, names) do
    fields = fields!(tag)

    for name <- names,
        is_map_key(fields, name),
        do: {name, required!(fields, name, &Items.decimal_bounds!/1)}
  end

  defp flags!(tag, names) do
    fields = fields!(tag)

    for name <- names,
        is_map_key(fields, name),
        do: {name, required!(fields, name, &flag!/1)}
  end

  defp food!(tag) do
    fields = fields!(tag)

    {optional!(fields, "level", {nil, nil}, &Items.bounds!/1),
     optional!(fields, "saturation", {nil, nil}, &Items.decimal_bounds!/1)}
  end

  defp stat!(tag) do
    {type, fields} = typed!(tag)
    stat = required!(fields, "stat", &id!/1)
    key = Statistics.named(type, stat) || refuse!("there is no statistic #{type} #{stat}")
    {key, optional!(fields, "value", {nil, nil}, &Items.bounds!/1)}
  end

  defp recipes!(tag),
    do: Map.new(fields!(tag), fn {name, known} -> {id!({:string, name}), flag!(known)} end)

  defp advancements!(tag) do
    Map.new(fields!(tag), fn
      {name, {:compound, criteria}} ->
        {id!({:string, name}), Map.new(criteria, fn {name, done} -> {name, flag!(done)} end)}

      {name, done} ->
        {id!({:string, name}), flag!(done)}
    end)
  end

  @doc "`DamageSourcePredicate.CODEC`"
  def read_source(tag) do
    fields = fields!(tag)

    kind = fn tag ->
      fields = fields!(tag)

      types =
        required!(fields, "id", &{tag_name(&1), Registries.set!(&1, "minecraft:damage_type")})

      {types, required!(fields, "expected", &flag!/1)}
    end

    %{
      tags: optional!(fields, "tags", [], &list!(&1, kind)),
      direct: optional!(fields, "direct_entity", nil, &read/1),
      source: optional!(fields, "source_entity", nil, &read/1),
      is_direct: optional!(fields, "is_direct", nil, &flag!/1)
    }
  end

  defp tag_name({:string, "#" <> name}), do: id!({:string, name})
  defp tag_name(_types), do: nil

  # ## Asking

  @doc """
  Whether damage of `source` passes a test: `%{type, tags, direct, source, is_direct}`, of
  which the type is nil where only its tags are known.
  """
  def source?(test, source, context) do
    Enum.all?(test.tags, fn {types, expected} -> damage?(types, source) == expected end) and
      (test.direct == nil or passes?(test.direct, source.direct, context)) and
      (test.source == nil or passes?(test.source, source.source, context)) and
      test.is_direct in [nil, source.is_direct]
  end

  defp damage?({tag, _types}, %{type: nil, tags: tags}), do: tag in tags
  defp damage?({_tag, types}, %{type: type}), do: type in types

  @doc "`EntityPredicate.matches`: no entity never does."
  def passes?(_parts, nil, _context), do: false

  def passes?(parts, entity, context),
    do: Enum.all?(parts, fn {name, test} -> holds?(name, test, entity, context) end)

  defp holds?("entity_type", types, entity, _context), do: Context.type(entity) in types

  defp holds?("location", tests, entity, context),
    do: Places.match?(tests, Context.position(entity), context)

  defp holds?("stepping_on", tests, entity, context),
    do: on?(entity, "OnGround") and Places.match?(tests, below(entity, 1.0e-5), context)

  # `getBlockPosBelowThatAffectsMyMovement`
  defp holds?("movement_affected_by", tests, entity, context),
    do: Places.match?(tests, below(entity, 0.500001), context)

  defp holds?("distance", _tests, _entity, %{origin: nil}), do: false

  defp holds?("distance", tests, entity, %{origin: {ox, oy, oz}}) do
    {x, y, z} = Context.position(entity)
    [x, y, z] = for {a, b} <- [{ox, x}, {oy, y}, {oz, z}], do: Float32.round(a - b)

    ranges?(tests, fn
      "x" -> abs(x)
      "y" -> abs(y)
      "z" -> abs(z)
      "horizontal" -> {:squared, Float32.round(Float32.round(x * x) + Float32.round(z * z))}
      "absolute" -> {:squared, squared(x, y, z)}
    end)
  end

  defp holds?("distance", _tests, _entity, _context), do: false

  defp holds?("movement", tests, entity, _context) do
    {x, y, z} = velocity(entity)

    ranges?(tests, fn
      "x" -> x
      "y" -> y
      "z" -> z
      "speed" -> {:squared, x * x + y * y + z * z}
      "horizontal_speed" -> {:squared, x * x + z * z}
      "vertical_speed" -> abs(y)
      "fall_distance" -> decimal(Context.data(entity)["fall_distance"])
    end)
  end

  defp holds?("effects", effects, entity, _context) do
    active =
      case Context.data(entity)["active_effects"] do
        {:list, _} = list -> for {:compound, e} <- NBT.items(list), into: %{}, do: {effect(e), e}
        _ -> %{}
      end

    living?(entity) and
      Enum.all?(effects, fn {id, asked} ->
        with %{^id => e} <- active do
          Items.effect?(
            asked,
            whole(e["amplifier"], 0),
            whole(e["duration"], 0),
            whole(e["ambient"], 0) != 0,
            whole(e["show_particles"], 1) != 0
          )
        else
          _ -> false
        end
      end)
  end

  defp holds?("nbt", pattern, entity, _context),
    do: NBT.contains?({:compound, compared(entity)}, pattern)

  defp holds?("flags", flags, entity, _context),
    do: Enum.all?(flags, fn {flag, expected} -> flag(flag, entity) in [nil, expected] end)

  defp holds?("equipment", worn, entity, _context), do: living?(entity) and slots?(worn, entity)
  defp holds?("slots", slots, entity, _context), do: slots?(slots, entity)

  # How long an entity has lived is its owner's; the game's time runs beside it.
  defp holds?("periodic_tick", period, entity, _context),
    do: rem(GameTick.current() + (Map.get(entity, :entity_id) || 0), period) == 0

  defp holds?("vehicle", test, entity, context),
    do: Enum.any?(related("vehicle", entity), &passes?(test, &1, context))

  defp holds?("passenger", test, entity, context),
    do: Enum.any?(related("passengers", entity), &passes?(test, &1, context))

  defp holds?("targeted_entity", test, entity, context) do
    Context.type(entity) != "minecraft:interaction" and
      Enum.any?(related("target", entity), &passes?(test, &1, context))
  end

  defp holds?("team", name, entity, _context) do
    with holder when holder != nil <- Context.score_name(%{entities: %{"this" => entity}}, "this"),
         %{name: ^name} <- Scoreboard.team_of(holder),
         do: true,
         else: (_ -> false)
  end

  defp holds?("components", matchers, entity, _context), do: components?(matchers, entity)
  defp holds?("predicates", matchers, entity, _context), do: components?(matchers, entity)

  defp holds?("entity_tags", [any, all, none], entity, _context) do
    tags = tags(entity)

    (any == nil or Enum.any?(any, &(&1 in tags))) and
      (none == nil or not Enum.any?(none, &(&1 in tags))) and
      (all == nil or Enum.all?(all, &(&1 in tags)))
  end

  defp holds?("type_specific/fishing_hook", nil, _entity, _context), do: true

  # What each kind of these is asked for is known of one in play by its `:properties`.
  defp holds?("type_specific/fishing_hook", open, entity, _context) do
    Context.type(entity) == "minecraft:fishing_bobber" and
      property(entity, "fishing_hook/in_open_water", fn -> nil end) == "#{open}"
  end

  defp holds?("type_specific/sheep", sheared, entity, _context) do
    Context.type(entity) == "minecraft:sheep" and
      (sheared == nil or
         property(entity, "sheep/sheared", fn -> on?(entity, "Sheared") end) == "#{sheared}")
  end

  # The size is saved less one.
  defp holds?("type_specific/cube_mob", size, entity, _context) do
    saved = fn -> whole(Context.data(entity)["Size"], 0) + 1 end

    Context.type(entity) in @cubes and
      Items.within?(size, entity |> property("cube_mob/size", saved) |> String.to_integer())
  end

  defp holds?("type_specific/raider", {raid, captain}, entity, context) do
    raided = fn -> Places.raid?(Context.position(entity), context) end

    Context.type(entity) in @raiders and
      property(entity, "raider/is_captain", fn -> captain?(entity) end) == "#{captain}" and
      property(entity, "raider/has_raid", raided) == "#{raid}"
  end

  # What it struck is asked of those still alive.
  defp holds?("type_specific/lightning", {fires, struck}, entity, context) do
    with "minecraft:lightning_bolt" <- Context.type(entity),
         {burning, uuids} <- EntityData.lightning(entity) do
      Items.within?(fires, burning) and
        (struck == nil or
           Enum.any?(uuids, fn uuid ->
             seen = Targets.by_id(source(entity), uuid)
             seen != nil and Targets.alive?(seen) and passes?(struck, seen, context)
           end))
    else
      _ -> false
    end
  end

  defp holds?("type_specific/player", asked, entity, context) do
    with @player <- Context.type(entity), %{} = row <- row(entity) do
      row_as?(asked, row) and session_as?(asked, entity) and
        (asked.looking_at == nil or sees?(asked.looking_at, entity, context))
    else
      _ -> false
    end
  end

  # ---- A player ----

  defp row_as?(asked, row) do
    {level, saturation} = asked.food

    Items.within?(asked.level, row.progression.experience.level) and
      Items.within?(level, row.food.level) and Items.within?(saturation, row.food.saturation) and
      (asked.modes == nil or to_string(row.game_mode.current) in asked.modes) and
      Enum.all?(asked.input, fn {key, expected} -> pressed?(row.input, key) == expected end)
  end

  defp pressed?(input, "sneak"), do: Input.pressed?(input, :shift)
  defp pressed?(input, key), do: Input.pressed?(input, String.to_existing_atom(key))

  # What only its session knows.
  defp session_as?(%{stats: [], recipes: recipes, advancements: advancements}, _entity)
       when recipes == %{} and advancements == %{},
       do: true

  defp session_as?(asked, %{pid: _} = entity) do
    known = Map.take(asked, [:recipes, :advancements])
    ask = {:player_facts, Enum.map(asked.stats, &elem(&1, 0)), known}

    case Remote.run_all([entity], fn _ -> ask end) do
      [{_, {counts, true}}] ->
        asked.stats
        |> Enum.zip(counts)
        |> Enum.all?(fn {{_, range}, count} -> Items.within?(range, count) end)

      _ ->
        false
    end
  end

  defp session_as?(_asked, _entity), do: false

  defp sees?(test, %{pid: _} = entity, context) do
    with [{_, uuid}] when is_binary(uuid) <- Remote.run_all([entity], fn _ -> :looking_at end),
         %{} = seen <- Targets.by_id(source(entity), uuid) do
      passes?(test, seen, %{context | origin: Context.position(entity)})
    else
      _ -> false
    end
  end

  defp sees?(_test, _entity, _context), do: false

  defp row(%{pid: pid}), do: with({:ok, row} <- PlayerList.get(pid), do: row, else: (_ -> nil))

  defp row(%{uuid: uuid}) when is_binary(uuid),
    do: with({_, row} <- PlayerList.find(uuid), do: row)

  defp row(_entity), do: nil

  # ---- What it asks of an entity ----

  defp property(%{properties: %{} = properties}, name, _else) when is_map_key(properties, name),
    do: properties[name]

  defp property(_entity, _name, else_), do: "#{else_.()}"

  # An entity's place in the block `down` below its feet, in the middle of it.
  defp below(entity, down) do
    {x, y, z} = Context.position(entity)
    {floor(x) + 0.5, floor(y - down) + 0.5, floor(z) + 0.5}
  end

  defp squared(x, y, z) do
    [x, y, z] = for n <- [x, y, z], do: Float32.round(n * n)
    Float32.round(Float32.round(x + y) + z)
  end

  defp ranges?(tests, value) do
    Enum.all?(tests, fn {name, {min, max} = range} ->
      case value.(name) do
        {:squared, value} ->
          Items.within?({min && min * min, max && max * max}, value)

        value ->
          Items.within?(range, value)
      end
    end)
  end

  defp slots?(slots, entity) do
    Enum.all?(slots, fn {slots, test} ->
      entity |> Context.slots(slots) |> Enum.any?(&Items.passes?(test, &1))
    end)
  end

  defp components?(matchers, entity) do
    components = Context.entity_components(entity)
    Items.matches?(matchers, &components[&1])
  end

  # A player's holds what it has selected too (`getEntityTagToCompare`).
  defp compared(entity) do
    fields = Context.data(entity)

    with @player <- Context.type(entity),
         false <- is_map_key(fields, "SelectedItem"),
         [%ItemStack{} = stack] <- Context.slots(entity, [@slots["mainhand"]]) do
      Map.put(fields, "SelectedItem", Valimc.Protocol.ItemData.tag(stack))
    else
      _ -> fields
    end
  end

  # Another entity is found among the published ones, by a source that is `entity`.
  defp related("vehicle", %{kind: :known} = entity), do: List.wrap(entity[:vehicle])
  defp related(_relation, %{kind: :known}), do: []

  defp related(relation, entity),
    do: relation |> Relations.follow([source(entity)]) |> Enum.map(&Source.entity/1)

  defp source(entity),
    do: Source.with_entity(%Source{level: 0, dimension: Map.get(entity, :dimension)}, entity)

  defp tags(%{kind: :known} = entity) do
    case Context.data(entity)["Tags"] do
      {:list, _} = tags -> for {:string, tag} <- NBT.items(tags), do: tag
      _ -> []
    end
  end

  defp tags(entity), do: Targets.tags(entity)

  defp living?(entity), do: EntityTypes.living?(Context.type(entity))

  # `Raider.isCaptain`
  defp captain?(entity) do
    banner = Raiders.ominous_banner()

    with true <- on?(entity, "PatrolLeader"),
         [%ItemStack{count: 1} = worn] <- Context.slots(entity, [@slots["head"]]),
         do: ItemStack.identity_key(worn) == ItemStack.identity_key(banner),
         else: (_ -> false)
  end

  defp flag("is_on_ground", entity), do: on?(entity, "OnGround")
  defp flag("is_on_fire", entity), do: whole(Context.data(entity)["Fire"], 0) > 0

  # What does not live neither glides nor has an age, and passes.
  defp flag("is_fall_flying", entity), do: if(living?(entity), do: on?(entity, "FallFlying"))

  defp flag("is_baby", entity) do
    if living?(entity),
      do: on?(entity, "IsBaby") or whole(Context.data(entity)["Age"], 0) < 0
  end

  defp flag("is_flying", entity) do
    with {:compound, abilities} <- Context.data(entity)["abilities"],
         true <- whole(abilities["flying"], 0) != 0,
         do: true,
         else: (_ -> on?(entity, "FallFlying"))
  end

  defp flag("is_in_water", entity), do: in_water?(entity)

  # Only a player does the others here.
  defp flag(flag, entity) do
    with @player <- Context.type(entity), %{input: input} = row <- row(entity) do
      case flag do
        "is_sneaking" -> Map.get(row, :pose) == :crouching
        "is_sprinting" -> Attributes.sprinting?(input.shared_flags)
        "is_swimming" -> row.motion.swimming
      end
    else
      _ -> false
    end
  end

  defp size(%{width: width, height: height}), do: {width, height}

  defp size(player) do
    {:ok, size} = Valimc.Living.PlayerBody.dimensions(player)
    {size["width"], size["height"]}
  end

  # Water over the lower side of the box (`updateFluidInteraction`).
  defp in_water?(%{dimension: dimension} = entity) do
    {x, y, z} = Context.position(entity)
    {width, height} = size(entity)
    half = width / 2 - 0.001
    water = &(Checks.block(dimension, &1) |> BlockFacts.fluid())

    cells =
      for cx <- floor(x - half)..floor(x + half),
          cy <- floor(y + 0.001)..floor(y + height - 0.001),
          cz <- floor(z - half)..floor(z + half),
          do: {cx, cy, cz}

    Enum.any?(cells, fn {cx, cy, cz} = cell ->
      Checks.block(dimension, cell) != nil and
        case water.(cell) do
          %{kind: :water} = fluid ->
            above = {cx, cy + 1, cz}

            full =
              Checks.block(dimension, above) != nil and match?(%{kind: :water}, water.(above))

            cy + if(full, do: 1.0, else: fluid.amount / 9) >= y + 0.001

          _ ->
            false
        end
    end)
  end

  defp in_water?(_entity), do: false

  # Blocks a second, as a client moved a player or as its motion moves a body.
  defp velocity(entity) do
    {x, y, z} =
      with @player <- Context.type(entity),
           %{motion: %{known_movement: movement}} <- row(entity) do
        movement
      else
        _ ->
          case Context.data(entity)["Motion"] do
            {:list, _} = list -> list |> NBT.items() |> Enum.map(&decimal/1) |> List.to_tuple()
            _ -> {0.0, 0.0, 0.0}
          end
      end

    {x * 20, y * 20, z * 20}
  end

  defp effect(%{"id" => {:string, id}}), do: EffectTypes.id(id)
  defp effect(_fields), do: nil

  defp on?(entity, name), do: whole(Context.data(entity)[name], 0) != 0

  defp whole(nil, default), do: default
  defp whole(tag, default), do: NBT.to_integer(tag, 32) || default

  defp decimal(nil), do: 0.0
  defp decimal(tag), do: NBT.to_double(tag) || 0.0
end
