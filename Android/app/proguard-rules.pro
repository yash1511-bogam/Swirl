# The Swift engine finds these by name.
-keep class app.swirl.bridge.** { *; }
# Only the app's own names in stack traces, which would otherwise be meaningless.
-keepattributes SourceFile,LineNumberTable
