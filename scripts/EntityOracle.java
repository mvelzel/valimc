import java.nio.file.*;
import java.util.*;
import com.google.gson.*;
import io.netty.buffer.Unpooled;
import net.minecraft.SharedConstants;
import net.minecraft.server.Bootstrap;
import net.minecraft.core.RegistryAccess;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.protocol.game.*;
import net.minecraft.network.syncher.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.entity.item.PrimedTnt;
import net.minecraft.world.entity.monster.zombie.Zombie;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.entity.ai.attributes.*;
import net.minecraft.world.effect.MobEffects;
import net.minecraft.world.item.*;
import net.minecraft.world.item.component.CustomData;
import net.minecraft.nbt.CompoundTag;
import net.minecraft.world.phys.Vec3;
import net.minecraft.network.LpVec3;

/**
 * Original independent fixtures using actual Mojang encoders/decoders, without gameplay, and
 * (`facts`) every entity type's facts as one generated table (VMC-043a).
 */
public class EntityOracle {
  private static RegistryAccess.Frozen registries;
  private static EntityType<?> itemType;
  private static final int ID = 300, COLLECTOR = 301;
  private static final UUID UUID_VALUE = UUID.fromString("00010203-0405-0607-0809-0a0b0c0d0e0f");
  private static final HexFormat HEX = HexFormat.of();

  private static EntityDataAccessor<?> accessor(Class<?> owner, String name) throws Exception {
    var field = owner.getDeclaredField(name); field.setAccessible(true);
    return (EntityDataAccessor<?>)field.get(null);
  }
  private static List<Double> vector(Vec3 v) { return List.of(v.x, v.y, v.z); }
  private static Vec3 vector(JsonArray values) {
    return new Vec3(values.get(0).getAsDouble(), values.get(1).getAsDouble(), values.get(2).getAsDouble());
  }
  private static String hex(RegistryFriendlyByteBuf buf) {
    byte[] bytes = new byte[buf.readableBytes()]; buf.readBytes(bytes); return HEX.formatHex(bytes);
  }
  private static String velocity(Vec3 v) {
    var buf = new RegistryFriendlyByteBuf(Unpooled.buffer(), registries);
    try { Vec3.LP_STREAM_CODEC.encode(buf, v); return hex(buf); } finally { buf.release(); }
  }
  private static Vec3 decodeVelocity(String hex) {
    var buf = new RegistryFriendlyByteBuf(Unpooled.wrappedBuffer(HEX.parseHex(hex)), registries);
    try { var v = Vec3.LP_STREAM_CODEC.decode(buf); if(buf.isReadable()) throw new AssertionError("Trailing velocity bytes"); return v; }
    finally { buf.release(); }
  }
  private static Map<String,Vec3> velocities() {
    var cases = new LinkedHashMap<String,Vec3>();
    cases.put("zero", Vec3.ZERO); cases.put("tiny", new Vec3(1e-6,-1e-6,1e-6));
    cases.put("threshold_below", new Vec3(Math.nextDown(LpVec3.ABS_MIN_VALUE),0,0));
    cases.put("threshold", new Vec3(LpVec3.ABS_MIN_VALUE,0,0));
    cases.put("threshold_above", new Vec3(Math.nextUp(LpVec3.ABS_MIN_VALUE),0,0));
    cases.put("typical", new Vec3(0.1,0.2,-0.3));
    cases.put("one_below", new Vec3(Math.nextDown(1.0),0,0));
    cases.put("one", new Vec3(1.0,0,0)); cases.put("one_above", new Vec3(Math.nextUp(1.0),0,0));
    cases.put("three", new Vec3(3.0,-2.0,1.0));
    cases.put("three_above", new Vec3(Math.nextUp(3.0),0,0));
    cases.put("scale_four", new Vec3(-4.0,2.5,-1.75));
    cases.put("scale_five", new Vec3(5.0,-2.1,0.001));
    cases.put("unsigned_scale", new Vec3(8_589_934_592.0,-17,0));
    cases.put("maximum", new Vec3(LpVec3.ABS_MAX_VALUE,-LpVec3.ABS_MAX_VALUE,0));
    cases.put("clamped", new Vec3(1e100,-1e100,0));
    var random = new Random(2603);
    for (int i = 0; i < 256; i++) {
      double scale = Math.scalb(1.0, random.nextInt(48) - 14);
      cases.put("random_"+i, new Vec3((random.nextDouble()*2-1)*scale,(random.nextDouble()*2-1)*scale,(random.nextDouble()*2-1)*scale));
    }
    return cases;
  }

  @SuppressWarnings({"rawtypes","unchecked"})
  private static SynchedEntityData.DataValue<?> value(EntityDataAccessor<?> accessor, Object value) {
    return new SynchedEntityData.DataValue(accessor.id(), accessor.serializer(), value);
  }

  private static Map<String,Object> packets() throws Exception {
    var cases = new LinkedHashMap<String,Object>();
    var vectors = velocities();
    for (var name : List.of("zero","typical","scale_four","unsigned_scale","maximum","clamped")) {
      Vec3 v = vectors.get(name);
      cases.put("spawn_"+name, new ClientboundAddEntityPacket(ID,UUID_VALUE,-3.25,64.2,1.75,22.5f,-91.0f,itemType,0,v,-91.0));
      cases.put("motion_"+name, new ClientboundSetEntityMotionPacket(ID,v));
    }
    for (double yaw : new double[]{-360.0,-1.40624999,1.40624999,1.40625,359.99999,999999.9})
      cases.put("angle_"+Double.toString(yaw), new ClientboundAddEntityPacket(ID,UUID_VALUE,0,64,0,0,(float)yaw,itemType,0,Vec3.ZERO,yaw));
    cases.put("projectile_power", new net.minecraft.network.protocol.game.ClientboundProjectilePowerPacket(ID, 0.1));
    cases.put("teleport", net.minecraft.network.protocol.game.ClientboundTeleportEntityPacket.teleport(ID,
        new net.minecraft.world.entity.PositionMoveRotation(new Vec3(-3.25,64.2,1.75), new Vec3(0.5,-0.25,0.0), -91.0f, 22.5f), java.util.Set.of(), true));
    cases.put("transient_block", new net.minecraft.network.protocol.game.ClientboundAddTransientBlockPacket(
        new net.minecraft.core.BlockPos(-3,64,1), net.minecraft.world.level.block.Blocks.SAND.defaultBlockState()));
    var stone = new ItemStack(Items.STONE,7);
    stone.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE,true);
    var custom = new CompoundTag(); custom.putString("probe","entity \u0000😀é");
    stone.set(DataComponents.CUSTOM_DATA,CustomData.of(custom));
    stone.remove(DataComponents.RARITY);
    var item = accessor(ItemEntity.class,"DATA_ITEM");
    var flags = accessor(Entity.class,"DATA_SHARED_FLAGS_ID");
    var gravity = accessor(Entity.class,"DATA_NO_GRAVITY");
    cases.put("metadata",new ClientboundSetEntityDataPacket(ID,List.of(value(flags,(byte)64),value(gravity,true),value(item,stone))));
    cases.put("metadata_empty_stack",new ClientboundSetEntityDataPacket(ID,List.of(value(item,ItemStack.EMPTY))));
    cases.put("metadata_empty",new ClientboundSetEntityDataPacket(ID,List.of()));
    cases.put("metadata_clear_flags",new ClientboundSetEntityDataPacket(ID,List.of(value(flags,(byte)0),value(gravity,false))));
    // VMC-037p: effect particles and ambience. Each spec is `{effect id, ambient, visible}`.
    var particles = accessor(LivingEntity.class,"DATA_EFFECT_PARTICLES");
    var ambience = accessor(LivingEntity.class,"DATA_EFFECT_AMBIENCE_ID");
    int[][][] specs = {{}, {{0,0,1}}, {{0,1,1}}, {{0,1,1},{18,0,1},{33,1,1},{35,0,1}}, {{1,0,0},{24,1,1}}, {{30,0,1},{36,0,1},{37,0,1},{38,0,1}}};
    for (int i = 0; i < specs.length; i++) {
      var list = new ArrayList<net.minecraft.core.particles.ParticleOptions>(); boolean all = true;
      for (var spec : specs[i]) {
        var instance = new net.minecraft.world.effect.MobEffectInstance(BuiltInRegistries.MOB_EFFECT.get(spec[0]).orElseThrow(), 100, 0, spec[1] == 1, spec[2] == 1, true);
        if (instance.isVisible()) list.add(instance.getParticleOptions());
        if (instance.isVisible() && !instance.isAmbient()) all = false;
      }
      if (specs[i].length == 0) all = false;
      cases.put("effect_particles_"+i,new ClientboundSetEntityDataPacket(ID,List.of(value(particles,list),value(ambience,all))));
    }
    var pose = accessor(Entity.class,"DATA_POSE");
    var frozen = accessor(Entity.class,"DATA_TICKS_FROZEN");
    var air = accessor(Entity.class,"DATA_AIR_SUPPLY_ID");
    for(int supply:new int[]{-20,-19,-1,0,1,127,128,299,300})
      cases.put("air_"+supply,new ClientboundSetEntityDataPacket(ID,List.of(value(air,supply))));
    var health = accessor(LivingEntity.class,"DATA_HEALTH_ID");
    var absorption = accessor(Player.class,"DATA_PLAYER_ABSORPTION_ID");
    for(float points:new float[]{0,Float.MIN_VALUE,.1f,4,1024,2048}){
      cases.put("absorption_"+Float.toString(points),new ClientboundSetEntityDataPacket(ID,List.of(value(absorption,points))));
      cases.put("health_absorption_"+Float.toString(points),new ClientboundSetEntityDataPacket(ID,List.of(value(health,18f),value(absorption,points))));
    }
    for(int amp=-1;amp<=255;amp++){
      var attributes=new AttributeMap(Player.createAttributes().build());
      if(amp>=0)MobEffects.ABSORPTION.value().addAttributeModifiers(attributes,amp);
      cases.put("absorption_maximum_"+amp,new ClientboundUpdateAttributesPacket(ID,List.of(attributes.getInstance(Attributes.MAX_ABSORPTION))));
      if(amp>=0)MobEffects.JUMP_BOOST.value().addAttributeModifiers(attributes,amp);
      cases.put("jump_safe_distance_"+amp,new ClientboundUpdateAttributesPacket(ID,List.of(attributes.getInstance(Attributes.SAFE_FALL_DISTANCE))));
    }
    for(float points:new float[]{0,Float.MIN_VALUE,.1f,7.25f,20,1024}){
      cases.put("health_"+Float.toString(points),new ClientboundSetHealthPacket(points,20,5));
      cases.put("health_metadata_"+Float.toString(points),new ClientboundSetEntityDataPacket(ID,List.of(value(health,points))));
    }
    for(int ticks:new int[]{0,1,2,127,128,139,140})
      cases.put("frozen_"+ticks,new ClientboundSetEntityDataPacket(ID,List.of(value(frozen,ticks))));
    for (var selected : Pose.values())
      cases.put("pose_"+selected.getSerializedName(),new ClientboundSetEntityDataPacket(ID,List.of(value(pose,selected))));
    // Bodies (VMC-043a): spawns facing their yaw and head, mob and primed TNT data, a zombie's attributes.
    for (var type : List.of("zombie","tnt")) {
      var entityType = BuiltInRegistries.ENTITY_TYPE.getValue(Identifier.parse("minecraft:"+type));
      cases.put("body_spawn_"+type,new ClientboundAddEntityPacket(ID,UUID_VALUE,-3.25,64.2,1.75,22.5f,-91.0f,entityType,0,Vec3.ZERO,45.0));
    }
    cases.put("body_metadata_mob",new ClientboundSetEntityDataPacket(ID,List.of(value(pose,Pose.DYING),value(health,20f),value(accessor(Mob.class,"DATA_MOB_FLAGS_ID"),(byte)2))));
    var unstable = net.minecraft.world.level.block.Blocks.TNT.defaultBlockState().setValue(net.minecraft.world.level.block.state.properties.BlockStateProperties.UNSTABLE,true);
    cases.put("body_metadata_tnt",new ClientboundSetEntityDataPacket(ID,List.of(value(accessor(PrimedTnt.class,"DATA_FUSE_ID"),79),value(accessor(PrimedTnt.class,"DATA_BLOCK_STATE_ID"),unstable))));
    var zombie=new AttributeMap(DefaultAttributes.getSupplier(EntityTypes.ZOMBIE));
    var synced=new ArrayList<AttributeInstance>();
    BuiltInRegistries.ATTRIBUTE.listElements().forEach(h -> {
      if (DefaultAttributes.getSupplier(EntityTypes.ZOMBIE).hasAttribute(h) && h.value().isClientSyncable()) synced.add(zombie.getInstance(h));
    });
    cases.put("body_attributes_zombie",new ClientboundUpdateAttributesPacket(ID,synced));
    cases.put("pickup",new ClientboundTakeItemEntityPacket(ID,COLLECTOR,7));
    cases.put("remove",new ClientboundRemoveEntitiesPacket(ID,COLLECTOR));
    cases.put("remove_empty",new ClientboundRemoveEntitiesPacket());
    // VMC-044e4: a vehicle's passengers, and none once they got off.
    cases.put("passengers",passengers(ID,COLLECTOR));
    cases.put("passengers_empty",passengers(ID));
    return cases;
  }

  /** A `ClientboundSetPassengersPacket` as Mojang's codec reads one (its entity constructor needs a level). */
  /** The passenger points of `attachments` by index. */
  private static List<List<Double>> seats(net.minecraft.world.entity.EntityAttachments attachments) {
    var seats = new ArrayList<List<Double>>();
    for (int i = 0; ; i++) {
      var p = attachments.getNullable(net.minecraft.world.entity.EntityAttachment.PASSENGER, i, 0.0F);
      if (p == null) return seats;
      seats.add(List.of(p.x, p.y, p.z));
    }
  }

  /** VMC-046f1: a baby's own dimensions (`BABY_DIMENSIONS`), null where they are the grown ones' scaled. */
  private static net.minecraft.world.entity.EntityDimensions babyDimensions(Class<?> type) throws Exception {
    for (var c = type; c != null; c = c.getSuperclass())
      for (var f : c.getDeclaredFields())
        if (f.getName().equals("BABY_DIMENSIONS") && java.lang.reflect.Modifier.isStatic(f.getModifiers())) {
          f.setAccessible(true);
          return (net.minecraft.world.entity.EntityDimensions)f.get(null);
        }
    return null;
  }

  private static ClientboundSetPassengersPacket passengers(int vehicle, int... ids) {
    var buf = new net.minecraft.network.FriendlyByteBuf(Unpooled.buffer());
    try { buf.writeVarInt(vehicle); buf.writeVarIntArray(ids); return ClientboundSetPassengersPacket.STREAM_CODEC.decode(buf); }
    finally { buf.release(); }
  }

  @SuppressWarnings({"rawtypes","unchecked"})
  private static String packet(Object packet) {
    var buf = new RegistryFriendlyByteBuf(Unpooled.buffer(),registries);
    try {
      var protocol = GameProtocols.CLIENTBOUND_TEMPLATE.bind(b -> new RegistryFriendlyByteBuf(b,registries));
      protocol.codec().encode(buf,(net.minecraft.network.protocol.Packet)packet);
      return hex(buf);
    } finally { buf.release(); }
  }
  private static void decodePacket(String encoded, Object expected) {
    var buf = new RegistryFriendlyByteBuf(Unpooled.wrappedBuffer(HEX.parseHex(encoded)),registries);
    try {
      var protocol = GameProtocols.CLIENTBOUND_TEMPLATE.bind(b -> new RegistryFriendlyByteBuf(b,registries));
      var decoded = protocol.codec().decode(buf);
      if (buf.isReadable()) throw new AssertionError("Trailing entity packet bytes");
      if (expected instanceof ClientboundSetEntityDataPacket metadata) {
        if (!(decoded instanceof ClientboundSetEntityDataPacket actual) || actual.id()!=metadata.id() || actual.packedItems().size()!=metadata.packedItems().size())
          throw new AssertionError("Wrong metadata packet");
        for (int i=0; i<metadata.packedItems().size(); i++) {
          var a=actual.packedItems().get(i); var e=metadata.packedItems().get(i);
          if (a.id()!=e.id() || a.serializer()!=e.serializer()) throw new AssertionError("Wrong metadata accessor");
          if (e.value() instanceof ItemStack stack) {
            var actualStack=(ItemStack)a.value();
            if (!ItemStack.matches(actualStack,stack) || !actualStack.getComponentsPatch().equals(stack.getComponentsPatch()))
              throw new AssertionError("Metadata stack or patch differs");
          } else if (e.value() instanceof List<?>) {
            // Particle options have no equality: their packets' bytes must agree.
            if (!packet(decoded).equals(packet(expected))) throw new AssertionError("Wrong metadata list");
          } else if (!Objects.equals(a.value(),e.value())) throw new AssertionError("Wrong metadata value");
        }
      } else if (!packet(decoded).equals(packet(expected))) throw new AssertionError("Elixir packet differs from vanilla");
    } finally { buf.release(); }
  }

  // ---- facts (VMC-043a): one table of every entity type ----

  private static Map<String,Integer> field(Class<?> owner, String name) throws Exception {
    var accessor = accessor(owner, name);
    var facts = new TreeMap<String,Integer>();
    facts.put("index", accessor.id());
    facts.put("serializer", EntityDataSerializers.getSerializedId(accessor.serializer()));
    return facts;
  }

  private static String placementName(SpawnPlacementType placement) throws Exception {
    for (var f : SpawnPlacementTypes.class.getFields())
      if (f.get(null) == placement) return f.getName().toLowerCase(Locale.ROOT);
    throw new AssertionError("Unknown spawn placement type");
  }

  /**
   * Whether a type's entities are `Enemy`s: its own factory makes one to see
   * (false for a type the probe cannot make: animals with variants).
   */
  private static boolean enemy(EntityType<?> type) {
    try {
      return made(type) instanceof net.minecraft.world.entity.monster.Enemy;
    } catch (Throwable e) {
      // The probe cannot make animals with variants (none is an enemy).
      return false;
    }
  }

  static Entity made(EntityType<?> type) throws Exception {
    var unsafe = (sun.misc.Unsafe)FIELD_UNSAFE.get(null);
    var level = (CombatOracle.Probe) unsafe.allocateInstance(CombatOracle.Probe.class);
    level.server = (CombatOracle.ProbeServer) unsafe.allocateInstance(CombatOracle.ProbeServer.class);
    level.server.debug = new net.minecraft.util.debug.ServerDebugSubscribers(level.server);
    var factory = EntityType.class.getDeclaredField("factory");
    factory.setAccessible(true);
    return (Entity) ((EntityType.EntityFactory<?>) factory.get(type)).create((EntityType) type, level);
  }

  /** Whether an entity of a type can be clicked (`isPickable`): asked of one its factory made, else of an empty one. */
  private static boolean pickable(EntityType<?> type, Class<?> of) throws Exception {
    // A player's has no factory; one that is no spectator can be.
    if (type == EntityTypes.PLAYER) return true;
    Entity entity = null;
    try {
      entity = made(type);
    } catch (Throwable e) {
      // Its variants are not there.
    }
    if (entity == null) {
      entity = (Entity) ((sun.misc.Unsafe) FIELD_UNSAFE.get(null)).allocateInstance(of);
      var field = Entity.class.getDeclaredField("type");
      field.setAccessible(true);
      field.set(entity, type);
    }
    if (entity.isPickable()) return true;
    // `Projectile` asks a tag, which nothing binds here.
    if (!(entity instanceof net.minecraft.world.entity.projectile.Projectile)) return false;
    try (var tag = EntityType.class.getResourceAsStream("/data/minecraft/tags/entity_type/redirectable_projectile.json")) {
      return new String(tag.readAllBytes()).contains('"' + BuiltInRegistries.ENTITY_TYPE.getKey(type).toString() + '"');
    }
  }

  static java.lang.reflect.Field FIELD_UNSAFE;
  static {
    try { FIELD_UNSAFE = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); FIELD_UNSAFE.setAccessible(true); }
    catch (Exception e) { throw new RuntimeException(e); }
  }

  /** Each type's entity class, as the field that holds the type names it (VMC-046d1). */
  private static Map<EntityType<?>,Class<?>> classes() throws Exception {
    var classes = new HashMap<EntityType<?>,Class<?>>();
    for (var field : EntityTypes.class.getFields())
      if (java.lang.reflect.Modifier.isStatic(field.getModifiers()) && field.getType() == EntityType.class) {
        var of = ((java.lang.reflect.ParameterizedType)field.getGenericType()).getActualTypeArguments()[0];
        classes.put((EntityType<?>)field.get(null), of instanceof Class<?> c ? c : (Class<?>)((java.lang.reflect.ParameterizedType)of).getRawType());
      }
    return classes;
  }

  /** Whose `getDismountLocationForPassenger` a mob's riders get off by. */
  private static String dismount(Class<?> of) throws Exception {
    if (!Mob.class.isAssignableFrom(of)) return null;
    return switch (of.getMethod("getDismountLocationForPassenger", LivingEntity.class).getDeclaringClass().getSimpleName()) {
      case "AbstractHorse" -> "beside"; case "Animal" -> "around"; case "Strider" -> "strider";
      case "Entity", "HappyGhast" -> "top";
      case String other -> throw new IllegalStateException("riders get off " + of + " by " + other);
    };
  }

  @SuppressWarnings("unchecked")
  private static Map<String,Object> facts() throws Exception {
    var classes = classes();
    var dataField = SpawnPlacements.class.getDeclaredField("DATA_BY_TYPE"); dataField.setAccessible(true);
    var placements = (Map<EntityType<?>,?>)dataField.get(null);
    var types = new TreeMap<String,Object>();
    for (var type : BuiltInRegistries.ENTITY_TYPE) {
      var name = BuiltInRegistries.ENTITY_TYPE.getKey(type).toString();
      var dimensions = type.getDimensions();
      var t = new TreeMap<String,Object>();
      t.put("id", BuiltInRegistries.ENTITY_TYPE.getId(type));
      t.put("category", type.getCategory().getName());
      t.put("width", dimensions.width()); t.put("height", dimensions.height());
      t.put("eye_height", dimensions.eyeHeight()); t.put("fixed", dimensions.fixed());
      t.put("fire_immune", type.fireImmune()); t.put("summonable", type.canSummon());
      t.put("saved", type.canSerialize()); t.put("peaceful", type.isAllowedInPeaceful());
      t.put("spawn_far", type.canSpawnFarFromPlayer());
      // VMC-044a: what an iron golem attacks (`Enemy`, not a creeper).
      t.put("enemy", enemy(type));
      // VMC-016b2: what a spectator can look through by clicking it.
      t.put("pickable", pickable(type, classes.get(type)));
      // VMC-046d1: where a mob's riders get off, and whether it opens a menu
      // of its own to them.
      t.put("dismount", dismount(classes.get(type)));
      t.put("inventory_screen", HasCustomInventoryScreen.class.isAssignableFrom(classes.get(type)));
      t.put("tracking_range", type.clientTrackingRange());
      t.put("update_interval", type.updateInterval()); t.put("track_deltas", type.trackDeltas());
      t.put("description", type.getDescriptionId());
      t.put("loot_table", type.getDefaultLootTable().map(k -> k.identifier().toString()).orElse(null));
      // VMC-044e4: where passengers sit on it and where it sits on a vehicle,
      // unrotated (`EntityAttachments` of its default dimensions).
      var attachments = dimensions.attachments();
      t.put("passenger_attachments", seats(attachments));
      var v = attachments.get(net.minecraft.world.entity.EntityAttachment.VEHICLE, 0, 0.0F);
      t.put("vehicle_attachment", List.of(v.x, v.y, v.z));
      var baby = babyDimensions(classes.get(type));
      if (baby != null) {
        var b = new TreeMap<String,Object>();
        b.put("width", (double)baby.width()); b.put("height", (double)baby.height());
        b.put("passenger_attachments", seats(baby.attachments()));
        var at = baby.attachments().get(net.minecraft.world.entity.EntityAttachment.VEHICLE, 0, 0.0F);
        b.put("vehicle_attachment", List.of(at.x, at.y, at.z));
        t.put("baby", b);
      }
      if (placements.containsKey(type)) {
        t.put("spawn_placement", placementName(SpawnPlacements.getPlacementType(type)));
        t.put("spawn_heightmap", SpawnPlacements.getHeightmapType(type).getSerializedName());
      }
      if (DefaultAttributes.hasSupplier(type)) {
        @SuppressWarnings("rawtypes") var supplier = DefaultAttributes.getSupplier((EntityType)type);
        var attributes = new TreeMap<String,Double>();
        BuiltInRegistries.ATTRIBUTE.listElements().forEach(holder -> {
          if (supplier.hasAttribute(holder)) attributes.put(holder.key().identifier().toString(), supplier.getBaseValue(holder));
        });
        t.put("attributes", attributes);
      }
      types.put(name, t);
    }
    var categories = new TreeMap<String,Object>();
    for (var category : MobCategory.values()) {
      var c = new TreeMap<String,Object>();
      c.put("max", category.getMaxInstancesPerChunk()); c.put("friendly", category.isFriendly());
      c.put("persistent", category.isPersistent()); c.put("despawn_distance", category.getDespawnDistance());
      c.put("no_despawn_distance", category.getNoDespawnDistance());
      categories.put(category.getName(), c);
    }
    var serializers = new TreeMap<String,Integer>();
    for (var f : EntityDataSerializers.class.getFields())
      if (java.lang.reflect.Modifier.isStatic(f.getModifiers()) && EntityDataSerializer.class.isAssignableFrom(f.getType()))
        serializers.put(f.getName().toLowerCase(Locale.ROOT), EntityDataSerializers.getSerializedId((EntityDataSerializer<?>)f.get(null)));
    var fields = new TreeMap<String,Object>();
    fields.put("shared_flags", field(Entity.class, "DATA_SHARED_FLAGS_ID"));
    fields.put("air_supply", field(Entity.class, "DATA_AIR_SUPPLY_ID"));
    fields.put("custom_name", field(Entity.class, "DATA_CUSTOM_NAME"));
    fields.put("custom_name_visible", field(Entity.class, "DATA_CUSTOM_NAME_VISIBLE"));
    fields.put("silent", field(Entity.class, "DATA_SILENT"));
    fields.put("no_gravity", field(Entity.class, "DATA_NO_GRAVITY"));
    fields.put("pose", field(Entity.class, "DATA_POSE"));
    fields.put("frozen_ticks", field(Entity.class, "DATA_TICKS_FROZEN"));
    fields.put("item_stack", field(ItemEntity.class, "DATA_ITEM"));
    fields.put("experience_value", field(ExperienceOrb.class, "DATA_VALUE"));
    fields.put("living_flags", field(LivingEntity.class, "DATA_LIVING_ENTITY_FLAGS"));
    fields.put("health", field(LivingEntity.class, "DATA_HEALTH_ID"));
    fields.put("effect_particles", field(LivingEntity.class, "DATA_EFFECT_PARTICLES"));
    fields.put("effect_ambience", field(LivingEntity.class, "DATA_EFFECT_AMBIENCE_ID"));
    fields.put("arrow_count", field(LivingEntity.class, "DATA_ARROW_COUNT_ID"));
    fields.put("stinger_count", field(LivingEntity.class, "DATA_STINGER_COUNT_ID"));
    fields.put("sleeping_pos", field(LivingEntity.class, "SLEEPING_POS_ID"));
    fields.put("absorption", field(Player.class, "DATA_PLAYER_ABSORPTION_ID"));
    fields.put("score", field(Player.class, "DATA_SCORE_ID"));
    fields.put("mob_flags", field(Mob.class, "DATA_MOB_FLAGS_ID"));
    fields.put("zombie_baby", field(Zombie.class, "DATA_BABY_ID"));
    fields.put("zombie_special_type", field(Zombie.class, "DATA_SPECIAL_TYPE_ID"));
    fields.put("zombie_drowned_conversion", field(Zombie.class, "DATA_DROWNED_CONVERSION_ID"));
    fields.put("zombie_frostbite_conversion", field(Zombie.class, "DATA_FROSTBITE_CONVERSION_ID"));
    // VMC-043b: the overworld hostiles.
    fields.put("zombie_villager_converting", field(net.minecraft.world.entity.monster.zombie.ZombieVillager.class, "DATA_CONVERTING_ID"));
    fields.put("zombie_villager_data", field(net.minecraft.world.entity.monster.zombie.ZombieVillager.class, "DATA_VILLAGER_DATA"));
    fields.put("zombie_villager_finalized", field(net.minecraft.world.entity.monster.zombie.ZombieVillager.class, "DATA_VILLAGER_DATA_FINALIZED"));
    fields.put("skeleton_stray_conversion", field(net.minecraft.world.entity.monster.skeleton.Skeleton.class, "DATA_STRAY_CONVERSION_ID"));
    fields.put("bogged_sheared", field(net.minecraft.world.entity.monster.skeleton.Bogged.class, "DATA_SHEARED"));
    fields.put("creeper_swell_dir", field(net.minecraft.world.entity.monster.Creeper.class, "DATA_SWELL_DIR"));
    fields.put("creeper_powered", field(net.minecraft.world.entity.monster.Creeper.class, "DATA_IS_POWERED"));
    fields.put("creeper_ignited", field(net.minecraft.world.entity.monster.Creeper.class, "DATA_IS_IGNITED"));
    fields.put("spider_flags", field(net.minecraft.world.entity.monster.spider.Spider.class, "DATA_FLAGS_ID"));
    fields.put("enderman_carry_state", field(net.minecraft.world.entity.monster.Enderman.class, "DATA_CARRY_STATE"));
    fields.put("enderman_creepy", field(net.minecraft.world.entity.monster.Enderman.class, "DATA_CREEPY"));
    fields.put("enderman_stared_at", field(net.minecraft.world.entity.monster.Enderman.class, "DATA_STARED_AT"));
    fields.put("raider_celebrating", field(net.minecraft.world.entity.raid.Raider.class, "IS_CELEBRATING"));
    fields.put("witch_using_item", field(net.minecraft.world.entity.monster.Witch.class, "DATA_USING_ITEM"));
    // VMC-044d2.
    fields.put("pillager_charging_crossbow", field(net.minecraft.world.entity.monster.illager.Pillager.class, "IS_CHARGING_CROSSBOW"));
    // VMC-044d3, VMC-044d4.
    fields.put("spellcaster_spell", field(net.minecraft.world.entity.monster.illager.SpellcasterIllager.class, "DATA_SPELL_CASTING_ID"));
    fields.put("vex_flags", field(net.minecraft.world.entity.monster.Vex.class, "DATA_FLAGS_ID"));
    fields.put("cube_size", field(net.minecraft.world.entity.monster.cubemob.AbstractCubeMob.class, "ID_SIZE"));
    fields.put("phantom_size", field(net.minecraft.world.entity.monster.Phantom.class, "ID_SIZE"));
    fields.put("tnt_fuse", field(PrimedTnt.class, "DATA_FUSE_ID"));
    fields.put("tnt_block_state", field(PrimedTnt.class, "DATA_BLOCK_STATE_ID"));
    fields.put("falling_block_start_pos", field(net.minecraft.world.entity.item.FallingBlockEntity.class, "DATA_START_POS"));
    // VMC-037o: arrows, thrown items, fireballs and eyes of ender, the dragon's breath cloud.
    fields.put("arrow_flags", field(net.minecraft.world.entity.projectile.arrow.AbstractArrow.class, "ID_FLAGS"));
    fields.put("arrow_pierce_level", field(net.minecraft.world.entity.projectile.arrow.AbstractArrow.class, "PIERCE_LEVEL"));
    fields.put("arrow_in_ground", field(net.minecraft.world.entity.projectile.arrow.AbstractArrow.class, "IN_GROUND"));
    fields.put("arrow_color", field(net.minecraft.world.entity.projectile.arrow.Arrow.class, "ID_EFFECT_COLOR"));
    // VMC-043b2: a thrown trident's loyalty and enchantment glint.
    fields.put("trident_loyalty", field(net.minecraft.world.entity.projectile.arrow.ThrownTrident.class, "ID_LOYALTY"));
    fields.put("trident_foil", field(net.minecraft.world.entity.projectile.arrow.ThrownTrident.class, "ID_FOIL"));
    fields.put("thrown_item", field(net.minecraft.world.entity.projectile.throwableitemprojectile.ThrowableItemProjectile.class, "DATA_ITEM_STACK"));
    fields.put("fireball_item", field(net.minecraft.world.entity.projectile.hurtingprojectile.Fireball.class, "DATA_ITEM_STACK"));
    fields.put("eye_item", field(net.minecraft.world.entity.projectile.EyeOfEnder.class, "DATA_ITEM_STACK"));
    // VMC-034u: what hangs over an ominous trial.
    fields.put("ominous_item", field(net.minecraft.world.entity.OminousItemSpawner.class, "DATA_ITEM"));
    // VMC-044e6: a firework rocket's item, attached entity and angle.
    fields.put("firework_item", field(net.minecraft.world.entity.projectile.FireworkRocketEntity.class, "DATA_ID_FIREWORKS_ITEM"));
    fields.put("firework_attached", field(net.minecraft.world.entity.projectile.FireworkRocketEntity.class, "DATA_ATTACHED_TO_TARGET"));
    fields.put("firework_shot_at_angle", field(net.minecraft.world.entity.projectile.FireworkRocketEntity.class, "DATA_SHOT_AT_ANGLE"));
    // VMC-034q: what a fishing hook holds and whether a fish bites.
    fields.put("hook_holds", field(net.minecraft.world.entity.projectile.FishingHook.class, "DATA_HOOKED_ENTITY"));
    fields.put("hook_biting", field(net.minecraft.world.entity.projectile.FishingHook.class, "DATA_BITING"));
    fields.put("cloud_radius", field(net.minecraft.world.entity.AreaEffectCloud.class, "DATA_RADIUS"));
    fields.put("cloud_waiting", field(net.minecraft.world.entity.AreaEffectCloud.class, "DATA_WAITING"));
    fields.put("ageable_baby", field(net.minecraft.world.entity.AgeableMob.class, "DATA_BABY_ID"));
    fields.put("cloud_particle", field(net.minecraft.world.entity.AreaEffectCloud.class, "DATA_PARTICLE"));
    // VMC-043d: the Nether's mobs.
    fields.put("blaze_flags", field(net.minecraft.world.entity.monster.Blaze.class, "DATA_FLAGS_ID"));
    fields.put("ghast_charging", field(net.minecraft.world.entity.monster.Ghast.class, "DATA_IS_CHARGING"));
    fields.put("piglin_immune", field(net.minecraft.world.entity.monster.piglin.AbstractPiglin.class, "DATA_IMMUNE_TO_ZOMBIFICATION"));
    fields.put("piglin_baby", field(net.minecraft.world.entity.monster.piglin.Piglin.class, "DATA_BABY_ID"));
    fields.put("piglin_charging_crossbow", field(net.minecraft.world.entity.monster.piglin.Piglin.class, "DATA_IS_CHARGING_CROSSBOW"));
    fields.put("piglin_dancing", field(net.minecraft.world.entity.monster.piglin.Piglin.class, "DATA_IS_DANCING"));
    fields.put("hoglin_immune", field(net.minecraft.world.entity.monster.hoglin.Hoglin.class, "DATA_IMMUNE_TO_ZOMBIFICATION"));
    fields.put("zoglin_baby", field(net.minecraft.world.entity.monster.Zoglin.class, "DATA_BABY_ID"));
    fields.put("strider_boost_time", field(net.minecraft.world.entity.monster.Strider.class, "DATA_BOOST_TIME"));
    fields.put("strider_suffocating", field(net.minecraft.world.entity.monster.Strider.class, "DATA_SUFFOCATING"));
    // VMC-043e: water, ambient and End mobs.
    fields.put("shulker_attach_face", field(net.minecraft.world.entity.monster.Shulker.class, "DATA_ATTACH_FACE_ID"));
    fields.put("shulker_peek", field(net.minecraft.world.entity.monster.Shulker.class, "DATA_PEEK_ID"));
    fields.put("shulker_color", field(net.minecraft.world.entity.monster.Shulker.class, "DATA_COLOR_ID"));
    fields.put("fish_from_bucket", field(net.minecraft.world.entity.animal.fish.AbstractFish.class, "FROM_BUCKET"));
    fields.put("puff_state", field(net.minecraft.world.entity.animal.fish.Pufferfish.class, "PUFF_STATE"));
    fields.put("tropical_fish_variant", field(net.minecraft.world.entity.animal.fish.TropicalFish.class, "DATA_ID_TYPE_VARIANT"));
    fields.put("salmon_type", field(net.minecraft.world.entity.animal.fish.Salmon.class, "DATA_TYPE"));
    fields.put("glow_squid_dark_ticks", field(net.minecraft.world.entity.animal.squid.GlowSquid.class, "DATA_DARK_TICKS_REMAINING"));
    fields.put("dolphin_got_fish", field(net.minecraft.world.entity.animal.dolphin.Dolphin.class, "GOT_FISH"));
    fields.put("dolphin_moistness", field(net.minecraft.world.entity.animal.dolphin.Dolphin.class, "MOISTNESS_LEVEL"));
    fields.put("turtle_has_egg", field(net.minecraft.world.entity.animal.turtle.Turtle.class, "HAS_EGG"));
    fields.put("turtle_laying_egg", field(net.minecraft.world.entity.animal.turtle.Turtle.class, "LAYING_EGG"));
    fields.put("axolotl_variant", field(net.minecraft.world.entity.animal.axolotl.Axolotl.class, "DATA_VARIANT"));
    fields.put("axolotl_playing_dead", field(net.minecraft.world.entity.animal.axolotl.Axolotl.class, "DATA_PLAYING_DEAD"));
    fields.put("axolotl_from_bucket", field(net.minecraft.world.entity.animal.axolotl.Axolotl.class, "FROM_BUCKET"));
    fields.put("goat_screaming", field(net.minecraft.world.entity.animal.goat.Goat.class, "DATA_IS_SCREAMING_GOAT"));
    fields.put("goat_left_horn", field(net.minecraft.world.entity.animal.goat.Goat.class, "DATA_HAS_LEFT_HORN"));
    fields.put("goat_right_horn", field(net.minecraft.world.entity.animal.goat.Goat.class, "DATA_HAS_RIGHT_HORN"));
    fields.put("frog_variant", field(net.minecraft.world.entity.animal.frog.Frog.class, "DATA_VARIANT_ID"));
    fields.put("tadpole_age_locked", field(net.minecraft.world.entity.animal.frog.Tadpole.class, "AGE_LOCKED"));
    fields.put("frog_tongue_target", field(net.minecraft.world.entity.animal.frog.Frog.class, "DATA_TONGUE_TARGET_ID"));
    fields.put("armadillo_state", field(net.minecraft.world.entity.animal.armadillo.Armadillo.class, "ARMADILLO_STATE"));
    fields.put("warden_anger", field(net.minecraft.world.entity.monster.warden.Warden.class, "CLIENT_ANGER_LEVEL"));
    fields.put("allay_dancing", field(net.minecraft.world.entity.animal.allay.Allay.class, "DATA_DANCING"));
    fields.put("allay_can_duplicate", field(net.minecraft.world.entity.animal.allay.Allay.class, "DATA_CAN_DUPLICATE"));
    var wither = net.minecraft.world.entity.boss.wither.WitherBoss.class;
    fields.put("wither_target_a", field(wither, "DATA_TARGET_A")); fields.put("wither_target_b", field(wither, "DATA_TARGET_B"));
    fields.put("wither_target_c", field(wither, "DATA_TARGET_C")); fields.put("wither_invulnerable", field(wither, "DATA_ID_INV"));
    fields.put("wither_skull_dangerous", field(net.minecraft.world.entity.projectile.hurtingprojectile.WitherSkull.class, "DATA_DANGEROUS"));
    fields.put("bee_flags", field(net.minecraft.world.entity.animal.bee.Bee.class, "DATA_FLAGS_ID"));
    fields.put("bee_anger_end_time", field(net.minecraft.world.entity.animal.bee.Bee.class, "DATA_ANGER_END_TIME"));
    // VMC-043m6: sulfur cubes.
    fields.put("sulfur_cube_max_fuse", field(net.minecraft.world.entity.monster.cubemob.SulfurCube.class, "MAX_FUSE"));
    fields.put("sulfur_cube_from_bucket", field(net.minecraft.world.entity.monster.cubemob.SulfurCube.class, "FROM_BUCKET"));
    fields.put("sniffer_state", field(net.minecraft.world.entity.animal.sniffer.Sniffer.class, "DATA_STATE"));
    fields.put("sniffer_drop_seed_at_tick", field(net.minecraft.world.entity.animal.sniffer.Sniffer.class, "DATA_DROP_SEED_AT_TICK"));
    fields.put("creaking_can_move", field(net.minecraft.world.entity.monster.creaking.Creaking.class, "CAN_MOVE"));
    fields.put("creaking_active", field(net.minecraft.world.entity.monster.creaking.Creaking.class, "IS_ACTIVE"));
    fields.put("creaking_tearing_down", field(net.minecraft.world.entity.monster.creaking.Creaking.class, "IS_TEARING_DOWN"));
    fields.put("creaking_home", field(net.minecraft.world.entity.monster.creaking.Creaking.class, "HOME_POS"));
    fields.put("guardian_moving", field(net.minecraft.world.entity.monster.Guardian.class, "DATA_ID_MOVING"));
    fields.put("guardian_attack_target", field(net.minecraft.world.entity.monster.Guardian.class, "DATA_ID_ATTACK_TARGET"));
    fields.put("bat_flags", field(net.minecraft.world.entity.ambient.Bat.class, "DATA_ID_FLAGS"));
    // VMC-043c: farm animals.
    fields.put("age_locked", field(net.minecraft.world.entity.AgeableMob.class, "AGE_LOCKED"));
    fields.put("cow_variant", field(net.minecraft.world.entity.animal.cow.Cow.class, "DATA_VARIANT_ID"));
    fields.put("cow_sound_variant", field(net.minecraft.world.entity.animal.cow.Cow.class, "DATA_SOUND_VARIANT_ID"));
    fields.put("mooshroom_type", field(net.minecraft.world.entity.animal.cow.MushroomCow.class, "DATA_TYPE"));
    fields.put("pig_boost_time", field(net.minecraft.world.entity.animal.pig.Pig.class, "DATA_BOOST_TIME"));
    fields.put("pig_variant", field(net.minecraft.world.entity.animal.pig.Pig.class, "DATA_VARIANT_ID"));
    fields.put("pig_sound_variant", field(net.minecraft.world.entity.animal.pig.Pig.class, "DATA_SOUND_VARIANT_ID"));
    fields.put("chicken_variant", field(net.minecraft.world.entity.animal.chicken.Chicken.class, "DATA_VARIANT_ID"));
    fields.put("chicken_sound_variant", field(net.minecraft.world.entity.animal.chicken.Chicken.class, "DATA_SOUND_VARIANT_ID"));
    fields.put("sheep_wool", field(net.minecraft.world.entity.animal.sheep.Sheep.class, "DATA_WOOL_ID"));
    fields.put("rabbit_type", field(net.minecraft.world.entity.animal.rabbit.Rabbit.class, "DATA_TYPE_ID"));
    // VMC-044a: villagers, iron golems, cats.
    fields.put("villager_unhappy", field(net.minecraft.world.entity.npc.villager.AbstractVillager.class, "DATA_UNHAPPY_COUNTER"));
    fields.put("villager_data", field(net.minecraft.world.entity.npc.villager.Villager.class, "DATA_VILLAGER_DATA"));
    fields.put("villager_data_finalized", field(net.minecraft.world.entity.npc.villager.Villager.class, "DATA_VILLAGER_DATA_FINALIZED"));
    fields.put("copper_golem_weather", field(net.minecraft.world.entity.animal.golem.CopperGolem.class, "DATA_WEATHER_STATE"));
    fields.put("copper_golem_state", field(net.minecraft.world.entity.animal.golem.CopperGolem.class, "COPPER_GOLEM_STATE"));
    fields.put("snow_golem_flags", field(net.minecraft.world.entity.animal.golem.SnowGolem.class, "DATA_PUMPKIN_ID"));
    fields.put("iron_golem_flags", field(net.minecraft.world.entity.animal.golem.IronGolem.class, "DATA_FLAGS_ID"));
    fields.put("tamable_flags", field(net.minecraft.world.entity.TamableAnimal.class, "DATA_FLAGS_ID"));
    fields.put("tamable_owner", field(net.minecraft.world.entity.TamableAnimal.class, "DATA_OWNERUUID_ID"));
    // VMC-043g: wolves.
    fields.put("wolf_interested", field(net.minecraft.world.entity.animal.wolf.Wolf.class, "DATA_INTERESTED_ID"));
    fields.put("wolf_collar_color", field(net.minecraft.world.entity.animal.wolf.Wolf.class, "DATA_COLLAR_COLOR"));
    fields.put("wolf_anger_end_time", field(net.minecraft.world.entity.animal.wolf.Wolf.class, "DATA_ANGER_END_TIME"));
    fields.put("wolf_variant", field(net.minecraft.world.entity.animal.wolf.Wolf.class, "DATA_VARIANT_ID"));
    fields.put("wolf_sound_variant", field(net.minecraft.world.entity.animal.wolf.Wolf.class, "DATA_SOUND_VARIANT_ID"));
    // VMC-046c1: horses and llamas.
    fields.put("horse_flags", field(net.minecraft.world.entity.animal.equine.AbstractHorse.class, "DATA_ID_FLAGS"));
    fields.put("horse_variant", field(net.minecraft.world.entity.animal.equine.Horse.class, "DATA_ID_TYPE_VARIANT"));
    fields.put("horse_chest", field(net.minecraft.world.entity.animal.equine.AbstractChestedHorse.class, "DATA_ID_CHEST"));
    fields.put("llama_strength", field(net.minecraft.world.entity.animal.equine.Llama.class, "DATA_STRENGTH_ID"));
    fields.put("llama_variant", field(net.minecraft.world.entity.animal.equine.Llama.class, "DATA_VARIANT_ID"));
    // VMC-046d2: camels.
    fields.put("camel_dash", field(net.minecraft.world.entity.animal.camel.Camel.class, "DASH"));
    fields.put("camel_last_pose_change_tick", field(net.minecraft.world.entity.animal.camel.Camel.class, "LAST_POSE_CHANGE_TICK"));
    // VMC-046d3: nautiluses.
    fields.put("nautilus_dash", field(net.minecraft.world.entity.animal.nautilus.AbstractNautilus.class, "DASH"));
    fields.put("zombie_nautilus_variant", field(net.minecraft.world.entity.animal.nautilus.ZombieNautilus.class, "DATA_VARIANT_ID"));
    // VMC-046d4: happy ghasts.
    fields.put("happy_ghast_is_leash_holder", field(net.minecraft.world.entity.animal.happyghast.HappyGhast.class, "IS_LEASH_HOLDER"));
    fields.put("happy_ghast_stays_still", field(net.minecraft.world.entity.animal.happyghast.HappyGhast.class, "STAYS_STILL"));
    fields.put("cat_variant", field(net.minecraft.world.entity.animal.feline.Cat.class, "DATA_VARIANT_ID"));
    fields.put("cat_lying", field(net.minecraft.world.entity.animal.feline.Cat.class, "IS_LYING"));
    fields.put("cat_relax_state_one", field(net.minecraft.world.entity.animal.feline.Cat.class, "RELAX_STATE_ONE"));
    fields.put("cat_collar_color", field(net.minecraft.world.entity.animal.feline.Cat.class, "DATA_COLLAR_COLOR"));
    fields.put("cat_sound_variant", field(net.minecraft.world.entity.animal.feline.Cat.class, "DATA_SOUND_VARIANT_ID"));
    // VMC-043h: ocelots, parrots, and a player's shoulders.
    fields.put("ocelot_trusting", field(net.minecraft.world.entity.animal.feline.Ocelot.class, "DATA_TRUSTING"));
    fields.put("parrot_variant", field(net.minecraft.world.entity.animal.parrot.Parrot.class, "DATA_VARIANT_ID"));
    fields.put("main_hand", field(net.minecraft.world.entity.Avatar.class, "DATA_PLAYER_MAIN_HAND"));
    fields.put("skin_parts", field(net.minecraft.world.entity.Avatar.class, "DATA_PLAYER_MODE_CUSTOMISATION"));
    fields.put("shoulder_left", field(net.minecraft.world.entity.player.Player.class, "DATA_SHOULDER_PARROT_LEFT"));
    fields.put("shoulder_right", field(net.minecraft.world.entity.player.Player.class, "DATA_SHOULDER_PARROT_RIGHT"));
    // VMC-043i: foxes, pandas and polar bears.
    fields.put("fox_type", field(net.minecraft.world.entity.animal.fox.Fox.class, "DATA_TYPE_ID"));
    fields.put("fox_flags", field(net.minecraft.world.entity.animal.fox.Fox.class, "DATA_FLAGS_ID"));
    fields.put("fox_trusted_0", field(net.minecraft.world.entity.animal.fox.Fox.class, "DATA_TRUSTED_ID_0"));
    fields.put("fox_trusted_1", field(net.minecraft.world.entity.animal.fox.Fox.class, "DATA_TRUSTED_ID_1"));
    fields.put("panda_unhappy", field(net.minecraft.world.entity.animal.panda.Panda.class, "UNHAPPY_COUNTER"));
    fields.put("panda_sneeze", field(net.minecraft.world.entity.animal.panda.Panda.class, "SNEEZE_COUNTER"));
    fields.put("panda_eat", field(net.minecraft.world.entity.animal.panda.Panda.class, "EAT_COUNTER"));
    fields.put("panda_main_gene", field(net.minecraft.world.entity.animal.panda.Panda.class, "MAIN_GENE_ID"));
    fields.put("panda_hidden_gene", field(net.minecraft.world.entity.animal.panda.Panda.class, "HIDDEN_GENE_ID"));
    fields.put("panda_flags", field(net.minecraft.world.entity.animal.panda.Panda.class, "DATA_ID_FLAGS"));
    fields.put("polar_bear_standing", field(net.minecraft.world.entity.animal.polarbear.PolarBear.class, "DATA_STANDING_ID"));
    // VMC-045a1: a crystal's beam and bottom plate.
    fields.put("crystal_beam", field(net.minecraft.world.entity.boss.enderdragon.EndCrystal.class, "DATA_BEAM_TARGET"));
    fields.put("vehicle_hurt", field(net.minecraft.world.entity.vehicle.VehicleEntity.class, "DATA_ID_HURT"));
    fields.put("vehicle_hurt_dir", field(net.minecraft.world.entity.vehicle.VehicleEntity.class, "DATA_ID_HURTDIR"));
    fields.put("vehicle_damage", field(net.minecraft.world.entity.vehicle.VehicleEntity.class, "DATA_ID_DAMAGE"));
    fields.put("boat_paddle_left", field(net.minecraft.world.entity.vehicle.boat.AbstractBoat.class, "DATA_ID_PADDLE_LEFT"));
    fields.put("boat_paddle_right", field(net.minecraft.world.entity.vehicle.boat.AbstractBoat.class, "DATA_ID_PADDLE_RIGHT"));
    fields.put("boat_bubble_time", field(net.minecraft.world.entity.vehicle.boat.AbstractBoat.class, "DATA_ID_BUBBLE_TIME"));
    // VMC-046b2: the block a minecart shows, how high, and a furnace's fire.
    fields.put("cart_display", field(net.minecraft.world.entity.vehicle.minecart.AbstractMinecart.class, "DATA_ID_CUSTOM_DISPLAY_BLOCK"));
    fields.put("cart_offset", field(net.minecraft.world.entity.vehicle.minecart.AbstractMinecart.class, "DATA_ID_DISPLAY_OFFSET"));
    fields.put("furnace_cart_fuel", field(net.minecraft.world.entity.vehicle.minecart.MinecartFurnace.class, "DATA_ID_FUEL"));
    // VMC-046b3: a command block minecart's command and what it said last.
    fields.put("cart_command", field(net.minecraft.world.entity.vehicle.minecart.MinecartCommandBlock.class, "DATA_ID_COMMAND_NAME"));
    fields.put("cart_command_output", field(net.minecraft.world.entity.vehicle.minecart.MinecartCommandBlock.class, "DATA_ID_LAST_OUTPUT"));
    fields.put("crystal_bottom", field(net.minecraft.world.entity.boss.enderdragon.EndCrystal.class, "DATA_SHOW_BOTTOM"));
    fields.put("dragon_phase", field(net.minecraft.world.entity.boss.enderdragon.EnderDragon.class, "DATA_PHASE"));
    // VMC-051c: hanging entities, armour stands, displays and interactions.
    fields.put("cushion_color", field(net.minecraft.world.entity.decoration.Cushion.class, "DATA_COLOR"));
    fields.put("hanging_direction", field(net.minecraft.world.entity.decoration.HangingEntity.class, "DATA_DIRECTION"));
    fields.put("frame_item", field(net.minecraft.world.entity.decoration.ItemFrame.class, "DATA_ITEM"));
    fields.put("frame_rotation", field(net.minecraft.world.entity.decoration.ItemFrame.class, "DATA_ROTATION"));
    fields.put("painting_variant", field(net.minecraft.world.entity.decoration.painting.Painting.class, "DATA_PAINTING_VARIANT_ID"));
    fields.put("stand_flags", field(net.minecraft.world.entity.decoration.ArmorStand.class, "DATA_CLIENT_FLAGS"));
    fields.put("stand_head", field(net.minecraft.world.entity.decoration.ArmorStand.class, "DATA_HEAD_POSE"));
    fields.put("stand_body", field(net.minecraft.world.entity.decoration.ArmorStand.class, "DATA_BODY_POSE"));
    fields.put("stand_left_arm", field(net.minecraft.world.entity.decoration.ArmorStand.class, "DATA_LEFT_ARM_POSE"));
    fields.put("stand_right_arm", field(net.minecraft.world.entity.decoration.ArmorStand.class, "DATA_RIGHT_ARM_POSE"));
    fields.put("stand_left_leg", field(net.minecraft.world.entity.decoration.ArmorStand.class, "DATA_LEFT_LEG_POSE"));
    fields.put("stand_right_leg", field(net.minecraft.world.entity.decoration.ArmorStand.class, "DATA_RIGHT_LEG_POSE"));
    // VMC-053r6: mannequins.
    fields.put("mannequin_profile", field(net.minecraft.world.entity.decoration.Mannequin.class, "DATA_PROFILE"));
    fields.put("mannequin_immovable", field(net.minecraft.world.entity.decoration.Mannequin.class, "DATA_IMMOVABLE"));
    fields.put("mannequin_description", field(net.minecraft.world.entity.decoration.Mannequin.class, "DATA_DESCRIPTION"));
    fields.put("display_start", field(net.minecraft.world.entity.Display.class, "DATA_TRANSFORMATION_INTERPOLATION_START_DELTA_TICKS_ID"));
    fields.put("display_duration", field(net.minecraft.world.entity.Display.class, "DATA_TRANSFORMATION_INTERPOLATION_DURATION_ID"));
    fields.put("display_teleport", field(net.minecraft.world.entity.Display.class, "DATA_POS_ROT_INTERPOLATION_DURATION_ID"));
    fields.put("display_translation", field(net.minecraft.world.entity.Display.class, "DATA_TRANSLATION_ID"));
    fields.put("display_scale", field(net.minecraft.world.entity.Display.class, "DATA_SCALE_ID"));
    fields.put("display_left_rotation", field(net.minecraft.world.entity.Display.class, "DATA_LEFT_ROTATION_ID"));
    fields.put("display_right_rotation", field(net.minecraft.world.entity.Display.class, "DATA_RIGHT_ROTATION_ID"));
    fields.put("display_billboard", field(net.minecraft.world.entity.Display.class, "DATA_BILLBOARD_RENDER_CONSTRAINTS_ID"));
    fields.put("display_brightness", field(net.minecraft.world.entity.Display.class, "DATA_BRIGHTNESS_OVERRIDE_ID"));
    fields.put("display_view_range", field(net.minecraft.world.entity.Display.class, "DATA_VIEW_RANGE_ID"));
    fields.put("display_shadow_radius", field(net.minecraft.world.entity.Display.class, "DATA_SHADOW_RADIUS_ID"));
    fields.put("display_shadow_strength", field(net.minecraft.world.entity.Display.class, "DATA_SHADOW_STRENGTH_ID"));
    fields.put("display_width", field(net.minecraft.world.entity.Display.class, "DATA_WIDTH_ID"));
    fields.put("display_height", field(net.minecraft.world.entity.Display.class, "DATA_HEIGHT_ID"));
    fields.put("display_glow_color", field(net.minecraft.world.entity.Display.class, "DATA_GLOW_COLOR_OVERRIDE_ID"));
    fields.put("display_block_state", field(net.minecraft.world.entity.Display.BlockDisplay.class, "DATA_BLOCK_STATE_ID"));
    fields.put("display_item", field(net.minecraft.world.entity.Display.ItemDisplay.class, "DATA_ITEM_STACK_ID"));
    fields.put("display_item_context", field(net.minecraft.world.entity.Display.ItemDisplay.class, "DATA_ITEM_DISPLAY_ID"));
    fields.put("display_text", field(net.minecraft.world.entity.Display.TextDisplay.class, "DATA_TEXT_ID"));
    fields.put("display_line_width", field(net.minecraft.world.entity.Display.TextDisplay.class, "DATA_LINE_WIDTH_ID"));
    fields.put("display_background", field(net.minecraft.world.entity.Display.TextDisplay.class, "DATA_BACKGROUND_COLOR_ID"));
    fields.put("display_text_opacity", field(net.minecraft.world.entity.Display.TextDisplay.class, "DATA_TEXT_OPACITY_ID"));
    fields.put("display_text_flags", field(net.minecraft.world.entity.Display.TextDisplay.class, "DATA_STYLE_FLAGS_ID"));
    fields.put("interaction_width", field(net.minecraft.world.entity.Interaction.class, "DATA_WIDTH_ID"));
    fields.put("interaction_height", field(net.minecraft.world.entity.Interaction.class, "DATA_HEIGHT_ID"));
    fields.put("interaction_response", field(net.minecraft.world.entity.Interaction.class, "DATA_RESPONSE_ID"));
    var version = SharedConstants.getCurrentVersion();
    var out = new LinkedHashMap<String,Object>();
    out.put("version", version.id()); out.put("data_version", version.dataVersion().version());
    out.put("protocol", version.protocolVersion()); out.put("server_sha1", VersionMetadata.serverSha1());
    out.put("serializers", serializers); out.put("fields", fields);
    out.put("categories", categories); out.put("types", types);
    return out;
  }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    if (args[0].equals("facts")) {
      Files.writeString(Path.of(args[1]), new GsonBuilder().serializeNulls().setPrettyPrinting().create().toJson(facts()) + "\n");
      return;
    }
    var lookup = VanillaRegistries.createWorldLookup();
    BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup).forEach(p -> p.apply());
    registries = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY).freeze();
    itemType = BuiltInRegistries.ENTITY_TYPE.getOrThrow(ResourceKey.create(Registries.ENTITY_TYPE,Identifier.parse("minecraft:item"))).value();
    if (args[0].equals("generate")) {
      var vectors = new ArrayList<Map<String,Object>>();
      velocities().forEach((name,v) -> vectors.add(Map.of("name",name,"source",vector(v),"wire",velocity(v),"decoded",vector(decodeVelocity(velocity(v))))));
      var messages = new ArrayList<Map<String,Object>>();
      packets().forEach((name,p) -> messages.add(Map.of("name",name,"wire",packet(p))));
      Files.writeString(Path.of(args[1]),new Gson().toJson(Map.of("velocities",vectors,"packets",messages)));
    } else {
      var fixtures = JsonParser.parseString(Files.readString(Path.of(args[1]))).getAsJsonObject();
      var expectedVelocities = velocities(); var expectedPackets = packets();
      var vectors = fixtures.getAsJsonArray("velocities"); var messages = fixtures.getAsJsonArray("packets");
      if (vectors.size()!=expectedVelocities.size() || messages.size()!=expectedPackets.size()) throw new AssertionError("Missing entity fixtures");
      for (var entry : vectors) {
        var v=entry.getAsJsonObject(); var name=v.get("name").getAsString();
        String expected=velocity(expectedVelocities.get(name)), actual=v.get("wire").getAsString();
        if (!expected.equals(actual) || !decodeVelocity(actual).equals(vector(v.getAsJsonArray("decoded")))) throw new AssertionError("Velocity differs: "+name);
      }
      for (var entry : messages) {
        var p=entry.getAsJsonObject(); var name=p.get("name").getAsString();
        String expected=packet(expectedPackets.get(name)), actual=p.get("wire").getAsString();
        // Component patch entry ordering is not canonical; compare typed values
        // and exact patch contents after Mojang decoding for metadata packets.
        if (!(expectedPackets.get(name) instanceof ClientboundSetEntityDataPacket) && !expected.equals(actual))
          throw new AssertionError("Packet bytes differ: "+name);
        decodePacket(actual,expectedPackets.get(name));
      }
      System.out.println("PASS: Mojang verified "+vectors.size()+" packed velocities and "+messages.size()+" complete item entity packets, including metadata, float32 angles, motion, pickup and removal.");
    }
  }
}
