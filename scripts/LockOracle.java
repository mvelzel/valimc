import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.nbt.*;
import net.minecraft.resources.RegistryOps;
import net.minecraft.util.ProblemReporter;
import net.minecraft.world.LockCode;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.storage.*;

/**
 * Original observations of container locks (VMC-051f2): what `LockCode` reads
 * of a `lock` field, how it writes it again, and which stacks open it.
 */
public class LockOracle {
  static final String[] LOCKS={
    "{}","\"key\"","7","{items:'minecraft:stick'}","{items:'stick'}","{items:['stick','minecraft:tripwire_hook']}",
    "{items:'#minecraft:swords'}","{items:'#minecraft:no_such_tag'}","{items:'minecraft:no_such_item'}","{items:[]}",
    "{count:2}","{count:{min:2}}","{count:{max:3}}","{count:{min:2,max:3}}","{count:{min:3,max:2}}","{count:'x'}","{count:0}",
    "{components:{'minecraft:custom_name':'Key'}}","{components:{'minecraft:custom_name':{text:'Key'}}}",
    "{components:{custom_name:'Key'},items:'stick',count:1}","{components:{'minecraft:damage':5}}",
    "{components:{'minecraft:max_stack_size':64}}","{components:{'minecraft:no_such':1}}","{components:{}}",
    "{components:{'minecraft:enchantments':{sharpness:3}}}","{components:{'minecraft:custom_data':{key:1}}}",
    "{predicates:{}}","{predicates:{'minecraft:custom_name':{}}}","{predicates:{'minecraft:max_damage':{}}}",
    "{predicates:{'minecraft:damage':{}}}","{predicates:{'minecraft:damage':{damage:5}}}",
    "{predicates:{'minecraft:damage':{durability:{max:1560}}}}","{predicates:{damage:{damage:{min:1},durability:{min:1}}}}",
    "{predicates:{'minecraft:enchantments':[]}}","{predicates:{'minecraft:enchantments':[{}]}}",
    "{predicates:{'minecraft:enchantments':[{enchantments:'minecraft:sharpness'}]}}",
    "{predicates:{'minecraft:enchantments':[{enchantments:'minecraft:sharpness',levels:{min:4}}]}}",
    "{predicates:{'minecraft:enchantments':[{enchantments:['minecraft:unbreaking','minecraft:sharpness'],levels:3}]}}",
    "{predicates:{'minecraft:enchantments':[{levels:{min:3}},{enchantments:'minecraft:unbreaking'}]}}",
    "{predicates:{'minecraft:enchantments':[{enchantments:'#minecraft:exclusive_set/damage'}]}}",
    "{predicates:{'minecraft:stored_enchantments':[{enchantments:'minecraft:mending'}]}}",
    "{predicates:{'minecraft:custom_data':{key:1}}}","{predicates:{'minecraft:custom_data':'{key:1}'}}",
    "{predicates:{'minecraft:custom_data':{list:[2]}}}","{predicates:{'minecraft:custom_data':{}}}",
    "{predicates:{'minecraft:no_such':{}}}","{items:'stick',other:1}",
    "{items:'stick',count:'x'}","{items:['stick','no_such_item']}","{components:{'minecraft:no_such':1,custom_name:'Key'}}",
    "{components:{damage:'x',custom_name:'Key'}}","{items:'stick',components:7}",
    "{predicates:{'minecraft:no_such':{},damage:{}}}","{predicates:{damage:{damage:'x'},custom_name:{}}}",
    "{predicates:{enchantments:[{enchantments:'no_such'}],custom_name:{}}}",
    "{predicates:{enchantments:[{enchantments:'sharpness'},{levels:'x'}]}}","{predicates:{custom_data:'{'},count:2}",
    "{predicates:{custom_name:7}}"
  };
  static final String[] STACKS={
    "{id:'stick'}","{id:'stick',count:2}","{id:'stick',count:3}","{id:'tripwire_hook',count:4}",
    "{id:'stick',components:{custom_name:'Key'}}","{id:'stick',components:{custom_name:{text:'Key'}}}",
    "{id:'stick',components:{custom_name:{text:'Key',color:'red'}}}","{id:'stick',components:{item_name:'Key'}}",
    "{id:'diamond_sword'}","{id:'diamond_sword',components:{damage:5}}",
    "{id:'diamond_sword',components:{enchantments:{sharpness:3}}}",
    "{id:'diamond_sword',components:{enchantments:{sharpness:4,unbreaking:3}}}",
    "{id:'enchanted_book',components:{stored_enchantments:{mending:1}}}",
    "{id:'paper',components:{custom_data:{key:1}}}","{id:'paper',components:{custom_data:{key:1,list:[1,2]}}}",
    "{id:'paper',components:{custom_data:{key:2}}}"
  };

  public static void main(String[] args) throws Exception {
    LoomOracle.registries();
    var ops=RegistryOps.create(NbtOps.INSTANCE,LoomOracle.access);
    var stacks=new ArrayList<ItemStack>();
    stacks.add(ItemStack.EMPTY);
    for(var text:STACKS)stacks.add(ItemStack.CODEC.parse(ops,TagParser.parseCompoundFully(text)).getOrThrow());
    var rows=new JsonArray();
    for(var text:LOCKS) {
      var holder=TagParser.parseCompoundFully("{lock:"+text+"}");
      var lock=LockCode.fromTag(TagValueInput.create(ProblemReporter.DISCARDING,LoomOracle.access,holder));
      var output=TagValueOutput.createWithContext(ProblemReporter.DISCARDING,LoomOracle.access);
      lock.addToTag(output);
      var written=output.buildResult().get("lock");
      var row=new JsonObject();
      row.addProperty("lock",text);
      row.addProperty("locked",!lock.equals(LockCode.NO_LOCK));
      row.addProperty("written",written==null?null:written.toString());
      var opens=new JsonArray();for(var stack:stacks)opens.add(lock.unlocksWith(stack));
      row.add("opens",opens);
      rows.add(row);
    }
    var keys=new JsonArray();keys.add(JsonNull.INSTANCE);for(var text:STACKS)keys.add(text);
    var out=new JsonObject();
    out.addProperty("version",Pin.VERSION);out.addProperty("protocol",Pin.PROTOCOL);out.add("stacks",keys);out.add("locks",rows);
    Files.writeString(Path.of(args[0]),new GsonBuilder().serializeNulls().create().toJson(out));
    System.out.println("PASS: "+rows.size()+" locks against "+stacks.size()+" stacks through LockCode");
  }
}
