import com.google.gson.*;
import java.io.*;
import java.lang.reflect.InvocationTargetException;
import java.nio.file.*;
import net.minecraft.SharedConstants;
import net.minecraft.server.Bootstrap;

/**
 * Runs several oracles' `main` in one JVM, so that they share its start and the
 * game's bootstrap: `VerifyBatch MANIFEST RESULTS`. The manifest lists `{class, args,
 * log}`; each oracle's output is appended to its log, and each result is a line
 * `{ok, seconds}`. `check_vanilla.py` reruns a failed one alone.
 */
public class VerifyBatch {
  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion();
    Bootstrap.bootStrap();
    var entries = JsonParser.parseString(Files.readString(Path.of(args[0]))).getAsJsonArray();
    try (var results = new PrintWriter(new FileWriter(args[1]), true)) {
      for (var element : entries) {
        var entry = element.getAsJsonObject();
        var arguments = new Gson().fromJson(entry.get("args"), String[].class);
        long began = System.nanoTime();
        boolean ok;
        try (var log = new PrintStream(new FileOutputStream(entry.get("log").getAsString(), true), true, "UTF-8")) {
          System.setOut(log);
          System.setErr(log);
          ok = run(entry.get("class").getAsString(), arguments, log);
        }
        var result = new JsonObject();
        result.addProperty("ok", ok);
        result.addProperty("seconds", (System.nanoTime() - began) / 1e9);
        results.println(result);
      }
    }
    Runtime.getRuntime().halt(0); // an oracle's threads must not keep the JVM
  }

  private static boolean run(String name, String[] arguments, PrintStream log) {
    try {
      var main = Class.forName(name).getDeclaredMethod("main", String[].class);
      main.setAccessible(true);
      main.invoke(null, (Object) arguments);
      return true;
    } catch (InvocationTargetException failure) {
      failure.getCause().printStackTrace(log);
    } catch (Throwable failure) {
      failure.printStackTrace(log);
    }
    return false;
  }
}
