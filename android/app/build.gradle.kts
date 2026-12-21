import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.ngozz.vsl_school"
    // flutter_local_notifications needs compileSdk 37+ and core library
    // desugaring (see its README, "Gradle setup").
    compileSdk = maxOf(flutter.compileSdkVersion, 37)

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.ngozz.vsl_school"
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
        multiDexEnabled = true
        // Labels differ per flavor so the two installs are distinguishable.
        manifestPlaceholders["appLabel"] = "VSL School"
    }

    // Two variants built from one checkout:
    //   lite (default) - lessons stream from the CDN (~50 MB APK)
    //   full           - data/videos bundled (~3 GB APK, local use only);
    //                    the .full suffix lets it coexist with lite.
    flavorDimensions += "variant"
    productFlavors {
        create("lite") {
            dimension = "variant"
        }
        create("full") {
            dimension = "variant"
            applicationIdSuffix = ".full"
            manifestPlaceholders["appLabel"] = "VSL School Full"
        }
    }

    // CI injects android/key.properties (from GitHub secrets); when absent,
    // release builds fall back to debug signing so local dev still works.
    buildTypes {
        release {
            signingConfig = if (rootProject.file("key.properties").exists()) {
                val keystoreProperties = Properties().apply {
                    load(FileInputStream(rootProject.file("key.properties")))
                }
                signingConfigs.create("release").apply {
                    storeFile = file(keystoreProperties["storeFile"] as String)
                    storePassword = keystoreProperties["storePassword"] as String
                    keyAlias = keystoreProperties["keyAlias"] as String
                    keyPassword = keystoreProperties["keyPassword"] as String
                }
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
