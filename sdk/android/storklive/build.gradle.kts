import com.vanniktech.maven.publish.AndroidSingleVariantLibrary
import com.vanniktech.maven.publish.JavadocJar
import com.vanniktech.maven.publish.SourcesJar

plugins {
    id("com.android.library")
    id("com.vanniktech.maven.publish")
}

android {
    namespace = "ai.stork.live"
    compileSdk = 36

    defaultConfig {
        minSdk = 26
        consumerProguardFiles("consumer-rules.pro")
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlin {
        // every public declaration says so and states its type: nothing becomes part of the published interface by accident
        explicitApi()
        compilerOptions {
            jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        }
    }
    testOptions {
        unitTests.all {
            it.maxHeapSize = "1g"
            // the tests read the web client's own files: assets/, examples/ and (if present) the free avatar library next to this repository
            it.systemProperty("storklive.repo", rootProject.projectDir.resolve("../..").canonicalPath)
            it.systemProperty("storklive.avatars", System.getenv("STORKLIVE_AVATARS") ?: rootProject.projectDir.resolve("../../../stork-live-avatars").canonicalPath)
            it.testLogging { events("passed", "skipped", "failed"); showStandardStreams = true }
        }
    }
}

dependencies {
    // only for the bindLifecycle extension (Lifecycle.kt): compiled against, not brought into the app; an app that has a LifecycleOwner has it
    compileOnly("androidx.lifecycle:lifecycle-common:2.6.2")
    testImplementation("junit:junit:4.13.2")
}

// ---- Maven Central: ai.stork:storklive
//   ./gradlew :storklive:publishToMavenLocal                  unsigned, into ~/.m2 (no credentials needed)
//   ./gradlew :storklive:publishAndReleaseToMavenCentral      what .github/workflows/publish-android.yml runs
// Credentials and the signing key come only from Gradle properties, in CI as environment variables:
//   ORG_GRADLE_PROJECT_mavenCentralUsername / ORG_GRADLE_PROJECT_mavenCentralPassword     a Central Portal user token (not the login)
//   ORG_GRADLE_PROJECT_signingInMemoryKey / ORG_GRADLE_PROJECT_signingInMemoryKeyPassword  the armoured private key and its passphrase
// Nothing is signed unless signingInMemoryKey is set, so local runs need no key. Central itself refuses unsigned files.
mavenPublishing {
    coordinates("ai.stork", "storklive", "0.3.1")
    // the release AAR, its sources, and an empty javadoc jar (Central requires the file, not its contents; the sources jar carries the KDoc)
    configure(AndroidSingleVariantLibrary(javadocJar = JavadocJar.Empty(), sourcesJar = SourcesJar.Sources(), variant = "release"))
    // upload to the Central Portal, wait for its validation, and release without a click in the portal
    publishToMavenCentral(automaticRelease = true)
    if (providers.gradleProperty("signingInMemoryKey").isPresent) signAllPublications()

    pom {
        name.set("Stork Live")
        description.set("A talking avatar for voice agents with no API key and no per-minute charge. Native Android client: the phone draws the face and the lips follow any audio.")
        inceptionYear.set("2026")
        url.set("https://www.stork.ai/live")
        licenses {
            license {
                name.set("Apache-2.0")
                url.set("https://www.apache.org/licenses/LICENSE-2.0.txt")
                distribution.set("repo")
            }
        }
        developers {
            developer {
                id.set("stork")
                name.set("Stork")
                url.set("https://www.stork.ai")
            }
        }
        scm {
            url.set("https://github.com/jupiterspins/stork-live/tree/main/sdk/android")
            connection.set("scm:git:https://github.com/jupiterspins/stork-live.git")
            developerConnection.set("scm:git:ssh://git@github.com/jupiterspins/stork-live.git")
        }
    }
}
