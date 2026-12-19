// ai.stork:storklive-compose — a Jetpack Compose wrapper around StorkLiveView. A module of its own so that apps without Compose
// never get Compose through ai.stork:storklive.
import com.vanniktech.maven.publish.AndroidSingleVariantLibrary
import com.vanniktech.maven.publish.JavadocJar
import com.vanniktech.maven.publish.SourcesJar

plugins {
    id("com.android.library")
    id("org.jetbrains.kotlin.plugin.compose")
    id("com.vanniktech.maven.publish")
}

android {
    namespace = "ai.stork.live.compose"
    compileSdk = 36
    defaultConfig { minSdk = 26 }
    buildFeatures { compose = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlin {
        explicitApi()
        compilerOptions { jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17) }
    }
}

dependencies {
    api(project(":storklive"))
    // the oldest versions this needs: an app's own (newer) Compose wins in dependency resolution
    implementation("androidx.compose.runtime:runtime:1.7.6")
    implementation("androidx.compose.ui:ui:1.7.6")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
}

// Not part of .github/workflows/publish-android.yml (which publishes :storklive only). Local: ./gradlew :storklive-compose:publishToMavenLocal
mavenPublishing {
    coordinates("ai.stork", "storklive-compose", "0.3.0")
    configure(AndroidSingleVariantLibrary(javadocJar = JavadocJar.Empty(), sourcesJar = SourcesJar.Sources(), variant = "release"))
    publishToMavenCentral(automaticRelease = true)
    if (providers.gradleProperty("signingInMemoryKey").isPresent) signAllPublications()
    pom {
        name.set("Stork Live for Jetpack Compose")
        description.set("StorkLiveAvatar: the Stork Live talking avatar as a composable.")
        inceptionYear.set("2026")
        url.set("https://www.stork.ai/live")
        licenses { license { name.set("Apache-2.0"); url.set("https://www.apache.org/licenses/LICENSE-2.0.txt"); distribution.set("repo") } }
        developers { developer { id.set("stork"); name.set("Stork"); url.set("https://www.stork.ai") } }
        scm {
            url.set("https://github.com/jupiterspins/stork-live/tree/main/sdk/android")
            connection.set("scm:git:https://github.com/jupiterspins/stork-live.git")
            developerConnection.set("scm:git:ssh://git@github.com/jupiterspins/stork-live.git")
        }
    }
}
