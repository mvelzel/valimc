import com.google.gson.*;
import com.mojang.serialization.JsonOps;
import io.netty.buffer.Unpooled;
import java.io.StringWriter;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import net.minecraft.commands.CommandSource;
import net.minecraft.commands.CommandSourceStack;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.nbt.*;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.chat.*;
import net.minecraft.network.protocol.game.ServerboundEditBookPacket;
import net.minecraft.resources.*;
import net.minecraft.server.network.*;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.server.permissions.LevelBasedPermissionSet;
import net.minecraft.world.entity.EntityEquipment;
import net.minecraft.world.entity.player.Inventory;
import net.minecraft.world.item.*;
import net.minecraft.world.item.component.*;
import net.minecraft.world.item.crafting.*;
import net.minecraft.world.phys.*;

/**
 * Books and item text (VMC-051b), from the pinned version. `cases OUT`; stacks are
 * their network form and texts network NBT, both in hex.
 *
 * - `texts`: components as the codec reads them, some malformed: whether it
 *   does, what it saves and how long that is as JSON; `pairs`: whether two are equal.
 * - `books`: stored book stacks, some malformed, and the stack they load as.
 * - `edits`: `edit_book` payloads, some malformed, through the packet's codec
 *   and the listener's own `updateBookContents` and `signBook`.
 * - `resolved`: written books after `resolveForItem` for a source without a
 *   level, whose scores are empty.
 * - `grids`: crafting grids of books: the result and what stays.
 */
public class BookOracle {
  static class User extends ServerPlayer {
    Inventory held;
    private User(){super(null,null,null,null);}
    public Inventory getInventory(){return held;}
    public String getPlainTextName(){return "Self";}
  }

  static sun.misc.Unsafe unsafe;
  static RegistryAccess access;
  static RegistryOps<Tag> ops;
  static Random random=new Random(5102L);

  public static void main(String[] args)throws Exception {
    var lookup=MiningToolOracle.initialize();
    access=NetworkRegistries.load(lookup);ops=access.createSerializationContext(NbtOps.INSTANCE);
    var f=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");f.setAccessible(true);unsafe=(sun.misc.Unsafe)f.get(null);
    var out=new JsonObject();out.addProperty("version",Pin.VERSION);
    texts(out);books(out);edits(out);resolved(out);grids(out,lookup);
    Files.writeString(Path.of(args[1]),new Gson().toJson(out)+"\n");
  }

  static <T> T pick(List<T> list){return list.get(random.nextInt(list.size()));}

  static byte[] bytes(io.netty.buffer.ByteBuf buffer){var bytes=new byte[buffer.readableBytes()];buffer.getBytes(buffer.readerIndex(),bytes);return bytes;}
  static String hex(byte[] bytes){return HexFormat.of().formatHex(bytes);}
  static RegistryFriendlyByteBuf buffer(){return new RegistryFriendlyByteBuf(Unpooled.buffer(),access);}
  static String hex(ItemStack stack){var buffer=buffer();ItemStack.OPTIONAL_STREAM_CODEC.encode(buffer,stack);return hex(bytes(buffer));}

  static final List<String> EVENTS=List.of(
    "click_event:{action:'open_url',url:'https://example.com/a?b=c#d'}","click_event:{action:'open_url',url:'HTTP://x'}",
    "click_event:{action:'open_url',url:'http:opaque'}","click_event:{action:'open_url',url:'https://example.com/%20ok'}",
    "click_event:{action:'open_url',url:'https://[::1]:80/'}","click_event:{action:'open_url',url:'https://e.com/日本'}",
    "click_event:{action:'run_command',command:'/say hi'}","click_event:{action:'suggest_command',command:''}",
    "click_event:{action:'change_page',page:3}","click_event:{action:'change_page',page:3b}","click_event:{action:'copy_to_clipboard',value:'v'}",
    "click_event:{action:'custom',id:'a:b',payload:{x:1}}","click_event:{action:'custom',id:'bare'}",
    "click_event:{action:'show_dialog',dialog:'minecraft:server_links'}","click_event:{action:'show_dialog',dialog:'quick_actions'}",
    "click_event:{action:'show_dialog',dialog:{type:'notice',title:{text:'t',color:'#ff5555'},pause:1b}}",
    "hover_event:{action:'show_text',value:'tip'}","hover_event:{action:'show_text',value:{text:'tip',color:'red',click_event:{action:'change_page',page:1}}}",
    "hover_event:{action:'show_text',value:['a','b']}",
    "hover_event:{action:'show_item',id:'minecraft:stone'}","hover_event:{action:'show_item',id:'stone',count:3}",
    "hover_event:{action:'show_item',id:'minecraft:iron_sword',count:1,components:{'minecraft:damage':3,'minecraft:custom_name':'Name'}}",
    "hover_event:{action:'show_entity',id:'minecraft:pig',uuid:[I;1,2,3,4],name:'Pig'}",
    "hover_event:{action:'show_entity',id:'pig',uuid:'00000001-0000-0002-0000-000300000004'}");
  static final List<String> BAD_EVENTS=List.of(
    "click_event:{action:'open_url',url:'example.com'}","click_event:{action:'open_url',url:'ftp://x'}","click_event:{action:'open_url',url:'https://a b'}",
    "click_event:{action:'open_url',url:'https://e.com/%2'}","click_event:{action:'open_url',url:'https:'}","click_event:{action:'open_url',url:'javascript:1'}",
    "click_event:{action:'open_url',url:'https://e.com/<x>'}","click_event:{action:'open_url',url:'https://e.com/a#b#c'}","click_event:{action:'open_url'}",
    "click_event:{action:'open_file',path:'x'}","click_event:{action:'run_command',command:'a\\nb'}","click_event:{action:'run_command'}",
    "click_event:{action:'change_page',page:0}","click_event:{action:'change_page',page:'1'}","click_event:{action:'custom',id:'A B'}",
    "click_event:{action:'show_dialog',dialog:'no:such'}","click_event:{action:'show_dialog',dialog:{}}","click_event:{action:'show_dialog',dialog:{type:'notice'}}","click_event:{action:'copy_to_clipboard',value:1}","click_event:'x'",
    "hover_event:{action:'show_text'}","hover_event:{action:'show_text',value:{}}","hover_event:{action:'show_item',id:'no:such'}",
    "hover_event:{action:'show_item',id:'air'}","hover_event:{action:'show_item',id:'stone',count:0}","hover_event:{action:'show_item',id:'stone',count:100}",
    "hover_event:{action:'show_item',id:'stone',components:{'minecraft:damage':-1}}","hover_event:{action:'show_entity',id:'no:such',uuid:[I;1,2,3,4]}",
    "hover_event:{action:'show_entity',id:'pig',uuid:[I;1,2]}","hover_event:{action:'show_entity',id:'pig',uuid:'zz'}","hover_event:{action:'show_entity',id:'pig'}");
  static final List<String> CONTENTS=List.of(
    "text:'a'","text:''","text:'\"q\" \\\\ \\t\\u0001\\u2028 é日🚀'","translate:'block.minecraft.stone'","translate:'k',with:['a',{text:'b'},{text:'c',bold:1b},3,1.5d]",
    "translate:'k',fallback:'f'","keybind:'key.jump'","score:{name:'a',objective:'b'}","score:{name:'@s',objective:'b'}","selector:'@p'",
    "selector:'@a[limit=3]',separator:{text:', '}","type:'object',sprite:'block/stone'","atlas:'gui',sprite:'icon/ping'","object:'atlas',sprite:'a:b',fallback:'f'",
    "player:{name:'Steve'}","player:{id:[I;1,2,3,4],name:'Alex'},hat:0b","player:'Steve',hat:1b","object:'player',player:{properties:[{name:'textures',value:'v'}]}");
  static final List<String> BAD_CONTENTS=List.of(
    "text:1","type:'text'","type:'nope',text:'a'","selector:'@x'","selector:'@a[limit=0]'","translate:1","score:{name:'a'}","sprite:'A B'","player:{name:'way too long a name for it'}",
    "object:'nope',sprite:'a'","bogus:1");
  static final List<String> STYLES=List.of("color:'red'","color:'#FF5555'","color:'#ab12cd'","bold:1b","bold:0b","italic:1","underlined:1b","strikethrough:0b","obfuscated:1b",
    "insertion:'in'","font:'alt'","font:'minecraft:alt'","shadow_color:-16777216","shadow_color:[1.0f,0.5f,0.25f,1.0f]");

  static String component(boolean bad,int depth){
    if(random.nextInt(4)==0)return pick(List.of("'plain'","''","'日本'","['a','b']","['a',{text:'b',color:'gold'}]"));
    int trouble=bad?random.nextInt(3):-1;
    var fields=new ArrayList<String>();
    fields.add(pick(trouble==0?BAD_CONTENTS:CONTENTS));
    var keys=new HashSet<String>();
    for(int i=random.nextInt(3);i>0;i--){var style=pick(STYLES);if(keys.add(style.split(":")[0]))fields.add(style);}
    if(trouble==1)fields.add(pick(BAD_EVENTS));
    else if(random.nextInt(3)==0){var event=pick(EVENTS);if(keys.add(event.split(":")[0]))fields.add(event);}
    if(trouble==2)fields.add("extra:"+pick(List.of("[]","[{}]","'x'","[5]","[{text:'a'},{bogus:1}]")));
    else if(depth<2&&random.nextInt(4)==0)fields.add("extra:["+component(false,depth+1)+","+component(false,depth+1)+"]");
    return "{"+String.join(",",fields)+"}";
  }

  static int length(Component component)throws Exception{
    var json=ComponentSerialization.CODEC.encodeStart(access.createSerializationContext(JsonOps.INSTANCE),component).getOrThrow();
    var writer=new StringWriter();com.google.gson.internal.Streams.write(json,new com.google.gson.stream.JsonWriter(writer));
    return writer.toString().length();
  }

  static String hex(Tag tag){var buffer=buffer();buffer.writeNbt(tag);return hex(bytes(buffer));}
  static Tag snbt(String text)throws Exception{return TagParser.create(NbtOps.INSTANCE).parseFully(text);}

  static void texts(JsonObject out)throws Exception{
    var rows=new JsonArray();var pairs=new JsonArray();var kept=new ArrayList<Component>();var tags=new ArrayList<String>();
    for(int i=0;i<6000;i++){
      var text=component(i%3==0,0);var tag=snbt(text);var row=new JsonObject();
      row.addProperty("snbt",text);row.addProperty("tag",hex(tag));
      var read=ComponentSerialization.CODEC.parse(ops,tag).result();
      row.addProperty("accepted",read.isPresent());
      if(read.isPresent()){
        kept.add(read.get());tags.add(hex(tag));
        row.addProperty("saved",hex(ComponentSerialization.CODEC.encodeStart(ops,read.get()).getOrThrow()));
        row.addProperty("length",length(read.get()));
      }
      rows.add(row);
    }
    // Every text against the ones that differ from it in little, and some others.
    for(int i=0;i<kept.size();i++)for(int n=0;n<3;n++){
      int j=random.nextInt(kept.size());
      if(n==0)for(int k=0;k<kept.size();k++)if(k!=i&&kept.get(k).equals(kept.get(i))){j=k;break;}
      var pair=new JsonArray();pair.add(tags.get(i));pair.add(tags.get(j));pair.add(kept.get(i).equals(kept.get(j)));pairs.add(pair);
    }
    out.add("texts",rows);out.add("pairs",pairs);
  }

  static String quote(String text){return StringTag.quoteAndEscape(text);}
  static String filterable(String value){return random.nextInt(4)==0?"{raw:"+value+(random.nextBoolean()?",filtered:"+value:"")+"}":value;}

  static String written(boolean bad,boolean resolving){
    int trouble=bad?random.nextInt(8):-1;
    var fields=new ArrayList<String>();
    if(trouble!=0)fields.add("title:"+filterable(quote(trouble==1?"t".repeat(33):pick(List.of("Title","","日本語","🚀".repeat(16),"t".repeat(32))))));
    if(trouble!=2)fields.add("author:"+quote(pick(List.of("Self","","Somebody else"))));
    if(random.nextInt(3)!=0||trouble==3)fields.add("generation:"+(trouble==3?pick(List.of("4","-1","'x'")):""+random.nextInt(4)));
    var pages=new ArrayList<String>();
    for(int i=random.nextInt(4);i>0;i--)pages.add(filterable(resolving?resolvable():component(false,0)));
    if(trouble==4)pages.add(component(true,2));
    if(trouble==5)pages.add(quote("p".repeat(32760+random.nextInt(10))));
    if(random.nextInt(8)!=0||trouble==4||trouble==5)fields.add("pages:["+String.join(",",pages)+"]");
    if(random.nextInt(3)!=0&&!resolving)fields.add("resolved:"+random.nextInt(2)+"b");
    return "{"+String.join(",",fields)+"}";
  }

  static String writable(boolean bad){
    int trouble=bad?random.nextInt(3):-1;var pages=new ArrayList<String>();
    int count=trouble==0?101:random.nextInt(8)==0?100:random.nextInt(4);
    for(int i=0;i<count;i++)pages.add(filterable(quote(pick(List.of("page","","é日本🚀","x".repeat(1024),"🚀".repeat(512))))));
    if(trouble==1)pages.add(quote("🚀".repeat(512)+"x"));
    if(trouble==2)pages.add("5");
    return "{pages:["+String.join(",",pages)+"]}";
  }

  static void books(JsonObject out)throws Exception{
    var rows=new JsonArray();
    for(int i=0;i<2000;i++){
      boolean bad=i%3==0;var components=new ArrayList<String>();
      boolean signed=random.nextInt(3)!=0;
      if(signed)components.add("'minecraft:written_book_content':"+written(bad,false));
      else components.add("'minecraft:writable_book_content':"+writable(bad));
      if(random.nextInt(4)==0)components.add("'minecraft:custom_name':"+component(false,1));
      if(random.nextInt(6)==0)components.add("'minecraft:lore':["+component(false,1)+"]");
      var tag=snbt("{id:'minecraft:"+(signed?"written_book":"writable_book")+"',count:1,components:{"+String.join(",",components)+"}}");
      var row=new JsonObject();row.addProperty("snbt",tag.toString().length()>4000?"long":tag.toString());row.addProperty("tag",hex(tag));
      var read=ItemStack.CODEC.parse(ops,tag).result();row.addProperty("accepted",read.isPresent());
      if(read.isPresent())row.addProperty("stack",hex(read.get()));
      rows.add(row);
    }
    out.add("books",rows);
  }

  static ItemStack held()throws Exception{
    var stack=new ItemStack(pick(List.of(Items.WRITABLE_BOOK,Items.WRITABLE_BOOK,Items.WRITABLE_BOOK,Items.WRITABLE_BOOK,Items.WRITTEN_BOOK,Items.STONE,Items.STONE)),1);
    if(random.nextInt(8)==0)return ItemStack.EMPTY;
    if(random.nextInt(3)==0)stack.set(DataComponents.WRITABLE_BOOK_CONTENT,new WritableBookContent(List.of(Filterable.passThrough("old"))));
    if(random.nextInt(10)==0)stack.remove(DataComponents.WRITABLE_BOOK_CONTENT);
    if(random.nextInt(4)==0)stack.set(DataComponents.CUSTOM_NAME,Component.literal("Diary"));
    if(random.nextInt(5)==0)stack.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE,random.nextBoolean());
    if(random.nextInt(8)==0)stack.set(DataComponents.MAX_STACK_SIZE,1);
    if(random.nextInt(8)==0)stack.set(DataComponents.WRITTEN_BOOK_CONTENT,new WrittenBookContent(Filterable.passThrough("T"),"A",2,List.of(),true));
    if(random.nextInt(8)==0)stack.remove(DataComponents.RARITY);
    return stack;
  }

  static byte[] words(int limit){
    var utf8=StandardCharsets.UTF_8;
    return switch(random.nextInt(12)){
      case 0->new byte[0];
      case 1->"é日本🚀\n§aline".getBytes(utf8);
      case 2->"x".repeat(limit-3+random.nextInt(5)).getBytes(utf8);
      case 3->"🚀".repeat(limit/2-1+random.nextInt(3)).getBytes(utf8);
      case 4->"日".repeat(limit-2+random.nextInt(4)).getBytes(utf8);
      case 5->new byte[]{(byte)0xff,'a',(byte)0xc3,'b',(byte)0xe6,(byte)0x97};
      case 6->new byte[]{(byte)0xf0,(byte)0x9f,(byte)0x9a,'c',(byte)0xed,(byte)0xa0,(byte)0x80,0,1,'\n'};
      default->("some words "+random.nextInt(100)).getBytes(utf8);
    };
  }

  static void edits(JsonObject out)throws Exception{
    var update=ServerGamePacketListenerImpl.class.getDeclaredMethod("updateBookContents",List.class,int.class);update.setAccessible(true);
    var sign=ServerGamePacketListenerImpl.class.getDeclaredMethod("signBook",FilteredText.class,List.class,int.class);sign.setAccessible(true);
    var rows=new JsonArray();
    for(int i=0;i<4000;i++){
      var user=(User)unsafe.allocateInstance(User.class);user.held=new Inventory(user,new EntityEquipment());
      var listener=(ServerGamePacketListenerImpl)unsafe.allocateInstance(ServerGamePacketListenerImpl.class);listener.player=user;
      int slot=switch(random.nextInt(12)){case 0->40;case 1->pick(List.of(-1,9,35,36,39,41,1000));default->random.nextInt(9);};
      var stack=held();boolean room=slot>=0&&slot<=40&&(slot<36||slot==40);
      if(room)user.held.setItem(slot,stack);
      var buffer=buffer();buffer.writeVarInt(slot);
      int count=switch(random.nextInt(40)){case 0->100;case 1->101;case 2->-1;default->random.nextInt(4);};
      buffer.writeVarInt(count);
      for(int n=0;n<count;n++){var words=words(1024);buffer.writeVarInt(random.nextInt(400)==0?5000:words.length);buffer.writeBytes(words);}
      boolean titled=random.nextBoolean();buffer.writeByte(titled?random.nextInt(8)==0?7:1:0);
      if(titled){var words=words(32);buffer.writeVarInt(words.length);buffer.writeBytes(words);}
      if(random.nextInt(40)==0)buffer.writeByte(0);
      var row=new JsonObject();row.addProperty("slot",slot);row.addProperty("stack",room?hex(stack):null);row.addProperty("payload",hex(bytes(buffer)));
      ServerboundEditBookPacket packet=null;
      try{packet=ServerboundEditBookPacket.STREAM_CODEC.decode(buffer);if(buffer.isReadable())packet=null;}catch(RuntimeException e){}
      row.addProperty("accepted",packet!=null);
      if(packet!=null&&(Inventory.isHotbarSlot(slot)||slot==40)){
        var pages=packet.pages().stream().map(FilteredText::passThrough).toList();
        if(packet.title().isPresent())sign.invoke(listener,FilteredText.passThrough(packet.title().get()),pages,slot);
        else update.invoke(listener,pages,slot);
        row.addProperty("after",hex(user.held.getItem(slot)));
      }
      rows.add(row);
    }
    out.add("edits",rows);
  }

  // No selectors, nor names that parse as one: they need a level (`book_connection_test.exs`).
  static String resolvable(){
    return pick(List.of("'plain'","{score:{name:'*',objective:'b'}}","{text:'x',bold:1b,extra:[{score:{name:'*',objective:'b'},color:'red'},'y']}",
      "{translate:'k',with:[{score:{name:'*',objective:'b'}},'s',3]}","{text:'h',hover_event:{action:'show_text',value:{score:{name:'*',objective:'b'},italic:1b}}}",
      "{sprite:'block/stone',fallback:{score:{name:'*',objective:'b'}}}","{text:'c',click_event:{action:'change_page',page:2},extra:[{text:'d',color:'gold'}]}",
      "{keybind:'key.jump',color:'blue'}","['a',{text:'b',extra:['c']}]"));
  }

  static void resolved(JsonObject out)throws Exception{
    var rows=new JsonArray();
    var source=new CommandSourceStack(CommandSource.NULL,Vec3.ZERO,Vec2.ZERO,null,LevelBasedPermissionSet.GAMEMASTER,Component.literal("Lectern"),null);
    for(int i=0;i<1500;i++){
      var stack=ItemStack.CODEC.parse(ops,snbt("{id:'minecraft:written_book',components:{'minecraft:written_book_content':"+written(false,true)+"}}")).getOrThrow();
      if(i%50==0){
        // Longer than a page may be, as only the network form allows.
        var content=stack.get(DataComponents.WRITTEN_BOOK_CONTENT);var pages=new ArrayList<>(content.pages());
        pages.add(Filterable.passThrough(Component.literal("p".repeat(32760+random.nextInt(12)))));
        stack.set(DataComponents.WRITTEN_BOOK_CONTENT,content.withReplacedPages(pages));
      }
      var row=new JsonObject();row.addProperty("stack",hex(stack));
      row.addProperty("changed",WrittenBookContent.resolveForItem(stack,ResolutionContext.create(source),access));
      row.addProperty("after",hex(stack));rows.add(row);
    }
    out.add("resolved",rows);
  }

  static ItemStack ingredient()throws Exception{
    int kind=random.nextInt(24);
    if(kind<1)return new ItemStack(pick(List.of(Items.BOOK,Items.STONE,Items.WRITTEN_BOOK,Items.MILK_BUCKET)));
    var blank=new ItemStack(Items.WRITABLE_BOOK);
    if(kind<18){if(random.nextInt(3)==0)blank.set(DataComponents.WRITABLE_BOOK_CONTENT,new WritableBookContent(List.of(Filterable.passThrough("draft"))));return blank;}
    return ItemStack.EMPTY;
  }

  static void grids(JsonObject out,HolderLookup.Provider initial)throws Exception{
    var rows=new JsonArray();
    try(var resources=new MultiPackResourceManager(PackType.SERVER_DATA,List.of(ServerPacksSource.createVanillaPackSource().fullResources()))){
      var manager=manager(initial,resources);
      for(int i=0;i<3000;i++){
        int size=random.nextInt(3)==0?2:3;var cells=new ArrayList<ItemStack>();
        for(int n=0;n<size*size;n++)cells.add(random.nextInt(3)==0?ItemStack.EMPTY:ingredient());
        for(int n=random.nextInt(12)==0?2:1;n>0;n--){
          var book=ItemStack.CODEC.parse(ops,snbt("{id:'minecraft:written_book',count:"+(1+random.nextInt(16))+",components:{'minecraft:written_book_content':"+written(false,false)
            +(random.nextInt(4)==0?",'minecraft:custom_name':'Mine'":"")+(random.nextInt(6)==0?",'minecraft:enchantment_glint_override':0b":"")+"}}")).getOrThrow();
          cells.set(random.nextInt(cells.size()),book);
        }
        var input=CraftingInput.of(size,size,cells);var row=new JsonObject();
        var before=new JsonArray();cells.forEach(stack->before.add(hex(stack)));row.add("cells",before);
        var recipe=manager.getRecipeFor(RecipeType.CRAFTING,input,null);
        if(recipe.isPresent()){
          row.addProperty("result",hex(recipe.get().value().assemble(input)));
          // The input is trimmed to its filled cells; put each remainder back at its cell.
          var positioned=CraftingInput.ofPositioned(size,size,cells);var remaining=recipe.get().value().getRemainingItems(positioned.input());
          var left=new String[cells.size()];
          for(int y=0;y<positioned.input().height();y++)for(int x=0;x<positioned.input().width();x++){
            var stack=remaining.get(x+y*positioned.input().width());
            if(!stack.isEmpty())left[x+positioned.left()+(y+positioned.top())*size]=hex(stack);
          }
          row.add("left",new Gson().toJsonTree(left));
        }
        rows.add(row);
      }
    }
    out.add("grids",rows);
  }

  static RecipeManager manager(HolderLookup.Provider initial,MultiPackResourceManager resources)throws Exception{
    var built=RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY);
    var pending=net.minecraft.tags.TagLoader.loadTagsForExistingRegistries(resources,built);
    var statics=net.minecraft.tags.TagLoader.buildUpdatedLookups(built,pending);
    var staticKeys=statics.stream().map(r->r.key()).collect(Collectors.toSet());
    var base=HolderLookup.Provider.create(Stream.concat(initial.listRegistries().filter(r->!staticKeys.contains(r.key())),statics.stream()));
    var loaded=RegistryDataLoader.load(resources,base.listRegistries().toList(),RegistryDataLoader.RELOADABLE_REGISTRIES,Runnable::run).join();
    var keys=loaded.listRegistryKeys().collect(Collectors.toSet());
    var lookup=HolderLookup.Provider.create(Stream.concat(base.listRegistries().filter(r->!keys.contains(r.key())),loaded.listRegistries()));
    for(var tags:pending)tags.apply();
    return new RecipeManager(lookup);
  }
}
