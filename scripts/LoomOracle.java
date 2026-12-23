import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.resources.*;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.world.entity.EntityEquipment;
import net.minecraft.world.entity.player.*;
import net.minecraft.world.inventory.*;
import net.minecraft.world.item.*;
import net.minecraft.world.item.crafting.*;
import net.minecraft.world.level.block.entity.*;

/**
 * Original observations of the loom (VMC-051f1): random clicks and buttons
 * through a real `LoomMenu`, with what it shows after each, and what
 * `BannerDuplicateRecipe` and `ShieldDecorationRecipe` make of random grids.
 */
public class LoomOracle {
  static RegistryAccess.Frozen access;

  static class LoomPlayer extends Player {
    BundleOracle.BundleWorld world;
    List<ItemStack> dropped;
    private LoomPlayer() { super(null,null); }
    public BundleOracle.BundleWorld level() { return world; }
    public RegistryAccess registryAccess() { return access; }
    public net.minecraft.world.level.GameType gameMode() { return net.minecraft.world.level.GameType.SURVIVAL; }
    public boolean canDropItems() { return true; }
    public boolean isSpectator() { return false; }
    public boolean isCreative() { return false; }
    public void awardStat(net.minecraft.stats.Stat<?> stat,int amount) {}
    public net.minecraft.world.entity.item.ItemEntity drop(ItemStack stack,boolean random,net.minecraft.util.Prediction prediction) {
      if(!stack.isEmpty())dropped.add(stack.copy());
      return null;
    }
  }

  static final String[] POOL={"white_banner","white_banner","red_banner","white_dye","red_dye","blue_dye",
    "creeper_banner_pattern","flow_banner_pattern","field_masoned_banner_pattern","bordure_indented_banner_pattern",
    "stone","white_wool"};

  static List<Holder.Reference<BannerPattern>> patterns() {
    return access.lookupOrThrow(Registries.BANNER_PATTERN).listElements().toList();
  }

  static ItemStack layered(ItemStack stack,Random random,int count) {
    var all=patterns();
    var layers=new BannerPatternLayers.Builder();
    for(int i=0;i<count;i++)layers.add(all.get(random.nextInt(all.size())),DyeColor.values()[random.nextInt(16)]);
    if(count>0)stack.set(DataComponents.BANNER_PATTERNS,layers.build());
    return stack;
  }

  static ItemStack random(Random random) {
    var item=BuiltInRegistries.ITEM.getValue(Identifier.parse(POOL[random.nextInt(POOL.length)]));
    var stack=new ItemStack(item);
    stack.setCount(1+random.nextInt(random.nextInt(3)==0?stack.getMaxStackSize():Math.min(3,stack.getMaxStackSize())));
    if(item instanceof BannerItem&&random.nextInt(3)>0)layered(stack,random,new int[]{1,4,5,5,6,7}[random.nextInt(6)]);
    if(random.nextInt(8)==0)stack.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE,true);
    return stack;
  }

  // [name, count, glint|null, layers|null, base colour|null, components taken off].
  static JsonElement encoded(ItemStack stack) {
    if(stack.isEmpty())return JsonNull.INSTANCE;
    var row=new JsonArray();
    row.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString());row.add(stack.getCount());
    var patch=stack.getComponentsPatch().split();
    var glint=patch.added().get(DataComponents.ENCHANTMENT_GLINT_OVERRIDE);
    row.add(glint==null?JsonNull.INSTANCE:new JsonPrimitive(glint));
    var layers=patch.added().get(DataComponents.BANNER_PATTERNS);
    if(layers==null)row.add(JsonNull.INSTANCE);
    else {
      var list=new JsonArray();
      for(var layer:layers.layers()) {
        var pair=new JsonArray();
        pair.add(layer.pattern().unwrapKey().orElseThrow().identifier().toString());pair.add(layer.color().getSerializedName());
        list.add(pair);
      }
      row.add(list);
    }
    var base=patch.added().get(DataComponents.BASE_COLOR);
    row.add(base==null?JsonNull.INSTANCE:new JsonPrimitive(base.getSerializedName()));
    var gone=new TreeSet<String>();
    for(var type:patch.removed())gone.add(BuiltInRegistries.DATA_COMPONENT_TYPE.getKey(type).toString());
    var removed=new JsonArray();gone.forEach(removed::add);row.add(removed);
    return row;
  }

  static LoomPlayer player(sun.misc.Unsafe unsafe) throws Exception {
    var owner=(LoomPlayer)unsafe.allocateInstance(LoomPlayer.class);
    owner.world=(BundleOracle.BundleWorld)unsafe.allocateInstance(BundleOracle.BundleWorld.class);
    owner.dropped=new ArrayList<>();
    var field=Player.class.getDeclaredField("abilities");field.setAccessible(true);field.set(owner,new Abilities());
    var inventory=new Inventory(owner,new EntityEquipment());
    field=Player.class.getDeclaredField("inventory");field.setAccessible(true);field.set(owner,inventory);
    return owner;
  }

  static int slot(Random random) {
    return switch(random.nextInt(8)) {
      case 0 -> 0;
      case 1 -> 1;
      case 2 -> 2;
      case 3,4 -> 3;
      case 5 -> random.nextInt(20)==0?-999:4+random.nextInt(36);
      default -> 31+random.nextInt(9);
    };
  }

  static JsonObject trace(sun.misc.Unsafe unsafe,Random random) throws Exception {
    var owner=player(unsafe);
    var menu=new LoomMenu(1,owner.getInventory());
    var before=new JsonArray();
    boolean full=random.nextInt(3)==0;
    for(int slot=4;slot<40;slot++) {
      if(slot>=31||random.nextInt(4)==0)menu.getSlot(slot).set(random(random));
      else if(full)menu.getSlot(slot).set(new ItemStack(Items.STONE,64));
      before.add(encoded(menu.getSlot(slot).getItem()));
    }
    // Most traces start with a banner that takes more and a dye.
    var inputs=new JsonArray();
    if(random.nextInt(4)>0) {
      var banner=layered(new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse("white_banner")),1+random.nextInt(16)),random,random.nextInt(6));
      menu.getBannerSlot().set(banner);
      menu.getDyeSlot().set(new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse("red_dye")),1+random.nextInt(64)));
    }
    for(int slot=0;slot<2;slot++)inputs.add(encoded(menu.getSlot(slot).getItem()));
    var steps=new JsonArray();
    for(int step=0;step<40;step++) {
      var row=new JsonArray();
      int size=menu.getSelectablePatterns().size();
      if(size>0&&random.nextInt(3)==0) {
        // A banner of six layers has no button at the client; past that ValiMC refuses.
        int layers=menu.getBannerSlot().getItem().getOrDefault(DataComponents.BANNER_PATTERNS,BannerPatternLayers.EMPTY).layers().size();
        int button=random.nextInt(size+1);
        if(layers<6) { row.add("button");row.add(button);row.add(0);menu.clickMenuButton(owner,button); }
      }
      if(row.isEmpty()) {
        int kind=random.nextInt(20);
        var input=kind<8?ContainerInput.PICKUP:kind<14?ContainerInput.QUICK_MOVE:kind<17?ContainerInput.SWAP:kind<19?ContainerInput.THROW:ContainerInput.PICKUP_ALL;
        int slot=slot(random);
        if(slot<0)input=ContainerInput.PICKUP;
        int button=input==ContainerInput.SWAP?(random.nextInt(6)==0?40:random.nextInt(9)):random.nextInt(2);
        // ValiMC drops at most five stacks at a click.
        if(input==ContainerInput.THROW&&slot==3&&Math.min(menu.getBannerSlot().getItem().getCount(),menu.getDyeSlot().getItem().getCount())>5)button=0;
        row.add(input.name().toLowerCase(Locale.ROOT));row.add(slot);row.add(button);
        menu.clicked(slot,button,input,owner);
      }
      row.add(menu.getSelectedBannerPatternIndex());row.add(menu.getSelectablePatterns().size());
      for(int slot=0;slot<4;slot++)row.add(encoded(menu.getSlot(slot).getItem()));
      row.add(encoded(menu.getCarried()));
      var dropped=new JsonArray();for(var stack:owner.dropped)dropped.add(encoded(stack));
      owner.dropped.clear();row.add(dropped);
      steps.add(row);
    }
    var after=new JsonArray();
    for(int slot=4;slot<40;slot++)after.add(encoded(menu.getSlot(slot).getItem()));
    var trace=new JsonObject();
    trace.add("inputs",inputs);trace.add("before",before);trace.add("steps",steps);trace.add("after",after);
    trace.add("offhand",encoded(owner.getInventory().getItem(40)));
    return trace;
  }

  // Every pattern, in the order the menu offers them, with and without an item.
  static JsonObject offers(sun.misc.Unsafe unsafe) throws Exception {
    var offers=new JsonObject();
    for(var item:BuiltInRegistries.ITEM) {
      var stack=new ItemStack(item);
      if(item!=Items.AIR&&!stack.has(DataComponents.PROVIDES_BANNER_PATTERNS))continue;
      var menu=new LoomMenu(1,player(unsafe).getInventory());
      menu.getBannerSlot().set(new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse("white_banner"))));
      menu.getDyeSlot().set(new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse("red_dye"))));
      menu.getPatternSlot().set(stack);
      var names=new JsonArray();
      for(var pattern:menu.getSelectablePatterns())names.add(pattern.unwrapKey().orElseThrow().identifier().toString());
      offers.add(BuiltInRegistries.ITEM.getKey(item).toString(),names);
    }
    return offers;
  }

  static JsonArray crafts(RecipeManager manager) {
    var random=new Random(51L);
    var rows=new JsonArray();
    String[] pool={"white_banner","white_banner","red_banner","shield","shield","stone"};
    for(int i=0;i<3000;i++) {
      int side=random.nextInt(4)==0?2:3;
      var grid=new ArrayList<ItemStack>(Collections.nCopies(side*side,ItemStack.EMPTY));
      int count=random.nextInt(8)==0?3:2;
      for(int n=0;n<count;n++) {
        var stack=new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(pool[random.nextInt(pool.length)])));
        stack.setCount(1+random.nextInt(stack.getMaxStackSize()));
        if(random.nextBoolean())layered(stack,random,new int[]{1,3,6,7}[random.nextInt(4)]);
        if(random.nextInt(4)==0)stack.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE,true);
        grid.set(random.nextInt(side*side),stack);
      }
      var row=new JsonObject();
      var cells=new JsonArray();for(var stack:grid)cells.add(encoded(stack));
      row.add("grid",cells);
      var placed=CraftingInput.ofPositioned(side,side,grid);
      var input=placed.input();
      var recipe=manager.getRecipeFor(RecipeType.CRAFTING,input,null);
      if(recipe.isPresent()) {
        row.addProperty("recipe",recipe.get().id().identifier().toString());
        row.add("result",encoded(recipe.get().value().assemble(input)));
        var left=new ArrayList<ItemStack>(Collections.nCopies(side*side,ItemStack.EMPTY));
        var remaining=recipe.get().value().getRemainingItems(input);
        for(int y=0;y<input.height();y++)for(int x=0;x<input.width();x++)
          left.set(x+placed.left()+(y+placed.top())*side,remaining.get(x+y*input.width()));
        var rest=new JsonArray();for(var stack:left)rest.add(encoded(stack));
        row.add("left",rest);
      }
      rows.add(row);
    }
    return rows;
  }

  static RecipeManager recipes(HolderLookup.Provider lookup,MultiPackResourceManager resources) {
    var tagged=access.listRegistries().toList();
    var known=new HashSet<Object>();tagged.forEach(registry->known.add(registry.key()));
    var base=HolderLookup.Provider.create(Stream.concat(lookup.listRegistries().filter(registry->!known.contains(registry.key())),tagged.stream()));
    var loaded=RegistryDataLoader.load(resources,base.listRegistries().toList(),RegistryDataLoader.RELOADABLE_REGISTRIES,Runnable::run).join();
    var keys=loaded.listRegistryKeys().collect(Collectors.toSet());
    return new RecipeManager(HolderLookup.Provider.create(
      Stream.concat(base.listRegistries().filter(registry->!keys.contains(registry.key())),loaded.listRegistries())));
  }

  // The registries a client holds, with tags, in `access`; returns the world's.
  static HolderLookup.Provider registries() throws Exception {
    SharedConstants.tryDetectVersion();
    Bootstrap.bootStrap();
    var lookup=VanillaRegistries.createWorldLookup();
    access=NetworkRegistries.load(lookup);
    // The items' default pattern sets are those of the registries with tags.
    BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(access).forEach(p->p.apply());
    return lookup;
  }

  public static void main(String[] args) throws Exception {
    var lookup=registries();
    var field=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");field.setAccessible(true);
    var unsafe=(sun.misc.Unsafe)field.get(null);
    var out=new JsonObject();
    out.addProperty("version","26.3");out.addProperty("protocol",777);
    out.add("offers",offers(unsafe));
    var traces=new JsonArray();
    for(int seed=0;seed<400;seed++)traces.add(trace(unsafe,new Random(seed)));
    out.add("traces",traces);
    try(var resources=new MultiPackResourceManager(PackType.SERVER_DATA,List.of(ServerPacksSource.createVanillaPackSource().fullResources()))) {
      out.add("crafts",crafts(recipes(lookup,resources)));
    }
    Files.writeString(Path.of(args[0]),new GsonBuilder().serializeNulls().create().toJson(out));
    System.out.println("PASS: "+traces.size()+" LoomMenu traces of 40 steps and "+out.getAsJsonArray("crafts").size()+" grids of banners and shields");
  }
}
