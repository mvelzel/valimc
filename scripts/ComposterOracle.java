import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.HolderGetter;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.server.Bootstrap;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.ComposterBlock;
import net.minecraft.world.level.storage.loot.LootContext;
import net.minecraft.world.level.storage.loot.LootParams;
import net.minecraft.world.level.storage.loot.parameters.LootContextParamSets;
import net.minecraft.world.level.storage.loot.parameters.LootContextParams;
import net.minecraft.world.phys.Vec3;

/**
 * What a composter takes (VMC-043n2). `facts OUT` writes each item with a
 * `minecraft:compostable` component and the chance in a hundred that one adds
 * a layer. The component's own provider is asked for its layers at every
 * level a composter takes items at, with every value its random can give: it
 * must draw `nextInt(100)` once and add one layer below the chance and none
 * from it on, except in an empty composter, where the first item always adds
 * one and draws nothing. Anything else fails, as the readers build on it.
 */
public class ComposterOracle {
  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    if (args.length != 2 || !args[0].equals("facts")) throw new IllegalArgumentException("facts OUT");
    WorldgenFactsOracle.loadRegistries(List.of()); // Binds the items' components.
    var lookup = VanillaRegistries.createReloadableLookup(VanillaRegistries.createWorldLookup());
    var make = LootContext.class.getDeclaredConstructor(LootParams.class, RandomSource.class, HolderGetter.Provider.class);
    make.setAccessible(true);
    var chances = new TreeMap<String, Integer>();
    for (var item : BuiltInRegistries.ITEM) {
      var compostable = item.components().get(DataComponents.COMPOSTABLE);
      if (compostable == null) continue;
      var name = BuiltInRegistries.ITEM.getKey(item).toString();
      Integer chance = null;
      for (int level = 0; level < 7; level++) {
        var params = new LootParams.Builder(null)
            .withParameter(LootContextParams.BLOCK_STATE, Blocks.COMPOSTER.defaultBlockState().setValue(ComposterBlock.LEVEL, level))
            .withParameter(LootContextParams.ORIGIN, Vec3.ZERO)
            .create(LootContextParamSets.BLOCK_INTERACT);
        int adding = 0;
        for (int roll = 0; roll < 100; roll++) {
          var draws = new ArrayList<Integer>(); final int value = roll;
          var random = (RandomSource)Proxy.newProxyInstance(ComposterOracle.class.getClassLoader(), new Class<?>[]{RandomSource.class}, (p, m, a) -> {
            if (!m.getName().equals("nextInt") || a == null || a.length != 1) throw new AssertionError(name + " draws " + m);
            draws.add((Integer)a[0]); return value;
          });
          int layers = compostable.layers().get(make.newInstance(params, random, lookup), 0);
          if (level == 0 ? !draws.isEmpty() || layers != 1 : !(draws.equals(List.of(100)) || layers == 1 && draws.isEmpty()) || layers < 0 || layers > 1)
            throw new AssertionError(name + " at level " + level + " adds " + layers + " after " + draws);
          // One layer below the chance, none from it on.
          if (layers == 1 && adding != roll) throw new AssertionError(name + " adds a layer at " + roll + " but not below");
          adding += layers;
        }
        if (level == 0) continue;
        if (chance != null && chance != adding) throw new AssertionError(name + "'s chance changes with the level");
        chance = adding;
      }
      chances.put(name, chance);
    }
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    var items = new JsonObject(); chances.forEach(items::addProperty); out.add("chances", items);
    Files.writeString(Path.of(args[1]), new GsonBuilder().setPrettyPrinting().create().toJson(out) + "\n");
    System.out.println("PASS: " + chances.size() + " compostable items");
  }
}
