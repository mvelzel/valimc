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
import net.minecraft.world.entity.monster.Ravager;
import net.minecraft.world.entity.raid.Raid;
import net.minecraft.world.entity.raid.Raider;
import net.minecraft.world.entity.raid.Raids;
import net.minecraft.world.entity.projectile.EvokerFangs;
import net.minecraft.world.item.DyeColor;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * Illagers and raiders (VMC-044d) ticking with their own goals, in
 * MobAiOracle's probe level and trace format (`MobAiOracle.run`): each tick
 * every mob's position, motion, rotations, random, goals, target, path, hits,
 * sounds and its patrol; in a raid scene (VMC-044e3) its raid, wave and
 * celebration, the banner it wears, a witch's heal cooldown, a door's cracks.
 * `cases OUT` writes the traces `check_mob_ai.exs`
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
      else if (e instanceof Ravager) {
        // A ravager's events, as its row's (RavagerOracle's).
        var o = new JsonObject(); o.addProperty("entity_event", (int)b);
        sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
      } else super.broadcastEntityEvent(e, b);
    }
    // A raid scene's raids (`joinRaid` marks them dirty).
    Raids raids;
    public Raids getRaids() { if (raids == null) raids = new Raids(); return raids; }
    // A door's cracks (`destroyBlockProgress`), as the ticking mob's.
    public void destroyBlockProgress(int id, BlockPos p, int progress) {
      var o = new JsonObject(); var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ());
      o.add("crack", a); o.addProperty("progress", progress);
      sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
    }
    // A door's other half follows it, as `DoorBlock.updateShape` has it
    // through the shape updates the probe does not run: open or shut with
    // it, and destroyed (with drops) when it is gone.
    public boolean setBlock(BlockPos p, net.minecraft.world.level.block.state.BlockState state, int flags, int recursion) {
      var old = getBlockState(p);
      super.setBlock(p, state, flags, recursion);
      if (!(old.getBlock() instanceof net.minecraft.world.level.block.DoorBlock) || (flags & 16) != 0 || recursion <= 0) return true;
      var half = net.minecraft.world.level.block.DoorBlock.HALF;
      var other = old.getValue(half) == net.minecraft.world.level.block.state.properties.DoubleBlockHalf.LOWER ? p.above() : p.below();
      var o = getBlockState(other);
      if (!o.is(old.getBlock()) || o.getValue(half) == old.getValue(half)) return true;
      if (state.is(old.getBlock())) {
        var open = net.minecraft.world.level.block.DoorBlock.OPEN;
        if (o.getValue(open) != state.getValue(open)) super.setBlock(other, o.setValue(open, state.getValue(open)), flags & -34, recursion - 1);
      } else destroyBlock(other, true, null, recursion - 1);
      return true;
    }
    interface Prep { void accept(Mob m, int index, List<Mob> made) throws Exception; }
    // The probe is made without its constructor (`MobAiOracle.probe`): no
    // field starts set.
    Prep prep;
    boolean noGriefing;
    List<Mob> made;
    List<JsonObject> starts;
    JsonObject raidStart;
    // Teams (VMC-052b): `name collision` each, and by spawn index its team.
    List<String> teams;
    int[] members;
    Scene() { }
    /** The scene's teams, put where the scoreboard keeps them (no packets go out). */
    @SuppressWarnings("unchecked")
    void join(Mob m, int index) throws Exception {
      var board = getScoreboard();
      var byName = (Map<String, net.minecraft.world.scores.PlayerTeam>)MobAiOracle.field(net.minecraft.world.scores.Scoreboard.class, "teamsByName").get(board);
      var byMember = (Map<String, net.minecraft.world.scores.PlayerTeam>)MobAiOracle.field(net.minecraft.world.scores.Scoreboard.class, "teamsByPlayer").get(board);
      if (index == 0) {
        byName.clear(); byMember.clear();
        if (teams != null) for (var t : teams) {
          var team = new net.minecraft.world.scores.PlayerTeam(board, t.split(" ")[0]);
          MobAiOracle.setFinal(net.minecraft.world.scores.PlayerTeam.class, "collisionRule", team,
              net.minecraft.world.scores.Team.CollisionRule.valueOf(t.split(" ")[1].toUpperCase()));
          byName.put(team.getName(), team);
        }
      }
      if (teams != null && members[index] >= 0) byMember.put(m.getScoreboardName(), byName.get(teams.get(members[index]).split(" ")[0]));
    }
    void prepare(Mob m, int index) {
      try {
        if (index == 0) {
          made = new ArrayList<>(); starts = new ArrayList<>();
          // A raid scene's POI manager (its raiders look for homes), with a
          // village scene's homes, each claimed (an occupied POI makes a
          // village, `isVillage`).
          if (raid != null) {
            poi = VillageOracle.poiManager(this);
            var claims = new JsonArray();
            for (var e : blocks.entrySet())
              net.minecraft.world.entity.ai.village.poi.PoiTypes.forState(e.getValue()).ifPresent(t -> {
                var at = e.getKey().immutable();
                poi.add(at, t);
                poi.take(h -> true, (h, q) -> q.equals(at), at, 1);
                var c = new JsonArray(); c.add(at.getX()); c.add(at.getY()); c.add(at.getZ()); claims.add(c);
              });
            raidStart.add("claims", claims);
          }
        }
        rules.set(net.minecraft.world.level.gamerules.GameRules.MOB_GRIEFING, !noGriefing, null);
        join(m, index);
        if (prep != null) prep.accept(m, index, made);
        made.add(m);
        var o = new JsonObject(); extras(m, o); raidExtras(m, o);
        // What the check sets as it makes the mob: its raid membership and health.
        if (m instanceof Raider r && raid != null) o.addProperty("in_raid", r.getCurrentRaid() != null);
        o.addProperty("start_health", Float.floatToRawIntBits(m.getHealth()));
        starts.add(o);
      } catch (Exception e) { throw new RuntimeException(e); }
    }
    void record(Mob m, JsonObject row) throws Exception {
      var data = row.getAsJsonObject("data");
      extras(m, data); raidExtras(m, data);
      if (m instanceof Ravager r)
        for (var name : List.of("attackTick", "stunnedTick", "roarTick"))
          data.addProperty(name, MobAiOracle.field(Ravager.class, name).getInt(r));
    }
    /** A raid scene's raider: its raid, wave, celebration, the banner it wears, a witch's heal cooldown. */
    @SuppressWarnings("unchecked")
    void raidExtras(Mob m, JsonObject o) throws Exception {
      if (raid == null || !(m instanceof Raider r)) return;
      o.addProperty("raid", r.getCurrentRaid() != null);
      o.addProperty("wave", r.getWave());
      o.addProperty("can_join_raid", r.canJoinRaid());
      o.addProperty("celebrating", r.isCelebrating());
      o.addProperty("banner", net.minecraft.world.item.ItemStack.matches(r.getItemBySlot(EquipmentSlot.HEAD),
          Raid.getOminousBannerInstance(registryAccess().lookupOrThrow(net.minecraft.core.registries.Registries.BANNER_PATTERN))));
      if (m instanceof net.minecraft.world.entity.monster.Witch w) {
        var goal = MobAiOracle.field(net.minecraft.world.entity.monster.Witch.class, "healRaidersGoal").get(w);
        o.addProperty("heal_cooldown", ((net.minecraft.world.entity.ai.goal.target.NearestHealableRaiderTargetGoal<?>)goal).getCooldown());
      }
    }
    void scene(JsonObject out) {
      out.addProperty("mob_griefing", !noGriefing);
      // The scene's raid as it began (VMC-044e3).
      if (raid != null) out.add("raid", raidStart);
      raid = null; raids = null; raidStart = null; poi = null;
      if (teams != null) {
        var o = new JsonObject(); var rows = new JsonArray(); teams.forEach(rows::add); o.add("rules", rows);
        var of = new JsonArray(); for (int i : members) of.add(i); o.add("members", of);
        out.add("teams", o);
      }
      teams = null; members = null;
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
    raids(level, floor, cases);
    teams(level, floor, cases);
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  /** VMC-052b: what teams change between mobs. */
  static void teams(Scene level, List<MobAiOracle.Block> floor, JsonArray cases) throws Exception {
    // Named Johnny and on a team, it spares its teammates, a cow among them,
    // and goes for the vindicator that is on none.
    level.teams = List.of("red always", "blue always"); level.members = new int[] {0, 0, 0, -1};
    cases.add(MobAiOracle.run(level, "team_johnny", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 601L, Map.of("name", "Johnny", "mainhand", "minecraft:iron_axe")),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-2.5, 64, -2.5), 0, 607L, Map.of("no_ai", true)),
        new MobAiOracle.Spawn("minecraft:cow", new Vec3(2.5, 64, 3.5), 0, 613L, Map.of("no_ai", true)),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(8.5, 64, 3.5), 0, 617L, Map.of("no_ai", true))),
      List.of(new MobAiOracle.Stand(new Vec3(-12.5, 64, 9.5), "creative", null)), List.of(), 50));
    // Only a shulker on a team shoots at monsters, and not at its own.
    for (int own : new int[] {0, -1}) {
      level.teams = List.of("red always"); level.members = new int[] {own, 0, -1};
      cases.add(MobAiOracle.run(level, own == 0 ? "team_shulker" : "teamless_shulker", floor,
        List.of(new MobAiOracle.Spawn("minecraft:shulker", new Vec3(.5, 64, .5), 0, 619L),
          new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(3.5, 64, 2.5), 0, 631L, Map.of("no_ai", true)),
          new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-7.5, 64, 4.5), 0, 641L, Map.of("no_ai", true))),
        List.of(new MobAiOracle.Stand(new Vec3(-12.5, 64, 9.5), "creative", null)), List.of(), 60));
    }
    // Two mobs of one team and two of none, crowded: who pushes whom by the
    // team's collision rule.
    for (var rule : List.of("always", "never", "push_other_teams", "push_own_team")) {
      level.teams = List.of("red " + rule); level.members = new int[] {0, 0, -1, -1};
      cases.add(MobAiOracle.run(level, "team_pushes_" + rule, floor,
        List.of(new MobAiOracle.Spawn("minecraft:cow", new Vec3(.5, 64, .5), 0, 643L, Map.of("no_ai", false)),
          new MobAiOracle.Spawn("minecraft:cow", new Vec3(.9, 64, .6), 0, 647L, Map.of("no_ai", false)),
          new MobAiOracle.Spawn("minecraft:cow", new Vec3(.6, 64, 1.0), 0, 653L, Map.of("no_ai", false)),
          new MobAiOracle.Spawn("minecraft:cow", new Vec3(.1, 64, .7), 0, 659L, Map.of("no_ai", false))),
        List.of(), List.of(), 20));
    }
  }

  /**
   * A scene's raid (VMC-044e3): started, at `wave` groups spawned and
   * `status`, its centre `center`; the raiders at `members` (spawn indexes)
   * join it at that wave, those at `free` may join a raid. What the check
   * gives its level is kept as the scene's `raid`.
   */
  @SuppressWarnings({"unchecked", "rawtypes"})
  static void raid(Scene level, BlockPos center, int wave, String status, Set<Integer> members, Set<Integer> free, Scene.Prep then) throws Exception {
    var raid = new Raid(center, level.getDifficulty());
    MobAiOracle.field(Raid.class, "started").setBoolean(raid, true);
    MobAiOracle.field(Raid.class, "groupsSpawned").setInt(raid, wave);
    var statuses = Class.forName("net.minecraft.world.entity.raid.Raid$RaidStatus");
    MobAiOracle.field(Raid.class, "status").set(raid, Enum.valueOf((Class)statuses, status.toUpperCase()));
    level.raid = raid;
    var o = new JsonObject();
    var c = new JsonArray(); c.add(center.getX()); c.add(center.getY()); c.add(center.getZ());
    o.add("center", c); o.addProperty("status", status); o.addProperty("groups_spawned", wave);
    o.addProperty("omen_level", raid.getRaidOmenLevel()); o.addProperty("groups", MobAiOracle.field(Raid.class, "numGroups").getInt(raid));
    level.raidStart = o;
    level.prep = (m, i, made) -> {
      if (m instanceof Raider r && members.contains(i)) {
        raid.addWaveMob(level, wave, r, true);
        r.setCurrentRaid(raid); r.setWave(wave); r.setCanJoinRaid(true); r.setTicksOutsideRaid(0);
      }
      if (m instanceof Raider r && free.contains(i)) r.setCanJoinRaid(true);
      if (then != null) then.accept(m, i, made);
    };
  }

  /** VMC-044e3: raiders in a raid, and a raider steering the ravager it rides. */
  static void raids(Scene level, List<MobAiOracle.Block> floor, JsonArray cases) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    // A vindicator rides a ravager and both go for a survival player: the
    // rider walks the ravager (its navigation and move control are the
    // ravager's) while the ravager runs its own goals too. It ends before
    // the ravager's own hit, whose knockback ValiMC cuts at a different
    // point of the tick (the small-velocity cutoff, VMC-044d5).
    cases.add(MobAiOracle.run(level, "ravager_rider_melee", floor,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 64, .5), 0, 401L),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 409L, Map.of("vehicle", 0, "mainhand", "minecraft:iron_axe"))),
      List.of(new MobAiOracle.Stand(new Vec3(9.5, 64, 6.5), "survival", null)), List.of(), 84));
    // In a deep pool the rider's eyes go under: off it gets (ravagers are
    // `#dismounts_underwater`), and each swims on its own.
    var pool = new ArrayList<MobAiOracle.Block>();
    var water = Blocks.WATER.defaultBlockState();
    for (int x = -24; x <= 24; x++) for (int z = -24; z <= 24; z++) {
      if (Math.abs(x) <= 4 && Math.abs(z) <= 4) {
        pool.add(new MobAiOracle.Block(x, 59, z, stone));
        for (int y = 60; y <= 63; y++) pool.add(new MobAiOracle.Block(x, y, z, water));
      } else pool.add(new MobAiOracle.Block(x, 63, z, stone));
    }
    cases.add(MobAiOracle.run(level, "ravager_rider_water", pool,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 60, .5), 0, 419L),
        new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 60, .5), 0, 421L, Map.of("vehicle", 0, "mainhand", "minecraft:crossbow"))),
      List.of(), List.of(), 60));
    // A raider of a raid whose centre lies 100 blocks off marches on it
    // fifteen blocks at a time and recruits the pillager beside it, which
    // joins its wave.
    raid(level, new BlockPos(100, 64, 0), 2, "ongoing", Set.of(0), Set.of(1), null);
    cases.add(MobAiOracle.run(level, "raiders_march", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 431L, Map.of("mainhand", "minecraft:iron_axe")),
        new MobAiOracle.Spawn("minecraft:pillager", new Vec3(-3.5, 64, 2.5), 0, 433L, Map.of("mainhand", "minecraft:crossbow"))),
      List.of(), List.of(), 200));
    // VMC-044e7: a raid's riders. Wave 5 brings a ravager carrying a
    // pillager: the pillager walks it toward the centre 60 blocks off and
    // shoots from its back at the player it passes. Wave 7 (on hard; the
    // probe's difficulty is normal, which these goals do not read) brings
    // an evoker on the first ravager and a vindicator on the next; both
    // march. Which raiders a wave brings is `raids`' (RaidOracle).
    raid(level, new BlockPos(60, 64, 0), 5, "ongoing", Set.of(0, 1), Set.of(), null);
    cases.add(MobAiOracle.run(level, "raid_normal_rider", floor,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 64, .5), 0, 503L),
        new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 64, .5), 0, 509L, Map.of("vehicle", 0, "mainhand", "minecraft:crossbow"))),
      List.of(new MobAiOracle.Stand(new Vec3(14.5, 64, 12.5), "survival", null)), List.of(), 200));
    raid(level, new BlockPos(60, 64, 0), 7, "ongoing", Set.of(0, 1, 2, 3), Set.of(), null);
    cases.add(MobAiOracle.run(level, "raid_hard_riders", floor,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 64, .5), 0, 521L),
        new MobAiOracle.Spawn("minecraft:evoker", new Vec3(.5, 64, .5), 0, 523L, Map.of("vehicle", 0)),
        new MobAiOracle.Spawn("minecraft:ravager", new Vec3(-4.5, 64, 6.5), 0, 541L),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-4.5, 64, 6.5), 0, 547L, Map.of("vehicle", 2, "mainhand", "minecraft:iron_axe"))),
      List.of(), List.of(), 200));
    // In the village (beds about), it walks from home to home.
    var village = new ArrayList<>(floor);
    int[][] beds = {{8, 3}, {-6, 10}, {12, -9}, {-11, -4}, {3, 15}};
    for (var b : beds) {
      village.add(new MobAiOracle.Block(b[0], 64, b[1], Blocks.BED.red().defaultBlockState()
          .setValue(net.minecraft.world.level.block.BedBlock.PART, net.minecraft.world.level.block.state.properties.BedPart.HEAD)));
      village.add(new MobAiOracle.Block(b[0], 64, b[1] + 1, Blocks.BED.red().defaultBlockState()));
    }
    raid(level, new BlockPos(0, 64, 0), 1, "ongoing", Set.of(0), Set.of(), null);
    cases.add(MobAiOracle.run(level, "raiders_through_village", village,
      List.of(new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 64, .5), 0, 439L, Map.of("mainhand", "minecraft:crossbow"))),
      List.of(), List.of(), 300));
    // An ominous banner on the ground and no captain for its wave: a
    // pillager fetches it, wears it and captains the wave. On its first
    // tick it is not yet on the ground, so it finds no path and skips the
    // banner for 600 ticks first.
    raid(level, new BlockPos(0, 64, 0), 1, "ongoing", Set.of(0), Set.of(), null);
    cases.add(MobAiOracle.run(level, "raider_banner", floor,
      List.of(new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 64, .5), 0, 443L, Map.of("mainhand", "minecraft:crossbow"))),
      List.of(), List.of(), List.of(new MobAiOracle.Drop(new Vec3(6.5, 64, 4.5), "minecraft:white_banner", 1, true)), 720));
    // A lost raid: its raiders celebrate, with their sounds and jumps.
    raid(level, new BlockPos(0, 64, 0), 3, "loss", Set.of(0, 1, 2), Set.of(), null);
    cases.add(MobAiOracle.run(level, "raid_lost_celebration", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 449L),
        new MobAiOracle.Spawn("minecraft:evoker", new Vec3(-3.5, 64, 2.5), 0, 457L),
        new MobAiOracle.Spawn("minecraft:witch", new Vec3(4.5, 64, -3.5), 0, 461L)),
      List.of(), List.of(), 200));
    // A wall with an oak door between a vindicator and its raid's centre.
    // On the tick it walks into the door it may start breaking it
    // (`VindicatorBreakDoorGoal`, one tick in 5), but it opens it too
    // (`RaiderOpenDoorGoal`, which shuts it the next tick), and an open
    // door stops the break: the cracks start and are gone again. The door
    // it opens or shuts is set at once: the open door's leaf, then the
    // shut door, stop it in the doorway.
    var walled = new ArrayList<>(floor);
    var door = Blocks.OAK_DOOR.defaultBlockState();
    for (int x = -24; x <= 24; x++) for (int y = 64; y <= 66; y++) if (x != 0 || y == 66) walled.add(new MobAiOracle.Block(x, y, 4, stone));
    walled.add(new MobAiOracle.Block(0, 64, 4, door));
    walled.add(new MobAiOracle.Block(0, 65, 4, door.setValue(net.minecraft.world.level.block.DoorBlock.HALF,
        net.minecraft.world.level.block.state.properties.DoubleBlockHalf.UPPER)));
    raid(level, new BlockPos(0, 64, 60), 1, "ongoing", Set.of(0), Set.of(), null);
    cases.add(MobAiOracle.run(level, "vindicator_door_in_raid", walled,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 499L, Map.of("mainhand", "minecraft:iron_axe"))),
      List.of(), List.of(), 120));
    // Without a raid it neither opens nor breaks the door.
    cases.add(MobAiOracle.run(level, "vindicator_door_no_raid", walled,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 463L, Map.of("mainhand", "minecraft:iron_axe"))),
      List.of(new MobAiOracle.Stand(new Vec3(.5, 64, 9.5), "survival", null)), List.of(), 120));
    // A witch in a raid heals the hurt vindicator beside it (healing at 4
    // health or less, else regeneration), then waits out its cooldown
    // before it goes for the player.
    raid(level, new BlockPos(0, 64, 0), 1, "ongoing", Set.of(0, 1, 2), Set.of(), (m, i, made) -> {
      if (i == 1) m.setHealth(3.0F);
      if (i == 2) m.setHealth(12.0F);
    });
    cases.add(MobAiOracle.run(level, "witch_heals_raiders", floor,
      List.of(new MobAiOracle.Spawn("minecraft:witch", new Vec3(.5, 64, .5), 0, 467L),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(5.5, 64, 2.5), 0, 479L, Map.of("no_ai", true)),
        new MobAiOracle.Spawn("minecraft:pillager", new Vec3(-4.5, 64, -3.5), 0, 487L, Map.of("no_ai", true))),
      List.of(new MobAiOracle.Stand(new Vec3(-9.5, 64, 8.5), "survival", null)), List.of(), 300));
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
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla illager traces (vindicator melee, golem, patrol, patrol alone, hold ground, Johnny; witch patrol; pillager shoot, approach, wall, hold ground, multishot; evoker fangs line, ring, flee, wololo with and without griefing; vex wall, charge, expiry, owner's target; a ravager's rider in melee and in water; raiders marching, through a village, taking the banner, celebrating; a vindicator at a door in a raid, and without one; a witch healing raiders).");
  }
}
