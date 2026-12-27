import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
  alias(libs.plugins.android)
  alias(libs.plugins.compose)
  alias(libs.plugins.serialization)
}

// The Mac app's build settings say where releases are, so there's one place to change it.
val macProject = providers.fileContents(layout.settingsDirectory.file("../Swirl.xcodeproj/project.xcproj")).asText.orElse("")
val updateRepository = macProject.map { Regex("\"UPDATE_GITHUB_REPOSITORY\": \"([^\"]+)\"").find(it)?.groupValues?.get(1).orEmpty() }.get()
// Releases are numbered 0.1, 0.2, … by the build that makes them.
val build = providers.gradleProperty("swirl.build").orElse("1").get().toInt()

android {
  namespace = "app.bitrig.swirl"
  compileSdk { version = release(37) { minorApiLevel = 2 } }

  defaultConfig {
    applicationId = "app.bitrig.swirl"
    minSdk = 29
    targetSdk = 37
    versionCode = build
    versionName = "0.$build"
    buildConfigField("String", "UPDATE_REPOSITORY", "\"$updateRepository\"")
    // The torrent engine is built for 64-bit ARM, which every phone since 2019 has.
    ndk { abiFilters += "arm64-v8a" }
  }

  buildTypes {
    release {
      isMinifyEnabled = true
      isShrinkResources = true
      proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
      // Replaced by the real key where releases are made.
      signingConfig = signingConfigs.getByName("debug")
    }
  }

  compileOptions {
    sourceCompatibility = JavaVersion.VERSION_21
    targetCompatibility = JavaVersion.VERSION_21
  }
  buildFeatures {
    compose = true
    buildConfig = true
  }
  androidResources { generateLocaleConfig = true }
  // So that writing to the log does nothing in tests.
  testOptions.unitTests.isReturnDefaultValues = true
  lint {
    warningsAsErrors = true
    abortOnError = true
    // Newer versions come out all the time, and are taken on purpose.
    disable += setOf("GradleDependency", "NewerVersionAvailable", "AndroidGradlePluginVersion", "OldTargetApi")
    // Older versions leave out what they don't know, which is what's wanted.
    disable += "UnusedAttribute"
    // Not from Play, so all languages are always there, and it's for phones and tablets with ARM.
    disable += setOf("AppBundleLocaleChanges", "ChromeOsAbiSupport")
    // Counts beside a word that isn't what's counted, such as "3 of 5 files". Real plurals are plurals.
    disable += "PluralsCandidate"
    // The picture for the widget picker is large on purpose, and shortcuts are ranked by the app itself.
    disable += setOf("VectorRaster", "ReportShortcutUsage")
    // A title comes before the modifier here, because every call has one.
    disable += "ModifierParameter"
    lintConfig = file("lint.xml")
  }
  // The other half of the engine's bridge, kept next to its Swift code.
  sourceSets["main"].kotlin.directories += "../Bridge/kotlin"
  // The licences are the Mac app's.
  sourceSets["main"].assets.directories += "../../App/Resources/Licenses"
  packaging {
    resources.excludes += "/META-INF/{AL2.0,LGPL2.1}"
    // The tools for videos are programs, which have to be files to run.
    jniLibs.useLegacyPackaging = true
    // A zip that only has a library's name, so that Android puts it with them.
    jniLibs.keepDebugSymbols += "**/libmodules.so"
  }
}

kotlin {
  compilerOptions {
    jvmTarget = JvmTarget.JVM_21
    // -Pswirl.strict=false while trying things out.
    allWarningsAsErrors = providers.gradleProperty("swirl.strict").map { it != "false" }.orElse(true)
    optIn.addAll(
      "androidx.compose.material3.ExperimentalMaterial3Api",
      "androidx.compose.material3.ExperimentalMaterial3ExpressiveApi",
      "androidx.compose.foundation.ExperimentalFoundationApi",
      "androidx.compose.foundation.layout.ExperimentalLayoutApi",
    )
  }
}

dependencies {
  implementation(platform(libs.compose.bom))
  implementation(libs.compose.ui)
  implementation(libs.compose.foundation)
  implementation(libs.compose.material3)
  implementation(libs.activity.compose)
  implementation(libs.core)
  implementation(libs.splash)
  implementation(libs.lifecycle.compose)
  implementation(libs.lifecycle.viewmodel)
  implementation(libs.lifecycle.process)
  implementation(libs.media3.exoplayer)
  implementation(libs.media3.hls)
  implementation(libs.media3.session)
  implementation(libs.media3.compose)
  implementation(libs.glance)
  implementation(libs.glance.material3)
  implementation(libs.work)
  implementation(libs.serialization)
  implementation(libs.coroutines)
  // For the bridge, which runs the scripts that some sites need.
  implementation(libs.javascript)
  testImplementation(libs.junit)
}
