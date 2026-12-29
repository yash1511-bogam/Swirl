import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
  alias(libs.plugins.android)
  alias(libs.plugins.compose)
  alias(libs.plugins.serialization)
}

// The Mac app's build settings say where releases are, so there's one place to change it.
val macProject = providers.fileContents(layout.settingsDirectory.file("../Swirl.xcodeproj/project.xcproj")).asText.orElse("")
val updateRepository = macProject.map { Regex("\"UPDATE_GITHUB_REPOSITORY\": \"([^\"]+)\"").find(it)?.groupValues?.get(1).orEmpty() }.get()
// The version is the same for the Mac, iPhone and Android: Scripts/version.sh says which one a release has. A build that isn't a
// release has the Mac project's.
fun macSetting(name: String) = macProject.map { Regex("\"$name\": \"([^\"]+)\"").find(it)?.groupValues?.get(1).orEmpty() }.get()
val releaseNumber = providers.gradleProperty("swirl.build").orNull?.toInt()
val releaseVersion = providers.gradleProperty("swirl.version").orNull
// Swirl downloads its own new versions. Stores don't allow that and do it themselves: -Pswirl.store=true makes a version for one.
val isForStore = providers.gradleProperty("swirl.store").map { it != "false" }.getOrElse(false)
val updateFeed = providers.gradleProperty("swirl.feed").getOrElse("https://api.github.com/repos/$updateRepository/releases?per_page=20")
// The key that releases are signed with, where they're made: see Scripts/package-android-ci.sh.
val keystore = providers.environmentVariable("SWIRL_KEYSTORE").orNull

android {
  namespace = "app.bitrig.swirl"
  compileSdk { version = release(37) { minorApiLevel = 2 } }

  defaultConfig {
    applicationId = "app.bitrig.swirl"
    minSdk = 29
    targetSdk = 37
    versionCode = releaseNumber ?: macSetting("CURRENT_PROJECT_VERSION").toIntOrNull() ?: 1
    versionName = releaseVersion ?: macSetting("MARKETING_VERSION").ifEmpty { "0.0" }
    buildConfigField("String", "UPDATE_FEED", "\"$updateFeed\"")
    buildConfigField("boolean", "UPDATES_ITSELF", "${!isForStore}")
    // The torrent engine is built for 64-bit ARM, which every phone since 2019 has.
    ndk { abiFilters += "arm64-v8a" }
  }

  signingConfigs {
    if (keystore != null) {
      create("release") {
        storeFile = file(keystore)
        storeType = "pkcs12"
        storePassword = providers.environmentVariable("SWIRL_KEYSTORE_PASSWORD").get()
        keyAlias = "swirl"
        keyPassword = storePassword
      }
    }
  }

  buildTypes {
    release {
      isMinifyEnabled = true
      isShrinkResources = true
      proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
      // Without the real key it's this computer's own, which is enough for trying it out.
      signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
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
  // The language can be changed in the app, so a store may not leave any out.
  bundle { language { enableSplit = false } }
  // So that writing to the log does nothing in tests.
  testOptions.unitTests.isReturnDefaultValues = true
  lint {
    warningsAsErrors = true
    abortOnError = true
    // Newer versions of what the app is made of come out all the time. That mustn't stop a release, so they're taken on purpose.
    disable += setOf("GradleDependency", "NewerVersionAvailable", "AndroidGradlePluginVersion", "OldTargetApi")
    // The engine, Python and FFmpeg are made for ARM, which every phone and nearly every tablet has.
    disable += "ChromeOsAbiSupport"
  }
  // The other half of the engine's bridge, kept next to its Swift code.
  sourceSets["main"].kotlin.directories += "../Bridge/kotlin"
  // The licences are the Mac app's.
  sourceSets["main"].assets.directories += "../../App/Resources/Licenses"
  sourceSets["main"].assets.directories += "../../iOS/App/Resources/Licenses"
  // The terms and the privacy policy are the same for all of them.
  sourceSets["main"].assets.directories += "../../App/Resources/Legal"
  // Only the Mac app updates itself with it.
  androidResources.ignoreAssetsPatterns += "License-Sparkle.txt"
  packaging {
    resources.excludes += "/META-INF/{AL2.0,LGPL2.1}"
    // The tools for videos are programs, which have to be files to run.
    jniLibs.useLegacyPackaging = true
    // A zip that only has a library's name, so that Android puts it with them.
    jniLibs.keepDebugSymbols += "**/libmodules.so"
  }
}

androidComponents {
  // Asks for the permission to install apps, which a version for a store may not have.
  if (!isForStore) onVariants { it.sources.manifests.addStaticManifestFile("src/updates/AndroidManifest.xml") }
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
  // Where a foldable folds, and how far it's open.
  implementation(libs.window)
  implementation(libs.serialization)
  implementation(libs.coroutines)
  // For the bridge, which runs the scripts that some sites need.
  implementation(libs.javascript)
  testImplementation(libs.junit)
}
