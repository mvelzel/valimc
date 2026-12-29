/** Original native player-grid recipe observations; raw resources remain private. */
import com.google.gson.*;
import java.util.*;
import java.nio.file.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.resources.*;
import net.minecraft.world.item.*;
import net.minecraft.world.item.crafting.*;
public class PlayerCraftingOracle {
  // Actual menu/ResultSlot behavior, with world construction, networking and stats controlled.
  static class MenuWorld extends net.minecraft.server.level.ServerLevel {
    RecipeManager recipes;
    MenuWorld() { super(null,null,null,null,null,null, List.of(),false); }
    public RecipeManager recipeAccess() { return recipes; }
    public net.minecraft.world.flag.FeatureFlagSet enabledFeatures() { return net.minecraft.world.flag.FeatureFlags.DEFAULT_FLAGS; }
  }
  static class MenuPlayer extends net.minecraft.world.entity.player.Player {
    MenuWorld world;
    List<ItemStack> dropped;
    MenuPlayer() { super(null,null); }
    public MenuWorld level() { return world; }
    public boolean isSilent() { return true; }
    public net.minecraft.world.level.GameType gameMode() {
      return getAbilities().instabuild ? net.minecraft.world.level.GameType.CREATIVE : net.minecraft.world.level.GameType.SURVIVAL;
    }
    public void awardStat(net.minecraft.stats.Stat<?> stat,int amount) {}
    public net.minecraft.world.entity.item.ItemEntity drop(ItemStack stack,boolean random,net.minecraft.util.Prediction prediction) {
      if(!stack.isEmpty())dropped.add(stack.copy());
      return null;
    }
  }
  static class Menu extends net.minecraft.world.inventory.InventoryMenu {
    RecipeManager recipes;
    MenuWorld world;
    Menu(net.minecraft.world.entity.player.Inventory inventory,MenuPlayer player) {
      super(inventory,false,player);
      recipes=player.world.recipes;
      world=player.world;
    }
    public void slotsChanged(net.minecraft.world.Container container) {
      if(recipes==null)return;
      var input=getCraftSlots().asPositionedCraftInput().input();
      var recipe=recipes.getRecipeFor(RecipeType.CRAFTING,input,world);
      resultSlots.setItem(0,recipe.map(r->r.value().assemble(input)).orElse(ItemStack.EMPTY));
    }
  }
  static JsonElement stack(ItemStack stack) {
    if(stack.isEmpty())return JsonNull.INSTANCE;
    var row=new JsonArray();
    row.add(BuiltInRegistries.ITEM.getId(stack.getItem()));
    row.add(stack.getCount());
    var glint=stack.get(net.minecraft.core.component.DataComponents.ENCHANTMENT_GLINT_OVERRIDE);
    if(glint==null)row.add(JsonNull.INSTANCE);else row.add(glint);
    return row;
  }
  static ItemStack stack(String name,int count) {
    return name.isEmpty()?ItemStack.EMPTY:new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse("minecraft:"+name)),count);
  }
  static void observeMenu(RecipeManager recipes,JsonArray cases,boolean creative,Map<Integer,ItemStack> slots,ItemStack cursor,int[][] actions)throws Exception {
    var field=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");
    field.setAccessible(true);
    var unsafe=(sun.misc.Unsafe)field.get(null);
    var world=(MenuWorld)unsafe.allocateInstance(MenuWorld.class);
    world.recipes=recipes;
    var player=(MenuPlayer)unsafe.allocateInstance(MenuPlayer.class);
    player.world=world;
    player.dropped=new ArrayList<>();
    var abilities=new net.minecraft.world.entity.player.Abilities();
    abilities.instabuild=creative;
    field=net.minecraft.world.entity.player.Player.class.getDeclaredField("abilities");
    field.setAccessible(true);
    field.set(player,abilities);
    var inventory=new net.minecraft.world.entity.player.Inventory(player,new net.minecraft.world.entity.EntityEquipment());
    field=net.minecraft.world.entity.player.Player.class.getDeclaredField("inventory");
    field.setAccessible(true);
    field.set(player,inventory);
    var menu=new Menu(inventory,player);
    var before=new JsonArray();
    for(int slot=0;slot<46;slot++) {
      var value=slots.getOrDefault(slot,ItemStack.EMPTY);
      before.add(stack(value));
      if(slot!=0)menu.getSlot(slot).set(value.copy());
    }
    menu.setCarried(cursor.copy());
    var actionRows=new JsonArray();
    for(var action:actions) {
      var type=net.minecraft.world.inventory.ContainerInput.values()[action[0]];
      menu.clicked(action[1],action[2],type,player);
      actionRows.add(new Gson().toJsonTree(action));
    }
    var after=new JsonArray();
    for(int slot=0;slot<46;slot++)after.add(stack(menu.getSlot(slot).getItem()));
    var row=new JsonArray();
    row.add(creative);
    row.add(before);
    row.add(stack(cursor));
    row.add(actionRows);
    row.add(after);
    row.add(stack(menu.getCarried()));
    var dropped=new JsonArray();
    for(var item:player.dropped)dropped.add(stack(item));
    row.add(dropped);
    cases.add(row);
  }
  static void menus(RecipeManager manager,String path)throws Exception {
    var cases=new JsonArray();
    String[][] grids={
      {"oak_log","","",""},{"","","","oak_log"},{"bamboo","","",""},
      {"","oak_planks","","spruce_planks"},{"oak_planks","spruce_planks","birch_planks","jungle_planks"},
      {"iron_ingot","","","iron_ingot"},{"flint","iron_ingot","",""},{"bedrock","","",""}
    };
    String[] outputs={"oak_planks","oak_planks","bamboo_planks","stick","crafting_table","shears","flint_and_steel","stone"};
    int pickup=net.minecraft.world.inventory.ContainerInput.PICKUP.ordinal();
    int collect=net.minecraft.world.inventory.ContainerInput.PICKUP_ALL.ordinal();
    int move=net.minecraft.world.inventory.ContainerInput.QUICK_MOVE.ordinal();
    int swap=net.minecraft.world.inventory.ContainerInput.SWAP.ordinal();
    int drag=net.minecraft.world.inventory.ContainerInput.QUICK_CRAFT.ordinal();
    for(boolean creative:new boolean[]{false,true})for(int g=0;g<grids.length;g++)for(int amount:new int[]{1,2}) {
      var slots=new HashMap<Integer,ItemStack>();
      for(int i=0;i<4;i++)if(!grids[g][i].isEmpty())slots.put(i+1,stack(grids[g][i],amount));
      for(int button=0;button<2;button++) {
        int limit=stack(outputs[g],1).getMaxStackSize();
        for(int count=0;count<=limit;count++)observeMenu(manager,cases,creative,slots,count==0?ItemStack.EMPTY:stack(outputs[g],count),new int[][]{{pickup,0,button}});
        var patched=stack(outputs[g],1);
        patched.set(net.minecraft.core.component.DataComponents.ENCHANTMENT_GLINT_OVERRIDE,true);
        observeMenu(manager,cases,creative,slots,patched,new int[][]{{pickup,0,button}});
        observeMenu(manager,cases,creative,slots,stack("bedrock",2),new int[][]{{pickup,0,button}});
        observeMenu(manager,cases,creative,slots,ItemStack.EMPTY,new int[][]{{pickup,0,button},{pickup,0,button}});
        observeMenu(manager,cases,creative,slots,slots.values().iterator().next().copy(),new int[][]{{collect,0,button}});
      }
      observeMenu(manager,cases,creative,Map.of(1,stack("iron_helmet",1)),ItemStack.EMPTY,new int[][]{{move,1,0}});
      observeMenu(manager,cases,creative,Map.of(36,stack("oak_log",2)),ItemStack.EMPTY,new int[][]{{swap,4,0}});
      observeMenu(manager,cases,creative,Map.of(36,stack("oak_log",2)),ItemStack.EMPTY,new int[][]{{pickup,36,0},{pickup,1,1}});
      observeMenu(manager,cases,creative,Map.of(),stack("oak_planks",4),new int[][]{{drag,-999,0},{drag,0,1},{drag,1,1},{drag,2,1},{drag,3,1},{drag,4,1},{drag,-999,2}});
    }
    Files.writeString(Path.of(path),new Gson().toJson(cases));
    System.out.println("PASS: "+cases.size()+" actual InventoryMenu/ResultSlot contexts, both abilities, cursor boundaries, repetition, collection and input gestures.");
  }
  static void gestures(RecipeManager manager,String path)throws Exception {
    var cases=new JsonArray();
    for(boolean creative:new boolean[]{false,true})for(int amount:new int[]{1,2,17,64})for(var action:List.of(net.minecraft.world.inventory.ContainerInput.QUICK_MOVE,net.minecraft.world.inventory.ContainerInput.SWAP,net.minecraft.world.inventory.ContainerInput.CLONE)) {
      int[] buttons=action==net.minecraft.world.inventory.ContainerInput.SWAP?new int[]{0,8,40}:new int[]{0,1};
      for(int button:buttons)for(int layout=0;layout<8;layout++)for(boolean cursor:new boolean[]{false,true}) {
        var slots=new HashMap<Integer,ItemStack>();
        slots.put(1,stack("oak_log",amount));
        int target=button==40?45:36+button;
        if(layout>0)for(int slot=9;slot<=44;slot++)slots.put(slot,stack("bedrock",64));
        if(layout==1)slots.remove(44);
        if(layout==2)slots.put(44,stack("oak_planks",60));
        if(layout==3)slots.put(44,stack("oak_planks",62));
        if(layout==4)slots.put(44,stack("oak_planks",63));
        if(layout==5)slots.put(target,stack("oak_planks",60));
        if(layout==6)slots.put(target,stack("oak_planks",62));
        if(layout==7) {
          slots.put(target,stack("oak_planks",1));
          var patched=stack("oak_planks",60);
          patched.set(net.minecraft.core.component.DataComponents.ENCHANTMENT_GLINT_OVERRIDE,true);
          slots.put(44,patched);
        }
        observeMenu(manager,cases,creative,slots,cursor?stack("stone",1):ItemStack.EMPTY,new int[][]{{action.ordinal(),0,button}});
      }
    }
    for(boolean creative:new boolean[]{false,true}) {
      // One table consumes the bottom row; the remaining top row changes recipe.
      var slots=Map.of(1,stack("oak_planks",2),2,stack("oak_planks",2),3,stack("oak_planks",1),4,stack("oak_planks",1));
      observeMenu(manager,cases,creative,slots,ItemStack.EMPTY,new int[][]{{net.minecraft.world.inventory.ContainerInput.QUICK_MOVE.ordinal(),0,0}});
    }
    var profiles=profiles(manager,2);
    for(var entry:profiles) {
      var profile=entry.getAsJsonObject();
      int width=profile.get("width").getAsInt();
      var ingredients=profile.getAsJsonArray("ingredients");
      var slots=new HashMap<Integer,ItemStack>();
      for(int i=0;i<ingredients.size();i++)if(!ingredients.get(i).isJsonNull()) {
        int id=ingredients.get(i).getAsJsonArray().get(0).getAsInt();
        int slot=width==0?i:i/width*2+i%width;
        var input=new ItemStack(BuiltInRegistries.ITEM.byId(id));
        input.setCount(Math.min(2,input.getMaxStackSize()));
        slots.put(slot+1,input);
      }
      for(boolean creative:new boolean[]{false,true})for(var action:List.of(net.minecraft.world.inventory.ContainerInput.QUICK_MOVE,net.minecraft.world.inventory.ContainerInput.SWAP,net.minecraft.world.inventory.ContainerInput.CLONE))
        observeMenu(manager,cases,creative,slots,ItemStack.EMPTY,new int[][]{{action.ordinal(),0,0}});
    }
    Files.writeString(Path.of(path),new Gson().toJson(cases));
    System.out.println("PASS: "+cases.size()+" actual native result gesture contexts, including overflow drops and changed recipes.");
  }
  static void drops(RecipeManager manager,String path)throws Exception {
    gestures(manager,path);
    var cases=JsonParser.parseString(Files.readString(Path.of(path))).getAsJsonArray();
    var profiles=profiles(manager,2);
    for(var entry:profiles) {
      var profile=entry.getAsJsonObject();
      int width=profile.get("width").getAsInt();
      var ingredients=profile.getAsJsonArray("ingredients");
      var slots=new HashMap<Integer,ItemStack>();
      for(int i=0;i<ingredients.size();i++)if(!ingredients.get(i).isJsonNull()) {
        int id=ingredients.get(i).getAsJsonArray().get(0).getAsInt();
        int slot=width==0?i:i/width*2+i%width;
        var input=new ItemStack(BuiltInRegistries.ITEM.byId(id));
        input.setCount(Math.min(2,input.getMaxStackSize()));
        slots.put(slot+1,input);
      }
      for(boolean creative:new boolean[]{false,true})for(int button:new int[]{0,2,-1})for(boolean cursor:new boolean[]{false,true})
        observeMenu(manager,cases,creative,slots,cursor?stack("stone",1):ItemStack.EMPTY,new int[][]{{net.minecraft.world.inventory.ContainerInput.THROW.ordinal(),0,button}});
    }
    Files.writeString(Path.of(path),new Gson().toJson(cases));
    System.out.println("PASS: "+cases.size()+" actual native single result-drop and gesture contexts.");
  }
  @SuppressWarnings("unchecked") static List<Optional<Ingredient>> ingredients(CraftingRecipe r)throws Exception {
    if(r instanceof ShapedRecipe s)return s.getIngredients();
    var f=ShapelessRecipe.class.getDeclaredField("ingredients");
    f.setAccessible(true);
    return ((List<Ingredient>)f.get(r)).stream().map(Optional::of).toList();
  }
  /**
   * The ordinary recipes that fit a grid of `size` cells a side: `{width, height, ingredients}` each, the
   * ingredients as lists of items. Those that leave something behind or make a stack with components are the
   * stages `remainder_crafting` and `crafting`'s, two more are shadowed by a special recipe.
   */
  static JsonArray profiles(RecipeManager manager,int size)throws Exception {
    var rows=new JsonArray();
    for(var holder:manager.getRecipes()) {
      if(!(holder.value() instanceof CraftingRecipe recipe)||(recipe.getClass()!=ShapedRecipe.class&&recipe.getClass()!=ShapelessRecipe.class))continue;
      if(Set.of("firework_rocket_simple","decorated_pot_simple").contains(holder.id().identifier().getPath()))continue;
      var ingredients=ingredients(recipe);
      int width=recipe instanceof ShapedRecipe shape?shape.getWidth():0,height=recipe instanceof ShapedRecipe shape?shape.getHeight():0;
      if(width>size||height>size||width==0&&ingredients.size()>size*size)continue;
      var sets=new JsonArray();
      boolean returns=false;
      for(var ingredient:ingredients) {
        if(ingredient.isEmpty()) {
          sets.add(JsonNull.INSTANCE);
          continue;
        }
        var ids=new JsonArray();
        for(var item:ingredient.get().items().toList()) {
          ids.add(BuiltInRegistries.ITEM.getId(item.value()));
          if(item.value().getCraftingRemainder()!=null)returns=true;
        }
        sets.add(ids);
      }
      if(returns||!recipe.assemble(CraftingInput.EMPTY).getComponentsPatch().isEmpty())continue;
      var row=new JsonObject();
      row.addProperty("width",width);
      row.addProperty("height",height);
      row.add("ingredients",sets);
      rows.add(row);
    }
    if(rows.size()!=(size==2?482:1201))throw new AssertionError("Changed ordinary recipes: "+rows.size());
    return rows;
  }
  /** Usage: PlayerCraftingOracle MENU DROPS */
  public static void main(String[]args)throws Exception {
    var lookup=RecipeBookOracle.load(); // Boots the game before RecipeManager's class loads.
    var manager=new RecipeManager(lookup);
    menus(manager,args[0]);
    drops(manager,args[1]);
  }
}
