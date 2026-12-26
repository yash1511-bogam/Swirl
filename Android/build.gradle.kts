buildscript {
  // Android's plugin brings a Kotlin of its own. This is the version the Compose plugin is made for.
  dependencies { classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:${libs.versions.kotlin.get()}") }
}

plugins {
  alias(libs.plugins.android) apply false
  alias(libs.plugins.compose) apply false
  alias(libs.plugins.serialization) apply false
}
