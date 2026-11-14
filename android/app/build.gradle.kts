import java.util.Properties

plugins {
    id("com.android.application")
    // Pinned KGP is explicit while builtInKotlin=false; unit/lint tasks do not run Flutter assembly.
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// key.properties 로드 (서명 설정용)
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(keystorePropertiesFile.inputStream())
}
// 서명키가 없을 때 release 를 debug 키로 조용히 서명하지 않는다. 검증용 빌드만 ALLOW_DEBUG_SIGNED_RELEASE=1 로 허용하고,
// 빌드 스크립트가 산출물 이름·메타에 debug 서명을 표시한다(배포용 성공으로 취급하지 않는다).
val allowDebugSignedRelease = System.getenv("ALLOW_DEBUG_SIGNED_RELEASE") == "1"

val stagingRequested = System.getenv("SR_STAGING_BUILD") == "1" || gradle.startParameter.taskNames.any { it.contains("Staging", ignoreCase = true) }
if ((project.findProperty("target")?.toString() ?: "").replace('\\','/').endsWith("lib/staging_main.dart")) {
    require(stagingRequested) { "staging entry must use the isolated staging flavor" }
}

@Suppress("DEPRECATION_ERROR")
android {
    namespace = "com.fentanest.mysafetyreport"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // Preserve all unflavored production tasks/output paths. The staging variant
    // exists only when explicitly requested; it cannot become the default release.
    if (System.getenv("SR_STAGING_BUILD") == "1" ||
        gradle.startParameter.taskNames.any { it.contains("Staging", ignoreCase = true) }) {
        val packagesArtifact = gradle.startParameter.taskNames.any {
            it.contains("assemble", ignoreCase = true) || it.contains("bundle", ignoreCase = true)
        }
        if (packagesArtifact) {
            require(gradle.startParameter.taskNames.any { it.contains("Staging") }) { "staging requires an explicit --flavor staging" }
            require((project.findProperty("target")?.toString() ?: "").replace('\\', '/').endsWith("lib/staging_main.dart")) { "staging requires lib/staging_main.dart" }
            if (gradle.startParameter.taskNames.any { it.contains("Release") }) {
                val localProbe = allowDebugSignedRelease && System.getenv("SR_STAGING_LOCAL_PROBE") == "1" && System.getenv("SR_TEST_APPLICATION_ID") == "com.fentanest.mysafetyreport.v3stagingprobe"
                require(System.getenv("SR_TEST_APPLICATION_ID").isNullOrBlank() || localProbe) { "staging release must retain the Play package name" }
            }
        }
        flavorDimensions += "environment"
        productFlavors { create("staging") { dimension = "environment" } }
    }

    defaultConfig {
        // Fixture/profile APK uses a separate sandbox on the test emulator.
        applicationId = System.getenv("SR_TEST_APPLICATION_ID") ?: "com.fentanest.mysafetyreport"
        // 직접 카카오 로그인 복귀 scheme(kakao<키>://oauth). 키 값은 환경 변수로만 받고 코드·레포에 두지 않는다.
        // 앱을 패키징(assemble/bundle/install)할 때는 키가 반드시 있어야 한다.
        // 키 없이 만든 APK에는 빈 scheme exported 액티비티가 들어가므로 Gradle에서 빌드를 중단한다.
        // 단위 시험·lint 작업은 패키징이 아니라서 검사하지 않는다(CI verify).
        val kakaoNativeAppKey = System.getenv("KAKAO_NATIVE_APP_KEY") ?: ""
        val packagingRequested = gradle.startParameter.taskNames.any { name ->
            val lower = name.lowercase()
            lower.contains("assemble") || lower.contains("bundle") ||
                lower.contains("install") || lower.contains("package") ||
                lower == "build" || lower.endsWith(":build")
        }
        require(!packagingRequested || kakaoNativeAppKey.isNotEmpty()) {
            "KAKAO_NATIVE_APP_KEY 환경 변수가 비어 있어 Android 패키징을 중단합니다. " +
                "직접 카카오 로그인에 필요한 네이티브 앱 키를 환경 변수로 넘겨 주세요."
        }
        manifestPlaceholders["KAKAO_NATIVE_APP_KEY"] = kakaoNativeAppKey
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keystorePropertiesFile.exists()) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            signingConfig = when {
                keystorePropertiesFile.exists() -> signingConfigs.getByName("release")
                allowDebugSignedRelease -> signingConfigs.getByName("debug")
                else -> null
            }
            // R8(코드 축소·난독화·최적화)과 리소스 축소를 명시한다(Flutter Gradle Plugin 기본값과 같은 값).
            // AGP 9 는 optimized resource shrinking 이 기본. 끄거나 전체 keep 으로 우회하지 않는다.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

// 서명키도 명시 허용도 없으면 release 패키징을 멈춘다(unsigned·debug 서명 산출물이 배포 경로로 새지 않게).
if (!keystorePropertiesFile.exists() && !allowDebugSignedRelease) {
    tasks.configureEach {
        if ((name.startsWith("package") && name.endsWith("Release")) ||
            (name.startsWith("sign") && name.endsWith("ReleaseBundle"))) {
            doFirst {
                throw GradleException(
                    "release 서명키(android/key.properties)가 없습니다. 배포용은 build_android_release.sh 로 서명키를 배치하고, " +
                        "검증용 debug 서명 빌드만 ALLOW_DEBUG_SIGNED_RELEASE=1 로 실행하세요.",
                )
            }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("androidx.work:work-runtime:2.11.2")
    implementation("androidx.concurrent:concurrent-futures:1.1.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.16.1")
    testImplementation("org.json:json:20240303")
    // Test only: the real WorkManager database in NotificationBackoffReviewTest (review notifbackoff-84a66082).
    testImplementation("androidx.work:work-testing:2.11.2")
    testImplementation("androidx.room:room-runtime:2.7.0")
    // WebSocket 클라이언트 (WsService용)
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
}
