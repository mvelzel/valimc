import com.google.gson.*;
import io.netty.buffer.Unpooled;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.network.*;
import net.minecraft.network.protocol.common.ClientboundUpdateTagsPacket;
import net.minecraft.resources.*;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.tags.*;

/**
 * Tags of data packs (VMC-008b1). Each scenario is two packs, one over the other, whose files
 * add to, replace and hide tags of every registry, vanilla's and their own: optional entries,
 * tags in tags, names of nothing and broken files. No tags hold each other: which reference of
 * a circle does not count hangs on the order of a Java HashMap. Vanilla's own loader says what
 * the tags are then, and `update_tags` what a client is sent, its maps in the order of the names
 * (vanilla's are in no order).
 *
 *     PackTagsOracle OUT
 */
public class PackTagsOracle {
  static final int SCENARIOS=16;
  static final Gson gson=new Gson();
  static Random random=new Random(8001);
  static final List<String> SERVER_ONLY=List.of("villager_trade","worldgen/feature","worldgen/structure");
  static final List<String> SCREEN_ONLY=List.of("worldgen/world_preset","worldgen/flat_level_generator_preset");
  record Source(ResourceKey<? extends Registry<Object>> key,HolderLookup.RegistryLookup<Object> lookup,List<String> names,Map<String,Integer> ids,List<String> tags,Map<String,Set<String>> holds){}

  static boolean one(int in){return random.nextInt(in)==0;}
  static <T> T pick(List<T> of){return of.get(random.nextInt(of.size()));}

  static JsonElement entry(Source source,List<String> own){
    if(one(500))return JsonParser.parseString(pick(List.of("3","{}","\"Not A Name\"","{\"id\":\"stone\",\"required\":\"yes\"}","null","[\"stone\"]")));
    boolean wrong=one(40);
    String name=wrong?(one(2)?"#t:nowhere":"t:nothing"):one(3)?"#"+(one(2)||source.tags.isEmpty()?pick(own):pick(source.tags)):pick(source.names);
    if(one(3))name=name.replace("minecraft:","");
    if(!wrong&&!one(5)||wrong&&one(4))return new JsonPrimitive(name);
    var entry=new JsonObject();entry.addProperty("id",name);if(!one(6)||wrong)entry.addProperty("required",false);
    return entry;
  }
  /** The tag an entry names, or null. */
  static String held(JsonElement entry){
    var id=entry.isJsonObject()?entry.getAsJsonObject().get("id"):entry;
    if(id==null||!id.isJsonPrimitive()||!id.getAsString().startsWith("#"))return null;
    return Identifier.parse(id.getAsString().substring(1)).toString();
  }
  static boolean reaches(Map<String,Set<String>> holds,String from,String to){
    return from.equals(to)||holds.getOrDefault(from,Set.of()).stream().anyMatch(next->reaches(holds,next,to));
  }
  static String file(Source source,Map<String,Set<String>> holds,List<String> own,String self){
    if(one(60))return pick(List.of("{","[]","{\"values\":{}}","{\"values\":[],\"replace\":3}","{\"replace\":true}"));
    var form=new JsonObject();var values=new JsonArray();
    for(int n=random.nextInt(5);n>0;n--){
      var entry=entry(source,own);String held=held(entry);
      if(held!=null){
        if(reaches(holds,held,self))continue;
        holds.computeIfAbsent(self,k->new HashSet<>()).add(held);
      }
      values.add(entry);
    }
    form.add("values",values);if(one(4))form.addProperty("replace",!one(5));
    return gson.toJson(form);
  }

  @SuppressWarnings({"unchecked","rawtypes"})
  public static void main(String[] args)throws Exception{
    var registries=RecipeBookOracle.load();
    var sources=new ArrayList<Source>();
    var vanillaPack=ServerPacksSource.createVanillaPackSource().fullResources();
    var lookups=new TreeMap<String,HolderLookup.RegistryLookup<Object>>();
    BuiltInRegistries.REGISTRY.forEach(r->lookups.put(r.key().identifier().getPath(),(HolderLookup.RegistryLookup)r));
    registries.listRegistries().forEach(r->lookups.putIfAbsent(r.key().identifier().getPath(),(HolderLookup.RegistryLookup)r));
    var synced=RegistryDataLoader.SYNCHRONIZED_REGISTRIES.stream().map(d->d.key().identifier().getPath()).collect(Collectors.toSet());
    try(var vanilla=new MultiPackResourceManager(PackType.SERVER_DATA,List.of(vanillaPack))){
      for(var e:lookups.entrySet()){
        String name=e.getKey();var lookup=e.getValue();
        var builtin=(Registry)BuiltInRegistries.REGISTRY.getValue(Identifier.withDefaultNamespace(name));
        if(SCREEN_ONLY.contains(name)||builtin==null&&!synced.contains(name)&&!SERVER_ONLY.contains(name))continue;
        var elements=new ArrayList<String>();
        if(builtin!=null)for(int id=0;id<builtin.size();id++)elements.add(builtin.getKey(builtin.byIdOrThrow(id)).toString());
        else lookup.listElementIds().map(k->k.identifier().toString()).sorted().forEach(elements::add);
        if(elements.isEmpty())continue;
        var ids=new HashMap<String,Integer>();for(int id=0;id<elements.size();id++)ids.put(elements.get(id),id);
        var holds=new TreeMap<String,Set<String>>();
        for(var file:vanilla.listResources("tags/"+name,id->id.getPath().endsWith(".json")).entrySet())try(var reader=file.getValue().openAsReader()){
          var held=new HashSet<String>();
          for(var value:JsonParser.parseReader(reader).getAsJsonObject().getAsJsonArray("values"))if(held(value)!=null)held.add(held(value));
          holds.put(file.getKey().withPath(p->p.substring(("tags/"+name+"/").length(),p.length()-5)).toString(),held);
        }
        sources.add(new Source((ResourceKey)lookup.key(),lookup,elements,ids,List.copyOf(holds.keySet()),holds));
      }
    }
    var dir=Files.createTempDirectory("pack-tags");var worlds=new JsonArray();int count=0;
    for(int number=0;number<SCENARIOS;number++){
      var packs=List.of(new TreeMap<String,String>(),new TreeMap<String,String>());
      String format="{\"pack\":{\"description\":\"\",\"min_format\":121,\"max_format\":121}";
      packs.get(0).put("pack.mcmeta",format+"}");
      packs.get(1).put("pack.mcmeta",format+(number%3==0?"}":",\"filter\":{\"block\":[{\"namespace\":\"minecraft\",\"path\":\"tags/(item|block|worldgen/biome)/.*(wood|is_).*\"},{\"namespace\":\"t\",\"path\":\"/(hidden|r1)\"}]}}"));
      for(var source:sources){
        String root="tags/"+source.key.identifier().getPath()+"/";
        if(source.tags.isEmpty()&&!one(4))continue;
        var own=List.of("t:a","t:b/c","t:hidden","t:r1","u:a","t:d");
        var holds=new HashMap<String,Set<String>>();source.holds.forEach((tag,held)->holds.put(tag,new HashSet<>(held)));
        for(var pack:packs){
          for(int n=random.nextInt(7);n>0;n--){
            String tag=one(3)||source.tags.isEmpty()?pick(own):pick(source.tags);
            var id=Identifier.parse(tag);
            pack.put("data/"+id.getNamespace()+"/"+root+id.getPath()+".json",file(source,holds,own,tag));
          }
        }
      }
      var resources=new ArrayList<PackResources>();resources.add(vanillaPack);
      for(int pack=0;pack<2;pack++)resources.add(PackRecipesOracle.open("file/"+pack,PackRecipesOracle.write(dir.resolve(""+number),""+pack,packs.get(pack))));
      var world=new JsonObject();var files=new JsonArray();
      for(var pack:packs)files.add(gson.toJsonTree(pack));
      world.add("packs",files);
      var tags=new JsonObject();
      var sent=new LinkedHashMap<ResourceKey<? extends Registry<?>>,TagNetworkSerialization.NetworkPayload>();
      try(var manager=new MultiPackResourceManager(PackType.SERVER_DATA,resources)){
        for(var source:sources){
          Map<TagKey<Object>,List<Holder<Object>>> loaded=TagLoader.<Object>loadTagsForRegistry(manager,source.key,(TagLoader.ElementLookup)(id,required)->(Optional)source.lookup.get(ResourceKey.create(source.key,id)));
          if(loaded.isEmpty())continue;
          String name=source.key.identifier().getPath();var payload=new LinkedHashMap<Identifier,it.unimi.dsi.fastutil.ints.IntList>();
          var out=new JsonObject();
          loaded.entrySet().stream().sorted(Comparator.comparing(e->e.getKey().location().toString())).forEach(e->{
            var members=e.getValue().stream().map(h->h.unwrapKey().orElseThrow().identifier().toString()).toList();
            payload.put(e.getKey().location(),new it.unimi.dsi.fastutil.ints.IntArrayList(members.stream().mapToInt(source.ids::get).toArray()));
            out.add(e.getKey().location().toString(),gson.toJsonTree(members));
          });
          count+=payload.size();
          if(SERVER_ONLY.contains(name))tags.add("minecraft:"+name,out);
          else sent.put(source.key,new TagNetworkSerialization.NetworkPayload(payload));
        }
      }
      var sorted=new LinkedHashMap<ResourceKey<? extends Registry<?>>,TagNetworkSerialization.NetworkPayload>();
      sent.entrySet().stream().sorted(Comparator.comparing(e->e.getKey().identifier().toString())).forEach(e->sorted.put(e.getKey(),e.getValue()));
      var buffer=new FriendlyByteBuf(Unpooled.buffer());
      ClientboundUpdateTagsPacket.STREAM_CODEC.encode(buffer,new ClientboundUpdateTagsPacket(sorted));
      var bytes=new byte[buffer.readableBytes()];buffer.readBytes(bytes);
      world.addProperty("update_tags",HexFormat.of().formatHex(bytes));
      world.add("server_only",tags);worlds.add(world);
    }
    Files.writeString(Path.of(args[0]),gson.toJson(worlds));
    System.out.println("PASS: "+SCENARIOS+" worlds with "+count+" tags of "+sources.size()+" registries.");
  }
}
