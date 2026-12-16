import java.io.File
import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val releaseKeyProperties = Properties()
val releaseKeyPropsFile: File? = listOfNotNull(
    rootProject.file("key.properties").takeIf { it.isFile },
    System.getenv("TERMAXAL_ANDROID_KEY_PROPERTIES")?.let { File(it) }?.takeIf { it.isFile },
    File(System.getProperty("user.home"), ".config/termaxal/android-key.properties").takeIf { it.isFile },
).firstOrNull()

val hasReleaseSigning: Boolean = if (releaseKeyPropsFile != null) {
    FileInputStream(releaseKeyPropsFile).use { releaseKeyProperties.load(it) }
    val storePath = releaseKeyProperties.getProperty("storeFile")
    !storePath.isNullOrBlank() && File(storePath).isFile
} else {
    false
}

android {
    namespace = "com.termaxal.termaxal_gui"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.termaxal.termaxal_gui"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                keyAlias = releaseKeyProperties.getProperty("keyAlias")
                keyPassword = releaseKeyProperties.getProperty("keyPassword")
                storeFile = File(releaseKeyProperties.getProperty("storeFile"))
                storePassword = releaseKeyProperties.getProperty("storePassword")
            }
        }
    }

    buildTypes {
        release {
            if (hasReleaseSigning) {
                signingConfig = signingConfigs.getByName("release")
            } else {
                logger.warn("Termaxal: no Android release keystore found; falling back to debug signing.")
                signingConfig = signingConfigs.getByName("debug")
            }
            isMinifyEnabled = false
            isShrinkResources = false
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
