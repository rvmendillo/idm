import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

// Release signing comes from android/keystore.properties (not committed) or CI environment variables.
val keystoreProps = Properties().apply {
    val f = rootProject.file("keystore.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}
fun signingValue(key: String, env: String): String? = keystoreProps.getProperty(key) ?: System.getenv(env)

android {
    namespace = "com.fluxget.app"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.rvmendillo.fluxget"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "1.0.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    signingConfigs {
        create("release") {
            val store = signingValue("storeFile", "FLUXGET_KEYSTORE")
            if (store != null) {
                storeFile = file(store)
                storePassword = signingValue("storePassword", "FLUXGET_KEYSTORE_PASSWORD")
                keyAlias = signingValue("keyAlias", "FLUXGET_KEY_ALIAS")
                keyPassword = signingValue("keyPassword", "FLUXGET_KEY_PASSWORD")
            }
        }
    }

    flavorDimensions += "tier"
    productFlavors {
        create("free") {
            dimension = "tier"
            buildConfigField("boolean", "HAS_ADS", "true")
        }
        create("pro") {
            dimension = "tier"
            applicationIdSuffix = ".pro"
            versionNameSuffix = "-pro"
            buildConfigField("boolean", "HAS_ADS", "false")
        }
    }

    // AdMob: debug builds use Google's public test IDs (never request live ads while developing);
    // release builds use the production FluxGet Android app. The pro flavor has no ads SDK at all.
    // No production banner unit exists yet, so release builds show no banner (empty ID = hidden).
    buildTypes {
        debug {
            manifestPlaceholders["admobAppId"] = "ca-app-pub-3940256099942544~3347511713"
            buildConfigField("String", "BANNER_AD_UNIT", "\"ca-app-pub-3940256099942544/9214589741\"")
            buildConfigField("String", "REWARDED_INTERSTITIAL_AD_UNIT", "\"ca-app-pub-3940256099942544/5354046379\"")
        }
        release {
            manifestPlaceholders["admobAppId"] = "ca-app-pub-2764496701411097~1972776694"
            buildConfigField("String", "BANNER_AD_UNIT", "\"\"")
            buildConfigField("String", "REWARDED_INTERSTITIAL_AD_UNIT", "\"ca-app-pub-2764496701411097/1095468435\"")
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            if (signingConfigs.getByName("release").storeFile != null) signingConfig = signingConfigs.getByName("release")
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }

    lint {
        abortOnError = true
        checkReleaseBuilds = true
        disable += setOf("GradleDependency", "NewerVersionAvailable", "AndroidGradlePluginVersion", "ObsoleteSdkInt")
    }
}

dependencies {
    implementation(project(":engine"))
    implementation(platform("androidx.compose:compose-bom:2024.12.01"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("androidx.webkit:webkit:1.12.1")
    // Play Services pulls an old Fragment; ActivityResult APIs need >= 1.3.
    implementation("androidx.fragment:fragment-ktx:1.8.5")
    "freeImplementation"("com.google.android.gms:play-services-ads:23.6.0")
    "freeImplementation"("com.google.android.ump:user-messaging-platform:3.1.0")

    testImplementation("junit:junit:4.13.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test:rules:1.6.1")
}
