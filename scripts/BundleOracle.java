import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.util.RandomSource;
import net.minecraft.world.SimpleContainer;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EntityEquipment;
import net.minecraft.world.entity.player.*;
import net.minecraft.world.inventory.*;
import net.minecraft.world.item.BundleItem;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.component.BundleContents;

/**
 * Original observations of vanilla bundles (VMC-004b9): `BundleItem`'s click
 * overrides through a real `ChestMenu.clicked`, the selection packet's
 * `setSelectedBundleItemIndex`, and `onUseTick`'s drops over a whole use.
 */
public class BundleOracle {
  static sun.misc.Unsafe unsafe;

  static class BundleWorld extends net.minecraft.server.level.ServerLevel {
    List<String> sounds;
    private BundleWorld() { super(null,null,null,null,null,null, List.of(),false); }
    public RandomSource getRandom() { return RandomSource.create(0L); }
    public net.minecraft.world.flag.FeatureFlagSet enabledFeatures() { return net.minecraft.world.flag.FeatureFlags.DEFAULT_FLAGS; }
    public void playSound(Entity except,BlockPos pos,SoundEvent sound,SoundSource source,float volume,float pitch) {
      sounds.add(sound.location().toString());
    }
  }

  static class BundlePlayer extends Player {
    BundleWorld world;
    List<ItemStack> dropped;
    private BundlePlayer() { super(null,null); }
    public BundleWorld level() { return world; }
    public net.minecraft.world.level.GameType gameMode() { return net.minecraft.world.level.GameType.SURVIVAL; }
    public void awardStat(net.minecraft.stats.Stat<?> stat,int amount) {}
    public void awardStat(net.minecraft.stats.Stat<?> stat) {}
    public void playSound(SoundEvent sound,float volume,float pitch) { world.sounds.add(sound.location().toString()); }
    public net.minecraft.world.entity.item.ItemEntity drop(ItemStack stack,boolean thrown) {
      if(!stack.isEmpty())dropped.add(stack.copy());
      return null;
    }
    public net.minecraft.world.entity.item.ItemEntity drop(ItemStack stack,boolean random,boolean thrown) {
      if(!stack.isEmpty())dropped.add(stack.copy());
      return null;
    }
    public net.minecraft.world.entity.item.ItemEntity drop(ItemStack stack,boolean random,net.minecraft.util.Prediction prediction) {
      if(!stack.isEmpty())dropped.add(stack.copy());
      return null;
    }
    public boolean isSilent() { return false; }
    public boolean isSpectator() { return false; }
    public boolean isCreative() { return false; }
  }

  static ItemStack item(String name,int count) { return TableMenuOracle.item(name,count); }

  // A bundle holding `items` in order, the first in front.
  static ItemStack bundle(String name,ItemStack... items) {
    var bundle=item(name,1);
    var contents=new BundleContents.Mutable();
    for(int i=items.length-1;i>=0;i--)contents.tryInsert(items[i].copy());
    bundle.set(DataComponents.BUNDLE_CONTENTS,contents.toImmutable());
    return bundle;
  }

  static ItemStack profile(int profile) {
    switch(profile) {
      case 0: return ItemStack.EMPTY;
      case 1: return item("bundle",1);
      case 2: return bundle("bundle",item("dirt",10));
      case 3: return bundle("bundle",item("stone",32),item("dirt",16));
      case 4: return bundle("bundle",item("ender_pearl",16));
      case 5: return bundle("bundle",bundle("bundle",item("dirt",32)));
      case 6: return bundle("red_bundle",item("egg",3),item("diamond_sword",1));
      case 7: return item("dirt",64);
      case 8: return item("dirt",10);
      case 9: return item("egg",16);
      case 10: return item("ender_pearl",5);
      case 11: return item("diamond_sword",1);
      case 12: return item("shulker_box",1);
      case 13: { var stack=item("stone",64);stack.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE,true);return stack; }
      default: throw new IllegalArgumentException("profile "+profile);
    }
  }
  static final int PROFILES=14;

  // [name, count, glint|null, contents|null], contents front first.
  static JsonElement encoded(ItemStack stack) {
    if(stack.isEmpty())return JsonNull.INSTANCE;
    var row=new JsonArray();
    row.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString());row.add(stack.getCount());
    var glint=stack.get(DataComponents.ENCHANTMENT_GLINT_OVERRIDE);
    row.add(glint==null?JsonNull.INSTANCE:new JsonPrimitive(glint));
    var contents=stack.get(DataComponents.BUNDLE_CONTENTS);
    if(contents==null)row.add(JsonNull.INSTANCE);
    else { var held=new JsonArray();contents.itemCopies().forEach(copy->held.add(encoded(copy)));row.add(held); }
    return row;
  }

  static BundlePlayer player() throws Exception {
    var world=(BundleWorld)unsafe.allocateInstance(BundleWorld.class);world.sounds=new ArrayList<>();
    var owner=(BundlePlayer)unsafe.allocateInstance(BundlePlayer.class);owner.world=world;owner.dropped=new ArrayList<>();
    var field=Player.class.getDeclaredField("abilities");field.setAccessible(true);field.set(owner,new Abilities());
    var inventory=new Inventory(owner,new EntityEquipment());
    field=Player.class.getDeclaredField("inventory");field.setAccessible(true);field.set(owner,inventory);
    return owner;
  }

  static JsonArray ints(int... values) { var row=new JsonArray();for(int v:values)row.add(v);return row; }

  static void click(JsonArray cases,int slotProfile,int cursorProfile,int slot,int[] selections,int button) throws Exception {
    var owner=player();
    var storage=new SimpleContainer(27);
    var menu=new ChestMenu(MenuType.GENERIC_9x3,17,owner.getInventory(),storage,3);
    menu.getSlot(slot).set(profile(slotProfile));
    menu.setCarried(profile(cursorProfile));
    for(int index:selections)menu.setSelectedBundleItemIndex(slot,index);
    var row=new JsonObject();
    row.addProperty("slot",slot);row.add("selections",ints(selections));row.addProperty("button",button);
    row.add("before",encoded(menu.getSlot(slot).getItem()));row.add("cursor",encoded(menu.getCarried()));
    menu.clicked(slot,button,ContainerInput.PICKUP,owner);
    if(!owner.dropped.isEmpty())throw new AssertionError("A pickup click dropped items");
    row.add("after",encoded(menu.getSlot(slot).getItem()));row.add("cursor_after",encoded(menu.getCarried()));
    var sounds=new JsonArray();for(var s:owner.world.sounds)sounds.add(s);row.add("sounds",sounds);
    cases.add(row);
  }

  // A whole use: `onUseTick` from 200 down to 1, as `updateUsingItem` calls it.
  static void use(JsonArray uses,int profile,int[] selections) throws Exception {
    var owner=player();
    var stack=profile(profile);
    owner.getInventory().setItem(0,stack);
    for(int index:selections)BundleItem.toggleSelectedItem(stack,index);
    var row=new JsonObject();row.add("bundle",encoded(stack));row.add("selections",ints(selections));
    var drops=new JsonArray();
    int duration=stack.getUseDuration(owner);
    for(int remaining=duration;remaining>=1;remaining--) {
      int before=owner.dropped.size();
      stack.onUseTick(owner.level(),owner,remaining);
      if(owner.dropped.size()>before) {
        var drop=new JsonArray();drop.add(remaining);drop.add(encoded(owner.dropped.get(owner.dropped.size()-1)));drops.add(drop);
      }
    }
    row.addProperty("duration",duration);row.add("drops",drops);row.add("after",encoded(stack));
    var sounds=new JsonArray();for(var s:owner.world.sounds)sounds.add(s);row.add("sounds",sounds);
    uses.add(row);
  }

  public static void main(String[] args) throws Exception {
    MiningToolOracle.initialize();
    var field=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");field.setAccessible(true);unsafe=(sun.misc.Unsafe)field.get(null);
    int[][] selectionSets={{},{0},{1},{5},{1,1}};
    var cases=new JsonArray();
    for(int slot:new int[]{4,37})
      for(int slotProfile=0;slotProfile<PROFILES;slotProfile++)
        for(int cursorProfile=0;cursorProfile<PROFILES;cursorProfile++)
          for(int[] selections:(slotProfile>=1&&slotProfile<=6?selectionSets:new int[][]{{}}))
            for(int button:new int[]{0,1})click(cases,slotProfile,cursorProfile,slot,selections,button);
    var uses=new JsonArray();
    for(int profile=1;profile<=6;profile++)for(int[] selections:selectionSets)use(uses,profile,selections);
    var out=new JsonObject();out.addProperty("version",Pin.VERSION);out.addProperty("protocol",Pin.PROTOCOL);
    out.add("cases",cases);out.add("uses",uses);
    Files.writeString(Path.of(args[0]),new GsonBuilder().serializeNulls().create().toJson(out));
    System.out.println("PASS: "+cases.size()+" bundle clicks through ChestMenu.clicked and "+uses.size()+" whole bundle uses");
  }
}
