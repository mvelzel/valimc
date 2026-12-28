import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Supplier;
import net.minecraft.core.RegistryAccess;
import net.minecraft.nbt.*;
import net.minecraft.resources.RegistryOps;
import net.minecraft.server.dialog.Dialog;

/**
 * Dialogs written as data (VMC-054b), from the pinned version. `cases OUT`: random dialogs, some
 * malformed, as network NBT in hex; whether `Dialog.DIRECT_CODEC` reads them, and what it
 * writes of them. Their texts are `BookOracle`'s.
 */
public class DialogOracle {
  static final Random random=new Random(5402L);
  static boolean bad;

  public static void main(String[] args)throws Exception {
    RegistryAccess access=NetworkRegistries.load(MiningToolOracle.initialize());
    RegistryOps<Tag> ops=access.createSerializationContext(NbtOps.INSTANCE);
    BookOracle.access=access;BookOracle.ops=ops;
    var rows=new JsonArray();
    for(int i=0;i<8000;i++){
      bad=i%2==0;
      var text=dialog(0);var tag=TagParser.create(NbtOps.INSTANCE).parseFully(text);
      var row=new JsonObject();row.addProperty("snbt",text);row.addProperty("tag",BookOracle.hex(tag));
      var read=Dialog.DIRECT_CODEC.parse(ops,tag).result();
      row.addProperty("accepted",read.isPresent());
      if(read.isPresent())row.addProperty("saved",BookOracle.hex(Dialog.DIRECT_CODEC.encodeStart(ops,read.get()).getOrThrow()));
      rows.add(row);
    }
    var out=new JsonObject();out.addProperty("version",Pin.VERSION);out.add("dialogs",rows);
    Files.writeString(Path.of(args[1]),new Gson().toJson(out)+"\n");
  }

  static <T> T pick(List<T> list){return list.get(random.nextInt(list.size()));}
  static boolean wrong(int of){return bad&&random.nextInt(of)==0;}
  static String text(){return BookOracle.component(wrong(60),1);}

  /** Fields, each there or not, and now and then one that is wrong. */
  static final class Fields {
    final List<String> all=new ArrayList<>();
    Fields need(String key,Supplier<String> value){if(!wrong(80))all.add(key+":"+(wrong(80)?junk():value.get()));return this;}
    Fields may(String key,Supplier<String> value){if(random.nextInt(3)==0)all.add(key+":"+(wrong(25)?junk():value.get()));return this;}
    Fields put(String field){all.add(field);return this;}
    public String toString(){return "{"+String.join(",",all)+"}";}
  }

  static String junk(){return pick(List.of("1","0","'x'","{}","[]","[1,2]","-3","1025","'A B'","{type:'nope'}","[I;]","1.5d","true","''"));}
  static String flag(){return pick(List.of("0b","1b","true","false","2","256","0.5f","0"));}
  static String width(){return pick(List.of("1","16","150","200","310","1024","100b","150.7d","256"));}
  static String small(){return pick(List.of("1","16","16b","32","256"));}
  static String word(){return pick(List.of("''","'a'","'true'","'false'","'options.generic_value'","'some longer text of an input'","'🚀🚀'"));}
  static String key(){return wrong(30)?pick(List.of("'a b'","'a-b'","'𝒜'","'a.b'")):pick(List.of("'a'","'name_2'","''","'é'","'日本'"));}
  static String type(String name){return "type:'"+(random.nextBoolean()?"minecraft:":"")+(wrong(120)?"nope":name)+"'";}
  static String list(int most,Supplier<String> of){var all=new ArrayList<String>();for(int i=random.nextInt(most+1);i>0;i--)all.add(of.get());return "["+String.join(",",all)+"]";}
  static String some(int most,Supplier<String> of){var all=new ArrayList<String>();for(int i=wrong(40)?0:1+random.nextInt(most);i>0;i--)all.add(of.get());return "["+String.join(",",all)+"]";}

  static String dialog(int depth){
    var fields=new Fields();
    fields.need("title",DialogOracle::text).may("external_title",DialogOracle::text).may("can_close_with_escape",DialogOracle::flag);
    if(random.nextInt(3)==0){
      var after=pick(List.of("close","none","wait_for_response"));
      fields.put("after_action:'"+after+"'");
      if(after.equals("none")&&!wrong(3))fields.put("pause:0b");
      else if(random.nextBoolean())fields.put("pause:"+(after.equals("none")?flag():pick(List.of("0b","1b"))));
    }else fields.may("pause",DialogOracle::flag);
    fields.may("body",()->random.nextBoolean()?body():list(3,DialogOracle::body)).may("inputs",()->list(3,DialogOracle::input));
    switch(random.nextInt(5)){
      case 0->fields.put(type("notice")).may("action",()->random.nextInt(6)==0?"{label:{translate:'gui.ok'}}":button(depth));
      case 1->fields.put(type("confirmation")).need("yes",()->button(depth)).need("no",()->button(depth));
      case 2->fields.put(type("multi_action")).need("actions",()->some(3,()->button(depth))).may("exit_action",()->button(depth)).may("columns",()->pick(List.of("1","2","7")));
      case 3->fields.put(type("server_links")).may("exit_action",()->button(depth)).may("columns",()->pick(List.of("1","2","7"))).may("button_width",DialogOracle::width);
      default->fields.put(type("dialog_list")).need("dialogs",()->dialogs(depth)).may("exit_action",()->button(depth)).may("columns",()->"2").may("button_width",DialogOracle::width);
    }
    return fields.toString();
  }

  static String held(int depth){
    if(wrong(30))return "'no:such'";
    return depth<2&&random.nextInt(3)==0?dialog(depth+1):pick(List.of("'server_links'","'minecraft:quick_actions'","'custom_options'"));
  }
  static String dialogs(int depth){
    if(wrong(20))return pick(List.of("'#no:such'","'#A B'","'#'"));
    return switch(random.nextInt(4)){case 0->"'#pause_screen_additions'";case 1->"'#minecraft:quick_actions'";case 2->held(depth);default->list(3,()->held(depth));};
  }

  static String message(){return new Fields().need("contents",DialogOracle::text).may("width",DialogOracle::width).toString();}
  static String body(){
    if(random.nextInt(3)!=0){var fields=new Fields().put(type("plain_message")).need("contents",DialogOracle::text).may("width",DialogOracle::width);return fields.toString();}
    return new Fields().put(type("item")).need("item",DialogOracle::item).may("description",()->random.nextBoolean()?text():message())
      .may("show_decorations",DialogOracle::flag).may("show_tooltip",DialogOracle::flag).may("width",DialogOracle::small).may("height",DialogOracle::small).toString();
  }
  static String item(){
    if(wrong(20))return pick(List.of("{id:'no:such'}","{id:'stone',count:0}","{id:'air'}","{id:'stone',count:100}","{}"));
    return pick(List.of("{id:'stone'}","'minecraft:diamond'","{id:'minecraft:iron_sword',components:{'minecraft:damage':3}}","{id:'dirt',count:12}","{id:'stone',count:1,components:{'!minecraft:lore':{}}}"));
  }

  static String input(){
    var fields=new Fields().need("key",DialogOracle::key);
    switch(random.nextInt(4)){
      case 0->fields.put(type("boolean")).need("label",DialogOracle::text).may("initial",DialogOracle::flag).may("on_true",DialogOracle::word).may("on_false",DialogOracle::word);
      case 1->{fields.put(type("number_range")).need("label",DialogOracle::text).may("width",DialogOracle::width).may("label_format",DialogOracle::word)
        .need("start",DialogOracle::number).need("end",DialogOracle::number);
        if(bad)fields.may("initial",DialogOracle::number);
        fields.may("step",()->wrong(5)?"0":pick(List.of("1","0.5f","0.1d")));}
      case 2->fields.put(type("single_option")).need("options",()->some(3,DialogOracle::option)).need("label",DialogOracle::text).may("label_visible",DialogOracle::flag).may("width",DialogOracle::width);
      default->fields.put(type("text")).need("label",DialogOracle::text).may("label_visible",DialogOracle::flag).may("initial",DialogOracle::word).may("width",DialogOracle::width)
        .may("max_length",()->pick(List.of("4","32","200","5"))).may("multiline",()->new Fields().may("max_lines",()->"3").may("height",()->pick(List.of("1","512","20"))).toString());
    }
    return fields.toString();
  }
  static String number(){return pick(List.of("0","1","10","-5","2.5f","0.1d","100b"));}
  static String option(){return random.nextInt(3)==0?word():new Fields().need("id",DialogOracle::word).may("display",DialogOracle::text).may("initial",DialogOracle::flag).toString();}

  static String button(int depth){return new Fields().need("label",DialogOracle::text).may("tooltip",DialogOracle::text).may("width",DialogOracle::width).may("action",()->action(depth)).toString();}
  static String action(int depth){
    if(wrong(20))return pick(List.of("{type:'open_file',path:'x'}","{type:'open_url',url:'x'}","{type:'run_command'}","{type:'change_page',page:0}","{type:'show_dialog',dialog:'no:such'}",
      "{type:'dynamic/run_command',template:'none'}","{type:'dynamic/run_command',template:'$(a b)'}","{type:'dynamic/run_command',template:'$(a'}","{type:'dynamic/custom',id:'A B'}","{type:'custom'}"));
    return switch(random.nextInt(9)){
      case 0->"{"+type("open_url")+",url:'https://example.com/a'}";
      case 1->"{"+type("run_command")+",command:'/say hi'}";
      case 2->"{"+type("suggest_command")+",command:'say hi',other:1}";
      case 3->"{"+type("change_page")+",page:3b}";
      case 4->"{"+type("copy_to_clipboard")+",value:'v'}";
      case 5->"{"+type("custom")+",id:'bare',payload:"+pick(List.of("{x:1}","5","'t'"))+"}";
      case 6->"{"+type("show_dialog")+",dialog:"+held(depth)+"}";
      case 7->"{"+type("dynamic/run_command")+",template:"+pick(List.of("'say $(a) and $(name_2)'","'$$(a)$'","'$(a)'","'$() $(é)'"))+"}";
      default->"{"+type("dynamic/custom")+",id:'a:b'"+(random.nextBoolean()?",additions:{x:1,y:[1,2]}":"")+"}";
    };
  }
}
