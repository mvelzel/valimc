import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.resources.*;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockBehaviour;

/**
 * Where vanilla's own definitions name a tag, for the facts that hold what vanilla's tag made of
 * it (VMC-008b2, `Valimc.Data.TagFacts`): the tags of enchantments' item and exclusive sets, of
 * each rule of a tool, of who may wear an item and of the trade sets; the blocks whose suffocation
 * is a predicate of their own and asks no tag; and the features each placed feature stands for, of
 * which bone meal grows those of a tag.
 */
public class TagSourcesOracle {
  static String tag(HolderSet<?> set){return set.unwrapKey().map(k->k.location().toString()).orElse(null);}
  static void put(JsonObject to,String name,HolderSet<?> set){String tag=tag(set);if(tag!=null)to.addProperty(name,tag);}

  public static void main(String[] a)throws Exception{
    var lookup=MiningToolOracle.initialize();var out=new JsonObject();
    out.addProperty("version","26.3");out.addProperty("data_version",5023);out.addProperty("server_sha1","33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    var enchantments=new TreeMap<String,JsonObject>();
    lookup.lookupOrThrow(Registries.ENCHANTMENT).listElements().forEach(h->{
      var e=new JsonObject();var d=h.value().definition();
      put(e,"supported_items",d.supportedItems());d.primaryItems().ifPresent(s->put(e,"primary_items",s));put(e,"exclusive_set",h.value().exclusiveSet());
      if(e.size()>0)enchantments.put(h.key().identifier().toString(),e);
    });
    var tools=new JsonObject();var worn=new JsonObject();
    for(var item:BuiltInRegistries.ITEM){
      String name=BuiltInRegistries.ITEM.getKey(item).toString();
      var tool=item.components().get(DataComponents.TOOL);
      if(tool!=null){var rules=new JsonArray();tool.rules().forEach(r->rules.add(tag(r.blocks())));tools.add(name,rules);}
      var equippable=item.components().get(DataComponents.EQUIPPABLE);
      if(equippable!=null)equippable.allowedEntities().ifPresent(s->put(worn,name,s));
    }
    var trades=new TreeMap<String,String>();
    lookup.lookupOrThrow(Registries.TRADE_SET).listElements().forEach(h->{String tag=tag(h.value().trades());if(tag!=null)trades.put(h.key().identifier().toString(),tag);});
    // The default predicate is one lambda, stone's; whoever has another decides without the tag.
    var suffocating=BlockBehaviour.BlockStateBase.class.getDeclaredField("isSuffocating");suffocating.setAccessible(true);
    var usual=suffocating.get(Blocks.STONE.defaultBlockState()).getClass();var own=new JsonArray();
    for(var block:BuiltInRegistries.BLOCK)if(suffocating.get(block.defaultBlockState()).getClass()!=usual)own.add(BuiltInRegistries.BLOCK.getKey(block).toString());
    var features=lookup.lookupOrThrow(Registries.PLACED_FEATURE);var placed=new TreeMap<String,JsonArray>();
    features.listElements().forEach(h->{
      var list=new JsonArray();h.value().getFeatures().forEach(f->f.unwrapKey().ifPresent(k->list.add(k.identifier().toString())));
      if(!list.isEmpty())placed.put(h.key().identifier().toString(),list);
    });
    var gson=new Gson();
    out.add("enchantments",gson.toJsonTree(enchantments));out.add("tools",tools);out.add("equippable",worn);out.add("trade_sets",gson.toJsonTree(trades));
    out.add("own_suffocation",own);out.add("placed_features",gson.toJsonTree(placed));
    var text=new StringBuilder("{");String next="\n";
    for(var e:out.entrySet()){text.append(next).append(new JsonPrimitive(e.getKey())).append(":").append(e.getValue());next=",\n";}
    Files.writeString(Path.of(a[0]),text.append("\n}\n"));
    System.out.println("PASS: "+enchantments.size()+" enchantments, "+tools.size()+" tools, "+worn.size()+" worn items, "+trades.size()+" trade sets, "+own.size()+" blocks and "+placed.size()+" placed features.");
  }
}
