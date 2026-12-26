defmodule Valimc.Player.PlayerTag do
  @moduledoc """
  A player as the compound vanilla saves (`ServerPlayer.saveWithoutId`), read
  from its durable state (`Valimc.Player.State`) and back (VMC-055c): what a
  player file holds. `/data get`, `nbt=` and `nbt` text read a live player's
  with its `SelectedItem` (`NbtPredicate.getEntityTagToCompare`, VMC-053q1), in
  its own session; vanilla lets no command write it.

  Effects are in it twice, as vanilla saves them: the effects themselves and
  the modifiers they put on its attributes, which ValiMC works out instead.

  Left out: its mind, which it does not hold here.
  The vehicle it left the game in, the parrots on its shoulders and its pearls
  in flight are whole entities, which the import and export read and write
  (`Valimc.Storage.Anvil.Players`).
  """
  alias Valimc.Data.{EffectTypes, Float32, HostileFacts, NBT}
  alias Valimc.Entity.{EntityData, EntityTag, Tags}
  alias Valimc.Living.{Effects, OwnAttributes, Weapons}
  alias Valimc.Menus.Inventory

  alias Valimc.Player.{
    Experience,
    Food,
    GameMode,
    Packets,
    Progression,
    RecipeBook,
    State,
    Warnings
  }

  alias Valimc.Protocol.ItemData
  alias Valimc.World.{Dimension, GameTick, Waypoints}

  # The slots of `equipment`, by where the inventory has them.
  @worn %{"feet" => 8, "legs" => 7, "chest" => 6, "head" => 5, "offhand" => 45}
  # Vanilla's own bounds of a position, within ValiMC's.
  @far 29_999_984.0
  @high 1_000_000.0
  @int 2_147_483_647
  @attributes MapSet.new(Weapons.player_attributes())

  # Every name `of/2` may write.
  @held ~w(Pos Motion Rotation fall_distance Fire Air OnGround Invulnerable PortalCooldown UUID
           TicksFrozen Health HurtTime DeathTime AbsorptionAmount FallFlying attributes
           active_effects sleeping_pos DataVersion SleepTimer XpP XpLevel XpTotal XpSeed Score
           foodLevel foodTickTimer foodSaturationLevel foodExhaustionLevel abilities EnderItems
           playerGameType previousPlayerGameType seenCredits Dimension
           spawn_extra_particles_on_fall recipeBook entered_nether_pos raid_omen_position
           LastDeathLocation respawn warden_spawn_tracker Tags Inventory SelectedItemSlot
           equipment locator_bar_icon post_effects)

  @doc "The names of a player file that ValiMC holds itself."
  def held, do: @held

  # ## A live player

  @doc "The fields of the player of session `state`."
  def read(%{player: player, inventory: inventory} = state) do
    kept = %{
      recipes: RecipeBook.known(state),
      recipe_book: RecipeBook.book(state),
      entered_nether: Map.get(state, :entered_nether)
    }

    selected = Inventory.get(inventory, 36 + inventory.selected)

    player
    |> State.capture(inventory, kept)
    |> of(player.uuid)
    |> Map.merge(%{
      "OnGround" => flag(Map.get(player.motion, :on_ground, true)),
      "FallFlying" => flag(Map.get(player, :pose) == :fall_flying),
      "SleepTimer" => {:short, sleep_ticks(player)}
    })
    |> Map.merge(struck_by(player.living.hurt_by))
    |> Map.merge(shoulders(Map.get(player, :shoulders, %{})))
    |> put("sleeping_pos", Packets.sleeping_pos(player), nil, &cell/1)
    |> put("SelectedItem", selected, nil, &ItemData.tag/1)
  end

  defp sleep_ticks(%{sleeping: %{ticks: ticks}}), do: ticks
  defp sleep_ticks(_player), do: 0

  # `getLastHurtByMob`, forgotten after 100 ticks.
  defp struck_by({%{uuid: <<_::128>> = uuid}, at}) do
    case GameTick.current() - at do
      ago when ago <= 100 ->
        %{
          "last_hurt_by_mob" => {:int_array, uuid},
          "ticks_since_last_hurt_by_mob" => {:int, ago}
        }

      _ ->
        %{}
    end
  end

  defp struck_by(_none), do: %{}

  # The parrots on its shoulders, each as itself with its type.
  defp shoulders(shoulders) do
    for {side, bird} <- shoulders,
        into: %{},
        do: {
          shoulder(side),
          {:compound, Map.put(EntityData.of(bird), "id", {:string, bird.type})}
        }
  end

  @doc "The name of what sits on the shoulder `side`."
  def shoulder(:left), do: "ShoulderEntityLeft"
  def shoulder(:right), do: "ShoulderEntityRight"

  # ## Of a state

  @doc "What vanilla saves of the player `uuid` whose durable state is `state`; its game mode is set."
  def of(%State{} = state, <<_::128>> = uuid) do
    [whole(state, uuid), living(state), own(state), Tags.put(%{}, state.tags)]
    |> Enum.reduce(items(state), &Map.merge/2)
  end

  defp whole(state, uuid) do
    %{x: x, y: y, z: z, yaw: yaw, pitch: pitch} = state.pose

    %{
      "Pos" => doubles({x, y, z}),
      "Motion" => doubles(state.velocity),
      "Rotation" => NBT.list([NBT.float(yaw), NBT.float(pitch)]),
      "fall_distance" => NBT.double(state.fall_distance * 1.0),
      "Fire" => {:short, max(-32_768, min(state.fire_ticks, 32_767))},
      "Air" => {:short, state.air_supply},
      "OnGround" => flag(state.fall_distance == 0.0 and not state.gliding),
      "Invulnerable" => flag(false),
      "PortalCooldown" => {:int, state.portal_cooldown},
      "UUID" => {:int_array, uuid}
    }
    |> put("TicksFrozen", state.frozen_ticks, 0, &{:int, &1})
  end

  defp living(state) do
    %{
      "Health" => NBT.float(state.health.value),
      "HurtTime" => {:short, state.health.hurt_ticks},
      "DeathTime" => {:short, state.health.death_ticks},
      "AbsorptionAmount" => NBT.float(state.absorption),
      "FallFlying" => flag(state.gliding)
    }
    |> Map.merge(EntityTag.living(%{effects: state.effects, attributes: attributes(state)}))
    |> put("sleeping_pos", state.sleeping, nil, &cell/1)
  end

  # Of its attributes what a command gave it and what its effects add.
  defp attributes(state) do
    own =
      Map.new(state.attributes, fn {name, entry} ->
        {name, %{entry | base: entry.base || Weapons.player_base(name)}}
      end)

    for {name, id, amount, op} <- effect_modifiers(state.effects),
        name in @attributes,
        reduce: own do
      all ->
        entry = Map.get(all, name, %{base: Weapons.player_base(name), modifiers: []})
        others = List.keydelete(entry.modifiers, id, 0)
        Map.put(all, name, %{entry | modifiers: others ++ [{id, amount, op}]})
    end
  end

  defp effect_modifiers(effects) do
    for {effect, [{_, amplifier, _, _, _} | _]} <- Enum.sort(effects),
        modifier <- HostileFacts.effect_modifiers(EffectTypes.name(effect), amplifier),
        do: modifier
  end

  defp own(state) do
    %{experience: xp} = state.progression
    food = state.food

    %{
      "DataVersion" => {:int, Valimc.Data.Version.data_version()},
      "SleepTimer" => {:short, 0},
      "XpP" => NBT.float(xp.progress),
      "XpLevel" => {:int, xp.level},
      "XpTotal" => {:int, xp.total},
      "XpSeed" => {:int, state.enchantment_seed},
      "Score" => {:int, xp.total},
      "foodLevel" => {:int, food.level},
      "foodTickTimer" => {:int, food.timer},
      "foodSaturationLevel" => NBT.float(food.saturation),
      "foodExhaustionLevel" => NBT.float(food.exhaustion),
      "abilities" => abilities(GameMode.abilities(state.game_mode, state.flying)),
      "EnderItems" => slots(state.ender_items),
      "playerGameType" => {:int, GameMode.id(state.game_mode.current)},
      "seenCredits" => flag(state.seen_credits),
      "Dimension" => dimension(state.dimension),
      "spawn_extra_particles_on_fall" => flag(false),
      "recipeBook" => recipe_book(state),
      "warden_spawn_tracker" =>
        {:compound,
         %{
           "ticks_since_last_warning" => {:int, state.warnings.since},
           "warning_level" => {:int, state.warnings.level},
           "cooldown_ticks" => {:int, state.warnings.cooldown}
         }}
    }
    |> put("previousPlayerGameType", state.game_mode.previous, nil, &{:int, GameMode.id(&1)})
    |> put("entered_nether_pos", state.entered_nether, nil, &doubles/1)
    |> put("raid_omen_position", state.raid_omen_position, nil, &cell/1)
    |> put("LastDeathLocation", state.last_death, nil, fn at ->
      {:compound, %{"dimension" => dimension(state.death_dimension), "pos" => cell(at)}}
    end)
    |> put("respawn", state.respawn, nil, &respawn/1)
    |> put("locator_bar_icon", Waypoints.write_icon(state.waypoint_icon), nil, & &1)
    |> put("post_effects", state.post_effects, [], fn ids ->
      NBT.list(Enum.map(ids, &{:string, &1}))
    end)
  end

  defp items(%State{inventory: inventory}) do
    hotbar = for n <- 0..8, stack = Inventory.get(inventory, 36 + n), do: {n, stack}
    main = for n <- 9..35, stack = Inventory.get(inventory, n), do: {n, stack}

    worn =
      for {slot, n} <- @worn,
          stack = Inventory.get(inventory, n),
          into: %{},
          do: {slot, ItemData.tag(stack)}

    %{
      "Inventory" => slots(hotbar ++ main),
      "SelectedItemSlot" => {:int, inventory.selected}
    }
    |> put("equipment", worn, %{}, &{:compound, &1})
  end

  defp slots(stacks) do
    NBT.list(
      for {slot, stack} <- Enum.sort_by(stacks, &elem(&1, 0)) do
        {:compound, item} = ItemData.tag(stack)
        {:compound, Map.put(item, "Slot", {:byte, slot})}
      end
    )
  end

  defp abilities(abilities) do
    {:compound,
     %{
       "invulnerable" => flag(abilities.invulnerable),
       "flying" => flag(abilities.flying),
       "mayfly" => flag(abilities.may_fly),
       "instabuild" => flag(abilities.infinite_materials),
       "mayBuild" => flag(abilities.may_build),
       "flySpeed" => NBT.float(abilities.flying_speed),
       "walkSpeed" => NBT.float(abilities.walking_speed)
     }}
  end

  # `ServerRecipeBook.Packed`. Each book's word in the names of its settings.
  @books %{crafting: "", furnace: "Furnace", blast_furnace: "BlastingFurnace", smoker: "Smoker"}

  defp recipe_book(%{recipes: known, recipe_book: %{new: new, settings: settings}}) do
    fields =
      for {book, word} <- @books,
          {name, value} <- Enum.zip(book_fields(word), Tuple.to_list(settings[book])),
          into: %{},
          do: {name, flag(value)}

    names = fn set -> NBT.list(for name <- Enum.sort(set), do: {:string, name}) end
    {:compound, Map.merge(fields, %{"recipes" => names.(known), "toBeDisplayed" => names.(new)})}
  end

  defp book_fields(word), do: ["is#{word}GuiOpen", "is#{word}FilteringCraftable"]

  defp respawn(point) do
    {:compound,
     %{
       "dimension" => dimension(point.dimension),
       "pos" => cell(point.position),
       "yaw" => NBT.float(point.yaw),
       "pitch" => NBT.float(point.pitch),
       "forced" => flag(point.forced)
     }}
  end

  defp cell({x, y, z}), do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}

  defp dimension(dimension), do: {:string, "minecraft:#{dimension}"}
  defp doubles({x, y, z}), do: NBT.list(for v <- [x, y, z], do: NBT.double(v * 1.0))
  defp flag(value), do: {:byte, if(value, do: 1, else: 0)}

  defp put(fields, _name, none, none, _encode), do: fields
  defp put(fields, name, value, _none, encode), do: Map.put(fields, name, encode.(value))

  # ## To a state

  @doc """
  The durable state vanilla's `fields` of a player give, with vanilla's
  defaults where one is missing or of another kind and numbers brought within
  what a state takes. A player without a place, or in a dimension that is not
  here, is at `spawn` (`Settings`' spawn).
  """
  def state(fields, spawn) do
    {effects, attributes} = EntityTag.read_living(fields)
    effects = Map.filter(effects, &Effects.valid?(Map.new([&1])))
    last_death = compound(fields["LastDeathLocation"])
    warnings = compound(fields["warden_spawn_tracker"])
    death_dimension = place(last_death["dimension"])
    seed = int(fields["XpSeed"], 0, (-@int - 1)..@int)

    struct!(
      State,
      Map.merge(stands(fields, spawn), %{
        velocity: velocity(fields["Motion"]),
        fall_distance: real(fields["fall_distance"], 0.0, 0.0, 60_000_000.0),
        fire_ticks: int(fields["Fire"], 0, -32_768..32_767),
        air_supply: int(fields["Air"], 300, -20..4800),
        frozen_ticks: int(fields["TicksFrozen"], 0, 0..140),
        portal_cooldown: int(fields["PortalCooldown"], 0, 0..@int),
        health: %{
          value: Float32.round(real(fields["Health"], 20.0, 0.0, 1024.0)),
          hurt_ticks: int(fields["HurtTime"], 0, 0..32_767),
          death_ticks: int(fields["DeathTime"], 0, 0..32_767)
        },
        absorption: Float32.round(real(fields["AbsorptionAmount"], 0.0, 0.0, 2048.0)),
        gliding: bool(fields["FallFlying"]),
        sleeping: position(fields["sleeping_pos"]),
        effects: effects,
        attributes: own_attributes(walking(attributes, fields), effects),
        tags: tags(fields["Tags"]),
        inventory: inventory(fields),
        ender_items:
          for({n, stack} <- stacks(fields["EnderItems"], 0..26), into: %{}, do: {n, stack}),
        progression: %Progression{experience: experience(fields)},
        food: %Food{
          level: int(fields["foodLevel"], 20, 0..20),
          saturation: Float32.round(real(fields["foodSaturationLevel"], 5.0, 0.0, 21.0)),
          exhaustion: Float32.round(real(fields["foodExhaustionLevel"], 0.0, 0.0, 40.0)),
          timer: int(fields["foodTickTimer"], 0, 0..80)
        },
        game_mode: game_mode(fields),
        flying: bool(compound(fields["abilities"])["flying"]),
        seen_credits: bool(fields["seenCredits"]),
        enchantment_seed: if(seed == 0, do: :rand.uniform(@int), else: seed),
        recipes: recipe_names(compound(fields["recipeBook"])["recipes"]),
        recipe_book: read_book(compound(fields["recipeBook"])),
        entered_nether: vector(fields["entered_nether_pos"]),
        raid_omen_position: position(fields["raid_omen_position"]),
        last_death: if(death_dimension, do: position(last_death["pos"])),
        death_dimension: death_dimension || :overworld,
        respawn: respawn_point(compound(fields["respawn"])),
        warnings: %{
          level: int(warnings["warning_level"], Warnings.none().level, 0..4),
          since: int(warnings["ticks_since_last_warning"], 0, 0..@int),
          cooldown: int(warnings["cooldown_ticks"], 0, 0..@int)
        },
        waypoint_icon: Waypoints.read_icon(fields["locator_bar_icon"]),
        post_effects: Valimc.Player.PostEffects.read(fields["post_effects"])
      })
    )
  end

  defp stands(fields, spawn) do
    dimension = place(fields["Dimension"] || {:string, "minecraft:overworld"})
    {yaw, pitch} = angles(fields["Rotation"])

    case {dimension, numbers(fields["Pos"])} do
      {dimension, [x, y, z]} when dimension != nil ->
        pose = %{x: within(x, @far), y: within(y, @high), z: within(z, @far)}
        %{dimension: dimension, pose: Map.merge(pose, %{yaw: yaw, pitch: pitch})}

      _ ->
        {x, y, z} = spawn.position
        pose = %{x: x + 0.5, y: y * 1.0, z: z + 0.5, yaw: spawn.yaw, pitch: spawn.pitch}
        %{dimension: spawn.dimension, pose: pose}
    end
  end

  defp angles(tag) do
    case numbers(tag) do
      [yaw, pitch] -> {yaw, pitch}
      _ -> {0.0, 0.0}
    end
  end

  # Each component past 10 is none, as `Entity.load` has it.
  defp velocity(tag) do
    case numbers(tag) do
      [_, _, _] = parts ->
        parts |> Enum.map(&if(abs(&1) > 10.0, do: 0.0, else: &1)) |> List.to_tuple()

      _ ->
        {0.0, 0.0, 0.0}
    end
  end

  defp vector(tag) do
    case numbers(tag) do
      [x, y, z] -> {x, y, z}
      _ -> nil
    end
  end

  # The numbers of a list, without what is none (NaN, an infinity).
  defp numbers({:list, {:double, values}}), do: for(<<value::float-64>> <- values, do: value)
  defp numbers({:list, {:float, values}}), do: for(<<value::float-32>> <- values, do: value)
  defp numbers(_none), do: nil

  # `Player.readAdditionalSaveData` walks at the speed of its abilities.
  defp walking(attributes, fields) do
    speed = real(compound(fields["abilities"])["walkSpeed"], nil, 0.0, 1024.0)
    entry = Map.get(attributes, "minecraft:movement_speed", %{modifiers: []})
    base = speed || Weapons.player_base("minecraft:movement_speed")
    Map.put(attributes, "minecraft:movement_speed", Map.put(entry, :base, base))
  end

  # What a command gave it: without what its effects add, and without the bases
  # every player has.
  defp own_attributes(attributes, effects) do
    added = MapSet.new(effect_modifiers(effects), &elem(&1, 1))

    for {name, entry} <- attributes,
        name in @attributes,
        base <- [if(entry.base != Weapons.player_base(name), do: entry.base)],
        modifiers = Enum.reject(entry.modifiers, &(elem(&1, 0) in added)),
        own = {name, %{base: base, modifiers: modifiers}},
        OwnAttributes.valid?(Map.new([own])),
        into: %{},
        do: own
  end

  defp tags({:list, {:string, tags}}), do: tags |> Enum.uniq() |> Enum.take(1024)
  defp tags(_none), do: []

  defp inventory(fields) do
    carried =
      for {n, stack} <- stacks(fields["Inventory"], 0..35),
          into: %{},
          do: {if(n < 9, do: 36 + n, else: n), stack}

    worn =
      for {slot, tag} <- compound(fields["equipment"]),
          n = @worn[slot],
          stack = stack(tag),
          into: carried,
          do: {n, stack}

    %Inventory{slots: worn, selected: int(fields["SelectedItemSlot"], 0, 0..8)}
  end

  defp stacks({:list, {:compound, entries}}, range) do
    for %{"Slot" => {_, _} = slot} = entry <- entries,
        n = int(slot, -1, -128..127),
        n in range,
        stack = stack({:compound, Map.delete(entry, "Slot")}),
        do: {n, stack}
  end

  defp stacks(_none, _range), do: []

  @doc "The stack an item's `tag` describes, nil for none or one ValiMC does not hold."
  def stack(tag) do
    case ItemData.stack(tag) do
      {:ok, stack} -> stack
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp experience(fields) do
    progress = Float32.round(real(fields["XpP"], 0.0, 0.0, 1.0))

    %Experience{
      level: int(fields["XpLevel"], 0, 0..@int),
      progress: if(progress < 1.0, do: progress, else: 0.0),
      total: int(fields["XpTotal"], 0, 0..@int)
    }
  end

  defp game_mode(fields) do
    mode = fn name ->
      with {_, _} = tag <- fields[name],
           id when id in 0..3 <- int(tag, -1, -1..@int),
           do: GameMode.from_id(id),
           else: (_ -> nil)
    end

    if current = mode.("playerGameType"),
      do: %GameMode{current: current, previous: mode.("previousPlayerGameType")}
  end

  defp read_book(fields) do
    settings =
      Map.new(@books, fn {book, word} ->
        {book, word |> book_fields() |> Enum.map(&bool(fields[&1])) |> List.to_tuple()}
      end)

    %{new: recipe_names(fields["toBeDisplayed"]), settings: settings}
  end

  defp recipe_names({:list, {:string, names}}),
    do: names |> Enum.filter(&RecipeBook.recipe?/1) |> MapSet.new()

  defp recipe_names(_none), do: MapSet.new()

  defp respawn_point(fields) do
    with dimension when dimension != nil <- place(fields["dimension"]),
         {_, _, _} = position <- position(fields["pos"]) do
      %{
        dimension: dimension,
        position: position,
        yaw: real(fields["yaw"], 0.0, -180.0, 180.0),
        pitch: real(fields["pitch"], 0.0, -90.0, 90.0),
        forced: bool(fields["forced"])
      }
    else
      _ -> nil
    end
  end

  # ## Values

  defp compound({:compound, fields}), do: fields
  defp compound(_none), do: %{}

  defp place({:string, name}) do
    case Dimension.parse(name) do
      {:ok, dimension} -> dimension
      :error -> nil
    end
  end

  defp place(_none), do: nil

  # A block inside the world.
  defp position({:int_array, <<x::signed-32, y::signed-32, z::signed-32>>})
       when abs(x) <= 29_999_984 and abs(z) <= 29_999_984 and abs(y) <= 1_000_000,
       do: {x, y, z}

  defp position(_none), do: nil

  defp bool(tag), do: int(tag, 0, -128..127) != 0

  defp int(tag, default, low..high//_) do
    case tag && NBT.to_integer(tag, 64) do
      nil -> default
      value -> value |> max(low) |> min(high)
    end
  end

  defp real(tag, default, low, high) do
    case tag do
      {:float, <<value::float-32>>} ->
        value |> max(low) |> min(high)

      {:double, <<value::float-64>>} ->
        value |> max(low) |> min(high)

      {kind, value} when kind in [:byte, :short, :int, :long] ->
        (value * 1.0) |> max(low) |> min(high)

      _ ->
        default
    end
  end

  defp within(value, bound), do: value |> max(-bound) |> min(bound)
end
