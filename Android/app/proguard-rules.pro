# The Swift engine finds these by name.
-keep class app.swirl.bridge.** { *; }
# Only the app's own names in stack traces, which would otherwise be meaningless.
-keepattributes SourceFile,LineNumberTable

# Nothing is written to the log in release builds, by the app or what it's built with.
-assumenosideeffects class android.util.Log {
    public static *** v(...);
    public static *** d(...);
    public static *** i(...);
    public static *** w(...);
    public static *** e(...);
    public static *** println(...);
}
