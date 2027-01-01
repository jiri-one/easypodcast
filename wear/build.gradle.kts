import java.util.Properties

plugins {
    alias(libs.plugins.android.application)
    // Not applied: it only raises the Kotlin version built into AGP.
    alias(libs.plugins.kotlin.android) apply false
    alias(libs.plugins.compose.compiler)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.roborazzi)
}

// The Data Layer connects the watch only to a phone app signed with the same key.
val phoneApp = file("../app/android")
val keyProperties = phoneApp.resolve("key.properties").takeIf { it.isFile }?.let { file ->
    Properties().apply { file.inputStream().use { load(it) } }
}

android {
    namespace = "one.jiri.easypodcast"
    compileSdk = 37

    defaultConfig {
        applicationId = "one.jiri.easypodcast"
        minSdk = 36
        targetSdk = 36
        versionCode = 1
        versionName = "1.0.0"
    }

    signingConfigs {
        if (keyProperties != null) {
            create("release") {
                storeFile = phoneApp.resolve(keyProperties.getProperty("storeFile"))
                storePassword = keyProperties.getProperty("storePassword")
                keyAlias = keyProperties.getProperty("keyAlias")
                keyPassword = keyProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
            signingConfig = signingConfigs.getByName(if (keyProperties != null) "release" else "debug")
        }
    }

    buildFeatures {
        compose = true
    }

    androidResources {
        localeFilters += listOf("en", "cs")
    }

    testOptions {
        unitTests.isIncludeAndroidResources = true
    }
}

dependencies {
    implementation(libs.activity.compose)
    implementation(libs.wear.compose.foundation)
    implementation(libs.wear.compose.material3)
    implementation(libs.tiles)
    implementation(libs.protolayout.material3)
    implementation(libs.media3.exoplayer)
    implementation(libs.media3.session)
    implementation(libs.media3.ui)
    implementation(libs.work.runtime)
    implementation(libs.play.services.wearable)
    implementation(libs.serialization.json)
    implementation(libs.coroutines.guava)

    testImplementation(libs.junit)
    testImplementation(libs.robolectric)
    testImplementation(libs.roborazzi)
    testImplementation(libs.compose.ui.test.junit4)
    testImplementation(libs.tiles.testing)
    debugImplementation(libs.compose.ui.test.manifest)
    // Only for tests, but as a test dependency its resources would be missing.
    debugImplementation(libs.tiles.renderer)
}
