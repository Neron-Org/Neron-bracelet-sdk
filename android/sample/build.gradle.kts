plugins {
  id("com.android.application")
  id("org.jetbrains.kotlin.android")
}

android {
  namespace = "com.neron.bracelet.sample"
  compileSdk = 35
  defaultConfig { applicationId = "com.example.mybracelet"; minSdk = 26; targetSdk = 35; versionCode = 1; versionName = "1.0" }
  compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
  kotlinOptions { jvmTarget = "17" }
}

dependencies { implementation(project(":bracelet")) }
