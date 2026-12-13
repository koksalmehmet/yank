// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.ksp)
}

val cloudflareClientId = providers.gradleProperty("yankCloudflareClientId").orElse("").get()
require(cloudflareClientId.all { it.isLetterOrDigit() || it in ".-_" }) { "Invalid Cloudflare OAuth client ID" }

android {
    namespace = "com.thepatientzero.yank"
    compileSdk = 37
    ndkVersion = "27.2.12479018"

    defaultConfig {
        applicationId = "com.thepatientzero.yank"
        minSdk = 29
        targetSdk = 36
        versionCode = 1
        versionName = "1.0.0"
        buildConfigField("String", "YANK_CLOUDFLARE_CLIENT_ID", "\"$cloudflareClientId\"")
        // The speech engine is built for 64-bit ARM phones only. Other devices still run the app; the dictation
        // controls say the engine is not on this device (SpeechEngine.isAvailable).
        externalNativeBuild {
            cmake {
                abiFilters += "arm64-v8a"
                arguments += listOf("-DANDROID_STL=c++_static", "-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON")
                targets += "yankspeech"
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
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

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
            excludes += "/META-INF/versions/**"
        }
    }
}

// The speech model catalogue is one file shared by every platform, docs/speech-models.json. It is copied into the app's assets at
// build time, so the repository holds no second copy.
val speechAssets = layout.buildDirectory.dir("generated/assets/speechModels")
val copySpeechModels = tasks.register<Copy>("copySpeechModels") {
    from(rootProject.file("../docs/speech-models.json"))
    into(speechAssets)
}

android.sourceSets.getByName("main").assets.directories.add(speechAssets.get().asFile.path)
val buildSyncNetwork = tasks.register<Exec>("buildSyncNetwork") {
    workingDir(rootProject.file("../server/networks/mobile"))
    commandLine("make", "android")
}
tasks.named("preBuild").configure { dependsOn(copySpeechModels, buildSyncNetwork) }

ksp {
    arg("room.schemaLocation", "$projectDir/schemas")
    arg("room.generateKotlin", "true")
}

dependencies {
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.biometric)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.navigation.compose)

    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.material.icons.extended)
    implementation(libs.androidx.compose.foundation)
    debugImplementation(libs.androidx.compose.ui.tooling)

    implementation(libs.androidx.room.runtime)
    implementation(libs.androidx.room.ktx)
    ksp(libs.androidx.room.compiler)

    implementation(libs.androidx.work.runtime.ktx)

    implementation(libs.androidx.camera.core)
    implementation(libs.androidx.camera.camera2)
    implementation(libs.androidx.camera.lifecycle)
    implementation(libs.androidx.camera.view)
    implementation(libs.mlkit.barcode.scanning)

    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.kotlinx.serialization.json)

    implementation(libs.tink.android)
    implementation(libs.zxing.core)
    implementation(libs.bouncycastle.bcprov)
    implementation(libs.okhttp)
    implementation(files("libs/yanknet.aar"))
}
