import java.util.Base64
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
val b18Package = "com.fentanest.mysafetyreport.b18gate"
val requestedApplicationId = System.getenv("SR_TEST_APPLICATION_ID")
val b18Requested = System.getenv("SR_B18_BUILD") == "1"
val b18Entry = rootProject.file("../integration_test/b18/main.dart").canonicalFile
val selectedTarget = project.findProperty("target")?.toString()?.let {
    rootProject.projectDir.parentFile.resolve(it).canonicalFile
}
val gradleTasks = gradle.startParameter.taskNames.map { it.substringAfterLast(':') }
if (b18Requested || requestedApplicationId == b18Package || selectedTarget == b18Entry ||
    gradleTasks.any { it.contains("b18", ignoreCase = true) }) {
    require(b18Requested && !stagingRequested && requestedApplicationId == b18Package &&
        selectedTarget == b18Entry && gradleTasks.isNotEmpty() &&
        gradleTasks.all { it.contains("B18Debug") }) {
        "B18 requires SR_B18_BUILD=1, its exact package and Dart target, and explicit B18Debug tasks"
    }
}
apply(from = rootProject.file("b18-boundary.gradle"))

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

    if (b18Requested) {
        flavorDimensions += "environment"
        productFlavors {
            create("b18") {
                dimension = "environment"
                applicationId = b18Package
            }
        }
    }

    defaultConfig {
        // Fixture/profile APK uses a separate sandbox on the test emulator.
        applicationId = requestedApplicationId ?: "com.fentanest.mysafetyreport"
        // 직접 카카오 로그인 키의 원천은 하나다: Flutter `--dart-define=KAKAO_NATIVE_APP_KEY=…`.
        // 앱(Dart)은 그 값을 String.fromEnvironment로 컴파일해 넣고, Gradle은 Flutter가 넘기는 같은 값
        // (`-Pdart-defines`, base64 항목을 쉼표로 이은 것)을 읽어 복귀 scheme(kakao<키>://oauth)에 쓴다.
        // 예전에는 Gradle만 환경 변수를 봐서, 환경 변수만 주고 dart-define을 빠뜨린 빌드가 manifest에는
        // 키가 있고 앱에는 키가 없는 채로 조용히 성공했다(2026-11-15 S20 미리보기). 앱을 패키징
        // (assemble/bundle/install)할 때 이 값이 비면 debug·release 모두 빌드를 멈춘다. 예외 설정은 없다.
        // 단위 시험·lint 작업은 패키징이 아니라서 검사하지 않는다(CI verify). 값은 로그에 찍지 않는다.
        val dartDefines: Map<String, String> =
            (project.findProperty("dart-defines") as String?)
                ?.split(",")
                ?.filter { it.isNotEmpty() }
                ?.map { String(Base64.getDecoder().decode(it), Charsets.UTF_8) }
                ?.mapNotNull { entry ->
                    val at = entry.indexOf('=')
                    if (at <= 0) null else entry.substring(0, at) to entry.substring(at + 1)
                }
                ?.toMap()
                ?: emptyMap()
        val kakaoNativeAppKey = dartDefines["KAKAO_NATIVE_APP_KEY"] ?: ""
        // 패키징 여부는 실제로 실행될 이 앱의 "앱 산출물을 만드는" 작업의 종류로 판단한다: APK를 묶는
        // PackageApplication, AAB를 묶는 PackageBundleTask(assemble/bundle/install<Variant>는 모두 이 작업을 거친다).
        // 이름 접두어로 판단하던 때는 단위 시험·lint가 끌어오는 packageDebugResources·
        // bundleDebugClassesToRuntimeJar 같은 중간 작업에도 걸려 키 없는 verify를 멈췄고(통합 검수 P1),
        // 그 전에는 명령줄 문자열의 "install"(시험 필터 이름)에도 걸렸다.
        val appProject = project
        val appPackagingTypes = setOf(
            "com.android.build.gradle.tasks.PackageApplication",
            "com.android.build.gradle.internal.tasks.PackageBundleTask",
        )
        gradle.taskGraph.whenReady {
            val packaging = allTasks.any { task ->
                task.project == appProject &&
                    generateSequence<Class<*>>(task.javaClass) { it.superclass }
                        .any { it.name in appPackagingTypes }
            }
            if (packaging && !b18Requested && kakaoNativeAppKey.isEmpty()) {
                throw GradleException(
                    "KAKAO_NATIVE_APP_KEY dart-define이 비어 있어 Android 패키징을 중단합니다. " +
                        "직접 카카오 로그인에 필요한 네이티브 앱 키를 --dart-define=KAKAO_NATIVE_APP_KEY=… 로 넘겨 주세요 " +
                        "(앱과 manifest가 같은 값을 씁니다).",
                )
            }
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

tasks.withType<Test>().configureEach {
    val d = layout.buildDirectory.dir("tmp/test-jvm/$name").get().asFile
    systemProperty("java.io.tmpdir", d.absolutePath)
    doFirst {
        d.deleteRecursively()
        d.mkdirs()
    }
    doLast { d.deleteRecursively() }
}
