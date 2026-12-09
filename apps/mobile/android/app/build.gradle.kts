import java.io.File
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    // Requires android/app/google-services.json to exist — see that path's note. The build
    // fails without it, by design (it's how the plugin finds the Firebase project to wire up).
    id("com.google.gms.google-services")
}

val signingPropertiesPath = providers.environmentVariable("VENUEWRANGLER_SIGNING_PROPERTIES").orNull
    ?.takeIf { it.isNotBlank() }
val windowsSigningFile = providers.environmentVariable("LOCALAPPDATA").orNull
    ?.takeIf { it.isNotBlank() }
    ?.let { File(it, "VenueWrangler/signing/key.properties") }
val signingPropertiesFile = signingPropertiesPath?.let { rootProject.file(it) }
    ?: windowsSigningFile?.takeIf { it.isFile }
    ?: rootProject.file("key.properties")
val keyProperties = Properties().apply {
    if (signingPropertiesPath != null || signingPropertiesFile.exists()) {
        signingPropertiesFile.inputStream().use { load(it) }
    }
}
// Passwords come from the environment (e.g. pasted from the password manager for one build) so
// they need not sit in a file beside the keystore; key.properties values are only a fallback.
val releaseStoreFile = keyProperties.getProperty("storeFile")?.takeIf { it.isNotBlank() }
val releaseKeyAlias = keyProperties.getProperty("keyAlias")?.takeIf { it.isNotBlank() }
val releaseStorePassword = providers.environmentVariable("VENUEWRANGLER_STORE_PASSWORD").orNull
    ?.takeIf { it.isNotBlank() }
    ?: keyProperties.getProperty("storePassword")?.takeIf { it.isNotBlank() }
val releaseKeyPassword = providers.environmentVariable("VENUEWRANGLER_KEY_PASSWORD").orNull
    ?.takeIf { it.isNotBlank() }
    ?: keyProperties.getProperty("keyPassword")?.takeIf { it.isNotBlank() }
    ?: releaseStorePassword
val hasReleaseKey = releaseStoreFile != null && releaseKeyAlias != null && releaseStorePassword != null

android {
    namespace = "com.venuewrangler.app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.venuewrangler.app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKey) {
            create("release") {
                storeFile = signingPropertiesFile.parentFile.resolve(releaseStoreFile!!)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseKey) signingConfigs.getByName("release") else null
            // Shrink, optimize and obfuscate release builds (Dart code is obfuscated separately with
            // --obfuscate --split-debug-info; keep the symbols to de-obfuscate crash reports).
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

tasks.matching { it.name == "assembleRelease" || it.name == "bundleRelease" }.configureEach {
    doFirst {
        if (!hasReleaseKey) {
            throw GradleException(
                "Release signing needs VENUEWRANGLER_SIGNING_PROPERTIES (storeFile, keyAlias) and VENUEWRANGLER_STORE_PASSWORD",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // Play Integrity standard API: per-request proof that a punch came from the genuine app on a
    // trusted device (see PlayIntegrityBridge.kt).
    implementation("com.google.android.play:integrity:1.4.0")
}

flutter {
    source = "../.."
}
