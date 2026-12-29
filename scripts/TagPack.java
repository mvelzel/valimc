import com.google.gson.*;
import java.io.File;
import java.net.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.resources.*;
import net.minecraft.server.Bootstrap;

/**
 * A data pack that changes every tag of vanilla's (VMC-008b), and Mojang's own facts under it.
 *
 * `TagPack make DIR SEED`: a pack in DIR whose files replace each tag of each registry: about a
 * quarter of its entries go and one to three others come. A few tags stay, each named in KEEP
 * with the reason.
 *
 * `TagPack run DIR Oracle args...`: runs another oracle's `main` on a copy of the server jar in
 * which vanilla's own tag files are those of the pack, so whatever the oracle extracts is what
 * vanilla makes of these tags. The oracle gets a class loader of its own.
 */
public class TagPack {
  static final Set<String> KEEP=Set.of(
    // What the two fluids are; ValiMC keeps them (the ticket's differences).
    "fluid/water","fluid/lava");

  // Nor does a bed become a job: vanilla's villager forgets it without giving it back, and
  // ValiMC counts who remembers a place (VMC-008b5).
  // Nor does a mob float in air: vanilla's path finder looks for the top of what it floats in,
  // which would have none.
  static final Map<String,String> NEVER=Map.of("point_of_interest_type/acquirable_job_site","minecraft:home",
    "fluid/entity_floatable","minecraft:empty");

  public static void main(String[] a)throws Exception{
    if(a[0].equals("make"))make(Path.of(a[1]),Long.parseLong(a[2]));
    else run(Path.of(a[1]),a[2],Arrays.copyOfRange(a,3,a.length));
  }
  static Path serverJar(){
    for(String p:System.getProperty("java.class.path").split(File.pathSeparator))
      if(Path.of(p).getFileName().toString().startsWith("server-"))return Path.of(p);
    throw new AssertionError("no server jar on the class path");
  }

  static void make(Path pack,long seed)throws Exception{
    SharedConstants.tryDetectVersion();Bootstrap.bootStrap();
    var random=new Random(seed);
    try(var jar=FileSystems.newFileSystem(serverJar())){
      var data=jar.getPath("data/minecraft");var root=data.resolve("tags");
      var files=new TreeMap<String,Path>();
      try(var walk=Files.walk(root)){walk.filter(p->p.toString().endsWith(".json")).forEach(p->files.put(root.relativize(p).toString().replace(".json",""),p));}
      for(var e:files.entrySet()){
        String registry=registry(e.getKey());
        if(KEEP.contains(e.getKey()))continue;
        var members=new ArrayList<>(flat(root,registry,e.getKey().substring(registry.length()+1),new LinkedHashSet<>()));
        var all=elements(data,registry);
        members.removeIf(m->random.nextInt(4)==0);
        for(int n=1+random.nextInt(3);n>0;n--){var add=all.get(random.nextInt(all.size()));if(!members.contains(add)&&!add.equals(NEVER.get(e.getKey())))members.add(add);}
        var json=new JsonObject();json.addProperty("replace",true);
        var values=new JsonArray();members.forEach(values::add);json.add("values",values);
        var out=pack.resolve("data/minecraft/tags/"+e.getKey()+".json");
        Files.createDirectories(out.getParent());Files.writeString(out,json.toString());
      }
    }
    Files.writeString(pack.resolve("pack.mcmeta"),"{\"pack\":{\"description\":\"tags\",\"min_format\":121,\"max_format\":121}}");
  }
  static String registry(String file){
    var parts=file.split("/");return parts[0].equals("worldgen")?parts[0]+"/"+parts[1]:parts[0];
  }
  static Set<String> flat(Path root,String registry,String tag,Set<String> out)throws Exception{
    for(var v:JsonParser.parseString(Files.readString(root.resolve(registry+"/"+tag+".json"))).getAsJsonObject().getAsJsonArray("values")){
      String id=v.isJsonObject()?v.getAsJsonObject().get("id").getAsString():v.getAsString();
      if(id.startsWith("#"))flat(root,registry,id.substring(id.indexOf(':')+1),out);else out.add(id);
    }
    return out;
  }
  /** A registry's entries: the game's own, or the files that vanilla's pack has for it. */
  static List<String> elements(Path data,String registry)throws Exception{
    var own=BuiltInRegistries.REGISTRY.getValue(Identifier.withDefaultNamespace(registry));
    if(own!=null)return own.keySet().stream().map(Identifier::toString).sorted().toList();
    var dir=data.resolve(registry);
    try(var walk=Files.walk(dir)){return walk.filter(p->p.toString().endsWith(".json")).map(p->"minecraft:"+dir.relativize(p).toString().replace(".json","")).sorted().toList();}
  }

  /** ValiMC's generated tags, by numeric ids, with those of the pack for vanilla's. */
  static String data(Path pack,String vanilla)throws Exception{
    SharedConstants.tryDetectVersion();Bootstrap.bootStrap();
    var synced=JsonParser.parseString(Files.readString(Path.of("priv/protocol/registries.json"))).getAsJsonObject();
    var all=JsonParser.parseString(vanilla).getAsJsonObject();
    for(var registry:all.entrySet()){
      String path=registry.getKey().substring("minecraft:".length());
      var own=BuiltInRegistries.REGISTRY.getValue(Identifier.withDefaultNamespace(path));
      var tags=registry.getValue().getAsJsonObject();
      for(String tag:List.copyOf(tags.keySet())){
        var file=pack.resolve("data/minecraft/tags/"+path+"/"+tag.substring("minecraft:".length())+".json");
        if(!Files.exists(file))continue;
        var ids=new JsonArray();
        for(var name:JsonParser.parseString(Files.readString(file)).getAsJsonObject().getAsJsonArray("values"))
          ids.add(own!=null?id(own,name.getAsString()):synced.getAsJsonArray(registry.getKey()).asList().indexOf(name));
        tags.add(tag,ids);
      }
    }
    return all.toString();
  }
  static <T> int id(net.minecraft.core.Registry<T> registry,String name){return registry.getId(registry.getValue(Identifier.parse(name)));}

  static void run(Path pack,String oracle,String[] args)throws Exception{
    var jar=Files.createTempFile("tagged-server-",".jar");
    Files.copy(serverJar(),jar,StandardCopyOption.REPLACE_EXISTING);
    try(var fs=FileSystems.newFileSystem(jar);var walk=Files.walk(pack.resolve("data"))){
      for(var p:walk.filter(Files::isRegularFile).toList()){
        var at=fs.getPath(pack.relativize(p).toString());Files.createDirectories(at.getParent());
        Files.copy(p,at,StandardCopyOption.REPLACE_EXISTING);
      }
    }
    var urls=new ArrayList<URL>();
    for(String p:System.getProperty("java.class.path").split(File.pathSeparator))
      urls.add((Path.of(p).equals(serverJar())?jar:Path.of(p)).toUri().toURL());
    // An oracle may read the tags of ValiMC's generated data. `TagClassOracle` wants vanilla's there.
    var data=Path.of("priv/protocol/tags.json");
    if(Files.isSymbolicLink(data)&&!oracle.equals("TagClassOracle")){
      String tags=data(pack,Files.readString(data));Files.delete(data);Files.writeString(data,tags);
    }
    // An oracle that counts on vanilla's tags in a check of its own leaves it out.
    System.setProperty("valimc.tag_pack","changed");
    var loader=new URLClassLoader(urls.toArray(URL[]::new),ClassLoader.getPlatformClassLoader());
    Thread.currentThread().setContextClassLoader(loader);
    Runtime.getRuntime().addShutdownHook(new Thread(()->jar.toFile().delete()));
    loader.loadClass(oracle).getMethod("main",String[].class).invoke(null,(Object)args);
  }
}
