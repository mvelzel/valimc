defmodule Valimc.Player.State do
  @moduledoc """
  A player's durable state (VMC-077i1): every field its file keeps, one typed
  struct with one codec.

  The file is a checkpoint of keyed records (`Valimc.Storage.Checkpoint`): one
  record per field, `{:player, field}`, one per occupied inventory slot,
  `{:slot, n}`, one per occupied ender chest slot, `{:ender, n}` (vanilla's
  `EnderItems`, VMC-032c3), one per parrot on a shoulder, `{:shoulder, side}`
  (VMC-043h), and one per type of statistic, `{:stats, type}`, so a player's
  changes diff into records as a section's do. Of older forms only the one
  from before statistics is read.

  `game_mode` nil means the server's default.
  """
  alias Valimc.Player.{GameMode, Food, Progression, Statistics}
  alias Valimc.Menus.Inventory

  alias Valimc.Data.Grid
  alias Valimc.Entity.Store
  alias Valimc.Living
  alias Valimc.Living.{Air, Burning, Effects, Freezing, Health}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.Storage.Checkpoint
  alias Valimc.World.Waypoints

  defstruct pose: %{x: 0.0, y: 64.0, z: 0.0, yaw: 0.0, pitch: 0.0},
            dimension: :overworld,
            inventory: %Inventory{},
            # VMC-032c3: the 27 ender chest slots (`PlayerEnderChestContainer`),
            # occupied ones only, by slot 0..26.
            ender_items: %{},
            # VMC-043h: the parrots on its shoulders (`Valimc.Player.Shoulders`).
            shoulders: %{},
            game_mode: nil,
            flying: false,
            health: %{value: 20.0, hurt_ticks: 0, death_ticks: 0},
            absorption: 0.0,
            effects: %{},
            fire_ticks: 0,
            air_supply: 300,
            frozen_ticks: 0,
            food: %Food{},
            progression: %Progression{},
            fall_distance: 0.0,
            velocity: {0.0, 0.0, 0.0},
            last_death: nil,
            death_dimension: :overworld,
            portal_cooldown: 0,
            seen_credits: false,
            # VMC-040a: the bed or anchor the player respawns at, and the bed it
            # sleeps in (it gets up when loaded).
            respawn: nil,
            sleeping: nil,
            # VMC-052a: what it did, counted (`Valimc.Player.Statistics`), its
            # ticks since rest among them.
            statistics: %{},
            # VMC-052c: progress by group, the recipes it knows, and where it
            # left the overworld for the nether.
            advancements: %{},
            recipes: MapSet.new(),
            # VMC-033i: its book's settings and what is new in it.
            recipe_book: Valimc.Player.RecipeBook.empty(),
            entered_nether: nil,
            # VMC-038a: the seed of its enchanting table offers (`XpSeed`).
            enchantment_seed: 0,
            # VMC-044e2: where its Raid Omen acts (`raid_omen_position`), and
            # its omen ledger: the last sequence and the outgoing intent
            # (`Valimc.Player.Omens`).
            raid_omen_position: nil,
            raid_omen: %{sequence: 0, outgoing: []},
            # VMC-046a4: the entity records of the vehicle it left the game in
            # (`RootVehicle`), first, and of the mobs on it; nil without one.
            root_vehicle: nil,
            # VMC-097h: its ender pearls in flight (`ender_pearls`), `%{uuid =>
            # {dimension, entity record}}` (`Valimc.Player.Pearls`).
            pearls: %{},
            # VMC-053q1: its scoreboard tags (`Entity.tags`).
            tags: [],
            # Whether it glides (`FallFlying`, VMC-046e).
            gliding: false,
            # VMC-053q6: its own base values and modifiers.
            attributes: %{},
            # VMC-051e: how often shriekers warned it (`Valimc.Player.Warnings`).
            warnings: %{level: 0, since: 0, cooldown: 0},
            # VMC-097g: its icon on the locator bar (`locator_bar_icon`).
            waypoint_icon: %{style: "minecraft:default", color: nil},
            # VMC-060a: what `/posteffect` gave it (`post_effects`).
            post_effects: []

  @type t :: %__MODULE__{}

  # The fields whose entries are records of their own.
  @keyed [:inventory, :ender_items, :shoulders, :statistics, :advancements]
  @dimensions [:overworld, :the_nether, :the_end]
  @inventory_bytes 1_048_576
  @max_bytes 4_194_304
  @vehicle_bytes 1_048_576

  def max_bytes, do: @max_bytes

  @doc """
  The durable state of the live `player` map, its inventory and what its
  session keeps beside them (`kept`: `:statistics`, `:advancements`,
  `:recipes`, `:recipe_book` and `:entered_nether`).
  """
  def capture(player, %Inventory{} = inventory, kept \\ %{}),
    do: with_lasting(player, kept, lasting(player, inventory, kept))

  @doc "`capture/3` of a player whose `lasting/3` is known."
  def with_lasting(player, kept, lasting) do
    living = Living.saved(Map.get(player, :living, %Living{}))
    motion = Map.get(player, :motion)

    lasting =
      Map.merge(lasting, %{
        attributes: living.attributes,
        pose: pose(player),
        food: Map.get(player, :food, %Food{}),
        fall_distance: if(motion, do: motion.fall_distance, else: 0.0),
        velocity: if(motion, do: motion.velocity, else: {0.0, 0.0, 0.0}),
        portal_cooldown: Map.get(player, :portal_cooldown, 0),
        statistics: Map.get(kept, :statistics) || %{},
        pearls: Valimc.Player.Pearls.saved(Map.get(player, :pearls, %{}))
      })

    struct(__MODULE__, Map.merge(living, lasting))
  end

  @doc """
  The part of `capture/3` that does not change by playing alone, and is
  therefore durable at once (`Valimc.Player.Storage`): while it stays the same,
  a player has nothing else to save. Its attributes are here as they live,
  not as a file keeps them.
  """
  def lasting(player, inventory, kept) do
    flying =
      case player do
        %{abilities: %{flying: flying}} -> flying
        _ -> false
      end

    attributes =
      case player do
        %{living: %{attributes: attributes}} -> attributes
        _ -> nil
      end

    %{
      attributes: attributes,
      inventory: inventory,
      ender_items: Map.get(player, :ender_items, %{}),
      shoulders: Map.get(player, :shoulders, %{}),
      game_mode: Map.get(player, :game_mode),
      flying: flying,
      progression: Map.get(player, :progression, %Progression{}),
      last_death: Map.get(player, :last_death),
      dimension: Map.get(player, :dimension, :overworld),
      death_dimension: Map.get(player, :death_dimension, :overworld),
      seen_credits: Map.get(player, :seen_credits, false),
      respawn: Map.get(player, :respawn),
      sleeping: Valimc.Player.Packets.sleeping_pos(player),
      advancements: Map.get(kept, :advancements) || %{},
      recipes: Map.get(kept, :recipes) || MapSet.new(),
      recipe_book: Valimc.Player.RecipeBook.book(kept),
      entered_nether: Map.get(kept, :entered_nether),
      enchantment_seed: Map.get(player, :enchantment_seed, 0),
      raid_omen_position: Map.get(player, :raid_omen_position),
      raid_omen: Map.get(player, :raid_omen, Valimc.Player.Omens.ledger()),
      root_vehicle: Map.get(player, :root_vehicle),
      tags: Map.get(player, :tags, []),
      gliding: Valimc.Player.Gliding.gliding?(player),
      warnings: Valimc.Player.Warnings.of(player),
      waypoint_icon: Valimc.Player.Waypoint.icon(player),
      post_effects: Map.get(player, :post_effects, [])
    }
  end

  @pose [:x, :y, :z, :yaw, :pitch]

  @doc "The pose a player's file keeps."
  def pose(player), do: Map.take(player, @pose)

  @doc "Whether `pose` is finite and inside the world's bounds."
  def valid_pose?(%{x: x, y: y, z: z, yaw: yaw, pitch: pitch})
      when is_float(x) and is_float(y) and is_float(z) and is_float(yaw) and is_float(pitch),
      do:
        abs(x) <= 29_999_984 and abs(z) <= 29_999_984 and abs(y) <= 1_000_000 and
          abs(yaw) <= 1_000_000 and abs(pitch) <= 1_000_000

  def valid_pose?(_), do: false

  @doc "A state from a map of its fields (a fixture's partial map takes the defaults)."
  def new(%__MODULE__{} = state), do: state
  def new(%{pose: _} = fields), do: struct(__MODULE__, fields)

  @doc "The keyed records the file holds."
  def records(%__MODULE__{inventory: inventory} = state) do
    fields =
      state
      |> Map.from_struct()
      |> Map.drop(@keyed)
      |> then(&if(state.root_vehicle, do: &1, else: Map.delete(&1, :root_vehicle)))
      |> then(&if(state.pearls != %{}, do: &1, else: Map.delete(&1, :pearls)))
      |> then(&if(state.post_effects != [], do: &1, else: Map.delete(&1, :post_effects)))
      |> then(&if(state.warnings.level > 0, do: &1, else: Map.delete(&1, :warnings)))
      |> then(
        &if(state.waypoint_icon == Waypoints.default_icon(),
          do: Map.delete(&1, :waypoint_icon),
          else: &1
        )
      )
      |> Map.merge(%{
        selected: inventory.selected,
        carried: inventory.carried,
        table_inputs: inventory.table_inputs,
        payments: inventory.payments
      })

    for({field, value} <- fields, into: %{}, do: {{:player, field}, value})
    |> Map.merge(for {slot, stack} <- inventory.slots, into: %{}, do: {{:slot, slot}, stack})
    |> Map.merge(for {slot, stack} <- state.ender_items, into: %{}, do: {{:ender, slot}, stack})
    |> Map.merge(for {side, bird} <- state.shoulders, into: %{}, do: {{:shoulder, side}, bird})
    |> Map.merge(for {type, counts} <- state.statistics, into: %{}, do: {{:stats, type}, counts})
    |> Map.merge(for {g, of} <- state.advancements, into: %{}, do: {{:advancements, g}, of})
  end

  @doc "The state of `records`, validated."
  def from_records(records, uuid) when is_map(records) do
    empty = %{player: %{}, slot: %{}, ender: %{}, shoulder: %{}, stats: %{}, advancements: %{}}

    %{
      player: fields,
      slot: slots,
      ender: ender,
      shoulder: shoulders,
      stats: statistics,
      advancements: advancements
    } =
      Enum.reduce(records, empty, fn
        {{kind, key}, value}, kinds when is_map_key(kinds, kind) ->
          put_in(kinds[kind][key], value)

        _, _ ->
          throw(:invalid_player_file)
      end)

    {inventory_fields, fields} =
      Map.split(fields, [:selected, :carried, :table_inputs, :payments])

    {id, fields} = Map.pop(fields, :uuid)
    # A file from before statistics has its ticks since rest as a field.
    {rest, fields} = Map.pop(fields, :time_since_rest)
    statistics = if rest, do: Statistics.rested(statistics, rest), else: statistics

    fields =
      fields
      |> learned()
      |> Map.put_new(:root_vehicle, nil)
      |> Map.put_new(:pearls, %{})
      |> Map.put_new(:tags, [])
      |> Map.put_new(:gliding, false)
      |> Map.put_new(:attributes, %{})
      |> Map.put_new(:recipe_book, Valimc.Player.RecipeBook.empty())
      |> Map.put_new(:warnings, Valimc.Player.Warnings.none())
      |> Map.put_new(:waypoint_icon, Waypoints.default_icon())
      |> Map.put_new(:post_effects, [])

    keys = Map.keys(Map.from_struct(%__MODULE__{})) -- @keyed

    with true <- id == uuid and Enum.sort(Map.keys(fields)) == Enum.sort(keys),
         true <- map_size(inventory_fields) == 4 do
      inventory = struct(%Inventory{slots: slots}, inventory_fields)

      state =
        struct(
          %__MODULE__{
            inventory: inventory,
            ender_items: ender,
            shoulders: shoulders,
            statistics: statistics,
            advancements: advancements
          },
          fields
        )

      with :ok <- validate(uuid, state), do: {:ok, state}
    else
      _ -> {:error, :invalid_player_file}
    end
  catch
    :invalid_player_file -> {:error, :invalid_player_file}
  end

  # A file from before advancements has its recipes with the experience.
  defp learned(%{progression: %{recipes: recipes} = progression} = fields),
    do: learned(%{fields | progression: Map.delete(progression, :recipes)}, recipes)

  defp learned(fields), do: learned(fields, MapSet.new())

  defp learned(fields, recipes),
    do: fields |> Map.put_new(:recipes, recipes) |> Map.put_new(:entered_nether, nil)

  @doc "The file's bytes, after validating every field."
  def encode(<<_::128>> = uuid, %{pose: _} = state) do
    state = new(state)

    with :ok <- validate(uuid, state) do
      records = Map.put(records(state), {:player, :uuid}, uuid)
      {:ok, IO.iodata_to_binary(Checkpoint.encode(0, records))}
    end
  end

  def encode(_, _), do: {:error, :invalid_player_state}

  def decode(bytes, <<_::128>> = uuid) when is_binary(bytes) and byte_size(bytes) <= @max_bytes do
    case Checkpoint.decode(bytes) do
      {:ok, %{records: records}} -> from_records(records, uuid)
      _ -> {:error, :invalid_player_file}
    end
  end

  def decode(_, _), do: {:error, :invalid_player_file}

  @doc "Whether every field holds what the file may hold: `:ok` or the first refusal."
  def validate(_uuid, %{pose: _} = state) do
    state = new(state)

    checks = [
      invalid_pose: valid_pose?(state.pose),
      invalid_dimension: state.dimension in @dimensions and state.death_dimension in @dimensions,
      invalid_inventory: inventory?(state.inventory),
      invalid_ender_items: ender_items?(state.ender_items),
      invalid_shoulders: Valimc.Player.Shoulders.valid?(state.shoulders),
      invalid_game_mode:
        state.game_mode == nil or match?({:ok, _}, GameMode.encode(state.game_mode)),
      invalid_flight_state: is_boolean(state.flying),
      invalid_health: Health.valid_saved?(state.health),
      invalid_absorption: Health.valid_absorption?(state.absorption),
      invalid_player_effects: Effects.valid?(state.effects),
      invalid_fire_ticks: Burning.valid?(state.fire_ticks),
      invalid_air_supply: Air.valid?(state.air_supply),
      invalid_frozen_ticks: Freezing.valid_ticks?(state.frozen_ticks),
      invalid_food: Food.valid?(state.food),
      invalid_player_progression: Progression.valid?(state.progression),
      invalid_fall_distance: Valimc.Player.Motion.valid_distance?(state.fall_distance),
      invalid_velocity: Valimc.Player.Kinetics.valid_velocity?(state.velocity),
      invalid_last_death: Valimc.Player.Life.valid_location?(state.last_death),
      invalid_portal_cooldown:
        is_integer(state.portal_cooldown) and state.portal_cooldown in 0..2_147_483_647,
      invalid_seen_credits: is_boolean(state.seen_credits),
      invalid_respawn_point: Valimc.Player.RespawnPoint.valid?(state.respawn),
      invalid_sleeping_position: Valimc.Player.Life.valid_location?(state.sleeping),
      invalid_statistics: Statistics.valid?(state.statistics),
      invalid_advancements: Valimc.Player.Advancements.Progress.valid?(state.advancements),
      invalid_recipes: Valimc.Player.RecipeBook.valid?(state.recipes),
      invalid_recipe_book: Valimc.Player.RecipeBook.valid_book?(state.recipe_book),
      invalid_entered_nether:
        state.entered_nether == nil or
          match?({x, y, z} when is_float(x) and is_float(y) and is_float(z), state.entered_nether),
      invalid_enchantment_seed:
        is_integer(state.enchantment_seed) and
          state.enchantment_seed in -2_147_483_648..2_147_483_647,
      invalid_raid_omen_position: Valimc.Player.Omens.valid_position?(state.raid_omen_position),
      invalid_raid_omen: Valimc.Player.Omens.valid_ledger?(state.raid_omen),
      invalid_gliding: is_boolean(state.gliding),
      invalid_root_vehicle: state.root_vehicle == nil or root_vehicle?(state.root_vehicle),
      invalid_pearls:
        Enum.all?(state.pearls, fn {<<_::128>> = uuid, {dimension, record}} ->
          dimension in @dimensions and pearl?(uuid, record)
        end),
      invalid_attributes: Valimc.Living.OwnAttributes.valid?(state.attributes),
      invalid_tags: length(state.tags) <= 1024 and Enum.all?(state.tags, &is_binary/1),
      invalid_warnings: Valimc.Player.Warnings.valid?(state.warnings),
      invalid_waypoint_icon: Waypoints.valid_icon?(state.waypoint_icon),
      invalid_post_effects: Valimc.Player.PostEffects.valid?(state.post_effects)
    ]

    case Enum.find(checks, fn {_, valid} -> valid != true end) do
      nil -> :ok
      {reason, _} -> {:error, reason}
    end
  rescue
    _ -> {:error, :invalid_player_state}
  end

  @doc "Whether a player's file may hold `records` as the vehicle it left in."
  def root_vehicle?([_ | _] = records) do
    :erlang.external_size(records) <= @vehicle_bytes and
      Enum.all?(records, fn %{x: x, z: z} = record ->
        Store.valid_record?(Grid.region_key(Grid.chunk_key(x, z)), record)
      end)
  end

  def root_vehicle?(_), do: false

  @doc """
  The uuid of what the player sits in among `records`, the vehicle it left in
  first: that one, or the boat in that minecart (VMC-046g).
  """
  def attached([%{uuid: root} | riders]),
    do: Enum.find_value(riders, root, &if(&1[:mount] == root, do: &1.uuid))

  @doc "Whether a player's file may hold `record` as its pearl `uuid`."
  def pearl?(uuid, record) do
    match?(%{type: "minecraft:ender_pearl", uuid: ^uuid, data: %{owner: %{}}}, record) and
      root_vehicle?([record])
  end

  # Slots 1..45, the cursor and the open table's grid hold real stacks, within
  # the bytes a player's inventory may take.
  defp inventory?(%Inventory{slots: slots, selected: selected, table_inputs: table} = inventory)
       when is_map(slots) do
    table_ok =
      (table == nil or (is_tuple(table) and tuple_size(table) == 9)) and
        (inventory.payments == nil or
           (is_tuple(inventory.payments) and tuple_size(inventory.payments) in 1..3))

    stacks =
      Map.values(slots) ++
        [inventory.carried] ++
        if(table_ok and table, do: Tuple.to_list(table), else: []) ++
        if(table_ok, do: Inventory.payment_contents(inventory), else: [])

    is_integer(selected) and selected in 0..8 and table_ok and
      Enum.all?(Map.keys(slots), &(is_integer(&1) and &1 in 1..45)) and
      Enum.all?(Map.values(slots), &(&1 != nil)) and
      Enum.reduce_while(stacks, 0, fn stack, size ->
        case stack_bytes(stack) do
          {:ok, bytes} when size + bytes <= @inventory_bytes -> {:cont, size + bytes}
          _ -> {:halt, false}
        end
      end) != false
  end

  defp inventory?(_), do: false

  # Slots 0..26 hold real stacks, within the bytes an inventory may take.
  defp ender_items?(slots) when is_map(slots) and map_size(slots) <= 27 do
    Enum.all?(slots, fn {slot, stack} -> is_integer(slot) and slot in 0..26 and stack != nil end) and
      Enum.reduce_while(Map.values(slots), 0, fn stack, size ->
        case stack_bytes(stack) do
          {:ok, bytes} when size + bytes <= @inventory_bytes -> {:cont, size + bytes}
          _ -> {:halt, false}
        end
      end) != false
  end

  defp ender_items?(_), do: false

  defp stack_bytes(nil), do: {:ok, 0}

  defp stack_bytes(%ItemStack{components: components, removed: %MapSet{}} = stack)
       when is_map(components) do
    if stack.item_id == ItemTypes.id("air"),
      do: :error,
      else: {:ok, IO.iodata_length(ItemStack.encode(stack))}
  catch
    _, _ -> :error
  end

  defp stack_bytes(_), do: :error
end
