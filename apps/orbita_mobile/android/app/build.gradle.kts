import java.io.File

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val ruStorePushProjectId = providers.environmentVariable("ORBITA_RUSTORE_PUSH_PROJECT_ID")
    .orNull.orEmpty()
require(ruStorePushProjectId.isEmpty() || ruStorePushProjectId.matches(Regex("[A-Za-z0-9_-]{1,128}"))) {
    "Invalid RuStore Push project ID"
}
val ruStorePushEnabled = ruStorePushProjectId.isNotEmpty()
val requireTestSigning = providers.environmentVariable("ORBITA_TEST_SIGNING_REQUIRED").orNull == "true"

android {
    namespace = "ru.orbita.taxi.dev"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "ru.orbita.taxi.dev"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["orbitaRuStorePushEnabled"] = ruStorePushEnabled.toString()
        manifestPlaceholders["orbitaRuStorePushProjectId"] = ruStorePushProjectId
    }

    sourceSets.named("main") {
        java.srcDir(if (ruStorePushEnabled) "src/rustore/kotlin" else "src/noRustore/kotlin")
    }

    if (requireTestSigning) {
        fun signingVariable(name: String): String =
            providers.environmentVariable(name).orNull?.takeIf { it.isNotBlank() }
                ?: error("Missing $name for Orbita test signing")

        signingConfigs.getByName("debug").apply {
            storeFile = File(signingVariable("ORBITA_TEST_KEYSTORE_PATH")).also {
                require(it.isAbsolute && it.isFile) { "Orbita test keystore is unavailable" }
            }
            storeType = "JKS"
            storePassword = signingVariable("ORBITA_TEST_STORE_PASSWORD")
            keyAlias = "orbita-test"
            keyPassword = signingVariable("ORBITA_TEST_KEY_PASSWORD")
        }
    }

    buildTypes {
        release {
            // Коммерческая подпись настраивается отдельно на этапе релиза.
            // Этот этап выпускает только тестовый debug APK.
        }
    }
    testOptions {
        unitTests.isIncludeAndroidResources = true
    }
}

if (ruStorePushEnabled) {
    repositories {
        maven {
            url = uri("https://nexus-external.rustore.ru/repository/maven-rustore-exposed/")
            content {
                includeGroup("ru.rustore.sdk")
                includeGroup("ru.ok.tracer")
            }
        }
    }
}

dependencies {
    if (ruStorePushEnabled) implementation("ru.rustore.sdk:pushclient:7.6.1")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.16.1")
}

// AGP 9 упаковывает ресурсы host-теста отдельно: явно связываем assets Flutter.
tasks.matching { it.name == "packageDebugUnitTestForUnitTest" }.configureEach {
    dependsOn("copyFlutterAssetsDebug")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// Robolectric downloads instrumented Android SDK jars independently of Gradle.
// Use Maven Central's canonical endpoint for that resolver too, and retain the
// complete cause if a remote dependency cannot be fetched.
tasks.withType<org.gradle.api.tasks.testing.Test>().configureEach {
    systemProperty("robolectric.dependency.repo.url", "https://repo.maven.apache.org/maven2")
    systemProperty("maven.repo.local", File(System.getProperty("user.home"), ".m2/repository").absolutePath)
    testLogging {
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
        events("failed", "skipped")
    }
}
