plugins {
    id("com.android.library")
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
    testImplementation("junit:junit:4.13.2")
}
