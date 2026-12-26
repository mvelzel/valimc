defmodule Valimc.Entity.MobFacts do
  @moduledoc """
  The facts native mobs read (VMC-081d, `valimc_core::mobs::facts` and
  `mobs::living::facts`), installed in Rust once per VM at application
  start, each as the decoded generated file: `ai_facts`, `entity_facts`,
  `hostile_facts`, `animal_facts`, `village_facts`, a composter's items, `combat_facts`, the
  attributes, items, status effects, the block registry, tags, the protocol
  registries, the biomes' climates, the structure tags variants name, the
  block outlines an enderman's ray reads, the potions a witch drinks, the
  consumables a drinking mob reads and the dragon's facts; for the living
  rules the enchantment definitions, the items' damage and kinetic weapon
  components, the
  blocks' landing rules and the types that breathe under water; the path
  search's per-state columns; the record codec's facts; and the sleep facts
  a villager stands up by. The per-state block facts are
  `Valimc.Data.BlockFacts`'s own install.

  The facts made here rather than generated are the sheep's dye mixes,
  which come from the crafting rules (`DyeColor.getMixedColor`), and the
  ominous banner (`Valimc.Entity.Raiders`), installed as an item term, and
  each item's default death protection.
  """
  require Logger
  alias Valimc.Data.{EffectTypes, EntityTypes, Facts, Registries, TagFacts, Tags}
  alias Valimc.Entity.Raiders
  alias Valimc.Living.Attributes
  alias Valimc.Native
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  # Each item's default death protection (VMC-044d6), decoded, by item id.
  defp death_protection do
    name = "minecraft:death_protection"

    for id <- 0..(ItemTypes.count() - 1),
        bytes = ItemTypes.defaults(id).values[name],
        bytes != nil,
        into: %{},
        do: {id, elem(ItemStack.take_component(name, bytes), 0)}
  end

  @doc "Install every fact once per VM (later calls do nothing)."
  def install! do
    if not :persistent_term.get({__MODULE__, :installed}, false) do
      Valimc.Data.BlockFacts.install!()
      install!(Tags.complete(Tags.current()))
      {:ok, _} = Native.mob_section_install(record_facts())
      :persistent_term.put({__MODULE__, :installed}, true)
    end

    :ok
  end

  @doc """
  Installs what depends on `tags` and on the dyes the recipes mix (`mixes`), in
  force from `Valimc.World.TagSwap.commit/2` on.
  """
  def install!(tags, mixes \\ sheep_mixes()) do
    {:ok, _} =
      Native.mob_facts_init(ai_facts(tags, mixes), %{
        ominous_banner: Raiders.ominous_banner(),
        death_protection: death_protection()
      })

    {:ok, {_, left_out}} = Native.mob_living_facts_init(living_facts(tags))

    for {enchantment, reason} <- left_out,
        do: Logger.warning("Enchantment #{enchantment} does without an effect: #{reason}")

    ai = TagFacts.read!("registry/ai_facts.json", tags)

    :ok =
      Native.path_facts_init(
        Base.decode16!(ai["path_type_states"], case: :lower),
        Base.decode16!(ai["path_flags"], case: :lower)
      )

    {flags, floor_states, floors, beds} = Valimc.Data.SleepFacts.native(tags)
    Native.mob_sleep_install(flags, floor_states, Enum.map(floors, &(&1 && &1 * 1.0)), beds)
    :ok
  end

  @doc "The AI facts' installer map: each file's decoded JSON, or the part the AI reads."
  def ai_facts(tags, mixes \\ sheep_mixes()) do
    ai = TagFacts.read!("registry/ai_facts.json", tags)
    entities = Facts.read!("registry/entity_facts.json")
    combat = TagFacts.read!("registry/combat_facts.json", tags)

    climates =
      for {name, biome} <- TagFacts.read!("worldgen/biomes.json", tags),
          do: [
            name,
            biome["temperature"] * 1.0,
            biome["temperature_modifier"] == "frozen",
            biome["has_precipitation"]
          ]

    %{
      "ai" =>
        Map.take(
          ai,
          ~w(mobs mob_visibility sounds shulker_look sulfur_cube_archetypes swing_fields path_types
             step_sounds)
        ),
      "entities" => Map.take(entities, ~w(types categories fields)),
      "effects" => Facts.read!("protocol/status_effects.json")["effects"],
      "effect_facts" => Facts.read!("protocol/effect_facts.json")["effects"],
      "hostile" => TagFacts.read!("registry/hostile_facts.json", tags),
      "animal" =>
        Map.merge(TagFacts.read!("registry/animal_facts.json", tags), %{
          "sheep_mixes" => mixes,
          "goat_horns" => Valimc.Protocol.Instruments.goats(tags)
        }),
      "village" => TagFacts.read!("registry/village_facts.json", tags),
      "compostable" => Valimc.Blocks.Composter.chances(),
      "combat" =>
        combat
        |> Map.take(~w(mobs sounds sound_sources damage_types experience items))
        |> Map.put("particles", Valimc.Protocol.Particles.ids()),
      "attributes" => Facts.read!("protocol/attributes.json"),
      "items" => Facts.read!("protocol/items.json")["items"],
      "blocks" => Valimc.Data.Blocks.native_facts(),
      "tags" => Tags.networked(tags),
      "registries" => Map.new(Registries.sent(), &{&1, Registries.names(tags, &1)}),
      "climates" => climates,
      "structure_tags" => tags["minecraft:worldgen/structure"],
      "outlines" =>
        Map.take(Facts.read!("physics/outlines.json"), ~w(palette states offsets visual)),
      "potions" => Map.take(Facts.read!("protocol/potions.json"), ~w(potions)),
      "food_items" => Facts.read!("protocol/food_items.json")["items"],
      "consume_status" => Facts.read!("protocol/consume_status.json")["items"],
      "consume_teleports" => Facts.read!("protocol/consume_status.json")["teleports"],
      "dragon" =>
        Map.take(
          Facts.read!("registry/dragon_facts.json"),
          ~w(ambient_interval max_head_y_rot graph parts phases)
        )
    }
  end

  @colors ~w(white orange magenta light_blue yellow lime pink gray light_gray cyan purple blue
             brown green red black)

  @doc """
  `findColorMixInRecipes`: the dye a crafting grid of two dyes makes by the
  recipes of `table`, for each pair of colours (nil: none), as `[a, b, mixed]`
  by colour id.
  """
  def sheep_mixes(table \\ Valimc.Menus.Recipes.table()) do
    dyes = Enum.map(@colors, &ItemTypes.id("minecraft:#{&1}_dye"))

    for {a, i} <- Enum.with_index(dyes), {b, j} <- Enum.with_index(dyes) do
      grid = [%ItemStack{item_id: a}, %ItemStack{item_id: b}, nil, nil]

      mixed =
        case Valimc.Menus.Crafting.result(grid, table) do
          {:ok, %ItemStack{item_id: id}} -> Enum.find_index(dyes, &(&1 == id))
          _ -> nil
        end

      [i, j, mixed]
    end
  end

  @doc "The living rules' installer map: each file's decoded JSON, or the part the rules read."
  def living_facts(tags) do
    blocks = Facts.read!("registry/block_facts.json")

    defaults = Facts.read!("protocol/item_defaults.json")["items"]

    present = fn name ->
      for {id, item} <- defaults, name in item["present"], do: String.to_integer(id)
    end

    %{
      "enchantments" => Valimc.Data.EnchantmentParts.read!(tags).enchantments,
      "items" => Facts.read!("protocol/items.json")["items"],
      "damage_defaults" => present.("minecraft:damage"),
      "kinetic_defaults" => present.("minecraft:kinetic_weapon"),
      "combat_items" => Facts.read!("registry/combat_facts.json")["items"],
      "landing" => Map.put(blocks["columns"]["landing"], "state_count", blocks["state_count"]),
      "water_breathers" => TagFacts.names(tags, "entity_type", "can_breathe_under_water")
    }
  end

  @doc """
  The record codec's facts: every living type with its maximum health and
  a fresh body's family data (`Native.mob_section_fresh/1`).
  """
  def record_facts do
    types =
      for name <- EntityTypes.names(), EntityTypes.living?(name), name != "minecraft:player" do
        {:ok, fresh} = Native.mob_section_fresh(name)

        {name, true, Valimc.Entity.Mob.base(name, %{}, "minecraft:max_health") * 1.0, fresh.data}
      end

    %{
      effect_count: EffectTypes.count(),
      max_absorption: Attributes.max_absorption() * 1.0,
      types: types
    }
  end
end
