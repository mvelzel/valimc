import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.player.Abilities;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.item.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.levelgen.LegacyRandomSource;

/**
 * Decorated pots and jukeboxes (VMC-032c6a), from the pinned version. Modes:
 *
 * - `facts OUT`: the jukebox songs in network registry order (identifier
 *   order, as `priv/protocol/registries.json` sends them) with
 *   `lengthInTicks` and `comparatorOutput`.
 * - `cases OUT`: a real `DecoratedPotBlock`'s `useItemOn` then, for a
 *   `TRY_WITH_EMPTY_HAND` from the main hand, `useWithoutItem`, over random
 *   pot contents and held stacks (survival and creative): the outcome, the
 *   pot's and hand's stacks after, the block events, sounds and particles;
 *   a real `JukeboxBlock`'s uses (insert, eject, pass) with its level events
 *   and `has_record`; every song played to its end through
 *   `JukeboxSongPlayer.tick` (the ticks of its note particles and its stop);
 *   and each disc's comparator output.
 * - `playlists OUT [SCENES]`: a jukebox under a chest or another block that changes (VMC-110,
 *   `JukeboxBlockEntity.tryToAdvancePlaylist`), ticked by its block's own ticker while discs go in
 *   and out of both, uses pop its disc out and songs come to their end: after each step the
 *   events, the jukebox, its song and playlist and the container's slots.
 */
public class PotJukeboxOracle {
  static final BlockPos POS = new BlockPos(3, 64, -5);

  /** A level holding one block and its entity; records what the block sends. */
  static class World extends ServerLevel {
    BlockState state; BlockEntity entity; RegistryAccess access; RandomSource random;
    List<JsonArray> events;BlockState above;BlockEntity over;boolean hears;
    private World(){super(null,null,null,null,null,null, List.of(),false);}
    public BlockState getBlockState(BlockPos pos){return pos.equals(POS)?state:above!=null&&pos.equals(POS.above())?above:Blocks.AIR.defaultBlockState();}
    public BlockEntity getBlockEntity(BlockPos pos){return pos.equals(POS)?entity:pos.equals(POS.above())?over:null;}
    public boolean isClientSide(){return false;}
    public RegistryAccess registryAccess(){return access;}
    public RandomSource getRandom(){return random;}
    public boolean setBlock(BlockPos pos,BlockState s,int flags,int limit){
      if(pos.equals(POS)){state=s;if(entity!=null)entity.setBlockState(s);}
      record("set",Block.getId(s));return true;
    }
    public void blockEvent(BlockPos pos,Block block,int b0,int b1){record("block_event",b0,b1);}
    public void levelEvent(Entity source,int type,BlockPos pos,int data){record("level_event",type,data);}
    public void playSound(Entity except,BlockPos pos,SoundEvent sound,SoundSource source,float volume,float pitch){
      var row=new JsonArray();row.add("sound");row.add(sound.location().toString());row.add(volume);row.add(pitch);events.add(row);
    }
    public <T extends ParticleOptions> int sendParticles(T particle,double x,double y,double z,int count,double dx,double dy,double dz,double speed){
      var row=new JsonArray();row.add("particles");row.add(BuiltInRegistries.PARTICLE_TYPE.getKey(particle.getType()).toString());
      row.add(x-POS.getX());row.add(y-POS.getY());row.add(z-POS.getZ());row.add(count);row.add(dx);row.add(dy);row.add(dz);row.add(speed);
      events.add(row);return count;
    }
    public void gameEvent(Holder<GameEvent> event,Vec3 at,GameEvent.Context context){
      if(!hears)return;
      var row=new JsonArray();row.add("game_event");row.add(event.unwrapKey().orElseThrow().identifier().toString());events.add(row);
    }
    public void updateNeighborsAt(BlockPos pos,Block block){}
    public int getNextEntityId(){return 1;}
    public boolean addFreshEntity(Entity entity){
      var item=(net.minecraft.world.entity.item.ItemEntity)entity;
      var row=new JsonArray();row.add("drop");row.add(item.getX()-POS.getX());row.add(item.getY()-POS.getY());row.add(item.getZ()-POS.getZ());
      row.add(stack(item.getItem()));events.add(row);return true;
    }
    public void blockEntityChanged(BlockPos pos){}
    public void updateNeighbourForOutputSignal(BlockPos pos,Block block){}
    void record(String kind,int... values){var row=new JsonArray();row.add(kind);for(int v:values)row.add(v);events.add(row);}
  }

  /** A level random that records its `nextFloat` and `nextInt` draws. */
  static class Draws extends LegacyRandomSource {
    final JsonArray floats=new JsonArray(),ints=new JsonArray();
    Draws(long seed){super(seed);}
    public float nextFloat(){float f=super.nextFloat();floats.add(f);return f;}
    public int nextInt(int bound){int n=super.nextInt(bound);ints.add(n);return n;}
  }

  /** A player who uses blocks: its abilities and nothing else. */
  static class User extends ServerPlayer {
    ItemStack held=ItemStack.EMPTY;
    private User(){super(null,null,null,null);}
    public ItemStack getItemInHand(InteractionHand hand){return held;}
    public void awardStat(net.minecraft.stats.Stat<?> stat,int count){}
    public void awardStat(net.minecraft.stats.Stat<?> stat){}
  }

  static sun.misc.Unsafe unsafe;
  static RegistryAccess access;

  public static void main(String[] args)throws Exception {
    var lookup=MiningToolOracle.initialize();
    access=NetworkRegistries.load(lookup);
    var f=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");f.setAccessible(true);unsafe=(sun.misc.Unsafe)f.get(null);
    var out=new JsonObject();out.addProperty("version",Pin.VERSION);out.addProperty("data_version",Pin.DATA_VERSION);
    out.addProperty("server_sha1",Pin.SERVER_SHA1);
    switch(args[0]){case "facts"->facts(out);case "cases"->cases(out);default->playlists(out,args.length>2?Integer.parseInt(args[2]):400);}
    Files.writeString(Path.of(args[1]),new GsonBuilder().setPrettyPrinting().create().toJson(out)+"\n");
  }

  static Registry<JukeboxSong> songs(){return access.lookupOrThrow(Registries.JUKEBOX_SONG);}

  static void facts(JsonObject out){
    var rows=new JsonArray();var registry=songs();
    for(int id=0;id<registry.size();id++){
      var song=registry.byId(id);var row=new JsonObject();
      row.addProperty("name",registry.getKey(song).toString());
      row.addProperty("length_ticks",song.lengthInTicks());
      row.addProperty("comparator_output",song.comparatorOutput());
      rows.add(row);
    }
    out.add("songs",rows);
    System.out.println("PASS: "+rows.size()+" jukebox songs");
  }

  static World world(BlockState state,BlockEntity entity)throws Exception{
    var world=(World)unsafe.allocateInstance(World.class);
    world.state=state;world.entity=entity;world.access=access;world.events=new ArrayList<>();world.random=new Draws(7L);
    entity.setLevel(world);return world;
  }

  static User user(boolean creative)throws Exception{
    var user=(User)unsafe.allocateInstance(User.class);
    var abilities=new Abilities();abilities.instabuild=creative;
    var field=Player.class.getDeclaredField("abilities");field.setAccessible(true);field.set(user,abilities);
    return user;
  }

  static JsonElement stack(ItemStack stack){
    if(stack.isEmpty())return JsonNull.INSTANCE;
    var row=new JsonArray();row.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString());row.add(stack.getCount());
    Integer cost=stack.getComponentsPatch().isEmpty()?null:stack.get(DataComponents.REPAIR_COST);
    row.add(cost==null?0:cost);
    return row;
  }

  static ItemStack make(Item item,int count,int cost){
    var stack=new ItemStack(item,count);if(cost!=0)stack.set(DataComponents.REPAIR_COST,cost);return stack;
  }

  static String outcome(InteractionResult result){
    if(result instanceof InteractionResult.TryEmptyHandInteraction)return "try_empty";
    return result.consumesAction()?"success":"pass";
  }

  /** `useItemOn`, then `useWithoutItem` for the main hand's `TRY_WITH_EMPTY_HAND`. */
  static String use(World world,User user,ItemStack held,InteractionHand hand){
    user.held=held;
    var hit=new BlockHitResult(Vec3.atCenterOf(POS),Direction.UP,POS,false);
    var first=world.state.useItemOn(held,world,user,hand,hit);
    if(first instanceof InteractionResult.TryEmptyHandInteraction&&hand==InteractionHand.MAIN_HAND)
      return "without_item:"+outcome(world.state.useWithoutItem(world,user,hit));
    return "item:"+outcome(first);
  }

  /** What stands on the jukebox: containers of the tag, a chest's half, others, nothing. */
  static List<BlockState> covers(){
    var chest=Blocks.CHEST.defaultBlockState();
    return List.of(chest,chest,chest,Blocks.TRAPPED_CHEST.defaultBlockState(),Blocks.COPPER_CHEST.waxed().weathered().defaultBlockState(),
      chest.setValue(ChestBlock.TYPE,net.minecraft.world.level.block.state.properties.ChestType.LEFT),Blocks.BARREL.defaultBlockState(),Blocks.STONE.defaultBlockState(),Blocks.AIR.defaultBlockState());
  }

  static ItemStack any(Random random,List<Item> discs){
    return switch(random.nextInt(4)){case 0->new ItemStack(Items.STONE,1+random.nextInt(5));case 1->ItemStack.EMPTY;default->new ItemStack(discs.get(random.nextInt(discs.size())));};
  }

  /** Another block on the jukebox, which hears of it; a container with a few things in it. */
  static JsonArray cover(World world,Random random,List<Item> discs){
    var states=covers();world.above=states.get(random.nextInt(states.size()));
    world.over=world.above.getBlock() instanceof EntityBlock block?block.newBlockEntity(POS.above(),world.above):null;
    var row=new JsonArray();row.add("cover");row.add(Block.getId(world.above));var slots=new JsonArray();row.add(slots);
    if(world.over instanceof net.minecraft.world.Container container){
      world.over.setLevel(world);
      for(int i=random.nextInt(5);i>0;i--){int slot=random.nextInt(27);container.setItem(slot,any(random,discs));}
      for(int i=0;i<27;i++)slots.add(stack(container.getItem(i)));
    }
    world.state.handleNeighborChanged(world,POS,Blocks.CHEST,null,false);
    return row;
  }

  @SuppressWarnings("unchecked")
  static void playlists(JsonObject out,int count)throws Exception{
    var random=new Random(110L);var discs=new ArrayList<Item>();var scenes=new JsonArray();
    for(var item:BuiltInRegistries.ITEM)if(item.components().has(DataComponents.JUKEBOX_PLAYABLE))discs.add(item);
    int swaps=0,replays=0,popped=0;
    for(int n=0;n<count;n++){
      var box=new JukeboxBlockEntity(POS,Blocks.JUKEBOX.defaultBlockState());var world=world(Blocks.JUKEBOX.defaultBlockState(),box);world.hears=true;
      var scene=new JsonArray();scenes.add(scene);
      for(int t=0;t<30;t++){
        world.events.clear();JsonArray did=new JsonArray();
        int playlist=box.dataAccess.get(0);var before=box.getTheItem();boolean played=box.getSongPlayer().isPlaying();
        switch(t==0?9:random.nextInt(11)){
          case 0,1->{var held=new ItemStack(discs.get(random.nextInt(discs.size())));did.add("use");did.add(stack(held));use(world,user(false),held,InteractionHand.MAIN_HAND);}
          case 2->{did.add("use");did.add(JsonNull.INSTANCE);use(world,user(false),ItemStack.EMPTY,InteractionHand.MAIN_HAND);}
          case 3->{if(world.over instanceof net.minecraft.world.Container container){int slot=random.nextInt(27);var stack=any(random,discs);container.setItem(slot,stack.copy());did.add("slot");did.add(slot);did.add(stack(stack));}}
          case 4,5,6->{var song=JukeboxSong.fromStack(box.getTheItem());if(box.getSongPlayer().isPlaying()&&song.isPresent()){long at=song.get().value().lengthInTicks()+18+random.nextInt(2);box.getSongPlayer().setSongWithoutPlaying(song.get(),at);did.add("at");did.add(at);}}
          case 9->did=cover(world,random,discs);
          default->{}
        }
        var ticker=((EntityBlock)world.state.getBlock()).getTicker(world,world.state,BlockEntityTypes.JUKEBOX);
        if(ticker!=null)((BlockEntityTicker<JukeboxBlockEntity>)ticker).tick(world,POS,world.state,box);
        var row=new JsonObject();row.add("did",did);row.addProperty("state",Block.getId(world.state));row.add("disc",stack(box.getTheItem()));
        row.addProperty("ticks",box.getSongPlayer().isPlaying()?box.getSongPlayer().getTicksSinceSongStarted():-1);row.addProperty("playlist",box.dataAccess.get(0));
        var slots=new JsonArray();if(world.over instanceof net.minecraft.world.Container container)for(int i=0;i<27;i++)slots.add(stack(container.getItem(i)));row.add("slots",slots);
        var events=new JsonArray();for(var e:world.events)if(!e.get(0).getAsString().equals("set"))events.add(e);row.add("events",events);scene.add(row);
        if(box.dataAccess.get(0)>=0&&box.dataAccess.get(0)!=playlist)swaps++;
        if(did.isEmpty()&&played&&box.getTheItem()==before&&box.getSongPlayer().isPlaying()&&box.getSongPlayer().getTicksSinceSongStarted()==0)replays++;
        for(var e:world.events)if(e.get(0).getAsString().equals("drop")&&e.get(2).getAsDouble()>2)popped++;
      }
    }
    if(count>=400&&(swaps<200||replays<20||popped<20))throw new AssertionError("thin scenes: "+swaps+" "+replays+" "+popped);
    out.add("playlists",scenes);
    System.out.println("PASS: "+count+" jukeboxes under containers, "+swaps+" discs that followed another, "+replays+" played again, "+popped+" popped out above");
  }

  static void cases(JsonObject out)throws Exception{
    var random=new Random(326L);
    var items=new Item[]{Items.STONE,Items.DIAMOND_SWORD,Items.ENDER_PEARL,Items.MUSIC_DISC_13,Items.DIRT};
    // Decorated pots: random contents and held stacks.
    var pots=new JsonArray();
    var potStates=Blocks.DECORATED_POT.getStateDefinition().getPossibleStates();
    for(int i=0;i<2000;i++){
      var state=potStates.get(random.nextInt(potStates.size()));
      var pot=new DecoratedPotBlockEntity(POS,state);
      var world=world(state,pot);
      ItemStack inside=ItemStack.EMPTY;
      if(random.nextInt(3)!=0){
        var item=items[random.nextInt(items.length)];int max=item.getDefaultMaxStackSize();
        inside=make(item,random.nextInt(4)==0?max:1+random.nextInt(max),random.nextInt(4)==0?3:0);
      }
      pot.setTheItem(inside.copy());
      ItemStack held=ItemStack.EMPTY;
      if(random.nextInt(5)!=0){
        var item=random.nextBoolean()&&!inside.isEmpty()?inside.getItem():items[random.nextInt(items.length)];
        int max=item.getDefaultMaxStackSize();
        held=make(item,1+random.nextInt(max),random.nextInt(4)==0?3:0);
      }
      boolean creative=random.nextInt(4)==0;
      var hand=random.nextInt(5)==0?InteractionHand.OFF_HAND:InteractionHand.MAIN_HAND;
      var row=new JsonObject();
      row.addProperty("state",Block.getId(state));row.add("inside",stack(inside));row.add("held",stack(held));
      row.addProperty("creative",creative);row.addProperty("hand",hand==InteractionHand.MAIN_HAND?"main":"off");
      var heldCopy=held.copy();
      row.addProperty("result",use(world,user(creative),heldCopy,hand));
      row.add("inside_after",stack(pot.getTheItem()));row.add("held_after",stack(heldCopy));
      var events=new JsonArray();world.events.forEach(events::add);row.add("events",events);
      pots.add(row);
    }
    out.add("pots",pots);

    // Jukeboxes: insert, eject and pass, by `has_record` and the held stack.
    var jukeboxes=new JsonArray();
    var discs=new ArrayList<Item>();
    for(var item:BuiltInRegistries.ITEM)if(item.components().has(DataComponents.JUKEBOX_PLAYABLE))discs.add(item);
    for(int i=0;i<400;i++){
      boolean full=random.nextBoolean();
      var state=Blocks.JUKEBOX.defaultBlockState().setValue(JukeboxBlock.HAS_RECORD,full);
      var box=new JukeboxBlockEntity(POS,state);var world=world(state,box);
      ItemStack disc=ItemStack.EMPTY;
      if(full){disc=new ItemStack(discs.get(random.nextInt(discs.size())));box.setSongItemWithoutPlaying(disc.copy());}
      world.events.clear();
      ItemStack held=switch(random.nextInt(4)){
        case 0->ItemStack.EMPTY;
        case 1->new ItemStack(Items.STONE,1+random.nextInt(64));
        default->new ItemStack(discs.get(random.nextInt(discs.size())),1);
      };
      boolean creative=random.nextInt(4)==0;
      var hand=random.nextInt(5)==0?InteractionHand.OFF_HAND:InteractionHand.MAIN_HAND;
      var row=new JsonObject();
      row.addProperty("has_record",full);row.add("inside",stack(disc));row.add("held",stack(held));
      row.addProperty("creative",creative);row.addProperty("hand",hand==InteractionHand.MAIN_HAND?"main":"off");
      var heldCopy=held.copy();
      row.addProperty("result",use(world,user(creative),heldCopy,hand));
      row.add("inside_after",stack(box.getTheItem()));row.add("held_after",stack(heldCopy));
      row.addProperty("state_after",Block.getId(world.state));
      row.add("draws",((Draws)world.random).floats);
      var events=new JsonArray();
      for(var e:world.events)if(!e.get(0).getAsString().equals("set"))events.add(e);
      row.add("events",events);
      // An ejected disc is an entity: the level records its spawn elsewhere; its stack left the box.
      jukeboxes.add(row);
    }
    out.add("jukeboxes",jukeboxes);

    // Every song, from insertion to its stop.
    var plays=new JsonArray();var registry=songs();
    for(var item:discs){
      var state=Blocks.JUKEBOX.defaultBlockState();
      var box=new JukeboxBlockEntity(POS,state);var world=world(state,box);
      box.setTheItem(new ItemStack(item));
      var row=new JsonObject();row.addProperty("item",BuiltInRegistries.ITEM.getKey(item).toString());
      var start=new JsonArray();world.events.forEach(start::add);row.add("insert",start);
      row.addProperty("comparator",box.getComparatorOutput());
      world.events.clear();
      var notes=new JsonArray();int ticks=0;Integer stopped=null;
      while(stopped==null&&ticks<20000){
        int before=world.events.size();
        JukeboxBlockEntity.tickWithRecord(world,POS,world.state,box);
        for(int e=before;e<world.events.size();e++){
          var event=world.events.get(e);
          if(event.get(0).getAsString().equals("particles"))notes.add(ticks);
          if(event.get(0).getAsString().equals("level_event"))stopped=ticks;
        }
        ticks++;
      }
      row.add("notes",notes);row.addProperty("stopped",stopped);row.add("colors",((Draws)world.random).ints);
      row.addProperty("ticks_after",box.getSongPlayer().getTicksSinceSongStarted());
      plays.add(row);
    }
    out.add("plays",plays);
    System.out.println("PASS: "+pots.size()+" decorated pot uses, "+jukeboxes.size()+" jukebox uses, "+plays.size()+" songs played to their end");
  }
}
