import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.server.Bootstrap;
import net.minecraft.world.entity.*;
import net.minecraft.world.phys.*;

/** Actual AABB strict segment entry (`AABB.clip`). */
public class SweptContactOracle {
  private static JsonArray vec(Vec3 v){var a=new JsonArray();a.add(v.x);a.add(v.y);a.add(v.z);return a;}
  private static JsonArray box(AABB b){var a=new JsonArray();for(double n:new double[]{b.minX,b.minY,b.minZ,b.maxX,b.maxY,b.maxZ})a.add(n);return a;}
  public static void main(String[] args)throws Exception{
    SharedConstants.tryDetectVersion();Bootstrap.bootStrap();var clips=new JsonArray();
    for(var from:List.of(new Vec3(0,64,.5),new Vec3(.5,64.5,.5),new Vec3(-1,65,.5)))
      for(var to:List.of(new Vec3(2,64,.5),new Vec3(2,64.5,.5),new Vec3(.5,64.5,.5),new Vec3(-1,65,.5))){
        var b=new AABB(0,64,0,1,65,1);var c=new JsonObject();c.add("box",box(b));c.add("from",vec(from));c.add("to",vec(to));c.add("clip",b.clip(from,to).map(SweptContactOracle::vec).orElse(null));clips.add(c);
      }
    var out=new JsonObject();out.add("clips",clips);Files.writeString(Path.of(args[0]),new GsonBuilder().serializeNulls().create().toJson(out));System.out.println("PASS: "+clips.size()+" strict segment clips.");
  }
}
