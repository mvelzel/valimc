import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.core.particles.VibrationParticleOption;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.level.ServerChunkCache;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.server.level.ServerPlayerGameMode;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.util.RandomSource;
import net.minecraft.world.Difficulty;
import net.minecraft.world.effect.MobEffectInstance;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EntityTypes;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.monster.warden.WardenSpawnTracker;
import net.minecraft.world.item.DyeColor;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.GameType;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.gameevent.*;
import net.minecraft.world.level.gameevent.vibrations.VibrationSystem;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.material.Fluid;
import net.minecraft.world.phys.Vec3;
import net.minecraft.world.ticks.LevelChunkTicks;
import net.minecraft.world.ticks.LevelTicks;

/**
 * Game events and vibrations (VMC-051e), from the pinned version. Three modes:
 *
 * - `facts OUT`: the game events in registry order with their frequencies, how far they reach and
 *   the tags they are in (bits: vibrations, shrieker, warden and allay can listen, ignored of a
 *   sneaking entity), and the pitch amethyst resonates in by frequency (float bits).
 * - `scenes OUT [SCENES [SEED]]`: sensors, calibrated sensors, shriekers, wool, amethyst and the
 *   redstone that listens to them, over PistonOracle's probe level (its scheduled ticks and block
 *   entities), across chunk and section lines. Each tick applies its actions (a set cell; an event
 *   from nobody, a player, a sneaking one, a spectator or a wool item, with or without a block; a
 *   step onto a cell), then runs the due block and fluid ticks and the block entities. Per tick
 *   the cell writes and the events in order: level events, -6 a sound (amethyst's with its pitch
 *   bits), -7 a vibration's particle with its travel time, -8 darkness for the player, -9 a game
 *   event the blocks raised (its registry id), -10 a player who avoided a vibration, and the player's warnings after it.
 * - `spread OUT [SCENES [SEED]]`: catalysts' charges spreading through caves, over WildOracle's
 *   probe level, in its format (`charge`: experience a catalyst takes in at a cell).
 *
 * Usage: VibrationOracle (facts|scenes|spread) OUT [SCENES [SEED]]
 */
public class VibrationOracle {
  static Block wool(){return Blocks.WOOL.pick(DyeColor.WHITE);}
  // The scenes stand in the air over a flat world.
  static final int FLOOR=60,HIGH=100,MIN_X=120,MAX_X=136,MIN_Z=-8,MAX_Z=8,TICKS=240;

  static class Chunks extends ServerChunkCache {
    LevelChunk any;
    private Chunks(){super(null,null,null,null,null,null,0,0,false,null);}
    @Override public LevelChunk getChunkNow(int x,int z){return any;}
  }

  /** A player of whom only what listeners ask exists. */
  static class Hearer extends ServerPlayer {
    boolean sneaking,spectating;Vec3 at;JsonArray events;MobEffectInstance dark;WardenSpawnTracker warnings;UUID id;
    private Hearer(){super(null,null,null,null);}
    @Override public UUID getUUID(){return id;}
    @Override public boolean isSpectator(){return spectating;}
    @Override public boolean isSteppingCarefully(){return sneaking;}
    @Override public boolean isAlive(){return true;}
    @Override public Vec3 position(){return at;}
    @Override public WardenSpawnTracker getWardenSpawnTracker(){return warnings;}
    @Override public boolean hasEffect(Holder<net.minecraft.world.effect.MobEffect> effect){return dark!=null;}
    @Override public MobEffectInstance getEffect(Holder<net.minecraft.world.effect.MobEffect> effect){return dark;}
    @Override public boolean addEffect(MobEffectInstance effect,Entity source){
      dark=effect;events.add(FluidOracle.row(BlockPos.containing(at),-8,effect.getDuration()));return true;
    }
    @Override public net.minecraft.world.entity.EntityType<?> getType(){return EntityTypes.PLAYER;}
    @Override public LivingEntity getControllingPassenger(){return null;}
  }

  /** Hears which criteria a player's deeds reach. */
  static class Deeds extends net.minecraft.server.PlayerAdvancements {
    Hearer player;
    private Deeds(){super(null,null,null,null,null);}
    @Override public <T extends net.minecraft.advancements.CriterionTriggerInstance> Map<TriggerInstanceKey,T> getTriggerMapForType(net.minecraft.advancements.triggers.CriterionTrigger<T> type){
      player.events.add(FluidOracle.row(BlockPos.ZERO,-10,0));return null;
    }
  }

  /** A dropped stack, wool or not. */
  static class Dropped extends net.minecraft.world.entity.item.ItemEntity {
    boolean wool;UUID id;
    private Dropped(){super(null,null);}
    @Override public UUID getUUID(){return id;}
    @Override public boolean isSpectator(){return false;}
    @Override public boolean isSteppingCarefully(){return false;}
    @Override public boolean dampensVibrations(){return wool;}
    @Override public Entity getOwner(){return null;}
    @Override public LivingEntity getControllingPassenger(){return null;}
  }

  static class Probe extends PistonOracle.Probe {
    Chunks chunks;List<GameEventListener.Provider<?>> listeners;Difficulty difficulty;List<Object[]> avoided;
    Probe(){super();}
    @Override public ServerChunkCache getChunkSource(){return chunks;}
    @Override public boolean shouldTickBlocksAt(long pos){return true;}
    @Override public Difficulty getDifficulty(){return difficulty;}
    @Override public <T extends Entity> List<T> getEntitiesOfClass(Class<T> kind,net.minecraft.world.phys.AABB box){return List.of();}
    @Override public <T extends ParticleOptions> int sendParticles(T particle,double x,double y,double z,int count,double dx,double dy,double dz,double speed){
      if(particle instanceof VibrationParticleOption vibration)events.add(FluidOracle.row(BlockPos.containing(x,y,z),-7,vibration.getArrivalInTicks()));
      return 1;
    }
    @Override public void playSeededSound(Entity except,double x,double y,double z,Holder<SoundEvent> sound,SoundSource source,float volume,float pitch,long seed){
      var name=sound.value().location().getPath();
      // Where a warden answers from, and how a sensor clicks, the level random says.
      if(name.startsWith("entity.warden")){events.add(FluidOracle.row(BlockPos.ZERO,-6,BuiltInRegistries.SOUND_EVENT.getId(sound.value()),0));return;}
      events.add(FluidOracle.row(BlockPos.containing(x,y,z),-6,BuiltInRegistries.SOUND_EVENT.getId(sound.value()),name.contains("resonate")?Float.floatToIntBits(pitch):0));
    }
    boolean outside;
    @Override public void gameEvent(Entity source,Holder<GameEvent> event,BlockPos pos){gameEvent(event,Vec3.atCenterOf(pos),new GameEvent.Context(source,null));}
    @Override public void gameEvent(Holder<GameEvent> event,Vec3 at,GameEvent.Context context){
      if(!outside)events.add(FluidOracle.row(BlockPos.containing(at),-9,BuiltInRegistries.GAME_EVENT.getId(event.value())));
      var center=BlockPos.containing(at);
      for(var entity:List.copyOf(entities.values()))if(entity instanceof GameEventListener.Provider<?> provider){
        var listener=provider.getListener();int radius=listener.getListenerRadius();
        if(entity.getBlockPos().distSqr(center)<=radius*radius)listener.handleGameEvent(this,event,context,at);
      }
    }
  }

  public static void main(String[] args)throws Exception{
    switch(args[0]){
      case "facts"->facts(args[1]);
      case "scenes"->scenes(args[1],args.length>2?Integer.parseInt(args[2]):90,args.length>3?Long.parseLong(args[3]):51_001L);
      case "spread"->spread(args[1],args.length>2?Integer.parseInt(args[2]):40,args.length>3?Long.parseLong(args[3]):51_002L);
      default->throw new IllegalArgumentException(args[0]);
    }
  }

  static void facts(String out)throws Exception{
    FluidOracle.probe(0);bind(BuiltInRegistries.GAME_EVENT);
    var events=new JsonArray();int heard=0;
    var tags=List.of(net.minecraft.tags.GameEventTags.VIBRATIONS,net.minecraft.tags.GameEventTags.SHRIEKER_CAN_LISTEN,net.minecraft.tags.GameEventTags.WARDEN_CAN_LISTEN,
        net.minecraft.tags.GameEventTags.ALLAY_CAN_LISTEN,net.minecraft.tags.GameEventTags.IGNORE_VIBRATIONS_SNEAKING);
    for(var event:BuiltInRegistries.GAME_EVENT){
      var holder=BuiltInRegistries.GAME_EVENT.wrapAsHolder(event);var row=new JsonArray();int frequency=VibrationSystem.getGameEventFrequency(holder);
      if(frequency>0)heard++;
      row.add(holder.unwrapKey().orElseThrow().identifier().getPath());row.add(frequency);row.add(event.notificationRadius());
      int in=0;for(int i=0;i<tags.size();i++)if(holder.is(tags.get(i)))in|=1<<i;
      row.add(in);events.add(row);
    }
    var bend=SculkSensorBlock.class.getDeclaredField("RESONANCE_PITCH_BEND");bend.setAccessible(true);
    var pitches=new JsonArray();for(float pitch:(float[])bend.get(null))pitches.add(Float.floatToIntBits(pitch));
    if(heard<50)throw new AssertionError("thin facts: "+heard);
    var result=FluidOracle.stamped(Block.BLOCK_STATE_REGISTRY.size());result.remove("state_count");
    result.add("events",events);result.add("resonance",pitches);
    Files.writeString(Path.of(out),new Gson().toJson(result)+"\n");
    System.out.println("PASS: "+events.size()+" game events, "+heard+" of them with a frequency");
  }

  static BlockState state(Block block){return block.defaultBlockState();}
  @SafeVarargs static <T> T any(Random random,T... of){return of[random.nextInt(of.length)];}
  static Direction side(Random random){return Direction.from2DDataValue(random.nextInt(4));}

  /** What a listener's neighbourhood is made of. */
  static BlockState pick(Random r){
    int roll=r.nextInt(100);
    if(roll<16)return state(Blocks.SCULK_SENSOR);
    if(roll<28)return state(Blocks.CALIBRATED_SCULK_SENSOR).setValue(CalibratedSculkSensorBlock.FACING,side(r));
    if(roll<36)return state(Blocks.SCULK_SHRIEKER).setValue(SculkShriekerBlock.CAN_SUMMON,r.nextInt(4)!=0);
    if(roll<50)return state(any(r,wool(),Blocks.WOOL.pick(DyeColor.BLUE)));
    if(roll<62)return state(Blocks.AMETHYST_BLOCK);
    if(roll<76)return state(Blocks.REDSTONE_WIRE);
    if(roll<84)return state(Blocks.COMPARATOR).setValue(ComparatorBlock.FACING,side(r));
    if(roll<90)return state(Blocks.REDSTONE_LAMP);
    if(roll<94)return state(Blocks.STONE);
    if(roll<97)return state(Blocks.CARPET.pick(DyeColor.WHITE));
    return state(Blocks.REPEATER).setValue(RepeaterBlock.FACING,side(r));
  }

  static final Comparator<BlockPos> ORDER=Comparator.<BlockPos>comparingInt(p->p.getX()>>7).thenComparingInt(p->p.getZ()>>7)
      .thenComparingInt(BlockPos::getX).thenComparingInt(BlockPos::getY).thenComparingInt(BlockPos::getZ);

  static void scenes(String out,int count,long seed)throws Exception{
    var probe=(Probe)probe(Probe.class);var random=new Random(seed);var unsafe=StormOracle.unsafe();
    probe.chunks=(Chunks)unsafe.allocateInstance(Chunks.class);probe.chunks.any=(LevelChunk)unsafe.allocateInstance(LevelChunk.class);
    Method tickBlock=ServerLevel.class.getDeclaredMethod("tickBlock",BlockPos.class,Block.class);tickBlock.setAccessible(true);
    Method tickFluid=ServerLevel.class.getDeclaredMethod("tickFluid",BlockPos.class,Fluid.class);tickFluid.setAccessible(true);
    var levelRandom=Level.class.getDeclaredField("random");levelRandom.setAccessible(true);
    var hearer=(Hearer)unsafe.allocateInstance(Hearer.class);hearer.id=new UUID(1,1);
    var mode=(ServerPlayerGameMode)unsafe.allocateInstance(ServerPlayerGameMode.class);StormOracle.set(ServerPlayerGameMode.class,"gameModeForPlayer",mode,GameType.SURVIVAL);
    StormOracle.set(ServerPlayer.class,"gameMode",hearer,mode);
    var deeds=(Deeds)unsafe.allocateInstance(Deeds.class);deeds.player=hearer;StormOracle.set(ServerPlayer.class,"advancements",hearer,deeds);
    var item=(Dropped)unsafe.allocateInstance(Dropped.class);item.id=new UUID(2,2);hearer.setId(1);item.setId(2);StormOracle.set(Entity.class,"type",hearer,EntityTypes.PLAYER);StormOracle.set(Entity.class,"type",item,EntityTypes.ITEM);
    // Whether a vibration's source dampens is asked again as amethyst answers it.
    var woolly=(Dropped)unsafe.allocateInstance(Dropped.class);woolly.id=new UUID(3,3);woolly.wool=true;woolly.setId(3);StormOracle.set(Entity.class,"type",woolly,EntityTypes.ITEM);
    var players=ServerLevel.class.getDeclaredField("players");players.setAccessible(true);
    @SuppressWarnings("unchecked") var list=(List<ServerPlayer>)players.get(probe);list.add(hearer);
    var events=new ArrayList<Holder<GameEvent>>();for(var event:BuiltInRegistries.GAME_EVENT)events.add(BuiltInRegistries.GAME_EVENT.wrapAsHolder(event));
    var scenes=new JsonArray();var tally=new TreeMap<String,Integer>();
    for(int n=0;n<count;n++){
      boolean shrieks=n%3==2;
      probe.random=RandomSource.create(random.nextLong());levelRandom.set(probe,probe.random);
      probe.cells=new HashMap<>();probe.entities=new LinkedHashMap<>();probe.tickers.clear();probe.tickerAt.clear();probe.time=0;probe.subTick=0;
      probe.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);boolean wardens=n%9!=8;probe.rules.set(GameRules.SPAWN_WARDENS,wardens,null);
      probe.difficulty=n%7==5?Difficulty.PEACEFUL:Difficulty.NORMAL;
      probe.blockTicks=new LevelTicks<>(p->true);probe.fluidTicks=new LevelTicks<>(p->true);
      for(int cx=6;cx<=9;cx++)for(int cz=-2;cz<=1;cz++){probe.blockTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());probe.fluidTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());}
      hearer.warnings=new WardenSpawnTracker();hearer.dark=null;hearer.at=new Vec3(MIN_X+random.nextInt(16)+0.5,HIGH+7,MIN_Z+random.nextInt(16)+0.5);
      var cells=new JsonArray();
      for(int x=MIN_X-8;x<MAX_X+8;x++)for(int z=MIN_Z-8;z<MAX_Z+8;z++){
        var pos=new BlockPos(x,HIGH,z);probe.cells.put(pos,state(Blocks.STONE));cells.add(FluidOracle.row(pos,Block.getId(state(Blocks.STONE))));
      }
      // What the player stands on, over the rest.
      var perch=BlockPos.containing(hearer.at).below();probe.cells.put(perch,state(Blocks.STONE));cells.add(FluidOracle.row(perch,Block.getId(state(Blocks.STONE))));
      var actions=new TreeMap<Integer,List<JsonArray>>();var placed=new ArrayList<BlockPos>();
      int blocks=20+random.nextInt(50);
      for(int i=0;i<blocks;i++){
        var pos=new BlockPos(MIN_X+random.nextInt(16),HIGH+1+random.nextInt(random.nextInt(3)+1),MIN_Z+random.nextInt(16));var picked=pick(random);
        if(shrieks&&random.nextInt(3)==0)picked=state(Blocks.SCULK_SHRIEKER).setValue(SculkShriekerBlock.CAN_SUMMON,random.nextInt(4)!=0);
        int t=i<blocks-6?0:random.nextInt(TICKS/2)*2;placed.add(pos);
        // A diode on nothing would go at the first word of a sensor's block entity.
        if(picked.getBlock() instanceof DiodeBlock)act(actions,t,"set",pos.below(),Block.getId(state(Blocks.STONE)));
        act(actions,t,"set",pos,Block.getId(picked));
        // Amethyst answers what the sensor beside it heard, and a comparator reads it.
        if(picked.getBlock() instanceof SculkSensorBlock&&random.nextInt(2)==0){
          var way=side(random);var beside=pos.relative(way);placed.add(beside);
          act(actions,t,"set",beside.below(),Block.getId(state(Blocks.STONE)));
          act(actions,t,"set",beside,Block.getId(random.nextInt(3)==0?state(Blocks.COMPARATOR).setValue(ComparatorBlock.FACING,way.getOpposite()):state(Blocks.AMETHYST_BLOCK)));
        }
      }
      // One sensor stands in water that cannot leave, and clicks without a sound.
      var tub=new BlockPos(MIN_X-3,HIGH+1,MIN_Z+random.nextInt(16));
      for(var way:Direction.Plane.HORIZONTAL)act(actions,0,"set",tub.relative(way),Block.getId(state(Blocks.STONE)));
      act(actions,0,"set",tub,Block.getId(state(Blocks.SCULK_SENSOR).setValue(SculkSensorBlock.WATERLOGGED,true)));
      for(int i=0;i<8;i++){var pos=placed.get(random.nextInt(placed.size()));act(actions,40+random.nextInt(TICKS/2-20)*2,"set",pos,Block.getId(any(random,state(Blocks.AIR),state(Blocks.REDSTONE_BLOCK),state(Blocks.STONE),state(wool()))));}
      int emitted=shrieks?14:4+random.nextInt(60);
      for(int i=0;i<emitted;i++){
        int t=(shrieks?i*16+random.nextInt(12):2+random.nextInt(TICKS-2))|1;int kind=shrieks?1:random.nextInt(8);
        var event=events.get(random.nextInt(events.size()));
        while(random.nextInt(8)!=0&&!event.is(shrieks?net.minecraft.tags.GameEventTags.SHRIEKER_CAN_LISTEN:net.minecraft.tags.GameEventTags.VIBRATIONS))event=events.get(random.nextInt(events.size()));
        // Several at once compete for the sensors.
        for(int k=random.nextInt(3);k>=0;k--){
          var row=new JsonArray();row.add("emit");row.add(BuiltInRegistries.GAME_EVENT.getId(event.value()));
          row.add(MIN_X-4+random.nextDouble()*24);row.add(HIGH+random.nextInt(4)+(random.nextBoolean()?0.5:random.nextDouble()));row.add(MIN_Z-4+random.nextDouble()*24);
          row.add(kind);row.add(random.nextInt(6)==0?Block.getId(state(any(random,wool(),Blocks.STONE))):-1);
          actions.computeIfAbsent(t,x->new ArrayList<>()).add(row);
          event=events.get(random.nextInt(events.size()));
        }
      }
      for(int i=0;i<10;i++)act(actions,(2+random.nextInt(TICKS-2))|1,"step",placed.get(random.nextInt(placed.size())),0);
      var steps=new JsonArray();
      for(int t=0;t<TICKS;t++){
        // What players do between two ticks is of the game time of the last one.
        probe.time=t-1;probe.writes=new JsonArray();probe.events=new JsonArray();hearer.events=probe.events;
        for(var action:actions.getOrDefault(t,List.of()))switch(action.get(0).getAsString()){
          case "set"->probe.setBlock(at(action),Block.stateById(action.get(4).getAsInt()),Block.UPDATE_ALL);
          case "step"->{var pos=at(action);var there=probe.cell(pos);hearer.sneaking=hearer.spectating=false;var was=hearer.at;hearer.at=new Vec3(pos.getX()+0.5,pos.getY()+0.5,pos.getZ()+0.5);there.getBlock().stepOn(probe,pos,there,hearer);hearer.at=was;}
          default->{
            int kind=action.get(5).getAsInt();hearer.sneaking=kind==2;hearer.spectating=kind==3;
            Entity source=kind>=1&&kind<=3?hearer:kind==4?woolly:kind==5?item:null;int block=action.get(6).getAsInt();
            probe.outside=true;
            probe.gameEvent(events.get(action.get(1).getAsInt()),new Vec3(action.get(2).getAsDouble(),action.get(3).getAsDouble(),action.get(4).getAsDouble()),new GameEvent.Context(source,block<0?null:Block.stateById(block)));
            probe.outside=false;hearer.sneaking=hearer.spectating=false;
          }
        }
        probe.time=t;
        probe.blockTicks.tick(t,65536,(pos,block)->invoke(tickBlock,probe,pos,block));
        probe.fluidTicks.tick(t,65536,(pos,fluid)->invoke(tickFluid,probe,pos,fluid));
        // Vanilla ticks them in the order their chunks loaded; ValiMC by section and place.
        probe.tickers.sort(Comparator.comparing(k->k.entity==null?BlockPos.ZERO:k.entity.getBlockPos(),ORDER));
        probe.tickBlockEntities();
        hearer.warnings.tick();if(hearer.dark!=null)StormOracle.set(MobEffectInstance.class,"duration",hearer.dark,hearer.dark.getDuration()-1);
        for(var w:probe.writes){
          var written=Block.stateById(w.getAsJsonArray().get(3).getAsInt());
          if(written.getBlock() instanceof SculkSensorBlock&&SculkSensorBlock.getPhase(written)==SculkSensorPhase.ACTIVE)tally.merge(written.is(Blocks.SCULK_SENSOR)?"sensors":"calibrated sensors",1,Integer::sum);
          if(written.is(Blocks.COMPARATOR)&&written.getValue(ComparatorBlock.POWERED))tally.merge("comparators",1,Integer::sum);
        }
        for(var e:probe.events){
          var row=e.getAsJsonArray();int kind=row.get(3).getAsInt();
          if(kind==3007)tally.merge("shrieks",1,Integer::sum);if(kind==-8)tally.merge("darkened",1,Integer::sum);
          if(kind==-9)tally.merge(events.get(row.get(4).getAsInt()).unwrapKey().orElseThrow().identifier().getPath().replaceAll("_\\d+$",""),1,Integer::sum);
        }
        if(probe.writes.isEmpty()&&probe.events.isEmpty()&&!actions.containsKey(t))continue;
        var step=new JsonObject();step.addProperty("t",t);var acts=new JsonArray();actions.getOrDefault(t,List.of()).forEach(acts::add);step.add("actions",acts);
        step.add("writes",probe.writes);step.add("events",probe.events);step.addProperty("warnings",hearer.warnings.getWarningLevel());steps.add(step);
      }
      var row=new JsonObject();var player=new JsonArray();player.add(hearer.at.x);player.add(hearer.at.y);player.add(hearer.at.z);
      row.add("player",player);row.addProperty("wardens",wardens&&probe.difficulty!=Difficulty.PEACEFUL);row.add("cells",cells);row.add("steps",steps);scenes.add(row);
    }
    var result=new JsonObject();result.addProperty("ticks",TICKS);result.add("scenes",scenes);
    Files.writeString(Path.of(out),new Gson().toJson(result)+"\n");
    for(var entry:Map.of("sensors",300,"calibrated sensors",80,"comparators",20,"shrieks",60,"darkened",10,"resonate",80).entrySet())
      if(System.getProperty("valimc.tag_pack")==null&&count>=90&&tally.getOrDefault(entry.getKey(),0)<entry.getValue())throw new AssertionError("thin scenes: "+tally);
    System.out.println("PASS: "+count+" scenes of "+TICKS+" ticks: "+tally);
  }

  static void invoke(Method method,ServerLevel level,BlockPos pos,Object type){try{method.invoke(level,pos,type);}catch(Exception e){throw new RuntimeException(e);}}
  static BlockPos at(JsonArray action){return new BlockPos(action.get(1).getAsInt(),action.get(2).getAsInt(),action.get(3).getAsInt());}
  static void act(Map<Integer,List<JsonArray>> actions,int t,String kind,BlockPos pos,int value){
    var row=new JsonArray();row.add(kind);row.add(pos.getX());row.add(pos.getY());row.add(pos.getZ());row.add(value);actions.computeIfAbsent(t,k->new ArrayList<>()).add(row);
  }

  /** The jar's tags of a built-in registry, bound. */
  static <T> void bind(Registry<T> registry)throws Exception{
    try(var resources=new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))){
      var tags=net.minecraft.tags.TagLoader.loadTagsForRegistry(resources,registry.key(),(id,required)->registry.get(id));
      var memberships=new HashMap<Holder<T>,List<net.minecraft.tags.TagKey<T>>>();
      tags.forEach((tag,holders)->holders.forEach(holder->memberships.computeIfAbsent(holder,k->new ArrayList<>()).add(tag)));
      var bind=Holder.Reference.class.getDeclaredMethod("bindTags",Collection.class);bind.setAccessible(true);
      for(var entry:memberships.entrySet())bind.invoke(entry.getKey(),entry.getValue());
    }
  }

  /** `PistonOracle.probe` as one of `kind`. */
  static PistonOracle.Probe probe(Class<? extends PistonOracle.Probe> kind)throws Exception{
    FluidOracle.probe(0);
    bind(BuiltInRegistries.GAME_EVENT);bind(BuiltInRegistries.ENTITY_TYPE);
    var from=PistonOracle.probe();var unsafe=StormOracle.unsafe();var to=(PistonOracle.Probe)unsafe.allocateInstance(kind);
    for(Class<?> owner=PistonOracle.Probe.class;owner!=null;owner=owner.getSuperclass())for(var field:owner.getDeclaredFields()){
      if(Modifier.isStatic(field.getModifiers())||field.getType().isPrimitive())continue;
      field.setAccessible(true);var value=field.get(from);if(value!=null)unsafe.putObject(to,unsafe.objectFieldOffset(field),value);
    }
    var updater=Level.class.getDeclaredField("neighborUpdater");updater.setAccessible(true);updater.set(to,new net.minecraft.world.level.redstone.CollectingNeighborUpdater(to,1_000_000));
    return to;
  }

  static class Cave extends WildOracle.Probe {
    Cave(){super();}
    @Override public boolean shouldTickBlocksAt(long pos){return true;}
    @Override public List<Entity> getEntities(Entity except,net.minecraft.world.phys.AABB box,java.util.function.Predicate<? super Entity> filter){return List.of();}
  }

  static void spread(String out,int count,long seed)throws Exception{
    var probe=FluidOracle.probe(Cave.class,seed);var random=new Random(seed);
    probe.open=new int[StormOracle.WIDTH*StormOracle.DEPTH];probe.floor=FLOOR;probe.living=List.of();probe.fallen=new ArrayList<>();
    Method tickBlock=ServerLevel.class.getDeclaredMethod("tickBlock",BlockPos.class,Block.class);tickBlock.setAccessible(true);
    Method tickFluid=ServerLevel.class.getDeclaredMethod("tickFluid",BlockPos.class,Fluid.class);tickFluid.setAccessible(true);
    var levelRandom=Level.class.getDeclaredField("random");levelRandom.setAccessible(true);
    var plains=FluidOracle.PROBE_LOOKUP.lookupOrThrow(net.minecraft.core.registries.Registries.BIOME).getOrThrow(net.minecraft.resources.ResourceKey.create(net.minecraft.core.registries.Registries.BIOME,net.minecraft.resources.Identifier.parse("minecraft:plains")));
    probe.type=FluidOracle.PROBE_LOOKUP.lookupOrThrow(net.minecraft.core.registries.Registries.DIMENSION_TYPE).getOrThrow(net.minecraft.resources.ResourceKey.create(net.minecraft.core.registries.Registries.DIMENSION_TYPE,net.minecraft.resources.Identifier.parse("minecraft:overworld"))).value();
    probe.dimension=Level.OVERWORLD;var scenes=new JsonArray();var tally=new TreeMap<String,Integer>();
    for(int n=0;n<count;n++){
      long levelSeed=random.nextLong(),zoomSeed=random.nextLong();probe.random=RandomSource.create(levelSeed);levelRandom.set(probe,probe.random);
      probe.biomes=new net.minecraft.world.level.biome.BiomeManager((qx,qy,qz)->plains,zoomSeed);probe.blossoms=net.minecraft.util.TriState.DEFAULT;
      probe.attributes=net.minecraft.world.attribute.EnvironmentAttributeSystem.builder().addConstantLayer(probe.type.attributes()).build();
      probe.time=0;probe.subTick=0;probe.entityIds=0;probe.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);probe.difficulty=Difficulty.NORMAL;probe.radius=-1;probe.player=new Vec3(MIN_X,FLOOR+1,MIN_Z);
      probe.blockTicks=new LevelTicks<>(p->true);probe.fluidTicks=new LevelTicks<>(p->true);
      for(int cx=(MIN_X-24)>>4;cx<=(MAX_X+24)>>4;cx++)for(int cz=(MIN_Z-24)>>4;cz<=(MAX_Z+24)>>4;cz++){probe.blockTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());probe.fluidTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());}
      probe.cells=new HashMap<>();var s=new WildOracle.Scene(random,probe);
      var ground=new Block[]{Blocks.STONE,Blocks.STONE,Blocks.DEEPSLATE,Blocks.DIRT,Blocks.TUFF,Blocks.CLAY,Blocks.OAK_PLANKS,Blocks.GLASS,Blocks.SCULK,Blocks.COBBLESTONE};
      for(int x=MIN_X-24;x<MAX_X+24;x++)for(int z=MIN_Z-24;z<MAX_Z+24;z++){s.put(x,FLOOR-1,z,state(Blocks.STONE));s.put(x,FLOOR,z,s.any(ground));}
      for(int i=0;i<90;i++)s.put(s.x(),FLOOR+1+random.nextInt(3),s.z(),s.any(ground));
      for(int i=0;i<10;i++)s.put(s.x(),FLOOR+1,s.z(),s.any(state(Blocks.TORCH),state(Blocks.OAK_SLAB),state(Blocks.SNOW),state(Blocks.SHORT_GRASS),state(Blocks.OAK_FENCE)));
      if(n%4==1)for(int x=MIN_X+2;x<MIN_X+7;x++)for(int z=MIN_Z+2;z<MIN_Z+7;z++){s.put(x,FLOOR-1,z,state(Blocks.STONE));s.put(x,FLOOR,z,state(Blocks.WATER));}
      var spreaders=new LinkedHashMap<BlockPos,SculkSpreader>();var origins=new ArrayList<BlockPos>();
      for(int i=0;i<1+n%3;i++){var pos=new BlockPos(MIN_X+4+random.nextInt(8),FLOOR,MIN_Z+4+random.nextInt(8));s.put(pos,state(Blocks.SCULK_CATALYST));if(!origins.contains(pos)){origins.add(pos);spreaders.put(pos,SculkSpreader.createLevelSpreader());}}
      for(int i=0;i<14;i++){
        var origin=origins.get(random.nextInt(origins.size()));int dx=random.nextInt(9)-4,dz=random.nextInt(9)-4;
        s.act(random.nextInt(WildOracle.TICKS-60),"charge",origin.getX()+dx,FLOOR+1+random.nextInt(2),origin.getZ()+dz,any(random,1,3,5,5,10,20,50,1200),origins.indexOf(origin));
      }
      for(int i=0;i<12;i++){var pos=new BlockPos(s.x(),FLOOR+random.nextInt(2),s.z());if(!origins.contains(pos))s.set(random.nextInt(WildOracle.TICKS),pos,s.any(Blocks.STONE,Blocks.AIR,Blocks.OAK_PLANKS));}
      var steps=new JsonArray();var last=new HashMap<>(probe.cells);probe.relight(last.keySet());
      for(int t=0;t<WildOracle.TICKS;t++){
        probe.time=t;probe.writes=new JsonArray();probe.events=new JsonArray();var now=s.actions.getOrDefault(t,List.of());
        for(var action:now){
          var pos=at(action);
          if(action.get(0).getAsString().equals("set"))probe.setBlock(pos,Block.stateById(action.get(4).getAsInt()),Block.UPDATE_ALL);
          else spreaders.get(origins.get(action.get(5).getAsInt())).addCursors(pos,action.get(4).getAsInt());
        }
        probe.blockTicks.tick(t,65536,(pos,block)->FluidOracle.invoke(tickBlock,probe,pos,block));
        probe.fluidTicks.tick(t,65536,(pos,fluid)->FluidOracle.invoke(tickFluid,probe,pos,fluid));
        for(var entry:spreaders.entrySet())entry.getValue().updateCursors(probe,entry.getKey(),probe.random,true);
        var changed=new HashSet<BlockPos>();for(var w:probe.writes){var c=w.getAsJsonArray();changed.add(new BlockPos(c.get(0).getAsInt(),c.get(1).getAsInt(),c.get(2).getAsInt()));}
        for(var pos:changed){
          var old=last.getOrDefault(pos,state(Blocks.AIR));var written=probe.cell(pos);last.put(pos,written);
          if(old!=written&&written.getBlock() instanceof SculkBehaviour||written.is(Blocks.SCULK_SENSOR)||written.is(Blocks.SCULK_SHRIEKER))tally.merge(BuiltInRegistries.BLOCK.getKey(written.getBlock()).getPath(),1,Integer::sum);
        }
        for(var e:probe.events)if(e.getAsJsonArray().get(3).getAsInt()==3006)tally.merge("souls",1,Integer::sum);
        if(now.isEmpty()&&probe.writes.isEmpty()&&probe.events.isEmpty())continue;
        var step=new JsonObject();step.addProperty("t",t);var acts=new JsonArray();now.forEach(acts::add);step.add("actions",acts);step.add("items",new JsonArray());step.add("writes",probe.writes);step.add("events",probe.events);steps.add(step);
      }
      var row=new JsonObject();row.addProperty("seed",levelSeed);row.addProperty("zoom_seed",zoomSeed);row.addProperty("dimension","minecraft:overworld");
      row.addProperty("difficulty",2);row.addProperty("raining",false);row.addProperty("tnt_explodes",true);row.addProperty("spread_vines",true);row.addProperty("radius",-1);
      var player=new JsonArray();player.add(probe.player.x);player.add(probe.player.y);player.add(probe.player.z);row.add("player",player);
      var biomeRow=new JsonArray();biomeRow.add("minecraft:plains");biomeRow.add("minecraft:plains");row.add("biomes",biomeRow);
      row.addProperty("water_conversion",true);row.addProperty("lava_conversion",false);row.addProperty("fire_spread",true);
      var catalysts=new JsonArray();for(var pos:origins)catalysts.add(FluidOracle.row(pos));row.add("catalysts",catalysts);
      var cells=new JsonArray();s.cells.forEach((pos,placed)->cells.add(FluidOracle.row(pos,Block.getId(placed))));row.add("cells",cells);row.add("steps",steps);scenes.add(row);
    }
    var result=new JsonObject();result.addProperty("ticks",WildOracle.TICKS);result.add("scenes",scenes);
    Files.writeString(Path.of(out),new Gson().toJson(result)+"\n");
    for(var entry:Map.of("sculk",400,"sculk_vein",800,"sculk_sensor",10,"souls",1000).entrySet())if(count>=40&&tally.getOrDefault(entry.getKey(),0)<entry.getValue())throw new AssertionError("thin scenes: "+tally);
    System.out.println("PASS: "+count+" caves of "+WildOracle.TICKS+" ticks: "+tally);
  }
}
