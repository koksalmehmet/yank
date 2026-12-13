# Build Yank for Android

[Yank by Istanoz](https://istanoz.com/open-source/yank/) · [Design system](../docs/DESIGN-SYSTEM.md)

Build the preview from a checkout of the whole repository. Gradle uses the shared
[networking code](../server/networks/mobile/) and [speech catalogue](../docs/speech-models.json).

1. Install a JDK compatible with the Android Gradle plugin, Go 1.27.4 or later, Make and `patch`.
2. In Android Studio’s SDK Manager, install Android SDK Platform 37, NDK 27.2.12479018 and CMake 3.22.1.
3. Set `ANDROID_HOME` to the SDK directory and `ANDROID_NDK_HOME` to its `ndk/27.2.12479018` directory.
4. From the repository root, run the Gradle wrapper.

```sh
./android/gradlew -p android :app:assembleDebug
```

The APK is in `android/app/build/outputs/apk/debug/`. Use an ARM64 device running
Android 10 or later for speech features. Check the launcher icon and the app header
in light and dark mode. To sync, open **Devices** and follow the
[server guide](../server/README.md#connect-your-devices).
