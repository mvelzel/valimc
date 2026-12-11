import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EquipmentSlot;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.Mob;
import net.minecraft.world.entity.animal.sheep.Sheep;
import net.minecraft.world.entity.monster.Vex;
import net.minecraft.world.entity.monster.illager.Evoker;
import net.minecraft.world.entity.monster.illager.SpellcasterIllager;
import net.minecraft.world.entity.projectile.EvokerFangs;
import net.minecraft.world.item.DyeColor;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * Illagers and raiders (VMC-044d) ticking with their own goals, in
 * MobAiOracle's probe level and trace format (`MobAiOracle.run`): each tick
 * every mob's position, motion, rotations, random, goals, target, path, hits,
 * sounds and its patrol. `cases OUT` writes the traces `check_mob_ai.exs`
 * replays; `fangs OUT` evoker fangs ticking over owner, allies and victims,
 * which `check_evoker_fangs.exs` replays.
 */
public class IllagerOracle {
  /**
   * The probe of the spellcasters' scenes (VMC-044d3, VMC-044d4): how a scene
   * prepares its mobs (a sheep's colour; a vex's owner, bound spot and life)
   * and whether mobs may grief; each tick an evoker's spell, a vex's own
   * state and a sheep's colour with the rest of its data; fangs' warmup and a
   * summoned vex's state where they are added.
   */
  static class Scene extends MobAiOracle.Probe {
    // The fangs' entity events while the fangs mode ticks them.
    List<Integer> fangEvents;
    public void broadcastEntityEvent(Entity e, byte b) {
      if (e instanceof EvokerFangs && fangEvents != null) fangEvents.add((int)b);
      else super.broadcastEntityEvent(e, b);
    }
    interface Prep { void accept(Mob m, int index, List<Mob> made) throws Exception; }
    // The probe is made without its constructor (`MobAiOracle.probe`): no
    // field starts set.
    Prep prep;
    boolean noGriefing;
    List<Mob> made;
    List<JsonObject> starts;
    Scene() { }
    void prepare(Mob m, int index) {
      try {
        if (index == 0) { made = new ArrayList<>(); starts = new ArrayList<>(); }
        rules.set(net.minecraft.world.level.gamerules.GameRules.MOB_GRIEFING, !noGriefing, null);
        if (prep != null) prep.accept(m, index, made);
        made.add(m);
        var o = new JsonObject(); extras(m, o); starts.add(o);
      } catch (Exception e) { throw new RuntimeException(e); }
    }
    void record(Mob m, JsonObject row) throws Exception { extras(m, row.getAsJsonObject("data")); }
    void scene(JsonObject out) {
      out.addProperty("mob_griefing", !noGriefing);
      var mobs = out.getAsJsonArray("mobs");
      for (int i = 0; i < mobs.size(); i++) {
        var start = mobs.get(i).getAsJsonObject().getAsJsonObject("start");
        for (var e : starts.get(i).entrySet()) start.add(e.getKey(), e.getValue());
      }
      prep = null; noGriefing = false;
      rules.set(net.minecraft.world.level.gamerules.GameRules.MOB_GRIEFING, true, null);
    }
    public boolean addFreshEntity(Entity e) {
      if (!super.addFreshEntity(e)) return false;
      var list = sounds.get(current); var o = list.get(list.size() - 1);
      try {
        if (e instanceof EvokerFangs f) o.addProperty("warmup", MobAiOracle.field(EvokerFangs.class, "warmupDelayTicks").getInt(f));
        if (e instanceof Vex v) {
          vex(v, o);
          var held = v.getMainHandItem();
          o.addProperty("mainhand", held.isEmpty() ? null : BuiltInRegistries.ITEM.getKey(held.getItem()).toString());
        }
      } catch (Exception x) { throw new RuntimeException(x); }
      return true;
    }
  }

  /** A vex's owner (its id, or -1), bound spot, remaining life (-1 for none) and charge. */
  static void vex(Vex v, JsonObject o) throws Exception {
    var owner = v.getOwner();
    o.addProperty("owner", owner == null ? -1 : owner.getId());
    var bound = v.getBoundOrigin();
    if (bound == null) o.add("bound", JsonNull.INSTANCE);
    else { var a = new JsonArray(); a.add(bound.getX()); a.add(bound.getY()); a.add(bound.getZ()); o.add("bound", a); }
    o.addProperty("life", MobAiOracle.field(Vex.class, "hasLimitedLife").getBoolean(v) ? MobAiOracle.field(Vex.class, "limitedLifeTicks").getInt(v) : -1);
    o.addProperty("charging", v.isCharging());
  }

  /** What the spellcasters' scenes record of a mob beyond `MobAiOracle.data`. */
  @SuppressWarnings("unchecked")
  static void extras(Mob m, JsonObject o) throws Exception {
    if (m instanceof SpellcasterIllager c) {
      var spell = (net.minecraft.network.syncher.EntityDataAccessor<Byte>)MobAiOracle.field(SpellcasterIllager.class, "DATA_SPELL_CASTING_ID").get(null);
      o.addProperty("spell", (int)c.getEntityData().get(spell));
      o.addProperty("spell_ticks", MobAiOracle.field(SpellcasterIllager.class, "spellCastingTickCount").getInt(c));
    }
    if (m instanceof Vex v) vex(v, o);
    if (m instanceof Sheep sheep) o.addProperty("color", sheep.getColor().getId());
  }

  static JsonObject cases(Scene level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var cases = new JsonArray();
    var floor = MobAiOracle.floor(63, 24, stone);
    // VMC-044d1: a vindicator goes for a survival player and hits it.
    cases.add(MobAiOracle.run(level, "vindicator_melee", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 211L, Map.of("mainhand", "minecraft:iron_axe"))),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 4.5), "survival", null)), List.of(), 200));
    // It goes for an iron golem held still and hits it (the scene ends as
    // they touch: a mob without AI is pushed once a tick, not twice).
    cases.add(MobAiOracle.run(level, "vindicator_golem", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 223L, Map.of("mainhand", "minecraft:iron_axe")),
        new MobAiOracle.Spawn("minecraft:iron_golem", new Vec3(-6.5, 64, 3.5), 90, 227L, Map.of("no_ai", true))),
      List.of(), List.of(), 53));
    // A patrol: its leader walks toward its target in ten-block steps and
    // hands each step to the vindicator with it.
    var target = new int[] {60, 64, 8};
    cases.add(MobAiOracle.run(level, "vindicator_patrol", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 229L,
          Map.of("patrol_leader", true, "patrolling", true, "patrol_target", target)),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-2.5, 64, 1.5), 0, 233L, Map.of("patrolling", true, "patrol_target", target))),
      List.of(), List.of(), 400));
    // Alone, a patrolling vindicator stops patrolling.
    cases.add(MobAiOracle.run(level, "vindicator_patrol_alone", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 239L, Map.of("patrolling", true, "patrol_target", target))),
      List.of(), List.of(), 120));
    // A patrol sees a player just within its follow range: it holds its
    // ground, looks at the player and shouts it to the other.
    cases.add(MobAiOracle.run(level, "vindicator_hold_ground", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 241L,
          Map.of("patrol_leader", true, "patrolling", true, "patrol_target", target, "mainhand", "minecraft:iron_axe")),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-2.5, 64, 1.5), 0, 251L,
          Map.of("patrolling", true, "patrol_target", target, "mainhand", "minecraft:iron_axe"))),
      List.of(new MobAiOracle.Stand(new Vec3(11.5, 64, .5), "survival", null)), List.of(), 200));
    // Named Johnny, it goes for a cow; the vindicator beside it is an ally
    // (the scene ends before the kill: a mob without AI keeps no knockback).
    cases.add(MobAiOracle.run(level, "vindicator_johnny", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 257L, Map.of("name", "Johnny", "mainhand", "minecraft:iron_axe")),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-2.5, 64, -2.5), 0, 263L, Map.of("no_ai", true)),
        new MobAiOracle.Spawn("minecraft:cow", new Vec3(6.5, 64, 3.5), 0, 269L, Map.of("no_ai", true))),
      List.of(new MobAiOracle.Stand(new Vec3(-12.5, 64, 9.5), "creative", null)), List.of(), 42));
    // A witch walks with a vindicator's patrol.
    cases.add(MobAiOracle.run(level, "witch_patrol", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 271L,
          Map.of("patrol_leader", true, "patrolling", true, "patrol_target", target)),
        new MobAiOracle.Spawn("minecraft:witch", new Vec3(-2.5, 64, 1.5), 0, 277L, Map.of("patrolling", true, "patrol_target", target))),
      List.of(), List.of(), 400));
    // VMC-044d2: a pillager charges its crossbow, waits and shoots a
    // survival player within eight blocks, over and over.
    cases.add(MobAiOracle.run(level, "pillager_shoot", floor,
      List.of(new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 64, .5), 0, 281L, Map.of("mainhand", "minecraft:crossbow"))),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 4.5), "survival", null)), List.of(), 200));
    // Far off, it walks in at full speed before it charges.
    cases.add(MobAiOracle.run(level, "pillager_approach", floor,
      List.of(new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 64, .5), 0, 283L, Map.of("mainhand", "minecraft:crossbow"))),
      List.of(new MobAiOracle.Stand(new Vec3(17.5, 64, 9.5), "survival", null)), List.of(), 200));
    // Hit by a player behind a wall, out of sight: it walks round until it
    // has seen the player five ticks, then charges and shoots.
    var walled = new ArrayList<>(floor);
    for (int x = -2; x <= 2; x++) for (int y = 64; y <= 66; y++) walled.add(new MobAiOracle.Block(x, y, 4, stone));
    cases.add(MobAiOracle.run(level, "pillager_wall", walled,
      List.of(new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 64, .5), 0, 293L, Map.of("mainhand", "minecraft:crossbow"))),
      List.of(new MobAiOracle.Stand(new Vec3(.5, 64, 7.5), "survival", null)), List.of(new MobAiOracle.Hit(3, 0, 0, 1.0F)), 200));
    // A patrol of two sees the player within ten blocks: it holds its
    // ground and shouts, turns aggressive, then charges and shoots.
    cases.add(MobAiOracle.run(level, "pillager_hold_ground", floor,
      List.of(new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 64, .5), 0, 307L,
          Map.of("patrol_leader", true, "patrolling", true, "patrol_target", target, "mainhand", "minecraft:crossbow")),
        new MobAiOracle.Spawn("minecraft:pillager", new Vec3(-2.5, 64, 1.5), 0, 311L,
          Map.of("patrolling", true, "patrol_target", target, "mainhand", "minecraft:crossbow"))),
      List.of(new MobAiOracle.Stand(new Vec3(9.5, 64, .5), "survival", null)), List.of(), 200));
    // Multishot: three arrows a shot, the extras pitched by its random.
    cases.add(MobAiOracle.run(level, "pillager_multishot", floor,
      List.of(new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 64, .5), 0, 313L,
          Map.of("mainhand", "minecraft:crossbow", "enchantment", "minecraft:multishot"))),
      List.of(new MobAiOracle.Stand(new Vec3(-5.5, 64, 5.5), "survival", null)), List.of(), 160));
    spellcasters(level, floor, cases);
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  /** VMC-044d3 and VMC-044d4: the evoker's spells and vexes. */
  static void spellcasters(Scene level, List<MobAiOracle.Block> floor, JsonArray cases) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    // An evoker sees a survival player ten blocks off: it summons three
    // vexes, then sends a line of fangs at the player.
    cases.add(MobAiOracle.run(level, "evoker_fangs_line", floor,
      List.of(new MobAiOracle.Spawn("minecraft:evoker", new Vec3(.5, 64, .5), 0, 331L)),
      List.of(new MobAiOracle.Stand(new Vec3(8.5, 64, 6.5), "survival", null)), List.of(), 240));
    // An iron golem held still two blocks off: after the vexes, rings of
    // fangs round the evoker; the ground steps up under part of them.
    var stepped = new ArrayList<>(floor);
    for (int x = -4; x <= -1; x++) for (int z = -4; z <= 4; z++) stepped.add(new MobAiOracle.Block(x, 64, z, Blocks.STONE_SLAB.defaultBlockState()));
    cases.add(MobAiOracle.run(level, "evoker_fangs_ring", stepped,
      List.of(new MobAiOracle.Spawn("minecraft:evoker", new Vec3(.5, 64, .5), 0, 337L),
        new MobAiOracle.Spawn("minecraft:iron_golem", new Vec3(2.5, 64, .5), 90, 347L, Map.of("no_ai", true))),
      List.of(), List.of(), 240));
    // A survival player five blocks off: it flees while it summons.
    cases.add(MobAiOracle.run(level, "evoker_flee", floor,
      List.of(new MobAiOracle.Spawn("minecraft:evoker", new Vec3(.5, 64, .5), 0, 349L)),
      List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null)), List.of(), 120));
    // With no target it turns a blue sheep red (wololo); a red one stays.
    Scene.Prep blue = (m, i, made) -> { if (m instanceof Sheep sheep) sheep.setColor(i == 1 ? DyeColor.BLUE : DyeColor.RED); };
    level.prep = blue;
    cases.add(MobAiOracle.run(level, "evoker_wololo", floor,
      List.of(new MobAiOracle.Spawn("minecraft:evoker", new Vec3(.5, 64, .5), 0, 353L),
        new MobAiOracle.Spawn("minecraft:sheep", new Vec3(5.5, 64, 2.5), 0, 359L, Map.of("no_ai", true)),
        new MobAiOracle.Spawn("minecraft:sheep", new Vec3(-3.5, 64, 4.5), 0, 367L, Map.of("no_ai", true))),
      List.of(), List.of(), 160));
    // Without mob griefing it leaves the sheep be.
    level.prep = blue; level.noGriefing = true;
    cases.add(MobAiOracle.run(level, "evoker_wololo_no_griefing", floor,
      List.of(new MobAiOracle.Spawn("minecraft:evoker", new Vec3(.5, 64, .5), 0, 353L),
        new MobAiOracle.Spawn("minecraft:sheep", new Vec3(5.5, 64, 2.5), 0, 359L, Map.of("no_ai", true)),
        new MobAiOracle.Spawn("minecraft:sheep", new Vec3(-3.5, 64, 4.5), 0, 367L, Map.of("no_ai", true))),
      List.of(), List.of(), 80));
    // A vex hit by a player behind a wall charges through it and hits back.
    var walled = new ArrayList<>(floor);
    for (int x = -3; x <= 3; x++) for (int y = 64; y <= 68; y++) walled.add(new MobAiOracle.Block(x, y, 3, stone));
    cases.add(MobAiOracle.run(level, "vex_wall", walled,
      List.of(new MobAiOracle.Spawn("minecraft:vex", new Vec3(.5, 65, .5), 0, 373L, Map.of("mainhand", "minecraft:iron_sword"))),
      List.of(new MobAiOracle.Stand(new Vec3(.5, 64, 6.5), "survival", null)), List.of(new MobAiOracle.Hit(0, 0, 0, 1.0F)), 160));
    // A vex sees a survival player and charges it, again and again.
    cases.add(MobAiOracle.run(level, "vex_charge", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vex", new Vec3(.5, 66, .5), 0, 379L, Map.of("mainhand", "minecraft:iron_sword"))),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, -4.5), "survival", null)), List.of(), 200));
    // A summoned vex drifts round where it is bound until its life runs
    // out, then starves a point a second.
    level.prep = (m, i, made) -> { if (m instanceof Vex v) { v.setBoundOrigin(new BlockPos(2, 67, -1)); v.setLimitedLife(30); } };
    cases.add(MobAiOracle.run(level, "vex_expiry", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vex", new Vec3(.5, 66, .5), 0, 383L)),
      List.of(), List.of(), 120));
    // An evoker's vex takes its owner's target (a player hidden behind a
    // wall from the vex, seen by the evoker).
    level.prep = (m, i, made) -> { if (m instanceof Vex v) { v.setOwner(made.get(0)); v.setBoundOrigin(new BlockPos(0, 65, 0)); v.setLimitedLife(400); } };
    cases.add(MobAiOracle.run(level, "vex_owner_target", floor,
      List.of(new MobAiOracle.Spawn("minecraft:evoker", new Vec3(.5, 64, .5), 0, 389L),
        new MobAiOracle.Spawn("minecraft:vex", new Vec3(-2.5, 65, .5), 0, 397L, Map.of("mainhand", "minecraft:iron_sword"))),
      List.of(new MobAiOracle.Stand(new Vec3(9.5, 64, 4.5), "survival", null)), List.of(), 120));
  }

  /**
   * Fangs (VMC-044d3) ticking in place, each with its owner and warmup, over
   * the living entities round them: the bites (who, of what type, by whom),
   * the snap (entity event 4) and the tick they go.
   */
  static JsonObject fangs(Scene level) throws Exception {
    level.blocks.clear(); level.entities.clear(); level.fighters.clear(); level.sounds.clear(); level.time = 1000L; level.ids = 0;
    var fighter = new MobAiOracle.Fighter(level, 1, net.minecraft.world.level.GameType.SURVIVAL);
    fighter.snapTo(.6, 64, .3, 0, 0);
    var player = MobAiOracle.serverFighter(fighter);
    level.fighters.add(player);
    var living = new ArrayList<LivingEntity>();
    var victims = new JsonArray();
    // The owner, its allies (an illager, an evoker, its vex and one an
    // illager owns) and the rest (an unowned vex, a cow, a player).
    String[][] layout = {
      {"minecraft:evoker", ".2", "-.2"}, {"minecraft:vindicator", "-.3", ".1"}, {"minecraft:evoker", ".4", "-.4"},
      {"minecraft:vex", "-.1", "-.3"}, {"minecraft:vex", ".3", ".3"}, {"minecraft:vex", "-.4", "-.1"},
      {"minecraft:cow", ".1", ".5"}, {"minecraft:cow", "5.6", ".4"}, {"minecraft:cow", "1.05", ".2"}};
    for (var l : layout) {
      var m = MobAiOracle.mob(l[0], level);
      m.setNoAi(true);
      m.snapTo(Double.parseDouble(l[1]) + .5, 64, Double.parseDouble(l[2]) + .5, 0, 0);
      living.add(m); level.entities.add(m);
    }
    var owner = (Mob)living.get(0);
    ((Vex)living.get(3)).setOwner(owner);
    ((Vex)living.get(4)).setOwner((Mob)living.get(1));
    living.add(player); level.entities.add(player);
    for (var e : living) {
      var o = new JsonObject();
      o.addProperty("type", BuiltInRegistries.ENTITY_TYPE.getKey(e.getType()).toString());
      o.addProperty("id", e.getId());
      var b = e.getBoundingBox(); var box = new JsonArray();
      for (double d : new double[] {b.minX, b.minY, b.minZ, b.maxX, b.maxY, b.maxZ}) box.add(MobAiOracle.bits(d));
      o.add("box", box);
      if (e instanceof Vex v) o.addProperty("owner", v.getOwner() == null ? -1 : v.getOwner().getId());
      victims.add(o);
    }
    // Fangs over the crowd for the evoker, over a cow with no owner, and
    // alone; each with its own warmup.
    var fangs = List.of(
      new EvokerFangs(level, .5, 64, .5, 0.3F, 2, owner),
      new EvokerFangs(level, 6.1, 64, .9, 1.2F, 0, null),
      new EvokerFangs(level, 1.9, 64, .5, -2.0F, 5, owner),
      new EvokerFangs(level, 12.5, 64, -3.5, 0F, 7, owner));
    var out = new JsonObject();
    var fs = new JsonArray();
    for (var f : fangs) {
      var o = new JsonObject(); o.add("position", MobAiOracle.bits(f.position()));
      o.addProperty("yaw", Float.floatToRawIntBits(f.getYRot()));
      o.addProperty("warmup", MobAiOracle.field(EvokerFangs.class, "warmupDelayTicks").getInt(f));
      o.addProperty("owner", f.getOwner() == null ? -1 : f.getOwner().getId());
      fs.add(o);
    }
    out.add("fangs", fs);
    out.add("living", victims);
    var ticks = new JsonArray();
    var health = new HashMap<LivingEntity, Float>();
    for (var e : living) health.put(e, e.getHealth());
    for (int t = 0; t < 40; t++) {
      level.time++;
      var row = new JsonArray();
      for (var f : fangs) {
        var r = new JsonObject();
        if (f.isRemoved()) { r.addProperty("removed", true); row.add(r); continue; }
        level.fangEvents = new ArrayList<>();
        f.tick();
        var bites = new JsonArray();
        for (int i = 0; i < living.size(); i++) {
          var e = living.get(i);
          if (e == player) {
            for (var h : fighter.hits) {
              var b = new JsonArray(); b.add(i); b.add(h.get("type").getAsString()); b.add(h.get("amount").getAsInt()); b.add(h.get("by").getAsInt()); bites.add(b);
            }
            fighter.hits.clear();
            continue;
          }
          float before = health.get(e), now = e.getHealth();
          if (now != before) {
            var src = e.getLastDamageSource();
            var b = new JsonArray(); b.add(i); b.add(src.typeHolder().unwrapKey().orElseThrow().identifier().toString());
            b.add(Float.floatToRawIntBits(before - now)); b.add(src.getEntity() == null ? -1 : src.getEntity().getId());
            bites.add(b);
            health.put(e, now);
          }
        }
        r.add("bites", bites);
        var ev = new JsonArray(); level.fangEvents.forEach(ev::add); r.add("events", ev);
        r.addProperty("removed", f.isRemoved());
        row.add(r);
      }
      ticks.add(row);
    }
    out.add("ticks", ticks);
    var root = new JsonObject(); root.addProperty("version", "26.3");
    root.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); root.add("cases", new JsonArray());
    root.getAsJsonArray("cases").add(out);
    return root;
  }

  public static void main(String[] args) throws Exception {
    var level = MobAiOracle.setup(Scene.class);
    var json = new GsonBuilder().disableHtmlEscaping().serializeNulls().create();
    if (args[0].equals("fangs")) {
      var out = fangs(level);
      Files.writeString(java.nio.file.Path.of(args[1]), json.toJson(out));
      System.out.println("PASS: vanilla evoker fangs over their owner, allies and victims.");
      return;
    }
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: IllagerOracle cases|fangs OUT.json");
    var out = cases(level);
    Files.writeString(java.nio.file.Path.of(args[1]), json.toJson(out));
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla illager traces (vindicator melee, golem, patrol, patrol alone, hold ground, Johnny; witch patrol; pillager shoot, approach, wall, hold ground, multishot; evoker fangs line, ring, flee, wololo with and without griefing; vex wall, charge, expiry, owner's target).");
  }
}
