// Stork Live for Android. Android Gradle Plugin 9 compiles Kotlin itself; the Kotlin version is pinned here.
buildscript {
    repositories {
        google()
        mavenCentral()
    }
    dependencies {
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:2.3.21")
    }
}
plugins {
    id("com.android.application") version "9.2.1" apply false
    id("com.android.library") version "9.2.1" apply false
    // :storklive-compose only (the Compose compiler; same version as Kotlin)
    id("org.jetbrains.kotlin.plugin.compose") version "2.3.21" apply false
    // build-time only: publishes :storklive to Maven Central (the Central Portal). It adds nothing to the library itself.
    id("com.vanniktech.maven.publish") version "0.37.0" apply false
}
