import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

val releaseSigningValues = listOf("ANDROID_KEYSTORE_PATH", "ANDROID_KEYSTORE_PASSWORD", "ANDROID_KEY_ALIAS", "ANDROID_KEY_PASSWORD")
    .associateWith { providers.environmentVariable(it).orNull }
val devSigningValues = listOf("ANDROID_DEV_KEYSTORE_PATH", "ANDROID_DEV_KEYSTORE_PASSWORD", "ANDROID_DEV_KEY_ALIAS", "ANDROID_DEV_KEY_PASSWORD")
    .associateWith { providers.environmentVariable(it).orNull }
val releaseRepository = providers.environmentVariable("GG_RELEASE_REPOSITORY").orElse("GoldenglowMeow/GGGateway")

android {
    namespace = "com.gggateway.app"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.gggateway.app"
        minSdk = 29
        targetSdk = 36
        versionCode = 12
        versionName = "0.2.4"
        resValue("string", "gg_release_repository", releaseRepository.get())
    }

    buildTypes {
        debug {
            applicationIdSuffix = ".dev"
            versionNameSuffix = "-dev"
        }
        release {
            resValue("string", "gg_release_repository", releaseRepository.get())
        }
    }

    if (releaseSigningValues.values.all { !it.isNullOrBlank() }) {
        val releaseSigning = signingConfigs.create("sideLoadRelease") {
            storeFile = file(requireNotNull(releaseSigningValues["ANDROID_KEYSTORE_PATH"]))
            storePassword = releaseSigningValues["ANDROID_KEYSTORE_PASSWORD"]
            keyAlias = releaseSigningValues["ANDROID_KEY_ALIAS"]
            keyPassword = releaseSigningValues["ANDROID_KEY_PASSWORD"]
        }
        buildTypes.getByName("release").signingConfig = releaseSigning
    }

    if (devSigningValues.values.all { !it.isNullOrBlank() }) {
        val devSigning = signingConfigs.create("sideLoadDev") {
            storeFile = file(requireNotNull(devSigningValues["ANDROID_DEV_KEYSTORE_PATH"]))
            storePassword = devSigningValues["ANDROID_DEV_KEYSTORE_PASSWORD"]
            keyAlias = devSigningValues["ANDROID_DEV_KEY_ALIAS"]
            keyPassword = devSigningValues["ANDROID_DEV_KEY_PASSWORD"]
        }
        buildTypes.getByName("debug").signingConfig = devSigning
    }

    buildFeatures { compose = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging.dex.useLegacyPackaging = true
    packaging.resources.excludes += setOf(
        "META-INF/INDEX.LIST",
        "META-INF/DEPENDENCIES",
        "META-INF/AL2.0",
        "META-INF/LGPL2.1",
        "META-INF/io.netty.versions.properties",
    )
}

kotlin {
    compilerOptions.jvmTarget.set(JvmTarget.JVM_17)
}

val hookSource = layout.projectDirectory.file("../../shared/scripts/playground-hook.js")
val siteKeySource = layout.projectDirectory.file("../../shared/config/playground-site-key.txt")
val iconSource = layout.projectDirectory.file("../../shared/assets/AppIcon.png")
val gatewayAssets = layout.buildDirectory.dir("generated/gatewayAssets")
val gatewayResources = layout.buildDirectory.dir("generated/gatewayResources")

val prepareLauncherIcon by tasks.registering(Sync::class) {
    from(iconSource) {
        into("drawable-nodpi")
        rename { "gg_gateway_artwork.png" }
    }
    into(gatewayResources)
}

val prepareGatewayAssets by tasks.registering(Sync::class) {
    from(hookSource, siteKeySource)
    into(gatewayAssets)
    doLast {
        val assets = gatewayAssets.get().asFile
        check(assets.resolve("playground-hook.js").readText().isNotBlank()) { "Shared playground-hook.js is empty" }
        check(assets.resolve("playground-site-key.txt").readText().trim().isNotBlank()) { "Shared playground-site-key.txt is empty" }
    }
}

android.sourceSets.getByName("main").assets.srcDir(gatewayAssets)
android.sourceSets.getByName("main").res.srcDir(gatewayResources)
tasks.named("preBuild") { dependsOn(prepareGatewayAssets, prepareLauncherIcon) }

dependencies {
    implementation(project(":gateway"))
    implementation(platform("androidx.compose:compose-bom:2025.10.00"))
    implementation("androidx.activity:activity-compose:1.11.0")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core:1.7.8")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.core:core-ktx:1.17.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.9.4")
    implementation("androidx.webkit:webkit:1.15.0")
}
