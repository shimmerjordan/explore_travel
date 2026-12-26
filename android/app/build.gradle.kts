import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Optional release signing. If `android/key.properties` exists (created
// locally or by the CI workflow from secrets) we load the upload
// keystore details from it and produce a properly-signed APK. Without
// the file we silently fall back to debug-signing so the dev loop
// (`flutter run --release`) keeps working.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}
val hasUploadKey = keystoreProperties.getProperty("storeFile") != null

// Committed, stable release key (android/keystore/explore-release.jks). Its
// whole point is that EVERY build — local and every CI run — signs release
// APKs with the SAME signature, so users can upgrade in place ("覆盖安装")
// without the "软件包冲突 / 应用未安装" error. Previously release builds with
// no key.properties fell back to the *debug* key, which CI regenerates each
// run → every CI APK had a different signature → no in-place upgrade.
//
// This is a sideload signing key (password is public, in-repo) — fine for
// distributing APKs directly. For Play Store, set the ANDROID_KEYSTORE_*
// secrets / android/key.properties instead; that path still takes precedence.
val stableKeystoreFile = rootProject.file("keystore/explore-release.jks")
val hasStableKey = stableKeystoreFile.exists()

android {
    namespace = "com.explorejournal.explore_journal"
    // flutter_webrtc needs compileSdk >= 36. Take the max so IDE migrators
    // that reset this to flutter.compileSdkVersion still produce ≥36.
    compileSdk = maxOf(36, flutter.compileSdkVersion)
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.explorejournal.explore_journal"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // record_android needs ≥ 23，flutter_tts needs ≥ 24 (Android 7.0)。
        // Use maxOf so any IDE / Flutter migrator that resets
        // `flutter.minSdkVersion` to 21 will still produce 24 here.
        // DO NOT change to a plain assignment.
        minSdk = maxOf(24, flutter.minSdkVersion)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // `--target-platform` only picks which engines go in; plugins still
        // bring their .so for every CPU. Keep the two in step. Not together
        // with `--split-per-abi`, which filters on its own (AGP rejects both).
        val platforms = findProperty("target-platform") as String?
        if (platforms != null && findProperty("split-per-abi") != "true") {
            val abis = mapOf(
                "android-arm" to "armeabi-v7a",
                "android-arm64" to "arm64-v8a",
                "android-x86" to "x86",
                "android-x64" to "x86_64",
            )
            ndk { abiFilters += platforms.split(",").mapNotNull { abis[it] } }
        }
    }

    packaging {
        // Compress the .so files. AGP's default stores them as they are, to be
        // loaded straight from the APK, which doubles the download; the in-app
        // updater fetches the whole file, often over a phone's hotspot. The
        // price is about 9 MB more on the device, where they get unpacked.
        jniLibs.useLegacyPackaging = true
    }

    signingConfigs {
        if (hasUploadKey) {
            create("upload") {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
        if (hasStableKey) {
            create("stable") {
                storeFile = stableKeystoreFile
                storePassword = "explorejournal"
                keyAlias = "explore"
                keyPassword = "explorejournal"
            }
        }
    }

    // ONE signature for every build type on this machine. Signing precedence:
    //   1. android/key.properties  — your own Play Store upload key
    //   2. committed stable key    — same signature everywhere, so 覆盖安装
    //      works out of the box
    //   3. debug key               — last resort (per-machine, NOT
    //      upgrade-compatible across builds; only on a checkout that somehow
    //      lacks the committed keystore)
    val sharedSigningConfig = when {
        hasUploadKey -> signingConfigs.getByName("upload")
        hasStableKey -> signingConfigs.getByName("stable")
        else -> signingConfigs.getByName("debug")
    }

    buildTypes {
        // EVERY build type signs with the same key on purpose — debug, release,
        // and the `profile` type the Flutter plugin adds. Android refuses to
        // replace an installed APK whose signature differs, so `flutter run`
        // used to uninstall the release build first, taking the journal, fog
        // tiles, vault and every setting with it. Same key + same applicationId
        // + a versionCode that is not lower = a plain in-place upgrade, data
        // untouched.
        //
        // configureEach (lazy) rather than naming build types: `profile` is
        // registered by the Flutter plugin, and this way any build type added
        // later is covered too instead of silently falling back to the
        // per-machine debug key. Verify with:
        //   cd android && ./gradlew :app:signingReport
        // Every variant must report the same SHA1.
        configureEach {
            signingConfig = sharedSigningConfig
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Embedded frpc, built by `gomobile bind` into app/libs/frpmobile.aar
    // (see docs/frp_embed.md / CI). Included only when present so a bare
    // checkout without the gomobile build still compiles — FrpBridge reaches
    // it via reflection and degrades to "unsupported" when it's missing.
    val frpAar = file("libs/frpmobile.aar")
    if (frpAar.exists()) {
        implementation(files(frpAar))
    }
}
