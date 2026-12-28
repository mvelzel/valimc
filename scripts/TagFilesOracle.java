import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.Registry;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;

/**
 * Vanilla's tags as its pack writes them, by registry (VMC-008b1): the first file, which the
 * tags of data packs are laid over. A tag may hold others. It also names the entries of every
 * registry of the game's own in the order of their ids, for the tags of packs. The second file gives the tags of
 * the registries no client is told of, with every entry they hold, as names.
 */
public class TagFilesOracle {
  /** Registries a server asks for tags of and tells no client. */
  static final List<String> SERVER_ONLY=List.of("villager_trade","worldgen/feature","worldgen/structure");

  static void write(Path path,TreeMap<String,TreeMap<String,JsonArray>> registries,TreeMap<String,JsonArray> entries)throws Exception{
    var text=new StringBuilder("{\"version\":\""+Pin.VERSION+"\",\n\"data_version\":"+Pin.DATA_VERSION+",\n\"server_sha1\":\""+Pin.SERVER_SHA1+"\",\n\"tags\":{");
    String next="\n";
    for(var registry:registries.entrySet()){
      text.append(next).append(new JsonPrimitive(registry.getKey())).append(":{");next=",\n";
      String separator="\n";
      for(var tag:registry.getValue().entrySet()){text.append(separator).append(new JsonPrimitive(tag.getKey())).append(":").append(tag.getValue());separator=",\n";}
      text.append("}");
    }
    text.append("\n}");
    if(entries!=null){
      text.append(",\n\"entries\":{");next="\n";
      for(var registry:entries.entrySet()){text.append(next).append(new JsonPrimitive(registry.getKey())).append(":").append(registry.getValue());next=",\n";}
      text.append("\n}");
    }
    Files.writeString(path,text.append("}\n"));
  }
  static <T> JsonArray names(Registry<T> registry){
    var names=new JsonArray();
    for(int id=0;id<registry.size();id++)names.add(registry.getKey(registry.byIdOrThrow(id)).toString());
    return names;
  }
  static void flat(TreeMap<String,JsonArray> tags,String tag,LinkedHashSet<String> out){
    for(var value:tags.get(tag)){String name=value.getAsString();if(name.startsWith("#"))flat(tags,name.substring(1),out);else out.add(name);}
  }
  public static void main(String[] a)throws Exception{
    SharedConstants.tryDetectVersion();Bootstrap.bootStrap();
    var files=new TreeMap<String,TreeMap<String,JsonArray>>();int count=0;
    try(var vanilla=new MultiPackResourceManager(PackType.SERVER_DATA,List.of(ServerPacksSource.createVanillaPackSource().fullResources()))){
      for(var file:vanilla.listResources("tags",id->id.getPath().endsWith(".json")).entrySet())try(var reader=file.getValue().openAsReader()){
        var form=JsonParser.parseReader(reader).getAsJsonObject();
        if(!form.keySet().equals(Set.of("values")))throw new AssertionError(file.getKey()+" says more than its values");
        var values=form.getAsJsonArray("values");
        for(var value:values)if(!value.isJsonPrimitive())throw new AssertionError(file.getKey()+" has an optional entry");
        var parts=file.getKey().getPath().replaceAll("^tags/|\\.json$","").split("/");
        int depth=parts[0].equals("worldgen")?2:1;
        String registry=String.join("/",Arrays.copyOf(parts,depth)),tag=String.join("/",Arrays.copyOfRange(parts,depth,parts.length));
        files.computeIfAbsent("minecraft:"+registry,k->new TreeMap<>()).put(file.getKey().getNamespace()+":"+tag,values);count++;
      }
    }
    var entries=new TreeMap<String,JsonArray>();
    for(var registry:BuiltInRegistries.REGISTRY)entries.put(registry.key().identifier().toString(),names(registry));
    write(Path.of(a[0]),files,entries);
    var server=new TreeMap<String,TreeMap<String,JsonArray>>();
    for(String registry:SERVER_ONLY){
      var tags=files.get("minecraft:"+registry);var out=new TreeMap<String,JsonArray>();
      for(String tag:tags.keySet()){var members=new LinkedHashSet<String>();flat(tags,tag,members);var list=new JsonArray();members.forEach(list::add);out.put(tag,list);}
      server.put("minecraft:"+registry,out);
    }
    write(Path.of(a[1]),server,null);
    System.out.println("PASS: "+count+" tag files of "+files.size()+" registries.");
  }
}
