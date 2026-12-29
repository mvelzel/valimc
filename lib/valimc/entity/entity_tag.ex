defmodule Valimc.Entity.EntityTag do
  @moduledoc """
  Entity NBT as vanilla's `addAdditionalSaveData`s name it, read into a
  patch: the fields it gives of a body's record (VMC-043f). `/summon`'s
  entity data, `/data`'s (`Valimc.Entity.EntityData`) and a spawn egg's
  `entity_data` are read here, and an item's own components
  (`Entity.applyImplicitComponent`).

  A patch is `%{custom_name, no_gravity, on_ground, velocity, rotation,
  preserved, portal_cooldown, data: %{field => value}, mob: %{...}, clear:
  [field | {:data, field}]}`, all optional, put on a mob's record by
  `valimc_core::mobs::patch` (`apply/2`). A dropped item's and an orb's
  fields are its `data`. Keys no modelled field holds come back too: they
  are kept as the entity's `preserved` text.
  """
  import Bitwise
  alias Valimc.Data.{AiFacts, BlockStateTag, BucketFacts, ComponentTypes, EffectTypes, Float32}
  alias Valimc.Data.{NBT, VillageFacts}
  alias Valimc.Entity.{Boat, Body, Cart, Display, Hanging, Mob, MobState, Store, Vehicle}
  alias Valimc.Protocol.{ItemData, ItemStack, Registries}

  # Families' own fields: `{key, field, codec}`.
  @age [{"Age", :age, :int}, {"ForcedAge", :forced_age, :int}, {"AgeLocked", :age_locked, :bool}]
  @animal @age ++ [{"InLove", :in_love, :int}, {"LoveCause", :love_cause, :uuid}]
  @variants Map.new(~w(cat chicken cow pig wolf), fn type ->
              {type,
               for(
                 name <- [:variant, :sound_variant],
                 do: {"#{name}", name, {:registry, "minecraft:#{type}_#{name}"}}
               )}
            end)
  # `TamableAnimal`'s and `NeutralMob`'s: an owner makes it tame, and one
  # ordered to sit loads sitting.
  @tamable [{"Owner", [:owner, :tame], :owner}, {"Sitting", [:ordered, :sitting], :twice}]
  @neutral [{"anger_end_time", :anger_end, :long}, {"angry_at", :angry_at, {:optional, :uuid}}]
  # `ItemBasedSteering`'s: a total without a spurt is none.
  @steering [{"item_based_steering", [:boosting, :boosted, :boost_time], :steering}]
  @genes ~w(normal lazy worried playful brown weak aggressive)
  # `AbstractHorse`'s: its owner is known, but does not make it tame.
  @horse @animal ++
           [
             {"EatingHaystack", :eating, :bool},
             {"Bred", :bred, :bool},
             {"Temper", :temper, :int},
             {"Tame", :tame, :bool},
             {"Owner", :owner, :uuid}
           ]
  # A chest's items are saved with the chest (VMC-046c3).
  @chested @horse ++
             [{"ChestedHorse", :chest, :bool}, {"Items", [:items, :chest], {:chest, 15}}]
  @llama @chested ++ [{"Variant", :variant, :int}, {"Strength", :strength, :int}]
  # A camel is tame whatever its flag says, and saves that (VMC-046d2).
  @camel List.keyreplace(@horse, "Tame", 0, {"Tame", :tame, :always}) ++
           [{"LastPoseTick", :pose_tick, :long}]
  @bucketed [{"FromBucket", :from_bucket, :bool}]
  @drowning {"DrownedConversionTime", [:conversion, :converting], :conversion}
  @zombie [
    {"IsBaby", :baby, :bool},
    {"CanBreakDoors", :can_break_doors, :bool},
    {"InWaterTime", :in_water, :water_time},
    @drowning
  ]
  # Of what it never converts by (`convertsInWater`, `convertsWhenFreezing`) it
  # saves nothing.
  @freezing [
    {"FreezingTime", :in_snow, :water_time},
    {"FrostbiteConversionTime", [:frost, :frosting], :conversion}
  ]
  @dry_zombie Enum.take(@zombie, 2)
  @raider [
    {"PatrolLeader", :patrol_leader, :bool},
    {"Patrolling", :patrolling, :bool},
    {"patrol_target", :patrol_target, :position},
    {"Wave", :wave, :int},
    {"CanJoinRaid", :can_join_raid, :bool}
  ]
  @cube [{"Size", :size, {:plus, 1}}, {"wasOnGround", :was_on_ground, :bool}]
  @villager [{"Age", :age, :int}, {"Xp", :xp, :int}, {"VillagerDataFinalized", :finalized, :bool}]
  @offers {"Offers", :offers, {:optional, :offers}}
  @gossips {"Gossips", :gossips, {:optional, :gossips}}

  @dyes for {_, name} <- Enum.sort(ComponentTypes.enum("dye_color")), do: name
  # What stays on a block (`BlockAttachedEntity`, VMC-051c1).
  @hanging [{"block_pos", :cell, :position}, {"Invulnerable", :invulnerable, :bool}]
  @frame @hanging ++
           [
             {"Item", :item, :single},
             {"ItemRotation", :rotation, {:wrapped, 8}},
             {"ItemDropChance", :drop_chance, :float},
             {"Facing", :facing, {:wrapped, 6}},
             {"Invisible", :invisible, :bool},
             {"Fixed", :fixed, :bool}
           ]

  # `ArmorStand`'s (VMC-051c2), its poses in one tag.
  @poses [
    {"Head", :head},
    {"Body", :body},
    {"LeftArm", :left_arm},
    {"RightArm", :right_arm},
    {"LeftLeg", :left_leg},
    {"RightLeg", :right_leg}
  ]
  @stand [
    {"Invulnerable", :invulnerable, :bool},
    {"Invisible", :invisible, :bool},
    {"Small", :small, :bool},
    {"ShowArms", :show_arms, :bool},
    {"DisabledSlots", :disabled_slots, :int},
    {"NoBasePlate", :no_base_plate, :bool},
    {"Marker", :marker, {:saved_unless, :bool, false}},
    {"Pose", Enum.map(@poses, &elem(&1, 1)), :pose}
  ]
  # `Mannequin`'s (VMC-053r6). An immovable one has no AI (`@still`).
  @label {:compound, %{"translate" => {:string, "entity.minecraft.mannequin.label"}}}
  @mannequin [
    {"Invulnerable", :invulnerable, :bool},
    {"profile", :profile, {:component, "minecraft:profile"}},
    {"hidden_layers", :layers, :layers},
    {"main_hand", :main_hand, {:named, [:left, :right]}},
    {"pose", :pose, {:named, [:standing, :crouching, :swimming, :fall_flying, :sleeping]}},
    {"description", :description, {:optional, :description}},
    {"hide_description", :hide_description, {:saved_unless, :bool, false}}
  ]
  # `PlayerModelPart`, by bit.
  @layers ~w(cape jacket left_sleeve right_sleeve left_pants_leg right_pants_leg hat)
  # `ArmorStandPose`'s defaults.
  @pose [
    {0.0, 0.0, 0.0},
    {0.0, 0.0, 0.0},
    {-10.0, 0.0, -10.0},
    {-15.0, 0.0, 10.0},
    {-1.0, 0.0, -1.0},
    {1.0, 0.0, 1.0}
  ]

  @shot [
    {"Owner", :owner, :entity},
    {"Fire", :fire, :short},
    {"LeftOwner", :left_owner, {:saved_unless, :bool, false}}
  ]
  @arrow @shot ++
           [
             {"life", :life, :short},
             {"shake", :shake, :byte},
             {"inGround", :in_ground, :bool},
             {"inBlockState", :last_state, {:saved_unless, :block_state, -1}},
             {"SoundEvent", :sound, :id},
             {"pickup", :pickup, {:atoms, [:disallowed, :allowed, :creative_only]}},
             {"damage", :damage, :double},
             {"crit", :crit, :bool},
             {"PierceLevel", :pierce, :byte},
             {"item", :item, :stack},
             {"weapon", :weapon, :stack}
           ]
  @thrown @shot ++ [{"Item", :item, :stack}]
  @hurting @shot ++ [{"acceleration_power", :acceleration, :double}]
  @vehicle [{"Fire", :fire_ticks, :short}]
  # A container vehicle's: its loot table, or its items.
  @loot [
    {"LootTable", :loot_table, {:optional, :id}},
    {"LootTableSeed", :loot_seed, {:saved_unless, :long, 0}}
  ]
  # Minecarts' (VMC-046b2), before the block they show.
  @cart [
    {"FlippedRotation", :flipped, :bool},
    {"HasTicked", :first, :bool},
    {"fall_distance", :fall, :double}
  ]
  @carts %{
    "minecraft:furnace_minecart" => [
      {"Fuel", :fuel, :short},
      {"PushX", :push_x, :double},
      {"PushZ", :push_z, :double}
    ],
    # VMC-046b3.
    "minecraft:hopper_minecart" => [{"Enabled", :enabled, :bool}],
    "minecraft:tnt_minecart" => [
      {"fuse", :fuse, :int},
      {"explosion_power", :power, {:saved_unless, {:clamp, 0.0, 128.0}, 4.0}},
      {"explosion_speed_factor", :speed_factor, {:saved_unless, {:clamp, 0.0, 128.0}, 1.0}}
    ],
    "minecraft:spawner_minecart" => [
      {"Delay", :delay, :short},
      {"MinSpawnDelay", :min_delay, :short},
      {"MaxSpawnDelay", :max_delay, :short},
      {"SpawnCount", :count, :short},
      {"MaxNearbyEntities", :max_nearby, :short},
      {"RequiredPlayerRange", :player_range, :short},
      {"SpawnRange", :spawn_range, :short},
      {"SpawnData", :spawn_data, {:optional, :compound}},
      {"SpawnPotentials", :potentials, :list}
    ],
    "minecraft:command_block_minecart" => [
      {"Command", :command, :string},
      {"SuccessCount", :successes, :int},
      {"TrackOutput", :track, :bool},
      {"LastOutput", :output, {:optional, :text}},
      {"UpdateLastExecution", :updates, :bool},
      {"LastExecution", :ran, {:optional, :long}}
    ]
  }

  # What only commands and maps make (`Display`, VMC-051c3).
  @display [
    {"transformation", [:translation, :left_rotation, :scale, :right_rotation], :transformation},
    {"interpolation_duration", :duration, :int},
    {"start_interpolation", :start, :unsaved},
    {"teleport_duration", :teleport, {:within, 0, 59}},
    {"billboard", :billboard, {:index, ~w(fixed vertical horizontal center)}},
    {"view_range", :view_range, :float32},
    {"shadow_radius", :shadow_radius, :float32},
    {"shadow_strength", :shadow_strength, :float32},
    {"width", :width, :float32},
    {"height", :height, :float32},
    {"glow_color_override", :glow_color, :int},
    {"brightness", :brightness, :brightness}
  ]
  # `ItemDisplayContext`, by id.
  @contexts ~w(none thirdperson_lefthand thirdperson_righthand firstperson_lefthand
               firstperson_righthand head gui ground fixed on_shelf)

  # What is not a mob, a dropped item and an orb too.
  @objects %{
    "item" => [
      {"Age", :age, {:within, -32_768, 6000, :short}},
      {"PickupDelay", :pickup_delay, :delay},
      {"Health", :health, :short},
      {"Fire", :fire_ticks, :short},
      {"Thrower", :thrower, :uuid},
      {"Item", :stack, :stack}
    ],
    "experience_orb" => [
      {"Age", :age, {:within, -32_768, 5999, :short}},
      {"Health", :health, :short},
      {"Fire", :fire_ticks, :short},
      {"Value", :value, {:within, 0, 32_767, :short}},
      {"Count", :count, {:within, 1, 0x7FFFFFFF, :int}}
    ],
    "tnt" => [
      {"fuse", :fuse, :short},
      {"block_state", :block_state, :block_state},
      {"owner", :lit_by, :lighter}
    ],
    "falling_block" => [
      {"BlockState", :block_state, :block_state},
      {"Time", :time, :int},
      {"DropItem", :drops, :bool},
      {"CancelDrop", :cancel_drop, :bool},
      {"HurtEntities", :hurts, :bool},
      {"FallHurtAmount", :hurt_by, :float},
      {"FallHurtMax", :hurt_most, :int},
      {"fall_distance", :fall_distance, :double}
    ],
    "area_effect_cloud" => [
      {"Owner", :owner, :entity},
      {"Age", :age, :int},
      {"Duration", :duration, :int},
      {"WaitTime", :wait, :int},
      {"ReapplicationDelay", :reapplication, :int},
      {"Radius", :radius, :float},
      {"RadiusPerTick", :radius_per_tick, :float},
      {"RadiusOnUse", :radius_on_use, :float},
      {"potion_duration_scale", :scale, {:saved_unless, :float, 1.0}}
    ],
    "evoker_fangs" => [{"Owner", :owner, :entity}, {"Warmup", :warmup, :int}],
    "ominous_item_spawner" => [
      {"item", :item, :stack},
      {"spawn_item_after_ticks", :delay, :long}
    ],
    "end_crystal" => [
      {"beam_target", :beam, :position},
      {"ShowBottom", :bottom, :bool},
      {"Invulnerable", :invulnerable, :bool}
    ],
    "block_display" => @display ++ [{"block_state", :block_state, :block_state}],
    "item_display" =>
      @display ++ [{"item", :item, :stack}, {"item_display", :context, {:index, @contexts}}],
    "text_display" =>
      @display ++
        [
          {"text", :text, :text},
          {"line_width", :line_width, :int},
          {"background", :background, :int},
          {"text_opacity", :opacity, :byte},
          {"shadow", :shadow, :bool},
          {"see_through", :see_through, :bool},
          {"default_background", :default_background, :bool},
          {"alignment", :alignment, {:index, ~w(center left right)}}
        ],
    "interaction" => [
      {"width", :width, :float32},
      {"height", :height, :float32},
      {"response", :response, :bool},
      {"attack", :attack, :touch},
      {"interaction", :interaction, :touch}
    ],
    "arrow" => @arrow,
    "spectral_arrow" => @arrow ++ [{"Duration", :duration, :int}],
    "trident" => @arrow ++ [{"DealtDamage", :dealt, :bool}],
    "eye_of_ender" => [{"Item", :item, :stack}],
    "snowball" => @thrown,
    "ice_ball" => @thrown,
    "egg" => @thrown,
    "ender_pearl" => @thrown,
    "splash_potion" => @thrown,
    "lingering_potion" => @thrown,
    "experience_bottle" => @thrown,
    "small_fireball" => @hurting,
    "dragon_fireball" => @hurting,
    "wind_charge" => @hurting,
    "breeze_wind_charge" => @hurting,
    "fireball" => @hurting ++ [{"ExplosionPower", :power, :byte}],
    "wither_skull" => @hurting ++ [{"dangerous", :dangerous, :bool}],
    "firework_rocket" =>
      @shot ++
        [
          {"Life", :life, :int},
          {"LifeTime", :lifetime, :int},
          {"FireworksItem", :item, :stack},
          {"ShotAtAngle", :angle, :bool}
        ]
  }

  @families %{
    "armadillo" =>
      @animal ++
        [
          {"state", :state, {:index, ["idle", "rolling", "scared", "unrolling"]}},
          {"scute_time", :scute_time, :int}
        ],
    "armor_stand" => @stand,
    "mannequin" => @mannequin,
    "goat" =>
      @animal ++
        [
          {"IsScreamingGoat", :screaming, :bool},
          {"HasLeftHorn", :left_horn, :bool},
          {"HasRightHorn", :right_horn, :bool}
        ],
    "axolotl" => @animal ++ @bucketed ++ [{"Variant", :variant, {:below, 5}}],
    "bat" => [{"BatFlags", :resting, :bool}],
    "bogged" => [{"sheared", :sheared, :bool}],
    "bee" =>
      @animal ++
        @neutral ++
        [
          {"hive_pos", :hive, :position},
          {"flower_pos", :flower, :position},
          {"HasNectar", :nectar, :bool},
          {"HasStung", :stung, :bool},
          {"TicksSincePollination", :since_pollination, :int},
          {"CannotEnterHiveTicks", :stay_out, :int},
          {"CropsGrownSincePollination", :crops, :int}
        ],
    "camel" => @camel,
    # It has no young, nor an age (`canBeABaby`).
    "camel_husk" => @camel -- @age,
    "cat" => @animal ++ @tamable ++ @variants["cat"] ++ [{"CollarColor", :collar, :byte}],
    "chicken" =>
      @animal ++
        @variants["chicken"] ++
        [{"IsChickenJockey", :jockey, :bool}, {"EggLayTime", :egg_time, :int}],
    "cod" => @bucketed,
    "copper_golem" => [
      {"next_weather_age", :next_weather, :long},
      {"weather_state", :weather, {:index, ~w(unaffected exposed weathered oxidized)}}
    ],
    "cow" => @animal ++ @variants["cow"],
    "creeper" => [
      {"powered", :powered, :bool},
      {"Fuse", :max_swell, :short},
      {"ExplosionRadius", :radius, :byte},
      {"ignited", :ignited, :bool}
    ],
    "dolphin" => @age ++ [{"GotFish", :got_fish, :bool}, {"Moistness", :moistness, :int}],
    "donkey" => @chested,
    "drowned" => @dry_zombie ++ @freezing,
    "ender_dragon" => [
      {"DragonPhase", :phase, {:below, 11}},
      {"DragonDeathTime", :death_time, :int},
      {"sitting_damage_received", :sitting_damage, :float}
    ],
    "enderman" => @neutral ++ [{"carriedBlockState", :carried, {:optional, :block_state}}],
    "endermite" => [{"Lifetime", :life, :int}],
    "evoker" => @raider ++ [{"SpellTicks", :spell_ticks, :int}],
    "illusioner" => @raider ++ [{"SpellTicks", :spell_ticks, :int}],
    "frostbite" => @zombie,
    "fox" =>
      @animal ++
        [
          {"Trusted", :trusted, :trusted},
          {"Sleeping", :asleep, :bool},
          {"Type", :variant, {:one_of, ["red", "snow"]}},
          {"Sitting", :sitting, :bool},
          {"Crouching", :crouching, :bool}
        ],
    "glow_item_frame" => @frame,
    "item_frame" => @frame,
    "cushion" => @hanging ++ [{"color", :colour, {:one_of, @dyes}}],
    "painting" =>
      @hanging ++
        [
          {"facing", :facing, :turn},
          {"variant", :variant, {:registry, "minecraft:painting_variant"}}
        ],
    # A frog is never a baby, so it has no age to name.
    "frog" => [
      {"InLove", :in_love, :int},
      {"LoveCause", :love_cause, :uuid},
      {"variant", :variant, {:registry, "minecraft:frog_variant"}}
    ],
    "ghast" => [{"ExplosionPower", :power, :byte}],
    "glow_squid" => @age ++ [{"DarkTicksRemaining", :dark, :int}],
    "happy_ghast" => @animal ++ [{"still_timeout", :still_timeout, :int}],
    "hoglin" =>
      @animal ++
        [
          {"IsImmuneToZombification", :immune, :bool},
          {"TimeInOverworld", :time_in_overworld, :int},
          {"CannotBeHunted", :cannot_be_hunted, :bool}
        ],
    "horse" => @horse ++ [{"Variant", :variant, :int}],
    "husk" => @zombie ++ @freezing,
    "iron_golem" => @neutral ++ [{"PlayerCreated", :player_created, :bool}],
    "llama" => @llama,
    "magma_cube" => @cube,
    "mooshroom" =>
      @animal ++
        [
          {"Type", :type, {:one_of, ["red", "brown"]}},
          {"stew_effects", :stew, {:optional, {:component, "minecraft:suspicious_stew_effects"}}}
        ],
    "mule" => @chested,
    "nautilus" => @animal ++ @tamable,
    "ocelot" => @animal ++ [{"Trusting", :trusting, :bool}],
    "panda" =>
      @animal ++
        [
          {"MainGene", :main_gene, {:one_of, @genes}},
          {"HiddenGene", :hidden_gene, {:one_of, @genes}}
        ],
    # Never a baby, so of no age.
    "parrot" =>
      [{"InLove", :in_love, :int}, {"LoveCause", :love_cause, :uuid}] ++
        @tamable ++ [{"Variant", :variant, {:within, 0, 4}}],
    "phantom" => [{"size", :size, :int}, {"anchor_pos", :anchor, :position}],
    "pig" => @animal ++ @steering ++ @variants["pig"],
    "piglin" => [
      {"IsBaby", :baby, :bool},
      {"CannotHunt", :cannot_hunt, :bool},
      {"IsImmuneToZombification", :immune, :bool},
      {"TimeInOverworld", :time_in_overworld, :int},
      {"Inventory", :inventory, {:stacks, 8}}
    ],
    "piglin_brute" => [
      {"IsImmuneToZombification", :immune, :bool},
      {"TimeInOverworld", :time_in_overworld, :int}
    ],
    "pillager" => @raider,
    "polar_bear" => @animal ++ @neutral,
    "pufferfish" => @bucketed ++ [{"PuffState", :puff, {:within, 0, 2}}],
    "rabbit" =>
      @animal ++ [{"RabbitType", :type, :int}, {"MoreCarrotTicks", :more_carrots, :int}],
    "ravager" =>
      @raider ++
        [
          {"AttackTick", :attack_tick, :int},
          {"StunTick", :stun_tick, :int},
          {"RoarTick", :roar_tick, :int}
        ],
    "salmon" => @bucketed ++ [{"type", :size, {:index, ["small", "medium", "large"]}}],
    "snow_golem" => [{"Pumpkin", :pumpkin, :bool}],
    "sheep" => @animal ++ [{"Color", :color, :byte}, {"Sheared", :sheared, :bool}],
    "shulker" => [
      {"AttachFace", :attach_face, :byte},
      {"Peek", :peek, :byte},
      {"Color", :color, :byte}
    ],
    "skeleton" => [
      {"FreezingTime", :in_snow, :int},
      {"StrayConversionTime", [:conversion, :converting], :conversion}
    ],
    "skeleton_horse" =>
      @horse ++ [{"SkeletonTrap", :trap, :bool}, {"SkeletonTrapTime", :trap_time, :int}],
    "slime" => @cube,
    "squid" => @age,
    "strider" => @animal ++ @steering,
    "sulfur_cube" =>
      @cube ++
        @age ++
        [
          {"pickup_timer", :pickup_timer, :int},
          {"from_bucket", :from_bucket, :bool},
          {"fuse", :fuse, :int},
          {"Invulnerable", :invulnerable, :bool}
        ],
    # A tadpole counts as from a bucket whatever its tag says.
    "tadpole" => [
      {"FromBucket", :from_bucket, :true_always},
      {"Age", :age, :int},
      {"AgeLocked", :age_locked, :bool}
    ],
    "trader_llama" => @llama ++ [{"DespawnDelay", :despawn_delay, :int}],
    "tropical_fish" => @bucketed ++ [{"Variant", :variant, :fish}],
    "turtle" => @animal ++ [{"has_egg", :has_egg, :bool}, {"home_pos", :home, :position}],
    "vex" => [
      {"bound_pos", :bound_pos, :position},
      {"life_ticks", :life_ticks, :int},
      {"owner", :owner, {:optional, :uuid}}
    ],
    "villager" =>
      @villager ++
        [
          @offers,
          # Saved without any as well, a zombie's only if it has some.
          {"Gossips", [:gossips], :all_gossips},
          {"Inventory", :inventory, {:stacks, 8}},
          {"FoodLevel", :food_level, :byte},
          {"LastRestock", :last_restock, :long},
          {"RestocksToday", :restocks_today, :int},
          {"LastGossipDecay", :last_gossip_decay, :long},
          {"sleeping_pos", :sleeping, {:optional, :position}},
          {"VillagerData", [:villager_type, :profession, :level, :finalized], :villager}
        ],
    "vindicator" => @raider ++ [{"Johnny", :johnny, {:saved_unless, :bool, false}}],
    "wandering_trader" => [
      @offers,
      {"Age", :age, {:within, 0, 0x7FFFFFFF}},
      {"DespawnDelay", :despawn_delay, :int},
      {"wander_target", :wander_target, :position}
    ],
    "witch" => @raider,
    "wither" => [{"Invul", :invul, :int}],
    "wolf" =>
      @animal ++ @tamable ++ @neutral ++ @variants["wolf"] ++ [{"CollarColor", :collar, :byte}],
    "zoglin" => [{"IsBaby", :baby, :bool}],
    "zombie" => @zombie ++ @freezing,
    "sniffer" => @animal,
    "creaking" => [{"home_pos", :home, :position}],
    "warden" => [{"anger", :suspects, :suspects}],
    "allay" => [
      {"DuplicationCooldown", :duplication, :long},
      {"Inventory", :inventory, {:stacks, 1}}
    ],
    "zombie_horse" => @horse,
    # It has no young, nor an age (`canBeABaby`).
    "zombie_nautilus" =>
      (@animal -- @age) ++
        @tamable ++ [{"variant", :variant, {:registry, "minecraft:zombie_nautilus_variant"}}],
    "zombie_villager" =>
      @dry_zombie ++
        [
          @offers,
          @gossips,
          {"ConversionTime", :cure, :int},
          {"ConversionPlayer", :cure_by, {:optional, :uuid}},
          {"Xp", :xp, :int},
          {"VillagerDataFinalized", :finalized, :bool},
          {"VillagerData", [:villager, :finalized], :zombie_villager}
        ],
    "zombified_piglin" => @dry_zombie ++ @neutral
  }

  # Every body's fields, then every mob's (`@living` what is no `Mob` has too).
  @body [
    {"CustomName", :custom_name, :text},
    {"NoGravity", :no_gravity, {:saved_unless, :bool, false}},
    {"OnGround", :on_ground, :bool},
    {"Motion", :velocity, :motion},
    {"Rotation", :rotation, :rotation},
    {"PortalCooldown", :portal_cooldown, :int}
  ]
  @living [
    {"Health", :health, :float},
    {"AbsorptionAmount", :absorption, :float},
    {"fall_distance", :fall_distance, :double},
    {"Fire", :fire_ticks, :short},
    {"Air", :air_supply, :short},
    {"TicksFrozen", :frozen_ticks, {:saved_unless, :int, 0}},
    {"equipment", :equipment, :equipment},
    {"attributes", :attributes, :attributes},
    {"active_effects", :effects, :effects}
  ]
  @mob [
         {"NoAI", :no_ai, {:saved_unless, :bool, false}},
         {"PersistenceRequired", :persistent, :bool},
         {"LeftHanded", :left_handed, :bool},
         {"CanPickUpLoot", :can_pick_up_loot, :bool},
         {"drop_chances", :drop_chances, :drop_chances}
       ] ++ @living
  @still [{"immovable", :no_ai, :bool} | @living]
  # Types that always pick up what they want, whatever the flag their data
  # gives: vanilla's constructors set it.
  @takers ~w(minecraft:dolphin minecraft:fox minecraft:panda minecraft:piglin
             minecraft:piglin_brute minecraft:pillager minecraft:villager)
  @slots Map.new(Mob.slots(), fn {slot, _} -> {Atom.to_string(slot), slot} end)
  @operations %{"add_value" => 0, "add_multiplied_base" => 1, "add_multiplied_total" => 2}

  @doc "Whether mobs of `type` pick up what they want whatever `CanPickUpLoot` says."
  def taker?(type), do: type in @takers

  @doc """
  The patch entity data `tags` gives a body of `type`, and the keys (with
  their tags) no field holds or whose value is not one's.
  """
  def read(type, tags) do
    {patch, left} = fields(body(type), tags)
    {data, left} = fields(family(type), left)
    {mob, left} = if Body.kind(type) == :mob, do: fields(mob(type), left), else: {%{}, left}
    {patch |> put(:data, data) |> put(:mob, mob), left}
  end

  @doc """
  The entity data of `body` its fields give, by NBT name: what `read/2` reads
  back. Position, identity and what no field holds are the caller's.
  """
  def write(%Body{} = body) do
    fields =
      body
      |> Map.take([:custom_name, :no_gravity, :on_ground, :velocity, :portal_cooldown, :data])
      |> Map.put(:rotation, {body.yaw, body.pitch})

    tags = write(body.type, fields)

    if body.mob do
      living = body.mob.living

      mob =
        body.mob
        |> Map.from_struct()
        |> Map.merge(living |> Map.from_struct() |> Map.delete(:attributes))
        |> Map.update!(:attributes, &saved_attributes(body.type, &1))
        |> Map.update!(:can_pick_up_loot, &(&1 or body.type in @takers))
        |> Map.merge(%{
          health: living.health.value,
          frozen_ticks: living.freezing.frozen_ticks,
          fall_distance: body.mob.motion.fall_distance
        })

      Map.merge(tags, tags(mob(body.type), mob))
    else
      tags
    end
  end

  @doc "What the living state `fields` (its effects, attributes) of a player gives."
  def living(fields), do: tags(@mob, fields)

  @doc """
  The effects and attributes the entity data `tags` give a player, `{effects,
  attributes}`; an entry that is none is left out, as vanilla leaves it.
  """
  def read_living(tags),
    do: {entries(tags["active_effects"], &effect/1), entries(tags["attributes"], &attribute/1)}

  defp entries({:list, _} = list, read) do
    for tag <- NBT.items(list), {key, value} <- [entry(tag, read)], into: %{}, do: {key, value}
  end

  defp entries(_none, _read), do: %{}

  defp entry(tag, read) do
    read.(tag)
  rescue
    MatchError -> :error
  end

  @doc "`write/1` of an entity of `type` that is no mob, by the fields of a patch."
  def write(type, %{data: data} = fields),
    do: Map.merge(tags(@body, fields), tags(family(type), data))

  # The modifiers vanilla adds as transient ones and does not save, a
  # sulfur cube's block's among them (VMC-043m6).
  @transient ~w(baby sprinting powder_snow drinking attacking suffocating evil)
             |> MapSet.new(&("minecraft:" <> &1))

  # An attribute's own base (its type's where only modifiers changed it) and
  # the modifiers that stay; one with neither is not saved.
  defp saved_attributes(type, attributes) do
    cubes = AiFacts.cube_modifiers()

    for {name, %{modifiers: modifiers} = entry} <- attributes,
        kept = Enum.reject(modifiers, &(elem(&1, 0) in @transient or elem(&1, 0) in cubes)),
        entry[:base] != nil or kept != [],
        into: %{},
        do: {name, %{base: Mob.base(type, attributes, name), modifiers: kept}}
  end

  @doc "The NBT names `read/2` knows of a body of `type`."
  def keys(type) do
    mob = if Body.kind(type) == :mob, do: mob(type), else: []
    for {key, _, _} <- body(type) ++ family(type) ++ mob, do: key
  end

  @doc "The fields of a body's own data that `type`'s names give."
  def held(type), do: for({_, fields, _} <- family(type), field <- List.wrap(fields), do: field)

  @doc "The names of `type` that change nothing when gone or unreadable: its variants, text and profile."
  def sticky(type) do
    for {key, _, codec} <- family(type),
        codec == :text or match?({kind, _} when kind in [:registry, :component], codec),
        do: key
  end

  # What an object is without when its data gives none.
  @absent %{
    "brightness" => :brightness,
    "item" => :item,
    "Item" => :item,
    "attack" => :attack,
    "interaction" => :interaction,
    "beam_target" => :beam
  }

  @doc "The fields an object of `type` is without once `names` are gone from its data."
  def absent("minecraft:" <> type, names)
      when type in ~w(item_frame glow_item_frame item_display block_display text_display
                      interaction end_crystal),
      do: for(name <- names, field = @absent[name], do: {:data, field})

  def absent(_type, _names), do: []

  @doc "The patch of what is none when `names` are gone from an entity of `type`."
  def without(type, names) do
    data =
      for {key, field, {:optional, _}} <- family(type), key in names, into: %{}, do: {field, nil}

    put(%{}, :data, data)
  end

  # A dropped item or an orb has no field for its name or the way it faces.
  defp body(type) when type in ["minecraft:item", "minecraft:experience_orb"],
    do: Enum.reject(@body, &(elem(&1, 0) in ["CustomName", "Rotation"]))

  defp body(_type), do: @body

  defp tags(table, fields) do
    for {key, field, codec} <- table,
        tag = encode_field(codec, field, fields),
        tag != nil,
        into: %{},
        do: {key, tag}
  end

  defp mob("minecraft:armor_stand"), do: @living
  defp mob("minecraft:mannequin"), do: @still
  defp mob(_type), do: @mob

  defp family("minecraft:" <> name = type) do
    cond do
      family = @families[name] || @objects[name] -> family
      Vehicle.vehicle?(type) -> @vehicle ++ chest(Vehicle.slots(type)) ++ own(type)
      true -> []
    end
  end

  defp chest(0), do: []
  defp chest(slots), do: [{"Items", [:items, :loot_table], {:slots, slots}} | @loot]

  defp cart(type) do
    case Cart.types()[type] do
      nil ->
        [{"fall_distance", :fall, :double}]

      %{offset: offset} ->
        [
          {"DisplayState", :display, {:optional, :block_state}},
          {"DisplayOffset", :offset, {:optional, {:saved_unless, :int, offset}}}
        ] ++ @cart ++ Map.get(@carts, type, [])
    end
  end

  defp own(type),
    do: if(Boat.boat?(type), do: [{"leash", :leash, :lead} | cart(type)], else: cart(type))

  @doc "The names only a minecart or boat of `type` saves, none for anything else."
  def vehicle_keys(type), do: for({key, _, _} <- own(type), do: key)

  defp put(patch, _key, empty) when empty == %{}, do: patch
  defp put(patch, key, fields), do: Map.put(patch, key, fields)

  defp fields(table, tags) do
    Enum.reduce(table, {%{}, tags}, fn {key, field, codec}, {read, left} ->
      with {:ok, tag} <- Map.fetch(left, key), {:ok, value} <- decode(codec, tag) do
        {Map.merge(read, given(field, value)), Map.delete(left, key)}
      else
        _ -> {read, left}
      end
    end)
  end

  defp given(fields, values) when is_list(fields), do: Map.new(Enum.zip(fields, values))
  defp given(field, value), do: %{field => value}

  # ## Values

  defp decode({:saved_unless, codec, _default}, tag), do: decode(codec, tag)
  defp decode({:optional, codec}, tag), do: decode(codec, tag)

  defp decode(:string, {:string, _} = tag), do: {:ok, elem(tag, 1)}
  defp decode(:compound, {:compound, _} = tag), do: {:ok, tag}
  defp decode(:list, {:list, _} = tag), do: {:ok, tag}

  defp decode({:clamp, least, most}, tag),
    do: with({:ok, n} <- number(tag), do: {:ok, (n * 1.0) |> max(least) |> min(most)})

  # `ContainerHelper.loadAllItems`.
  defp decode({:slots, count}, {:list, _} = list) do
    items =
      for {:compound, fields} <- NBT.items(list),
          {:ok, slot} <- [number(fields["Slot"] || {:byte, 0})],
          band(trunc(slot), 0xFF) < count,
          {:ok, stack} <- [decode(:stack, {:compound, Map.delete(fields, "Slot")})],
          into: %{},
          do: {band(trunc(slot), 0xFF), stack}

    {:ok, [items]}
  end

  defp decode(:true_always, _tag), do: {:ok, true}
  defp decode({:chest, count}, list), do: decode({:slots, count}, list)

  defp decode(:always, tag), do: decode(:bool, tag)
  defp decode(:bool, tag), do: with({:ok, n} <- number(tag), do: {:ok, n != 0})

  @bits %{byte: 8, short: 16, int: 32, long: 64}
  defp decode(kind, tag) when is_map_key(@bits, kind),
    do: with(n when is_integer(n) <- NBT.to_integer(tag, @bits[kind]) || :error, do: {:ok, n})

  defp decode({:within, least, most}, tag),
    do: with({:ok, n} <- number(tag), do: {:ok, trunc(n) |> max(least) |> min(most)})

  defp decode({:within, least, most, _kind}, tag), do: decode({:within, least, most}, tag)

  # An item's delay: a negative one never ends, as the infinite one.
  defp decode(:delay, tag),
    do:
      with({:ok, n} <- number(tag), do: {:ok, if(n < 0, do: 32_767, else: min(trunc(n), 32_767))})

  defp decode({:atoms, names}, tag) do
    with {:ok, n} <- number(tag),
         do: {:ok, Enum.at(names, if(trunc(n) in 0..(length(names) - 1), do: trunc(n), else: 0))}
  end

  defp decode(:block_state, tag), do: BlockStateTag.read(tag)

  defp decode(:stack, tag) do
    with {:ok, %ItemStack{} = stack} <- ItemData.stack(tag), do: {:ok, stack}, else: (_ -> :error)
  end

  # An owner is known by more than its uuid, which its section finds
  # (`Section.Shots`).
  defp decode(:entity, tag),
    do: with({:ok, uuid} <- decode(:uuid, tag), do: {:ok, %{uuid: uuid, id: 0, player: false}})

  # Who lit it, taken for a player: its compound does not say.
  defp decode(:lighter, tag) do
    with {:ok, uuid} <- decode(:uuid, tag),
         do: {:ok, %{uuid: uuid, id: 0, player: true, type: "minecraft:player"}}
  end

  # `ByIdMap` out of its range: the first.
  defp decode({:below, count}, tag),
    do:
      with(
        {:ok, n} <- number(tag),
        do: {:ok, if(trunc(n) in 0..(count - 1), do: trunc(n), else: 0)}
      )

  # An id taken around its count, its sign with it (`Math.abs(id % count)`).
  defp decode({:wrapped, count}, tag),
    do: with({:ok, n} <- number(tag), do: {:ok, abs(rem(trunc(n), count))})

  # A horizontal facing by its 2D value (`Direction.LEGACY_ID_CODEC_2D`).
  defp decode(:turn, tag),
    do: with({:ok, n} <- decode({:wrapped, 4}, tag), do: {:ok, Hanging.turned(n)})

  # Each part given, its angles within a turn (`Rotations`); one that is no
  # rotation leaves the whole pose as it is.
  defp decode(:pose, {:compound, parts}) do
    Enum.zip(@poses, @pose)
    |> Enum.reduce_while([], fn {{key, _}, default}, turns ->
      case parts do
        %{^key => tag} ->
          case decode({:floats, :float, 3}, tag) do
            {:ok, {x, y, z}} -> {:cont, [{turned(x), turned(y), turned(z)} | turns]}
            :error -> {:halt, :error}
          end

        _ ->
          {:cont, [default | turns]}
      end
    end)
    |> case do
      :error -> :error
      turns -> {:ok, Enum.reverse(turns)}
    end
  end

  # One of a stack (`ItemFrame.setItem`).
  defp decode(:single, tag) do
    with {:ok, %ItemStack{} = stack} <- ItemData.stack(tag),
         do: {:ok, %{stack | count: 1}},
         else: (_ -> :error)
  end

  # `TropicalFish.Pattern.byId`: a pattern there is none of is the first.
  defp decode(:fish, tag) do
    with {:ok, n} <- number(tag) do
      <<n::signed-32>> = <<trunc(n)::32>>
      known = is_map_key(BucketFacts.enum("minecraft:tropical_fish/pattern"), band(n, 0xFFFF))
      {:ok, if(known, do: n, else: band(n, bnot(0xFFFF)))}
    end
  end

  defp decode(:water_time, tag), do: with({:ok, n} <- number(tag), do: {:ok, max(trunc(n), 0)})
  defp decode({:plus, more}, tag), do: with({:ok, n} <- number(tag), do: {:ok, trunc(n) + more})

  defp decode(kind, tag) when kind in [:float, :double],
    do: with({:ok, n} <- number(tag), do: {:ok, n * 1.0})

  defp decode(:float32, tag),
    do: with({:ok, n} <- number(tag), do: {:ok, Float32.round(n * 1.0)})

  defp decode(:unsaved, tag), do: decode(:int, tag)
  defp decode(:transformation, tag), do: Display.transformation(tag)

  # `Brightness`: its block and sky light.
  defp decode(:brightness, {:compound, %{"block" => block, "sky" => sky}}) do
    with {:ok, block} when block in 0..15 <- decode(:int, block),
         {:ok, sky} when sky in 0..15 <- decode(:int, sky),
         do: {:ok, {block, sky}},
         else: (_ -> :error)
  end

  # `Interaction.PlayerAction`: who, and when.
  defp decode(:touch, {:compound, %{"player" => player, "timestamp" => time}}) do
    with {:ok, player} <- decode(:uuid, player),
         {:ok, time} <- decode(:long, time),
         do: {:ok, {player, time}}
  end

  # What is no component is no text: a client would leave over it.
  defp decode(:text, tag),
    do: if(match?({:ok, _}, Valimc.Text.Codec.decode(tag)), do: {:ok, tag}, else: :error)

  defp decode(:id, {:string, id}),
    do: {:ok, if(String.contains?(id, ":"), do: id, else: "minecraft:" <> id)}

  # An entry the registry has not is no value.
  defp decode({:registry, registry}, tag) do
    with {:ok, id} <- decode(:id, tag),
         do: if(Registries.entry?(registry, id), do: {:ok, id}, else: :error)
  end

  defp decode({:named, names}, {:string, name}) do
    with name when name != nil <- Enum.find(names, &(Atom.to_string(&1) == name)),
         do: {:ok, name},
         else: (_ -> :error)
  end

  # The parts not shown; one there is none of is passed over.
  defp decode(:layers, {:list, _} = list) do
    hidden = for {:string, name} <- NBT.items(list), do: name
    {:ok, layers(&(&1 not in hidden))}
  end

  # The usual line is none of its own.
  defp decode(:description, @label), do: {:ok, nil}
  defp decode(:description, tag), do: decode(:text, tag)

  defp decode({:one_of, names}, {:string, name}),
    do: if(name in names, do: {:ok, name}, else: :error)

  defp decode({:index, names}, {:string, name}) do
    case Enum.find_index(names, &(&1 == name)) do
      nil -> :error
      index -> {:ok, index}
    end
  end

  defp decode(:uuid, {:int_array, <<uuid::binary-16>>}), do: {:ok, uuid}

  defp decode(:owner, tag), do: with({:ok, uuid} <- decode(:uuid, tag), do: {:ok, [uuid, true]})
  defp decode(:twice, tag), do: with({:ok, flag} <- decode(:bool, tag), do: {:ok, [flag, flag]})

  # `addTrustedEntity`: the first, then the last of those after it.
  defp decode(:trusted, {:list, _} = list) do
    uuids = for tag <- NBT.items(list), do: decode(:uuid, tag)

    if Enum.all?(uuids, &match?({:ok, _}, &1)),
      do: {:ok, uuids |> Enum.map(&elem(&1, 1)) |> two()},
      else: :error
  end

  defp decode(:position, {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}),
    do: {:ok, {x, y, z}}

  # A boat's lead: its holder's uuid or its fence knot's cell.
  defp decode(:lead, tag) do
    with holder when holder != nil <- MobState.holder(tag), do: {:ok, Boat.lead(holder)}
  end

  # `Entity.load`: a part above ten blocks a tick is none.
  defp decode(:motion, tag) do
    with {:ok, {x, y, z}} <- decode({:floats, :double, 3}, tag) do
      [x, y, z] = for v <- [x, y, z], do: if(abs(v) > 10.0, do: 0.0, else: v)
      {:ok, {x, y, z}}
    end
  end

  # `setYRot(yaw % 360)`, `setXRot(clamp(pitch, -90, 90))`.
  defp decode(:rotation, tag) do
    with {:ok, {yaw, pitch}} <- decode({:floats, :float, 2}, tag),
         do: {:ok, {:math.fmod(yaw, 360.0) + 0.0, pitch |> max(-90.0) |> min(90.0)}}
  end

  defp decode({:floats, _kind, count}, {:list, _} = list) do
    values = for tag <- NBT.items(list), {:ok, n} <- [number(tag)], do: n * 1.0
    if length(values) == count, do: {:ok, List.to_tuple(values)}, else: :error
  end

  defp decode(:conversion, tag) do
    with {:ok, n} <- number(tag), do: {:ok, [max(trunc(n), -1), n >= 0]}
  end

  defp decode(:steering, {:compound, fields}) do
    [boosting, boosted, total] =
      for key <- ~w(boosting boost_time boost_time_total) do
        case decode(:int, fields[key]) do
          {:ok, n} -> n
          :error -> 0
        end
      end

    {:ok, [boosting != 0, boosted, if(boosting != 0, do: total, else: 0)]}
  end

  defp decode(:villager, tag) do
    with {:ok, {type, profession, level}} <- villager(tag),
         do: {:ok, [type, profession, level, true]}
  end

  defp decode(:zombie_villager, tag),
    do: with({:ok, villager} <- villager(tag), do: {:ok, [villager, true]})

  defp decode(:equipment, {:compound, slots}),
    do:
      slot_map(slots, fn tag ->
        with {:ok, %ItemStack{} = s} <- ItemData.stack(tag), do: {:ok, s}
      end)

  defp decode(:drop_chances, {:compound, slots}),
    do: slot_map(slots, fn tag -> with {:ok, n} <- number(tag), do: {:ok, max(n * 1.0, 0.0)} end)

  defp decode(:attributes, {:list, _} = list), do: collect(NBT.items(list), &attribute/1)
  defp decode(:effects, {:list, _} = list), do: collect(NBT.items(list), &effect/1)
  # `AngerManagement.codec`: whole, or none; without any it saves no list.
  defp decode(:suspects, {:compound, %{"suspects" => {:list, _} = list}}) do
    suspects =
      for tag <- NBT.items(list) do
        with {:compound, %{"uuid" => uuid, "anger" => anger}} <- tag,
             {:ok, uuid} <- decode(:uuid, uuid),
             {:ok, anger} when anger >= 0 <- decode(:int, anger),
             do: {uuid, anger},
             else: (_ -> nil)
      end

    {:ok, if(nil in suspects, do: [], else: suspects)}
  end

  defp decode(:suspects, _none), do: {:ok, []}

  # A container of `count` slots (`SimpleContainer.fromItemList`): the first
  # stacks that read.
  defp decode({:stacks, count}, {:list, _} = list) do
    stacks = for tag <- NBT.items(list), {:ok, stack} <- [decode(:stack, tag)], do: stack
    {:ok, Enum.take(stacks ++ List.duplicate(nil, count), count)}
  end

  # A component's value, as an item holds it.
  defp decode({:component, name}, tag) do
    {:ok, ItemData.component_value(name, tag)}
  rescue
    _ -> :error
  catch
    _ -> :error
  end

  # `MerchantOffers.CODEC`: every offer, or none of them.
  defp decode(:offers, {:compound, fields}) do
    offers = for tag <- NBT.items(fields["Recipes"] || NBT.list([])), do: offer(tag)
    if :error in offers, do: :error, else: {:ok, offers}
  end

  # `GossipContainer.CODEC`, as a villager holds it: by whom it is about, in
  # the order they come.
  defp decode(:gossips, {:list, _} = list) do
    entries = for tag <- NBT.items(list), do: gossip(tag)

    if :error in entries do
      :error
    else
      about = entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      targets = for uuid <- about, do: {uuid, for({^uuid, type, n} <- entries, do: {type, n})}
      {:ok, {targets, length(targets)}}
    end
  end

  defp decode(:all_gossips, tag),
    do: with({:ok, gossips} <- decode(:gossips, tag), do: {:ok, [gossips]})

  defp decode(_codec, _tag), do: :error

  @gossip_types ~w(major_negative minor_negative minor_positive major_positive trading)a

  defp gossip({:compound, %{"Target" => target, "Type" => {:string, type}, "Value" => value}}) do
    with {:ok, uuid} <- decode(:uuid, target),
         type when type != nil <- Enum.find(@gossip_types, &(Atom.to_string(&1) == type)),
         {:ok, n} when n > 0 <- decode(:int, value),
         do: {uuid, type, n},
         else: (_ -> :error)
  end

  defp gossip(_tag), do: :error

  defp offer({:compound, %{"buy" => buy, "sell" => sell} = fields}) do
    given = fn name, codec, default ->
      with {:ok, tag} <- Map.fetch(fields, name),
           {:ok, value} <- decode(codec, tag),
           do: value,
           else: (_ -> default)
    end

    with {:ok, buy} <- decode(:stack, buy), {:ok, sell} <- decode(:stack, sell) do
      %{
        buy: buy,
        buy_b: given.("buyB", :stack, nil),
        sell: sell,
        uses: given.("uses", :int, 0),
        max_uses: given.("maxUses", :int, 4),
        reward_exp: given.("rewardExp", :bool, true),
        special_price: given.("specialPrice", :int, 0),
        demand: given.("demand", :int, 0),
        price_multiplier: given.("priceMultiplier", :float, 0.0),
        xp: given.("xp", :int, 1)
      }
    end
  end

  defp offer(_tag), do: :error

  # An offer without what its codec leaves out: a value that is its default.
  defp offer_tag(offer) do
    own = %{
      "uses" => {offer.uses, 0, :int},
      "maxUses" => {offer.max_uses, 4, :int},
      "rewardExp" => {offer.reward_exp, true, :bool},
      "specialPrice" => {offer.special_price, 0, :int},
      "demand" => {offer.demand, 0, :int},
      "priceMultiplier" => {offer.price_multiplier, 0.0, :float},
      "xp" => {offer.xp, 1, :int}
    }

    fields =
      for {name, {value, default, codec}} <- own,
          value != default,
          do: {name, encode(codec, value)}

    paid =
      for {name, %ItemStack{} = stack} <- [{"buy", offer.buy}, {"buyB", offer.buy_b}],
          do: {name, ItemData.tag(stack)}

    {:compound, Map.new([{"sell", ItemData.tag(offer.sell)} | paid ++ fields])}
  end

  defp two([first | [_ | _] = more]), do: [first, List.last(more)]
  defp two(few), do: few

  defp slot_map(slots, read) do
    collect(slots, fn {name, tag} ->
      with {:ok, slot} <- Map.fetch(@slots, name), {:ok, value} <- read.(tag), do: {slot, value}
    end)
  end

  # Every entry read into a map, or none.
  defp collect(entries, read) do
    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, acc} ->
      case read.(entry) do
        {key, value} when key not in [:ok, :error] -> {:cont, {:ok, Map.put(acc, key, value)}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp layers(shown?) do
    for {name, bit} <- Enum.with_index(@layers), shown?.(name), reduce: 0 do
      layers -> layers ||| 1 <<< bit
    end
  end

  defp encode_field(codec, field, fields) when is_list(field),
    do: encode(codec, Enum.map(field, &fields[&1]))

  defp encode_field(codec, field, fields) do
    value = fields[field]
    if value != nil, do: encode(codec, value)
  end

  # What `decode/2` reads as `value`; nil where vanilla saves nothing.
  defp encode({:saved_unless, _codec, value}, value), do: nil
  defp encode({:saved_unless, codec, _default}, value), do: encode(codec, value)
  defp encode({:optional, codec}, value), do: encode(codec, value)

  defp encode({:slots, _}, [items, nil]) when items != nil do
    NBT.list(
      for {slot, stack} <- Enum.sort(items) do
        {:compound, fields} = ItemData.tag(stack)
        <<slot::signed-8>> = <<slot>>
        {:compound, Map.put(fields, "Slot", {:byte, slot})}
      end
    )
  end

  defp encode({:slots, _}, _rolled), do: nil
  defp encode({:chest, n}, [items, true]), do: encode({:slots, n}, [items, nil])
  defp encode({:chest, _}, _none), do: nil
  defp encode(:string, value), do: {:string, value}
  defp encode(kind, tag) when kind in [:compound, :list], do: tag
  defp encode({:clamp, _, _}, value), do: NBT.float(value)
  defp encode(kind, _value) when kind in [:always, :true_always], do: {:byte, 1}
  defp encode(:bool, value), do: {:byte, if(value, do: 1, else: 0)}
  defp encode(kind, value) when kind in [:int, :short, :byte, :long], do: {kind, value}
  defp encode({:within, _, _}, value), do: {:int, value}
  defp encode({:within, _, _, kind}, value), do: {kind, value}
  defp encode(:delay, value), do: {:short, value}
  defp encode({:atoms, names}, value), do: {:byte, Enum.find_index(names, &(&1 == value)) || 0}
  defp encode(:block_state, state), do: BlockStateTag.write(state)
  defp encode(:stack, %ItemStack{} = stack), do: ItemData.tag(stack)

  defp encode(:entity, %{uuid: <<_::128>> = uuid}), do: {:int_array, uuid}
  defp encode(:entity, _), do: nil
  defp encode(:lighter, lit_by), do: encode(:entity, lit_by)
  defp encode({:below, _}, value), do: {:int, value}
  defp encode(:fish, value), do: {:int, value}
  defp encode({:wrapped, _}, value), do: {:byte, value}
  defp encode(:turn, facing), do: {:byte, Hanging.turn(facing)}
  defp encode(:single, stack), do: ItemData.tag(stack)

  defp encode(:pose, turns) do
    {:compound,
     for(
       {{key, _}, default, turn} <- Enum.zip([@poses, @pose, turns]),
       turn != default,
       into: %{},
       do: {key, encode({:floats, :float, 3}, turn)}
     )}
  end

  # Out of water vanilla saves -1.
  defp encode(:water_time, ticks), do: {:int, if(ticks > 0, do: ticks, else: -1)}
  defp encode({:plus, more}, value), do: {:int, value - more}
  defp encode(kind, value) when kind in [:float, :float32], do: NBT.float(value)
  defp encode(:unsaved, _value), do: nil
  defp encode(:transformation, parts), do: Display.transformation_tag(parts)

  defp encode(:brightness, {block, sky}),
    do: {:compound, %{"block" => {:int, block}, "sky" => {:int, sky}}}

  defp encode(:touch, {player, time}),
    do: {:compound, %{"player" => encode(:uuid, player), "timestamp" => {:long, time}}}

  defp encode(:double, value), do: NBT.double(value)
  defp encode(:motion, value), do: encode({:floats, :double, 3}, value)
  defp encode(:text, value), do: value
  defp encode(:id, value), do: {:string, value}
  defp encode({:registry, _}, value), do: {:string, value}
  defp encode({:one_of, _names}, name), do: {:string, name}
  defp encode({:named, _names}, name), do: {:string, Atom.to_string(name)}
  defp encode(:description, tag), do: tag

  defp encode(:layers, shown) do
    hidden = for {name, bit} <- Enum.with_index(@layers), (shown >>> bit &&& 1) == 0, do: name
    NBT.list(Enum.map(hidden, &{:string, &1}))
  end

  defp encode({:index, names}, index), do: {:string, Enum.at(names, index)}
  defp encode(:uuid, <<uuid::binary-16>>), do: {:int_array, uuid}

  defp encode(:trusted, uuids), do: NBT.list(Enum.map(uuids, &encode(:uuid, &1)))
  defp encode(:owner, [owner, _tame]), do: if(owner, do: encode(:uuid, owner))
  defp encode(:twice, [flag, _]), do: encode(:bool, flag)

  defp encode({:stacks, _count}, slots),
    do: NBT.list(for(%ItemStack{} = stack <- slots, do: ItemData.tag(stack)))

  defp encode({:component, name}, value), do: ItemData.component_tag(name, value)
  defp encode(:offers, []), do: {:compound, %{}}

  defp encode(:offers, offers),
    do: {:compound, %{"Recipes" => NBT.list(Enum.map(offers, &offer_tag/1))}}

  defp encode(:all_gossips, [nil]), do: NBT.list([])
  defp encode(:all_gossips, [gossips]), do: encode(:gossips, gossips)

  defp encode(:gossips, {targets, _peak}) do
    NBT.list(
      for {uuid, entries} <- targets, {type, n} <- entries do
        {:compound,
         %{
           "Target" => {:int_array, uuid},
           "Type" => {:string, Atom.to_string(type)},
           "Value" => {:int, n}
         }}
      end
    )
  end

  defp encode(:suspects, []), do: {:compound, %{}}

  defp encode(:suspects, suspects) do
    list =
      for {uuid, anger} <- suspects,
          do: {:compound, %{"uuid" => encode(:uuid, uuid), "anger" => {:int, anger}}}

    {:compound, %{"suspects" => NBT.list(list)}}
  end

  defp encode(:lead, nil), do: nil
  defp encode(:lead, %{holder: holder}), do: MobState.holder_tag(holder)

  defp encode(:position, {x, y, z}),
    do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}

  defp encode(:rotation, rotation), do: encode({:floats, :float, 2}, rotation)

  defp encode({:floats, kind, _count}, values) do
    number = if kind == :float, do: &NBT.float/1, else: &NBT.double/1
    values |> Tuple.to_list() |> Enum.map(number) |> NBT.list()
  end

  defp encode(:conversion, [ticks, converting]), do: {:int, if(converting, do: ticks, else: -1)}

  defp encode(:steering, [boosting, boosted, total]) do
    {:compound,
     %{
       "boosting" => encode(:bool, boosting),
       "boost_time" => {:int, boosted},
       "boost_time_total" => {:int, total}
     }}
  end

  defp encode(:villager, [type, profession, level, _]), do: villager_tag(type, profession, level)

  defp encode(:zombie_villager, [{type, profession, level}, _]),
    do: villager_tag(type, profession, level)

  defp encode(:zombie_villager, _none), do: nil

  defp encode(:equipment, slots) do
    tags = for {slot, %ItemStack{} = stack} <- slots, do: {to_string(slot), ItemData.tag(stack)}
    if tags != [], do: {:compound, Map.new(tags)}
  end

  defp encode(:drop_chances, slots) when slots == %{}, do: nil

  defp encode(:drop_chances, slots),
    do: {:compound, Map.new(slots, fn {slot, n} -> {to_string(slot), NBT.float(n)} end)}

  defp encode(:attributes, attributes) do
    entries =
      for {id, %{base: base, modifiers: modifiers}} <- Enum.sort(attributes) do
        saved =
          for {mid, amount, op} <- modifiers do
            {:compound,
             %{
               "id" => {:string, mid},
               "amount" => NBT.double(amount),
               "operation" =>
                 {:string, Enum.find_value(@operations, fn {n, o} -> o == op && n end)}
             }}
          end

        fields = %{"id" => {:string, id}, "base" => NBT.double(base)}

        {:compound,
         if(saved == [], do: fields, else: Map.put(fields, "modifiers", NBT.list(saved)))}
      end

    NBT.list(entries)
  end

  defp encode(:effects, effects) when effects == %{}, do: nil

  defp encode(:effects, effects) do
    NBT.list(for {id, rungs} <- Enum.sort(effects), do: effect_tag(id, rungs))
  end

  # `MobEffectInstance.CODEC`: an effect with the weaker ones it hides.
  defp effect_tag(id, [{ticks, amplifier, ambient, particles, icon} | hidden]) do
    fields = %{
      "id" => {:string, EffectTypes.name(id)},
      "duration" => {:int, ticks},
      "show_icon" => encode(:bool, icon)
    }

    fields = if amplifier != 0, do: Map.put(fields, "amplifier", {:byte, amplifier}), else: fields
    fields = if ambient, do: Map.put(fields, "ambient", {:byte, 1}), else: fields
    fields = if particles, do: fields, else: Map.put(fields, "show_particles", {:byte, 0})

    {:compound,
     if(hidden == [],
       do: fields,
       else: Map.put(fields, "hidden_effect", effect_tag(id, hidden) |> without_id())
     )}
  end

  defp without_id({:compound, fields}), do: {:compound, Map.delete(fields, "id")}

  defp villager_tag(type, profession, level) do
    {:compound,
     %{
       "type" => {:string, type},
       "profession" => {:string, profession},
       "level" => {:int, level}
     }}
  end

  defp attribute({:compound, %{"id" => {:string, _} = id} = fields}) do
    {:ok, id} = decode(:id, id)
    {:ok, base} = number(fields["base"] || {:int, 0})

    modifiers =
      for {:compound, %{"id" => {:string, _} = mid, "amount" => amount, "operation" => op}} <-
            NBT.items(fields["modifiers"] || NBT.list([])),
          {:ok, mid} <- [decode(:id, mid)],
          {:ok, amount} <- [number(amount)],
          {:string, op} <- [op],
          op = @operations[op],
          do: {mid, amount * 1.0, op}

    if Valimc.Living.Attributes.known?(id),
      do: {id, %{base: base * 1.0, modifiers: modifiers}},
      else: :error
  end

  defp attribute(_tag), do: :error

  defp effect({:compound, %{"id" => {:string, _} = id} = fields}) do
    {:ok, id} = decode(:id, id)
    flag = fn key, default -> match?({:ok, true}, decode(:bool, fields[key] || default)) end
    {:ok, amplifier} = number(fields["amplifier"] || {:int, 0})
    {:ok, ticks} = number(fields["duration"] || {:int, 0})
    shown = {:byte, if(flag.("show_particles", {:byte, 1}), do: 1, else: 0)}

    rung =
      {max(ticks, -1), band(amplifier, 255), flag.("ambient", {:byte, 0}),
       flag.("show_particles", {:byte, 1}), flag.("show_icon", shown)}

    hidden =
      with {:compound, below} <- fields["hidden_effect"],
           {_, rungs} <- effect({:compound, Map.put(below, "id", {:string, id})}),
           do: rungs,
           else: (_ -> [])

    {EffectTypes.id(id), [rung | hidden]}
  rescue
    KeyError -> :error
  end

  defp effect(_tag), do: :error

  defp villager({:compound, fields}) do
    name = fn key, valid, default ->
      with {:ok, tag} <- Map.fetch(fields, key),
           {:ok, name} <- decode(:id, tag),
           true <- valid.(name),
           do: name,
           else: (_ -> default)
    end

    level =
      case number(fields["level"]) do
        {:ok, level} -> max(trunc(level), 1)
        _ -> 1
      end

    {:ok,
     {name.("type", &VillageFacts.type?/1, "minecraft:plains"),
      name.("profession", &VillageFacts.profession?/1, "minecraft:none"), level}}
  end

  defp villager(_tag), do: :error

  defp turned(angle), do: :math.fmod(angle, 360.0)

  defp number({kind, n}) when kind in [:byte, :short, :int, :long], do: {:ok, n}
  defp number({:float, <<n::float-32>>}), do: {:ok, n}
  defp number({:double, <<n::float-64>>}), do: {:ok, n}
  defp number(_tag), do: :error

  # ## Items

  # The variant components a type takes (`applyImplicitComponent`):
  # `{component, field}`, or a dye's or enum's id by its generated name.
  @registered for {type, names} <- [
                    {"cat", ~w(variant sound_variant)},
                    {"chicken", ~w(variant sound_variant)},
                    {"cow", ~w(variant sound_variant)},
                    {"frog", ~w(variant)},
                    {"pig", ~w(variant sound_variant)},
                    {"wolf", ~w(variant sound_variant)},
                    {"zombie_nautilus", ~w(variant)}
                  ],
                  name <- names,
                  into: MapSet.new(),
                  do: {"minecraft:" <> type, "minecraft:#{type}/#{name}"}

  @enums [
    {"minecraft:cat", "cat/collar", :collar, "dye_color"},
    {"minecraft:parrot", "parrot/variant", :variant, "parrot_variant"},
    {"minecraft:sheep", "sheep/color", :color, "dye_color"},
    {"minecraft:shulker", "shulker/color", :color, "dye_color"},
    {"minecraft:rabbit", "rabbit/variant", :type, "rabbit_variant"},
    {"minecraft:wolf", "wolf/collar", :collar, "dye_color"},
    {"minecraft:llama", "llama/variant", :variant, "llama_variant"},
    {"minecraft:trader_llama", "llama/variant", :variant, "llama_variant"}
  ]
  @plain [
    {"minecraft:cushion", "cushion/color", :colour},
    {"minecraft:salmon", "salmon/size", :size},
    {"minecraft:axolotl", "axolotl/variant", :variant},
    {"minecraft:fox", "fox/variant", :variant},
    {"minecraft:mooshroom", "mooshroom/variant", :type},
    {"minecraft:mannequin", "profile", :profile},
    {"minecraft:painting", "painting/variant", :variant}
  ]

  @doc "The patch the components of `stack` give a body of `type`."
  def components(type, %ItemStack{} = stack) do
    get = &ItemStack.component(stack, "minecraft:" <> &1)

    variants =
      for {^type, component} <- @registered,
          value = ItemStack.component(stack, component),
          do:
            {if(String.ends_with?(component, "/variant"), do: :variant, else: :sound_variant),
             value}

    enums =
      for {^type, component, field, enum} <- @enums,
          name = get.(component),
          {id, ^name} <- ComponentTypes.enum(enum),
          do: {field, id}

    plain =
      for {^type, component, field} <- @plain,
          value = get.(component),
          value != nil,
          do: {field, value}

    patch =
      put(
        %{},
        :data,
        Map.new(variants ++ enums ++ plain ++ villager_variant(type, get) ++ packed(type, get))
      )

    patch = put(patch, :mob, held(type, get.("sulfur_cube_content")))
    if name = get.("custom_name"), do: Map.put(patch, :custom_name, name), else: patch
  end

  @doc "The block a sulfur cube holds, which it always drops (`setSulfurCubeContent`)."
  def held("minecraft:sulfur_cube", %ItemStack{} = stack),
    do: %{equipment: %{body: stack}, drop_chances: %{body: 2.0}}

  def held(_type, _content), do: %{}

  defp villager_variant("minecraft:villager", get) do
    case get.("villager/variant") do
      nil -> []
      type -> [villager_type: type, finalized: true]
    end
  end

  defp villager_variant(_type, _get), do: []

  # A horse's coat, below its markings in its packed variant.
  defp packed("minecraft:horse", get) do
    for name <- [get.("horse/variant")],
        name != nil,
        {id, ^name} <- ComponentTypes.enum("horse_variant"),
        do: {:variant_part, {0xFF, id}}
  end

  # A tropical fish's pattern and colours, each a part of its packed variant.
  defp packed("minecraft:tropical_fish", get) do
    parts =
      for {name, shift, mask} <- [
            {"pattern", 0, 0xFFFF},
            {"base_color", 16, 0xFF},
            {"pattern_color", 24, 0xFF}
          ],
          value = get.("tropical_fish/" <> name),
          do: {mask <<< shift, value <<< shift}

    if parts == [],
      do: [],
      else: [variant_part: Enum.reduce(parts, fn {m, v}, {n, w} -> {m ||| n, v ||| w} end)]
  end

  defp packed(_type, _get), do: []

  @doc "What an item keeps on the entity it makes (`custom_data`), as its `data` tag."
  def custom_data(%ItemStack{} = stack) do
    case ItemStack.component(stack, "minecraft:custom_data") do
      {:compound, fields} when fields != %{} -> %{"data" => {:compound, fields}}
      _ -> %{}
    end
  end

  @doc "`later` over `patch`, field by field."
  def merge(patch, later) do
    Map.merge(patch, later, fn
      key, a, b when key in [:data, :mob] -> Map.merge(a, b)
      _key, _a, b -> b
    end)
  end

  @doc "`patch` with the tags no field holds kept as the body's `preserved` SNBT."
  def keep(patch, left) when left == %{}, do: patch

  def keep(patch, left),
    do: Map.put(patch, :preserved, Valimc.Text.Snbt.to_string({:compound, left}))

  @doc "`patch` put on `body` at once."
  def apply(%Body{} = body, patch) when patch == %{}, do: body

  def apply(%Body{mob: %Mob{}} = body, patch) do
    record = Store.body_record(body, <<0::128>>, {0.0, 0.0, 0.0})
    {:ok, record} = Valimc.Native.mob_record_patch(record, patch)
    {:ok, body} = Body.restore(record)
    body
  end

  def apply(%Body{} = body, patch) do
    {yaw, pitch} = Map.get(patch, :rotation, {body.yaw, body.pitch})

    cleared =
      for field <- patch[:clear] || [], field in [:custom_name, :preserved], do: {field, nil}

    given =
      Map.take(patch, [
        :custom_name,
        :no_gravity,
        :on_ground,
        :velocity,
        :preserved,
        :portal_cooldown
      ])

    gone = for {:data, field} <- patch[:clear] || [], into: %{}, do: {field, nil}
    own = gone |> Map.merge(patch[:data] || %{}) |> Map.take(Map.keys(body.data))
    data = body.data |> Map.merge(own) |> Cart.loaded(body.data)

    body
    |> struct!(cleared)
    |> struct!(given)
    |> Map.merge(%{yaw: yaw, pitch: pitch, data: data})
  end
end
