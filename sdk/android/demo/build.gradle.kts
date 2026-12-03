plugins {
    id("com.android.application")
}

android {
    namespace = "ai.stork.livedemo"
    compileSdk = 36

    defaultConfig {
        // -PdemoAppId=ai.stork.livetest installs the same demo under another identifier (the site-key tests: a key is registered for an app identifier)
        applicationId = providers.gradleProperty("demoAppId").orNull ?: "ai.stork.livedemo"
        minSdk = 26
        targetSdk = 36
        versionCode = 1
        versionName = "0.1"
    }
    buildTypes {
        // measured as a release build (optimised by R8), signed with the debug key so it installs from adb
        release {
            isMinifyEnabled = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
            signingConfig = signingConfigs.getByName("debug")
            isDebuggable = false
        }
    }
    buildFeatures { buildConfig = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlin {
        compilerOptions {
            jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        }
    }
}

dependencies {
    implementation(project(":storklive"))
}
