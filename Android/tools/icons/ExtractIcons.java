import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;

/**
 * Writes the Material icons listed in icons.txt as vector drawables, so that notifications, tiles and widgets
 * can use the same ones as the app without shipping the whole icon library.
 *
 *   java -cp "jars/*" ExtractIcons.java icons.txt ../../app/src/main/res/drawable
 *
 * The jars are the classes.jar of androidx.compose.material:material-icons-{core,extended} and of the Compose
 * libraries they need. The icons are Google's, under the Apache License 2.0.
 */
public class ExtractIcons {
  public static void main(String[] args) throws Exception {
    Path out = Path.of(args[1]);
    Files.createDirectories(out);
    int count = 0;
    for (String line : Files.readAllLines(Path.of(args[0]))) {
      if (line.isBlank() || line.startsWith("#")) continue;
      String[] parts = line.trim().split("\\s+");
      String icon = parts[1];
      boolean mirrored = icon.startsWith("<");
      if (mirrored) icon = icon.substring(1);
      try {
        Files.writeString(out.resolve("ic_" + parts[0] + ".xml"), draw(icon, mirrored));
        count++;
      } catch (ClassNotFoundException e) {
        System.err.println("There's no icon called " + icon);
      }
    }
    System.out.println(count + " icons");
  }

  static String draw(String icon, boolean mirrored) throws Exception {
    String base = "androidx.compose.material.icons." + (mirrored ? "automirrored." : "") + "rounded.";
    String group = mirrored ? "androidx.compose.material.icons.Icons$AutoMirrored$Rounded" : "androidx.compose.material.icons.Icons$Rounded";
    Object owner = Class.forName(group).getField("INSTANCE").get(null);
    Class<?> file = Class.forName(base + (Character.isDigit(icon.charAt(0)) ? "_" : "") + icon + "Kt");
    Object image = file.getMethod("get" + (Character.isDigit(icon.charAt(0)) ? "_" : "") + icon, owner.getClass()).invoke(null, owner);
    StringBuilder paths = new StringBuilder();
    group(image.getClass().getMethod("getRoot").invoke(image), paths);
    return "<vector xmlns:android=\"http://schemas.android.com/apk/res/android\" android:width=\"24dp\" android:height=\"24dp\"\n"
      + "    android:viewportWidth=\"24\" android:viewportHeight=\"24\"" + (mirrored ? " android:autoMirrored=\"true\"" : "") + ">\n" + paths + "</vector>\n";
  }

  static void group(Object group, StringBuilder out) throws Exception {
    for (Iterator<?> i = ((Iterable<?>) group).iterator(); i.hasNext();) {
      Object node = i.next();
      if (node.getClass().getSimpleName().equals("VectorGroup")) { group(node, out); continue; }
      StringBuilder data = new StringBuilder();
      for (Object step : (List<?>) node.getClass().getMethod("getPathData").invoke(node)) data.append(step(step));
      out.append("  <path android:fillColor=\"#FFFFFFFF\" android:pathData=\"").append(data).append("\"/>\n");
    }
  }

  static final Map<String, String> LETTERS = Map.ofEntries(
    Map.entry("MoveTo", "M"), Map.entry("RelativeMoveTo", "m"), Map.entry("LineTo", "L"), Map.entry("RelativeLineTo", "l"),
    Map.entry("HorizontalTo", "H"), Map.entry("RelativeHorizontalTo", "h"), Map.entry("VerticalTo", "V"), Map.entry("RelativeVerticalTo", "v"),
    Map.entry("CurveTo", "C"), Map.entry("RelativeCurveTo", "c"), Map.entry("ReflectiveCurveTo", "S"), Map.entry("RelativeReflectiveCurveTo", "s"),
    Map.entry("QuadTo", "Q"), Map.entry("RelativeQuadTo", "q"), Map.entry("ReflectiveQuadTo", "T"), Map.entry("RelativeReflectiveQuadTo", "t"),
    Map.entry("ArcTo", "A"), Map.entry("RelativeArcTo", "a"), Map.entry("Close", "z"));

  static String step(Object step) throws Exception {
    String name = step.getClass().getSimpleName();
    StringBuilder out = new StringBuilder(LETTERS.get(name));
    boolean first = true;
    for (Field field : step.getClass().getDeclaredFields()) {
      if (Modifier.isStatic(field.getModifiers())) continue;
      field.setAccessible(true);
      Object value = field.get(step);
      String text = value instanceof Boolean b ? (b ? "1" : "0") : number((Float) value);
      if (!first) out.append(',');
      out.append(text);
      first = false;
    }
    return out.toString();
  }

  static String number(float value) {
    String text = String.format(Locale.ROOT, "%.2f", value);
    return text.contains(".") ? text.replaceAll("0+$", "").replaceAll("\\.$", "").replaceAll("^-0$", "0") : text;
  }
}
