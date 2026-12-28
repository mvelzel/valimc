import com.google.gson.*;
import com.mojang.serialization.Codec;
import io.netty.buffer.Unpooled;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.stream.Collectors;
import net.minecraft.ChatFormatting;
import net.minecraft.commands.CommandSourceStack;
import net.minecraft.commands.Commands;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.nbt.*;
import net.minecraft.network.FriendlyByteBuf;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.game.ServerboundSignUpdatePacket;
import net.minecraft.resources.Identifier;
import net.minecraft.server.MinecraftServer;
import net.minecraft.server.dialog.Dialog;
import net.minecraft.server.dedicated.DedicatedServer;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.server.network.FilteredText;
import net.minecraft.server.permissions.Permissions;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.util.ProblemReporter;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.player.Abilities;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.flag.FeatureFlagSet;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.*;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.storage.TagValueInput;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;

/**
 * Signs (VMC-051a), from the pinned version. `cases OUT`; compounds are network NBT in hex.
 *
 * - `loads`: stored compounds, some malformed, as `loadWithComponents` reads and
 *   `saveWithFullMetadata` writes them.
 * - `uses`: `useItemOn` then, for a main-hand `TRY_WITH_EMPTY_HAND`,
 *   `useWithoutItem` of every sign form, by players around it, with every kind of
 *   item, in modes that build or not, while nobody, the player or another edits:
 *   the outcome, the sign, the editor, the stack left, sounds, level events, the
 *   commands run and the message shown.
 * - `edits`: `sign_update` payloads, some malformed, through the packet's codec,
 *   `stripFormatting` and `updateSignText`, by the allowed editor or another.
 * - `items`: sign items with components, placed by an operator or not, through
 *   `BlockItem`'s own steps after the block is set.
 */
public class SignOracle {
  static final BlockPos POS = new BlockPos(-6, 70, 11);
  static final UUID SELF = new UUID(1, 2), OTHER = new UUID(3, 4);

  static class Runner extends Commands {
    JsonArray ran;
    private Runner(){super(dispatcher->{});}
    public void performPrefixedCommand(CommandSourceStack source,String command){
      var row=new JsonArray();row.add(command);
      row.add(source.getPosition().x);row.add(source.getPosition().y);row.add(source.getPosition().z);
      row.add(source.getRotation().x);row.add(source.getRotation().y);
      row.add(source.permissions().hasPermission(Permissions.COMMANDS_GAMEMASTER));
      row.add(source.permissions().hasPermission(Permissions.COMMANDS_ADMIN));
      row.add(source.getEntity() instanceof User);
      ran.add(row);
    }
  }

  static class Server extends DedicatedServer {
    Runner runner;
    private Server(){super(null,null,null,null,Optional.empty(),null,null,null,null,null);}
    public Commands getCommands(){return runner;}
    public void handleCustomClickAction(Identifier id,Optional<Tag> payload){runner.ran.add("custom");}
  }

  static class World extends ServerLevel {
    Server server; BlockState state; BlockEntity entity; JsonArray events;
    private World(){super(null,null,null,null,null,null, List.of(),false);}
    public MinecraftServer getServer(){return server;}
    public BlockState getBlockState(BlockPos pos){return pos.equals(POS)?state:Blocks.AIR.defaultBlockState();}
    public BlockEntity getBlockEntity(BlockPos pos){return pos.equals(POS)?entity:null;}
    public boolean isClientSide(){return false;}
    public RegistryAccess registryAccess(){return access;}
    public FeatureFlagSet enabledFeatures(){return FeatureFlags.DEFAULT_FLAGS;}
    public void playSound(Entity except,BlockPos pos,SoundEvent sound,SoundSource source,float volume,float pitch){
      var row=new JsonArray();row.add("sound");row.add(sound.location().toString());row.add(volume);row.add(pitch);
      row.add(except==null);events.add(row);
    }
    public void levelEvent(Entity except,int type,BlockPos pos,int data){
      var row=new JsonArray();row.add("level_event");row.add(type);row.add(data);events.add(row);
    }
    public void gameEvent(Holder<GameEvent> event,Vec3 at,GameEvent.Context context){}
    public void gameEvent(Holder<GameEvent> event,BlockPos at,GameEvent.Context context){}
    public void sendBlockUpdated(BlockPos pos,BlockState old,BlockState current,int flags){}
    public void blockEntityChanged(BlockPos pos){}
    public void updateNeighbourForOutputSignal(BlockPos pos,Block block){}
  }

  static class User extends ServerPlayer {
    World world; String editor; Component overlay; int dialogs; boolean operator;
    private User(){super(null,null,null,null);}
    public ServerLevel level(){return world;}
    public UUID getUUID(){return SELF;}
    public Component getDisplayName(){return Component.literal("Self");}
    public String getPlainTextName(){return "Self";}
    public void openTextEdit(SignBlockEntity sign,SignTextSlot slot){editor=slot==SignTextSlot.FRONT?"front":"back";}
    public void openDialog(Holder<Dialog> dialog){dialogs++;}
    public void sendOverlayMessage(Component message){overlay=message;}
    public boolean canUseGameMasterBlocks(){return operator;}
    public void awardStat(net.minecraft.stats.Stat<?> stat,int count){}
    public void awardStat(net.minecraft.stats.Stat<?> stat){}
  }

  static sun.misc.Unsafe unsafe;
  static RegistryAccess access;
  static Random random=new Random(5101L);

  public static void main(String[] args)throws Exception {
    var lookup=MiningToolOracle.initialize();
    access=NetworkRegistries.load(lookup);
    var f=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");f.setAccessible(true);unsafe=(sun.misc.Unsafe)f.get(null);
    var out=new JsonObject();out.addProperty("version",Pin.VERSION);
    var signs=new ArrayList<BlockState>();
    for(var block:BuiltInRegistries.BLOCK)if(block instanceof SignBlock)signs.addAll(block.getStateDefinition().getPossibleStates());
    var none=new JsonArray();signs.stream().map(Block::getId).forEach(none::add);out.add("states",none);
    loads(out,signs);uses(out,signs);edits(out,signs);items(out);
    Files.writeString(Path.of(args[1]),new Gson().toJson(out)+"\n");
  }

  static <T> T pick(List<T> list){return list.get(random.nextInt(list.size()));}

  static World world(BlockState state)throws Exception{
    var world=(World)unsafe.allocateInstance(World.class);
    world.server=(Server)unsafe.allocateInstance(Server.class);
    world.server.runner=(Runner)unsafe.allocateInstance(Runner.class);world.server.runner.ran=new JsonArray();
    world.events=new JsonArray();world.state=state;
    return world;
  }

  static User user(World world,boolean creative,boolean build)throws Exception{
    var user=(User)unsafe.allocateInstance(User.class);
    var abilities=new Abilities();abilities.instabuild=creative;abilities.mayBuild=build;
    var field=Player.class.getDeclaredField("abilities");field.setAccessible(true);field.set(user,abilities);
    user.world=world;
    return user;
  }

  static SignBlockEntity entity(World world,CompoundTag tag){
    var entity=(SignBlockEntity)((EntityBlock)world.state.getBlock()).newBlockEntity(POS,world.state);
    entity.loadWithComponents(TagValueInput.create(ProblemReporter.DISCARDING,access,tag));
    world.entity=entity;entity.setLevel(world);
    return entity;
  }

  static String hex(Tag tag){
    var buffer=new FriendlyByteBuf(Unpooled.buffer());buffer.writeNbt(tag);
    var bytes=new byte[buffer.readableBytes()];buffer.readBytes(bytes);
    return HexFormat.of().formatHex(bytes);
  }

  static Tag snbt(String text)throws Exception{return TagParser.create(NbtOps.INSTANCE).parseFully(text);}

  static final List<String> COLORS=Arrays.stream(DyeColor.values()).map(DyeColor::getSerializedName).toList();
  static final List<String> PLAIN=List.of("''","''","''","'one'","'Two words'","'§a'","'  '","'日本語 🚀'","{text:'t'}","{text:''}");
  static final List<String> STYLED=List.of(
    "{text:'styled',color:'red',bold:1b}","{text:'hex',color:'#ab12cd'}","{text:'named hex',color:'#ff5555',italic:0b}",
    "{text:'shadow',shadow_color:-16777216}","{text:'shadows',shadow_color:[1.0f,0.5f,0.25f,1.0f]}","{text:'font',font:'alt',insertion:'in'}",
    "['a','b',{text:'c',color:'gold'}]","{text:'',extra:['x',{text:'y',extra:['z']}]}","{type:'text',text:'typed',underlined:1}",
    "{text:'hover',hover_event:{action:'show_text',value:{text:'tip'}}}","{text:'more',strikethrough:true,obfuscated:false}");
  static final List<String> KEYS=List.of(
    "{translate:'block.minecraft.stone'}","{translate:'chat.type.text',with:['a',{text:'b'},{text:'c',bold:1b},3]}",
    "{translate:'no.such.key'}","{keybind:'key.jump'}","{translate:'',fallback:'back'}","{score:{name:'a',objective:'b'}}",
    "{selector:'@p'}","{selector:'@a',separator:{text:', '}}","{nbt:'x',entity:'@s'}");
  static final List<String> CLICKS=List.of(
    "{text:'run',click_event:{action:'run_command',command:'say hi'}}","{text:'',click_event:{action:'run_command',command:'/give @s stone'}}",
    "{text:'url',click_event:{action:'open_url',url:'https://example.com/'}}","{text:'copy',click_event:{action:'copy_to_clipboard',value:'v'}}",
    "{text:'suggest',click_event:{action:'suggest_command',command:'x'}}","{text:'page',click_event:{action:'change_page',page:2}}",
    "{text:'custom',click_event:{action:'custom',id:'a:b',payload:{x:1}}}","{text:'custom',click_event:{action:'custom',id:'bare'}}",
    "{text:'dialog',click_event:{action:'show_dialog',dialog:'minecraft:server_links'}}",
    "{text:'',extra:[{text:'nested',click_event:{action:'run_command',command:'no'}}]}",
    "{translate:'block.minecraft.stone',click_event:{action:'run_command',command:'kill'}}");
  static final List<String> BAD=List.of("{}","5","[]","{text:'x',click_event:{action:'nope'}}","{bogus:1}","{type:'text'}");

  static String line(){
    return switch(random.nextInt(9)){
      case 0,1->pick(STYLED);case 2->pick(KEYS);case 3->pick(CLICKS);default->pick(PLAIN);
    };
  }

  static String lines(boolean bad,int count){
    var list=new ArrayList<String>();
    // Often all plain or empty, so that the editor opens.
    int mode=random.nextInt(5);
    for(int i=0;i<count;i++)list.add(mode==0?"''":mode<3?pick(PLAIN):line());
    if(bad)list.set(random.nextInt(count),pick(BAD));
    return "["+String.join(",",list)+"]";
  }

  static String side(boolean bad){
    var fields=new ArrayList<String>();
    int trouble=bad?random.nextInt(8):-1;
    if(trouble!=0)fields.add("messages:"+lines(trouble==1,trouble==2?3:4));
    if(random.nextInt(4)==0||trouble==3||trouble==4)fields.add("filtered_messages:"+lines(trouble==3,trouble==4?3:4));
    if(random.nextInt(3)!=0||trouble==5)fields.add("color:'"+(trouble==5?"beige":pick(COLORS))+"'");
    if(random.nextInt(3)!=0||trouble==6)fields.add("has_glowing_text:"+(trouble==6?"'x'":random.nextInt(3)+"b"));
    return "{"+String.join(",",fields)+"}";
  }

  static CompoundTag sign(boolean bad)throws Exception{
    var fields=new ArrayList<String>();
    if(random.nextInt(12)!=0)fields.add("front_text:"+side(bad&&random.nextBoolean()));
    if(random.nextInt(12)!=0)fields.add("back_text:"+side(bad&&random.nextBoolean()));
    if(random.nextInt(3)==0)fields.add("is_waxed:"+random.nextInt(3)+pick(List.of("b","","s")));
    if(random.nextInt(3)==0)fields.add("allow_op_features:"+random.nextInt(2)+"b");
    if(random.nextInt(6)==0)fields.add("components:{'minecraft:custom_name':'Kept'}");
    return (CompoundTag)snbt("{"+String.join(",",fields)+"}");
  }

  static String saved(BlockEntity entity){return hex(entity.saveWithFullMetadata(access));}

  static void loads(JsonObject out,List<BlockState> signs)throws Exception{
    var rows=new JsonArray();
    for(int i=0;i<1500;i++){
      var world=world(pick(signs));var tag=sign(i%2==0);
      var row=new JsonObject();row.addProperty("state",Block.getId(world.state));row.addProperty("snbt",tag.toString());
      row.addProperty("tag",hex(tag));row.addProperty("saved",saved(entity(world,tag)));rows.add(row);
    }
    out.add("loads",rows);
  }

  static String outcome(InteractionResult result){
    if(result instanceof InteractionResult.TryEmptyHandInteraction)return "try_empty";
    if(result instanceof InteractionResult.Success success)
      return success.swingSource()==InteractionResult.SwingSource.SERVER_ONLY?"success_server":success.swingSource()==InteractionResult.SwingSource.NONE?"consume":"success";
    return "pass";
  }

  static void uses(JsonObject out,List<BlockState> signs)throws Exception{
    var items=new ArrayList<Item>(List.of(Items.GLOW_INK_SAC,Items.INK_SAC,Items.HONEYCOMB,Items.HONEYCOMB,Items.STONE,Items.OAK_SIGN,
      Items.OAK_HANGING_SIGN,Items.CHERRY_HANGING_SIGN,Items.OAK_HANGING_SIGN));
    for(var item:BuiltInRegistries.ITEM)if(item instanceof DyeItem)items.add(item);
    var rows=new JsonArray();
    for(int i=0;i<12000;i++){
      var state=pick(signs);var world=world(state);var tag=sign(false);var sign=entity(world,tag);
      boolean creative=random.nextInt(4)==0,build=random.nextInt(5)!=0;
      var user=user(world,creative,build);
      // Around the sign, sometimes exactly in line with its centre or board.
      double x=POS.getX()+0.5+(random.nextInt(8)==0?0:random.nextDouble()*8-4);
      double z=POS.getZ()+0.5+(random.nextInt(8)==0?0:random.nextDouble()*8-4);
      setPosition(user,new Vec3(x,70,z));
      var editor=switch(random.nextInt(5)){case 0->SELF;case 1->OTHER;default->null;};
      sign.setAllowedPlayerEditor(editor);
      var held=random.nextInt(5)==0?ItemStack.EMPTY:new ItemStack(pick(items),1+random.nextInt(16));
      var hand=random.nextInt(4)==0?InteractionHand.OFF_HAND:InteractionHand.MAIN_HAND;
      var face=pick(List.of(Direction.values()));
      var row=new JsonObject();
      row.addProperty("state",Block.getId(state));row.addProperty("tag",hex(tag));row.addProperty("snbt",tag.toString());
      row.addProperty("x",x);row.addProperty("z",z);row.addProperty("face",face.get3DDataValue());
      row.addProperty("hand",hand==InteractionHand.MAIN_HAND?"main":"off");
      row.addProperty("creative",creative);row.addProperty("build",build);
      row.addProperty("editor",editor==null?null:editor==SELF?"self":"other");
      if(!held.isEmpty()){row.addProperty("item",BuiltInRegistries.ITEM.getKey(held.getItem()).toString());row.addProperty("count",held.getCount());}
      var hit=new BlockHitResult(Vec3.atCenterOf(POS),face,POS,false);
      var first=state.useItemOn(held,world,user,hand,hit);
      var result=first;
      if(first instanceof InteractionResult.TryEmptyHandInteraction&&hand==InteractionHand.MAIN_HAND)result=state.useWithoutItem(world,user,hit);
      row.addProperty("result",outcome(result));row.addProperty("saved",saved(sign));
      row.addProperty("left",held.getCount());row.addProperty("opened",user.editor);
      var after=sign.getPlayerWhoMayEdit();row.addProperty("editor_after",after==null?null:after.equals(SELF)?"self":"other");
      row.add("events",world.events);row.add("ran",world.server.runner.ran);row.addProperty("dialogs",user.dialogs);
      row.addProperty("overlay",user.overlay==null?null:user.overlay.getString());
      rows.add(row);
    }
    out.add("uses",rows);
  }

  static void setPosition(Entity entity,Vec3 at)throws Exception{
    var field=Entity.class.getDeclaredField("position");field.setAccessible(true);field.set(entity,at);
  }

  static byte[] text()throws Exception{
    return switch(random.nextInt(14)){
      case 0->"".getBytes(StandardCharsets.UTF_8);
      case 1->"§aGreen §§a §K§r§x §".getBytes(StandardCharsets.UTF_8);
      case 2->"é日本🚀".getBytes(StandardCharsets.UTF_8);
      case 3->"x".repeat(380+random.nextInt(8)).getBytes(StandardCharsets.UTF_8);
      case 4->"🚀".repeat(190+random.nextInt(4)).getBytes(StandardCharsets.UTF_8);
      case 5->"日".repeat(382+random.nextInt(4)).getBytes(StandardCharsets.UTF_8);
      case 6->new byte[]{(byte)0xff,'a',(byte)0xc3,'b',(byte)0xe6,(byte)0x97};
      case 7->new byte[]{(byte)0xf0,(byte)0x9f,(byte)0x9a,'c',(byte)0xed,(byte)0xa0,(byte)0x80,0,1,'\n'};
      case 8->"e\u0301".repeat(150+random.nextInt(100)).getBytes(StandardCharsets.UTF_8);
      default->("line "+random.nextInt(100)).getBytes(StandardCharsets.UTF_8);
    };
  }

  static void edits(JsonObject out,List<BlockState> signs)throws Exception{
    var rows=new JsonArray();
    for(int i=0;i<4000;i++){
      var world=world(pick(signs));var tag=sign(false);var sign=entity(world,tag);
      var user=user(world,false,true);
      var editor=switch(random.nextInt(5)){case 0->null;case 1->OTHER;default->SELF;};
      sign.setAllowedPlayerEditor(editor);
      var buffer=new FriendlyByteBuf(Unpooled.buffer());buffer.writeBlockPos(POS);
      int count=random.nextInt(40)==0?3:4;
      for(int n=0;n<count;n++){var bytes=text();buffer.writeVarInt(random.nextInt(300)==0?5000:bytes.length);buffer.writeBytes(bytes);}
      buffer.writeVarInt(switch(random.nextInt(12)){case 0->2;case 1->-1;case 2->300;default->random.nextInt(2);});
      if(random.nextInt(40)==0)buffer.writeByte(0);
      var bytes=new byte[buffer.readableBytes()];buffer.getBytes(0,bytes);
      var row=new JsonObject();row.addProperty("state",Block.getId(world.state));row.addProperty("tag",hex(tag));
      row.addProperty("editor",editor==null?null:editor==SELF?"self":"other");row.addProperty("payload",HexFormat.of().formatHex(bytes));
      ServerboundSignUpdatePacket packet=null;
      try{packet=ServerboundSignUpdatePacket.STREAM_CODEC.decode(buffer);if(buffer.isReadable())packet=null;}catch(RuntimeException e){}
      row.addProperty("accepted",packet!=null);
      if(packet!=null){
        var lines=packet.lines().stream().map(ChatFormatting::stripFormatting).collect(Collectors.toList());
        var array=new JsonArray();lines.forEach(array::add);row.add("lines",array);
        sign.updateSignText(user,packet.slot(),lines.stream().map(FilteredText::passThrough).toList());
        row.addProperty("saved",saved(sign));
        var after=sign.getPlayerWhoMayEdit();row.addProperty("editor_after",after==null?null:after.equals(SELF)?"self":"other");
      }
      rows.add(row);
    }
    out.add("edits",rows);
  }

  static void items(JsonObject out)throws Exception{
    var custom=BlockItem.class.getDeclaredMethod("updateCustomBlockEntityTag",Level.class,Player.class,BlockPos.class,ItemStack.class);
    custom.setAccessible(true);
    Codec<ItemStack> codec=ItemStack.CODEC;
    var ops=access.createSerializationContext(NbtOps.INSTANCE);
    var rows=new JsonArray();
    for(int i=0;i<2000;i++){
      var item=pick(List.of(Items.OAK_SIGN,Items.SPRUCE_SIGN,Items.OAK_HANGING_SIGN));
      var state=((BlockItem)item).getBlock().defaultBlockState();
      var parts=new ArrayList<String>();
      if(random.nextInt(2)==0)parts.add("'minecraft:sign_text_front':"+itemSide());
      if(random.nextInt(3)==0)parts.add("'minecraft:sign_text_back':"+itemSide());
      if(random.nextInt(4)==0)parts.add("'minecraft:waxed':{}");
      if(random.nextInt(4)==0)parts.add("'minecraft:custom_name':'Named'");
      if(random.nextInt(8)==0)parts.add("'!minecraft:rarity':{}");
      if(random.nextInt(3)==0)parts.add("'minecraft:block_entity_data':{id:'minecraft:"+(random.nextInt(4)==0?"hanging_sign":"sign")
        +"',allow_op_features:"+random.nextInt(2)+"b,is_waxed:1b,front_text:{messages:['d','a','t','a']}}");
      var tag=snbt("{id:'"+BuiltInRegistries.ITEM.getKey(item)+"',count:1,components:{"+String.join(",",parts)+"}}");
      var stack=codec.parse(ops,tag).getOrThrow();
      var world=world(state);var sign=entity(world,new CompoundTag());
      var user=user(world,true,true);user.operator=random.nextInt(3)!=0;
      custom.invoke(null,world,user,POS,stack);
      sign.applyComponentsFromItemStack(stack);
      state.getBlock().setPlacedBy(world,POS,state,user,stack);
      var row=new JsonObject();row.addProperty("state",Block.getId(state));row.addProperty("item",hex(tag));row.addProperty("snbt",tag.toString());
      row.addProperty("operator",user.operator);row.addProperty("saved",saved(sign));row.addProperty("opened",user.editor);
      rows.add(row);
    }
    out.add("items",rows);
  }

  static String itemSide(){
    var lines=new ArrayList<String>();int mode=random.nextInt(4);
    for(int n=0;n<4;n++)lines.add(mode==0?pick(STYLED):n>0||mode==3?pick(PLAIN):mode==1?pick(KEYS.subList(0,KEYS.size()-1)):pick(CLICKS));
    return "{messages:["+String.join(",",lines)+"],color:'"+pick(COLORS)+"',has_glowing_text:"+random.nextInt(2)+"b}";
  }
}
