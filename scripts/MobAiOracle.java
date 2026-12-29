import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.world.damagesource.DamageSource;
import net.minecraft.world.damagesource.DamageSources;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.goal.Goal;
import net.minecraft.world.entity.ai.goal.GoalSelector;
import net.minecraft.world.entity.ai.goal.WrappedGoal;
import net.minecraft.world.entity.ai.navigation.GroundPathNavigation;
import net.minecraft.world.entity.ai.navigation.PathNavigation;
import net.minecraft.world.entity.animal.dolphin.Dolphin;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.flag.FeatureFlagSet;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.level.pathfinder.Node;
import net.minecraft.world.level.pathfinder.Path;
import net.minecraft.world.level.pathfinder.PathFinder;
import net.minecraft.world.level.pathfinder.PathType;
import net.minecraft.world.phys.*;

/**
 * Mob AI (VMC-041a). `facts OUT` writes what the AI context reads of vanilla:
 * `Mth.atan2`'s tables, every block state's path type (`WalkNodeEvaluator.
 * getPathTypeFromState`) and the path types' default malus, the items whose
 * `mob_visibility` hides their wearer, and per modelled mob its head limits,
 * ambient sound, malus overrides and registered goals. `cases OUT` ticks
 * whole vanilla mobs with their own goals over block scenes beside fake
 * players, as `ServerLevel` does (`checkDespawn`, the old position,
 * `tickCount`, `tick`), then each player's push (its connection's tick
 * follows the level's): every tick each mob's position, rotations, random
 * seed, running goals, target, path and the hits and sounds it made.
 * Navigation is vanilla's own (`GroundPathNavigation`, `PathFinder`) over
 * the scene's chunks. `paths OUT` runs single searches of the walk, swim,
 * fly and amphibious evaluators over scenes (walls, doors, fences, water,
 * chunk and section lines) with the mob as each evaluator read it.
 */
public class MobAiOracle {
  static sun.misc.Unsafe unsafe;
  static final List<String> MOBS = List.of("minecraft:zombie", "minecraft:pig", "minecraft:piglin",
      // VMC-043d's Nether mobs (cases in NetherMobOracle).
      "minecraft:blaze", "minecraft:zombified_piglin", "minecraft:ghast", "minecraft:magma_cube", "minecraft:hoglin",
      "minecraft:wither_skeleton", "minecraft:strider",
      // VMC-043b: the zombie family.
      "minecraft:husk", "minecraft:zombie_villager", "minecraft:skeleton", "minecraft:stray", "minecraft:bogged", "minecraft:parched",
      "minecraft:creeper", "minecraft:spider", "minecraft:cave_spider", "minecraft:enderman",
      "minecraft:silverfish", "minecraft:slime", "minecraft:witch", "minecraft:phantom", "minecraft:drowned", "minecraft:frostbite",
      // VMC-043e: the End's mobs, fish and squid.
      "minecraft:endermite", "minecraft:shulker", "minecraft:cod", "minecraft:salmon", "minecraft:pufferfish",
      "minecraft:tropical_fish", "minecraft:squid", "minecraft:glow_squid", "minecraft:guardian", "minecraft:elder_guardian",
      "minecraft:bat", "minecraft:dolphin", "minecraft:turtle", "minecraft:axolotl",
      // VMC-043c: farm animals (cases in AnimalOracle).
      "minecraft:cow", "minecraft:mooshroom", "minecraft:sheep", "minecraft:chicken", "minecraft:rabbit",
      // VMC-044a: villagers and iron golems (cases in VillageOracle).
      "minecraft:villager", "minecraft:iron_golem",
      // VMC-044a3: cats (cases in AnimalOracle); VMC-044a4: wandering traders.
      "minecraft:cat", "minecraft:wandering_trader",
      // VMC-043h: ocelots and parrots (cases in AnimalOracle).
      "minecraft:ocelot", "minecraft:parrot",
      // VMC-043i: foxes, pandas and polar bears (cases in AnimalOracle).
      "minecraft:fox", "minecraft:panda", "minecraft:polar_bear",
      // VMC-044d: illagers, vexes and ravagers (cases in IllagerOracle).
      "minecraft:vindicator", "minecraft:pillager", "minecraft:evoker", "minecraft:vex", "minecraft:ravager",
      // VMC-043n3: illusioners (cases in HabitOracle).
      "minecraft:illusioner",
      // VMC-043g: wolves (cases in AnimalOracle).
      "minecraft:wolf",
      // VMC-043k: animals with brains (cases in BrainAnimalOracle).
      "minecraft:armadillo", "minecraft:goat", "minecraft:frog", "minecraft:tadpole",
      // VMC-043m1, VMC-043m2 (copper golems' cases in BrainAnimalOracle).
      "minecraft:snow_golem", "minecraft:copper_golem",
      // VMC-045c: the warden (cases in WardenOracle).
      "minecraft:warden",
      // VMC-043l1: sniffers (cases in SnifferOracle).
      "minecraft:sniffer",
      // VMC-043m4: creakings (cases in CreakingOracle).
      "minecraft:creaking",
      // VMC-043m5: breezes (cases in BreezeOracle).
      "minecraft:breeze",
      // VMC-043l2: allays (cases in AllayOracle).
      "minecraft:allay",
      // VMC-046c1: horses and llamas (cases in AnimalOracle).
      "minecraft:horse", "minecraft:donkey", "minecraft:mule", "minecraft:skeleton_horse",
      "minecraft:zombie_horse", "minecraft:llama", "minecraft:trader_llama",
      // VMC-043j1: bees (cases in BeeOracle).
      "minecraft:bee",
      // VMC-046d2: camels.
      "minecraft:camel", "minecraft:camel_husk",
      // VMC-046d3: nautiluses.
      "minecraft:nautilus", "minecraft:zombie_nautilus",
      // VMC-045b2a: withers (cases in WitherOracle).
      "minecraft:wither",
      // VMC-043m6: sulfur cubes (cases in SulfurCubeOracle).
      "minecraft:sulfur_cube",
      // VMC-046d4: happy ghasts.
      "minecraft:happy_ghast",
      // VMC-043n1: brutes and zoglins (cases in PiglinOracle); VMC-043n3: illusioners.
      "minecraft:piglin_brute", "minecraft:zoglin", "minecraft:illusioner");
  // The sounds a piglin's activities play (`PiglinAi.getSoundForActivity`).
  static final List<String> SOUNDS = List.of("minecraft:entity.piglin.ambient", "minecraft:entity.piglin.admiring_item",
      "minecraft:entity.piglin.jealous", "minecraft:entity.piglin.retreat", "minecraft:entity.piglin.angry",
      "minecraft:entity.piglin.celebrate",
      // VMC-044a4: a mob's drinks and a wandering trader's.
      "minecraft:entity.generic.drink", "minecraft:entity.wandering_trader.drink_potion",
      "minecraft:entity.wandering_trader.drink_milk", "minecraft:entity.wandering_trader.disappeared",
      "minecraft:entity.wandering_trader.reappeared",
      // A zombified piglin's anger; a magma cube's hops, landings and touch (VMC-043d).
      "minecraft:entity.zombified_piglin.angry", "minecraft:entity.magma_cube.jump",
      "minecraft:entity.magma_cube.squish", "minecraft:entity.magma_cube.squish_small", "minecraft:entity.slime.attack",
      "minecraft:entity.magma_cube.hurt", "minecraft:entity.magma_cube.hurt_small", "minecraft:entity.magma_cube.death",
      "minecraft:entity.magma_cube.death_small",
      // A creepy enderman's scream and its teleports (VMC-043b5).
      "minecraft:entity.enderman.scream", "minecraft:entity.enderman.teleport",
      // VMC-043b6: a slime's hops, landings and hurts.
      "minecraft:entity.slime.jump", "minecraft:entity.slime.jump_small", "minecraft:entity.slime.squish",
      "minecraft:entity.slime.squish_small", "minecraft:entity.slime.hurt", "minecraft:entity.slime.hurt_small",
      "minecraft:entity.slime.death", "minecraft:entity.slime.death_small",
      // A witch's drinks and throws.
      "minecraft:entity.witch.drink", "minecraft:entity.witch.throw",
      // A phantom's swoop.
      "minecraft:entity.phantom.swoop",
      // A hoglin's activities and attack.
      "minecraft:entity.hoglin.ambient", "minecraft:entity.hoglin.angry", "minecraft:entity.hoglin.retreat",
      "minecraft:entity.hoglin.attack",
      // A strider's moods.
      "minecraft:entity.strider.ambient", "minecraft:entity.strider.happy", "minecraft:entity.strider.retreat",
      // A drowned's sounds on land and in water, and its throw (VMC-043b2).
      "minecraft:entity.drowned.hurt", "minecraft:entity.drowned.hurt_water", "minecraft:entity.drowned.death",
      "minecraft:entity.drowned.death_water", "minecraft:entity.drowned.ambient_water", "minecraft:entity.drowned.shoot",
      "minecraft:entity.drowned.swim",
      // A zombie stamping out turtle eggs.
      "minecraft:entity.zombie.destroy_egg", "minecraft:entity.turtle.egg_break",
      // Splashing into water and fire put out.
      "minecraft:entity.hostile.splash", "minecraft:entity.generic.splash", "minecraft:entity.generic.extinguish_fire",
      // A hurting fall and lava (VMC-043m6).
      "minecraft:entity.hostile.small_fall", "minecraft:entity.hostile.big_fall", "minecraft:entity.generic.small_fall",
      "minecraft:entity.generic.big_fall", "minecraft:entity.generic.burn",
      // VMC-043e: a shulker's lid, shots and teleports; its bullet's.
      "minecraft:entity.shulker.open", "minecraft:entity.shulker.close", "minecraft:entity.shulker.shoot",
      "minecraft:entity.shulker.teleport", "minecraft:entity.shulker.hurt", "minecraft:entity.shulker.hurt_closed",
      "minecraft:entity.shulker_bullet.hit", "minecraft:entity.shulker_bullet.hurt",
      "minecraft:entity.cod.flop", "minecraft:entity.salmon.flop", "minecraft:entity.puffer_fish.flop",
      "minecraft:entity.tropical_fish.flop", "minecraft:entity.puffer_fish.blow_up", "minecraft:entity.puffer_fish.blow_out",
      "minecraft:entity.puffer_fish.sting", "minecraft:entity.squid.squirt", "minecraft:entity.glow_squid.squirt",
      // A guardian's sounds in and out of water.
      "minecraft:entity.guardian.ambient", "minecraft:entity.guardian.ambient_land", "minecraft:entity.guardian.hurt",
      "minecraft:entity.guardian.hurt_land", "minecraft:entity.guardian.death", "minecraft:entity.guardian.death_land",
      "minecraft:entity.elder_guardian.ambient", "minecraft:entity.elder_guardian.ambient_land",
      "minecraft:entity.elder_guardian.hurt", "minecraft:entity.elder_guardian.hurt_land",
      "minecraft:entity.elder_guardian.death", "minecraft:entity.elder_guardian.death_land",
      "minecraft:entity.bat.ambient",
      // A dolphin's.
      "minecraft:entity.dolphin.ambient", "minecraft:entity.dolphin.ambient_water", "minecraft:entity.dolphin.jump",
      "minecraft:entity.dolphin.play", "minecraft:entity.dolphin.attack", "minecraft:entity.dolphin.eat",
      "minecraft:entity.dolphin.swim", "minecraft:entity.dolphin.splash",
      // A turtle's.
      "minecraft:entity.turtle.ambient_land", "minecraft:entity.turtle.swim", "minecraft:entity.turtle.shamble",
      "minecraft:entity.turtle.shamble_baby", "minecraft:entity.turtle.lay_egg", "minecraft:entity.turtle.hurt",
      "minecraft:entity.turtle.hurt_baby", "minecraft:entity.turtle.death", "minecraft:entity.turtle.death_baby",
      // An axolotl's.
      "minecraft:entity.axolotl.idle_water", "minecraft:entity.axolotl.idle_air", "minecraft:entity.axolotl.attack",
      "minecraft:entity.axolotl.swim", "minecraft:entity.axolotl.splash", "minecraft:entity.axolotl.hurt",
      "minecraft:entity.axolotl.death",
      // An armadillo's (VMC-043k1).
      "minecraft:entity.armadillo.eat", "minecraft:entity.armadillo.hurt", "minecraft:entity.armadillo.hurt_reduced",
      "minecraft:entity.armadillo.death", "minecraft:entity.armadillo.step", "minecraft:entity.armadillo.roll",
      "minecraft:entity.armadillo.land", "minecraft:entity.armadillo.scute_drop", "minecraft:entity.armadillo.unroll_start",
      "minecraft:entity.armadillo.unroll_finish", "minecraft:entity.armadillo.brush",
      // A goat's (VMC-043k2).
      "minecraft:entity.goat.ambient", "minecraft:entity.goat.death", "minecraft:entity.goat.eat",
      "minecraft:entity.goat.hurt", "minecraft:entity.goat.long_jump", "minecraft:entity.goat.milk",
      "minecraft:entity.goat.prepare_ram", "minecraft:entity.goat.ram_impact", "minecraft:entity.goat.horn_break",
      "minecraft:entity.goat.step", "minecraft:entity.goat.screaming.ambient",
      "minecraft:entity.goat.screaming.death", "minecraft:entity.goat.screaming.eat",
      "minecraft:entity.goat.screaming.hurt", "minecraft:entity.goat.screaming.long_jump",
      "minecraft:entity.goat.screaming.milk", "minecraft:entity.goat.screaming.prepare_ram",
      "minecraft:entity.goat.screaming.ram_impact",
      // A frog's (VMC-043k3).
      "minecraft:entity.frog.ambient", "minecraft:entity.frog.death", "minecraft:entity.frog.eat",
      "minecraft:entity.frog.hurt", "minecraft:entity.frog.lay_spawn", "minecraft:entity.frog.long_jump",
      "minecraft:entity.frog.step", "minecraft:entity.frog.tongue",
      // A tadpole's (VMC-043k4).
      "minecraft:entity.tadpole.death", "minecraft:entity.tadpole.flop", "minecraft:entity.tadpole.grow_up",
      "minecraft:entity.tadpole.hurt",
      // A copper golem's (VMC-043m2).
      "minecraft:entity.copper_golem_become_statue", "minecraft:entity.copper_golem.shear", "minecraft:entity.copper_golem.spawn",
      "minecraft:entity.copper_golem.death", "minecraft:entity.copper_golem.hurt", "minecraft:entity.copper_golem.step",
      "minecraft:entity.copper_golem_weathered.death", "minecraft:entity.copper_golem_weathered.hurt",
      "minecraft:entity.copper_golem_weathered.step", "minecraft:entity.copper_golem_oxidized.death",
      "minecraft:entity.copper_golem_oxidized.hurt", "minecraft:entity.copper_golem_oxidized.step",
      "minecraft:entity.copper_golem.no_item_get", "minecraft:entity.copper_golem.no_item_no_get",
      "minecraft:entity.copper_golem.item_drop", "minecraft:entity.copper_golem.item_no_drop",
      "minecraft:item.axe.scrape", "minecraft:item.honeycomb.wax_on",
      // A warden's (VMC-045c).
      "minecraft:entity.warden.agitated", "minecraft:entity.warden.ambient", "minecraft:entity.warden.angry",
      "minecraft:entity.warden.attack_impact", "minecraft:entity.warden.dig", "minecraft:entity.warden.emerge",
      "minecraft:entity.warden.hurt", "minecraft:entity.warden.death", "minecraft:entity.warden.listening",
      "minecraft:entity.warden.listening_angry", "minecraft:entity.warden.roar", "minecraft:entity.warden.sniff",
      "minecraft:entity.warden.sonic_boom", "minecraft:entity.warden.sonic_charge", "minecraft:entity.warden.step",
      "minecraft:entity.warden.tendril_clicks",
      // A sniffer's (VMC-043l1).
      "minecraft:entity.sniffer.death", "minecraft:entity.sniffer.digging_stop", "minecraft:entity.sniffer.drop_seed",
      "minecraft:entity.sniffer.eat", "minecraft:entity.sniffer.happy", "minecraft:entity.sniffer.hurt",
      "minecraft:entity.sniffer.idle", "minecraft:entity.sniffer.scenting", "minecraft:entity.sniffer.sniffing",
      "minecraft:entity.sniffer.step", "minecraft:block.sniffer_egg.plop",
      // A creaking's (VMC-043m4).
      "minecraft:entity.creaking.activate", "minecraft:entity.creaking.ambient", "minecraft:entity.creaking.attack",
      "minecraft:entity.creaking.deactivate", "minecraft:entity.creaking.death", "minecraft:entity.creaking.freeze",
      "minecraft:entity.creaking.step", "minecraft:entity.creaking.sway", "minecraft:entity.creaking.twitch",
      "minecraft:entity.creaking.unfreeze",
      // A breeze's (VMC-043m5).
      "minecraft:entity.breeze.charge", "minecraft:entity.breeze.death", "minecraft:entity.breeze.hurt", "minecraft:entity.breeze.inhale",
      "minecraft:entity.breeze.jump", "minecraft:entity.breeze.land", "minecraft:entity.breeze.shoot", "minecraft:entity.breeze.slide",
      // An allay's (VMC-043l2).
      "minecraft:entity.allay.ambient_with_item", "minecraft:entity.allay.ambient_without_item", "minecraft:entity.allay.death",
      "minecraft:entity.allay.hurt", "minecraft:entity.allay.item_given", "minecraft:entity.allay.item_taken",
      "minecraft:entity.allay.item_thrown", "minecraft:block.amethyst_block.chime",
      // A bee's (VMC-043j1).
      "minecraft:entity.bee.death", "minecraft:entity.bee.hurt", "minecraft:entity.bee.pollinate", "minecraft:entity.bee.sting",
      // A wither's (VMC-045b2a).
      "minecraft:entity.wither.ambient", "minecraft:entity.wither.death", "minecraft:entity.wither.hurt",
      // What turns outside the Nether, a brute's and a zoglin's (VMC-043n1).
      "minecraft:entity.piglin.converted_to_zombified", "minecraft:entity.piglin_brute.converted_to_zombified",
      "minecraft:entity.hoglin.converted_to_zombified", "minecraft:entity.piglin_brute.ambient", "minecraft:entity.piglin_brute.angry",
      "minecraft:entity.zoglin.ambient", "minecraft:entity.zoglin.angry", "minecraft:entity.zoglin.attack",
      // An illusioner's (VMC-043n3).
      "minecraft:entity.illusioner.cast_spell", "minecraft:entity.illusioner.mirror_move",
      "minecraft:entity.illusioner.prepare_blindness", "minecraft:entity.illusioner.prepare_mirror",
      // An iron golem mended.
      "minecraft:entity.iron_golem.repair",
      // Swimming (`getSwimSound`).
      "minecraft:entity.fish.swim", "minecraft:entity.generic.swim", "minecraft:entity.hostile.swim");

  static class Server extends net.minecraft.server.dedicated.DedicatedServer {
    net.minecraft.util.debug.ServerDebugSubscribers subscribers;
    net.minecraft.server.ReloadableServerRegistries.Holder registries;
    private Server() { super(null,null,null,null,Optional.empty(),null,null,null,null,null); }
    public net.minecraft.util.debug.ServerDebugSubscribers debugSubscribers() { return subscribers; }
    public net.minecraft.server.ReloadableServerRegistries.Holder reloadableRegistries() { return registries; }
    // A loot table's random sequence (a piglin's barter, VMC-043d): a fresh
    // seed each time, recorded as the drawing mob's event.
    Probe level; long sequences;
    // A villager's POI memories name the level they are in (VMC-044a).
    public ServerLevel getLevel(ResourceKey<net.minecraft.world.level.Level> key) { return level; }
    public net.minecraft.util.RandomSource getRandomSequence(Identifier key) {
      long seed = ++sequences * 7919L + 13L;
      if (level != null && level.current != null) {
        var o = new JsonObject(); o.addProperty("loot_seed", Long.toString(seed)); o.addProperty("table", key.toString());
        level.sounds.computeIfAbsent(level.current, k -> new ArrayList<>()).add(o);
      }
      return net.minecraft.util.RandomSource.create(seed);
    }
  }

  /** `lookup` with the loot tables mobs read: a piglin's bartering table from the vanilla pack. */
  static HolderLookup.Provider withLoot(HolderLookup.Provider lookup, net.minecraft.server.packs.resources.ResourceManager resources) throws Exception {
    var registry = new MappedRegistry<net.minecraft.world.level.storage.loot.LootTable>(Registries.LOOT_TABLE, com.mojang.serialization.Lifecycle.stable());
    // A hero's gifts from villagers (VMC-044e6).
    var names = new ArrayList<String>(List.of("gameplay/piglin_bartering", "gameplay/armadillo_shed", "gameplay/sniffer_digging"));
    for (var gift : List.of("armorer", "butcher", "cartographer", "cleric", "farmer", "fisherman", "fletcher", "leatherworker",
        "librarian", "mason", "shepherd", "toolsmith", "weaponsmith", "baby", "unemployed"))
      names.add("gameplay/hero_of_the_village/" + gift + "_gift");
    for (var name : names) {
      var id = Identifier.withDefaultNamespace(name);
      try (var reader = resources.getResourceOrThrow(Identifier.withDefaultNamespace("loot_table/" + name + ".json")).openAsReader()) {
        var table = net.minecraft.world.level.storage.loot.LootTable.DIRECT_CODEC
            .parse(lookup.createSerializationContext(com.mojang.serialization.JsonOps.INSTANCE), JsonParser.parseReader(reader)).getOrThrow();
        registry.register(ResourceKey.create(Registries.LOOT_TABLE, id), table, RegistrationInfo.BUILT_IN);
      }
    }
    registry.freeze();
    return HolderLookup.Provider.create(java.util.stream.Stream.concat(lookup.listRegistries(), java.util.stream.Stream.of(registry)));
  }

  /** A chunk that reads the scene: goals scan blocks through `getChunk`. */
  static class SceneChunk extends net.minecraft.world.level.chunk.ProtoChunk {
    Probe level;
    private SceneChunk() { super(null, null, null, null, null); }
    public BlockState getBlockState(BlockPos p) { return level.getBlockState(p); }
    public FluidState getFluidState(BlockPos p) { return level.getFluidState(p); }
  }

  /**
   * A section of the scene a filtered block scan reads (a piglin's
   * repellents, VMC-043d): it may hold what the scene's blocks there (or
   * air) match, and reads them.
   */
  static class SceneSection extends net.minecraft.world.level.chunk.LevelChunkSection {
    Probe level; int x, y, z;
    private SceneSection() { super(null, null); }
    public boolean maybeHas(Predicate<BlockState> predicate) {
      if (predicate.test(Blocks.AIR.defaultBlockState())) return true;
      for (var e : level.blocks.entrySet()) {
        var p = e.getKey();
        if (p.getX() >> 4 == x && p.getY() >> 4 == y && p.getZ() >> 4 == z && predicate.test(e.getValue())) return true;
      }
      return false;
    }
    public BlockState getBlockState(int rx, int ry, int rz) { return level.getBlockState(new BlockPos(x * 16 + rx, y * 16 + ry, z * 16 + rz)); }
  }

  /** The chunk a filtered block scan reads: its sections are the scene's. */
  static class ScanChunk extends net.minecraft.world.level.chunk.LevelChunk {
    Probe level; int x, z; Map<Integer, SceneSection> sections;
    private ScanChunk() { super(null, null); }
    public net.minecraft.world.level.chunk.LevelChunkSection getSection(int index) {
      return sections.computeIfAbsent(index, y -> {
        try {
          var s = (SceneSection)unsafe.allocateInstance(SceneSection.class);
          s.level = level; s.x = x; s.y = y; s.z = z;
          return s;
        } catch (Exception e) { throw new RuntimeException(e); }
      });
    }
    public int getSectionIndexFromSectionY(int sectionY) { return sectionY; }
  }

  /** The chunk a path's region reads (`getChunkNow`): the scene. */
  static class PathChunk extends net.minecraft.world.level.chunk.LevelChunk {
    Probe level;
    private PathChunk() { super(null, null); }
    public BlockState getBlockState(BlockPos p) { return level.getBlockState(p); }
    public FluidState getFluidState(BlockPos p) { return level.getFluidState(p); }
    public FluidState getFluidState(int x, int y, int z) { return level.getFluidState(new BlockPos(x, y, z)); }
    public boolean isYSpaceEmpty(int from, int to) { return false; }
    public Map<BlockPos, net.minecraft.world.level.block.entity.BlockEntity> getBlockEntities() { return level.stocks(); }
  }

  /** Every chunk is the scene's: navigation and its path regions read it. */
  static class NoChunks extends net.minecraft.server.level.ServerChunkCache {
    private NoChunks() { super(null, null, null, null, null, null, 0, 0, false, null); }
    PathChunk path;
    public net.minecraft.world.level.chunk.LevelChunk getChunkNow(int x, int z) {
      if (path == null) {
        try {
          path = (PathChunk)unsafe.allocateInstance(PathChunk.class);
          path.level = level;
        } catch (Exception e) { throw new RuntimeException(e); }
      }
      return path;
    }
    Probe level;
    // A swing (`ClientboundAnimatePacket`) is recorded as the entity's event.
    public void sendToTrackingPlayers(Entity e, net.minecraft.network.protocol.Packet<? super net.minecraft.network.protocol.game.ClientGamePacketListener> packet) {
      if (packet instanceof net.minecraft.network.protocol.game.ClientboundTakeItemEntityPacket t) {
        for (var m : level.entities) if (m.getId() == t.playerId()) {
          var o = new JsonObject(); o.addProperty("take", t.amount()); level.sounds.computeIfAbsent(m, k -> new ArrayList<>()).add(o);
        }
      }
      // A lead's entity link (VMC-043c3): `[source, dest]`.
      if (packet instanceof net.minecraft.network.protocol.game.ClientboundSetEntityLinkPacket l) {
        var o = new JsonObject(); var a = new JsonArray(); a.add(l.getSourceId()); a.add(l.getDestId()); o.add("link", a);
        level.sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
      }
      if (packet instanceof net.minecraft.network.protocol.game.ClientboundSwingAnimationPacket a) {
        var o = new JsonObject(); o.addProperty("swing", a.hand().name().toLowerCase() + ":" + a.animation().type().getSerializedName() + ":" + a.animation().duration());
        level.sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
      }
    }
  }

  // Nobody tracks what is in a scene: a happy ghast that stops tells at once where (VMC-046d4).
  static class NoTrackers extends net.minecraft.server.level.ChunkMap {
    private NoTrackers() throws Exception { super(null, null, null, null, null, null, null, null, null, null, 0, false); }
    public void sendToTrackingPlayers(Entity e, net.minecraft.network.protocol.Packet<? super net.minecraft.network.protocol.game.ClientGamePacketListener> packet) {}
  }

  // A level without structures (a cat's variant asks for a swamp hut, VMC-044a3).
  static class NoStructures extends net.minecraft.world.level.StructureManager {
    NoStructures() { super(null, null, null); }
    public net.minecraft.world.level.levelgen.structure.StructureStart getStructureWithPieceAt(BlockPos p,
        net.minecraft.core.HolderSet<net.minecraft.world.level.levelgen.structure.Structure> s) {
      return null;
    }
  }

  static class Probe extends ServerLevel {
    NoStructures structures;
    public net.minecraft.world.level.StructureManager structureManager() { return structures; }
    net.minecraft.world.attribute.EnvironmentAttributeSystem env;
    public net.minecraft.world.attribute.EnvironmentAttributeSystem environmentAttributes() { return env; }
    Server server;
    public net.minecraft.server.MinecraftServer getServer() { return server; }
    Map<BlockPos, BlockState> blocks; List<Entity> entities; List<Player> fighters; GameRules rules; DamageSources sources; WorldBorder border;
    RegistryAccess access; long time; int ids; SceneChunk chunk;
    Map<Entity, List<JsonObject>> sounds;
    // The mob ticking: what it adds to the level and its level events are its own.
    Entity current;
    Probe() { super(null,null,null,null,null,null, List.of(),false); }
    // A family oracle's probe prepares the mobs of a scene (equipment, flags),
    // records more of each per tick and describes the scene (VMC-043b).
    void prepare(net.minecraft.world.entity.Mob m, int index) {}
    // Who a hit comes from: the player as found by uuid, or as listed.
    Player hitter(Player found, Player listed) { return found; }
    /** Before tick `t`, before its hits. */
    void before(int t) throws Exception {}
    void record(net.minecraft.world.entity.Mob m, JsonObject row) throws Exception {}
    void scene(JsonObject out) {}
    // Armour stands about (VMC-097j), and whether mobs may grief.
    List<Doll> dolls = List.of(); boolean griefing = true;
    // What a scene does at the start of tick `tick`, and how its players are set up (VMC-043m6).
    void before(int tick, List<net.minecraft.world.entity.Mob> mobs) throws Exception {}
    void stand(Fighter f, int index) throws Exception {}
    public RegistryAccess registryAccess() { return access; }
    // The biome a villager born here may take its type from (VMC-044c2).
    Holder<net.minecraft.world.level.biome.Biome> biome;
    public Holder<net.minecraft.world.level.biome.Biome> getBiome(BlockPos pos) { return biome; }
    public BlockState getBlockState(BlockPos p) { return blocks.getOrDefault(p, Blocks.AIR.defaultBlockState()); }
    public FluidState getFluidState(BlockPos p) { return getBlockState(p).getFluidState(); }
    public BlockGetter getChunkForCollisions(int x, int z) { return this; }
    public net.minecraft.world.level.chunk.ChunkAccess getChunk(int x, int z, net.minecraft.world.level.chunk.status.ChunkStatus s, boolean load) {
      if (chunk == null) {
        try {
          chunk = (SceneChunk)unsafe.allocateInstance(SceneChunk.class);
          chunk.level = this;
          // Every section reports fluid: fluid lookups then read the scene.
          var sections = new net.minecraft.world.level.chunk.LevelChunkSection[24];
          for (int i = 0; i < 24; i++) {
            sections[i] = (net.minecraft.world.level.chunk.LevelChunkSection)unsafe.allocateInstance(net.minecraft.world.level.chunk.LevelChunkSection.class);
            field(net.minecraft.world.level.chunk.LevelChunkSection.class, "fluidCount").setShort(sections[i], (short)1);
            field(net.minecraft.world.level.chunk.LevelChunkSection.class, "tickingFluidCount").setShort(sections[i], (short)1);
          }
          setFinal(net.minecraft.world.level.chunk.ChunkAccess.class, "sections", chunk, sections);
          setFinal(net.minecraft.world.level.chunk.ChunkAccess.class, "levelHeightAccessor", chunk, this);
        } catch (Exception e) { throw new RuntimeException(e); }
      }
      return chunk;
    }
    @SuppressWarnings({"unchecked","rawtypes"})
    public List<ServerPlayer> players() { return (List)fighters; }
    Map<Long, ScanChunk> scans = new HashMap<>();
    public net.minecraft.world.level.chunk.LevelChunk getChunk(int x, int z) {
      if (scans == null) scans = new HashMap<>();
      return scans.computeIfAbsent(net.minecraft.world.level.ChunkPos.pack(x, z), k -> {
        try {
          var c = (ScanChunk)unsafe.allocateInstance(ScanChunk.class);
          c.level = this; c.x = x; c.z = z; c.sections = new HashMap<>();
          return c;
        } catch (Exception e) { throw new RuntimeException(e); }
      });
    }
    public int getNextEntityId() { return ++ids; }
    public boolean isLoaded(BlockPos p) { return true; }
    public boolean isRainingAt(BlockPos p) { return false; }
    public boolean isPositionEntityTicking(BlockPos p) { return true; }
    // No light: brightness reads 0 (a monster's idle time ignores it); only
    // a village scene's chunks are loaded (a villager leaving its bed).
    public boolean hasChunk(int x, int z) { return poi != null; }
    public float getLightLevelDependentMagicValue(BlockPos p) { return 0.0F; }
    public int getRawBrightness(BlockPos p, int darkening) { return 0; }
    // Night, and no village (a village scene's POIs give one: VMC-044a), unless
    // a scene follows the sky (`realSky`, its darkening updated each tick: a
    // wandering trader's drinks, VMC-044a4).
    boolean realSky;
    public boolean isBrightOutside() { return realSky && super.isBrightOutside(); }
    net.minecraft.world.entity.ai.village.poi.PoiManager poi;
    net.minecraft.util.debug.LevelDebugSynchronizers debug;
    public net.minecraft.world.entity.ai.village.poi.PoiManager getPoiManager() { return poi; }
    public net.minecraft.util.debug.LevelDebugSynchronizers debugSynchronizers() { return debug; }
    public boolean isCloseToVillage(BlockPos p, int r) { return poi != null && super.isCloseToVillage(p, r); }
    public boolean isVillage(BlockPos p) { return poi != null && super.isVillage(p); }
    public boolean isVillage(SectionPos p) { return poi != null && super.isVillage(p); }
    /** A scene's raid (VMC-044e5), where `getRaidAt` finds it as `Raids.getNearbyRaid(p, 9216)` does. */
    net.minecraft.world.entity.raid.Raid raid;
    public net.minecraft.world.entity.raid.Raid getRaidAt(BlockPos p) {
      return raid != null && raid.isActive() && raid.getCenter().distSqr(p) < 9216 ? raid : null;
    }
    // A block set changes the scene, and a POI's record follows its state
    // (`ServerLevel.onBlockStateChange`).
    public boolean setBlock(BlockPos p, BlockState state, int flags, int recursion) {
      var old = getBlockState(p);
      blocks.put(p.immutable(), state);
      // One a mob sets is recorded as its (a turtle's eggs, VMC-043e).
      if (current != null) {
        var o = new JsonObject(); var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ());
        o.add("block", a); o.addProperty("state", net.minecraft.world.level.block.Block.getId(state));
        sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
      }
      if (poi != null) {
        var was = net.minecraft.world.entity.ai.village.poi.PoiTypes.forState(old);
        var now = net.minecraft.world.entity.ai.village.poi.PoiTypes.forState(state);
        if (!was.equals(now)) {
          if (was.isPresent()) poi.remove(p);
          now.ifPresent(t -> poi.add(p.immutable(), t));
        }
      }
      return true;
    }
    // Sky light: full where nothing of the scene stands above in the column.
    public int getBrightness(net.minecraft.world.level.LightLayer layer, BlockPos p) {
      if (layer != net.minecraft.world.level.LightLayer.SKY) return 0;
      for (var b : blocks.entrySet())
        if (b.getKey().getX() == p.getX() && b.getKey().getZ() == p.getZ() && b.getKey().getY() > p.getY() && !b.getValue().isAir()) return 0;
      return 15;
    }
    public WorldBorder getWorldBorder() { return border; }
    public int getMinY() { return -64; }
    public int getSeaLevel() { return 63; }
    public int getHeight() { return 384; }
    // A heightmap's column read from the scene's blocks (VMC-044d1: a
    // patrol's steps): above its highest block of the type, else the bottom.
    public int getHeight(net.minecraft.world.level.levelgen.Heightmap.Types type, int x, int z) {
      int top = getMinY();
      for (var b : blocks.entrySet())
        if (b.getKey().getX() == x && b.getKey().getZ() == z && b.getKey().getY() + 1 > top && type.isOpaque().test(b.getValue()))
          top = b.getKey().getY() + 1;
      return top;
    }
    public long getGameTime() { return time; }
    public GameRules getGameRules() { return rules; }
    BlockPos treasureResult;
    List<int[]> structureQueries;
    public BlockPos findNearestMapStructure(net.minecraft.tags.TagKey<net.minecraft.world.level.levelgen.structure.Structure> tag,
        BlockPos origin,int radius,boolean skipReferenced) {
      if (!tag.equals(net.minecraft.tags.StructureTags.DOLPHIN_LOCATED) || radius != 50 || skipReferenced)
        throw new AssertionError("Unexpected dolphin structure query");
      if (structureQueries != null) structureQueries.add(new int[] {origin.getX(),origin.getY(),origin.getZ()});
      return treasureResult;
    }
    public DamageSources damageSources() { return sources; }
    public net.minecraft.world.flag.FeatureFlagSet enabledFeatures() { return net.minecraft.world.flag.FeatureFlags.DEFAULT_FLAGS; }
    public net.minecraft.world.Difficulty getDifficulty() { return net.minecraft.world.Difficulty.NORMAL; }
    public net.minecraft.world.DifficultyInstance getCurrentDifficultyAt(BlockPos pos) {
      return new net.minecraft.world.DifficultyInstance(net.minecraft.world.Difficulty.NORMAL, 0L, 0L, 0.0F);
    }
    net.minecraft.server.ServerScoreboard scoreboard;
    public net.minecraft.server.ServerScoreboard getScoreboard() {
      if (scoreboard == null) scoreboard = new net.minecraft.server.ServerScoreboard(server);
      return scoreboard;
    }
    public void gameEvent(Holder<GameEvent> e, Vec3 p, GameEvent.Context c) {}
    // An entity a mob adds (a projectile, a thrown item) is recorded, not ticked.
    List<Entity> added;
    public boolean addFreshEntity(Entity e) {
      if (current == null) return false;
      // A village scene ticks what its mobs summon (VMC-044a: a golem).
      if (added != null) added.add(e);
      var o = new JsonObject(); o.addProperty("add", BuiltInRegistries.ENTITY_TYPE.getKey(e.getType()).toString());
      o.add("position", bits(e.position())); o.add("velocity", bits(e.getDeltaMovement()));
      o.addProperty("yaw", Float.floatToRawIntBits(e.getYRot())); o.addProperty("pitch", Float.floatToRawIntBits(e.getXRot()));
      // A thrown potion's potion (a witch's, VMC-043b6).
      if (e instanceof net.minecraft.world.entity.projectile.throwableitemprojectile.AbstractThrownPotion potion)
        o.addProperty("potion", potion.getItem().get(net.minecraft.core.component.DataComponents.POTION_CONTENTS).potion().orElseThrow().getRegisteredName());
      // A wither's blue skull (VMC-045b2a).
      if (e instanceof net.minecraft.world.entity.projectile.hurtingprojectile.WitherSkull skull) o.addProperty("dangerous", skull.isDangerous());
      // A celebrating villager's rocket (VMC-044e6): its flight and colours.
      if (e instanceof net.minecraft.world.entity.projectile.FireworkRocketEntity rocket) {
        var fireworks = rocket.getItem().get(net.minecraft.core.component.DataComponents.FIREWORKS);
        o.addProperty("flight", fireworks.flightDuration());
        var colours = new JsonArray();
        for (var x : fireworks.explosions()) for (int c : x.colors()) colours.add(c);
        o.add("colours", colours);
      }
      // The cloud of a creeper's effects (VMC-097j).
      if (e instanceof net.minecraft.world.entity.AreaEffectCloud cloud) {
        var c = net.minecraft.world.entity.AreaEffectCloud.class;
        var row = new JsonArray();
        try {
          row.add(bits(cloud.getRadius())); row.add(bits(cloud.getRadiusOnUse())); row.add(bits(cloud.getRadiusPerTick()));
          row.add(cloud.getWaitTime()); row.add(cloud.getDuration()); row.add(field(c, "reapplicationDelay").getInt(cloud));
          row.add(field(net.minecraft.core.particles.ColorParticleOption.class, "color").getInt(cloud.getParticle()));
          var given = new TreeMap<String, String>();
          ((net.minecraft.world.item.alchemy.PotionContents)field(c, "potionContents").get(cloud)).forEachEffect(
              i -> given.put(i.getEffect().getRegisteredName(), i.getDuration() + "*" + i.getAmplifier()), field(c, "potionDurationScale").getFloat(cloud));
          given.forEach((name, i) -> row.add(name + "*" + i));
        } catch (Exception x) { throw new RuntimeException(x); }
        o.add("cloud", row);
      }
      if (e instanceof net.minecraft.world.entity.item.ItemEntity item) {
        o.addProperty("item", BuiltInRegistries.ITEM.getKey(item.getItem().getItem()).toString()); o.addProperty("count", item.getItem().getCount());
        // A goat's horn (VMC-043k2): its instrument.
        var instrument = item.getItem().get(net.minecraft.core.component.DataComponents.INSTRUMENT);
        if (instrument != null) o.addProperty("instrument", instrument.instrument().unwrapKey().orElseThrow().identifier().toString());
      }
      sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
      return true;
    }
    public void levelEvent(Entity source, int type, BlockPos pos, int data) {
      if (current == null) return;
      var o = new JsonObject(); o.addProperty("event", type);
      var p = new JsonArray(); p.add(pos.getX()); p.add(pos.getY()); p.add(pos.getZ()); o.add("at", p); o.addProperty("data", data);
      sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
    }
    // A guardian's beam warning (event 21, VMC-043e), as its own row's.
    // A villager's raid particles (event 42, VMC-044e6) and a charging spear's
    // hits (2, VMC-046f3), too.
    public void broadcastEntityEvent(Entity e, byte b) {
      if (!(e instanceof net.minecraft.world.entity.monster.Guardian)
          && !(e instanceof net.minecraft.world.entity.npc.villager.Villager && b == 42) && b != 2) return;
      var o = new JsonObject(); o.addProperty("entity_event", (int)b);
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
    }
    public void broadcastDamageEvent(Entity e, DamageSource s) {}
    // A bell a villager rings (VMC-044e6): its block entity, and its block
    // event recorded as the mob's and run after the mobs' turns.
    public net.minecraft.world.level.block.entity.BlockEntity getBlockEntity(BlockPos p) {
      var s = getBlockState(p);
      if (!s.is(Blocks.BELL)) return null;
      var bell = new net.minecraft.world.level.block.entity.BellBlockEntity(p, s);
      bell.setLevel(this);
      return bell;
    }
    // A scene's chests (VMC-043m3), and what each holds.
    Map<BlockPos, net.minecraft.world.level.block.entity.BlockEntity> stocks() { return Map.of(); }
    JsonElement stock() { return JsonNull.INSTANCE; }
    List<Object[]> blockEvents;
    public void blockEvent(BlockPos p, net.minecraft.world.level.block.Block b, int b0, int b1) {
      if (blockEvents == null) blockEvents = new ArrayList<>();
      blockEvents.add(new Object[]{p.immutable(), b0, b1});
      if (current == null) return;
      var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ());
      var o = new JsonObject(); o.add("block_event", a); o.addProperty("type", b0); o.addProperty("data", b1);
      sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
    }
    // Whose sounds and particles are recorded between the mobs' turns (one acted on).
    Entity acted;
    // What a mob sends (VMC-042d), as `ClientboundLevelParticlesPacket` carries
    // it: every other overload of `sendParticles` ends here.
    public <T extends ParticleOptions> int sendParticles(T particle, boolean override, boolean always, double x, double y, double z, int n,
        double dx, double dy, double dz, double sx, double sy, double sz, net.minecraft.network.protocol.game.ClientboundLevelParticlesPacket.RandomizationType mode) {
      var e = turn != null ? turn : current != null ? current : acted;
      if (e == null || sounds == null) return 0;
      var o = new JsonObject(); o.addProperty("particle", BuiltInRegistries.PARTICLE_TYPE.getKey(particle.getType()).toString());
      if (particle instanceof net.minecraft.core.particles.BlockParticleOption b) o.addProperty("option", net.minecraft.world.level.block.Block.getId(b.getState()));
      else if (particle instanceof net.minecraft.core.particles.ItemParticleOption i) o.addProperty("option", BuiltInRegistries.ITEM.getKey(i.getItem().item().value()).toString());
      else if (particle instanceof net.minecraft.core.particles.SpellParticleOption) {
        var buf = io.netty.buffer.Unpooled.buffer();
        net.minecraft.core.particles.SpellParticleOption.streamCodec((net.minecraft.core.particles.ParticleType<net.minecraft.core.particles.SpellParticleOption>)particle.getType())
            .encode(buf, (net.minecraft.core.particles.SpellParticleOption)particle);
        o.addProperty("option", HexFormat.of().formatHex(io.netty.buffer.ByteBufUtil.getBytes(buf)));
      }
      o.add("at", MobAiOracle.bits(new Vec3(x, y, z))); o.addProperty("count", n);
      var spread = new JsonArray(); for (double d : new double[]{dx, dy, dz}) spread.add(Float.floatToRawIntBits((float)d)); o.add("spread", spread);
      var speed = new JsonArray(); for (double d : new double[]{sx, sy, sz}) speed.add(Float.floatToRawIntBits((float)d)); o.add("speed", speed);
      o.addProperty("mode", mode.ordinal());
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
      return 0;
    }
    void sound(Entity e, Holder<SoundEvent> s, float volume, float pitch) {
      if (e == null) return;
      var o = new JsonObject(); o.addProperty("sound", s.value().location().toString());
      o.addProperty("volume", Float.floatToRawIntBits(volume)); o.addProperty("pitch", Float.floatToRawIntBits(pitch));
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
    }
    // Of several that stand in one place, whose tick it is (a foal in its parent).
    Entity turn;
    // `Entity.playSound` plays at the entity for everyone (no except): the
    // sound is the nearest ticking mob's.
    public void playSeededSound(Entity e, double x, double y, double z, Holder<SoundEvent> s, SoundSource c, float v, float p, long seed) {
      Entity at = null;
      for (var m : entities) if ((at == null || at != turn) && m.getX() == x && m.getY() == y && m.getZ() == z) at = m;
      // A sound at a block (a turtle laying, VMC-043e; a zombie stamping eggs,
      // VMC-043b2) is the ticking mob's.
      if (at == null) at = current;
      sound(at, s, v, p);
    }
    public void playSeededSound(Entity e, Entity t, Holder<SoundEvent> s, SoundSource c, float v, float p, long seed) { sound(t, s, v, p); }
    public List<Entity> getEntities(Entity except, AABB box, Predicate<? super Entity> test) {
      var out = new ArrayList<Entity>();
      for (var e : entities) if (!e.isRemoved() && e != except && e.getBoundingBox().intersects(box) && test.test(e)) out.add(e);
      return out;
    }
    // A frog finds what its tongue is out for by its id (VMC-043k3).
    public Entity getEntity(int id) {
      for (var e : entities) if (e.getId() == id && !e.isRemoved()) return e;
      return null;
    }
    // Memories hold entities by UUID (a piglin's anger).
    public Entity getEntity(UUID uuid) {
      for (var e : entities) if (e.getUUID().equals(uuid)) return e;
      return null;
    }
    // A mob a golem kills leaves the level's waypoints (VMC-044a).
    net.minecraft.server.waypoints.ServerWaypointManager waypoints;
    public net.minecraft.server.waypoints.ServerWaypointManager getWaypointManager() {
      if (waypoints == null) waypoints = new net.minecraft.server.waypoints.ServerWaypointManager();
      return waypoints;
    }
    // A golem's villagers (VMC-044a): by type test, in the scene's order.
    public <T extends Entity> void getEntities(net.minecraft.world.level.entity.EntityTypeTest<Entity, T> type, AABB box,
        Predicate<? super T> test, List<? super T> output, int max) {
      for (var e : entities) {
        if (output.size() >= max) return;
        T t = type.tryCast(e);
        if (t != null && !e.isRemoved() && e.getBoundingBox().intersects(box) && test.test(t)) output.add(t);
      }
    }
    public <T extends Entity> List<T> getEntitiesOfClass(Class<T> type, AABB box, Predicate<? super T> test) {
      var out = new ArrayList<T>();
      for (var e : entities) if (!e.isRemoved() && type.isInstance(e) && e.getBoundingBox().intersects(box) && test.test(type.cast(e))) out.add(type.cast(e));
      return out;
    }
  }

  /** A player standing still: hits on it are recorded, not applied. */
  static class Fighter extends Player {
    net.minecraft.world.level.GameType mode;
    final List<JsonObject> hits = new ArrayList<>();
    Fighter(net.minecraft.world.level.Level level, int n, net.minecraft.world.level.GameType mode) {
      super(level, new com.mojang.authlib.GameProfile(new UUID(1, n), "Fighter" + n));
      this.mode = mode;
      getAbilities().invulnerable = mode == net.minecraft.world.level.GameType.CREATIVE;
    }
    public net.minecraft.world.level.GameType gameMode() { return mode; }
    public boolean hurtServer(ServerLevel level, DamageSource source, float amount) {
      var o = new JsonObject(); o.addProperty("player", getUUID().getLeastSignificantBits());
      o.addProperty("amount", Float.floatToRawIntBits(amount)); o.addProperty("type", source.typeHolder().unwrapKey().orElseThrow().identifier().toString());
      o.addProperty("by", source.getEntity() == null ? -1 : source.getEntity().getId());
      hits.add(o);
      return true;
    }
    // What a hit adds goes with it (VMC-043b: a burning zombie's fire, a husk's hunger).
    public boolean addEffect(net.minecraft.world.effect.MobEffectInstance effect, Entity source) {
      // A dolphin's grace and an illusioner's blindness come with no hit (VMC-043e, VMC-043n3).
      if (source instanceof net.minecraft.world.entity.animal.dolphin.Dolphin || source instanceof net.minecraft.world.entity.monster.illager.Illusioner) {
        var o = new JsonObject(); o.addProperty("player", getUUID().getLeastSignificantBits());
        o.addProperty("by", source.getId());
        o.addProperty("effect", BuiltInRegistries.MOB_EFFECT.getKey(effect.getEffect().value()).toString());
        o.addProperty("duration", effect.getDuration());
        hits.add(o);
        return true;
      }
      if (!hits.isEmpty()) {
        var o = hits.get(hits.size() - 1);
        o.addProperty("effect", BuiltInRegistries.MOB_EFFECT.getKey(effect.getEffect().value()).toString());
        o.addProperty("duration", effect.getDuration());
      }
      return true;
    }
    public void igniteForTicks(int ticks) {
      if (!hits.isEmpty()) hits.get(hits.size() - 1).addProperty("ignite", ticks);
    }
  }

  /**
   * A fighter as the level lists it (`players()`, which sensors read as server
   * players): a `Fighter`'s state copied into a `ServerPlayer` that is never
   * ticked, its game mode and hits the fighter's.
   */
  static class ServerFighter extends ServerPlayer {
    net.minecraft.world.level.GameType mode;
    List<JsonObject> hits;
    // A raised shield (mode `survival:shield`, VMC-044d5) blocks every hit a
    // mob strikes itself: its attacker's `blockedByItem` runs, the push it
    // gives the player recorded with the hit, and the hit does not land.
    boolean shield;
    private ServerFighter() { super(null, null, null, null); }
    // It keeps no statistics.
    public void awardStat(net.minecraft.stats.Stat<?> stat, int count) {}
    public void awardKillScore(Entity victim, DamageSource source) {}
    public net.minecraft.world.level.GameType gameMode() { return mode; }
    public boolean isSpectator() { return mode == net.minecraft.world.level.GameType.SPECTATOR; }
    public boolean isCreative() { return mode == net.minecraft.world.level.GameType.CREATIVE; }
    public boolean hurtServer(ServerLevel level, DamageSource source, float amount) {
      var o = new JsonObject(); o.addProperty("player", getUUID().getLeastSignificantBits());
      o.addProperty("amount", Float.floatToRawIntBits(amount)); o.addProperty("type", source.typeHolder().unwrapKey().orElseThrow().identifier().toString());
      o.addProperty("by", source.getEntity() == null ? -1 : source.getEntity().getId());
      hits.add(o);
      if (shield && !source.is(net.minecraft.tags.DamageTypeTags.IS_PROJECTILE) && source.getDirectEntity() instanceof LivingEntity attacker) {
        try {
          var blocked = LivingEntity.class.getDeclaredMethod("blockedByItem", LivingEntity.class, DamageSource.class, float.class, boolean.class);
          blocked.setAccessible(true);
          // The push alone, then added to the motion as it would have been.
          var before = getDeltaMovement();
          setDeltaMovement(Vec3.ZERO);
          blocked.invoke(attacker, this, source, amount, true);
          o.add("blocked", bits(getDeltaMovement()));
          setDeltaMovement(before.add(getDeltaMovement()));
        } catch (ReflectiveOperationException e) { throw new RuntimeException(e); }
        return false;
      }
      return true;
    }
    public boolean addEffect(net.minecraft.world.effect.MobEffectInstance effect, Entity source) {
      // A dolphin's grace, a warden's darkness and an illusioner's blindness
      // come with no hit (VMC-043e, VMC-045c, VMC-043n3).
      if (source instanceof net.minecraft.world.entity.animal.dolphin.Dolphin || source instanceof net.minecraft.world.entity.monster.warden.Warden
          || source instanceof net.minecraft.world.entity.monster.illager.Illusioner) {
        var o = new JsonObject(); o.addProperty("player", getUUID().getLeastSignificantBits());
        o.addProperty("by", source.getId());
        o.addProperty("effect", BuiltInRegistries.MOB_EFFECT.getKey(effect.getEffect().value()).toString());
        o.addProperty("duration", effect.getDuration());
        hits.add(o);
        return true;
      }
      if (!hits.isEmpty()) {
        var o = hits.get(hits.size() - 1);
        o.addProperty("effect", BuiltInRegistries.MOB_EFFECT.getKey(effect.getEffect().value()).toString());
        o.addProperty("duration", effect.getDuration());
      }
      return true;
    }
    public void igniteForTicks(int ticks) {
      if (!hits.isEmpty()) hits.get(hits.size() - 1).addProperty("ignite", ticks);
    }
  }

  static ServerFighter serverFighter(Fighter f) throws Exception {
    var s = (ServerFighter)unsafe.allocateInstance(ServerFighter.class);
    follow(s, f);
    return s;
  }

  /** `s` is as `f` is now. */
  static void follow(ServerFighter s, Fighter f) throws Exception {
    for (Class<?> c = Player.class; c != Object.class; c = c.getSuperclass())
      for (var field : c.getDeclaredFields()) {
        if (java.lang.reflect.Modifier.isStatic(field.getModifiers())) continue;
        long at = unsafe.objectFieldOffset(field);
        var t = field.getType();
        if (t == int.class) unsafe.putInt(s, at, unsafe.getInt(f, at));
        else if (t == long.class) unsafe.putLong(s, at, unsafe.getLong(f, at));
        else if (t == double.class) unsafe.putDouble(s, at, unsafe.getDouble(f, at));
        else if (t == float.class) unsafe.putFloat(s, at, unsafe.getFloat(f, at));
        else if (t == boolean.class) unsafe.putBoolean(s, at, unsafe.getBoolean(f, at));
        else if (t == byte.class) unsafe.putByte(s, at, unsafe.getByte(f, at));
        else if (t == short.class) unsafe.putShort(s, at, unsafe.getShort(f, at));
        else if (t == char.class) unsafe.putChar(s, at, unsafe.getChar(f, at));
        else unsafe.putObject(s, at, unsafe.getObject(f, at));
      }
    s.mode = f.mode; s.hits = f.hits;
    // What a spear's charge goes by (VMC-046f3): it stands still.
    s.setKnownMovement(Vec3.ZERO);
  }

  static class Zombie extends net.minecraft.world.entity.monster.zombie.Zombie {
    Zombie(Probe level) { super(EntityTypes.ZOMBIE, level); }
    public net.minecraft.world.scores.PlayerTeam getTeam() { return null; }
    protected boolean convertsInWater() { return false; }
  }

  static class Pig extends net.minecraft.world.entity.animal.pig.Pig {
    Pig(Probe level) { super(EntityTypes.PIG, level); }
    public net.minecraft.world.scores.PlayerTeam getTeam() { return null; }
  }

  /** Whether piglins, brutes and hoglins turn, as outside the Nether (VMC-043n1); a scene sets it. */
  static boolean zombify;

  static class Piglin extends net.minecraft.world.entity.monster.piglin.Piglin {
    Piglin(Probe level) { super(EntityTypes.PIGLIN, level); }
    public net.minecraft.world.scores.PlayerTeam getTeam() { return null; }
    public boolean isConverting() { return zombify && super.isConverting(); }
  }

  static class NetherHoglin extends net.minecraft.world.entity.monster.hoglin.Hoglin {
    NetherHoglin(Probe level) { super(EntityTypes.HOGLIN, level); }
    public net.minecraft.world.scores.PlayerTeam getTeam() { return null; }
    public boolean isConverting() { return zombify && super.isConverting(); }
  }

  static class PiglinBrute extends net.minecraft.world.entity.monster.piglin.PiglinBrute {
    PiglinBrute(Probe level) { super(EntityTypes.PIGLIN_BRUTE, level); }
    public net.minecraft.world.scores.PlayerTeam getTeam() { return null; }
    public boolean isConverting() { return zombify && super.isConverting(); }
  }

  /**
   * A fresh mob of `type`: the subclasses above where the probe needs one
   * (no team, no conversions), otherwise the type's own (families add a
   * subclass only to override something).
   */
  static net.minecraft.world.entity.Mob mob(String type, Probe level) {
    return switch (type) {
      case "minecraft:zombie" -> new Zombie(level);
      case "minecraft:pig" -> new Pig(level);
      case "minecraft:piglin" -> new Piglin(level);
      case "minecraft:villager" -> new VillageOracle.Villager(level);
      case "minecraft:hoglin" -> new NetherHoglin(level);
      case "minecraft:piglin_brute" -> new PiglinBrute(level);
      // Any other type as its own factory makes it (no `finalizeSpawn`).
      default -> (net.minecraft.world.entity.Mob)BuiltInRegistries.ENTITY_TYPE.getValue(Identifier.parse(type)).create(level, EntitySpawnReason.COMMAND);
    };
  }

  static void setFinal(Class<?> c, String n, Object o, Object v) throws Exception {
    var f = c.getDeclaredField(n); unsafe.putObject(o, unsafe.objectFieldOffset(f), v);
  }
  static Field field(Class<?> c, String n) throws Exception { var f=c.getDeclaredField(n); f.setAccessible(true); return f; }
  static String bits(double d) { return HexFormat.of().toHexDigits(Double.doubleToRawLongBits(d)); }
  static JsonArray bits(Vec3 v) { var a=new JsonArray(); a.add(bits(v.x)); a.add(bits(v.y)); a.add(bits(v.z)); return a; }

  // The vanilla data pack's tags of `registry`, bound to its holders.
  @SuppressWarnings({"unchecked","rawtypes"})
  static void bind(net.minecraft.server.packs.resources.ResourceManager resources, net.minecraft.core.Registry registry) throws Exception {
    Map<Object, Collection<Object>> tags = (Map)net.minecraft.tags.TagLoader.loadTagsForRegistry(resources, registry.key(), (id, required) -> registry.get((Identifier)id));
    var memberships = new HashMap<Object, List<Object>>();
    for (var entry : tags.entrySet()) for (var h : entry.getValue()) memberships.computeIfAbsent(h, k -> new ArrayList<>()).add(entry.getKey());
    var bindTags = Holder.Reference.class.getDeclaredMethod("bindTags", Collection.class); bindTags.setAccessible(true);
    for (Object holder : (List)registry.listElements().toList()) bindTags.invoke(holder, memberships.getOrDefault(holder, List.of()));
  }

  static <T> MappedRegistry<T> registry(ResourceKey<Registry<T>> key, HolderLookup.Provider lookup) {
    var source = lookup.lookupOrThrow(key);
    var result = new MappedRegistry<T>(key, com.mojang.serialization.Lifecycle.stable());
    for (var id : source.listElementIds().sorted(Comparator.comparing(k -> k.identifier().toString())).toList())
      result.register(id, source.getOrThrow(id).value(), RegistrationInfo.BUILT_IN);
    result.freeze();
    return result;
  }

  /** Goat horns' instruments with their tags in the pack's order (VMC-043k2). */
  static Registry<net.minecraft.world.item.Instrument> instruments(HolderLookup.Provider lookup) throws Exception {
    var registry = registry(Registries.INSTRUMENT, lookup);
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      net.minecraft.tags.TagLoader.loadTagsForExistingRegistries(resources, new RegistryAccess.ImmutableRegistryAccess(List.of(registry)))
          .forEach(Registry.PendingTags::apply);
    }
    return registry;
  }

  static Probe probe(HolderLookup.Provider lookup, RegistryAccess access, DamageSources sources) throws Exception {
    return probe(Probe.class, lookup, access, sources);
  }

  /** A probe level of class `kind` (a subclass of `Probe` another oracle overrides). */
  static <P extends Probe> P probe(Class<P> kind, HolderLookup.Provider lookup, RegistryAccess access, DamageSources sources) throws Exception {
    var level = kind.cast(unsafe.allocateInstance(kind));
    level.blocks = new HashMap<>(); level.entities = new ArrayList<>(); level.fighters = new ArrayList<>();
    level.sounds = new HashMap<>();
    level.rules = new GameRules(FeatureFlagSet.of());
    level.dolls = List.of(); level.griefing = true;
    level.border = new WorldBorder();
    level.env = net.minecraft.world.attribute.EnvironmentAttributeSystem.builder().build();
    level.structures = (NoStructures)unsafe.allocateInstance(NoStructures.class);
    level.server = (Server)unsafe.allocateInstance(Server.class);
    level.server.subscribers = new net.minecraft.util.debug.ServerDebugSubscribers(level.server);
    level.server.registries = new net.minecraft.server.ReloadableServerRegistries.Holder(lookup);
    level.server.level = level;
    setFinal(net.minecraft.world.level.Level.class, "dimension", level, net.minecraft.world.level.Level.OVERWORLD);
    level.access = access;
    level.sources = sources;
    level.time = 1000L;
    var chunks = (NoChunks)unsafe.allocateInstance(NoChunks.class);
    chunks.level = level;
    setFinal(net.minecraft.server.level.ServerChunkCache.class, "chunkMap", chunks, unsafe.allocateInstance(NoTrackers.class));
    setFinal(ServerLevel.class, "chunkSource", level, chunks);
    for (var f : List.of("random", "threadSafeRandom", "soundSeedGenerator")) {
      try {
        var field = net.minecraft.world.level.Level.class.getDeclaredField(f);
        unsafe.putObject(level, unsafe.objectFieldOffset(field), net.minecraft.util.RandomSource.create(7L));
      } catch (NoSuchFieldException e) {}
    }
    return level;
  }

  // ---- facts ----

  static String goalName(Goal g) {
    Class<?> c = g.getClass();
    // An oracle's own subclasses (in the default package) name vanilla's goal.
    while (c.isAnonymousClass() || c.getPackageName().isEmpty()) c = c.getSuperclass();
    return c.getSimpleName();
  }

  static JsonArray goals(GoalSelector selector) {
    var out = new JsonArray();
    for (WrappedGoal w : selector.getAvailableGoals()) {
      var row = new JsonArray(); row.add(w.getPriority()); row.add(goalName(w.getGoal()));
      var flags = new JsonArray(); for (var f : w.getFlags()) flags.add(f.name().toLowerCase()); row.add(flags);
      out.add(row);
    }
    return out;
  }

  /** A sound's registry id; null where a block's sound set has none. */
  static Integer soundId(Optional<net.minecraft.core.Holder<net.minecraft.sounds.SoundEvent>> sound) {
    return sound.map(s -> BuiltInRegistries.SOUND_EVENT.getId(s.value())).orElse(null);
  }

  /**
   * How a step on each block and a fall onto it sound (its block sound set): `[volume,
   * pitch, wood, step, fall, liquid, crystal, place, set]`, and by block id which; its
   * states all sound the same, but for a cracked pot, which only breaks.
   */
  static JsonObject steps() throws Exception {
    var sets = StructureOracle.serverRegistries().lookupOrThrow(net.minecraft.core.registries.Registries.BLOCK_SOUND_SET);
    var types = new ArrayList<JsonArray>(); var blocks = new JsonArray();
    for (var block : BuiltInRegistries.BLOCK) {
      var own = new HashSet<JsonArray>();
      for (var state : block instanceof net.minecraft.world.level.block.DecoratedPotBlock ? List.of(block.defaultBlockState()) : block.getStateDefinition().getPossibleStates()) {
        var holder = state.getSounds().map(sets::getOrThrow);
        var sound = holder.map(h -> h.value()).orElse(net.minecraft.world.level.block.sounds.BlockSoundSet.EMPTY);
        var row = new JsonArray();
        row.add(Float.floatToRawIntBits(sound.volume())); row.add(Float.floatToRawIntBits(sound.pitch()));
        row.add(holder.isPresent() && holder.get().is(net.minecraft.tags.BlockSoundSetTags.SOUNDS_WOODEN));
        row.add(soundId(sound.stepSound())); row.add(soundId(sound.fallSound()));
        row.add(state.liquid()); row.add(state.is(net.minecraft.tags.BlockTags.CRYSTAL_SOUND_BLOCKS));
        row.add(soundId(sound.placeSound()));
        row.add(state.getSounds().map(key -> key.identifier().toString()).orElse(null));
        own.add(row);
      }
      if (own.size() != 1) throw new IllegalStateException(block + " sounds by its state");
      var row = own.iterator().next();
      if (!types.contains(row)) types.add(row);
      blocks.add(types.indexOf(row));
    }
    var out = new JsonObject(); var rows = new JsonArray(); types.forEach(rows::add);
    out.add("types", rows); out.add("blocks", blocks);
    return out;
  }

  /**
   * What a mob's step sounds like (`playStepSound`, once its `MovementEmission`
   * has sounds): null, `"block"` for the block's own, or `[sound, volume,
   * pitch]`, as it is made: grown, of its default variant, on land.
   */
  static JsonElement step(net.minecraft.world.entity.Mob mob, Probe level) throws Exception {
    java.lang.reflect.Method play = null;
    for (Class<?> c = mob.getClass(); play == null; c = c.getSuperclass())
      try { play = c.getDeclaredMethod("playStepSound", BlockPos.class, BlockState.class); } catch (NoSuchMethodException e) {}
    if (!((Entity.MovementEmission)invoke(Entity.class.getDeclaredMethod("getMovementEmission"), mob)).emitsSounds()) return JsonNull.INSTANCE;
    if (play.getDeclaringClass() == Entity.class) return new JsonPrimitive("block");
    level.current = mob; level.sounds.clear();
    invoke(play, mob, BlockPos.ZERO.below(), Blocks.STONE.defaultBlockState());
    var made = level.sounds.getOrDefault(mob, List.of());
    level.current = null; level.sounds.clear();
    if (made.isEmpty()) return JsonNull.INSTANCE;
    var name = made.getFirst().get("sound").getAsString();
    if (name.equals("minecraft:block.stone.step")) return new JsonPrimitive("block");
    var row = new JsonArray(); row.add(name); row.add(made.getFirst().get("volume")); row.add(made.getFirst().get("pitch"));
    return row;
  }

  /** `method`, of a class that overrides it too, called on `on`. */
  static Object invoke(java.lang.reflect.Method method, Object on, Object... args) throws Exception {
    method.setAccessible(true);
    return method.invoke(on, args);
  }

  static JsonObject facts(Probe level) throws Exception {
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1);
    var asin = new JsonArray(); var cos = new JsonArray();
    for (var d : (double[])field(net.minecraft.util.Mth.class, "ASIN_TAB").get(null)) asin.add(bits(d));
    for (var d : (double[])field(net.minecraft.util.Mth.class, "COS_TAB").get(null)) cos.add(bits(d));
    var atan = new JsonObject(); atan.add("asin", asin); atan.add("cos", cos); out.add("atan2", atan);
    var types = new JsonArray();
    for (var t : PathType.values()) { var o = new JsonObject(); o.addProperty("name", t.name().toLowerCase()); o.addProperty("malus", t.getMalus()); types.add(o); }
    out.add("path_types", types);
    // Every state's path type, one byte per state id.
    var fromState = net.minecraft.world.level.pathfinder.WalkNodeEvaluator.class.getDeclaredMethod("getPathTypeFromState", BlockGetter.class, BlockPos.class);
    fromState.setAccessible(true);
    var states = new StringBuilder();
    var origin = BlockPos.ZERO;
    for (int id = 0; id < net.minecraft.world.level.block.Block.BLOCK_STATE_REGISTRY.size(); id++) {
      var state = net.minecraft.world.level.block.Block.BLOCK_STATE_REGISTRY.byId(id);
      level.blocks.put(origin, state);
      states.append(String.format("%02x", ((PathType)fromState.invoke(null, level, origin)).ordinal()));
    }
    level.blocks.clear();
    out.addProperty("path_type_states", states.toString());
    // Per state what the node evaluators ask of it beyond its path type:
    // bit 0..2 `isPathfindable` for land, water and air, bit 3 the water block,
    // bit 4 what frogs prefer to jump to.
    var flags = new StringBuilder();
    var kinds = net.minecraft.world.level.pathfinder.PathComputationType.values();
    for (int id = 0; id < net.minecraft.world.level.block.Block.BLOCK_STATE_REGISTRY.size(); id++) {
      var state = net.minecraft.world.level.block.Block.BLOCK_STATE_REGISTRY.byId(id);
      int bits = 0;
      for (var kind : kinds) if (state.isPathfindable(kind)) bits |= 1 << kind.ordinal();
      if (state.is(Blocks.WATER)) bits |= 8;
      if (state.is(net.minecraft.tags.BlockTags.FROG_PREFER_JUMP_TO)) bits |= 16;
      flags.append(String.format("%02x", bits));
    }
    out.addProperty("path_flags", flags.toString());
    var hidden = new JsonObject();
    BuiltInRegistries.ITEM.keySet().stream().sorted(Comparator.comparing(Identifier::toString)).forEach(id -> {
      var item = BuiltInRegistries.ITEM.getValue(id);
      var v = item.components().get(net.minecraft.core.component.DataComponents.MOB_VISIBILITY);
      var e = item.components().get(net.minecraft.core.component.DataComponents.EQUIPPABLE);
      if (v == null || e == null) return;
      var o = new JsonObject(); o.addProperty("visibility", v.visibility()); o.addProperty("slot", e.slot().getName());
      var t = new JsonArray(); v.targetingEntityTypes().forEach(h -> t.add(h.unwrapKey().orElseThrow().identifier().toString()));
      o.add("types", t); hidden.add(id.toString(), o);
    });
    out.add("mob_visibility", hidden);
    var mobs = new JsonObject();
    var ambient = net.minecraft.world.entity.Mob.class.getDeclaredMethod("getAmbientSound"); ambient.setAccessible(true);
    var volume = LivingEntity.class.getDeclaredMethod("getSoundVolume"); volume.setAccessible(true);
    var goalSelector = field(net.minecraft.world.entity.Mob.class, "goalSelector");
    var targetSelector = field(net.minecraft.world.entity.Mob.class, "targetSelector");
    for (var name : MOBS) {
      net.minecraft.world.entity.Mob mob = mob(name, level);
      var row = new JsonObject();
      row.addProperty("max_head_y_rot", mob.getMaxHeadYRot());
      row.addProperty("max_head_x_rot", mob.getMaxHeadXRot());
      row.addProperty("head_rot_speed", mob.getHeadRotSpeed());
      // A resting bat draws whether it squeaks: seeded so it does, every run.
      mob.getRandom().setSeed(4985L);
      var sound = (SoundEvent)ambient.invoke(mob);
      row.addProperty("ambient_sound", sound == null ? null : sound.location().toString());
      row.addProperty("ambient_sound_interval", mob.getAmbientSoundInterval());
      row.addProperty("sound_volume", (float)volume.invoke(mob));
      row.add("step", step(mob, level));
      // A `Monster` idles faster in light (`updateNoActionTime`; not a ghast's or cube's, VMC-043d).
      row.addProperty("monster", mob instanceof net.minecraft.world.entity.monster.Monster);
      var malus = new JsonObject();
      for (var t : PathType.values()) if (mob.getPathfindingMalus(t) != t.getMalus()) malus.addProperty(t.name().toLowerCase(), mob.getPathfindingMalus(t));
      row.add("malus", malus);
      row.add("goals", goals((GoalSelector)goalSelector.get(mob)));
      row.add("targets", goals((GoalSelector)targetSelector.get(mob)));
      mobs.add(name, row);
    }
    out.add("mobs", mobs);
    // A shulker's look control by attach face (3D order): the forward and
    // right axes its yaw is measured in (`ShulkerLookControl.getYRotD`).
    var shulker = new JsonArray();
    for (var face : Direction.values()) {
      var opposite = face.getOpposite();
      var forward = opposite.getRotation().transform(new org.joml.Vector3f(Direction.SOUTH.getUnitVec3f()));
      var up = opposite.getUnitVec3i();
      var right = new org.joml.Vector3f(up.getX(), up.getY(), up.getZ()); right.cross(forward);
      var row = new JsonArray();
      for (float f : new float[]{forward.x, forward.y, forward.z, right.x, right.y, right.z}) row.add(Float.floatToRawIntBits(f));
      shulker.add(row);
    }
    out.add("shulker_look", shulker);
    out.add("step_sounds", steps());
    out.add("sulfur_cube_archetypes", archetypes(level));
    var sounds = new JsonObject();
    var names = new ArrayList<String>(SOUNDS);
    // A sulfur cube's own and its archetypes' (VMC-043m6).
    for (var id : BuiltInRegistries.SOUND_EVENT.keySet().stream().map(Identifier::toString).sorted().toList())
      if (id.contains("sulfur_cube.")) names.add(id);
    names.add("minecraft:entity.tnt.primed");
    for (var m : mobs.entrySet()) {
      var s = m.getValue().getAsJsonObject().get("ambient_sound");
      if (!s.isJsonNull()) names.add(s.getAsString());
    }
    for (var n : names) sounds.addProperty(n, BuiltInRegistries.SOUND_EVENT.getId(BuiltInRegistries.SOUND_EVENT.getValue(Identifier.parse(n))));
    out.add("sounds", sounds);
    // A main-hand swing of the default animation (an empty hand's), after
    // its entity id: `ClientboundSwingAnimationPacket`'s fields.
    var buf = io.netty.buffer.Unpooled.buffer();
    net.minecraft.network.protocol.game.ClientboundSwingAnimationPacket.STREAM_CODEC.encode(buf,
        new net.minecraft.network.protocol.game.ClientboundSwingAnimationPacket(0, net.minecraft.world.InteractionHand.MAIN_HAND,
            net.minecraft.world.item.component.SwingAnimation.DEFAULT));
    var bytes = new byte[buf.readableBytes()]; buf.readBytes(bytes);
    out.addProperty("swing_fields", HexFormat.of().formatHex(bytes, 1, bytes.length));
    return out;
  }

  /**
   * What each kind of block a sulfur cube swallowed makes of it (VMC-043m6),
   * in registry order: the tag of its items, attribute modifiers, whether it
   * floats, its knockback, sounds, explosion and contact damage; `fallback`:
   * the knockback and sounds of a block of no kind.
   */
  /** What an archetype does to the blocks about it (VMC-110e), as an enchantment's `location_changed`. */
  static void locationEffects(JsonObject o, net.minecraft.world.entity.SulfurCubeArchetype a, net.minecraft.core.HolderLookup.Provider access) {
    if (!a.locationBasedEffects().isEmpty())
      o.add("location_based_effects", net.minecraft.world.item.enchantment.ConditionalEffect
          .codec(net.minecraft.world.item.enchantment.effects.EnchantmentLocationBasedEffect.CODEC).listOf()
          .encodeStart(access.createSerializationContext(com.mojang.serialization.JsonOps.INSTANCE), a.locationBasedEffects()).getOrThrow());
  }

  static JsonObject archetypes(Probe level) {
    var facts = new JsonObject(); var none = new JsonObject();
    var power = net.minecraft.world.entity.SulfurCubeArchetype.DEFAULT_KNOCKBACK_MODIFIERS; var usual = net.minecraft.world.entity.SulfurCubeArchetype.DEFAULT_SOUND_SETTINGS;
    none.addProperty("horizontal_power", power.horizontalPower()); none.addProperty("vertical_power", power.verticalPower());
    none.addProperty("hit_sound", usual.hitSound().orElseThrow().value().location().toString()); none.addProperty("push_sound", usual.pushSound().orElseThrow().value().location().toString());
    none.addProperty("push_threshold", usual.pushSoundImpulseThreshold()); none.addProperty("push_cooldown", usual.pushSoundCooldown());
    facts.add("fallback", none);
    var out = new JsonArray();
    for (var holder : level.registryAccess().lookupOrThrow(net.minecraft.core.registries.Registries.SULFUR_CUBE_ARCHETYPE).listElements().toList()) {
      var a = holder.value(); var o = new JsonObject();
      o.addProperty("name", holder.key().identifier().toString());
      o.addProperty("items", a.items().unwrapKey().orElseThrow().location().toString());
      var modifiers = new JsonArray();
      for (var m : a.attributeModifiers()) {
        var row = new JsonObject(); row.addProperty("attribute", m.attribute().getRegisteredName());
        row.addProperty("id", m.modifier().id().toString()); row.addProperty("amount", m.modifier().amount());
        row.addProperty("operation", m.modifier().operation().getSerializedName()); modifiers.add(row);
      }
      o.add("modifiers", modifiers);
      o.addProperty("buoyant", a.buoyant());
      o.addProperty("horizontal_power", a.knockbackModifiers().horizontalPower());
      o.addProperty("vertical_power", a.knockbackModifiers().verticalPower());
      var s = a.soundSettings();
      o.addProperty("hit_sound", s.hitSound().orElseThrow().value().location().toString()); o.addProperty("push_sound", s.pushSound().orElseThrow().value().location().toString());
      o.addProperty("push_threshold", s.pushSoundImpulseThreshold()); o.addProperty("push_cooldown", s.pushSoundCooldown());
      a.explosion().ifPresentOrElse(e -> {
        var row = new JsonObject(); row.addProperty("power", e.power()); row.addProperty("fire", e.causesFire()); row.addProperty("fuse", e.fuse());
        o.add("explosion", row);
      }, () -> o.add("explosion", JsonNull.INSTANCE));
      a.contactDamage().ifPresentOrElse(c -> {
        var row = new JsonObject(); row.addProperty("type", c.damageType().getRegisteredName());
        if (!(c.amount() instanceof net.minecraft.util.valueproviders.ConstantFloat constant)) throw new AssertionError("a drawn contact damage");
        row.addProperty("amount", constant.value());
        row.addProperty("attributed", c.attributeToSource()); o.add("contact", row);
      }, () -> o.add("contact", JsonNull.INSTANCE));
      locationEffects(o, a, level.registryAccess());
      out.add(o);
    }
    facts.add("archetypes", out);
    return facts;
  }

  // ---- cases ----

  /** A cube's move control as its class declares its fields (a sulfur cube's is a subclass). */
  static Field cubeControl(String name) throws Exception {
    return field(Class.forName("net.minecraft.world.entity.monster.cubemob.AbstractCubeMob$CubeMobMoveControl"), name);
  }

  record Block(int x, int y, int z, BlockState state) {}
  record Spawn(String type, Vec3 position, float yaw, long seed, Map<String, Object> data) {
    Spawn(String type, Vec3 position, float yaw, long seed) { this(type, position, yaw, seed, Map.of()); }
  }
  /** A player standing still, facing `yaw` and `pitch` (VMC-043b5: staring at an enderman). */
  record Stand(Vec3 position, String mode, String mainhand, String head, float yaw, float pitch) {
    Stand(Vec3 position, String mode, String mainhand) { this(position, mode, mainhand, null); }
    Stand(Vec3 position, String mode, String mainhand, String head) { this(position, mode, mainhand, head, 0, 0); }
  }
  /** An armour stand, which no scene ticks: `kind` invisible, marker, invulnerable or none (VMC-097j). */
  record Doll(Vec3 position, String kind) {}
  /** An item lying still, its pickup delay over; `ominous`: the ominous banner (VMC-044e3). */
  record Drop(Vec3 position, String item, int count, boolean ominous) {
    Drop(Vec3 position, String item, int count) { this(position, item, count, false); }
  }
  /** At tick `tick`, player `player` hits mob `mob` for `amount` (a player attack). */
  record Hit(int tick, int player, int mob, float amount) {}

  static String running(GoalSelector selector) {
    var out = new StringBuilder();
    for (WrappedGoal w : selector.getAvailableGoals()) if (w.isRunning()) out.append(out.length() > 0 ? "," : "").append(goalName(w.getGoal()));
    return out.toString();
  }

  /**
   * `ServerLevel.tickPassenger` over a vehicle's passengers (VMC-044e4): one
   * no longer on it gets off; the others `rideTick` (their tick, then seated
   * by the vehicle), then their own passengers.
   */
  static void tickPassengers(Probe level, Entity vehicle) {
    for (var p : vehicle.getPassengers()) {
      if (p.isRemoved() || p.getVehicle() != vehicle) { p.stopRiding(); continue; }
      level.current = p;
      p.setOldPosAndRot();
      p.tickCount++;
      p.rideTick();
      tickPassengers(level, p);
    }
  }

  static JsonArray cell(BlockPos p) { var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ()); return a; }

  static JsonObject run(Probe level, String name, List<Block> blocks, List<Spawn> spawns, List<Stand> stands, List<Hit> hits, int ticks) throws Exception {
    return run(level, name, blocks, spawns, stands, hits, List.of(), ticks);
  }

  // The brain's behaviours as `priority:activity` while they run.
  @SuppressWarnings("unchecked")
  static JsonArray behaviors(net.minecraft.world.entity.ai.Brain<?> brain) throws Exception {
    var out = new JsonArray();
    var byPriority = (Map<Integer, Map<net.minecraft.world.entity.schedule.Activity, Set<net.minecraft.world.entity.ai.behavior.BehaviorControl<?>>>>)
        field(net.minecraft.world.entity.ai.Brain.class, "availableBehaviorsByPriority").get(brain);
    for (var e : byPriority.entrySet())
      for (var a : e.getValue().entrySet())
        for (var b : a.getValue())
          if (b.getStatus() == net.minecraft.world.entity.ai.behavior.Behavior.Status.RUNNING) out.add(e.getKey() + ":" + a.getKey().getName());
    return out;
  }

  static JsonObject run(Probe level, String name, List<Block> blocks, List<Spawn> spawns, List<Stand> stands, List<Hit> hits, List<Drop> drops, int ticks) throws Exception {
    level.blocks.clear(); level.entities.clear(); level.fighters.clear(); level.sounds.clear(); level.time = 1000L; level.ids = 0;
    level.server.sequences = name.hashCode() & 0xffff;
    var levelRandom = net.minecraft.util.RandomSource.create(7L);
    unsafe.putObject(level, unsafe.objectFieldOffset(net.minecraft.world.level.Level.class.getDeclaredField("random")), levelRandom);
    for (var b : blocks) level.blocks.put(new BlockPos(b.x, b.y, b.z), b.state);
    var fighters = new ArrayList<Fighter>();
    int n = 0;
    for (var s : stands) {
      // A mode `survival:swimming` swims (`isSwimming`, VMC-043e).
      var f = new Fighter(level, ++n, net.minecraft.world.level.GameType.byName(s.mode.split(":")[0]));
      if (s.mode.endsWith(":swimming")) f.setSwimming(true);
      // One `survival:sprinting` scares an armadillo (VMC-043k1).
      if (s.mode.endsWith(":sprinting")) f.setSprinting(true);
      f.snapTo(s.position.x, s.position.y, s.position.z, s.yaw, s.pitch);
      // A player looks where its head faces (`getViewYRot`).
      f.setYHeadRot(s.yaw); f.yHeadRotO = s.yaw;
      if (s.mainhand != null) f.setItemSlot(EquipmentSlot.MAINHAND, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(s.mainhand))));
      if (s.head != null) f.setItemSlot(EquipmentSlot.HEAD, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(s.head))));
      level.stand(f, n - 1);
      var server = serverFighter(f);
      server.shield = s.mode.endsWith(":shield");
      fighters.add(f); level.fighters.add(server); level.entities.add(server);
    }
    var mobs = new ArrayList<net.minecraft.world.entity.Mob>();
    var seedField = field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
    var items = new ArrayList<net.minecraft.world.entity.item.ItemEntity>();
    for (var d : drops) {
      var stack = d.ominous
          ? net.minecraft.world.entity.raid.Raid.getOminousBannerInstance(level.registryAccess().lookupOrThrow(net.minecraft.core.registries.Registries.BANNER_PATTERN))
          : new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(d.item)), d.count);
      var item = new net.minecraft.world.entity.item.ItemEntity(level, d.position.x, d.position.y, d.position.z, stack, 0, 0, 0);
      item.setPickUpDelay(0);
      items.add(item); level.entities.add(item);
    }
    var gates = new JsonArray(); var sensorTimes = new JsonArray(); var starts = new ArrayList<JsonObject>();
    for (var s : spawns) {
      net.minecraft.world.entity.Mob m = mob(s.type, level);
      m.getRandom().setSeed(s.seed);
      seedBrain(m, s.seed, gates, sensorTimes);
      m.setSilent(false);
      // A weapon in hand, or a baby (VMC-043d), as the check sets them too.
      if (s.data.containsKey("mainhand"))
        m.setItemSlot(EquipmentSlot.MAINHAND, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse((String)s.data.get("mainhand")))));
      // Its weapon enchanted at level one (VMC-044d2: a multishot crossbow).
      if (s.data.containsKey("enchantment")) {
        var held = m.getMainHandItem();
        var holder = level.registryAccess().lookupOrThrow(net.minecraft.core.registries.Registries.ENCHANTMENT)
            .getOrThrow(net.minecraft.resources.ResourceKey.create(net.minecraft.core.registries.Registries.ENCHANTMENT,
                Identifier.parse((String)s.data.get("enchantment"))));
        held.enchant(holder, 1);
      }
      if (s.data.containsKey("feet"))
        m.setItemSlot(EquipmentSlot.FEET, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse((String)s.data.get("feet")))));
      // An effect it has, `name*ticks*amplifier` (VMC-110e).
      if (s.data.containsKey("effect")) {
        var parts = ((String)s.data.get("effect")).split("\\*");
        m.addEffect(new net.minecraft.world.effect.MobEffectInstance(BuiltInRegistries.MOB_EFFECT.get(Identifier.parse("minecraft:" + parts[0])).orElseThrow(),
            Integer.parseInt(parts[1]), Integer.parseInt(parts[2])));
      }
      if (Boolean.TRUE.equals(s.data.get("baby"))) m.setBaby(true);
      if (Boolean.TRUE.equals(s.data.get("no_ai"))) m.setNoAi(true);
      if (m instanceof net.minecraft.world.entity.monster.cubemob.AbstractCubeMob c && s.data.containsKey("size"))
        c.setSize((Integer)s.data.get("size"), true);
      if (m instanceof net.minecraft.world.entity.monster.Shulker sh && s.data.containsKey("attach_face")) {
        var attach = net.minecraft.world.entity.monster.Shulker.class.getDeclaredMethod("setAttachFace", Direction.class); attach.setAccessible(true);
        attach.invoke(sh, Direction.from3DDataValue((Integer)s.data.get("attach_face")));
      }
      if (m instanceof net.minecraft.world.entity.animal.turtle.Turtle t) {
        if (s.data.containsKey("turtle_home")) { var h = (int[])s.data.get("turtle_home"); t.setHomePos(new BlockPos(h[0], h[1], h[2])); }
        if (Boolean.TRUE.equals(s.data.get("has_egg"))) {
          var set = net.minecraft.world.entity.animal.turtle.Turtle.class.getDeclaredMethod("setHasEgg", boolean.class); set.setAccessible(true); set.invoke(t, true);
        }
      }
      if (m instanceof net.minecraft.world.entity.animal.dolphin.Dolphin d) {
        if (s.data.containsKey("air")) d.setAirSupply((Integer)s.data.get("air"));
        if (s.data.containsKey("moistness")) d.setMoisntessLevel((Integer)s.data.get("moistness"));
        if (Boolean.TRUE.equals(s.data.get("got_fish"))) d.setGotFish(true);
      }
      if (m instanceof net.minecraft.world.entity.animal.frog.Tadpole t) {
        var c = net.minecraft.world.entity.animal.frog.Tadpole.class;
        if (s.data.containsKey("age")) field(c, "age").setInt(t, (Integer)s.data.get("age"));
        if (Boolean.TRUE.equals(s.data.get("age_locked"))) {
          var lock = c.getDeclaredMethod("setAgeLocked", boolean.class); lock.setAccessible(true); lock.invoke(t, true);
        }
      }
      if (m instanceof net.minecraft.world.entity.animal.golem.CopperGolem g) {
        g.setWeatherState(net.minecraft.world.level.block.WeatheringCopper.WeatherState.values()[(Integer)s.data.getOrDefault("weather", 0)]);
        if (s.data.containsKey("next_weather")) field(g.getClass(), "nextWeatheringTick").setLong(g, (Integer)s.data.get("next_weather"));
        g.getBrain().setMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.TRANSPORT_ITEMS_COOLDOWN_TICKS, (Integer)s.data.getOrDefault("rest", 60));
      }
      if (m instanceof net.minecraft.world.entity.monster.PatrollingMonster p) {
        var c = net.minecraft.world.entity.monster.PatrollingMonster.class;
        if (s.data.containsKey("patrol_target")) { var h = (int[])s.data.get("patrol_target"); field(c, "patrolTarget").set(p, new BlockPos(h[0], h[1], h[2])); }
        if (Boolean.TRUE.equals(s.data.get("patrol_leader"))) field(c, "patrolLeader").setBoolean(p, true);
        if (Boolean.TRUE.equals(s.data.get("patrolling"))) field(c, "patrolling").setBoolean(p, true);
      }
      if (s.data.containsKey("name")) m.setCustomName(net.minecraft.network.chat.Component.literal((String)s.data.get("name")));
      if (s.data.containsKey("home")) {
        var h = (int[])s.data.get("home");
        m.setHomeTo(new BlockPos(h[0], h[1], h[2]), h[3]);
      }
      m.snapTo(s.position.x, s.position.y, s.position.z, s.yaw, 0);
      m.setYHeadRot(s.yaw); m.setYBodyRot(s.yaw);
      // A cube's move control starts facing its constructor's random yaw
      // (`Math.random`): the spawn yaw instead, as the check sets it.
      if (m instanceof net.minecraft.world.entity.monster.cubemob.AbstractCubeMob c)
        cubeControl("yRot").setFloat(c.getMoveControl(), s.yaw);
      // A flock goal's first wait, drawn as it was made, set to its least (VMC-043e).
      for (var w : ((GoalSelector)field(net.minecraft.world.entity.Mob.class, "goalSelector").get(m)).getAvailableGoals())
        if (w.getGoal() instanceof net.minecraft.world.entity.ai.goal.FollowFlockLeaderGoal g)
          field(net.minecraft.world.entity.ai.goal.FollowFlockLeaderGoal.class, "nextStartTick").setInt(g, 100);
      level.prepare(m, mobs.size());
      mobs.add(m); level.entities.add(m); starts.add(data(m));
    }
    var dolls = new JsonArray();
    for (var d : level.dolls) {
      var stand = new net.minecraft.world.entity.decoration.ArmorStand(level, d.position.x, d.position.y, d.position.z);
      if (d.kind.equals("invisible")) stand.setInvisible(true);
      if (d.kind.equals("invulnerable")) field(Entity.class, "permanentlyInvulnerable").setBoolean(stand, true);
      if (d.kind.equals("marker")) {
        var marker = net.minecraft.world.entity.decoration.ArmorStand.class.getDeclaredMethod("setMarker", boolean.class);
        marker.setAccessible(true); marker.invoke(stand, true);
      }
      level.entities.add(stand);
      var o = new JsonObject(); o.addProperty("id", stand.getId()); o.add("position", bits(d.position)); o.addProperty("kind", d.kind);
      dolls.add(o);
    }
    if (!level.griefing) level.rules.set(GameRules.MOB_GRIEFING, false, null);
    // A rider set on its vehicle (VMC-044e4: `vehicle`, the vehicle's index),
    // as a command's `ride` does: forced, without its game event.
    for (int i = 0; i < spawns.size(); i++)
      if (spawns.get(i).data.containsKey("vehicle"))
        mobs.get(i).startRiding(mobs.get((Integer)spawns.get(i).data.get("vehicle")), true, false);
    var goalSelector = field(net.minecraft.world.entity.Mob.class, "goalSelector");
    var targetSelector = field(net.minecraft.world.entity.Mob.class, "targetSelector");
    var moveControl = net.minecraft.world.entity.ai.control.MoveControl.class;
    var wanted = new Field[]{field(moveControl, "wantedX"), field(moveControl, "wantedY"), field(moveControl, "wantedZ"), field(moveControl, "speedModifier"), field(moveControl, "operation")};
    var ambient = field(net.minecraft.world.entity.Mob.class, "ambientSoundTime");
    var push = LivingEntity.class.getDeclaredMethod("pushEntities"); push.setAccessible(true);
    var noAction = field(LivingEntity.class, "noActionTime");
    var trace = new JsonArray();
    for (int t = 0; t < ticks; t++) {
      level.time++;
      level.before(t);
      // A player its hook moved pushes from there too.
      for (int i = 0; i < fighters.size(); i++)
        if (!fighters.get(i).position().equals(level.fighters.get(i).position())) fighters.get(i).setPos(level.fighters.get(i).position());
      level.before(t, mobs);
      for (var h : hits) if (h.tick == t) {
        level.current = mobs.get(h.mob);
        mobs.get(h.mob).hurtServer(level, level.damageSources().playerAttack(level.hitter(fighters.get(h.player), level.fighters.get(h.player))), h.amount);
        // An animal with a brain compares its attacker with the player it sees (VMC-043k1).
        if (brainAnimal(mobs.get(h.mob))) mobs.get(h.mob).setLastHurtByMob(level.fighters.get(h.player));
      }
      for (var m : mobs) {
        if (m.isRemoved()) continue;
        level.current = m;
        m.checkDespawn();
        // A passenger ticks right after its vehicle (`tickNonPassenger`).
        if (m.isPassenger()) continue;
        m.setOldPosAndRot();
        m.tickCount++;
        m.tick();
        tickPassengers(level, m);
      }
      level.current = null;
      // The players' own ticks come after the level's (their connections):
      // each pushes the mobs it touches.
      // (The fighter shell's own push reads the server's tick rate: push as the fighter.)
      for (var f : fighters) push.invoke(f);
      // Then each touches the cubes its box, a block wider and half a block
      // taller, meets (`Player.touch`, VMC-043d); a rider's its vehicle's too.
      for (var f : fighters) if (!f.isSpectator()) {
        var area = f.isPassenger() ? f.getBoundingBox().minmax(f.getVehicle().getBoundingBox()).inflate(1.0, 0.0, 1.0) : f.getBoundingBox().inflate(1.0, 0.5, 1.0);
        for (var m : mobs) if (m instanceof net.minecraft.world.entity.monster.cubemob.AbstractCubeMob
            && area.intersects(m.getBoundingBox())) m.playerTouch(f);
      }
      var row = new JsonArray();
      for (var m : mobs) {
        var r = new JsonObject();
        r.add("position", bits(m.position())); r.add("velocity", bits(m.getDeltaMovement()));
        r.addProperty("on_ground", m.onGround());
        r.addProperty("yaw", Float.floatToRawIntBits(m.getYRot()));
        r.addProperty("head", Float.floatToRawIntBits(m.getYHeadRot()));
        r.addProperty("body", Float.floatToRawIntBits(m.yBodyRot));
        r.addProperty("pitch", Float.floatToRawIntBits(m.getXRot()));
        r.addProperty("seed", ((java.util.concurrent.atomic.AtomicLong)seedField.get(m.getRandom())).get());
        r.addProperty("goals", running((GoalSelector)goalSelector.get(m)));
        r.addProperty("targets", running((GoalSelector)targetSelector.get(m)));
        var target = m.getTarget();
        // A player by its uuid, a mob by its id (as the check makes its uuid).
        r.addProperty("target", target == null ? null : target instanceof Player ? target.getUUID().getLeastSignificantBits() : (long)target.getId());
        r.addProperty("aggressive", m.isAggressive());
        r.addProperty("ambient", ambient.getInt(m));
        r.addProperty("level_seed", ((java.util.concurrent.atomic.AtomicLong)seedField.get(levelRandom)).get());
        if (brained(m)) {
          var brain = m.getBrain();
          r.add("behaviors", behaviors(brain));
          r.addProperty("activity", brain.getActiveNonCoreActivity().map(a -> a.getName()).orElse(null));
          var off = m.getOffhandItem();
          r.addProperty("offhand", off.isEmpty() ? null : BuiltInRegistries.ITEM.getKey(off.getItem()).toString());
          var memories = new JsonArray();
          for (var type : ((Map<net.minecraft.world.entity.ai.memory.MemoryModuleType<?>, ?>)field(net.minecraft.world.entity.ai.Brain.class, "memories").get(brain)).keySet())
            if (brain.hasMemoryValue(type)) memories.add(BuiltInRegistries.MEMORY_MODULE_TYPE.getKey(type).getPath());
          r.add("memories", memories);
          // The idle RunOnes' own randoms, as they shuffle (a start that ends the same tick shows here).
          var gateSeeds = new JsonArray();
          for (var random : gateRandoms(brain, brainAnimal(m))) gateSeeds.add(((java.util.concurrent.atomic.AtomicLong)seedField.get(random)).get());
          r.add("gate_seeds", gateSeeds);
          r.addProperty("admiring", brain.hasMemoryValue(net.minecraft.world.entity.ai.memory.MemoryModuleType.ADMIRING_ITEM)
              ? brain.getTimeUntilExpiry(net.minecraft.world.entity.ai.memory.MemoryModuleType.ADMIRING_ITEM) : -1L);
        }
        r.addProperty("no_action", noAction.getInt(m));
        r.add("data", data(m));
        r.addProperty("health", Float.floatToRawIntBits(m.getHealth()));
        var path = m.getNavigation().getPath();
        if (path == null || path.isDone()) r.add("path", JsonNull.INSTANCE);
        else {
          var p = new JsonArray(); var node = path.getNextNodePos();
          p.add(node.getX()); p.add(node.getY()); p.add(node.getZ()); p.add(bits(m.getNavigation().getPath() == null ? 0 : speed(m.getNavigation())));
          r.add("path", p);
        }
        var mc = m.getMoveControl();
        var w = new JsonArray(); for (int i = 0; i < 4; i++) w.add(bits(wanted[i].getDouble(mc))); w.add(wanted[4].get(mc).toString());
        r.add("move", w);
        var hitsOut = new JsonArray();
        for (var f : fighters) for (var h : f.hits) if (h.get("by").getAsInt() == m.getId()) hitsOut.add(h);
        r.add("hits", hitsOut);
        var sounds = new JsonArray(); level.sounds.getOrDefault(m, List.of()).forEach(sounds::add);
        r.add("sounds", sounds);
        level.record(m, r);
        row.add(r);
      }
      for (var f : fighters) f.hits.clear();
      level.sounds.clear();
      trace.add(row);
    }
    var out = new JsonObject(); out.addProperty("name", name);
    var bs = new JsonArray();
    for (var b : blocks) { var a=new JsonArray(); a.add(b.x); a.add(b.y); a.add(b.z); a.add(net.minecraft.world.level.block.Block.getId(b.state)); bs.add(a); }
    out.add("blocks", bs);
    var ms = new JsonArray();
    for (var s : spawns) {
      var o = new JsonObject(); o.addProperty("type", s.type); o.add("position", bits(s.position)); o.addProperty("yaw", Float.floatToRawIntBits(s.yaw));
      o.addProperty("seed", s.seed); o.addProperty("id", mobs.get(ms.size()).getId());
      if (s.data.containsKey("feet")) o.addProperty("feet", (String)s.data.get("feet"));
      if (s.data.containsKey("mainhand")) o.addProperty("mainhand", (String)s.data.get("mainhand"));
      if (s.data.containsKey("effect")) o.addProperty("effect", (String)s.data.get("effect"));
      if (s.data.containsKey("enchantment")) o.addProperty("enchantment", (String)s.data.get("enchantment"));
      if (Boolean.TRUE.equals(s.data.get("baby"))) o.addProperty("baby", true);
      if (Boolean.TRUE.equals(s.data.get("no_ai"))) o.addProperty("no_ai", true);
      if (s.data.containsKey("size")) o.addProperty("size", (Integer)s.data.get("size"));
      if (s.data.containsKey("name")) o.addProperty("name", (String)s.data.get("name"));
      if (s.data.containsKey("vehicle")) o.addProperty("vehicle", mobs.get((Integer)s.data.get("vehicle")).getId());
      o.add("start", starts.get(ms.size())); ms.add(o);
    }
    out.add("mobs", ms);
    var ps = new JsonArray();
    int i = 0;
    for (var s : stands) {
      var o = new JsonObject(); o.addProperty("uuid", ++i); o.addProperty("id", fighters.get(i - 1).getId()); o.add("position", bits(s.position)); o.addProperty("mode", s.mode.split(":")[0]); o.addProperty("swimming", s.mode.endsWith(":swimming"));
      if (s.mode.endsWith(":shield")) o.addProperty("shield", true);
      if (s.mode.endsWith(":sprinting")) o.addProperty("sprinting", true);
      o.addProperty("mainhand", s.mainhand); o.addProperty("head", s.head);
      if (s.yaw != 0 || s.pitch != 0) { o.addProperty("yaw", Float.floatToRawIntBits(s.yaw)); o.addProperty("pitch", Float.floatToRawIntBits(s.pitch)); }
      ps.add(o);
    }
    out.add("players", ps);
    var hs = new JsonArray();
    for (var h : hits) { var o = new JsonObject(); o.addProperty("tick", h.tick); o.addProperty("player", h.player); o.addProperty("mob", h.mob); o.addProperty("amount", Float.floatToRawIntBits(h.amount)); hs.add(o); }
    out.add("hurts", hs);
    var ds = new JsonArray();
    for (var d : drops) {
      var o = new JsonObject(); o.add("position", bits(d.position)); o.addProperty("item", d.item); o.addProperty("count", d.count);
      if (d.ominous) o.addProperty("ominous", true);
      ds.add(o);
    }
    out.add("items", ds);
    out.add("gates", gates);
    out.add("sensors", sensorTimes);
    out.add("ticks", trace);
    level.scene(out);
    if (!dolls.isEmpty()) { out.add("dolls", dolls); out.addProperty("mob_griefing", level.griefing); }
    return out;
  }

  static JsonElement at(BlockPos p) {
    if (p == null) return JsonNull.INSTANCE;
    var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ()); return a;
  }

  /** What a family's mob keeps of its own (VMC-043e), by type. */
  static JsonObject data(net.minecraft.world.entity.Mob m) throws Exception {
    var o = new JsonObject();
    // A raider's patrol (VMC-044d1).
    if (m instanceof net.minecraft.world.entity.monster.PatrollingMonster p) {
      var c = net.minecraft.world.entity.monster.PatrollingMonster.class;
      var target = (BlockPos)field(c, "patrolTarget").get(p);
      if (target == null) o.add("patrol_target", JsonNull.INSTANCE);
      else { var a = new JsonArray(); a.add(target.getX()); a.add(target.getY()); a.add(target.getZ()); o.add("patrol_target", a); }
      o.addProperty("patrol_leader", p.isPatrolLeader());
      o.addProperty("patrolling", field(c, "patrolling").getBoolean(p));
    }
    if (m instanceof net.minecraft.world.entity.monster.illager.Vindicator v)
      o.addProperty("johnny", field(net.minecraft.world.entity.monster.illager.Vindicator.class, "isJohnny").getBoolean(v));
    // A pillager's crossbow (VMC-044d2): charging, and what it has loaded.
    if (m instanceof net.minecraft.world.entity.monster.illager.Pillager pil) {
      o.addProperty("charging", pil.isChargingCrossbow());
      var loaded = pil.getMainHandItem().getOrDefault(net.minecraft.core.component.DataComponents.CHARGED_PROJECTILES,
          net.minecraft.world.item.component.ChargedProjectiles.EMPTY);
      o.addProperty("charged", loaded.itemCopies().toList().size());
    }
    if (m instanceof net.minecraft.world.entity.monster.Shulker sh) {
      o.addProperty("attach_face", sh.getAttachFace().get3DDataValue());
      o.addProperty("peek", (int)(byte)sh.getEntityData().get((net.minecraft.network.syncher.EntityDataAccessor<Byte>)
          field(net.minecraft.world.entity.monster.Shulker.class, "DATA_PEEK_ID").get(null)));
      o.addProperty("peek_amount", Float.floatToRawIntBits(field(net.minecraft.world.entity.monster.Shulker.class, "currentPeekAmount").getFloat(sh)));
      o.addProperty("armor", bits(sh.getAttributeValue(net.minecraft.world.entity.ai.attributes.Attributes.ARMOR)));
    }
    if (m instanceof net.minecraft.world.entity.monster.Endermite e) o.addProperty("life", field(net.minecraft.world.entity.monster.Endermite.class, "life").getInt(e));
    if (m instanceof net.minecraft.world.entity.animal.fish.AbstractFish f) {
      o.addProperty("from_bucket", f.fromBucket());
      o.addProperty("move_dist", Float.floatToRawIntBits(f.moveDist));
      o.addProperty("next_step", Float.floatToRawIntBits(field(Entity.class, "nextStep").getFloat(f)));
    }
    if (m instanceof net.minecraft.world.entity.animal.fish.AbstractSchoolingFish f) {
      var leader = (Entity)field(net.minecraft.world.entity.animal.fish.AbstractSchoolingFish.class, "leader").get(f);
      o.addProperty("leader", leader == null ? -1 : leader.getId());
      o.addProperty("school", field(net.minecraft.world.entity.animal.fish.AbstractSchoolingFish.class, "schoolSize").getInt(f));
    }
    if (m instanceof net.minecraft.world.entity.animal.golem.CopperGolem g) {
      o.addProperty("weather", g.getWeatherState().ordinal());
      o.addProperty("next_weather", field(g.getClass(), "nextWeatheringTick").getLong(g));
      o.addProperty("rest", g.getBrain().getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.TRANSPORT_ITEMS_COOLDOWN_TICKS).orElse(-1));
      // What it carries and where it has been (VMC-043m3).
      o.addProperty("state", g.getState().ordinal());
      var opened = (BlockPos)field(g.getClass(), "openedChestPos").get(g);
      o.add("opened", opened == null ? JsonNull.INSTANCE : cell(opened));
      o.addProperty("held", g.getMainHandItem().isEmpty() ? null : g.getMainHandItem().toString());
      for (var type : List.of(net.minecraft.world.entity.ai.memory.MemoryModuleType.VISITED_BLOCK_POSITIONS,
          net.minecraft.world.entity.ai.memory.MemoryModuleType.UNREACHABLE_TRANSPORT_BLOCK_POSITIONS)) {
        var places = new ArrayList<>(g.getBrain().getMemory(type).orElse(Set.of()).stream().map(p -> p.pos()).toList());
        Collections.sort(places);
        var a = new JsonArray(); for (var p : places) a.add(cell(p));
        o.add(BuiltInRegistries.MEMORY_MODULE_TYPE.getKey(type).getPath(), a);
      }
      o.add("chests", g.level() instanceof Probe p ? p.stock() : JsonNull.INSTANCE);
    }
    if (m instanceof net.minecraft.world.entity.animal.frog.Tadpole t) {
      o.addProperty("age", field(t.getClass(), "age").getInt(t)); o.addProperty("age_locked", t.isAgeLocked());
    }
    if (m instanceof net.minecraft.world.entity.animal.fish.Salmon f) o.addProperty("size", f.getVariant().ordinal());
    if (m instanceof net.minecraft.world.entity.animal.fish.Pufferfish f) {
      o.addProperty("puff", f.getPuffState());
      o.addProperty("inflate", field(net.minecraft.world.entity.animal.fish.Pufferfish.class, "inflateCounter").getInt(f));
      o.addProperty("deflate", field(net.minecraft.world.entity.animal.fish.Pufferfish.class, "deflateTimer").getInt(f));
    }
    if (m instanceof net.minecraft.world.entity.animal.fish.TropicalFish f) {
      var packed = net.minecraft.world.entity.animal.fish.TropicalFish.class.getDeclaredMethod("getPackedVariant"); packed.setAccessible(true);
      o.addProperty("variant", (int)packed.invoke(f));
    }
    if (m instanceof net.minecraft.world.entity.animal.squid.Squid q) {
      var c = net.minecraft.world.entity.animal.squid.Squid.class;
      o.addProperty("tentacle", Float.floatToRawIntBits(field(c, "tentacleMovement").getFloat(q)));
      o.addProperty("tentacle_speed", Float.floatToRawIntBits(field(c, "tentacleSpeed").getFloat(q)));
      o.addProperty("rotate_speed", Float.floatToRawIntBits(field(c, "rotateSpeed").getFloat(q)));
      o.addProperty("x_rot", Float.floatToRawIntBits(q.xBodyRot));
      o.addProperty("z_rot", Float.floatToRawIntBits(q.zBodyRot));
      o.add("movement", bits((Vec3)field(c, "movementVector").get(q)));
      o.addProperty("age", q.getAge());
    }
    if (m instanceof net.minecraft.world.entity.monster.cubemob.AbstractCubeMob c) {
      o.addProperty("size", c.getSize());
      o.addProperty("was_on_ground", field(net.minecraft.world.entity.monster.cubemob.AbstractCubeMob.class, "wasOnGround").getBoolean(c));
      var control = c.getMoveControl();
      o.addProperty("jump_delay", cubeControl("jumpDelay").getInt(control));
    }
    if (m instanceof net.minecraft.world.entity.monster.cubemob.SulfurCube c) {
      var k = net.minecraft.world.entity.monster.cubemob.SulfurCube.class;
      var body = c.getItemBySlot(EquipmentSlot.BODY);
      o.addProperty("block", body.isEmpty() ? null : BuiltInRegistries.ITEM.getKey(body.getItem()).toString());
      o.addProperty("age", c.getAge()); o.addProperty("forced_age", field(AgeableMob.class, "forcedAge").getInt(c));
      o.addProperty("pickup_timer", field(k, "pickupTimer").getInt(c)); o.addProperty("push_wait", field(k, "pushSoundCooldown").getInt(c));
      o.addProperty("fuse", c.getFuse()); o.addProperty("max_fuse", c.getEntityData().get((net.minecraft.network.syncher.EntityDataAccessor<Integer>)field(k, "MAX_FUSE").get(null)));
      o.addProperty("invulnerable", c.isPermanentlyInvulnerable()); o.addProperty("fall", bits(c.fallDistance));
    }
    if (m instanceof net.minecraft.world.entity.monster.hoglin.Hoglin h) o.addProperty("age", h.getAge());
    if (m instanceof net.minecraft.world.entity.monster.Strider s) o.addProperty("suffocating", s.isSuffocating());
    if (m instanceof net.minecraft.world.entity.animal.squid.GlowSquid g) o.addProperty("dark", g.getDarkTicksRemaining());
    if (m instanceof net.minecraft.world.entity.animal.dolphin.Dolphin d) {
      o.addProperty("age", d.getAge());
      o.addProperty("got_fish", d.gotFish()); o.addProperty("moistness", d.getMoistnessLevel());
      var treasure = (BlockPos)field(Dolphin.class,"treasurePos").get(d);
      if (treasure == null) o.add("treasure",JsonNull.INSTANCE);
      else { var at = new JsonArray(); at.add(treasure.getX()); at.add(treasure.getY()); at.add(treasure.getZ()); o.add("treasure",at); }
      o.addProperty("air", d.getAirSupply());
      var held = d.getItemBySlot(EquipmentSlot.MAINHAND);
      o.addProperty("mainhand", held.isEmpty() ? null : BuiltInRegistries.ITEM.getKey(held.getItem()).toString());
    }
    if (m instanceof net.minecraft.world.entity.animal.turtle.Turtle t) {
      var c = net.minecraft.world.entity.animal.turtle.Turtle.class;
      o.addProperty("has_egg", t.hasEgg()); o.addProperty("laying_egg", t.isLayingEgg());
      var home = t.getHomePos(); var h = new JsonArray(); h.add(home.getX()); h.add(home.getY()); h.add(home.getZ()); o.add("turtle_home", h);
      o.addProperty("going_home", field(c, "goingHome").getBoolean(t));
      var travel = (BlockPos)field(c, "travelPos").get(t);
      if (travel != null) { var a = new JsonArray(); a.add(travel.getX()); a.add(travel.getY()); a.add(travel.getZ()); o.add("travel", a); }
      o.addProperty("lay", field(c, "layEggCounter").getInt(t));
      o.addProperty("age", t.getAge()); o.addProperty("in_love", t.getInLoveTime());
    }
    if (m instanceof net.minecraft.world.entity.animal.axolotl.Axolotl a) {
      var brain = a.getBrain();
      o.addProperty("playing_dead", a.isPlayingDead()); o.addProperty("air", a.getAirSupply());
      o.addProperty("play_dead", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.PLAY_DEAD_TICKS).orElse(-1));
      o.addProperty("hunting_cooldown", brain.hasMemoryValue(net.minecraft.world.entity.ai.memory.MemoryModuleType.HAS_HUNTING_COOLDOWN)
          ? brain.getTimeUntilExpiry(net.minecraft.world.entity.ai.memory.MemoryModuleType.HAS_HUNTING_COOLDOWN) : -1L);
      var target = brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.ATTACK_TARGET);
      o.addProperty("attack_target", target.isPresent() ? (target.get() instanceof Player p ? p.getUUID().getLeastSignificantBits() : (long)target.get().getId()) : null);
    }
    if (m instanceof net.minecraft.world.entity.animal.armadillo.Armadillo a) {
      var danger = net.minecraft.world.entity.ai.memory.MemoryModuleType.DANGER_DETECTED_RECENTLY;
      o.addProperty("state", a.getState().ordinal());
      o.addProperty("scute_time", field(net.minecraft.world.entity.animal.armadillo.Armadillo.class, "scuteTime").getInt(a));
      o.addProperty("danger", a.getBrain().hasMemoryValue(danger) ? a.getBrain().getTimeUntilExpiry(danger) : -1L);
      o.addProperty("age", a.getAge()); o.addProperty("in_love", a.getInLoveTime());
    }
    if (m instanceof net.minecraft.world.entity.animal.goat.Goat g) {
      var brain = g.getBrain();
      o.addProperty("screaming", g.isScreamingGoat());
      o.addProperty("left_horn", g.hasLeftHorn()); o.addProperty("right_horn", g.hasRightHorn());
      o.addProperty("jump_cooldown", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.LONG_JUMP_COOLDOWN_TICKS).orElse(-1));
      o.addProperty("ram_cooldown", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.RAM_COOLDOWN_TICKS).orElse(-1));
      o.addProperty("mid_jump", brain.hasMemoryValue(net.minecraft.world.entity.ai.memory.MemoryModuleType.LONG_JUMP_MID_JUMP));
      o.add("ram_target", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.RAM_TARGET).map(v -> (JsonElement)bits(v)).orElse(JsonNull.INSTANCE));
      o.addProperty("pose", g.getPose().getSerializedName());
      o.addProperty("attack", bits(g.getAttributeBaseValue(net.minecraft.world.entity.ai.attributes.Attributes.ATTACK_DAMAGE)));
      o.addProperty("age", g.getAge()); o.addProperty("in_love", g.getInLoveTime());
    }
    if (m instanceof net.minecraft.world.entity.animal.frog.Frog f) {
      var brain = f.getBrain();
      o.addProperty("variant", f.getVariant().unwrapKey().orElseThrow().identifier().toString());
      o.addProperty("jump_cooldown", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.LONG_JUMP_COOLDOWN_TICKS).orElse(-1));
      o.addProperty("mid_jump", brain.hasMemoryValue(net.minecraft.world.entity.ai.memory.MemoryModuleType.LONG_JUMP_MID_JUMP));
      o.addProperty("wet", brain.hasMemoryValue(net.minecraft.world.entity.ai.memory.MemoryModuleType.IS_IN_WATER));
      o.addProperty("pregnant", brain.hasMemoryValue(net.minecraft.world.entity.ai.memory.MemoryModuleType.IS_PREGNANT));
      o.addProperty("eats", f.getTarget() == null ? -1 : f.getTarget().getId());
      var tongue = (OptionalInt)f.getEntityData().get((net.minecraft.network.syncher.EntityDataAccessor<?>)field(f.getClass(), "DATA_TONGUE_TARGET_ID").get(null));
      o.addProperty("tongue", tongue.orElse(-1));
      o.addProperty("unreachable", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.UNREACHABLE_TONGUE_TARGETS).map(List::size).orElse(0));
      o.addProperty("pose", f.getPose().getSerializedName());
      o.addProperty("age", f.getAge()); o.addProperty("in_love", f.getInLoveTime());
    }
    if (m instanceof net.minecraft.world.entity.monster.warden.Warden w) {
      o.addProperty("pose", w.getPose().getSerializedName());
      o.addProperty("anger", w.getClientAngerLevel());
      var suspects = new TreeMap<Long, Integer>();
      ((Map<Entity, Integer>)field(net.minecraft.world.entity.monster.warden.AngerManagement.class, "angerBySuspect").get(w.getAngerManagement()))
          .forEach((e, anger) -> suspects.put(e instanceof Player ? e.getUUID().getLeastSignificantBits() : (long)e.getId(), anger));
      var list = new JsonArray();
      suspects.forEach((id, anger) -> { var a = new JsonArray(); a.add(id); a.add(anger); list.add(a); });
      o.add("suspects", list);
      var ttl = new JsonObject();
      for (var type : List.of(net.minecraft.world.entity.ai.memory.MemoryModuleType.DIG_COOLDOWN, net.minecraft.world.entity.ai.memory.MemoryModuleType.SNIFF_COOLDOWN,
          net.minecraft.world.entity.ai.memory.MemoryModuleType.TOUCH_COOLDOWN, net.minecraft.world.entity.ai.memory.MemoryModuleType.VIBRATION_COOLDOWN,
          net.minecraft.world.entity.ai.memory.MemoryModuleType.SONIC_BOOM_COOLDOWN, net.minecraft.world.entity.ai.memory.MemoryModuleType.RECENT_PROJECTILE,
          net.minecraft.world.entity.ai.memory.MemoryModuleType.DISTURBANCE_LOCATION))
        if (w.getBrain().hasMemoryValue(type)) ttl.addProperty(BuiltInRegistries.MEMORY_MODULE_TYPE.getKey(type).getPath(), w.getBrain().getTimeUntilExpiry(type));
      o.add("cooldowns", ttl);
    }
    if (m instanceof net.minecraft.world.entity.animal.sniffer.Sniffer n) {
      var c = net.minecraft.world.entity.animal.sniffer.Sniffer.class;
      o.addProperty("state", n.getEntityData().get((net.minecraft.network.syncher.EntityDataAccessor<net.minecraft.world.entity.animal.sniffer.Sniffer.State>)
          field(c, "DATA_STATE").get(null)).ordinal());
      o.addProperty("seed_at", n.getEntityData().get((net.minecraft.network.syncher.EntityDataAccessor<Integer>)field(c, "DATA_DROP_SEED_AT_TICK").get(null)));
      var cooldown = net.minecraft.world.entity.ai.memory.MemoryModuleType.SNIFF_COOLDOWN;
      o.addProperty("cooldown", n.getBrain().hasMemoryValue(cooldown) ? n.getBrain().getTimeUntilExpiry(cooldown) : -1L);
      var dug = new JsonArray();
      for (var g : n.getBrain().getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.SNIFFER_EXPLORED_POSITIONS).orElse(List.of())) {
        var a = new JsonArray(); a.add(g.pos().getX()); a.add(g.pos().getY()); a.add(g.pos().getZ()); dug.add(a);
      }
      o.add("dug", dug);
      o.addProperty("age", n.getAge()); o.addProperty("in_love", n.getInLoveTime());
    }
    if (m instanceof net.minecraft.world.entity.monster.creaking.Creaking k) {
      o.addProperty("can_move", k.canMove()); o.addProperty("active", k.isActive()); o.addProperty("tearing_down", k.isTearingDown());
      o.addProperty("sway", field(k.getClass(), "invulnerabilityAnimationRemainingTicks").getInt(k));
      var heart = k.getHomePos();
      if (heart != null) { var a = new JsonArray(); a.add(heart.getX()); a.add(heart.getY()); a.add(heart.getZ()); o.add("heart", a); }
    }
    if (m instanceof net.minecraft.world.entity.monster.breeze.Breeze z) {
      var brain = z.getBrain();
      o.addProperty("pose", z.getPose().getSerializedName());
      var ttl = new JsonObject();
      for (var type : List.of(net.minecraft.world.entity.ai.memory.MemoryModuleType.BREEZE_JUMP_COOLDOWN, net.minecraft.world.entity.ai.memory.MemoryModuleType.BREEZE_JUMP_INHALING,
          net.minecraft.world.entity.ai.memory.MemoryModuleType.BREEZE_SHOOT, net.minecraft.world.entity.ai.memory.MemoryModuleType.BREEZE_SHOOT_CHARGING,
          net.minecraft.world.entity.ai.memory.MemoryModuleType.BREEZE_SHOOT_RECOVERING, net.minecraft.world.entity.ai.memory.MemoryModuleType.BREEZE_SHOOT_COOLDOWN))
        if (brain.hasMemoryValue(type)) ttl.addProperty(BuiltInRegistries.MEMORY_MODULE_TYPE.getKey(type).getPath(), brain.getTimeUntilExpiry(type));
      o.add("cooldowns", ttl);
      o.add("jump_target", at(brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.BREEZE_JUMP_TARGET).orElse(null)));
      o.addProperty("fights", brain.hasMemoryValue(net.minecraft.world.entity.ai.memory.MemoryModuleType.ATTACK_TARGET));
      o.addProperty("health", Float.floatToRawIntBits(z.getHealth()));
    }
    if (m instanceof net.minecraft.world.entity.animal.allay.Allay a) {
      var c = net.minecraft.world.entity.animal.allay.Allay.class;
      var brain = a.getBrain();
      o.addProperty("liked", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.LIKED_PLAYER).map(u -> u.getLeastSignificantBits()).orElse(null));
      o.add("note_block", at(brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.LIKED_NOTEBLOCK_POSITION).map(g -> g.pos()).orElse(null)));
      o.add("jukebox", at((BlockPos)field(c, "jukeboxPos").get(a)));
      o.addProperty("note_cooldown", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.LIKED_NOTEBLOCK_COOLDOWN_TICKS).orElse(-1));
      o.addProperty("pickup_cooldown", brain.getMemory(net.minecraft.world.entity.ai.memory.MemoryModuleType.ITEM_PICKUP_COOLDOWN_TICKS).orElse(-1));
      o.addProperty("dancing", a.isDancing()); o.addProperty("health", Float.floatToRawIntBits(a.getHealth()));
      o.addProperty("duplication", field(c, "duplicationCooldown").getLong(a));
      var carried = a.getInventory().getItem(0);
      if (carried.isEmpty()) o.add("carried", JsonNull.INSTANCE);
      else { var i = new JsonArray(); i.add(BuiltInRegistries.ITEM.getKey(carried.getItem()).toString()); i.add(carried.getCount()); o.add("carried", i); }
    }
    if (m instanceof net.minecraft.world.entity.animal.bee.Bee b) {
      var c = net.minecraft.world.entity.animal.bee.Bee.class;
      o.add("hive", at(b.getHivePos())); o.add("flower", at(b.getSavedFlowerPos()));
      o.addProperty("nectar", b.hasNectar()); o.addProperty("stung", b.hasStung());
      o.addProperty("rolling", ((byte)b.getEntityData().get((net.minecraft.network.syncher.EntityDataAccessor<Byte>)field(c, "DATA_FLAGS_ID").get(null)) & 2) != 0);
      o.addProperty("since_pollination", field(c, "ticksWithoutNectarSinceExitingHive").getInt(b));
      o.addProperty("stay_out", field(c, "stayOutOfHiveCountdown").getInt(b));
      o.addProperty("crops", field(c, "numCropsGrownSincePollination").getInt(b));
      o.addProperty("new_hive", field(c, "remainingCooldownBeforeLocatingNewHive").getInt(b));
      o.addProperty("new_flower", field(c, "remainingCooldownBeforeLocatingNewFlower").getInt(b));
      o.addProperty("since_sting", field(c, "timeSinceSting").getInt(b));
      o.addProperty("under_water", field(c, "underWaterTicks").getInt(b));
      o.addProperty("anger_end", b.getPersistentAngerEndTime());
      var angry = b.getPersistentAngerTarget();
      var at = angry == null ? null : b.level().getEntity(angry.getUUID());
      o.addProperty("angry_at", at == null ? null : at instanceof Player ? "player " + at.getUUID().getLeastSignificantBits() : "mob " + at.getId());
      var given = new JsonArray(); for (var p : b.getBlacklistedHives()) given.add(at(p)); o.add("given_up", given);
      o.addProperty("age", b.getAge()); o.addProperty("in_love", b.getInLoveTime());
    }
    if (m instanceof net.minecraft.world.entity.boss.wither.WitherBoss w) {
      var c = net.minecraft.world.entity.boss.wither.WitherBoss.class;
      o.addProperty("invul", w.getInvulnerableTicks());
      var heads = new JsonArray();
      for (int i = 0; i < 3; i++) {
        var e = w.level().getEntity(w.getAlternativeTarget(i));
        heads.add(e == null ? null : e instanceof Player ? "player " + e.getUUID().getLeastSignificantBits() : "mob " + e.getId());
      }
      o.add("heads", heads);
      var next = new JsonArray(); for (int n : (int[])field(c, "nextHeadUpdate").get(w)) next.add(n); o.add("next", next);
      var idle = new JsonArray(); for (int n : (int[])field(c, "idleHeadUpdates").get(w)) idle.add(n); o.add("idle", idle);
      o.addProperty("breaks_in", field(c, "destroyBlocksTick").getInt(w));
      o.addProperty("progress", Float.floatToRawIntBits(((net.minecraft.server.level.ServerBossEvent)field(c, "bossEvent").get(w)).getProgress()));
      o.addProperty("health", Float.floatToRawIntBits(w.getHealth()));
    }
    if (m instanceof net.minecraft.world.entity.ambient.Bat b) {
      o.addProperty("resting", b.isResting());
      var t = (BlockPos)field(net.minecraft.world.entity.ambient.Bat.class, "targetPosition").get(b);
      if (t != null) { var a = new JsonArray(); a.add(t.getX()); a.add(t.getY()); a.add(t.getZ()); o.add("target", a); }
    }
    if (m instanceof net.minecraft.world.entity.monster.Guardian g) {
      o.addProperty("moving", g.isMoving());
      o.addProperty("beam", (int)g.getEntityData().get((net.minecraft.network.syncher.EntityDataAccessor<Integer>)
          field(net.minecraft.world.entity.monster.Guardian.class, "DATA_ID_ATTACK_TARGET").get(null)));
      if (g.hasHome()) {
        var h = new JsonArray(); var c = g.getHomePosition();
        h.add(c.getX()); h.add(c.getY()); h.add(c.getZ()); h.add(g.getHomeRadius()); o.add("home", h);
      }
    }
    return o;
  }

  /**
   * A piglin's RunOnes' own randoms in the order its brain ticks them (by
   * priority, then activity): the retreat's look and walk (11, 12), the idle
   * look (15), the celebration's (15) and the idle walk (16).
   */
  @SuppressWarnings("unchecked")
  static List<net.minecraft.util.RandomSource> gateRandoms(net.minecraft.world.entity.ai.Brain<?> brain, boolean animal) throws Exception {
    var byPriority = (Map<?, ?>)field(net.minecraft.world.entity.ai.Brain.class, "availableBehaviorsByPriority").get(brain);
    var out = new ArrayList<net.minecraft.util.RandomSource>();
    // An animal with a brain (VMC-043k): every one of its RunOnes.
    if (animal) {
      for (var activities : byPriority.values()) for (var behaviors : ((Map<?, ?>)activities).entrySet())
        for (var b : (Set<?>)behaviors.getValue()) if (b instanceof net.minecraft.world.entity.ai.behavior.GateBehavior<?> gate) {
          // One in a fixed order (a frog's, swimming) draws nothing.
          if (field(net.minecraft.world.entity.ai.behavior.GateBehavior.class, "orderPolicy").get(gate).toString().equals("ORDERED")) continue;
          var list = field(net.minecraft.world.entity.ai.behavior.GateBehavior.class, "behaviors").get(gate);
          out.add((net.minecraft.util.RandomSource)field(net.minecraft.world.entity.ai.behavior.ShufflingList.class, "random").get(list));
        }
      return out;
    }
    var avoid = net.minecraft.world.entity.schedule.Activity.AVOID;
    var idle = net.minecraft.world.entity.schedule.Activity.IDLE;
    var celebrate = net.minecraft.world.entity.schedule.Activity.CELEBRATE;
    // An axolotl's one RunOne: tempted or following an adult (idle, 2); a
    // hoglin's two (VMC-043d); a piglin's five, by priority.
    var slots = byPriority.size() < 10 ? List.of(Map.entry(2, idle))
        : !((Map<?, ?>)byPriority.get(15)).containsKey(celebrate) ? List.of(Map.entry(11, avoid), Map.entry(17, idle))
        : List.of(Map.entry(11, avoid), Map.entry(12, avoid), Map.entry(15, idle), Map.entry(15, celebrate), Map.entry(16, idle));
    for (var slot : slots) {
      var gate = ((Set<?>)((Map<?, ?>)byPriority.get(slot.getKey())).get(slot.getValue())).iterator().next();
      var list = field(net.minecraft.world.entity.ai.behavior.GateBehavior.class, "behaviors").get(gate);
      out.add((net.minecraft.util.RandomSource)field(net.minecraft.world.entity.ai.behavior.ShufflingList.class, "random").get(list));
    }
    // A piglin's looks while it rides (VMC-046f2), third of them.
    if (slots.size() == 5) {
      var found = new ArrayList<Object>();
      for (var b : ((Map<?, Set<?>>)byPriority.get(12)).get(net.minecraft.world.entity.schedule.Activity.RIDE))
        VillageOracle.shuffling(b, found, Collections.newSetFromMap(new IdentityHashMap<>()), 0);
      out.add(2, (net.minecraft.util.RandomSource)field(net.minecraft.world.entity.ai.behavior.ShufflingList.class, "random").get(found.getFirst()));
    }
    return out;
  }

  /** Seeds the randoms of `m`'s brain, if it has one, from its own, and adds what it seeded them with. */
  static void seedBrain(net.minecraft.world.entity.Mob m, long seed, JsonArray gates, JsonArray sensorTimes) throws Exception {
    if (!brained(m)) { gates.add(JsonNull.INSTANCE); sensorTimes.add(JsonNull.INSTANCE); return; }
    // The idle RunOnes' own randoms (`ShufflingList`), seeded from the mob's.
    var g = new JsonArray();
    long k = 0;
    for (var random : gateRandoms(m.getBrain(), brainAnimal(m))) {
      random.setSeed(seed + 101 * ++k);
      g.add(seed + 101 * k);
    }
    gates.add(g);
    var times = new JsonArray();
    // Their first scans as vanilla delays them (`randomlyDelayStart`), from a
    // seeded random rather than the mob's unseeded first one: every run the same.
    var delays = net.minecraft.util.RandomSource.create(seed * 31 + 7);
    var timeToTick = field(net.minecraft.world.entity.ai.sensing.Sensor.class, "timeToTick");
    var scanRate = field(net.minecraft.world.entity.ai.sensing.Sensor.class, "scanRate");
    var sensorsField = field(net.minecraft.world.entity.ai.Brain.class, "sensors");
    for (var sensor : ((Map<?, ?>)sensorsField.get(m.getBrain())).values()) {
      timeToTick.setLong(sensor, delays.nextInt(scanRate.getInt(sensor)));
      times.add(timeToTick.getLong(sensor));
    }
    sensorTimes.add(times);
  }

  // The mobs with a brain the oracle seeds and reports: piglins, axolotls, hoglins, VMC-043k's animals.
  static boolean brained(net.minecraft.world.entity.Mob m) {
    return m instanceof Piglin || m instanceof net.minecraft.world.entity.animal.axolotl.Axolotl
        || m instanceof net.minecraft.world.entity.monster.hoglin.Hoglin || brainAnimal(m);
  }

  /** VMC-043k's animals with brains, the warden (VMC-045c), sniffers and allays (VMC-043l), creakings and breezes (VMC-043m),
   * camels, nautiluses and happy ghasts (VMC-046d). */
  static boolean brainAnimal(net.minecraft.world.entity.Mob m) {
    return m instanceof net.minecraft.world.entity.animal.armadillo.Armadillo
        || m instanceof net.minecraft.world.entity.animal.goat.Goat
        || m instanceof net.minecraft.world.entity.animal.frog.Frog
        || m instanceof net.minecraft.world.entity.animal.frog.Tadpole
        || m instanceof net.minecraft.world.entity.animal.golem.CopperGolem
        || m instanceof net.minecraft.world.entity.monster.warden.Warden
        || m instanceof net.minecraft.world.entity.animal.sniffer.Sniffer
        || m instanceof net.minecraft.world.entity.animal.allay.Allay
        || m instanceof net.minecraft.world.entity.monster.creaking.Creaking
        || m instanceof net.minecraft.world.entity.monster.breeze.Breeze
        || m instanceof net.minecraft.world.entity.animal.camel.Camel
        || m instanceof net.minecraft.world.entity.animal.nautilus.AbstractNautilus
        || m instanceof net.minecraft.world.entity.animal.happyghast.HappyGhast
        // VMC-043n1.
        || m instanceof net.minecraft.world.entity.monster.piglin.PiglinBrute
        || m instanceof net.minecraft.world.entity.monster.Zoglin;
  }

  static double speed(PathNavigation nav) throws Exception {
    return field(PathNavigation.class, "speedModifier").getDouble(nav);
  }

  static List<Block> floor(int y, int radius, BlockState state) {
    var out = new ArrayList<Block>();
    for (int x = -radius; x <= radius; x++) for (int z = -radius; z <= radius; z++) out.add(new Block(x, y, z, state));
    return out;
  }

  static JsonObject cases(Probe level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var grass = Blocks.GRASS_BLOCK.defaultBlockState();
    var cases = new JsonArray();
    // A zombie targets a survival player, chases it in a straight line and hits it.
    cases.add(run(level, "zombie_chase", floor(63, 12, stone), List.of(new Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 41L)),
      List.of(new Stand(new Vec3(7.5, 64, 2.5), "survival", null)), List.of(), 240));
    // Behind a wall it cannot see the player: it wanders and looks around.
    var wall = new ArrayList<>(floor(63, 12, stone));
    for (int y = 64; y < 68; y++) for (int z = -12; z <= 12; z++) wall.add(new Block(4, y, z, stone));
    cases.add(run(level, "zombie_wall", wall, List.of(new Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 90, 7L)),
      List.of(new Stand(new Vec3(8.5, 64, .5), "survival", null)), List.of(), 400));
    // A creative player is looked at, never targeted.
    cases.add(run(level, "zombie_creative", floor(63, 12, stone), List.of(new Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 180, 3L)),
      List.of(new Stand(new Vec3(3.5, 64, .5), "creative", null)), List.of(), 400));
    // Hit by the player, a zombie targets it and alerts the other.
    cases.add(run(level, "zombie_alert", floor(63, 12, stone), List.of(new Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 11L),
      new Spawn("minecraft:zombie", new Vec3(-3.5, 64, 4.5), 45, 12L)),
      List.of(new Stand(new Vec3(1.5, 64, -9.5), "survival", null)), List.of(new Hit(3, 0, 0, 1.0F)), 120));
    // A pig wanders over grass and looks at the player now and then.
    cases.add(run(level, "pig_wander", floor(63, 12, grass), List.of(new Spawn("minecraft:pig", new Vec3(.5, 64, .5), 0, 5L)),
      List.of(new Stand(new Vec3(4.5, 64, 4.5), "creative", null)), List.of(), 600));
    // Hit, it panics.
    cases.add(run(level, "pig_panic", floor(63, 12, grass), List.of(new Spawn("minecraft:pig", new Vec3(.5, 64, .5), 0, 9L)),
      List.of(new Stand(new Vec3(1.5, 64, 1.5), "survival", null)), List.of(new Hit(20, 0, 0, 1.0F)), 200));
    // A player holding a carrot tempts it; it stops close by.
    cases.add(run(level, "pig_tempt", floor(63, 12, grass), List.of(new Spawn("minecraft:pig", new Vec3(.5, 64, .5), 0, 13L)),
      List.of(new Stand(new Vec3(6.5, 64, -3.5), "survival", "minecraft:carrot")), List.of(), 200));
    // A piglin idles over stone; one walks to a gold ingot, picks it up and
    // admires it. (A piglin's player sensor reads server players, which the
    // probe cannot make.)
    cases.add(run(level, "piglin_idle", floor(63, 12, stone), List.of(new Spawn("minecraft:piglin", new Vec3(.5, 64, .5), 0, 17L)),
      List.of(), List.of(), List.of(), 400));
    cases.add(run(level, "piglin_admire", floor(63, 12, stone), List.of(new Spawn("minecraft:piglin", new Vec3(.5, 64, .5), 0, 23L)),
      List.of(), List.of(), List.of(new Drop(new Vec3(4.5, 64, 2.5), "minecraft:gold_ingot", 1)), 300));
    // VMC-043e: an endermite chases and bites a player; hit, one alerts the
    // other; one in a powder snow pit climbs out and walks on the snow.
    cases.add(run(level, "endermite_chase", floor(63, 12, stone), List.of(new Spawn("minecraft:endermite", new Vec3(.5, 64, .5), 0, 31L)),
      List.of(new Stand(new Vec3(5.5, 64, 3.5), "survival", null)), List.of(), 200));
    cases.add(run(level, "endermite_alert", floor(63, 20, stone), List.of(new Spawn("minecraft:endermite", new Vec3(.5, 64, .5), 0, 37L),
      new Spawn("minecraft:endermite", new Vec3(-2.5, 64, 3.5), 90, 38L)),
      List.of(new Stand(new Vec3(3.5, 64, -18.5), "survival", null)), List.of(new Hit(5, 0, 0, 1.0F)), 160));
    var snow = Blocks.POWDER_SNOW.defaultBlockState();
    var pit = scene(floor(61, 12, stone), box(-12, 62, -12, 12, 63, 12, snow));
    cases.add(run(level, "endermite_powder_snow", pit, List.of(new Spawn("minecraft:endermite", new Vec3(.5, 62, .5), 0, 43L)),
      List.of(), List.of(), 300));
    // VMC-043e: a shulker on the floor peeks and looks at a creative
    // player; one opens and shoots at a survival player; one on a wall;
    // one with nothing to hold teleports; one hurt below half may teleport.
    cases.add(run(level, "shulker_peek", floor(63, 12, stone), List.of(new Spawn("minecraft:shulker", new Vec3(.5, 64, .5), 0, 51L)),
      List.of(new Stand(new Vec3(4.5, 64, 2.5), "creative", null)), List.of(), 600));
    cases.add(run(level, "shulker_attack", floor(63, 12, stone), List.of(new Spawn("minecraft:shulker", new Vec3(.5, 64, .5), 0, 53L)),
      List.of(new Stand(new Vec3(6.5, 64, 3.5), "survival", null)), List.of(), 300));
    var wallScene = scene(floor(63, 12, stone), box(-3, 64, -1, 3, 67, -1, stone));
    cases.add(run(level, "shulker_wall", wallScene, List.of(new Spawn("minecraft:shulker", new Vec3(.5, 65, .5), 0, 57L, Map.of("attach_face", 2))),
      List.of(new Stand(new Vec3(4.5, 64, 5.5), "survival", null)), List.of(), 300));
    cases.add(run(level, "shulker_float", floor(63, 12, stone), List.of(new Spawn("minecraft:shulker", new Vec3(.5, 70, .5), 0, 59L)),
      List.of(new Stand(new Vec3(9.5, 64, 9.5), "creative", null)), List.of(), 100));
    var beats = new ArrayList<Hit>();
    for (int t = 5; t < 160; t += 15) beats.add(new Hit(t, 0, 0, 2.5F));
    cases.add(run(level, "shulker_hurt", floor(63, 12, stone), List.of(new Spawn("minecraft:shulker", new Vec3(.5, 64, .5), 0, 61L)),
      List.of(new Stand(new Vec3(2.5, 64, .5), "survival", null)), beats, 220));
    // VMC-043e: fish and squid in a pool; a cod swims alone, four school,
    // a salmon flees a player, a pufferfish puffs at one, tropical fish
    // school; a cod flops and drowns on land; squid swim, flee and ink when
    // hit, a glow squid darkens, a squid on land falls.
    var water = Blocks.WATER.defaultBlockState();
    var pool = scene(box(-9, 56, -9, 9, 64, 9, stone), box(-8, 57, -8, 8, 63, 8, water));
    cases.add(run(level, "cod_swim", pool, List.of(new Spawn("minecraft:cod", new Vec3(.5, 60, .5), 0, 71L)),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 300));
    cases.add(run(level, "cod_school", pool, List.of(new Spawn("minecraft:cod", new Vec3(.5, 60, .5), 0, 72L),
      new Spawn("minecraft:cod", new Vec3(2.5, 59, 1.5), 90, 73L), new Spawn("minecraft:cod", new Vec3(-1.5, 61, -2.5), 180, 74L),
      new Spawn("minecraft:cod", new Vec3(3.5, 60, -3.5), 270, 75L)),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 500));
    cases.add(run(level, "salmon_flee", pool, List.of(new Spawn("minecraft:salmon", new Vec3(1.5, 60, .5), 0, 76L)),
      List.of(new Stand(new Vec3(5.5, 64, .5), "survival", null)), List.of(), 300));
    cases.add(run(level, "cod_flop", floor(63, 12, stone), List.of(new Spawn("minecraft:cod", new Vec3(.5, 64, .5), 0, 77L)),
      List.of(new Stand(new Vec3(9.5, 64, 9.5), "creative", null)), List.of(), 345));
    cases.add(run(level, "pufferfish_puff", pool, List.of(new Spawn("minecraft:pufferfish", new Vec3(.5, 60, .5), 0, 78L)),
      List.of(new Stand(new Vec3(1.5, 61, .5), "survival", null)), List.of(), 200));
    cases.add(run(level, "tropical_school", pool, List.of(new Spawn("minecraft:tropical_fish", new Vec3(.5, 60, .5), 0, 79L),
      new Spawn("minecraft:tropical_fish", new Vec3(-2.5, 59, 1.5), 45, 80L), new Spawn("minecraft:tropical_fish", new Vec3(1.5, 61, -3.5), 135, 81L)),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 450));
    cases.add(run(level, "squid_swim", pool, List.of(new Spawn("minecraft:squid", new Vec3(.5, 60, .5), 0, 82L)),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 400));
    cases.add(run(level, "squid_baby", pool, List.of(new Spawn("minecraft:squid", new Vec3(.5, 60, .5), 0, 182L, Map.of("baby", true))),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 200));
    cases.add(run(level, "squid_baby_no_ai", pool, List.of(new Spawn("minecraft:squid", new Vec3(.5, 60, .5), 0, 184L, Map.of("baby", true, "no_ai", true))),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 100));
    cases.add(run(level, "squid_flee", pool, List.of(new Spawn("minecraft:squid", new Vec3(.5, 60, .5), 0, 83L)),
      List.of(new Stand(new Vec3(3.5, 61, .5), "survival", null)), List.of(new Hit(10, 0, 0, 1.0F)), 200));
    cases.add(run(level, "glow_squid_hurt", pool, List.of(new Spawn("minecraft:glow_squid", new Vec3(.5, 60, .5), 0, 84L)),
      List.of(new Stand(new Vec3(3.5, 61, .5), "survival", null)), List.of(new Hit(20, 0, 0, 1.0F)), 200));
    cases.add(run(level, "squid_land", floor(63, 12, stone), List.of(new Spawn("minecraft:squid", new Vec3(.5, 66, .5), 0, 85L)),
      List.of(new Stand(new Vec3(9.5, 64, 9.5), "creative", null)), List.of(), 100));
    // VMC-043e: guardians. One swims about, one beams a player in the
    // pool, one still when hit pricks its attacker with thorns, one on land
    // flops; an elder beams harder and sooner; one outside its home swims
    // back.
    cases.add(run(level, "guardian_swim", pool, List.of(new Spawn("minecraft:guardian", new Vec3(.5, 60, .5), 0, 91L)),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 400));
    cases.add(run(level, "guardian_beam", pool, List.of(new Spawn("minecraft:guardian", new Vec3(.5, 60, .5), 0, 92L)),
      List.of(new Stand(new Vec3(6.5, 58, .5), "survival", null)), List.of(), 300));
    cases.add(run(level, "guardian_thorns", pool, List.of(new Spawn("minecraft:guardian", new Vec3(.5, 60, .5), 0, 93L)),
      List.of(new Stand(new Vec3(2.5, 60, .5), "survival", null)), List.of(new Hit(10, 0, 0, 1.0F), new Hit(70, 0, 0, 1.0F)), 140));
    cases.add(run(level, "guardian_land", floor(63, 12, stone), List.of(new Spawn("minecraft:guardian", new Vec3(.5, 64, .5), 0, 94L)),
      List.of(new Stand(new Vec3(9.5, 64, 9.5), "creative", null)), List.of(), 120));
    cases.add(run(level, "elder_guardian_beam", pool, List.of(new Spawn("minecraft:elder_guardian", new Vec3(.5, 60, .5), 0, 95L)),
      List.of(new Stand(new Vec3(-6.5, 58, .5), "survival", null)), List.of(), 300));
    cases.add(run(level, "elder_guardian_home", pool, List.of(new Spawn("minecraft:elder_guardian", new Vec3(6.5, 60, 6.5), 0, 96L,
      Map.of("home", new int[] {-5, 59, -5, 4}))), List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 400));
    // VMC-043e: bats. One rests under a cave's roof, one wakes for a player
    // close by and flies about the cave, one in the open flies off, one
    // wakes when hit.
    var walls = scene(box(-12, 64, -12, 12, 72, -12, stone), box(-12, 64, 12, 12, 72, 12, stone),
      box(-12, 64, -11, -12, 72, 11, stone), box(12, 64, -11, 12, 72, 11, stone));
    var cave = scene(floor(63, 12, stone), box(-12, 70, -12, 12, 70, 12, stone), walls);
    cases.add(run(level, "bat_rest", cave, List.of(new Spawn("minecraft:bat", new Vec3(.5, 69.1, .5), 0, 101L)),
      List.of(new Stand(new Vec3(9.5, 64, 9.5), "creative", null)), List.of(), 400));
    // Without a mind it is held under the block above all the same (VMC-097d).
    cases.add(run(level, "bat_still", cave, List.of(new Spawn("minecraft:bat", new Vec3(.5, 69, .5), 0, 105L, Map.of("no_ai", true))),
      List.of(), List.of(), 20));
    cases.add(run(level, "bat_wake", cave, List.of(new Spawn("minecraft:bat", new Vec3(.5, 69.1, .5), 0, 102L)),
      List.of(new Stand(new Vec3(1.5, 67, .5), "creative", null)), List.of(), 400));
    cases.add(run(level, "bat_fly", scene(floor(63, 12, stone), walls), List.of(new Spawn("minecraft:bat", new Vec3(.5, 66, .5), 0, 103L)),
      List.of(new Stand(new Vec3(9.5, 64, 9.5), "creative", null)), List.of(), 300));
    cases.add(run(level, "bat_hurt", cave, List.of(new Spawn("minecraft:bat", new Vec3(.5, 69.1, .5), 0, 104L)),
      List.of(new Stand(new Vec3(9.5, 64, 9.5), "survival", null)), List.of(new Hit(20, 0, 0, 1.0F)), 200));
    // VMC-043e: dolphins. One swims and leaps about the pool, one low on
    // air swims up for it, one on land dries and flops, one hit bites back,
    // one swims along with a swimming player and graces it.
    cases.add(run(level, "dolphin_swim", pool, List.of(new Spawn("minecraft:dolphin", new Vec3(.5, 60, .5), 0, 111L)),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 400));
    cases.add(run(level, "dolphin_breath", pool, List.of(new Spawn("minecraft:dolphin", new Vec3(.5, 58, .5), 0, 112L, Map.of("air", 150))),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 200));
    var breathRoof = new ArrayList<>(pool);
    for (int x=-2;x<=2;x++) for (int z=-2;z<=2;z++) breathRoof.add(new Block(x,59,z,stone));
    cases.add(run(level, "dolphin_breath_roof", breathRoof, List.of(new Spawn("minecraft:dolphin", new Vec3(.5,58,.5),0,185L,Map.of("air",150))),
      List.of(new Stand(new Vec3(12.5,65,.5),"creative",null)),List.of(),200));
    cases.add(run(level, "dolphin_baby", pool, List.of(new Spawn("minecraft:dolphin", new Vec3(.5, 60, .5), 0, 181L, Map.of("baby", true))),
      List.of(new Stand(new Vec3(4.5, 60, .5), "survival:swimming", null)), List.of(new Hit(10, 0, 0, 1.0F)), 200));
    cases.add(run(level, "dolphin_baby_no_ai", pool, List.of(new Spawn("minecraft:dolphin", new Vec3(.5, 60, .5), 0, 183L, Map.of("baby", true, "no_ai", true, "air", 150))),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 100));
    cases.add(run(level, "dolphin_land", floor(63, 12, stone), List.of(new Spawn("minecraft:dolphin", new Vec3(.5, 64, .5), 0, 113L, Map.of("moistness", 40))),
      List.of(new Stand(new Vec3(9.5, 64, 9.5), "creative", null)), List.of(), 120));
    cases.add(run(level, "dolphin_bite", pool, List.of(new Spawn("minecraft:dolphin", new Vec3(.5, 60, .5), 0, 114L)),
      List.of(new Stand(new Vec3(4.5, 60, .5), "survival", null)), List.of(new Hit(10, 0, 0, 1.0F)), 200));
    cases.add(run(level, "dolphin_with_player", pool, List.of(new Spawn("minecraft:dolphin", new Vec3(.5, 60, .5), 0, 115L)),
      List.of(new Stand(new Vec3(5.5, 60, .5), "survival:swimming", null)), List.of(), 200));
    // VMC-043e: turtles on a beach by the sea. One wanders the sand and takes
    // to the water, one swims off on its travels, one hit runs for the water,
    // one carrying an egg goes home and lays it.
    var sand = Blocks.SAND.defaultBlockState();
    var beach = scene(floor(62, 12, sand), box(-12, 55, -12, 12, 55, 12, stone), box(-12, 56, -12, -2, 62, 12, water));
    cases.add(run(level, "turtle_beach", beach, List.of(new Spawn("minecraft:turtle", new Vec3(6.5, 63, .5), 0, 121L, Map.of("turtle_home", new int[] {6, 63, 0}))),
      List.of(new Stand(new Vec3(11.5, 63, 11.5), "creative", null)), List.of(), 400));
    cases.add(run(level, "turtle_swim", beach, List.of(new Spawn("minecraft:turtle", new Vec3(-6.5, 59, .5), 0, 122L, Map.of("turtle_home", new int[] {6, 63, 0}))),
      List.of(new Stand(new Vec3(11.5, 63, 11.5), "creative", null)), List.of(), 300));
    cases.add(run(level, "turtle_panic", beach, List.of(new Spawn("minecraft:turtle", new Vec3(2.5, 63, .5), 0, 123L, Map.of("turtle_home", new int[] {2, 63, 0}))),
      List.of(new Stand(new Vec3(5.5, 63, .5), "survival", null)), List.of(new Hit(10, 0, 0, 1.0F)), 150));
    cases.add(run(level, "turtle_lay", beach, List.of(new Spawn("minecraft:turtle", new Vec3(4.5, 63, 2.5), 0, 124L,
      Map.of("turtle_home", new int[] {6, 63, 0}, "has_egg", true))), List.of(new Stand(new Vec3(11.5, 63, 11.5), "creative", null)), List.of(), 400));
    // VMC-043e: axolotls. One swims about the pool, one hunts a cod, one hit
    // now and then plays dead, one on land heads for the water.
    cases.add(run(level, "axolotl_swim", pool, List.of(new Spawn("minecraft:axolotl", new Vec3(.5, 60, .5), 0, 131L)),
      List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 400));
    cases.add(run(level, "axolotl_hunt", pool, List.of(new Spawn("minecraft:axolotl", new Vec3(.5, 60, .5), 0, 132L),
      new Spawn("minecraft:cod", new Vec3(4.5, 60, 2.5), 0, 133L)), List.of(new Stand(new Vec3(12.5, 65, .5), "creative", null)), List.of(), 300));
    cases.add(run(level, "axolotl_play_dead", pool, List.of(new Spawn("minecraft:axolotl", new Vec3(.5, 60, .5), 0, 134L)),
      List.of(new Stand(new Vec3(3.5, 60, .5), "survival", null)),
      List.of(new Hit(10, 0, 0, 3.0F), new Hit(40, 0, 0, 3.0F), new Hit(70, 0, 0, 3.0F), new Hit(100, 0, 0, 3.0F)), 300));
    // VMC-085: one played dead in a two-deep pool, where it bobs to the top.
    var shallow = scene(box(-4, 59, -4, 4, 61, 4, stone), box(-3, 60, -3, 3, 61, 3, water));
    cases.add(run(level, "axolotl_play_dead_shallow", shallow, List.of(new Spawn("minecraft:axolotl", new Vec3(.5, 60, .5), 0, 136L)),
      List.of(new Stand(new Vec3(4.5, 62, .5), "survival", null)),
      List.of(new Hit(10, 0, 0, 3.0F), new Hit(40, 0, 0, 3.0F), new Hit(70, 0, 0, 3.0F), new Hit(100, 0, 0, 3.0F)), 400));
    cases.add(run(level, "axolotl_land", scene(floor(63, 12, stone), box(-12, 59, -12, -6, 59, 12, stone), box(-12, 60, -12, -6, 63, 12, water)),
      List.of(new Spawn("minecraft:axolotl", new Vec3(4.5, 64, .5), 0, 135L)), List.of(new Stand(new Vec3(11.5, 64, 11.5), "creative", null)), List.of(), 300));
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1); out.add("cases", cases);
    return out;
  }

  // ---- paths (VMC-041b) ----

  static List<Block> box(int x0, int y0, int z0, int x1, int y1, int z1, BlockState state) {
    var out = new ArrayList<Block>();
    for (int x = x0; x <= x1; x++) for (int y = y0; y <= y1; y++) for (int z = z0; z <= z1; z++) out.add(new Block(x, y, z, state));
    return out;
  }

  @SafeVarargs
  static List<Block> scene(List<Block>... parts) {
    var at = new LinkedHashMap<BlockPos, Block>();
    for (var part : parts) for (var b : part) at.put(new BlockPos(b.x, b.y, b.z), b);
    return new ArrayList<>(at.values());
  }

  /**
   * One search as `PathNavigation.createPath(targets, 8, false, reach)` runs
   * it (or with `evaluator` in place of the navigation's): the mob as the
   * evaluator reads it, the limits and region, and the path.
   */
  static JsonObject search(Probe level, String name, List<Block> blocks, String type, Vec3 at, boolean ground,
      BlockPos target, int reach, String kind, net.minecraft.world.level.pathfinder.NodeEvaluator evaluator, long seed) throws Exception {
    level.blocks.clear(); level.entities.clear();
    for (var b : blocks) level.blocks.put(new BlockPos(b.x, b.y, b.z), b.state);
    var entityType = BuiltInRegistries.ENTITY_TYPE.getValue(Identifier.parse(type));
    var m = (net.minecraft.world.entity.Mob)entityType.create(level, EntitySpawnReason.COMMAND);
    m.snapTo(at.x, at.y, at.z, 0, 0);
    m.setOnGround(ground);
    var fluid = Entity.class.getDeclaredMethod("updateFluidInteraction"); fluid.setAccessible(true);
    fluid.invoke(m);
    m.getRandom().setSeed(seed);
    var nav = m.getNavigation();
    var own = (net.minecraft.world.level.pathfinder.NodeEvaluator)field(PathNavigation.class, "nodeEvaluator").get(nav);
    var finder = (PathFinder)field(PathNavigation.class, "pathFinder").get(nav);
    int maxVisited = field(PathFinder.class, "maxVisitedNodes").getInt(finder);
    var lengthMethod = PathNavigation.class.getDeclaredMethod("getMaxPathLength"); lengthMethod.setAccessible(true);
    float length = (float)lengthMethod.invoke(nav);
    var mob = new JsonObject();
    mob.addProperty("type", type); mob.add("position", bits(m.position()));
    mob.addProperty("width", Float.floatToRawIntBits(m.getBbWidth())); mob.addProperty("height", Float.floatToRawIntBits(m.getBbHeight()));
    mob.addProperty("on_ground", m.onGround()); mob.addProperty("in_water", m.isInWater());
    mob.addProperty("step", Float.floatToRawIntBits(m.maxUpStep())); mob.addProperty("max_fall", m.getMaxFallDistance());
    var malus = new JsonArray(); for (var t : PathType.values()) malus.add(Float.floatToRawIntBits(m.getPathfindingMalus(t)));
    mob.add("malus", malus);
    mob.addProperty("can_pass_doors", own.canPassDoors()); mob.addProperty("can_open_doors", own.canOpenDoors());
    mob.addProperty("can_float", own.canFloat()); mob.addProperty("can_walk_over_fences", own.canWalkOverFences());
    var seedField = field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
    mob.addProperty("random", ((java.util.concurrent.atomic.AtomicLong)seedField.get(m.getRandom())).get());
    Path path;
    var from = m.blockPosition();
    int radius = (int)(length + 8);
    if (evaluator == null) {
      var create = PathNavigation.class.getDeclaredMethod("createPath", Set.class, int.class, boolean.class, int.class);
      create.setAccessible(true);
      path = (Path)create.invoke(nav, Set.of(target), 8, false, reach);
    } else {
      evaluator.setCanPassDoors(own.canPassDoors()); evaluator.setCanOpenDoors(own.canOpenDoors());
      evaluator.setCanFloat(own.canFloat()); evaluator.setCanWalkOverFences(own.canWalkOverFences());
      var region = new net.minecraft.world.level.PathNavigationRegion(level, from.offset(-radius, -radius, -radius), from.offset(radius, radius, radius));
      path = new PathFinder(evaluator, maxVisited).findPath(region, m, Set.of(target), length, reach, 1.0F);
    }
    var out = new JsonObject(); out.addProperty("name", name); out.addProperty("evaluator", kind);
    var bs = new JsonArray();
    for (var b : blocks) { var a=new JsonArray(); a.add(b.x); a.add(b.y); a.add(b.z); a.add(net.minecraft.world.level.block.Block.getId(b.state)); bs.add(a); }
    out.add("blocks", bs); out.add("mob", mob);
    var t = new JsonArray(); t.add(target.getX()); t.add(target.getY()); t.add(target.getZ()); out.add("target", t);
    out.addProperty("reach", reach); out.addProperty("max_path_length", Float.floatToRawIntBits(length));
    out.addProperty("max_visited", maxVisited);
    var region = new JsonArray(); for (int v : new int[]{from.getX() - radius, from.getY() - radius, from.getZ() - radius, from.getX() + radius, from.getY() + radius, from.getZ() + radius}) region.add(v);
    out.add("region", region);
    out.addProperty("random_after", ((java.util.concurrent.atomic.AtomicLong)seedField.get(m.getRandom())).get());
    if (path == null) out.add("path", JsonNull.INSTANCE);
    else {
      var o = new JsonObject(); var nodes = new JsonArray();
      for (int i = 0; i < path.getNodeCount(); i++) {
        var n = path.getNode(i); var a = new JsonArray(); a.add(n.x); a.add(n.y); a.add(n.z); a.add(n.type.ordinal()); nodes.add(a);
      }
      o.add("nodes", nodes); var pt = new JsonArray(); pt.add(path.getTarget().getX()); pt.add(path.getTarget().getY()); pt.add(path.getTarget().getZ());
      o.add("target", pt); o.addProperty("reached", path.canReach()); out.add("path", o);
    }
    return out;
  }

  static JsonObject paths(Probe level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var air = Blocks.AIR.defaultBlockState();
    var water = Blocks.WATER.defaultBlockState();
    var floor = box(-12, 63, -12, 12, 63, 12, stone);
    var wall = box(4, 64, -12, 4, 66, 12, stone);
    var gap = box(4, 64, 6, 4, 65, 6, air);
    var door = Blocks.OAK_DOOR.defaultBlockState().setValue(net.minecraft.world.level.block.DoorBlock.FACING, Direction.EAST);
    var doorway = List.of(new Block(4, 64, 0, door),
        new Block(4, 65, 0, door.setValue(net.minecraft.world.level.block.DoorBlock.HALF, net.minecraft.world.level.block.state.properties.DoubleBlockHalf.UPPER)));
    var open = List.of(new Block(4, 64, 0, door.setValue(net.minecraft.world.level.block.DoorBlock.OPEN, true)),
        new Block(4, 65, 0, door.setValue(net.minecraft.world.level.block.DoorBlock.OPEN, true).setValue(net.minecraft.world.level.block.DoorBlock.HALF, net.minecraft.world.level.block.state.properties.DoubleBlockHalf.UPPER)));
    var iron = Blocks.IRON_DOOR.defaultBlockState().setValue(net.minecraft.world.level.block.DoorBlock.FACING, Direction.EAST);
    var ironway = List.of(new Block(4, 64, 0, iron),
        new Block(4, 65, 0, iron.setValue(net.minecraft.world.level.block.DoorBlock.HALF, net.minecraft.world.level.block.state.properties.DoubleBlockHalf.UPPER)));
    var fence = box(4, 64, -12, 4, 64, 12, Blocks.OAK_FENCE.defaultBlockState());
    var gate = List.of(new Block(4, 64, -3, Blocks.OAK_FENCE_GATE.defaultBlockState().setValue(net.minecraft.world.level.block.FenceGateBlock.FACING, Direction.EAST)));
    var openGate = List.of(new Block(4, 64, -3, Blocks.OAK_FENCE_GATE.defaultBlockState()
        .setValue(net.minecraft.world.level.block.FenceGateBlock.FACING, Direction.EAST).setValue(net.minecraft.world.level.block.FenceGateBlock.OPEN, true)));
    var channel = box(3, 61, -12, 5, 63, 12, water);
    var pool = scene(box(-8, 55, -8, 8, 55, 8, stone), box(-8, 56, -8, 8, 62, 8, water), box(-1, 56, -1, 1, 62, 1, stone));
    var start = new Vec3(.5, 64, .5);
    var cases = new JsonArray();
    // Walkers: around a wall, a wall with no way through, doors, fences and gates, water, steps and drops.
    cases.add(search(level, "zombie_wall_gap", scene(floor, wall, gap), "minecraft:zombie", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "zombie_wall_closed", scene(floor, wall), "minecraft:zombie", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "zombie_door", scene(floor, wall, doorway), "minecraft:zombie", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "piglin_door", scene(floor, wall, doorway), "minecraft:piglin", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "piglin_iron_door", scene(floor, wall, ironway), "minecraft:piglin", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "zombie_open_door", scene(floor, wall, open), "minecraft:zombie", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "pig_fence", scene(floor, fence), "minecraft:pig", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "pig_fence_gate", scene(floor, fence, gate), "minecraft:pig", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "pig_open_gate", scene(floor, fence, openGate), "minecraft:pig", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "zombie_channel", scene(floor, channel), "minecraft:zombie", start, true, new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    cases.add(search(level, "zombie_into_water", scene(floor, channel), "minecraft:zombie", start, true, new BlockPos(4, 63, 2), 1, "walk", null, 1L));
    cases.add(search(level, "zombie_steps", scene(floor, box(3, 64, -12, 12, 64, 12, stone), box(6, 65, -12, 12, 65, 12, stone)),
        "minecraft:zombie", start, true, new BlockPos(9, 66, 0), 0, "walk", null, 1L));
    cases.add(search(level, "zombie_drop", scene(floor, box(-3, 64, -3, 3, 66, 3, stone)), "minecraft:zombie", new Vec3(.5, 67, .5), true,
        new BlockPos(8, 64, 0), 0, "walk", null, 1L));
    // Across a chunk, section (8 chunks) and region line, at x 128 and z 0, and on negative coordinates.
    cases.add(search(level, "zombie_section_line", scene(box(116, 63, -12, 140, 63, 12, stone), box(128, 64, -12, 128, 66, 12, stone), box(128, 64, -5, 128, 65, -5, air)),
        "minecraft:zombie", new Vec3(124.5, 64, 3.5), true, new BlockPos(133, 64, 2), 0, "walk", null, 1L));
    cases.add(search(level, "pig_negative", scene(box(-30, 63, -30, -10, 63, -10, stone), box(-17, 64, -30, -17, 65, -12, stone)),
        "minecraft:pig", new Vec3(-20.5, 64, -20.5), true, new BlockPos(-13, 64, -20), 0, "walk", null, 1L));
    // Swimmers: a fish around a pillar; a dolphin may breach the surface.
    cases.add(search(level, "cod_pool", pool, "minecraft:cod", new Vec3(-4.5, 58, .5), false, new BlockPos(5, 59, 0), 0, "swim", null, 1L));
    cases.add(search(level, "dolphin_breach", pool, "minecraft:dolphin", new Vec3(-4.5, 60, .5), false, new BlockPos(5, 63, 0), 0, "swim_breaching", null, 1L));
    cases.add(search(level, "dolphin_surface", pool, "minecraft:dolphin", new Vec3(-4.5, 60, .5), false, new BlockPos(-2, 63, 0), 0, "swim_breaching", null, 1L));
    // A flier over a wall; one starting in leaves draws its start from its random.
    cases.add(search(level, "parrot_fence", scene(floor, fence), "minecraft:parrot", new Vec3(.5, 64, .5), true, new BlockPos(8, 64, 0), 0, "fly", null, 1L));
    cases.add(search(level, "parrot_wall", scene(floor, wall), "minecraft:parrot", new Vec3(.5, 64, .5), true, new BlockPos(8, 64, 0), 0, "fly", null, 1L));
    cases.add(search(level, "parrot_leaves", scene(floor, box(-1, 64, -1, 1, 66, 1, Blocks.OAK_LEAVES.defaultBlockState())),
        "minecraft:parrot", new Vec3(.5, 64.4, .5), false, new BlockPos(6, 65, 3), 0, "fly", null, 99L));
    // Amphibians: from land into the pool and out of it.
    var shore = scene(box(-12, 62, -12, 12, 62, 12, stone), box(-12, 63, -12, -9, 63, 12, stone), box(-8, 63, -8, 8, 63, 8, water));
    cases.add(search(level, "axolotl_into_water", scene(shore, box(-4, 58, -4, 4, 62, 4, water)), "minecraft:axolotl", new Vec3(-10.5, 64, .5), true,
        new BlockPos(2, 60, 1), 0, "amphibious", null, 1L));
    cases.add(search(level, "axolotl_to_pool", scene(shore, box(-4, 58, -4, 4, 62, 4, water)), "minecraft:axolotl", new Vec3(-10.5, 64, .5), true,
        new BlockPos(-6, 63, 0), 0, "amphibious", null, 1L));
    cases.add(search(level, "axolotl_out_of_water", scene(shore, box(-4, 58, -4, 4, 62, 4, water)), "minecraft:axolotl", new Vec3(.5, 59, .5), false,
        new BlockPos(-10, 64, 3), 0, "amphibious", null, 1L));
    cases.add(search(level, "shallow_swimmer", scene(shore, box(-4, 40, -4, 4, 62, 4, water)), "minecraft:axolotl", new Vec3(.5, 45, .5), false,
        new BlockPos(3, 60, 3), 0, "amphibious_shallow", new net.minecraft.world.level.pathfinder.AmphibiousNodeEvaluator(true), 1L));
    // A small mob's search cut short by its follow range (VMC-043e).
    cases.add(search(level, "endermite_partial", box(-20, 63, -20, 20, 63, 20, stone), "minecraft:endermite",
        new Vec3(1.1821640938787066, 64, -10.099789919208286), true, new BlockPos(3, 64, -19), 0, "walk", null, 1L));
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1); out.add("cases", cases);
    return out;
  }

  /** The probe level every case runs in, its registries and tags bound (also NetherMobOracle's and VillageOracle's). */
  static Probe setup() throws Exception {
    return setup(Probe.class);
  }

  /** A probe level of class `kind` (a family oracle's subclass), set up as `setup()` does. */
  static <P extends Probe> P setup(Class<P> kind) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    var lookup = VanillaRegistries.createWorldLookup();
    BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup).forEach(p -> p.apply());
    unsafe = (sun.misc.Unsafe)field(sun.misc.Unsafe.class,"theUnsafe").get(null);
    var registries = new ArrayList<Registry<?>>();
    var damage = registry(Registries.DAMAGE_TYPE, lookup);
    registries.add(damage);
    for (var key : List.of(Registries.ENCHANTMENT, Registries.PIG_VARIANT, Registries.PIG_SOUND_VARIANT, Registries.COW_VARIANT,
        Registries.COW_SOUND_VARIANT, Registries.CHICKEN_VARIANT, Registries.CHICKEN_SOUND_VARIANT, Registries.CAT_VARIANT,
        Registries.CAT_SOUND_VARIANT, Registries.WOLF_VARIANT, Registries.WOLF_SOUND_VARIANT, Registries.FROG_VARIANT, Registries.ZOMBIE_NAUTILUS_VARIANT, Registries.BANNER_PATTERN,
        Registries.SULFUR_CUBE_ARCHETYPE))
      registries.add(registry((ResourceKey)key, lookup));
    registries.add(instruments(lookup));
    var sounds = registry(Registries.BLOCK_SOUND_SET, lookup);
    registries.add(sounds);
    BuiltInRegistries.REGISTRY.forEach(r -> registries.add(r));
    HolderLookup.Provider loot;
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      bind(resources, BuiltInRegistries.BLOCK);
      bind(resources, BuiltInRegistries.FLUID);
      bind(resources, BuiltInRegistries.ENTITY_TYPE);
      bind(resources, BuiltInRegistries.ITEM);
      bind(resources, BuiltInRegistries.POINT_OF_INTEREST_TYPE);
      bind(resources, damage);
      bind(resources, sounds);
      // A spear's damage type is the lookup's own (VMC-046f3).
      var tags = Holder.Reference.class.getDeclaredMethod("bindTags", Collection.class); tags.setAccessible(true);
      for (var holder : (List<Holder.Reference<net.minecraft.world.damagesource.DamageType>>)lookup.lookupOrThrow(Registries.DAMAGE_TYPE).listElements().toList())
        tags.invoke(holder, damage.getOrThrow(holder.key()).tags().toList());
      loot = withLoot(lookup, resources);
    }
    var access = new RegistryAccess.ImmutableRegistryAccess(registries).freeze();
    var level = probe(kind, lookup, access, null);
    level.sources = new DamageSources(access);
    level.server.registries = new net.minecraft.server.ReloadableServerRegistries.Holder(loot);
    level.server.level = level;
    return level;
  }

  public static void main(String[] args) throws Exception {
    var level = setup();
    var json = new GsonBuilder().disableHtmlEscaping().serializeNulls().create();
    if (args[0].equals("facts")) {
      Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().setPrettyPrinting().disableHtmlEscaping().serializeNulls().create().toJson(facts(level)) + "\n");
      System.out.println("PASS: mob AI facts written");
      return;
    }
    if (args[0].equals("cases")) {
      var out = cases(level);
      Files.writeString(java.nio.file.Path.of(args[1]), json.toJson(out));
      System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla mob AI traces (zombie chase, wall, creative, alert; pig wander, panic, tempt; piglin idle, admire; endermite chase, alert, powder snow; shulker peek, attack, wall, float, hurt; fish, squid; guardians; bats; dolphins; turtles).");
      return;
    }
    if (args[0].equals("paths")) {
      var out = paths(level);
      Files.writeString(java.nio.file.Path.of(args[1]), json.toJson(out));
      System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla path searches (walk, swim, fly, amphibious).");
      return;
    }
    throw new IllegalArgumentException("usage: MobAiOracle facts|cases|paths OUT.json");
  }
}
